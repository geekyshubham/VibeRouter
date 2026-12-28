/* ============================================================================
   mock — a pretend VibeRouter for the UI tests. It answers inside the browser
   through Playwright routes, so no test ever reaches a real proxy: the built
   page and every API answer come from here, and anything else is aborted and
   reported. The data is in fixtures.mjs.

   new Backend()                       4 accounts, a Mac
   new Backend({ scale: 'large' })     20 accounts, 320 models; also 'empty', 'pi', 'live'
   new Backend({ old: true })          answers 404 to everything in section 5 of
                                       the console spec, like an earlier backend
   CONSOLE_DIST=dist-p3 tests the page in management-ui/dist-p3 instead of dist.
   ========================================================================== */
import { createHash } from 'node:crypto';
import { existsSync, readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { CLIENT, ORIGIN, REMOTE_ORIGIN, account, at, fixture, localDay, usageDay, usageSummary } from './fixtures.mjs';

export { CLIENT, ORIGIN, REMOTE_ORIGIN, localDay };
export const APP_KEY = `vr-${'0123456789abcdef'.repeat(4)}`;
export const MGMT_KEY = 'test-management-key';
const TOKEN = 'vrs_test-session';
export const DIST = resolve(fileURLToPath(new URL('..', import.meta.url)), process.env.CONSOLE_DIST || 'dist');
const PAGE = readFileSync(resolve(DIST, 'index.html'), 'utf8');

/** Endpoints that an earlier backend does not have. */
const NEW = /^\/(usage\/|usage$|pricing|quota|providers|provider-status|device-sign-in|auth-files\/refresh|console-settings|openai-compatibility\/models)/;

/** What the backend sends with the page (console_page.go), so a test fails when the page needs more than that. */
const scripts = [...PAGE.matchAll(/<script\b[^>]*>([\s\S]*?)<\/script>/g)].map((m) => `'sha256-${createHash('sha256').update(m[1]).digest('base64')}'`);
const policy = (client) =>
  ["default-src 'none'", `script-src ${scripts.join(' ')}`, "style-src 'unsafe-inline'", "img-src 'self' data:", 'font-src data:', `connect-src 'self' ${client}`, "form-action 'self'", "base-uri 'none'", "frame-ancestors 'none'"].join('; ');

const mask = (key) => (key.length >= 16 ? `${key.slice(0, 4)}...${key.slice(-4)}` : `...${key.slice(-2)}`);

/** A body that is not JSON, such as an uploaded file, stays as it came. */
function json(text) {
  if (!text) return undefined;
  try {
    return JSON.parse(text);
  } catch {
    return text;
  }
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
  constructor({ scale = 'normal', old = false } = {}) {
    const set = fixture(scale);
    this.old = old;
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
    // The fixture's parts, each free for a test to change. See fixtures.mjs.
    this.client = set.client;
    this.accounts = set.accounts;
    this.models = set.models;
    this.chain = set.chain;
    this.quota = set.quota;
    /** A check is running: the console asks again every 2 seconds. */
    this.checking = false;
    this.forecast = set.forecast;
    this.services = set.services;
    this.compat = set.compat;
    /** Requests of the providers' API keys: "opencode-go-1" → { success, failed, recent_requests }. */
    this.keyUsage = set.keyUsage ?? {};
    this.pricing = set.pricing;
    this.settings = set.settings;
    this.requests = set.requests;
    /** Days with recorded usage: through VibeRouter, and in the Mac app's history. */
    this.days = set.days;
    this.deviceDays = set.deviceDays;
    /** Provider ids that are switched off as a whole. */
    this.providersOff = new Set();
    /** The account a finished sign-in adds (oauth = 'ok'). */
    this.signedIn = { name: 'claude-new@example.com.json', provider: 'claude', label: 'new@example.com' };
    this.failover = true;
    this.accessKeys = [APP_KEY];
    this.providerKeys = { 'claude-api-key': [{ 'api-key': 'sk-ant-example-0001-abcd', 'base-url': '' }], 'codex-api-key': [], 'gemini-api-key': [], 'vertex-api-key': [] };
    this.config = { debug: false, 'request-log': false, 'logging-to-file': true, 'request-retry': 3, 'proxy-url': '', routing: { strategy: 'round-robin' } };
    /** What GET /get-auth-status says: wait, ok, error or unknown. */
    this.oauth = 'wait';
    this.signInExpires = at(14 * 60_000 + 12_000);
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

    const consoleOrigin = url.origin === ORIGIN || url.origin === REMOTE_ORIGIN;
    if (consoleOrigin && method === 'GET' && url.pathname === '/management.html') return route.fulfill({ contentType: 'text/html', body: PAGE, headers: { 'Content-Security-Policy': policy(this.client.client_base_url) } });
    // The component gallery, built by uitest/gallery/build.mjs.
    const gallery = resolve(DIST, 'gallery/index.html');
    if (consoleOrigin && url.pathname === '/gallery.html' && existsSync(gallery)) return route.fulfill({ contentType: 'text/html', body: readFileSync(gallery, 'utf8') });
    if ((consoleOrigin || url.origin === CLIENT) && url.pathname === '/v1/chat/completions') {
      const cors = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': '*', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };
      if (method === 'OPTIONS') return route.fulfill({ status: 204, headers: cors });
      this.writes.push({ method, path: 'CLIENT/v1/chat/completions', query: {}, body: request.postDataJSON(), headers: request.headers() });
      if (this.reply.delay) await new Promise((r) => setTimeout(r, this.reply.delay));
      return send(this.reply.body, this.reply.status, cors);
    }
    const prefix = '/v0/management';
    if (!consoleOrigin || !url.pathname.startsWith(prefix)) {
      this.unmocked.push(`${method} ${url.href}`);
      return route.abort();
    }

    const path = url.pathname.slice(prefix.length);
    const query = Object.fromEntries(url.searchParams);
    const text = request.postData();
    const body = json(text);
    if (method === 'GET') this.reads.push(path);
    else this.writes.push({ method, path, query, body, headers: request.headers() });

    const replaced = this.override.get(`${method} ${path}`);
    if (replaced?.delay) await new Promise((r) => setTimeout(r, replaced.delay));
    if (replaced?.abort) return route.abort('connectionrefused');
    if (replaced?.status) return send(replaced.body ?? {}, replaced.status);

    if (path === '/auth-mode') return send({ local: true, ...(this.old ? {} : { app: this.client.app }) });
    if (path === '/session' && method === 'POST') {
      if (!this.tickets.delete(body.ticket)) return send({ error: 'This sign-in link has expired. Open the console from VibeRouter again.' }, 401);
      return send({ token: TOKEN, expires_at: new Date(Date.now() + 12 * 3600_000).toISOString() });
    }
    const bearer = (request.headers().authorization ?? '').replace('Bearer ', '');
    if (bearer !== MGMT_KEY && !this.sessions.has(bearer)) return send({ error: 'Your console session has ended. Open the console from VibeRouter again.' }, 401);

    if (this.old && NEW.test(path)) return send('404 page not found', 404);

    const answer = this.#api(method, path, query, body);
    if (answer === undefined) {
      this.unmocked.push(`${method} ${path}`);
      return route.abort();
    }
    return typeof answer.status === 'number' ? send(answer.body, answer.status) : send(answer);
  }

  /** An account that was just switched on or off, or removed, changes its limits too. */
  #quota() {
    return this.quota.flatMap((q) => {
      // Limits of an API key: it belongs to a provider and not to a file.
      if (this.compat.some((p) => p.name === q.name)) return this.compat.some((p) => p.name === q.name && !p.disabled) ? [q] : [];
      const file = this.accounts.find((a) => a.name === q.name);
      return file ? [file.disabled ? { ...q, state: 'off', headline: null, windows: [], groups: [] } : q] : [];
    });
  }

  #providers() {
    const groups = new Map();
    for (const a of this.accounts.filter((x) => x.provider !== 'openai-compat')) groups.set(a.provider, [...(groups.get(a.provider) ?? []), a]);
    return [
      ...[...groups].map(([id, list]) => ({ id, label: id, kind: 'account', accounts: list.length, ready: list.filter((a) => !a.disabled && !a.unavailable).length, disabled: this.providersOff.has(id) })),
      ...this.compat.map((p) => ({ id: p.name, label: p.name, kind: 'compatible', accounts: p['api-key-entries']?.length ?? 0, ready: p.disabled ? 0 : (p['api-key-entries']?.length ?? 0), disabled: p.disabled })),
    ];
  }

  #api(method, path, query, body) {
    const ok = { status: 'ok' };
    if (method === 'GET') {
      if (path === '/config') return this.config;
      if (path === '/client-info') {
        const { public_base_url: _p, hostname: _h, started_at: _s, app: _a, ...before } = this.client;
        return this.old ? before : this.client;
      }
      if (path === '/auth-files') return { files: this.accounts };
      if (path === '/api-key-usage') {
        const none = { success: 0, failed: 0, recent_requests: [] };
        return Object.fromEntries(this.compat.filter((p) => !p.disabled).map((p) => [p.name, Object.fromEntries((p['api-key-entries'] ?? []).map((e, i) => [`${p['base-url']}|${mask(e['api-key'])}`, this.keyUsage[`${p.name}-${i + 1}`] ?? none]))]));
      }
      if (path === '/api-keys') return { 'api-keys': this.accessKeys };
      if (path === '/auth-files/models') return { models: this.models.filter((m) => m.providers.includes(this.accounts.find((a) => a.name === query.name)?.provider)).map(({ id, display_name }) => ({ id, display_name })) };
      if (path === '/openai-compatibility') {
        return { 'openai-compatibility': this.compat.map((p) => ({ ...p, 'api-key-entries': (p['api-key-entries'] ?? []).map((e, i) => ({ ...e, 'api-key': mask(e['api-key']), 'auth-index': `${p.name}-${i + 1}` })) })) };
      }
      if (path === '/routing/models') {
        return { models: this.models, 'model-priority': this.chain, 'disabled-models': this.models.filter((m) => m.disabled).map((m) => m.id), 'model-failover': this.failover };
      }
      if (path === '/usage-daily') return usageDay(query.date, this.days);
      if (path === '/usage/summary') {
        if (query.from > query.to) return { status: 400, body: { error: 'Choose a start day before the end day.' } };
        return usageSummary(query, this, this.settings.usage_recording);
      }
      if (path === '/usage/rows') {
        const days = query.source === 'device' ? this.deviceDays : this.days;
        return { days: days.filter((d) => d >= query.from && d <= query.to).map((date) => ({ date, models: usageDay(date, days).models })) };
      }
      if (path === '/usage/requests') return { requests: this.requests.slice(0, Number(query.limit ?? 50)) };
      if (path === '/pricing') return this.pricing;
      if (path === '/quota') return { generated_at: at(), checking: this.checking, interval_minutes: this.settings.limits_refresh_minutes, accounts: this.#quota() };
      if (path === '/quota/forecast') return { generated_at: at(), horizon_days: 7, providers: this.forecast };
      if (path === '/providers') return { providers: this.#providers() };
      if (path === '/provider-status') return { checked_at: at(-3 * 60_000), providers: this.services };
      if (path === '/console-settings') return this.settings;
      if (path === '/latest-version') return { 'latest-version': 'v1.5.1' };
      if (path === '/logs') return { lines: this.logLines, 'line-count': this.logLines.length, 'latest-timestamp': 0 };
      if (path === '/request-error-logs') return { files: this.errorLogs };
      if (path.startsWith('/request-error-logs/')) return this.errorLog;
      if (path === '/kimi-auth-url') return { status: 'ok', url: 'https://login.example.com/device?code=KMXR-2210', state: 'test-state', ...(this.old ? {} : { user_code: 'KMXR-2210', expires_at: this.signInExpires }) };
      if (path.endsWith('-auth-url')) return { status: 'ok', url: 'https://login.example.com/authorize?state=test-state', state: 'test-state' };
      if (path === '/get-auth-status') {
        if (this.old || this.oauth === 'unknown') return { status: this.oauth };
        if (this.oauth === 'wait') return { status: 'wait', expires_at: this.signInExpires };
        if (this.oauth !== 'ok') return { status: this.oauth, error: 'The provider did not finish the sign-in.' };
        const { name, provider, label } = this.signedIn;
        if (!this.accounts.some((a) => a.name === name)) this.accounts = [...this.accounts, account(name, provider, label)];
        return { status: 'ok', account: this.signedIn };
      }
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
      case 'PATCH /auth-files/fields': {
        const nickname = body.nickname?.trim().slice(0, 60);
        this.accounts = this.accounts.map((a) => (a.name === body.name ? { ...a, nickname: nickname || undefined } : a));
        return ok;
      }
      case 'POST /auth-files/refresh':
        if (!this.accounts.find((a) => a.name === body.name)?.can_refresh) return { status: 409, body: { error: 'This sign-in cannot be renewed. Sign in again.' } };
        this.accounts = this.accounts.map((a) => (a.name === body.name ? { ...a, status: 'active', unavailable: false, status_message: '', modtime: at(), updated_at: at() } : a));
        return { status: 'ok', renewed_at: at() };
      case 'POST /auth-files':
        if (!body?.type) return { status: 400, body: { error: 'This is not a sign-in file.' } };
        this.accounts = [...this.accounts.filter((a) => a.name !== query.name), account(query.name, body.type, body.email ?? query.name)];
        return ok;
      case 'POST /device-sign-in': {
        const kiro = body.provider === 'kiro';
        if (kiro && body.method === 'organization' && !/^https:\/\//.test(body.start_url ?? '')) return { status: 400, body: { error: 'The start URL must begin with https.' } };
        return { status: 'ok', state: 'test-state', url: kiro ? 'https://device.example.com/?user_code=WDJB-MJHT' : 'https://auth.example.com/codex/device', user_code: 'WDJB-MJHT', url_has_code: kiro, expires_at: this.signInExpires };
      }
      case 'POST /quota/refresh':
        this.quota = this.quota.map((q) => (q.checked_at && q.state !== 'off' && (!body?.auth_index || body.auth_index === q.auth_index) ? { ...q, state: q.state === 'stale' ? 'ok' : q.state, checked_at: at() } : q));
        return { status: 202, body: ok };
      case 'POST /quota/start':
      case 'POST /quota/use-reset': {
        const q = this.quota.find((one) => one.auth_index === body?.auth_index);
        if (!q) return { status: 404, body: { error: 'That account is gone.' } };
        const starting = path === '/quota/start';
        if (starting ? !q.start?.can_start : !q.saved_resets?.available) return { status: 409, body: { error: 'There is nothing to use.' } };
        const change = starting
          ? { start: { ...q.start, can_start: false, last: { at: at(), ok: true, auto: false, message: '' } } }
          : { saved_resets: { ...q.saved_resets, available: q.saved_resets.available - 1 } };
        this.quota = this.quota.map((one) => (one === q ? { ...one, ...change } : one));
        return { status: 'ok', message: starting ? 'Codex answered, so the 5-hour limit is counting now.' : 'Reset used. The limit is empty again.' };
      }
      case 'PATCH /providers/status':
        if (!this.#providers().some((p) => p.id === body.provider)) return { status: 404, body: { error: 'That provider is not known.' } };
        this.providersOff[body.disabled ? 'add' : 'delete'](body.provider);
        this.compat = this.compat.map((p) => (p.name === body.provider ? { ...p, disabled: body.disabled } : p));
        return ok;
      case 'POST /pricing/refresh':
        this.pricing = { ...this.pricing, updated_at: at() };
        return this.pricing;
      case 'DELETE /usage':
        this.days = [];
        this.settings = { ...this.settings, usage_bytes: 0 };
        return ok;
      case 'PATCH /console-settings':
        this.settings = { ...this.settings, ...body };
        return this.settings;
      case 'POST /openai-compatibility/models':
        return { models: ['example/coder-large', 'example/coder-small', 'example/chat'] };
      case 'POST /openai-compatibility':
        if (this.compat.some((p) => p.name === body.name)) return { status: 409, body: { error: 'A provider with this name is already saved.' } };
        this.compat = [...this.compat, { name: body.name, 'base-url': body['base-url'], disabled: false, 'api-key-entries': [{ 'api-key': body['api-key'] }], models: body.models }];
        return ok;
      case 'PATCH /openai-compatibility':
        this.compat = this.compat.map((p) => (p.name === body.name ? { ...p, ...body.value } : p));
        return ok;
      case 'DELETE /openai-compatibility':
        this.compat = this.compat.filter((p) => p.name !== query.name);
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
