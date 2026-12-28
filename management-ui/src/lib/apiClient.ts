/* ============================================================================
   apiClient — thin typed fetch wrapper over /v0/management/*.

   The Bearer credential (a session token, or the management key) lives in
   sessionStorage and is set here by AuthContext. Response bodies can contain
   keys, so they travel on ApiError.body and never in an error's message.

   NULL-SAFETY: the backend returns `null` for empty collections
   (e.g. {"api-keys":null}). Consumers route every list through asArray() to
   avoid `.filter is not a function` crashes.
   ========================================================================== */

/** Base URL detection.
 *  - DEV: '' → use the Vite dev proxy (same-origin), avoids CORS.
 *  - Served over http(s) → location.origin. The console is always served by the
 *    backend it manages (/management.html on :8318, or through the :8317 proxy,
 *    which forwards management paths), so same-origin is the only correct target.
 *    Hard-coding :8318 here would send an isolated test instance's writes to the
 *    live backend.
 *  - Otherwise (file://) → VITE_BACKEND_BASE, defaulting to the local backend. */
export const BASE: string = import.meta.env.DEV
  ? ''
  : /^https?:$/.test(location.protocol)
    ? location.origin
    : (import.meta.env.VITE_BACKEND_BASE ?? 'http://127.0.0.1:8318');

const API_PREFIX = '/v0/management';

/** Human-readable "host:port" label for the topbar / gate footer. */
export function hostLabel(): string {
  const raw = BASE || (import.meta.env.VITE_BACKEND_BASE ?? '');
  const stripped = raw.replace(/^https?:\/\//, '');
  return stripped || '127.0.0.1:8318';
}

/* ---------------------------------------------------------------- NORMALIZE */

/** Coerce any backend value into a safe array. The backend returns null for
 *  empty collections and sometimes an object envelope; this guarantees callers
 *  can always .filter()/.map() without a runtime crash. */
export function asArray<T = unknown>(value: unknown): T[] {
  if (Array.isArray(value)) return value as T[];
  return [];
}

/** Pull a named collection out of an envelope object, null-safe.
 *  e.g. pluckArray(res, 'api-keys') on {"api-keys":null} → []. */
export function pluckArray<T = unknown>(envelope: unknown, key: string): T[] {
  if (envelope && typeof envelope === 'object' && !Array.isArray(envelope)) {
    return asArray<T>((envelope as Record<string, unknown>)[key]);
  }
  return asArray<T>(envelope);
}

/** True when a response is a backend error envelope like {"error":"..."}. */
export function errorMessageOf(value: unknown): string | null {
  if (value && typeof value === 'object' && !Array.isArray(value)) {
    const e = (value as Record<string, unknown>).error;
    if (typeof e === 'string' && e.trim()) return e;
  }
  return null;
}

/* ---------------------------------------------------------------- ERRORS */

/** Thrown on 401 / 403 — the credential was rejected. */
export class AuthError extends Error {
  status: number;
  body: unknown;
  constructor(status: number, body?: unknown) {
    super('Authentication failed');
    this.name = 'AuthError';
    this.status = status;
    this.body = body;
  }
}

/** Thrown on fetch reject / TypeError / offline. */
export class NetworkError extends Error {
  constructor(message = 'Network unreachable') {
    super(message);
    this.name = 'NetworkError';
  }
}

/** Generic non-auth API failure carrying status (no secrets in message). */
export class ApiError extends Error {
  status: number;
  body: unknown;
  constructor(status: number, body: unknown) {
    super(`Request failed with status ${status}`);
    this.name = 'ApiError';
    this.status = status;
    this.body = body;
  }
}

/* ------------------------------------------------------------- CREDENTIAL */

let credential = '';
export function setCredential(value: string): void {
  credential = value;
}

/* --------------------------------------------------------- AUTH-ERROR HOOK */

/** Invoked whenever a request gets 401/403 so an authenticated session that
 *  loses its credential can be routed back to the LoginGate. The handler decides
 *  whether to act (it ignores failures while signing in). */
let onAuthError: () => void = () => {};
export function registerAuthErrorHandler(fn: () => void): void {
  onAuthError = fn;
}

/* ------------------------------------------------------------------ CORE */

type Method = 'GET' | 'PUT' | 'POST' | 'DELETE' | 'PATCH';

/** `json` is a body that is JSON text already, sent as it is. */
async function request<T>(method: Method, path: string, body?: unknown, json?: string): Promise<T> {
  const headers: Record<string, string> = {};
  // An empty Bearer header counts as a failed sign-in, and too many of those ban this computer.
  if (credential) headers.Authorization = `Bearer ${credential}`;
  const payload = json ?? (body !== undefined ? JSON.stringify(body) : undefined);
  if (payload !== undefined) {
    headers['Content-Type'] = 'application/json';
  }

  let res: Response;
  try {
    res = await fetch(`${BASE}${API_PREFIX}${path}`, {
      method,
      headers,
      body: payload,
    });
  } catch {
    throw new NetworkError();
  }

  let text: string;
  try {
    text = await res.text();
  } catch {
    throw new NetworkError();
  }
  let parsed: unknown = undefined;
  if (text) {
    try {
      parsed = JSON.parse(text);
    } catch {
      parsed = text;
    }
  }

  if (res.status === 401 || res.status === 403) {
    onAuthError();
    throw new AuthError(res.status, parsed);
  }

  if (!res.ok) {
    // A rejected write (400 etc.) must surface as an error so callers show a
    // failure toast instead of a false "saved". The parsed body (which is
    // a {"error":"..."} envelope) rides along on ApiError.body; reason() in
    // lib/errors.ts turns it into the sentence the user sees.
    throw new ApiError(res.status, parsed);
  }

  return parsed as T;
}

export const apiClient = {
  get: <T>(path: string) => request<T>('GET', path),
  put: <T>(path: string, body?: unknown) => request<T>('PUT', path, body ?? {}),
  post: <T>(path: string, body?: unknown) => request<T>('POST', path, body ?? {}),
  postText: <T>(path: string, json: string) => request<T>('POST', path, undefined, json),
  patch: <T>(path: string, body?: unknown) => request<T>('PATCH', path, body ?? {}),
  del: <T>(path: string) => request<T>('DELETE', path),
};

export default apiClient;
