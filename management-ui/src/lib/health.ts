/* ============================================================================
   health — one definition of "is this account OK", shared by the sidebar,
   Overview, and Accounts so the three never disagree, plus normalization of
   the per-account request windows (recent_requests).
   ========================================================================== */
import { asArray } from './apiClient';
import type { AuthFile, RecentRequestBucket } from './types';

export type AccountState = 'active' | 'issue' | 'disabled';

export function accountState(file: AuthFile): AccountState {
  if (file.disabled || file.status?.toLowerCase() === 'disabled') return 'disabled';
  if (file.unavailable || file.status?.toLowerCase() === 'error') return 'issue';
  return 'active';
}

/** What is wrong with an account, in plain words, and whether signing in again fixes it. */
export function accountProblem(file: AuthFile): { text: string; signIn: boolean } {
  const raw = (file.status_message ?? '').toLowerCase();
  if (/deactivated_workspace/.test(raw)) {
    return { text: 'This workspace was turned off by its owner. Sign in with another workspace, or remove the account.', signIn: true };
  }
  if (/quota|rate.?limit|exhausted|usage.?limit|too many requests/.test(raw)) {
    return { text: 'Usage limit reached. It works again when the limit resets.', signIn: false };
  }
  if (/invalid_grant|unauthori[sz]ed|unauthenticated|expired|revoked|authentication|invalid.*token|token.*invalid/.test(raw)) {
    return { text: 'Sign-in expired. Sign in again.', signIn: true };
  }
  if (/payment.?required|subscription|billing/.test(raw)) {
    return { text: 'The provider refused this account. Check that its plan is active.', signIn: false };
  }
  if (/transient|temporar|overloaded|unavailable|timeout|bad gateway/.test(raw)) {
    return { text: 'The provider had a temporary problem. VibeRouter tries again by itself.', signIn: false };
  }
  if (/not.?found/.test(raw)) {
    return { text: 'This account could not use the last model it was asked for. Other models may still work.', signIn: false };
  }
  return { text: 'The last request with this account failed. If it keeps failing, sign in again.', signIn: true };
}

export const STATE_LABEL: Record<AccountState, string> = {
  active: 'Active',
  issue: 'Needs attention',
  disabled: 'Disabled',
};

/** Pill tone per state. Never color alone: every pill also carries its label. */
export const STATE_TONE: Record<AccountState, 'ok' | 'warn' | 'mut'> = {
  active: 'ok',
  issue: 'warn',
  disabled: 'mut',
};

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
