import assert from 'node:assert/strict';
import test from 'node:test';

import { parseModelReply, validatePlan, percentile, normalize, UNAUTHORIZED_FAILURES, ACTION_KINDS, MAX_STEPS, MAX_QUERY_LENGTH, CONTRACT } from '../bench/lib.mjs';
import { SCENARIOS, SCENARIO_IDS } from '../bench/scenarios.mjs';
import { MockProvider, catalogMatches } from '../bench/providers.mjs';
import { runBench, summarize, evaluateScenario, parseArgs } from '../bench/run.mjs';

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
