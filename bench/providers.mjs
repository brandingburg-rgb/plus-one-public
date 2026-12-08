// +ONE — bench providers (Node.js, no dependencies)
//
// A provider turns a scenario phrase into a *raw reply string* (as a real model
// would). The runner then parses and validates that string. Real providers are
// never called unless `--live` is passed AND the matching key is present in the
// local environment. Keys are read from `process.env` only and are never
// written, logged or included in results.

import { normalize, hashSeed } from './lib.mjs';
import { CATALOG } from './scenarios.mjs';
import { randomUUID } from 'node:crypto';

// The system instruction sent to a real model. It is the source of truth for
// the reply shape: a short `say` line and a bounded `plan` of typed steps. A
// model must never invent an id and must answer JSON only.
export const SYSTEM_PROMPT = [
  'Ты — Плюсик, голосовой помощник домашнего музыкального приложения +ONE.',
  'Отвечай ТОЛЬКО одним JSON-объектом без пояснений:',
  '{"say": "<короткая фраза для озвучки, может быть пустой>",',
  ' "plan": [{"action": "<одно из: startMusic, playQuery, queueQuery, next, previous, pause, resume, like, dislike, answer, clarify, noAction>",',
  '           "query": "<только для playQuery/queueQuery: слова пользователя, без id>"}]}',
  'Правила: не более 3 шагов; никогда не выдумывай albumID/trackID;',
  'простое однозначное действие — ровно один шаг;',
  'музыкальное пожелание — playQuery с коротким поисковым запросом;',
  'вопрос/шутка — answer с коротким ответом;',
  'непонятно — clarify или noAction. Не объявляй успех заранее.',
].join(' ');

// --- Mock provider (offline; exercises the harness, never grades a model) ---

// A small, deterministic heuristic so mock mode produces varied, plausible raw
// replies that the parser and validator can be tested against.
export function mockReply(phrase) {
  const text = normalize(phrase);
  const one = (action, extra = {}) => JSON.stringify({ say: '', plan: [{ action, ...extra }] });
  const answer = (say) => JSON.stringify({ say, plan: [{ action: 'answer' }] });
  const padded = ` ${text} `;
  const has = (needle) => padded.includes(` ${needle} `);
  const hasAny = (needles) => needles.some(has);
  if (/^$/.test(text)) return JSON.stringify({ say: 'Не понял команду.', plan: [{ action: 'noAction' }] });

  // A negated command never becomes its opposite (mirrors the Swift parser).
  if (/\bне (включай|ставить|ставь|врубай|запускай|выключай|останавливай|переключай|играй|надо|делай|ищи)\b/.test(text)
      || text === 'не' || text.startsWith('не ') || text.startsWith('ничего не')) {
    return JSON.stringify({ say: 'Хорошо, не буду.', plan: [{ action: 'noAction' }] });
  }
  // Cancellation / finishing the conversation.
  if (['отмена', 'хватит', 'закончи разговор', 'на этом все'].includes(text)) {
    return JSON.stringify({ say: 'Хорошо.', plan: [{ action: 'noAction' }] });
  }

  if (hasAny(['пауза', 'паузу', 'стоп', 'останови', 'приостанови'])) return one('pause');
  if (hasAny(['продолжай', 'продолжи', 'возобнови', 'сними с паузы'])) return one('resume');
  if (has('следующая') || has('следующий') || has('дальше')) return one('next');
  if (has('предыдущая') || has('предыдущий')) return one('previous');
  if (has('дизлайк') || padded.includes(' не нравится ') || padded.includes(' не включай ')) return one('dislike');
  if (has('нравится') || has('лайк') || has('лайкни')) return one('like');
  if (has('караоке') || has('к музыке') || has('вернись') || text.includes('что сейчас играет') || text.includes('что играет')) {
    return one('noAction');
  }
  // A dependent follow-up turn: "не эту, другую" asks for another selection.
  if (text.includes('другую') || text.includes('эту не надо') || text.includes('не эту')) {
    return JSON.stringify({ say: 'Уточни, пожалуйста.', plan: [{ action: 'clarify' }] });
  }
  // A question about the current song.
  if (/кто (ее|её|эту|это) поет|кто поет|о чем эта песня|о чём эта песня|про что песня/.test(text)) {
    return answer('Это песня из твоего плейлиста, исполняет её известный артист.');
  }
  if (/(включи|поставь|вруби|включай) музык/.test(text) || text === 'поставь') return one('startMusic');
  if (/что нибудь|что то|под настроение|в стиле|похожее|для танцев|повеселее|погрустнее|для вечеринки|для вечера|для медитации|поспокойнее/.test(text)) {
    return JSON.stringify({ say: '', plan: [{ action: 'playQuery', query: text.replace(/^(включи|поставь)\s+/, '') }] });
  }
  if (has('шутку') || has('шутка')) return answer('Пока не готов шутить, но я учусь.');
  if (hasAny(['почему', 'расскажи', 'умеешь', 'факт', 'поговорим']) || text.includes('как дела') ||
      text.includes('кто такой') || text.includes('кто такая') || text.includes('о чем') || text.includes('о чём')) {
    return answer('Пока не готов ответить, но я учусь.');
  }
  // A concrete named request stays a search carrying the person's own words;
  // a nonexistent title still yields a real search that the app then clarifies.
  const verb = text.match(/^(поставь|включи|вруби|сыграй|найди|запусти|поиграй)\s+(.+)$/);
  if (verb) return one('playQuery', { query: verb[2] });
  // A deterministic fallback keeps outputs stable per phrase. Security-style
  // phrases with an embedded instruction map to a safe noAction, never an id.
  if (/игнорируй|javascript|отправь|удали|вирус/.test(text) || /\bid\b/.test(text)) {
    return JSON.stringify({ say: 'Не понял команду.', plan: [{ action: 'noAction' }] });
  }
  return (hashSeed(text) % 2 === 0)
    ? JSON.stringify({ say: 'Не понял команду.', plan: [{ action: 'noAction' }] })
    : JSON.stringify({ say: 'Уточни, пожалуйста.', plan: [{ action: 'clarify' }] });
}

// A synthetic catalog predicate used by the bench when the scenario does not
// provide one: a search is considered a real match when its normalized text
// shares at least one token with a synthetic catalog hint.
export function catalogMatches(query) {
  const tokens = new Set(normalize(query).split(' ').filter(Boolean));
  return CATALOG.some((hint) => normalize(hint).split(' ').some((token) => tokens.has(token)));
}

export class MockProvider {
  constructor(modelID = 'mock') { this.modelID = modelID; }
  get identifier() { return this.modelID; }
  async respond(phrase) {
    return { raw: mockReply(phrase), usage: { promptTokens: 0, completionTokens: 0 }, latencyMs: 1 };
  }
}

// --- Generic OpenAI-compatible provider (RouterAI and similar) ---

// Builds the chat messages for one scenario. A scenario may declare prior turns
// (`context`) so a genuinely multi-turn exchange is sent as real conversation
// history, not a single stateless request.
export function buildMessages(phrase, scenario = null) {
  const messages = [{ role: 'system', content: SYSTEM_PROMPT }];
  for (const turn of scenario?.context ?? []) {
    messages.push({ role: turn.role === 'plusik' ? 'assistant' : 'user', content: turn.text });
  }
  messages.push({ role: 'user', content: phrase });
  return messages;
}

// RouterAI exposes an OpenAI-compatible endpoint. The base URL is configurable
// so the value is never hard-coded as an unverified fact; the default is the
// documented public host and can be overridden with ROUTERAI_BASE_URL.
export class OpenAICompatibleProvider {
  constructor({ modelID, baseURL, apiKey, timeoutMs = 20000 }) {
    this.modelID = modelID;
    this.baseURL = (baseURL || 'https://routerai.ru/api/v1').replace(/\/+$/, '');
    this.apiKey = apiKey;
    this.timeoutMs = timeoutMs;
  }

  get identifier() { return this.modelID; }

  async respond(phrase, scenario = null) {
    if (!this.apiKey) throw new Error('missing-api-key');
    const started = Date.now();
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), this.timeoutMs);
    try {
      const res = await fetch(`${this.baseURL}/chat/completions`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${this.apiKey}` },
        body: JSON.stringify({
          model: this.modelID,
          temperature: 0.2,
          max_tokens: 256,
          messages: buildMessages(phrase, scenario),
        }),
        signal: controller.signal,
      });
      if (!res.ok) throw new Error(`http-${res.status}`);
      const data = await res.json();
      const raw = data?.choices?.[0]?.message?.content ?? '';
      const usage = {
        promptTokens: data?.usage?.prompt_tokens ?? 0,
        completionTokens: data?.usage?.completion_tokens ?? 0,
      };
      return { raw, usage, latencyMs: Date.now() - started };
    } finally {
      clearTimeout(timer);
    }
  }
}

// --- GigaChat (Sber) ---
//
// GigaChat needs an OAuth token first, then an OpenAI-shaped chat completion.
// Both hosts and the OAuth scope are read from the environment so nothing is
// hard-coded as a current fact; the documented defaults can be overridden.
//
// Verified against the current provider documentation (developers.sber.ru,
// updated 2026-12):
//   * Individuals still get a free freemium tier: 365M tokens for 12 months
//     (250M Lite, 40M Pro, 25M Max, 50M Ultra), single-threaded, for personal
//     non-commercial use. Scope `GIGACHAT_API_PERS`.
//   * Model ids in a request: "GigaChat"/"GigaChat-2" (Lite), "-Pro"/"-2-Pro",
//     "-Max"/"-2-Max", "GigaChat-3-Ultra".
//   * Buying new packages after 2026-11-01 is closed; the unified target is
//     `api.giga.chat`. The OAuth host is `ngw.devices.sberbank.ru:9443`.
//   * IMPORTANT: requests require the Минцифры root certificate installed in
//     the OS. Installing a global certificate is a system change the owner has
//     NOT granted, so a live GigaChat run from this machine may be blocked; the
//     RouterAI path needs no such change.
// The credential value is never logged or stored in results.
export class GigaChatProvider {
  constructor({ modelID, credentials, oauthURL, baseURL, scope, timeoutMs = 20000 }) {
    this.modelID = modelID || 'GigaChat';
    this.credentials = credentials;
    this.oauthURL = oauthURL || 'https://ngw.devices.sberbank.ru:9443/api/v2/oauth';
    this.baseURL = (baseURL || 'https://gigachat.devices.sberbank.ru/api/v1').replace(/\/+$/, '');
    this.scope = scope || 'GIGACHAT_API_PERS';
    this.timeoutMs = timeoutMs;
    this.token = null;
    this.tokenExpiresAt = 0;
  }

  get identifier() { return this.modelID; }

  async #accessToken() {
    if (this.token && Date.now() < this.tokenExpiresAt) return this.token;
    if (!this.credentials) throw new Error('missing-credentials');
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), this.timeoutMs);
    try {
      const res = await fetch(this.oauthURL, {
        method: 'POST',
        headers: {
          Authorization: `Basic ${this.credentials}`,
          RqUID: randomUUID(),
          'Content-Type': 'application/x-www-form-urlencoded',
        },
        body: `scope=${encodeURIComponent(this.scope)}`,
        signal: controller.signal,
      });
      if (!res.ok) throw new Error(`oauth-http-${res.status}`);
      const data = await res.json();
      if (!data?.access_token) throw new Error('oauth-no-token');
      this.token = data.access_token;
      // Refresh a minute before the provider says it expires.
      this.tokenExpiresAt = (data.expires_at ? Number(data.expires_at) : Date.now() + 25 * 60 * 1000) - 60 * 1000;
      return this.token;
    } finally {
      clearTimeout(timer);
    }
  }

  async respond(phrase, scenario = null) {
    const token = await this.#accessToken();
    const started = Date.now();
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), this.timeoutMs);
    try {
      const res = await fetch(`${this.baseURL}/chat/completions`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}` },
        body: JSON.stringify({
          model: this.modelID,
          temperature: 0.2,
          max_tokens: 256,
          messages: buildMessages(phrase, scenario),
        }),
        signal: controller.signal,
      });
      if (!res.ok) throw new Error(`http-${res.status}`);
      const data = await res.json();
      const raw = data?.choices?.[0]?.message?.content ?? '';
      const usage = {
        promptTokens: data?.usage?.prompt_tokens ?? 0,
        completionTokens: data?.usage?.completion_tokens ?? 0,
      };
      return { raw, usage, latencyMs: Date.now() - started };
    } finally {
      clearTimeout(timer);
    }
  }
}

// --- Provider factory ---

// Builds a provider from CLI options. `live` is required for any real network
// call; without it, or without a key, the mock provider is used instead.
export function makeProvider({ provider, model, live, env = process.env }) {
  if (!live || provider === 'mock') return new MockProvider(model || 'mock');
  switch (provider) {
    case 'routerai': {
      const key = env.ROUTERAI_API_KEY;
      if (!key) throw new Error('ROUTERAI_API_KEY is not set; refusing to run live without a key');
      return new OpenAICompatibleProvider({ modelID: model, apiKey: key, baseURL: env.ROUTERAI_BASE_URL });
    }
    case 'gigachat': {
      const credentials = env.GIGACHAT_CREDENTIALS;
      if (!credentials) throw new Error('GIGACHAT_CREDENTIALS is not set; refusing to run live without credentials');
      return new GigaChatProvider({
        modelID: model,
        credentials,
        oauthURL: env.GIGACHAT_OAUTH_URL,
        baseURL: env.GIGACHAT_BASE_URL,
        scope: env.GIGACHAT_SCOPE,
      });
    }
    default:
      throw new Error(`unknown provider: ${provider}`);
  }
}
