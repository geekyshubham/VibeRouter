/* ============================================================================
   mock — a pretend VibeRouter for the UI tests. It answers inside the browser
   through Playwright routes, so no test ever reaches a real proxy: the built
   page and every API answer come from here, and anything else is aborted and
   reported. All names, keys and usage are made up.
   ========================================================================== */
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';

export const ORIGIN = 'http://localhost:58318';
export const CLIENT = 'http://localhost:58317';
export const APP_KEY = `vr-${'0123456789abcdef'.repeat(4)}`;
export const MGMT_KEY = 'test-management-key';
const TOKEN = 'vrs_test-session';
const PAGE = readFileSync(new URL('../dist/index.html', import.meta.url), 'utf8');

/** What the backend sends with the page (console_page.go), so a test fails when the page needs more than that. */
const scripts = [...PAGE.matchAll(/<script\b[^>]*>([\s\S]*?)<\/script>/g)].map((m) => `'sha256-${createHash('sha256').update(m[1]).digest('base64')}'`);
const policy = (client) =>
  ["default-src 'none'", `script-src ${scripts.join(' ')}`, "style-src 'unsafe-inline'", "img-src 'self' data:", 'font-src data:', `connect-src 'self' ${client}`, "form-action 'self'", "base-uri 'none'", "frame-ancestors 'none'"].join('; ');

const localDay = (offset = 0) => {
  const d = new Date();
  d.setDate(d.getDate() + offset);
  return [d.getFullYear(), String(d.getMonth() + 1).padStart(2, '0'), String(d.getDate()).padStart(2, '0')].join('-');
};
export { localDay };

const mask = (key) => (key.length >= 16 ? `${key.slice(0, 4)}...${key.slice(-4)}` : `...${key.slice(-2)}`);

function buckets(success, failed) {
  return Array.from({ length: 20 }, (_, i) => {
    const at = (m) => `${String(8 + Math.floor(m / 60)).padStart(2, '0')}:${String(m % 60).padStart(2, '0')}`;
    return { time: `${at(i * 10)}-${at(i * 10 + 10)}`, success: i % 3 ? success : 0, failed: i % 7 === 5 ? failed : 0 };
  });
}

function account(name, provider, label, extra = {}) {
  const now = new Date(Date.now() - 12 * 60_000).toISOString();
  return {
    auth_index: name, id: name, name, label, provider, type: provider, path: `/Users/example/.cli-proxy-api/${name}`,
    status: 'active', status_message: '', disabled: false, unavailable: false, failed: 2, success: 40, size: 900, source: 'file',
    runtime_only: false, created_at: now, updated_at: now, modtime: now, recent_requests: buckets(6, 2), ...extra,
  };
}

const model = (id, providers, extra = {}) => ({
  id, display_name: '', owned_by: providers[0], providers, available: 2, disabled: false, priority: 0, prioritized: false, ...extra,
});

function usageDay(date) {
  const row = (providerID, providerName, name, totalVolume, estimatedCostUSD, requestCount, volumeUnit = 'tokens') => ({
    providerID, providerName, model: name, totalVolume, volumeUnit, estimatedCostUSD, requestCount,
  });
  const models = [
    row('claude', 'Claude', 'claude-opus-5-5', 1_200_000, 12.5, 80),
    row('claude', 'Claude', 'claude-sonnet-5-5', 800_000, 3.25, 60),
    row('codex', 'Codex', 'gpt-6-sol', 400_000, 1.75, 20),
    row('kiro', 'Kiro CLI', '=claude, "quoted"', 1500, 0.04, 2, 'credits'),
  ];
  return {
    date, totalTokens: 2_400_000, totalEstimatedTokens: 5000, totalCostUSD: 17.54, totalRequests: 162, models,
    providers: [
      { providerID: 'claude', providerName: 'Claude', totalVolume: 2_000_000, volumeUnit: 'tokens', estimatedCostUSD: 15.75, requestCount: 140, fidelity: 'exact', costShare: 0.9 },
      { providerID: 'codex', providerName: 'Codex', totalVolume: 400_000, volumeUnit: 'tokens', estimatedCostUSD: 1.75, requestCount: 20, fidelity: 'exact', costShare: 0.1 },
    ],
    caveats: [], empty: false,
    availableDays: [localDay(-9), localDay(-2), localDay(-1), localDay()], earliestDay: localDay(-9), latestDay: localDay(),
  };
}

const ERROR_LOG = `=== REQUEST INFO ===
Version: 1.5.0
URL: /v1/chat/completions
Method: POST
Timestamp: 2026-12-22T10:15:00Z

=== HEADERS ===
Content-Type: application/json

=== REQUEST BODY ===
{"model":"gpt-6-sol","messages":[{"role":"user","content":"example prompt"}]}

=== RESPONSE ===
Status: 429
Content-Type: application/json

{"error":{"message":"RESOURCE_EXHAUSTED","code":"quota"}}
`;

export class Backend {
  constructor() {
    this.errorLog = ERROR_LOG;
    this.down = false;
    /** "METHOD /path" → { status, body, delay }: answers that replace the normal one. */
    this.override = new Map();
    /** Every write the page sent: { method, path, query, body, headers }. */
    this.writes = [];
    this.reads = [];
    this.unmocked = [];
    this.tickets = new Set(['good-ticket']);
    this.sessions = new Set([TOKEN]);
    this.client = { client_base_url: CLIENT, client_port_ok: true, version: '1.5.0', platform: 'darwin' };
    this.accounts = [
      account('claude-one@example.com.json', 'claude', 'one@example.com'),
      account('claude-two@example.com.json', 'claude', 'two@example.com', {
        status: 'error', unavailable: true, status_message: '{"error":{"message":"invalid_grant","type":"authentication_error"}}',
      }),
      account('codex-team@example.com.json', 'codex', 'team@example.com', { status: 'error', unavailable: true, status_message: '{"code":429,"status":"RESOURCE_EXHAUSTED quota"}' }),
      account('antigravity-dev@example.com.json', 'antigravity', 'dev@example.com', { disabled: true, status: 'disabled' }),
    ];
    this.models = [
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
    this.chain = ['gpt-6-sol', 'glm-5.3-flash', 'gemini-3.8-flash-high'];
    this.failover = true;
    this.accessKeys = [APP_KEY];
    this.providerKeys = { 'claude-api-key': [{ 'api-key': 'sk-ant-example-0001-abcd', 'base-url': '' }], 'codex-api-key': [], 'gemini-api-key': [], 'vertex-api-key': [] };
    this.config = { debug: false, 'request-log': false, 'logging-to-file': true, 'request-retry': 3, 'proxy-url': '', routing: { strategy: 'round-robin' } };
    this.oauth = 'wait';
    this.logLines = [
      '[2026-12-21 23:59:58] [a1b2] [info ] [server.go:10] proxy started',
      ...Array.from({ length: 30 }, (_, i) => `[2026-12-22 10:${String(i).padStart(2, '0')}:00] [a1b2] [${['info ', 'warn ', 'error', 'debug'][i % 4]}] [server.go:${i}] example event ${i}`),
    ];
    this.errorLogs = [{ name: 'error-v1-chat-completions-2026-12-22T101500-ab12.log', size: 1400, modified: Math.floor(Date.now() / 1000) - 600 }];
    this.reply = { status: 200, body: { choices: [{ message: { content: 'Hello from the example model.' } }], usage: { prompt_tokens: 9, completion_tokens: 6, total_tokens: 15 } } };
  }

  /** Routes everything the context asks for. */
  async attach(context) {
    await context.route('**/*', (route) => this.#handle(route).catch(() => route.abort().catch(() => {})));
  }

  written(method, path) {
    return this.writes.filter((w) => w.method === method && w.path === path);
  }

  async #handle(route) {
    const request = route.request();
    const url = new URL(request.url());
    const method = request.method();
    if (url.protocol === 'data:' || url.protocol === 'blob:') return route.continue();
    if (this.down) return route.abort('connectionrefused');
    const send = (body, status = 200, headers = {}) =>
      route.fulfill({ status, headers, contentType: typeof body === 'string' ? 'text/plain' : 'application/json', body: typeof body === 'string' ? body : JSON.stringify(body) });

    if (url.origin === ORIGIN && method === 'GET' && url.pathname === '/management.html') return route.fulfill({ contentType: 'text/html', body: PAGE, headers: { 'Content-Security-Policy': policy(this.client.client_base_url) } });
    if (url.origin === CLIENT && url.pathname === '/v1/chat/completions') {
      const cors = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': '*', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };
      if (method === 'OPTIONS') return route.fulfill({ status: 204, headers: cors });
      this.writes.push({ method, path: 'CLIENT/v1/chat/completions', query: {}, body: request.postDataJSON(), headers: request.headers() });
      if (this.reply.delay) await new Promise((r) => setTimeout(r, this.reply.delay));
      return send(this.reply.body, this.reply.status, cors);
    }
    const prefix = '/v0/management';
    if (url.origin !== ORIGIN || !url.pathname.startsWith(prefix)) {
      this.unmocked.push(`${method} ${url.href}`);
      return route.abort();
    }

    const path = url.pathname.slice(prefix.length);
    const query = Object.fromEntries(url.searchParams);
    const text = request.postData();
    const body = text ? JSON.parse(text) : undefined;
    if (method === 'GET') this.reads.push(path);
    else this.writes.push({ method, path, query, body, headers: request.headers() });

    const replaced = this.override.get(`${method} ${path}`);
    if (replaced?.delay) await new Promise((r) => setTimeout(r, replaced.delay));
    if (replaced?.abort) return route.abort('connectionrefused');
    if (replaced?.status) return send(replaced.body ?? {}, replaced.status);

    if (path === '/auth-mode') return send({ local: true });
    if (path === '/session' && method === 'POST') {
      if (!this.tickets.delete(body.ticket)) return send({ error: 'This sign-in link has expired. Open the console from VibeRouter again.' }, 401);
      return send({ token: TOKEN, expires_at: new Date(Date.now() + 12 * 3600_000).toISOString() });
    }
    const bearer = (request.headers().authorization ?? '').replace('Bearer ', '');
    if (bearer !== MGMT_KEY && !this.sessions.has(bearer)) return send({ error: 'Your console session has ended. Open the console from VibeRouter again.' }, 401);

    const answer = this.#api(method, path, query, body);
    if (answer === undefined) {
      this.unmocked.push(`${method} ${path}`);
      return route.abort();
    }
    return typeof answer.status === 'number' ? send(answer.body, answer.status) : send(answer);
  }

  #api(method, path, query, body) {
    const ok = { status: 'ok' };
    if (method === 'GET') {
      if (path === '/config') return this.config;
      if (path === '/client-info') return this.client;
      if (path === '/auth-files') return { files: this.accounts };
      if (path === '/api-keys') return { 'api-keys': this.accessKeys };
      if (path === '/openai-compatibility') {
        return { 'openai-compatibility': [{ name: 'opencode-go', 'base-url': 'https://api.example.com/v1', disabled: false, 'api-key-entries': [], models: [{ name: 'glm-5.3-flash', alias: 'glm-5.3-flash' }] }] };
      }
      if (path === '/routing/models') {
        return { models: this.models, 'model-priority': this.chain, 'disabled-models': this.models.filter((m) => m.disabled).map((m) => m.id), 'model-failover': this.failover };
      }
      if (path === '/usage-daily') return usageDay(query.date);
      if (path === '/logs') return { lines: this.logLines, 'line-count': this.logLines.length, 'latest-timestamp': 0 };
      if (path === '/request-error-logs') return { files: this.errorLogs };
      if (path.startsWith('/request-error-logs/')) return this.errorLog;
      if (path.endsWith('-auth-url')) return { status: 'ok', url: 'https://login.example.com/authorize?state=test-state', state: 'test-state' };
      if (path === '/get-auth-status') return { status: this.oauth };
      const field = path.slice(1);
      if (this.providerKeys[field]) return { [field]: this.providerKeys[field].map((e) => ({ ...e, 'api-key': mask(e['api-key']) })) };
      return undefined;
    }

    const field = path.slice(1);
    if (this.providerKeys[field]) {
      const list = this.providerKeys[field];
      if (method === 'POST') {
        if (list.some((e) => e['api-key'] === body['api-key'])) return { status: 400, body: { error: 'This key is already saved.' } };
        list.push({ 'base-url': '', ...body });
        return ok;
      }
      if (method === 'DELETE') {
        this.providerKeys[field] = list.filter((e) => !((mask(e['api-key']) === query['api-key'] || e['api-key'] === query['api-key']) && e['base-url'] === query['base-url']));
        return ok;
      }
      return undefined;
    }
    switch (`${method} ${path}`) {
      case 'DELETE /session':
      case 'DELETE /oauth-session':
      case 'POST /oauth-callback':
        return ok;
      case 'PATCH /api-keys':
        this.accessKeys = [...this.accessKeys, body.new];
        return ok;
      case 'DELETE /api-keys':
        this.accessKeys = this.accessKeys.filter((k) => k !== query.value);
        return ok;
      case 'PATCH /auth-files/status':
        this.accounts = this.accounts.map((a) => (a.name === body.name ? { ...a, disabled: body.disabled, status: body.disabled ? 'disabled' : 'active' } : a));
        return ok;
      case 'DELETE /auth-files':
        this.accounts = this.accounts.filter((a) => a.name !== query.name);
        return ok;
      case 'PATCH /routing/disabled-models': {
        const ids = body.models ?? [body.model];
        this.models = this.models.map((m) => (ids.includes(m.id) ? { ...m, disabled: body.disabled } : m));
        return ok;
      }
      case 'PUT /routing/model-priority':
        this.chain = body.value;
        return ok;
      case 'PATCH /routing/model-failover':
        this.failover = body.value;
        return ok;
      case 'PATCH /routing/strategy':
        this.config = { ...this.config, routing: { strategy: body.value } };
        return ok;
      case 'PATCH /request-retry':
      case 'PATCH /logging-to-file':
      case 'PATCH /request-log':
      case 'PATCH /debug':
      case 'PATCH /proxy-url':
        this.config = { ...this.config, [field]: body.value };
        return ok;
      case 'DELETE /proxy-url':
        this.config = { ...this.config, 'proxy-url': '' };
        return ok;
      case 'DELETE /logs':
        this.logLines = [];
        return ok;
      default:
        return undefined;
    }
  }
}
