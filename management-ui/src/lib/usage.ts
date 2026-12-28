/* ============================================================================
   usage — the days the Usage page covers, its chart columns, and CSV export.
   Days are "2026-12-28" in the reader's time zone, never Date objects: a round
   trip through UTC would shift them. Tokens, estimates and credits stay apart,
   as on the server.
   ========================================================================== */
import apiClient, { asArray } from './apiClient';
import { dayKey, shiftDay, todayKey } from './format';
import { timeZone } from './timeZone';
import type { ColumnData } from '../components/StackedColumns';
import type { UsageDailyModelRow, UsageDailyResponse, UsageFigures, UsageRows, UsageSource, UsageSummary } from './types';

/* ------------------------------------------------------------------- DAYS */

export const PERIODS = [
  { id: 'today', label: 'Today', days: 1 },
  { id: '7', label: '7 days', days: 7 },
  { id: '30', label: '30 days', days: 30 },
  { id: '90', label: '90 days', days: 90 },
  { id: 'custom', label: 'Custom', days: 0 },
] as const;
export type Period = (typeof PERIODS)[number]['id'];
export interface Range {
  from: string;
  to: string;
}

/** The server sums at most this many days. */
export const MAX_DAYS = 400;

export const daysIn = ({ from, to }: Range) => Math.round((dateOf(to).getTime() - dateOf(from).getTime()) / 86_400_000) + 1;
/** Noon, so that a clock change never moves it to another day. */
const dateOf = (day: string) => new Date(`${day}T12:00:00`);
const isDay = (text: string | null): text is string => /^\d{4}-\d{2}-\d{2}$/.test(text ?? '') && !Number.isNaN(dateOf(text!).getTime());

/** What /usage?period=30 or /usage?from=…&to=… asks for. Seven days when it says nothing. */
export function readRange(params: URLSearchParams, today = todayKey()): Range & { period: Period } {
  const [from, to] = [params.get('from'), params.get('to')];
  if (isDay(from) && isDay(to) && from <= to && to <= today) return { period: 'custom', from: daysIn({ from, to }) > MAX_DAYS ? shiftDay(to, 1 - MAX_DAYS) : from, to };
  const period = PERIODS.find((p) => p.days && p.id === params.get('period')) ?? PERIODS[1];
  return { period: period.id, from: shiftDay(today, 1 - period.days), to: today };
}

/** "Dec 28", with the year when it is another one. */
export function shortDay(day: string, today = todayKey()): string {
  return dateOf(day).toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: day.slice(0, 4) === today.slice(0, 4) ? undefined : 'numeric' });
}

/** "today", "yesterday" or "Dec 22", for a sentence. */
export function dayWord(day: string, today = todayKey()): string {
  return day === today ? 'today' : day === shiftDay(today, -1) ? 'yesterday' : shortDay(day, today);
}

/** "Last 7 days", "Yesterday", "Sun, Dec 21", "Dec 1 to Dec 14". */
export function rangeTitle({ from, to }: Range, today = todayKey()): string {
  if (from === to) {
    if (from === today) return 'Today';
    if (from === shiftDay(today, -1)) return 'Yesterday';
    return `${dateOf(from).toLocaleDateString('en-US', { weekday: 'short' })}, ${shortDay(from, today)}`;
  }
  if (to === today) return `Last ${daysIn({ from, to })} days`;
  return `${shortDay(from, today)} to ${shortDay(to, today)}`;
}

/* ------------------------------------------------------------------ CHART */

export type Metric = 'spend' | 'tokens' | 'requests';
const VALUE = { spend: 'cost_usd', tokens: 'total_tokens', requests: 'requests' } as const;

const hour12 = (h: number) => `${h % 12 || 12} ${h % 24 < 12 ? 'AM' : 'PM'}`;

/** A column for every day or hour of the range, also the empty ones. A day from before the
 *  recording started is left out, or says so where the chart would have too few columns. */
export function usageColumns(summary: UsageSummary, metric: Metric, now = Date.now()): ColumnData[] {
  const today = dayKey(new Date(now));
  const byStart = new Map(summary.buckets.map((b) => [summary.bucket === 'hour' ? String(new Date(b.start).getTime()) : b.start, b.providers]));
  const column = (key: string, title: string, tick: string): ColumnData => {
    const providers = byStart.get(key) ?? [];
    const values: Record<string, number> = {};
    for (const p of providers) values[p.provider] = (values[p.provider] ?? 0) + p[VALUE[metric]];
    return { key, title, tick, values, failed: providers.reduce((n, p) => n + p.failed, 0) };
  };

  if (summary.bucket === 'hour') {
    const [y, m, d] = summary.from.split('-').map(Number);
    const [start, end] = [new Date(y, m - 1, d).getTime(), new Date(y, m - 1, d + 1).getTime()];
    // By elapsed hours: a day with a clock change has 23 or 25 of them.
    return Array.from({ length: Math.round((end - start) / 3600_000) }, (_, i) => {
      const at = start + i * 3600_000;
      const h = new Date(at).getHours();
      return column(String(at), at > now ? `${hour12(h)}, not yet` : `${hour12(h)} to ${hour12(h + 1)}`, hour12(h));
    });
  }

  const first = summary.sources.find((s) => s.id === summary.source)?.first_day ?? summary.from;
  const earliest = shiftDay(summary.to, -6);
  const from = first <= summary.from ? summary.from : first < earliest ? first : earliest > summary.from ? earliest : summary.from;
  const out: ColumnData[] = [];
  const short = daysIn({ from, to: summary.to }) <= 14;
  for (let day = from; day <= summary.to; day = shiftDay(day, 1)) {
    const name = shortDay(day, today);
    // "Dec 22, 23, 24": the month is written once, and again when it changes.
    const tick = day === today ? 'Today' : short && out.length && !day.endsWith('-01') ? String(Number(day.slice(8))) : dateOf(day).toLocaleDateString('en-US', { month: 'short', day: 'numeric' });
    out.push(column(day, day < first ? `${name}, not recorded` : day === today ? 'Today' : `${dateOf(day).toLocaleDateString('en-US', { weekday: 'short' })}, ${name}`, tick));
  }
  return out;
}

/* ---------------------------------------------------------------- FIGURES */

/** Kiro plan credits: "312 credits", "4.5 credits". */
export function creditsText(value: number): string {
  const text = value >= 100 ? Math.round(value).toLocaleString('en-US') : String(Number(value.toFixed(value < 1 ? 2 : 1)));
  return `${text} ${text === '1' ? 'credit' : 'credits'}`;
}

/** The part of all input that came from the cache, 0 to 100, or null without input. */
export function cacheShare({ tokens }: UsageFigures): number | null {
  const all = tokens.input + tokens.cache_read + tokens.cache_write;
  return all > 0 ? (tokens.cache_read / all) * 100 : null;
}

export const updatedDay = (iso: string) => (iso ? dayWord(dayKey(new Date(iso))) : '');

/* -------------------------------------------------------------------- CSV */

const UNIT_NAME: Record<string, string> = { tokens: 'tokens', estimatedTokens: 'tokens (estimated)', credits: 'credits' };

function csvCell(value: string | number): string {
  let text = String(value);
  // A leading = + - @ would run as a formula when the file is opened in a spreadsheet.
  if (typeof value === 'string' && /^[=+\-@\t\r]/.test(text)) text = `'${text}`;
  return /[",\r\n]/.test(text) ? `"${text.replace(/"/g, '""')}"` : text;
}

/** One line per day, provider and model. */
export function usageCSV(days: Pick<UsageDailyResponse, 'date' | 'models'>[]): string {
  const lines: (string | number)[][] = [['date', 'provider', 'model', 'volume', 'unit', 'requests', 'estimated_cost_usd']];
  for (const day of [...days].sort((a, b) => a.date.localeCompare(b.date))) {
    for (const m of asArray<UsageDailyModelRow>(day.models)) {
      const volume = m.volumeUnit === 'credits' ? m.totalVolume / 1000 : m.totalVolume; // stored as millicredits
      lines.push([day.date, m.providerName || m.providerID, m.model, volume, UNIT_NAME[m.volumeUnit] ?? m.volumeUnit, m.requestCount, Number(m.estimatedCostUSD.toFixed(6))]);
    }
  }
  return lines.map((l) => l.map(csvCell).join(',')).join('\r\n') + '\r\n';
}

/** Saves text as a file from the browser. */
export function download(name: string, text: string, type = 'text/plain'): void {
  const url = URL.createObjectURL(new Blob([text], { type: `${type};charset=utf-8` }));
  const a = document.createElement('a');
  a.href = url;
  a.download = name;
  a.click();
  setTimeout(() => URL.revokeObjectURL(url), 10_000);
}

/** Downloads GET /usage/rows for the given days as CSV. Throws what the request throws. */
export async function exportUsage(from: string, to: string, source: UsageSource = 'router'): Promise<void> {
  const query = new URLSearchParams({ from, to, tz: timeZone(), source });
  const { days } = await apiClient.get<UsageRows>(`/usage/rows?${query}`);
  download(`viberouter-usage-${from === to ? from : `${from}-to-${to}`}.csv`, usageCSV(asArray(days)), 'text/csv');
}
