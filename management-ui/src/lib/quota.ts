/* ============================================================================
   quota — reading GET /quota: which window matters, and the words under a
   meter. Numbers and times come from the backend; nothing is guessed here. A
   value that is unknown stays null, never 0.
   ========================================================================== */
import { moment, num, until, usd } from './format';
import type { AccountQuota, QuotaWindow } from './types';

/** From here a meter turns amber, then red. */
export const WARN_AT = 80;
export const BAD_AT = 95;

export type Tone = 'neutral' | 'warn' | 'bad';
export const toneOf = (used: number): Tone => (used >= BAD_AT ? 'bad' : used >= WARN_AT ? 'warn' : 'neutral');

/** Every window with its group's title ('' for the account's own). */
export function allWindows(quota: AccountQuota | undefined | null): { group: string; window: QuotaWindow }[] {
  if (!quota) return [];
  return [
    ...(quota.windows ?? []).map((window) => ({ group: '', window })),
    ...(quota.groups ?? []).flatMap((g) => (g.windows ?? []).map((window) => ({ group: g.title, window }))),
  ];
}

/** The window the backend says matters most. */
export function headlineWindow(quota: AccountQuota | undefined | null): QuotaWindow | undefined {
  const at = quota?.headline;
  if (!quota || !at) return undefined;
  const windows = at.group_id ? quota.groups?.find((g) => g.id === at.group_id)?.windows : quota.windows;
  return windows?.find((w) => w.id === at.window_id);
}

/** The two limits an account row shows: a day or less, and longer. The headline's group wins
 *  when an account has several. `more` counts the rest. */
export function rowWindows(quota: AccountQuota | undefined | null): { short?: QuotaWindow; long?: QuotaWindow; more: number } {
  if (!quota) return { more: 0 };
  const group = quota.headline?.group_id ? quota.groups?.find((g) => g.id === quota.headline?.group_id) : undefined;
  const own = (group?.windows ?? (quota.windows?.length ? quota.windows : quota.groups?.[0]?.windows) ?? []).filter((w) => !w.optional);
  const head = headlineWindow(quota);
  const worst = (list: QuotaWindow[]) => list.find((w) => w.id === head?.id) ?? [...list].sort((a, b) => (b.used_percent ?? -1) - (a.used_percent ?? -1))[0];
  const short = worst(own.filter((w) => w.period_minutes != null && w.period_minutes <= 1440));
  const long = worst(own.filter((w) => w.period_minutes == null || w.period_minutes > 1440));
  return { short, long, more: Math.max(0, allWindows(quota).length - Number(Boolean(short)) - Number(Boolean(long))) };
}

export const hasReset = (w: QuotaWindow, now: number) => Boolean(w.resets_at && new Date(w.resets_at).getTime() <= now);
/** Used up, and not reset since. */
export const isUsedUp = (w: QuotaWindow | undefined, now: number) => Boolean(w && (w.used_percent ?? 0) >= 100 && !hasReset(w, now));

/** The limit that is used up. The headline decides; after the provider has refused a request, any
 *  limit that is not optional can be the reason. */
export function usedUpWindow(quota: AccountQuota | undefined | null, now: number, refused = false): QuotaWindow | undefined {
  const head = headlineWindow(quota);
  if (isUsedUp(head, now)) return head;
  return refused ? allWindows(quota).find(({ window: w }) => !w.optional && isUsedUp(w, now))?.window : undefined;
}

/** One name per kind of limit, whatever the provider calls it:
 *  "Gemini · Weekly Limit" → "Gemini weekly", "Session (5h)" → "5-hour". */
export function limitLabel(raw: string): string {
  const parts = raw.split(' · ').map((part) =>
    part
      .trim()
      .replace(/^session \((\d+)h\)$/i, '$1-hour')
      .replace(/^five[ -]hour\b/i, '5-hour')
      .replace(/^(5-hour|daily|weekly|monthly) limit$/i, '$1'),
  );
  const last = parts.length - 1;
  if (last > 0) parts[last] = parts[last].replace(/^(Daily|Weekly|Monthly|Session|Limit)\b/, (word) => word.toLowerCase());
  return parts.join(' ');
}

/** "91% used", or for credits and money "3,880 of 10,000". */
export function usedText(w: QuotaWindow): string {
  if (w.unit !== 'percent' && w.used != null && w.total != null) {
    return w.unit === 'usd' ? `${usd(w.used)} of ${usd(w.total)}` : `${num(Math.round(w.used))} of ${num(Math.round(w.total))}`;
  }
  return w.used_percent == null ? '—' : `${percent(w.used_percent)} used`;
}

/** Never rounds a limit that is not used up to 100%, or one in use to 0%. */
export function percent(value: number): string {
  if (value > 0 && value < 1) return '<1%';
  if (value > 99 && value < 100) return '99%';
  return `${Math.round(value)}%`;
}

/** The line under a meter; the first that applies. */
export function windowNote(w: QuotaWindow, now: number): string {
  if (hasReset(w, now)) return 'Reset since the last check';
  if (w.runs_out_at && new Date(w.runs_out_at).getTime() > now) return `Runs out about ${moment(w.runs_out_at, now)}`;
  if (w.resets_at) return `Resets ${until(w.resets_at, now)}`;
  return w.note;
}

/** The exact time behind windowNote, for `title`. */
export const windowTime = (w: QuotaWindow) => w.runs_out_at ?? w.resets_at ?? undefined;
