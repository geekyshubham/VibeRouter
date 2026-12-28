/* ============================================================================
   OverviewTab — the home page, in the order the questions come: is it working,
   what needs me, where do requests go and what did today cost, how busy was it,
   who runs out next, and what just happened.
   ========================================================================== */
import { useNavigate } from 'react-router-dom';
import PageHeader from '../components/PageHeader';
import Panel from '../components/Panel';
import QueryError, { StaleNotice } from '../components/QueryError';
import Skeleton from '../components/Skeleton';
import { useOnline } from '../context/OnlineContext';
import Attention from '../features/overview/Attention';
import Closest from '../features/overview/Closest';
import { condition } from '../features/overview/condition';
import Latest from '../features/overview/Latest';
import RouteMap from '../features/overview/RouteMap';
import Traffic from '../features/overview/Traffic';
import Icon from '../lib/icons';
import { addAccountPath } from '../lib/links';
import { useAccounts, useClientInfo } from '../lib/useConsoleData';
import { hasFailed } from '../lib/useManagementQuery';
import { useNow } from '../lib/useNow';

export default function OverviewTab() {
  const now = useNow();
  const navigate = useNavigate();
  const { online } = useOnline();
  const q = useAccounts();
  const { accounts, keys, all, counts, files, quota } = q;
  const client = useClientInfo();
  const loaded = q.data !== undefined;
  const failed = hasFailed(q);
  const first = loaded && all.length === 0;
  const reading = quota.data === undefined && !quota.isError;

  const { title, sub } = condition({ online, portOk: client.data?.client_port_ok !== false, address: client.endpoints.anthropic, loaded, failed, accounts, keys: keys.length, counts, now });

  return (
    <section className="view overview" aria-labelledby="page-title">
      <PageHeader
        title={title}
        sub={sub}
        actions={
          <>
            {!first && (
              <button className="btn btn-glass" onClick={() => navigate('/playground')}>
                <Icon.Message />
                Test request
              </button>
            )}
            <button className="btn btn-primary" onClick={() => navigate(addAccountPath())}>
              <Icon.Plus />
              Add account
            </button>
          </>
        }
      />

      <StaleNotice what="accounts" query={q} />
      {failed && online && <QueryError what="accounts" query={q} />}

      {!loaded ? (
        !failed && (
          <Panel label="Loading">
            <Skeleton rows={4} />
          </Panel>
        )
      ) : (
        <>
          <Attention accounts={all} />
          <RouteMap accounts={all} reading={reading} limits={quota.data !== null} />
          {!first && (
            <>
              <div className={`ov-grid ${quota.data === null ? 'single' : ''}`}>
                <Traffic files={[...files, ...keys.map((k) => k.file)]} onMac={client.data?.platform === 'darwin'} />
                {quota.data !== null && <Closest accounts={all} reading={reading} />}
              </div>
              <Latest accounts={accounts} />
            </>
          )}
        </>
      )}
    </section>
  );
}
