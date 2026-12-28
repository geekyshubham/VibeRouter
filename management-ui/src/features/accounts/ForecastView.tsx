/* ForecastView — each provider's accounts taken together: how much is left, what
   the next reset gives back, and when it all runs out at the pace of the last
   hours. Every number is the backend's (GET /quota/forecast). */
import EmptyState from '../../components/EmptyState';
import ForecastChart from '../../components/ForecastChart';
import Meter from '../../components/Meter';
import Panel from '../../components/Panel';
import ProviderTile from '../../components/ProviderTile';
import QueryError, { StaleNotice } from '../../components/QueryError';
import Skeleton from '../../components/Skeleton';
import { absolute, moment, num, plural, until } from '../../lib/format';
import Icon from '../../lib/icons';
import { byLineOrder, providerMeta } from '../../lib/providers';
import { percent } from '../../lib/quota';
import type { ForecastPool, QuotaForecast } from '../../lib/types';
import { useForecast } from '../../lib/useConsoleData';
import { hasFailed } from '../../lib/useManagementQuery';
import { useNow } from '../../lib/useNow';

type Entry = QuotaForecast['providers'][number];

/** How long the accounts last, in one sentence. */
function outlook({ accounts, long }: Entry, horizon: number, now: number): string {
  if (!long) return 'These limits reset within a day, so there is nothing to forecast.';
  const pace = long.pace_percent_per_hour;
  if (pace == null) return 'The forecast starts after about 10 minutes of readings.';
  if (pace <= 0) return 'Nothing was used in the last 6 hours.';
  if (!long.empty_at) return `At the pace of the last 6 hours, this lasts at least ${plural(horizon, 'day')}.`;
  return `At the pace of the last 6 hours, ${accounts === 1 ? 'the account runs' : `all ${num(accounts)} accounts run`} out about ${moment(long.empty_at, now)}.`;
}

const WHY: Record<string, [one: string, many: string]> = {
  needs_sign_in: ['that needs you to sign in again', 'that need you to sign in again'],
  error: ['whose limits could not be read', 'whose limits could not be read'],
  checking: ['that is still being checked', 'that are still being checked'],
};
function notCounted(counts: Record<string, number> | undefined): string {
  const parts = Object.entries(counts ?? {}).flatMap(([why, n]) => (n > 0 ? [`${plural(n, 'account')} ${WHY[why]?.[n === 1 ? 0 : 1] ?? 'without readings'}`] : []));
  return parts.length ? `Not counted: ${parts.join(', ')}.` : '';
}

function PoolMeter({ pool }: { pool: ForecastPool }) {
  const now = useNow();
  const reset = pool.next_reset;
  return (
    <Meter
      label={pool.title}
      used={100 - pool.left_percent}
      note={reset ? `Resets ${until(reset.at, now)}, then ${percent(reset.left_after)} left` : undefined}
      noteTitle={absolute(reset?.at)}
    />
  );
}

export default function ForecastView() {
  const now = useNow();
  const q = useForecast();
  if (q.isLoading) {
    return (
      <Panel label="Forecast">
        <Skeleton rows={3} />
      </Panel>
    );
  }
  if (hasFailed(q)) return <QueryError what="the forecast" query={q} />;
  const list = [...(q.data?.providers ?? [])].sort((a, b) => byLineOrder(a.provider, b.provider));
  if (list.length === 0) {
    return (
      <Panel label="Forecast">
        <EmptyState Glyph={Icon.Clock} title="No forecast yet">
          It needs at least one account whose provider says how much is left.
        </EmptyState>
      </Panel>
    );
  }
  return (
    <>
      <StaleNotice what="the forecast" query={q} />
      {list.map((p) => {
        const { label } = providerMeta(p.provider);
        const chart = p.long && (p.long.pace_percent_per_hour ?? 0) > 0 ? p.long : null;
        const left = notCounted(p.not_counted);
        return (
          <Panel key={p.provider} label={label} className={`fc ${chart ? 'with-chart' : ''}`}>
            <div className="fc-head">
              <ProviderTile provider={p.provider} size={32} />
              <div>
                <h2>{label}</h2>
                <p>{p.accounts === 1 ? '1 account' : `${num(p.accounts)} accounts together`}</p>
              </div>
            </div>
            <div className="fc-text">
              <p>{outlook(p, q.data!.horizon_days, now)}</p>
              {left && <p className="hint">{left}</p>}
            </div>
            <div className="fc-pools">
              {p.short && <PoolMeter pool={p.short} />}
              {p.long && <PoolMeter pool={p.long} />}
            </div>
            {chart && (
              <div className="fc-chart">
                <ForecastChart provider={p.provider} label={`${label}, ${chart.title.toLowerCase()}, percent left`} pool={chart} height={200} busy={q.isError} />
              </div>
            )}
          </Panel>
        );
      })}
    </>
  );
}
