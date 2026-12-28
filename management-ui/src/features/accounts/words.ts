/* words — the sentences about one account and its limits, used by the account
   rows, the account sheet and Overview, so they always say the same thing. */
import { ago, moment } from '../../lib/format';
import { accountProblem, atTime, retryAt } from '../../lib/health';
import { addAccountPath } from '../../lib/links';
import { addProviderFor } from '../../lib/providers';
import { allWindows } from '../../lib/quota';
import type { Account } from '../../lib/useConsoleData';
import type { QuotaWindow } from '../../lib/types';

/** A balance that is spent, not a limit that is reached. */
export const isCredit = (w: QuotaWindow) => w.unit === 'credits' || /credits$/i.test(w.label);
/** "5-hour limit", "weekly limit", "credits": a limit in the middle of a sentence. */
export function limitName(w: QuotaWindow): string {
  if (isCredit(w)) return 'credits';
  const label = w.label.replace(/^(Daily|Weekly|Monthly|Session)\b/, (word) => word.toLowerCase());
  return /limits?$/i.test(label) ? label : `${label} limit`;
}
const capital = (text: string) => text[0].toUpperCase() + text.slice(1);

/** "Weekly limit reached." */
export const limitReached = (w: QuotaWindow) => (isCredit(w) ? 'All credits are used.' : `${capital(limitName(w))} reached.`);

/** What happens after a refusal (429). */
export function pauseText(a: Account, now: number): string {
  const retry = retryAt(a.file);
  return `VibeRouter tries this account again ${retry && retry > now ? atTime(retry, now) : 'by itself'}.`;
}

/** Why an account needs a look, and how loud to say it. null when there is nothing to say. */
export function accountReason(a: Account, now: number): { text: string; tone: 'bad' | 'warn' } | null {
  const { file, quota, state } = a;
  const retry = retryAt(file);
  const again = retry && retry > now ? ` Used again after ${moment(retry, now)}.` : '';
  switch (state) {
    case 'sign_in':
      return { text: quota?.state === 'needs_sign_in' && quota.message ? quota.message : accountProblem(file).text, tone: 'bad' };
    case 'limited':
      return { text: a.usedUp ? limitReached(a.usedUp) : accountProblem(file).text, tone: 'warn' };
    case 'paused':
      return { text: `${accountProblem(file).text} ${pauseText(a, now)}`, tone: 'warn' };
    case 'failing':
      if (a.isKey) return { text: `${a.provider.label} refused this key. Replace it on the API keys page.`, tone: 'bad' };
      return { text: accountProblem(file).text + again, tone: 'bad' };
    case 'ready':
      return quota?.state === 'stale' ? { text: `Limits are from ${ago(quota.checked_at, now)}.`, tone: 'warn' } : null;
    default:
      return null;
  }
}

/** What stands in place of the meters when there are no numbers. */
export function noLimitsText(a: Account): string {
  if (a.state === 'off') return `Limits are not checked while ${a.isKey ? 'the provider' : 'it'} is off.`;
  switch (a.quota?.state) {
    case 'error':
    case 'stale':
      return a.quota.message || 'The limits could not be read.';
    case 'needs_sign_in':
      if (a.isKey) return 'Limits are read again with a working key.';
      return 'Limits are read again after you sign in.';
    case undefined:
    case 'checking':
      return 'Reading limits';
    default:
      return a.quota?.groups?.find((g) => g.message)?.message || `${a.provider.label} does not say how much is left.`;
  }
}

export const hasNumbers = (a: Account) => a.state !== 'off' && allWindows(a.quota).length > 0;

/** Opens the add-account sheet for this account's provider, or undefined when the console cannot sign in to it. */
export function signInAgainPath(a: Account): string | undefined {
  const provider = a.isKey ? undefined : addProviderFor(a.file.provider || a.file.type);
  return provider && `${addAccountPath(provider.id)}&for=${encodeURIComponent(a.file.name)}`;
}

/** The provider ids the backend uses for these accounts: "gemini-cli", "xai". */
export const providerIds = (accounts: readonly Account[]) => [...new Set(accounts.map((a) => a.file.provider || a.file.type).filter(Boolean))];

/** "a Claude account", "an Antigravity account" */
export const withArticle = (label: string) => `${/^[AEIOU]/.test(label) ? 'an' : 'a'} ${label}`;
