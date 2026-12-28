/* Latest — the newest requests as they come in, answered or not. */
import { Link } from 'react-router-dom';
import DataTable from '../../components/DataTable';
import Panel from '../../components/Panel';
import ProviderTile from '../../components/ProviderTile';
import QueryError from '../../components/QueryError';
import { explainReason } from '../../lib/errors';
import { absolute, duration, num, timeAgo, tokens, usd } from '../../lib/format';
import { accountPath } from '../../lib/links';
import { privateText } from '../../lib/privacy';
import { providerMeta } from '../../lib/providers';
import type { RequestEntry } from '../../lib/types';
import { useUsageRequests, type Account } from '../../lib/useConsoleData';
import { hasFailed } from '../../lib/useManagementQuery';
import { useNow } from '../../lib/useNow';

const promptTokens = (r: RequestEntry) => r.tokens.input + r.tokens.cache_read + r.tokens.cache_write;

export default function Latest({ accounts }: { accounts: Account[] }) {
  useNow(10_000); // "12s ago" moves on
  const q = useUsageRequests(8);
  // This backend does not keep them.
  if (q.data === null) return null;
  const nameOf = (r: RequestEntry) => accounts.find((a) => a.file.name === r.account.name);

  return (
    <Panel
      id="latest-title"
      title="Latest requests"
      flush
      className="latest"
      actions={
        <Link className="link latest-all" to="/logs?view=failed">
          All failed requests
        </Link>
      }
    >
      {hasFailed(q) ? (
        <div className="pad">
          <QueryError what="the latest requests" query={q} />
        </div>
      ) : q.requests.length === 0 ? (
        <p className="nothing pad">{q.isLoading ? 'Reading the latest requests' : 'The next request from a tool appears here.'}</p>
      ) : (
        <DataTable
          label="Latest requests"
          rows={q.requests}
          rowKey={(r) => r.id}
          rowClass={(r) => (r.ok ? undefined : 'failed')}
          columns={[
            { id: 'time', head: 'Time', width: '92px', cell: (r) => <span title={absolute(r.at)}>{timeAgo(r.at)}</span> },
            {
              id: 'model',
              head: 'Model',
              phone: 'main',
              cell: (r) => (
                <span className="cell-name">
                  <ProviderTile provider={r.model.startsWith('kiro/') ? 'kiro' : r.provider} size={20} />
                  <span className="mono" title={r.model}>
                    {r.model}
                  </span>
                </span>
              ),
            },
            {
              id: 'account',
              head: 'Account',
              cell: (r) => {
                const account = nameOf(r);
                return (
                  <span className="latest-account">
                    {account ? <Link to={accountPath(account.file.name)}>{account.name}</Link> : <span>{r.account.label.toLowerCase() === r.provider ? providerMeta(r.provider).label : privateText(r.account.label)}</span>}
                    {!r.ok && <span className="tone-bad">{explainReason(r.reason, r.status, providerMeta(r.model.startsWith('kiro/') ? 'kiro' : r.provider).label)}</span>}
                  </span>
                );
              },
            },
            {
              id: 'in',
              head: 'Tokens in',
              align: 'right',
              phoneLabel: 'In',
              cell: (r) => (r.ok ? <span title={`${num(r.tokens.input)} new, ${num(r.tokens.cache_read)} read from cache, ${num(r.tokens.cache_write)} written to cache`}>{tokens(promptTokens(r))}</span> : null),
            },
            { id: 'out', head: 'Tokens out', align: 'right', phoneLabel: 'Out', cell: (r) => (r.ok ? tokens(r.tokens.output) : null) },
            { id: 'took', head: 'Took', align: 'right', cell: (r) => duration(r.latency_ms) },
            { id: 'spend', head: 'Spend', align: 'right', phone: 'figure', cell: (r) => (r.ok ? r.cost_usd === null ? <span className="muted">No price</span> : usd(r.cost_usd) : <span className="tone-bad">Failed</span>) },
          ]}
        />
      )}
    </Panel>
  );
}
