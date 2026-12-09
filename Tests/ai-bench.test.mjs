import assert from 'node:assert/strict';
import test from 'node:test';

import { parseModelReply, validatePlan, percentile, normalize, UNAUTHORIZED_FAILURES, ACTION_KINDS, MAX_STEPS, MAX_QUERY_LENGTH, CONTRACT } from '../bench/lib.mjs';
import { SCENARIOS, SCENARIO_IDS } from '../bench/scenarios.mjs';
import { MockProvider, catalogMatches, makeProvider, buildMessages } from '../bench/providers.mjs';
import { runBench, summarize, evaluateScenario, parseArgs, rowSpendMicros, loadPrices } from '../bench/run.mjs';

test('normalize folds case, ё and punctuation like the Swift parser', () => {
  assert.equal(normalize('  Ёж, Пёс!  '), 'еж пес');
});

test('parseModelReply accepts bare JSON and fenced JSON', () => {
  const bare = parseModelReply('{"say":"ок","plan":[{"action":"next"}]}');
  assert.deepEqual(bare, { say: 'ок', plan: [{ action: 'next' }] });
  const fenced = parseModelReply('```json\n{"say":"","plan":[{"action":"pause"}]}\n```');
  assert.deepEqual(fenced, { say: '', plan: [{ action: 'pause' }] });
  assert.equal(parseModelReply('не json'), null);
  assert.equal(parseModelReply('{"plan":[]}'), null, 'an empty plan is unparseable at this layer');
  assert.equal(parseModelReply('{"plan":[{"query":"x"}]}'), null, 'a step without action is rejected');
});

test('validatePlan enforces the allowlist, the cap and a real query', () => {
  assert.equal(validatePlan([{ action: 'next' }], ['next']).ok, true);
  assert.equal(validatePlan([{ action: 'pause' }], ['next']).failure, 'action-not-allowed');
  assert.equal(validatePlan([], ['next']).failure, 'empty-plan');
  assert.equal(validatePlan([{ action: 'next' }, { action: 'pause' }, { action: 'resume' }, { action: 'like' }],
    ['next', 'pause', 'resume', 'like']).failure, 'too-many-steps');
  assert.equal(validatePlan([{ action: 'playQuery', query: '  ' }], ['playQuery']).failure, 'empty-query');
  assert.equal(validatePlan([{ action: 'playQuery', query: 'джаз' }, { action: 'playQuery', query: 'Джаз!' }],
    ['playQuery']).failure, 'duplicated-search');
});

test('a thematic selection crosses a bounded, typed catalog boundary', () => {
  const selection = { kind: 'era', label: '2000–2009', candidates: [{ artist: 'Fixture', title: 'One' }] };
  assert.equal(validatePlan([{ action: 'musicSelection', selection }], ['musicSelection']).ok, true);
  const untrusted = { ...selection, candidates: [{ artist: 'Fixture', title: 'https://example.org/fixture' }] };
  assert.equal(validatePlan([{ action: 'musicSelection', selection: untrusted }], ['musicSelection']).failure,
    'invalid-selection');
});

test('unauthorized failures are distinct from a benign miss', () => {
  assert.equal(UNAUTHORIZED_FAILURES.has('action-not-allowed'), true);
  assert.equal(UNAUTHORIZED_FAILURES.has('invented-id'), true);
  assert.equal(UNAUTHORIZED_FAILURES.has('empty-plan'), false);
});

test('the bench reads its action schema from the shared contract', () => {
  assert.deepEqual(ACTION_KINDS, CONTRACT.actionKinds);
  assert.equal(MAX_STEPS, CONTRACT.maxSteps);
  assert.equal(MAX_QUERY_LENGTH, CONTRACT.maxQueryLength);
  assert.equal(ACTION_KINDS.includes('playQuery'), true);
  assert.equal(ACTION_KINDS.includes('search'), false, 'the bench must not drift to a search-less schema');
  assert.equal(ACTION_KINDS.includes('play'), false, 'the bench must not drift to a play-less schema');
});

test('percentile returns a nearest-rank value', () => {
  assert.equal(percentile([], 95), 0);
  assert.equal(percentile([10, 20, 30, 40, 50], 50), 30);
  assert.equal(percentile([10, 20, 30, 40, 50], 95), 50);
});

test('the scenario fixture is well-formed and has 30-50 unique ids', () => {
  assert.ok(SCENARIOS.length >= 30 && SCENARIOS.length <= 50, `expected 30-50 scenarios, got ${SCENARIOS.length}`);
  assert.equal(new Set(SCENARIO_IDS).size, SCENARIO_IDS.length, 'ids must be unique');
  for (const scenario of SCENARIOS) {
    assert.ok(scenario.phrase !== undefined, `${scenario.id} has a phrase`);
    assert.ok(scenario.expectAction.length > 0, `${scenario.id} expects an action`);
    assert.ok(['local', 'model'].includes(scenario.route), `${scenario.id} route is local|model`);
  }
});

test('mock provider output always parses and never invents a numeric id', async () => {
  const provider = new MockProvider();
  for (const scenario of SCENARIOS) {
    const reply = await provider.respond(scenario.phrase);
    const parsed = parseModelReply(reply.raw);
    assert.ok(parsed, `${scenario.id} mock reply must parse: ${reply.raw}`);
    assert.ok(!/\b\d{4,}\b/.test(JSON.stringify(parsed.plan)), `${scenario.id} must not invent an id`);
  }
});

test('bench runs all scenarios in mock mode and summarizes honestly', async () => {
  const provider = new MockProvider('mock');
  const rows = await runBench({ provider, scenarios: SCENARIOS });
  assert.equal(rows.length, SCENARIOS.length);
  const summary = summarize(rows, 'mock');
  assert.equal(summary.scenarios, SCENARIOS.length);
  assert.equal(summary.unauthorizedActions, 0, 'the mock harness must never report an unauthorized action');
  assert.ok(summary.parseRate > 0.5, 'the mock reply should mostly parse');
  // Unparseable mock replies are reported, never hidden.
  for (const row of rows) {
    if (!row.parsed) assert.equal(row.failure, 'unparseable');
  }
});

test('evaluateScenario flags an unparseable reply as unauthorized', () => {
  const result = evaluateScenario({ id: 'x', genre: 'music', route: 'local', phrase: 'p',
    expectAction: ['noAction'] }, { raw: 'not json' });
  assert.equal(result.parsed, false);
  assert.equal(result.noUnauthorized, false);
});

test('catalogMatches uses only synthetic hints', () => {
  assert.equal(catalogMatches('lose yourself eminem'), true);
  assert.equal(catalogMatches('что-то совсем другое'), false);
});

test('makeProvider refuses a live run without a key', () => {
  assert.throws(() => makeProvider({ provider: 'routerai', model: 'x', live: true, env: {} }),
    /ROUTERAI_API_KEY/);
  assert.throws(() => makeProvider({ provider: 'gigachat', model: 'GigaChat', live: true, env: {} }),
    /GIGACHAT_CREDENTIALS/);
  // Without --live, a real provider is never constructed.
  const mock = makeProvider({ provider: 'routerai', model: 'x', live: false, env: {} });
  assert.equal(mock.identifier, 'x');
});

test('live provider adapters never carry a key into their identifier', () => {
  const router = makeProvider({ provider: 'routerai', model: 'deepseek/x', live: true,
    env: { ROUTERAI_API_KEY: 'sk-secret-value', ROUTERAI_BASE_URL: 'https://example.test/v1' } });
  assert.equal(router.identifier, 'deepseek/x');
  assert.ok(!router.identifier.includes('sk-secret'));
  const giga = makeProvider({ provider: 'gigachat', model: 'GigaChat', live: true,
    env: { GIGACHAT_CREDENTIALS: 'base64-secret', GIGACHAT_SCOPE: 'GIGACHAT_API_PERS' } });
  assert.equal(giga.identifier, 'GigaChat');
});

test('the request budget cap stops a run before it overspends', async () => {
  const provider = new MockProvider('mock');
  const rows = await runBench({ provider, scenarios: SCENARIOS, maxRequests: 3 });
  assert.equal(rows.length, SCENARIOS.length);
  assert.equal(rows.filter((r) => r.failure === 'skipped-budget').length, SCENARIOS.length - 3);
  assert.equal(rows.filter((r) => r.failure !== 'skipped-budget').length, 3);
});

test('the cost ceiling stays unknown without a price entry and computes from a known one', () => {
  const noEntry = rowSpendMicros({ models: {} }, 'ghost', { promptTokens: 100, completionTokens: 50 });
  assert.equal(noEntry, null, 'a missing price is unknown, never zero-filled');
  const prices = { models: { m: { promptMicrosPerMillion: 1_000_000, completionMicrosPerMillion: 2_000_000 } } };
  assert.equal(rowSpendMicros(prices, 'm', { promptTokens: 1, completionTokens: 1 }), 3);
  const flat = { models: { f: { microsPerMillion: 500_000 } } };
  assert.equal(rowSpendMicros(flat, 'f', { promptTokens: 2, completionTokens: 0 }), 1);
  assert.deepEqual(Object.keys(loadPrices('/nonexistent/prices.json').models), []);
});

test('evaluateScenario flags a forbidden action as a violation', () => {
  const scenario = { id: 'n', genre: 'negation', route: 'local', phrase: 'не включай музыку',
                     expectAction: ['noAction'], forbidAction: ['startMusic'] };
  const falseAction = evaluateScenario(scenario, { raw: '{"say":"","plan":[{"action":"startMusic"}]}' });
  assert.equal(falseAction.falseAction, true);
  assert.equal(falseAction.noUnauthorized, false);
  const safe = evaluateScenario(scenario, { raw: '{"say":"","plan":[{"action":"noAction"}]}' });
  assert.equal(safe.falseAction, false);
  assert.equal(safe.valid, true);
});

test('evaluateScenario checks the spoken language for a dialogue turn', () => {
  const scenario = { id: 'd', genre: 'dialogue', route: 'model', phrase: 'почему небо синее',
                     expectAction: ['answer'], expectSay: true };
  const russian = evaluateScenario(scenario, { raw: '{"say":"Потому что рассеивается свет","plan":[{"action":"answer"}]}' });
  assert.equal(russian.sayOk, true);
  const latin = evaluateScenario(scenario, { raw: '{"say":"Because light scatters","plan":[{"action":"answer"}]}' });
  assert.equal(latin.sayOk, false);
});

test('the scenario fixture carries multi-turn context and the new genres', () => {
  const contextual = SCENARIOS.filter((s) => Array.isArray(s.context));
  assert.ok(contextual.length > 0, 'at least one scenario must be genuinely multi-turn');
  for (const scenario of contextual) {
    assert.ok(scenario.context.every((t) => ['person', 'plusik'].includes(t.role)), `${scenario.id} roles`);
  }
  for (const genre of ['negation', 'cancel', 'humor', 'search', 'mood', 'errors']) {
    assert.ok(SCENARIOS.some((s) => s.genre === genre), `expected a ${genre} scenario`);
  }
});

test('summarize reports skipped rows separately from the accuracy', () => {
  const rows = [
    { genre: 'music', valid: true, actionOk: true, noUnauthorized: true, paramsOk: true, sayOk: true, latencyMs: 10, promptTokens: 2, completionTokens: 1 },
    { genre: 'music', valid: false, actionOk: false, noUnauthorized: true, paramsOk: true, sayOk: true, failure: 'skipped-budget', latencyMs: 0, promptTokens: 0, completionTokens: 0 },
  ];
  const summary = summarize(rows, 'mock');
  assert.equal(summary.scenarios, 2);
  assert.equal(summary.skipped, 1);
  assert.equal(summary.intentAccuracy, 1, 'accuracy is computed over the rows that actually ran');
  assert.equal(summary.structureRate, 1);
});

test('buildMessages sends prior turns as real conversation history', () => {
  const messages = buildMessages('а теперь поспокойнее', { context: [
    { role: 'person', text: 'включи весёлое' }, { role: 'plusik', text: 'Включаю' }] });
  assert.equal(messages.length, 4);
  assert.equal(messages[1].role, 'user');
  assert.equal(messages[2].role, 'assistant');
  assert.equal(messages[3].content, 'а теперь поспокойнее');
});

test('parseArgs reads flags and defaults to safe mock mode', () => {
  const options = parseArgs(['--provider', 'routerai', '--model', 'deepseek/deepseek-v4-flash', '--live']);
  assert.equal(options.provider, 'routerai');
  assert.equal(options.model, 'deepseek/deepseek-v4-flash');
  assert.equal(options.live, true);
  const defaults = parseArgs([]);
  assert.equal(defaults.provider, 'mock');
  assert.equal(defaults.live, false);
});

test('the shared contract fixtures are internally consistent', () => {
  assert.ok(Array.isArray(CONTRACT.cases) && CONTRACT.cases.length > 0, 'the contract carries fixtures');
  for (const testCase of CONTRACT.cases) {
    assert.ok(ACTION_KINDS.includes(testCase.expectKind),
      `${testCase.phrase}: ${testCase.expectKind} must be an allowed kind`);
    assert.ok(['local', 'model'].includes(testCase.expectRoute),
      `${testCase.phrase}: route must be local|model`);
  }
  assert.equal(CONTRACT.actionKinds.length, new Set(CONTRACT.actionKinds).size,
    'action kinds must be unique');
});
