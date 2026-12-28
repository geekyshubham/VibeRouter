/* ============================================================================
   fixtures — the made-up data behind the pretend backend. Every name, key and
   number is invented. `fixture(scale)` returns plain data that a test may
   change; mock.mjs turns it into answers.
     normal  4 accounts, one of each kind of trouble (the default)
     large   20 accounts over 7 providers in every quota state, 320 models
     empty   just installed: no accounts, no models, no usage
     pi      a Raspberry Pi: linux, no desktop app, reached over the network
     live    what a real installation taught us: refusals (429) while no limit
             is used up, files that only hold API keys, keys with limits of their
             own, and the names providers give their limits
   ========================================================================== */
export const ORIGIN = 'http://localhost:58318';
export const CLIENT = 'http://localhost:58317';
/** The same console opened from another device. Use it with the pi fixture. */
export const REMOTE_ORIGIN = 'https://pi.example.ts.net';

const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;
/** An RFC 3339 time, some milliseconds from now. */
export const at = (offset = 0) => new Date(Date.now() + offset).toISOString().replace(/\.\d+Z$/, 'Z');
export const localDay = (offset = 0) => {
  const d = new Date();
  d.setDate(d.getDate() + offset);
  return [d.getFullYear(), String(d.getMonth() + 1).padStart(2, '0'), String(d.getDate()).padStart(2, '0')].join('-');
};

/* --------------------------------------------------------------- ACCOUNTS */

/** The last 20 windows of 10 minutes, oldest first. `shape` gives answered requests, `fails` failed ones, per window. */
function buckets(shape, fails) {
  const end = Math.floor(Date.now() / (10 * MINUTE)) * 10 * MINUTE + 10 * MINUTE;
  const hhmm = (t) => new Date(t).toTimeString().slice(0, 5);
  return Array.from({ length: 20 }, (_, i) => {
    const from = end - (20 - i) * 10 * MINUTE;
    return { time: `${hhmm(from)}-${hhmm(from + 10 * MINUTE)}`, success: shape(i), failed: fails(i) };
  });
}
const steady = (n) => (i) => (i % 3 ? n : 0);
const some = (n) => (i) => (i % 7 === 5 ? n : 0);
/** A morning of work: quiet, a pause, then busy. */
const DAYSHAPE = [18, 30, 42, 36, 22, 0, 12, 55, 70, 62, 48, 33, 80, 95, 76, 60, 44, 52, 66, 40];
const busy = (share) => (i) => Math.round(DAYSHAPE[i] * share);

export function account(name, provider, label, { answered = steady(6), refused = some(2), earlier = 120, ...extra } = {}) {
  const changed = at(-12 * MINUTE);
  const recent = buckets(answered, refused);
  const sum = (key) => recent.reduce((n, b) => n + b[key], 0);
  return {
    auth_index: name, id: name, name, label, provider, type: provider, path: `/Users/example/.cli-proxy-api/${name}`, email: /@/.test(label) ? label : '',
    status: 'active', status_message: '', disabled: false, unavailable: false, size: 900, source: 'file', runtime_only: false, can_refresh: true,
    created_at: at(-40 * DAY), updated_at: changed, modtime: changed,
    // Since the start: the recent windows and what came before them.
    success: sum('success') + (sum('success') ? earlier : 0), failed: sum('failed') + (sum('failed') ? 2 : 0), recent_requests: recent, ...extra,
  };
}
const quiet = { answered: () => 0, refused: () => 0 };
const EXPIRED = { status: 'error', unavailable: true, status_message: '{"error":{"message":"invalid_grant","type":"authentication_error"}}' };
const EXHAUSTED = { status: 'error', unavailable: true, status_message: '{"code":429,"status":"RESOURCE_EXHAUSTED quota"}' };
const OFF = { disabled: true, status: 'disabled' };

/* ----------------------------------------------------------------- LIMITS */

export const limit = (id, label, used_percent, resetsIn, extra = {}) => ({
  id, label, unit: 'percent', used_percent, used: null, total: null, period_minutes: { five_hour: 300, weekly: 10_080, monthly: 43_200 }[id] ?? null,
  resets_at: resetsIn == null ? null : at(resetsIn), runs_out_at: null, optional: false, note: '', ...extra,
});
const creditsLimit = (used, total, resetsIn) => limit('credits', 'Credits', (used / total) * 100, resetsIn, { unit: 'credits', used, total, period_minutes: 43_200 });

export function quotaOf(file, plan, windows, extra = {}) {
  const top = windows.filter((w) => !w.optional).sort((a, b) => (b.used_percent ?? 0) - (a.used_percent ?? 0))[0];
  return {
    auth_index: file.auth_index, name: file.name, provider: file.provider, state: 'ok', message: '', checked_at: at(-2 * MINUTE), next_check_at: at(3 * MINUTE),
    plan: plan ? { type: plan.toLowerCase().split(' ')[0], label: plan } : null,
    headline: top ? { group_id: '', window_id: top.id } : null, windows, groups: [], saved_resets: null, ...extra,
  };
}
const NO_NUMBERS = { headline: null, checked_at: null };

/* ----------------------------------------------------------------- MODELS */

export const model = (id, providers, extra = {}) => ({
  id, display_name: '', owned_by: providers[0], providers, available: 2, disabled: false, priority: 0, prioritized: false, ...extra,
});

const rates = (input, output, extra = {}) => ({
  input, output, cache_read: input / 10, cache_write: input * 1.25, cache_write_1h: input * 2, from: 'feed', ...extra,
});
const PRICES = [
  [/opus/, rates(4, 20)],
  [/sonnet/, rates(2, 10)],
  [/haiku/, rates(0.1, 0.5, { tiers: [{ above_prompt_tokens: 100_000, input: 0.5, output: 2.5, cache_read: 0.05, cache_write: 0.625, cache_write_1h: 1 }] })],
  [/^gpt/, rates(2, 10, { cache_write: null, cache_write_1h: null, from: 'builtin' })],
  [/^gemini/, rates(0.3, 2.5, { cache_write: null, cache_write_1h: null })],
  [/^grok/, rates(3, 15, { cache_write: null, cache_write_1h: null })],
  [/^glm|^kimi/, rates(0.6, 2.2, { cache_write: null, cache_write_1h: null })],
  [/free$|-model-7$/, { input: 0, output: 0, cache_read: 0, cache_write: null, cache_write_1h: null, from: 'free' }],
  [/-model-/, rates(0.075, 0.3, { cache_write: null, cache_write_1h: null })],
];
/** Prices for a catalog. What matches nothing has no price, such as aion-2.0. */
export function pricingFor(models) {
  const found = models.map((m) => [m.id, PRICES.find(([re]) => re.test(m.id))?.[1]]);
  return {
    currency: 'USD', per_tokens: 1_000_000, auto_update: true, updated_at: at(-4 * HOUR), source: { name: 'models.dev', url: 'https://models.dev' },
    builtin_checked_on: '2026-12-22', error: '', models: Object.fromEntries(found.filter(([, p]) => p)), unpriced: found.filter(([, p]) => !p).map(([id]) => id),
  };
}

/* ------------------------------------------------------------------ USAGE */

/** One day in the shape of GET /usage-daily: $17.54, 2.4M tokens, 162 requests. */
export function usageDay(date, days) {
  const row = (providerID, providerName, name, totalVolume, estimatedCostUSD, requestCount, volumeUnit = 'tokens') => ({
    providerID, providerName, model: name, totalVolume, volumeUnit, estimatedCostUSD, requestCount,
  });
  const known = days.includes(date);
  const models = known
    ? [
        row('claude', 'Claude', 'claude-opus-5-5', 1_200_000, 12.5, 80),
        row('claude', 'Claude', 'claude-sonnet-5-5', 800_000, 3.25, 60),
        row('codex', 'Codex', 'gpt-6-sol', 400_000, 1.75, 20),
        row('kiro', 'Kiro CLI', '=claude, "quoted"', 1500, 0.04, 2, 'credits'),
      ]
    : [];
  return {
    date, totalTokens: known ? 2_400_000 : 0, totalEstimatedTokens: known ? 5000 : 0, totalCostUSD: known ? 17.54 : 0, totalRequests: known ? 162 : 0, models,
    providers: known
      ? [
          { providerID: 'claude', providerName: 'Claude', totalVolume: 2_000_000, volumeUnit: 'tokens', estimatedCostUSD: 15.75, requestCount: 140, fidelity: 'exact', costShare: 0.9 },
          { providerID: 'codex', providerName: 'Codex', totalVolume: 400_000, volumeUnit: 'tokens', estimatedCostUSD: 1.75, requestCount: 20, fidelity: 'exact', costShare: 0.1 },
        ]
      : [],
    caveats: [], empty: !known, availableDays: days, earliestDay: days[0], latestDay: days[days.length - 1],
  };
}

/** The latest requests, newest first; one in nine failed. */
function requestLog(accounts, models, count) {
  const on = accounts.filter((a) => !a.disabled);
  if (!on.length) return [];
  const reasons = ['limit', 'sign_in', 'provider_down', 'refused', 'not_found', 'other'];
  return Array.from({ length: count }, (_, i) => {
    const a = on[i % on.length];
    const own = models.filter((m) => m.providers.includes(a.provider));
    const id = (own[i % (own.length || 1)] ?? models[0]).id;
    const ok = i % 9 !== 4;
    const reason = reasons[Math.floor(i / 9) % reasons.length];
    const status = { limit: 429, sign_in: 401, provider_down: 503, refused: 400, not_found: 404, other: 418 }[reason];
    return {
      id: 2000 - i, at: at(-(12_000 + i * 47_000)), provider: a.provider, account: { name: a.name, label: a.label }, model: id, requested_model: id, ok,
      status: ok ? 200 : status, latency_ms: 900 + ((i * 1373) % 9000), ttft_ms: 300 + ((i * 211) % 900),
      tokens: ok ? { input: 1200 + i * 37, cache_read: 88_000, cache_write: 900, output: 640 + i * 11 } : { input: 0, cache_read: 0, cache_write: 0, output: 0 },
      cost_usd: ok ? (/aion/.test(id) ? null : 0.04 + (i % 5) * 0.03) : 0, ...(ok ? {} : { reason }),
    };
  });
}

/* --------------------------------------------------------------- FORECAST */

function pool(title, left, resetIn, leftAfter, pace) {
  const steps = (n, every, value) => Array.from({ length: n }, (_, i) => [at(every(i)), Math.max(0, Math.round(value(i) * 10) / 10)]);
  const hours = pace ? left / pace : null;
  return {
    title, left_percent: left, next_reset: { at: at(resetIn), left_after: leftAfter }, pace_percent_per_hour: pace, empty_at: hours && hours < 168 ? at(hours * HOUR) : null,
    history: steps(25, (i) => (i - 24) * 2 * HOUR, (i) => Math.min(100, left + (24 - i) * 2 * (pace ?? 0) * (1 + Math.sin(i) / 8))),
    projection: pace ? steps(8, (i) => (i * Math.min(hours, 168) * HOUR) / 7, (i) => left - (i * Math.min(hours, 168) * pace) / 7) : [],
  };
}

/* --------------------------------------------------------------- PROVIDER STATUS */

const service = (id, name, covers, extra = {}) => ({
  id, name, covers, level: 'ok', summary: 'All systems operational', method: 'status_page', page_url: `https://status.${id}.example`, incidents: [], ...extra,
});

/* --------------------------------------------------------------- THE SETS */

const DAYS = [localDay(-9), localDay(-2), localDay(-1), localDay()];

function base() {
  return {
    client: { client_base_url: CLIENT, client_port_ok: true, version: '1.5.0', platform: 'darwin', public_base_url: '', hostname: 'example-mac', started_at: at(-11 * HOUR), app: 'mac' },
    compat: [{ name: 'opencode-go', 'base-url': 'https://api.example.com/v1', disabled: false, 'api-key-entries': [{ 'api-key': 'example-provider-key-0001' }], models: [{ name: 'glm-5.3-flash', alias: 'glm-5.3-flash' }] }],
    services: [service('anthropic', 'Anthropic', ['claude']), service('openai', 'OpenAI', ['codex']), service('google', 'Google', ['antigravity', 'gemini-cli'])],
    settings: { usage_recording: true, usage_keep_days: 400, usage_bytes: 183_000, limits_refresh_minutes: 5, status_refresh_minutes: 10, prices_auto_update: true, auto_start_codex: false, auto_start_wait_minutes: 3 },
    days: [...DAYS],
    /** What GET /usage/summary?source=device knows. */
    deviceDays: [localDay(-12), ...DAYS],
  };
}

function normal() {
  const accounts = [
    account('claude-one@example.com.json', 'claude', 'one@example.com'),
    account('claude-two@example.com.json', 'claude', 'two@example.com', EXPIRED),
    account('codex-team@example.com.json', 'codex', 'team@example.com', { ...EXHAUSTED, can_refresh: false }),
    account('antigravity-dev@example.com.json', 'antigravity', 'dev@example.com', { ...OFF, ...quiet }),
  ];
  const models = [
    model('aion-2.0', ['openrouter']),
    model('claude-opus-5-5', ['claude', 'antigravity'], { display_name: 'Claude Opus 5.5' }),
    model('claude-opus-4-1-20250805', ['claude'], { disabled: true }),
    model('claude-sonnet-5-5', ['claude'], { display_name: 'Claude Sonnet 5.5' }),
    model('claude-sonnet-5', ['claude'], { display_name: 'Claude Sonnet 5' }),
    model('gemini-3.8-flash-high', ['antigravity'], { available: 0 }),
    model('glm-5.3-flash', ['opencode-go']),
    model('gpt-6-sol', ['codex'], { display_name: 'GPT 6.0 Sol' }),
    model('gpt-5.5', ['codex']),
    model('kiro/claude-opus-5.5', ['claude']),
    ...Array.from({ length: 30 }, (_, i) => model(`example-model-${i + 1}`, ['openrouter'], { disabled: i % 4 === 0 })),
  ];
  const [one, two, team, dev] = accounts;
  return {
    ...base(),
    accounts,
    models,
    chain: ['gpt-6-sol', 'glm-5.3-flash', 'gemini-3.8-flash-high'],
    quota: [
      quotaOf(one, 'Max 20x', [
        limit('five_hour', '5-hour', 91.2, 72 * MINUTE, { runs_out_at: at(35 * MINUTE) }),
        limit('weekly', 'Weekly', 47, 4 * DAY),
        limit('extra', 'Extra usage', 12, null, { unit: 'usd', used: 6, total: 50, optional: true }),
      ], { saved_resets: { available: 2, usable_now: true, next_expires_at: at(7 * DAY), use_url: 'https://claude.ai/settings/usage' } }),
      quotaOf(two, 'Max 5x', [], { ...NO_NUMBERS, state: 'needs_sign_in', message: 'This sign-in has ended.' }),
      quotaOf(team, 'ChatGPT Business', [limit('five_hour', '5-hour', 12, 4 * HOUR), limit('weekly', 'Weekly', 100, 3 * DAY)]),
      quotaOf(dev, null, [], { ...NO_NUMBERS, state: 'off' }),
    ],
    forecast: [
      { provider: 'claude', accounts: 2, not_counted: { needs_sign_in: 1 }, short: pool('5-hour', 9, 72 * MINUTE, 100, null), long: pool('Weekly', 53, 4 * DAY, 100, 0.7) },
      { provider: 'codex', accounts: 1, not_counted: {}, short: pool('5-hour', 88, 4 * HOUR, 100, null), long: null },
    ],
  };
}

function large() {
  const people = [
    ['claude', 'claude-billing@example.com.json', 'billing@example.com', { nickname: 'Billing', answered: busy(0.18) }],
    ['claude', 'claude-research@example.com.json', 'research@example.com', { nickname: 'Research', ...EXPIRED, answered: () => 0, refused: some(1) }],
    ['claude', 'claude-sam@example.com.json', 'sam@example.com', { answered: busy(0.12) }],
    ['claude', 'claude-ops@example.com.json', 'ops@example.com', { ...OFF, ...quiet }],
    ['claude', 'claude-a-rather-long-address-for-one-person@engineering.example.com.json', 'a-rather-long-address-for-one-person@engineering.example.com', { answered: busy(0.08) }],
    ['claude', 'claude-night@example.com.json', 'night@example.com', { nickname: 'Night shift', answered: busy(0.05), refused: () => 0 }],
    ['codex', 'codex-platform@example.com.json', 'platform@example.com', { nickname: 'Platform team', ...EXHAUSTED, answered: busy(0.1) }],
    ['codex', 'codex-personal@example.com.json', 'personal@example.com', { nickname: 'Personal', answered: busy(0.12) }],
    ['codex', 'codex-spare@example.com.json', 'spare@example.com', { ...OFF, ...quiet }],
    ['codex', 'codex-new@example.com.json', 'new@example.com', { ...quiet }],
    ['kiro', 'kiro-aws@example.com.json', 'aws@example.com', { nickname: 'AWS work', answered: busy(0.09) }],
    ['kiro', 'kiro-github@example.com.json', 'github@example.com', { answered: busy(0.05), refused: () => 0 }],
    ['kiro', 'kiro-idc@example.com.json', 'idc@example.com', { status: 'error', unavailable: true, status_message: 'upstream unavailable', answered: () => 0, next_retry_after: at(9 * MINUTE) }],
    ['antigravity', 'antigravity-dev@example.com.json', 'dev@example.com', { nickname: 'Dev', answered: busy(0.06) }],
    ['antigravity', 'antigravity-qa@example.com.json', 'qa@example.com', { answered: busy(0.03), refused: () => 0 }],
    ['antigravity', 'antigravity-design@example.com.json', 'design@example.com', { ...quiet }],
    ['gemini-cli', 'gemini-cli-lab@example.com.json', 'lab@example.com', { answered: busy(0.03), refused: () => 0 }],
    ['xai', 'xai-team@example.com.json', 'grok@example.com', { answered: busy(0.04), refused: () => 0 }],
    ['kimi', 'kimi-one.json', 'kimi-one', { answered: busy(0.02), refused: () => 0 }],
    ['kimi', 'kimi-two.json', 'kimi-two', { ...OFF, ...quiet }],
  ];
  const accounts = people.map(([provider, file, label, extra]) => account(file, provider, label, extra));
  const of = Object.fromEntries(accounts.map((a) => [a.label.split('@')[0], a]));
  const five = (used, resetsIn, extra) => limit('five_hour', '5-hour', used, resetsIn, extra);
  const week = (used, resetsIn, extra) => limit('weekly', 'Weekly', used, resetsIn, extra);
  const quota = [
    quotaOf(of.billing, 'Max 20x', [five(91.2, 72 * MINUTE, { runs_out_at: at(35 * MINUTE) }), week(47, 4 * DAY)], {
      saved_resets: { available: 2, usable_now: true, next_expires_at: at(7 * DAY), use_url: 'https://claude.ai/settings/usage' },
    }),
    quotaOf(of.research, 'Max 20x', [], { ...NO_NUMBERS, state: 'needs_sign_in', message: 'This sign-in has ended.' }),
    quotaOf(of.sam, 'Max 5x', [five(34, 160 * MINUTE), week(61, 5 * DAY), limit('weekly_opus', 'Weekly Opus', 72, 5 * DAY, { period_minutes: 10_080 }), limit('extra', 'Extra usage', 12, null, { unit: 'usd', used: 6, total: 50, optional: true })]),
    quotaOf(of.ops, 'Pro', [], { ...NO_NUMBERS, state: 'off' }),
    quotaOf(of['a-rather-long-address-for-one-person'], 'Team', [five(18, 3 * HOUR), week(88, 30 * HOUR, { runs_out_at: at(21 * HOUR) })], {
      state: 'stale', message: 'Claude did not answer.', checked_at: at(-40 * MINUTE),
    }),
    quotaOf(of.night, 'Pro', [five(3, -10 * MINUTE), week(22, 6 * DAY)]),
    quotaOf(of.platform, 'ChatGPT Business', [five(12, 4 * HOUR), week(100, 3 * DAY)], {
      groups: [
        { id: 'ws_1', title: 'ChatGPT Business · Acme', subtitle: '', message: '', windows: [five(12, 4 * HOUR), week(100, 3 * DAY)] },
        { id: 'ws_2', title: 'ChatGPT Plus · Personal', subtitle: '', message: 'This workspace could not be read.', windows: [] },
      ],
      windows: [], headline: { group_id: 'ws_1', window_id: 'weekly' },
    }),
    quotaOf(of.personal, 'ChatGPT Pro', [five(0, 5 * HOUR), week(82, 3 * DAY)], { start: { can_start: true, auto_at: null, last: null } }),
    quotaOf(of.spare, 'ChatGPT Plus', [], { ...NO_NUMBERS, state: 'off' }),
    quotaOf(of.new, null, [], { ...NO_NUMBERS, state: 'checking' }),
    quotaOf(of.aws, 'Kiro Power', [creditsLimit(3880, 10_000, 4 * DAY)]),
    quotaOf(of.github, 'Kiro Pro', [creditsLimit(640, 1000, 4 * DAY)]),
    quotaOf(of.idc, null, [], { ...NO_NUMBERS, state: 'error', message: 'Kiro could not be reached.' }),
    quotaOf(of.dev, 'Google AI Ultra', [], {
      groups: [
        { id: 'gemini', title: 'Gemini models', subtitle: '', message: '', windows: [five(8, 5 * HOUR), week(41, 2 * DAY)] },
        { id: 'claude', title: 'Claude models', subtitle: '', message: '', windows: [five(0, 5 * HOUR), week(29, 2 * DAY)] },
      ],
      headline: { group_id: 'gemini', window_id: 'weekly' },
    }),
    quotaOf(of.qa, 'Google AI Pro', [week(29, 2 * DAY)]),
    quotaOf(of.design, null, [], { ...NO_NUMBERS, state: 'no_limits' }),
    quotaOf(of.lab, 'Free', [limit('daily', 'Daily', 55, 9 * HOUR, { period_minutes: 1440 })]),
    quotaOf(of.grok, 'SuperGrok', [limit('monthly', 'Monthly', 16, 12 * DAY)]),
    quotaOf(of['kimi-one'], null, [], { ...NO_NUMBERS, state: 'unsupported' }),
    quotaOf(of['kimi-two'], null, [], { ...NO_NUMBERS, state: 'off' }),
  ];

  const many = (n, make) => Array.from({ length: n }, (_, i) => make(i));
  const models = [
    ...['claude-opus-5-6', 'claude-opus-5-5', 'claude-sonnet-5-6', 'claude-sonnet-5-5', 'claude-haiku-5-5'].map((id, i) => model(id, i < 4 ? ['claude', 'antigravity'] : ['claude'], { available: 4 })),
    ...many(7, (i) => model(`claude-sonnet-4-${i + 1}`, ['claude'], { available: 4, disabled: i > 4 })),
    ...['gpt-6-sol', 'gpt-6-sol-mini', 'gpt-5.5', 'gpt-5.5-codex', 'gpt-5.4', 'gpt-5.3', 'gpt-5.2', 'gpt-5.1'].map((id) => model(id, ['codex'], { available: 2 })),
    ...many(14, (i) => model(`gemini-3.${i}-flash-high`, ['antigravity'], { available: 2 })),
    ...many(10, (i) => model(`gemini-2.${i}-pro`, ['gemini-cli'], { available: 1 })),
    ...many(5, (i) => model(`grok-4-${i + 2}`, ['xai'], { available: 1 })),
    ...many(4, (i) => model(`kimi-k${i + 2}`, ['kimi'], { available: 1 })),
    ...many(11, (i) => model(`kiro/claude-sonnet-4.${i}`, ['claude'], { available: 2 })),
    ...many(16, (i) => model(`glm-5.${i}-flash`, ['opencode-go'], { available: 1 })),
    ...many(240, (i) => model(i === 0 ? 'aion-2.0' : i === 1 ? 'vendor-0/example-coder:free' : `vendor-${i % 24}/example-model-${i}`, ['openrouter'], { available: i % 40 === 5 ? 0 : 1, disabled: i % 7 === 3 })),
  ];
  return {
    ...base(),
    accounts,
    models,
    chain: ['gpt-6-sol', 'glm-5.3-flash', 'gemini-3.8-flash-high'],
    quota,
    compat: [
      ...base().compat,
      { name: 'openrouter', 'base-url': 'https://openrouter.ai/api/v1', disabled: false, 'api-key-entries': [{ 'api-key': 'example-provider-key-0002' }, { 'api-key': 'example-provider-key-0003' }], models: many(240, (i) => ({ name: `m${i}`, alias: `m${i}` })) },
    ],
    services: [
      service('anthropic', 'Anthropic', ['claude'], {
        level: 'minor', summary: 'Elevated errors on Opus',
        incidents: [{ id: 'x1', name: 'Elevated errors on Opus', status: 'Investigating', url: 'https://status.anthropic.example/incidents/x1', updated_at: at(-25 * MINUTE) }],
      }),
      service('openai', 'OpenAI', ['codex']),
      service('google', 'Google', ['antigravity', 'gemini-cli']),
      service('xai', 'xAI', ['xai'], { method: 'probe', summary: 'Reachable' }),
    ],
    forecast: [
      { provider: 'claude', accounts: 4, not_counted: { needs_sign_in: 1 }, short: pool('5-hour', 54, 134 * MINUTE, 78, null), long: pool('Weekly', 46, 30 * HOUR, 70, 1.4) },
      { provider: 'codex', accounts: 2, not_counted: {}, short: pool('5-hour', 83, 3 * HOUR, 95, null), long: pool('Weekly', 9, 3 * DAY, 100, 0) },
      { provider: 'kiro', accounts: 2, not_counted: { error: 1 }, short: null, long: pool('Credits', 59, 4 * DAY, 100, 0.2) },
      { provider: 'antigravity', accounts: 2, not_counted: {}, short: null, long: pool('Weekly', 65, 2 * DAY, 100, null) },
    ],
  };
}

/** The provider refused with 429, `ago` before now, and is tried again `again` from now. */
export const refused429 = (ago = MINUTE, again = 12 * MINUTE, message = '{"type":"error","error":{"type":"rate_limit_error","message":"Error"}}') => ({
  status: 'error', unavailable: true, status_message: message, next_retry_after: at(again), last_failure: { status: 429, at: at(-ago), retry_at: at(again), answered_since: false },
});

function live() {
  const google = ['atlas', 'birch', 'cedar', 'a-long-name-that-matters.delta', 'ember', 'fjord', 'grove', 'heron', 'iris'];
  const accounts = [
    ...google.map((n, i) => account(`antigravity-${n}@example.com.json`, 'antigravity', `${n}@example.com`, i === 0 ? { answered: (w) => Number(w === 19), refused: () => 0 } : quiet)),
    account('claude-atlas@example.com.json', 'claude', 'atlas@example.com', { answered: () => 0, refused: (w) => (w === 19 ? 2 : 0), ...refused429() }),
    account('claude-work@example.org.json', 'claude', 'work@example.org', { answered: () => 0, refused: (w) => (w === 19 ? 2 : 0), ...refused429(MINUTE, 7 * MINUTE) }),
    account('kiro-account-01.json', 'kiro', 'atlas@example.net', quiet),
    account('kiro-account-02.json', 'kiro', 'birch@example.net', { answered: (w) => Number(w === 19), refused: () => 0 }),
    account('codex-atlas@example.net.json', 'codex', 'atlas@example.net', { answered: (w) => Number(w === 19), refused: () => 0 }),
    account('codex-birch@example.net.json', 'codex', 'birch@example.net', quiet),
    account('xai-atlas@example.com.json', 'xai', 'atlas@example.com', { answered: (w) => Number(w === 19), refused: () => 0 }),
    account('github-copilot-example.json', 'github-copilot', 'example-user', quiet),
    ...['opencode-go-1', 'opencode-go-2', 'experientiallabs-1'].map((n) => account(`${n}.json`, 'openai-compat', 'openai-compat', quiet)),
  ];
  const of = (name) => accounts.find((a) => a.name.startsWith(name));
  const pool = (name, five, weekly) => [
    ...(five === null ? [] : [limit(`${name}-five`, `${name} · Five Hour Limit`, five, 3 * HOUR, { period_minutes: 300 })]),
    limit(`${name}-week`, `${name} · Weekly Limit`, weekly, 2 * DAY, { period_minutes: 10_080 }),
  ];
  const antigravity = (n, five, weekly, more) =>
    quotaOf(of(`antigravity-${n}@`), more ? 'Google AI Pro' : 'Starter', [], {
      groups: [
        { id: 'gemini', title: 'Gemini Models', subtitle: '', message: '', windows: pool('Gemini', five, weekly) },
        ...(more ? [{ id: 'other', title: 'Claude and GPT models', subtitle: '', message: '', windows: pool('Claude/GPT', 0, 4) }] : []),
      ],
      headline: { group_id: 'gemini', window_id: 'Gemini-week' },
    });
  /** Two keys share the name of their provider. */
  const key = (index, provider, plan, windows) => quotaOf({ auth_index: index, name: provider, provider }, plan, windows);
  const month = (used) => limit('monthly', 'Monthly', used, 20 * DAY);
  return {
    ...base(),
    client: { ...base().client, platform: 'linux', app: 'none', hostname: 'raspberrypi', version: '1.3.4-109-gd3bfcfc' },
    accounts,
    models: [
      ...['claude-sonnet-5-6', 'claude-haiku-5-5'].map((id) => model(id, ['claude'])),
      model('gpt-6-luna', ['codex']),
      model('gemini-3-flash', ['antigravity'], { available: 6 }),
      model('grok-composer-2.5-fast', ['xai'], { available: 1 }),
      model('glm-5.3-flash', ['opencode-go']),
    ],
    chain: [],
    compat: [
      { name: 'opencode-go', 'base-url': 'https://opencode.example/zen/go/v1', disabled: false, 'api-key-entries': [{ 'api-key': 'example-provider-key-0001' }, { 'api-key': 'example-provider-key-0002' }], models: [{ name: 'glm-5.3-flash', alias: 'glm-5.3-flash' }] },
      { name: 'experientiallabs', 'base-url': 'https://api.experientiallabs.example/v1', disabled: false, 'api-key-entries': [{ 'api-key': 'example-provider-key-0003' }], models: [{ name: 'x/chat', alias: 'x/chat' }] },
    ],
    keyUsage: { 'opencode-go-1': { success: 7, failed: 0, recent_requests: buckets((w) => (w === 18 ? 4 : 0), () => 0) } },
    quota: [
      ...google.slice(0, 2).map((n) => antigravity(n, null, 100)),
      ...google.slice(2, 8).map((n, i) => antigravity(n, i * 2, 65 - i * 7, true)),
      quotaOf(of('antigravity-iris'), null, [], { ...NO_NUMBERS, state: 'error', message: 'Antigravity did not answer the limits check. VibeRouter will try again.' }),
      quotaOf(of('claude-work'), 'Team · 5x', [limit('five_hour', '5-hour', 0, null), limit('weekly', 'Weekly', 86, 21 * HOUR)]),
      quotaOf(of('claude-atlas'), 'Max 20x', [limit('weekly', 'Weekly', 33, 16 * HOUR), limit('extra', 'Extra usage', 0, null, { unit: 'usd', used: 0, total: 50, optional: true })]),
      quotaOf(of('kiro-account-01'), 'KIRO PRO+', [{ ...creditsLimit(898, 2000, 4 * DAY), label: 'KIRO PRO+ credits' }]),
      quotaOf(of('kiro-account-02'), 'KIRO PRO+', [{ ...creditsLimit(438, 2000, 4 * DAY), label: 'KIRO PRO+ credits' }]),
      ...['codex-atlas', 'codex-birch'].map((n) => quotaOf(of(n), 'ChatGPT Team', [limit('session', 'Session (5h)', 0, 4 * HOUR, { period_minutes: 300 }), limit('weekly', 'Weekly', 16, 6 * DAY)])),
      quotaOf(of('xai'), 'Grok', [limit('weekly', 'Weekly', 14, 2 * DAY)]),
      ...['github-copilot', 'opencode-go-1', 'opencode-go-2', 'experientiallabs-1'].map((n) => quotaOf(of(n), null, [], { ...NO_NUMBERS, state: 'unsupported' })),
      key('opencode-go-1', 'opencode-go', 'OpenCode Go', [limit('five_hour', '5-hour', 12, 2 * HOUR), limit('weekly', 'Weekly', 48, 3 * DAY), month(31)]),
      key('opencode-go-2', 'opencode-go', 'OpenCode Go', [limit('five_hour', '5-hour', 0, null), limit('weekly', 'Weekly', 3, 3 * DAY), month(2)]),
      key('experientiallabs-1', 'experientiallabs', 'Free tier', [limit('credits', 'Credits', 27, null, { unit: 'usd', used: 5.4, total: 20, note: 'Spent $1.10 this week' })]),
    ],
    forecast: [],
    services: [service('anthropic', 'Anthropic', ['claude'])],
  };
}

const SETS = {
  normal,
  large,
  live,
  empty: () => ({ ...base(), accounts: [], models: [], chain: [], quota: [], forecast: [], services: [], compat: [], days: [], deviceDays: [] }),
  pi: () => ({
    ...normal(),
    client: { ...base().client, platform: 'linux', app: 'none', hostname: 'raspberrypi', public_base_url: REMOTE_ORIGIN },
    deviceDays: [],
  }),
};

export function fixture(scale = 'normal') {
  const make = SETS[scale];
  if (!make) throw new Error(`No fixture named ${scale}. There are: ${Object.keys(SETS).join(', ')}.`);
  const set = make();
  // Claude refuses everything while its accounts are paused.
  const requests = requestLog(set.accounts.filter((x) => x.provider !== 'openai-compat'), set.models, 60).map((r) =>
    scale === 'live' && r.provider === 'claude' ? { ...r, ok: false, status: 429, reason: 'rate_limited', cost_usd: 0, tokens: { input: 0, cache_read: 0, cache_write: 0, output: 0 } } : scale === 'live' && r.reason === 'limit' ? { ...r, reason: 'rate_limited' } : r,
  );
  return { ...set, pricing: pricingFor(set.models), requests };
}

/* ------------------------------------------------------ USAGE, SUMMED UP */

const NOTHING = () => ({ requests: 0, failed: 0, tokens: { input: 0, cache_read: 0, cache_write: 0, output: 0, total: 0 }, estimated_tokens: 0, credits: 0, cost_usd: 0, unpriced_tokens: 0 });
/** Splits measured tokens the way coding sessions do: mostly read from the cache. */
function split(total) {
  const [cache_read, cache_write, output] = [Math.round(total * 0.8), Math.round(total * 0.03), Math.round(total * 0.03)];
  return { input: total - cache_read - cache_write - output, cache_read, cache_write, output, total };
}
function add(sum, x, share = 1) {
  for (const key of ['requests', 'failed', 'estimated_tokens', 'credits', 'unpriced_tokens']) sum[key] += Math.round(x[key] * share * 1000) / 1000;
  for (const key of Object.keys(sum.tokens)) sum.tokens[key] += Math.round(x.tokens[key] * share);
  sum.cost_usd = Math.round((sum.cost_usd + x.cost_usd * share) * 1e6) / 1e6;
  return sum;
}

/** GET /usage/summary, built from usageDay(), so both agree to the cent. */
export function usageSummary({ from, to, source = 'router', tz }, set, recording = true) {
  const days = source === 'device' ? set.deviceDays : set.days;
  const within = (a, b) => days.filter((d) => d >= a && d <= b);
  const figures = (r) => ({
    ...NOTHING(),
    requests: r.requestCount,
    failed: source === 'device' ? 0 : Math.round(r.requestCount / 40),
    tokens: r.volumeUnit === 'tokens' ? split(r.totalVolume) : NOTHING().tokens,
    estimated_tokens: r.model === 'gpt-6-sol' ? 5000 : 0,
    credits: r.volumeUnit === 'credits' ? r.totalVolume / 1000 : 0,
    cost_usd: r.estimatedCostUSD,
  });
  const rows = within(from, to).flatMap((day) => usageDay(day, days).models.map((r) => ({ day, provider: r.providerID, label: r.providerName, model: r.model, ...figures(r) })));
  const group = (keyOf, head) => {
    const sums = new Map();
    for (const r of rows) sums.set(keyOf(r), add(sums.get(keyOf(r)) ?? { ...head(r), ...NOTHING() }, r));
    return [...sums.values()].sort((a, b) => b.cost_usd - a.cost_usd);
  };
  const totals = rows.reduce((sum, r) => add(sum, r), NOTHING());

  const byDay = (day, share = 1) => ['claude', 'codex', 'kiro'].map((provider) => {
    const x = rows.filter((r) => r.day === day && r.provider === provider).reduce((sum, r) => add(sum, r), NOTHING());
    return { provider, requests: Math.round(x.requests * share), failed: Math.round(x.failed * share), total_tokens: Math.round(x.tokens.total * share), cost_usd: x.cost_usd * share };
  });
  const oneDay = from === to;
  let buckets = [];
  if (!oneDay) buckets = within(from, to).map((day) => ({ start: day, providers: byDay(day) }));
  else if (source === 'router' && rows.length) {
    // Spread over the hours so far today, or a working day.
    const hours = from === localDay() ? new Date().getHours() + 1 : 18;
    const weights = Array.from({ length: hours }, (_, i) => (hours > 8 && i < 8 ? 0 : 1 + ((i * 5) % 7)));
    const sum = weights.reduce((a, b) => a + b, 0);
    buckets = weights.flatMap((w, i) => (w ? [{ start: new Date(`${from}T${String(i).padStart(2, '0')}:00:00`).toISOString().replace('.000Z', 'Z'), providers: byDay(from, w / sum) }] : []));
  }

  // Accounts: two for Claude, and one that has been removed since for Kiro.
  const accounts = [];
  if (source === 'router') {
    const files = (provider) => set.accounts.filter((a) => a.provider === provider);
    for (const p of group((r) => r.provider, (r) => ({ provider: r.provider }))) {
      const owners = files(p.provider).slice(0, 2);
      const shares = owners.length === 2 ? [0.75, 0.25] : [1];
      shares.forEach((share, i) => {
        const a = owners[i];
        accounts.push(add({ account: a?.name ?? `${p.provider}-old@example.com.json`, provider: p.provider, label: a?.label ?? 'old@example.com', present: Boolean(a), ...NOTHING() }, p, share));
      });
    }
  }

  const length = Math.round((new Date(`${to}T12:00`) - new Date(`${from}T12:00`)) / DAY) + 1;
  const back = (day, n) => {
    const d = new Date(`${day}T12:00`);
    d.setDate(d.getDate() - n);
    return [d.getFullYear(), String(d.getMonth() + 1).padStart(2, '0'), String(d.getDate()).padStart(2, '0')].join('-');
  };
  const [pFrom, pTo] = [back(from, length), back(from, 1)];
  const before = within(pFrom, pTo).length;
  const known = (id, list) => (list.length ? [{ id, first_day: list[0], last_day: list[list.length - 1], updated_at: at(-MINUTE) }] : []);
  return {
    source, from, to, time_zone: tz ?? 'UTC', bucket: oneDay ? 'hour' : 'day', recording,
    sources: [...known('router', set.days), ...known('device', set.deviceDays)],
    totals,
    previous: { from: pFrom, to: pTo, complete: days.length > 0 && days[0] <= pFrom, requests: before * 162, total_tokens: before * 2_400_000, cost_usd: Math.round(before * 17.54 * 100) / 100 },
    buckets,
    providers: group((r) => r.provider, (r) => ({ provider: r.provider, label: r.label, fidelity: 'exact' })),
    models: group((r) => `${r.provider} ${r.model}`, (r) => ({
      provider: r.provider, model: r.model,
      price: set.pricing.models[r.model] ? { input: set.pricing.models[r.model].input, output: set.pricing.models[r.model].output } : null,
    })),
    accounts, notes: [],
  };
}
