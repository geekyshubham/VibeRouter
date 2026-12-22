/* QueryError — a failed load with the reason and a retry.
   StaleNotice — the same for a refresh that failed while older data is still
   on screen, so the page keeps working and says how old the data is. */
import type { UseQueryResult } from '@tanstack/react-query';
import { useOnline } from '../context/OnlineContext';
import { reason } from '../lib/errors';
import { timeAgo } from '../lib/format';
import Icon from '../lib/icons';

type Query = Pick<UseQueryResult<unknown>, 'data' | 'error' | 'isError' | 'dataUpdatedAt' | 'isFetching'> & { refetch: () => unknown };

function RetryButton({ query }: { query: Query }) {
  return (
    <button className="btn btn-glass btn-sm" onClick={() => void query.refetch()} aria-disabled={query.isFetching}>
      <Icon.Refresh />
      Retry
    </button>
  );
}

export default function QueryError({ what, query }: { what: string; query: Query }) {
  return (
    <div className="error-box" role="alert">
      <Icon.Alert />
      <span>
        Couldn't load {what}. {reason(query.error)}
      </span>
      <RetryButton query={query} />
    </div>
  );
}

export function StaleNotice({ what, query }: { what: string; query: Query }) {
  const { online } = useOnline();
  // The offline banner already covers a proxy that does not answer at all.
  if (!query.isError || query.data === undefined || !online) return null;
  return (
    <div className="stale" role="status">
      <Icon.Clock />
      <span>
        Couldn't refresh {what}. This is from {timeAgo(new Date(query.dataUpdatedAt).toISOString())}.
      </span>
      <RetryButton query={query} />
    </div>
  );
}
