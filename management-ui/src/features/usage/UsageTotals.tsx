/* UsageTotals — the one figure of the page, four beside it, and the same usage
   over time. A comparison appears only when the days before are complete. */
import { useMemo, type ReactNode } from 'react';
import { num, tokens, usd } from '../../lib/format';
import { percent } from '../../lib/quota';
import type { UsageSummary } from '../../lib/types';
import { cacheShare, creditsText, daysIn, rangeTitle, usageColumns, type Metric } from '../../lib/usage';
import { useNow } from '../../lib/useNow';
import Panel from '../../components/Panel';
import Segmented from '../../components/Segmented';
import StackedColumns from '../../components/StackedColumns';

const METRICS = [
  { id: 'spend', label: 'Spend' },
  { id: 'tokens', label: 'Tokens' },
  { id: 'requests', label: 'Requests' },
] as const;
const FORMAT = { spend: usd, tokens, requests: num };

function Figure({ label, note, big, children }: { label: string; note?: ReactNode; big?: boolean; children: ReactNode }) {
  return (
    <div className={`usage-total ${big ? 'big' : ''}`}>
      <div className="lbl">{label}</div>
      <div className="val">{children}</div>
      <div className="sub">{note}</div>
    </div>
  );
}

/** "$11.80 more than the 7 days before". Nothing when the earlier days are not all recorded. */
function comparison({ previous, totals, from, to }: UsageSummary, isToday: boolean): string {
  if (!previous.complete) return '';
  const before = daysIn({ from, to }) === 1 ? 'the day before' : `the ${daysIn({ from, to })} days before`;
  // Today is not over, so a difference would say more about the hour than about the use.
  if (isToday) return `${usd(previous.cost_usd)} in all of yesterday`;
  const more = totals.cost_usd - previous.cost_usd;
  if (Math.abs(more) < 0.005) return `The same as ${before}`;
  return `${usd(Math.abs(more))} ${more > 0 ? 'more' : 'less'} than ${before}`;
}

export default function UsageTotals({ data, metric, onMetric, busy }: { data: UsageSummary; metric: Metric; onMetric: (metric: Metric) => void; busy: boolean }) {
  const now = useNow();
  const { totals } = data;
  const columns = useMemo(() => usageColumns(data, metric, now), [data, metric, now]);
  const hourly = data.bucket === 'hour';
  const title = rangeTitle(data);
  const priced = totals.cost_usd > 0 || totals.unpriced_tokens === 0;
  const cached = cacheShare(totals);
  const attempts = totals.requests + totals.failed;
  const name = METRICS.find((m) => m.id === metric)!.label;
  const heading = `${name} per ${hourly ? 'hour' : 'day'}`;
  const extra = [totals.estimated_tokens > 0 && `+${tokens(totals.estimated_tokens)} estimated`, totals.credits > 0 && `+${creditsText(totals.credits)}`]
    .filter((x): x is string => Boolean(x))
    .map((x) => x.replace(' ', '\u00a0')) // breaks between the two, not inside one
    .join(', ');

  return (
    <Panel label="Totals" className="usage-panel">
      <div className="usage-totals" data-busy={busy || undefined}>
        {priced ? (
          <Figure big label={title} note={comparison(data, title === 'Today')}>
            {usd(totals.cost_usd)}
          </Figure>
        ) : (
          <Figure big label={`${title}, no list prices`} note="Nothing here has a list price">
            {tokens(totals.tokens.total)} <small>tokens</small>
          </Figure>
        )}
        <div className="usage-more">
          {priced && (
            <Figure label="Tokens" note={extra}>
              {tokens(totals.tokens.total)}
            </Figure>
          )}
          <Figure label="Requests">{num(totals.requests)}</Figure>
          {/* The Mac app's history only has answered requests. */}
          {data.source === 'router' && (
            <Figure label="Failed attempts" note={totals.failed > 0 && `${percent((totals.failed / attempts) * 100)} of all attempts`}>
              {num(totals.failed)}
            </Figure>
          )}
          {cached !== null && (
            <Figure label="Read from cache" note="of all input">
              {percent(cached)}
            </Figure>
          )}
        </div>
      </div>

      <h2 className="panel-title">{heading}</h2>
      {hourly && data.source === 'device' ? (
        <p className="usage-nochart">Hours are not recorded for this source.</p>
      ) : (
        <StackedColumns
          label={`${heading} by provider`}
          first={hourly ? 'Hour' : 'Day'}
          data={columns}
          format={FORMAT[metric]}
          whole={metric !== 'spend'}
          height={200}
          busy={busy}
          actions={<Segmented label="Show" value={metric} options={METRICS} onChange={onMetric} />}
        />
      )}
    </Panel>
  );
}
