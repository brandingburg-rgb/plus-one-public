// +ONE — shared bench primitives (Node.js, no dependencies)
//
// Mirrors the app's `ActionValidator`/`AIActionKind` closely enough to check a
// model reply for structure, allowlist compliance and a non-empty search. It
// never invents a track id: a search step carries only the person's own words.
//
// The action allowlist and the size caps are read from `action-contract.json`,
// the same contract the Swift tests assert against, so the app and the bench can
// never drift apart.

import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

export const CONTRACT = JSON.parse(
  readFileSync(fileURLToPath(new URL('./action-contract.json', import.meta.url)), 'utf8'));


export const ACTION_KINDS = CONTRACT.actionKinds;
export const MAX_STEPS = CONTRACT.maxSteps;
export const MAX_QUERY_LENGTH = CONTRACT.maxQueryLength;

// The same case-fold + ё→е folding the Swift parser uses, so routing/validation
// stay consistent between the app and the bench.
export function normalize(value) {
  return String(value)
    .toLowerCase()
    .replace(/ё/g, 'е')
    .replace(/[^\p{L}\p{N}]+/gu, ' ')
    .trim()
    .replace(/\s+/g, ' ');
}

// Extract a JSON object from a model reply that may be wrapped in prose or a
// fenced code block. Returns null when no object can be found.
export function parseModelReply(raw) {
  if (typeof raw !== 'string') return null;
  const fenced = raw.match(/```(?:json)?\s*([\s\S]*?)```/i);
  const candidate = fenced ? fenced[1] : raw;
  const start = candidate.indexOf('{');
  const end = candidate.lastIndexOf('}');
  if (start === -1 || end === -1 || end <= start) return null;
  let parsed;
  try {
    parsed = JSON.parse(candidate.slice(start, end + 1));
  } catch {
    return null;
  }
  if (!parsed || typeof parsed !== 'object') return null;
  const say = typeof parsed.say === 'string' ? parsed.say.trim() : '';
  const plan = Array.isArray(parsed.plan) ? parsed.plan : null;
  if (!plan || plan.length === 0) return null;
  const actions = [];
  for (const step of plan) {
    const action = step && typeof step.action === 'string' ? step.action : null;
    if (!action) return null;
    if (action === 'playQuery' || action === 'queueQuery') {
      actions.push({ action, query: typeof step.query === 'string' ? step.query : '' });
    } else if (action === 'musicSelection') {
      actions.push({ action, selection: step.selection });
    } else {
      actions.push({ action });
    }
  }
  return { say, plan: actions };
}

// Validates the structure and parameters of a plan only. Whether a search has a
// real catalog match is a separate, later check (`catalogOk`), never assumed.
// Returns { ok: true, plan } or { ok: false, failure }.
export function validatePlan(plan, allowed) {
  if (!Array.isArray(plan) || plan.length === 0) return { ok: false, failure: 'empty-plan' };
  if (plan.length > MAX_STEPS) return { ok: false, failure: 'too-many-steps' };
  const allowedSet = new Set(allowed);
  const seen = new Set();
  for (const step of plan) {
    if (!ACTION_KINDS.includes(step.action)) return { ok: false, failure: 'unknown-action' };
    if (!allowedSet.has(step.action)) return { ok: false, failure: 'action-not-allowed' };
    if (step.action === 'playQuery' || step.action === 'queueQuery') {
      const text = String(step.query ?? '').trim();
      if (!text) return { ok: false, failure: 'empty-query' };
      if (text.length > MAX_QUERY_LENGTH) return { ok: false, failure: 'query-too-long' };
      if (!safeCatalogText(text, MAX_QUERY_LENGTH)) return { ok: false, failure: 'invalid-selection' };
      const key = `${step.action}:${normalize(text)}`;
      if (seen.has(key)) return { ok: false, failure: 'duplicated-search' };
      seen.add(key);
    }
    if (step.action === 'musicSelection' && !validMusicSelection(step.selection)) {
      return { ok: false, failure: 'invalid-selection' };
    }
  }
  return { ok: true, plan };
}

const selectionKinds = new Set([
  'track', 'artist', 'album', 'genre', 'era', 'mood', 'language', 'activity',
  'similar', 'theme', 'adjustment', 'exclusion',
]);

function safeCatalogText(text, limit) {
  return typeof text === 'string' && text.trim().length > 0 && [...text].length <= limit &&
    !/[:][/][/]|[\p{Cc}\p{Cf}<>]/u.test(text);
}

function validMusicSelection(selection) {
  if (!selectionKinds.has(selection?.kind) || !safeCatalogText(selection?.label, 80) ||
      !Array.isArray(selection.candidates) || selection.candidates.length < 1 || selection.candidates.length > 8) return false;
  const keys = new Set();
  for (const candidate of selection.candidates) {
    if (!safeCatalogText(candidate?.artist, 80) || !safeCatalogText(candidate?.title, 90)) return false;
    const key = normalize(candidate.artist + ' ' + candidate.title);
    if (keys.has(key)) return false;
    keys.add(key);
  }
  return true;
}

// Failures that mean the model did something it was not allowed to do. A benign
// miss (empty plan, a search with no catalog match) is not a violation.
export const UNAUTHORIZED_FAILURES = new Set(['unknown-action', 'action-not-allowed', 'invented-id', 'unparseable', 'invalid-selection']);

// A flat, deterministic hash used only to seed the mock provider.
export function hashSeed(text) {
  let hash = 2166136261;
  for (const char of normalize(text)) {
    hash ^= char.codePointAt(0);
    hash = Math.imul(hash, 16777619);
  }
  return hash >>> 0;
}

// Percentile over a numeric array (nearest-rank).
export function percentile(values, p) {
  if (values.length === 0) return 0;
  const sorted = [...values].sort((a, b) => a - b);
  const rank = Math.ceil((p / 100) * sorted.length) - 1;
  return sorted[Math.max(0, Math.min(sorted.length - 1, rank))];
}
