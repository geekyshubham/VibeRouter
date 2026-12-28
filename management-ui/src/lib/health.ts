/* ============================================================================
   health — the only place that decides an account's state, so the sidebar,
   Overview and Accounts never disagree. Shape carries the state (Stop), color
   supports it, STATE_LABEL confirms it. Also normalizes the per-account request
   windows (recent_requests).
   ========================================================================== */
import { asArray } from './apiClient';
import { providerMeta } from './providers';
import { moment } from './format';
import { allWindows, usedUpWindow } from './quota';
import type { AccountQuota, AuthFile, RecentRequestBucket } from './types';

/** `paused`: the provider refused a request for now (429) although no limit is used up. It ends by itself. */
export type AccountState = 'ready' | 'limited' | 'paused' | 'sign_in' | 'failing' | 'off';

/** Most urgent first. */
export const STATES: readonly AccountState[] = ['sign_in', 'failing', 'limited', 'paused', 'ready', 'off'];

/** The one word for each state, everywhere. "Off" is the only word for off. */
export const STATE_LABEL: Record<AccountState, string> = {
  ready: 'Ready',
  limited: 'At a limit',
  paused: 'Paused',
  sign_in: 'Needs sign-in',
  failing: 'Not working',
  off: 'Off',
};

/** When several apply: off, sign_in, limited, paused or failing, ready.
 *  A refusal (429) is no proof of a used-up limit: providers also answer it to too many requests
 *  at once. The limits check decides. Without one, the provider's own words do. */
export function accountState(file: AuthFile, quota?: AccountQuota | null, providerOff = false, now = Date.now()): AccountState {
  if (file.disabled || providerOff || file.status?.toLowerCase() === 'disabled') return 'off';
  const problem = currentProblem(file, now);
  if (quota?.state === 'needs_sign_in' || problem?.signIn) return 'sign_in';
  if (usedUpWindow(quota, now, problem?.refused)) return 'limited';
  if (!problem) return 'ready';
  const checked = quota?.state === 'ok' && allWindows(quota).length > 0;
  if (problem.limit && !checked) return 'limited';
  return problem.refused ? 'paused' : 'failing';
}

/** When the account is tried again, in milliseconds, if the backend says. */
export function retryAt(file: AuthFile): number | null {
  const t = new Date((file.last_failure ? file.last_failure.retry_at : file.next_retry_after) ?? NaN).getTime();
  return Number.isNaN(t) ? null : t;
}

/** What is wrong with an account now, or null. The backend keeps an error until the same model
 *  answers again, so it is over when any model has answered since, or when the pause has passed.
 *  An ended sign-in does not mend by waiting. */
export function currentProblem(file: AuthFile, now: number): AccountProblem | null {
  if (!file.unavailable && file.status?.toLowerCase() !== 'error') return null;
  if (file.last_failure?.answered_since) return null;
  const problem = accountProblem(file);
  const retry = retryAt(file);
  return !problem.signIn && retry !== null && retry <= now ? null : problem;
}

/** "at 3:05 PM", "tomorrow 3:05 PM", "Fri 2:14 AM" */
export function atTime(t: number, now: number): string {
  const text = moment(t, now);
  return /^\d/.test(text) ? `at ${text}` : text;
}

/** Someone should look at it. A pause ends by itself. */
export const needsAttention = (state: AccountState) => state === 'sign_in' || state === 'failing' || state === 'limited';

/** The states a ?state= link means, or null for all. Understands links from before: issue, active, disabled. */
export function statesOf(param: string | null | undefined): readonly AccountState[] | null {
  switch (param) {
    case 'issue':
      return ['sign_in', 'failing', 'limited'];
    case 'active':
      return ['ready'];
    case 'disabled':
      return ['off'];
    default:
      return STATES.includes(param as AccountState) ? [param as AccountState] : null;
  }
}

export interface AccountProblem {
  text: string;
  /** Signing in again fixes it. */
  signIn: boolean;
  /** The provider names a usage limit that is reached. */
  limit?: boolean;
  /** The provider answered 429. */
  refused?: boolean;
}

/** The words that name a used-up limit. "rate_limit_error" alone does not, and Google adds "check quota" to every 429. */
const LIMIT_WORDS = /usage.?limit|quota|exhausted your|limit (has been |was )?reached|credit/;
export function namesLimit(text: string): boolean {
  return LIMIT_WORDS.test(text.toLowerCase().replace('(e.g. check quota)', ''));
}

/** What the last failure of an account means, in plain words. */
export function accountProblem(file: AuthFile): AccountProblem {
  const raw = (file.status_message ?? '').toLowerCase();
  if (/deactivated_workspace/.test(raw)) {
    return { text: 'This workspace was turned off by its owner. Sign in with another workspace, or remove the account.', signIn: true };
  }
  const status = file.last_failure?.status;
  // "quota exhausted" is what the backend itself writes for any 429 that has no text.
  const limit = raw.trim() !== 'quota exhausted' && namesLimit(raw);
  if (status === 429 || (!status && (limit || /quota exhausted|rate.?limit|exhausted|too many requests/.test(raw)))) {
    if (limit) return { text: 'Usage limit reached. It works again when the limit resets.', signIn: false, limit, refused: true };
    return { text: `${providerMeta(file.provider || file.type).label} refused the last request (429).`, signIn: false, refused: true };
  }
  if (/invalid_grant|unauthori[sz]ed|unauthenticated|expired|revoked|authentication|invalid.*token|token.*invalid/.test(raw) || status === 401) {
    return { text: 'Sign-in expired. Sign in again.', signIn: true };
  }
  if (/payment.?required|subscription|billing/.test(raw) || status === 402) {
    return { text: 'The provider refused this account. Check that its plan is active.', signIn: false };
  }
  if (/transient|temporar|overloaded|unavailable|timeout|bad gateway/.test(raw) || (status ?? 0) >= 500) {
    return { text: 'The provider had a temporary problem. VibeRouter tries again by itself.', signIn: false };
  }
  if (/not.?found/.test(raw)) {
    return { text: 'This account could not use the last model it was asked for. Other models may still work.', signIn: false };
  }
  return { text: 'The last request with this account failed. If it keeps failing, sign in again.', signIn: true };
}

/** recent_requests as buckets. Older backends sent bare numbers (treated as
 *  successes); anything malformed becomes an empty bucket rather than NaN. */
export function requestBuckets(values: unknown): RecentRequestBucket[] {
  return asArray<unknown>(values).map((v) => {
    if (typeof v === 'number' && Number.isFinite(v)) return { time: '', success: v, failed: 0 };
    if (v && typeof v === 'object') {
      const b = v as Partial<RecentRequestBucket>;
      return {
        time: typeof b.time === 'string' ? b.time : '',
        success: Number.isFinite(b.success) ? Number(b.success) : 0,
        failed: Number.isFinite(b.failed) ? Number(b.failed) : 0,
      };
    }
    return { time: '', success: 0, failed: 0 };
  });
}

/** Sum every account's windows position-by-position. The backend reports the
 *  same aligned windows for every file, so index i is the same 10 minutes. */
export function mergeBuckets(files: AuthFile[]): RecentRequestBucket[] {
  const merged: RecentRequestBucket[] = [];
  for (const file of files) {
    requestBuckets(file.recent_requests).forEach((b, i) => {
      const slot = merged[i] ?? (merged[i] = { time: b.time, success: 0, failed: 0 });
      if (!slot.time && b.time) slot.time = b.time;
      slot.success += b.success;
      slot.failed += b.failed;
    });
  }
  return merged;
}

/** "09:40" → "9:40 AM" */
const clock12 = (time: string) => {
  const [h, m] = time.split(':').map(Number);
  return Number.isNaN(h) || Number.isNaN(m) ? time : `${h % 12 || 12}:${String(m).padStart(2, '0')} ${h < 12 ? 'AM' : 'PM'}`;
};

/** The recent windows as columns for StackedColumns: answered requests by provider,
 *  failed attempts in the lane. `requests` counts the answered ones. */
export function trafficColumns(files: AuthFile[]) {
  const byProvider = new Map<string, AuthFile[]>();
  for (const f of files) {
    const { key } = providerMeta(f.provider || f.type || f.name);
    byProvider.set(key, [...(byProvider.get(key) ?? []), f]);
  }
  const merged = [...byProvider].map(([key, list]) => [key, mergeBuckets(list)] as const);
  const all = mergeBuckets(files);
  const columns = all.map((b, i) => {
    const [from, to] = b.time.split('-');
    return {
      key: String(i),
      title: b.time ? `${clock12(from)} to ${clock12(to ?? '')}` : `Window ${i + 1}`,
      tick: b.time ? clock12(from) : '',
      values: Object.fromEntries(merged.map(([key, list]) => [key, list[i]?.success ?? 0])),
      failed: b.failed,
    };
  });
  return { columns, requests: all.reduce((n, b) => n + b.success, 0), failed: all.reduce((n, b) => n + b.failed, 0) };
}
