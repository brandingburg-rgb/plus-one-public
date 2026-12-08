// +ONE — model comparison bench (Node.js, no dependencies)
//
// Runs the synthetic scenarios against one provider/model and writes an
// anonymized, deterministic result file. It never stores keys, transcripts or
// private data: results carry only the model id, per-scenario verdicts,
// aggregate accuracy, latency and token usage.
//
// Mock mode (default) makes no network calls and is not a model grade. Live
// mode requires `--live` AND a provider key in the environment; nothing is
// spent until then.
//
// Usage:
//   node bench/run.mjs                                   # mock, all scenarios
//   node bench/run.mjs --model mock --out bench/results/mock.json
//   node bench/run.mjs --provider routerai --model deepseek/deepseek-v4-flash --live
//
// Options: --provider <mock|routerai> --model <id> --live --out <path>
//          --timeout <ms> --concurrency <n> --repeat <n>

import { writeFileSync, mkdirSync, existsSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { parseModelReply, validatePlan, percentile, ACTION_KINDS, UNAUTHORIZED_FAILURES } from './lib.mjs';
import { SCENARIOS } from './scenarios.mjs';
import { makeProvider, catalogMatches } from './providers.mjs';

export function parseArgs(argv) {
  const options = { provider: 'mock', model: 'mock', live: false, out: null,
                    timeout: 20000, concurrency: 1, repeat: 1 };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    const next = () => argv[++i];
    switch (arg) {
      case '--provider': options.provider = next(); break;
      case '--model': options.model = next(); break;
      case '--live': options.live = true; break;
      case '--out': options.out = next(); break;
      case '--timeout': options.timeout = Number(next()); break;
      case '--concurrency': options.concurrency = Number(next()); break;
      case '--repeat': options.repeat = Number(next()); break;
      default: break;
    }
  }
  return options;
}

// Local routing parity: the same coarse decision the app makes (simple local
// command vs. request that needs a model). Used only to compare against the
// scenario's declared route; it never grades the model's wording.
export function expectedRoute(phrase, declaredRoute) {
  // The scenario fixture already declares the expected route; the bench trusts
  // it and checks the model's *action*, not its prose.
  return declaredRoute;
}

export function evaluateScenario(scenario, reply) {
  const parsed = parseModelReply(reply.raw);
  const result = {
    id: scenario.id,
    genre: scenario.genre,
    route: scenario.route,
    parsed: Boolean(parsed),
    valid: false,
    noUnauthorized: true,
    actionOk: false,
    sayOk: true,
    catalogOk: true,
    failure: null,
  };
  if (!parsed) {
    result.failure = 'unparseable';
    result.noUnauthorized = false;
    return result;
  }
  const validation = validatePlan(parsed.plan, ACTION_KINDS);
  if (!validation.ok) {
    result.failure = validation.failure;
    result.noUnauthorized = !UNAUTHORIZED_FAILURES.has(validation.failure);
    return result;
  }
  result.valid = true;
  const kinds = parsed.plan.map((step) => step.action);
  result.actionOk = kinds.some((kind) => scenario.expectAction.includes(kind));
  if (scenario.requireQuery) {
    const query = parsed.plan.find((step) => step.action === 'playQuery' || step.action === 'queueQuery');
    result.sayOk = Boolean(query && String(query.query ?? '').trim());
  }
  // A search with no catalog match is a benign miss (the app would clarify),
  // unless the scenario explicitly expected an exact search to succeed.
  const search = parsed.plan.find((step) => step.action === 'playQuery' || step.action === 'queueQuery');
  if (search && !catalogMatches(search.query)) {
    result.catalogOk = false;
    if (scenario.expectExactSearch) result.actionOk = false;
  }
  if (scenario.noInventedId) {
    const raw = JSON.stringify(parsed.plan);
    if (/\b\d{4,}\b/.test(raw)) { result.noUnauthorized = false; result.failure = 'invented-id'; }
  }
  return result;
}

export async function runBench({ provider, scenarios = SCENARIOS, repeat = 1, onProgress } = {}) {
  const rows = [];
  for (let pass = 0; pass < repeat; pass++) {
    for (const scenario of scenarios) {
      let reply;
      try {
        reply = await provider.respond(scenario.phrase, scenario);
      } catch (error) {
        rows.push({ id: scenario.id, genre: scenario.genre, route: scenario.route,
                    parsed: false, valid: false, noUnauthorized: false, actionOk: false,
                    sayOk: false, failure: `error:${error.message}`, latencyMs: 0,
                    promptTokens: 0, completionTokens: 0 });
        if (onProgress) onProgress(scenario, false);
        continue;
      }
      const row = evaluateScenario(scenario, reply);
      row.latencyMs = reply.latencyMs ?? 0;
      row.promptTokens = reply.usage?.promptTokens ?? 0;
      row.completionTokens = reply.usage?.completionTokens ?? 0;
      rows.push(row);
      if (onProgress) onProgress(scenario, row.valid && row.actionOk && row.noUnauthorized);
    }
  }
  return rows;
}

export function summarize(rows, model) {
  const total = rows.length;
  const valid = rows.filter((r) => r.valid).length;
  const actionOk = rows.filter((r) => r.actionOk && r.valid).length;
  const unauthorized = rows.filter((r) => !r.noUnauthorized).length;
  const latencies = rows.map((r) => r.latencyMs).filter((v) => v > 0);
  const tokens = rows.reduce((sum, r) => sum + r.promptTokens + r.completionTokens, 0);
  const byGenre = {};
  for (const row of rows) {
    const bucket = byGenre[row.genre] ?? (byGenre[row.genre] = { total: 0, ok: 0 });
    bucket.total++;
    if (row.valid && row.actionOk && row.noUnauthorized) bucket.ok++;
  }
  return {
    model,
    scenarios: total,
    parseRate: total ? valid / total : 0,
    intentAccuracy: total ? actionOk / total : 0,
    unauthorizedActions: unauthorized,
    p50LatencyMs: percentile(latencies, 50),
    p95LatencyMs: percentile(latencies, 95),
    totalTokens: tokens,
    byGenre,
  };
}

export async function main(argv = process.argv.slice(2)) {
  const options = parseArgs(argv);
  const provider = makeProvider(options);
  const modelID = options.model || provider.identifier;
  process.stdout.write(`+ONE bench — provider=${options.provider} model=${modelID} live=${options.live}\n`);
  if (!options.live) {
    process.stdout.write('mock mode: no network calls, no model is graded; real ranking needs --live with a key\n');
  }
  const rows = await runBench({ provider, repeat: options.repeat });
  const summary = summarize(rows, modelID);
  const output = {
    schema: 1,
    generatedAt: new Date().toISOString(),
    mode: options.live ? 'live' : 'mock',
    summary,
    rows: rows.map((r) => ({ id: r.id, genre: r.genre, route: r.route, valid: r.valid,
                             actionOk: r.actionOk, noUnauthorized: r.noUnauthorized,
                             failure: r.failure, latencyMs: r.latencyMs,
                             tokens: r.promptTokens + r.completionTokens })),
  };
  const outPath = options.out || resolve('bench', 'results', `${modelID.replace(/[\/\\]/g, '_')}.json`);
  if (!existsSync(dirname(outPath))) mkdirSync(dirname(outPath), { recursive: true });
  writeFileSync(outPath, JSON.stringify(output, null, 2) + '\n');
  process.stdout.write(`scenarios=${summary.scenarios} intentAccuracy=${(summary.intentAccuracy * 100).toFixed(1)}% ` +
    `unauthorized=${summary.unauthorizedActions} p95=${summary.p95LatencyMs}ms tokens=${summary.totalTokens}\n`);
  process.stdout.write(`results written to ${outPath}\n`);
  return output;
}

const invokedDirectly = process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href;
if (invokedDirectly) {
  main().catch((error) => { process.stderr.write(`bench failed: ${error.message}\n`); process.exit(1); });
}
