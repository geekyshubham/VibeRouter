/* ============================================================================
   UsageByDatePanel — what was used on one day or over a range: totals, spend
   per day (ranges), then spend by provider and by model as horizontal bars,
   with a CSV export of the same days.

   Ranking is by cost, never by volume, because volumes arrive in unlike units
   (Kiro reports credits, everyone else tokens). Bars are one hue (magnitude);
   the provider swatch beside the name carries identity, and every bar has its
   value written next to it.
   ========================================================================== */
import { useState } from 'react';
import { dayLabel, num, plural, shiftDay, todayKey, tokens, usd, volume } from '../lib/format';
import type { UsageDailyResponse } from '../lib/types';
import { combineDays, download, usageCSV } from '../lib/usage';
import { useUsageDay } from '../context/UsageDayContext';
import { useUsageDaily, useUsageRange } from '../lib/useUsageDaily';
import { providerTint } from '../lib/providers';
import { hasFailed } from '../lib/useManagementQuery';
import Icon from '../lib/icons';
import ColumnChart from './ColumnChart';
import EmptyState from './EmptyState';
import LoadingBlock from './LoadingBlock';
import QueryError, { StaleNotice } from './QueryError';
import SectionHeader from './SectionHeader';
import Segmented from './Segmented';
import UsageDayPicker from './UsageDayPicker';

const MAX_ROWS = 10;
const PERIODS = [
  { id: 'day', label: 'Day' },
  { id: 'week', label: '7 days' },
  { id: 'month', label: '30 days' },
  { id: 'custom', label: 'Custom' },
] as const;
type Period = (typeof PERIODS)[number]['id'];

function BarRow({ name, tint, cost, vol, max }: { name: string; tint: string; cost: number; vol: string; max: number }) {
  const pct = max > 0 ? Math.max((cost / max) * 100, cost > 0 ? 2 : 0) : 0;
  return (
    <div className="bar-row">
      <div className="bar-name">
        <span className="bar-swatch" style={{ background: tint }} aria-hidden />
        <span title={name}>{name}</span>
      </div>
      <div className="bar-figs">
        <span className="mono">{vol}</span>
        {cost > 0 && <b>{usd(cost)}</b>}
      </div>
      <div className="bar-track" aria-hidden>
        <div className="bar-fill" style={{ width: `${pct}%` }} />
      </div>
    </div>
  );
}

export default function UsageByDatePanel() {
  const { day } = useUsageDay();
  const today = todayKey();
  const [period, setPeriod] = useState<Period>('day');
  const [custom, setCustom] = useState({ from: shiftDay(today, -13), to: today });
  const [by, setBy] = useState<'provider' | 'model'>('provider');
  const [showAll, setShowAll] = useState(false);

  const single = period === 'day';
  const from = period === 'custom' ? custom.from : shiftDay(today, period === 'week' ? -6 : -29);
  const to = period === 'custom' ? custom.to : today;
  const one = useUsageDaily(day);
  const range = useUsageRange(from, to, !single);

  const source = single ? one : range.index;
  const days: UsageDailyResponse[] = single ? (one.data ? [one.data] : []) : range.days;
  const loading = single ? one.isLoading : range.loading;
  const report = combineDays(days);
  const rows = by === 'provider' ? report.providers : report.models;
  const shown = showAll ? rows : rows.slice(0, MAX_ROWS);
  const maxCost = Math.max(...rows.map((r) => r.estimatedCostUSD), 0);
  const providerCount = new Set(report.providers.map((p) => p.providerID)).size;
  const modelCount = new Set(report.models.map((m) => `${m.providerID}\n${m.model}`)).size;
  const title = single ? dayLabel(day) : period === 'custom' ? `${dayLabel(from)} to ${dayLabel(to)}` : period === 'week' ? 'Last 7 days' : 'Last 30 days';
  const earliest = source.data?.earliestDay;

  return (
    <section className="glass panel" aria-labelledby="usage-title">
      <SectionHeader
        id="usage-title"
        Glyph={Icon.Activity}
        title={`Usage · ${title}`}
        sub={
          report.models.length
            ? `${plural(providerCount, 'provider')} · ${plural(modelCount, 'model')} · estimated at API list prices`
            : 'From your local coding sessions'
        }
        actions={
          <button
            className="btn btn-glass btn-sm"
            disabled={loading || range.missing.length > 0 || !report.models.length}
            onClick={() => download(single ? `viberouter-usage-${day}.csv` : `viberouter-usage-${from}-to-${to}.csv`, usageCSV(days), 'text/csv')}
          >
            <Icon.Download />
            Export CSV
          </button>
        }
      />
      <div className="toolbar">
        <Segmented label="Usage period" value={period} options={PERIODS} onChange={setPeriod} />
        {single && <UsageDayPicker />}
        {period === 'custom' && (
          <div className="day-nav" role="group" aria-label="Date range">
            <input
              className="inp mono"
              type="date"
              aria-label="From"
              value={from}
              min={earliest}
              max={to}
              onChange={(e) => e.target.value && setCustom((c) => ({ ...c, from: e.target.value }))}
            />
            <span className="small">to</span>
            <input
              className="inp mono"
              type="date"
              aria-label="To"
              value={to}
              min={from}
              max={today}
              onChange={(e) => e.target.value && setCustom((c) => ({ ...c, to: e.target.value }))}
            />
          </div>
        )}
      </div>

      <StaleNotice what="usage" query={source} />
      {range.missing.length > 0 && (
        <div className="error-box" role="alert" style={{ marginBottom: 'var(--s-4)' }}>
          <Icon.Alert />
          <span>{plural(range.missing.length, 'day')} could not be loaded, so these totals are too low.</span>
          <button className="btn btn-glass btn-sm" onClick={range.retry}>
            <Icon.Refresh />
            Retry
          </button>
        </div>
      )}

      {loading ? (
        <LoadingBlock rows={3} height={44} />
      ) : hasFailed(source) ? (
        <QueryError what="usage history" query={source} />
      ) : !report.models.length ? (
        <EmptyState Glyph={Icon.Activity} title={single ? `No usage recorded for ${day === today ? 'today yet' : 'this day'}` : 'No usage recorded in these days'}>
          {/* History starts when tracking starts — an empty older date is expected. */}
          {earliest && `Recorded history starts ${dayLabel(earliest)}. `}
          The VibeRouter app fills this in as it reads your coding sessions.
        </EmptyState>
      ) : (
        <>
          <div className="usage-totals">
            <div className="usage-total">
              <div className="lbl">Estimated spend</div>
              <div className="val">{usd(report.totalCostUSD)}</div>
            </div>
            <div className="usage-total">
              <div className="lbl">Tokens</div>
              <div className="val">{tokens(report.totalTokens)}</div>
              {report.totalEstimatedTokens > 0 && <div className="small">+{tokens(report.totalEstimatedTokens)} estimated</div>}
            </div>
            <div className="usage-total">
              <div className="lbl">Requests</div>
              <div className="val">{tokens(report.totalRequests)}</div>
            </div>
          </div>

          {!single && <SpendPerDay from={earliest && earliest > from ? earliest : from} to={to} days={days} />}

          <div className="toolbar" style={{ justifyContent: 'space-between' }}>
            <div className="label">Spend by {by}</div>
            <Segmented
              label="Group usage by"
              value={by}
              options={[
                { id: 'provider', label: 'Provider' },
                { id: 'model', label: 'Model' },
              ]}
              onChange={setBy}
            />
          </div>

          <div className="bars">
            {shown.map((row) => {
              const name = 'model' in row ? row.model : row.providerName || row.providerID;
              return (
                <BarRow
                  key={`${row.providerID}:${name}:${row.volumeUnit}`}
                  name={name}
                  tint={providerTint(row.providerID)}
                  cost={row.estimatedCostUSD}
                  vol={volume(row.totalVolume, row.volumeUnit)}
                  max={maxCost}
                />
              );
            })}
          </div>
          {rows.length > MAX_ROWS && (
            <button className="btn btn-ghost btn-sm" style={{ marginTop: 'var(--s-3)' }} onClick={() => setShowAll((s) => !s)}>
              {showAll ? 'Show fewer' : `Show all ${rows.length}`}
            </button>
          )}

          {/* Grok pins a whole session to its last-activity day and Copilot keeps no
              per-model split, so those days are labelled rather than presented as exact. */}
          {report.caveats.map((note) => (
            <div className="caveat" key={note}>
              <Icon.Info />
              <span>{note}</span>
            </div>
          ))}
        </>
      )}
    </section>
  );
}

function SpendPerDay({ from, to, days }: { from: string; to: string; days: UsageDailyResponse[] }) {
  const byDay = new Map(days.map((d) => [d.date, d]));
  const keys: string[] = [];
  for (let d = from; d <= to; d = shiftDay(d, 1)) keys.push(d);
  return (
    <div style={{ marginBottom: 'var(--s-5)' }}>
      <div className="label" style={{ marginBottom: 'var(--s-3)' }}>Spend per day</div>
      <ColumnChart
        summary={`Estimated spend per day over ${plural(keys.length, 'day')}`}
        first={dayLabel(from)}
        last={dayLabel(to)}
        columns={keys.map((key) => {
          const d = byDay.get(key);
          return {
            key,
            title: dayLabel(key),
            parts: [{ label: d ? `${num(d.totalRequests)} requests` : 'No usage', value: d?.totalCostUSD ?? 0, text: usd(d?.totalCostUSD), tone: 'ok' }],
          };
        })}
      />
    </div>
  );
}
