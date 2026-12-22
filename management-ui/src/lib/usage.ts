/* ============================================================================
   usage — combining daily usage reports into a date range, and CSV export.
   Tokens, estimated tokens and credits stay apart, as on the server.
   ========================================================================== */
import { asArray } from './apiClient';
import type { UsageDailyModelRow, UsageDailyProviderRow, UsageDailyResponse } from './types';

export interface UsageReport {
  totalTokens: number;
  totalEstimatedTokens: number;
  totalCostUSD: number;
  totalRequests: number;
  providers: UsageDailyProviderRow[];
  models: UsageDailyModelRow[];
  caveats: string[];
}

/** Adds up rows that share a key. Volumes in another unit are never added to a row. */
function sumRows<T extends UsageDailyModelRow | UsageDailyProviderRow>(rows: T[], keyOf: (row: T) => string): T[] {
  const byKey = new Map<string, T>();
  for (const row of rows) {
    const key = `${keyOf(row)}\n${row.volumeUnit}`;
    const sum = byKey.get(key);
    if (!sum) byKey.set(key, { ...row });
    else {
      sum.totalVolume += row.totalVolume;
      sum.estimatedCostUSD += row.estimatedCostUSD;
      sum.requestCount += row.requestCount;
    }
  }
  return [...byKey.values()].sort((a, b) => b.estimatedCostUSD - a.estimatedCostUSD || b.requestCount - a.requestCount);
}

export function combineDays(days: UsageDailyResponse[]): UsageReport {
  const total = (pick: (d: UsageDailyResponse) => number | undefined) => days.reduce((sum, d) => sum + (pick(d) ?? 0), 0);
  return {
    totalTokens: total((d) => d.totalTokens),
    totalEstimatedTokens: total((d) => d.totalEstimatedTokens),
    totalCostUSD: total((d) => d.totalCostUSD),
    totalRequests: total((d) => d.totalRequests),
    providers: sumRows(days.flatMap((d) => asArray<UsageDailyProviderRow>(d.providers)), (r) => r.providerID),
    models: sumRows(days.flatMap((d) => asArray<UsageDailyModelRow>(d.models)), (r) => `${r.providerID}\n${r.model}`),
    caveats: [...new Set(days.flatMap((d) => asArray<string>(d.caveats)))],
  };
}

const UNIT_NAME: Record<string, string> = { tokens: 'tokens', estimatedTokens: 'tokens (estimated)', credits: 'credits' };

function csvCell(value: string | number): string {
  let text = String(value);
  // A leading = + - @ would run as a formula when the file is opened in a spreadsheet.
  if (typeof value === 'string' && /^[=+\-@\t\r]/.test(text)) text = `'${text}`;
  return /[",\r\n]/.test(text) ? `"${text.replace(/"/g, '""')}"` : text;
}

/** One line per day, provider and model. */
export function usageCSV(days: UsageDailyResponse[]): string {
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
