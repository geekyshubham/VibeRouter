/* ============================================================================
   AccountsTab — every signed-in account, grouped by provider: how much of its
   limits is used, what is wrong with it, and whether VibeRouter uses it.
   The address keeps the view: ?q= search, ?state= filter, ?provider=, ?view=
   forecast, ?account=<file name> opens its sheet, ?add= the add-account sheet
   (1 to choose, or a provider), with &for=<file name> to sign in again.
   ========================================================================== */
import { useEffect, useState } from 'react';
import { useSearchParams } from 'react-router-dom';
import EmptyState from '../components/EmptyState';
import Filters from '../components/Filters';
import PageHeader from '../components/PageHeader';
import Panel from '../components/Panel';
import QueryError, { StaleNotice } from '../components/QueryError';
import Segmented from '../components/Segmented';
import Skeleton from '../components/Skeleton';
import { useOnline } from '../context/OnlineContext';
import { useToast } from '../context/ToastContext';
import AccountSheet from '../features/accounts/AccountSheet';
import AddAccountSheet from '../features/accounts/AddAccountSheet';
import ForecastView from '../features/accounts/ForecastView';
import { useGroups, type Sort } from '../features/accounts/order';
import ProviderGroup from '../features/accounts/ProviderGroup';
import { failed } from '../lib/errors';
import { ago, num, plural } from '../lib/format';
import { STATE_LABEL, statesOf, type AccountState } from '../lib/health';
import Icon from '../lib/icons';
import { providerMeta } from '../lib/providers';
import { matchesWords } from '../lib/search';
import { useAccountActions } from '../lib/useAccountActions';
import { useAccounts, useCheckLimits, useClientInfo, useProviders, useProviderStatus, type Account } from '../lib/useConsoleData';
import { hasFailed } from '../lib/useManagementQuery';
import { useMediaQuery } from '../lib/useMediaQuery';
import { useNow } from '../lib/useNow';

const SORT_KEY = 'vr_acct_sort';
const savedSort = (): Sort => {
  try {
    return localStorage.getItem(SORT_KEY) === 'name' ? 'name' : 'urgent';
  } catch {
    return 'urgent';
  }
};
/** Ready first here: the row reads from good to bad to off. */
const FILTER_ORDER: AccountState[] = ['ready', 'limited', 'paused', 'sign_in', 'failing', 'off'];

/** "Limits checked 2 min ago." */
function Checked({ quota }: { quota: ReturnType<typeof useAccounts>['quota'] }) {
  const now = useNow();
  const times = (quota.data?.accounts ?? []).flatMap((a) => (a.checked_at ? [new Date(a.checked_at).getTime()] : []));
  return times.length ? <> Limits checked {ago(Math.max(...times), now)}.</> : null;
}

export default function AccountsTab() {
  const { online } = useOnline();
  const { toast } = useToast();
  const phone = useMediaQuery('(max-width: 640px)');
  const q = useAccounts();
  const { accounts, keys, keysLoaded, all, counts, quota } = q;
  const providers = useProviders();
  const { statusOf } = useProviderStatus();
  const client = useClientInfo();
  const { check, busy: checking } = useCheckLimits();
  const actions = useAccountActions();
  const [params, setParams] = useSearchParams();
  const [sort, setSort] = useState(savedSort);
  const [renaming, setRenaming] = useState(false);
  // One tick late: after a link from another page, the shell moves focus to this page first.
  const [ready, setReady] = useState(false);
  useEffect(() => setReady(true), []);

  /** Changes some of the address and keeps the rest. Opening a sheet is a step that Back undoes. */
  const go = (change: Record<string, string | null>, replace = true) => {
    const next = new URLSearchParams(params);
    for (const [key, value] of Object.entries(change)) {
      if (value) next.set(key, value);
      else next.delete(key);
    }
    // At once, or a letter typed on a slow computer would start from the address before it.
    setParams(next, { replace, flushSync: true });
  };

  const search = params.get('q') ?? '';
  const states = statesOf(params.get('state'));
  const provider = params.get('provider');
  const forecast = params.get('view') === 'forecast' && quota.data !== null;
  const add = params.get('add');
  const openName = params.get('account');
  const opened = all.find((a) => a.file.name === openName);
  const byFile = (name: string | null) => accounts.find((a) => a.file.name === name);

  // A link to an account that was removed since.
  const gone = Boolean(openName && !opened && q.data !== undefined && !q.isFetching && keysLoaded);
  useEffect(() => {
    if (!gone) return;
    toast('That account is no longer here');
    go({ account: null });
    // eslint-disable-next-line react-hooks/exhaustive-deps -- once per missing account
  }, [gone]);

  const inProvider = (a: Account) => !provider || [provider.toLowerCase(), providerMeta(provider).key].includes(a.provider.key);
  const onlyLabel = all.find(inProvider)?.provider.label ?? providerMeta(provider).label;
  const matches = (a: Account) =>
    inProvider(a) && (!states || states.includes(a.state)) && matchesWords(search, a.name, a.file.label, a.file.email, a.file.name, a.provider.label, a.plan?.label);
  const groups = useGroups(all, matches, { sort, filter: [search, params.get('state'), provider].join('|'), limitsKnown: Boolean(quota.data) });

  const limits = Boolean(quota.data);
  const on = accounts.length - counts.off;
  const filters = [
    { id: 'all', label: 'All', count: all.length },
    ...FILTER_ORDER.map((id) => ({ id: id as string, label: STATE_LABEL[id], count: all.filter((a) => a.state === id).length })).filter((f) => f.count > 0 || states?.includes(f.id as AccountState)),
  ];
  // An old ?state=issue link means three states, so no single button is pressed.
  const pressed = !states ? 'all' : states.length === 1 ? states[0] : '';

  const viewSwitch = quota.data !== null && all.length > 0 && (
    <Segmented
      label="View"
      value={forecast ? 'forecast' : 'accounts'}
      onChange={(view) => go({ view: view === 'forecast' ? view : null })}
      options={[
        { id: 'accounts', label: 'Accounts' },
        { id: 'forecast', label: 'Forecast' },
      ]}
    />
  );
  const addButton = (
    <button className="btn btn-primary" onClick={() => go({ add: '1', for: null, account: null }, false)}>
      <Icon.Plus />
      Add account
    </button>
  );

  return (
    <section className="view accounts" aria-labelledby="page-title">
      <PageHeader
        title="Accounts"
        sub={
          all.length > 0 ? (
            <>
              {accounts.length > 0 && (on === 0 ? 'All accounts are off.' : `${num(counts.ready)} of ${num(on)} ready.`)}
              {keys.length > 0 && ` ${plural(keys.length, 'API key')} of other providers.`}
              <Checked quota={quota} />
            </>
          ) : undefined
        }
        actions={
          <>
            {!phone && viewSwitch}
            <button
              className={`btn btn-glass ${checking ? 'is-busy' : ''}`}
              aria-disabled={checking || undefined}
              onClick={() => {
                // The banner already says when nothing answers.
                if (!checking) check().catch((err) => online && toast(failed("Couldn't check the limits", err), 'bad'));
              }}
            >
              <Icon.Refresh />
              Refresh
            </button>
            {/* An empty page has the button in its middle. */}
            {!(q.data !== undefined && all.length === 0) && addButton}
          </>
        }
      />

      <StaleNotice what="accounts" query={q} />
      {hasFailed(quota) && online && !hasFailed(q) ? <QueryError what="the limits" query={quota} /> : <StaleNotice what="the limits" query={quota} />}

      {all.length > 0 && (!forecast || phone) && (
        <div className="acct-tools">
          {!forecast && (
            <>
              <label className="search">
                <Icon.Search />
                <input className="inp" placeholder="Search accounts" aria-label="Search accounts" value={search} onChange={(e) => go({ q: e.target.value })} />
              </label>
              <Filters label="Filter by state" value={pressed} onChange={(id) => go({ state: id === 'all' ? null : id })} options={filters} />
              {provider && (
                <button className="btn btn-glass btn-sm acct-only" onClick={() => go({ provider: null })} aria-label={`Show all providers, not only ${onlyLabel}`}>
                  Only {onlyLabel}
                  <Icon.X />
                </button>
              )}
            </>
          )}
          <div className="acct-views">
            {phone && viewSwitch}
            {!forecast && (
              <Segmented
                label="Sort by"
                value={sort}
                onChange={(next) => {
                  setSort(next);
                  try {
                    localStorage.setItem(SORT_KEY, next);
                  } catch {
                    /* the choice lasts until the page closes */
                  }
                }}
                options={[
                  { id: 'urgent', label: 'Most urgent' },
                  { id: 'name', label: 'Name' },
                ]}
              />
            )}
          </div>
        </div>
      )}

      {q.isLoading ? (
        <Panel label="Accounts">
          <Skeleton rows={5} />
        </Panel>
      ) : hasFailed(q) ? (
        <QueryError what="accounts" query={q} />
      ) : all.length === 0 ? (
        <Panel label="Accounts">
          <EmptyState Glyph={Icon.Users} title="No accounts yet" action={addButton}>
            Sign in with a plan you already pay for. Your tools then use it through one address.
          </EmptyState>
        </Panel>
      ) : forecast ? (
        <ForecastView />
      ) : groups.length === 0 ? (
        <Panel label="Accounts">
          <EmptyState
            Glyph={Icon.Search}
            title="No account matches"
            action={
              <button className="btn btn-glass" onClick={() => go({ q: null, state: null, provider: null })}>
                Clear filters
              </button>
            }
          />
        </Panel>
      ) : (
        groups.map((group) => (
          <ProviderGroup
            key={group.provider.key}
            group={group}
            actions={actions}
            service={statusOf(group.provider.key)}
            limits={limits}
            phone={phone}
            switchable={providers.data != null}
            onMac={client.data?.app === 'mac'}
            onOpen={(a, rename = false) => {
              setRenaming(rename);
              go({ account: a.file.name }, false);
            }}
          />
        ))
      )}

      <AccountSheet
        account={ready && !add ? opened : undefined}
        actions={actions}
        renaming={renaming}
        setRenaming={setRenaming}
        onClose={() => {
          setRenaming(false);
          go({ account: null });
        }}
      />
      <AddAccountSheet
        open={ready && add !== null && (!params.get('for') || q.data !== undefined)}
        step={add ?? '1'}
        again={byFile(params.get('for'))}
        accounts={accounts}
        actions={actions}
        onStep={(step) => go({ add: step, for: null })}
        onClose={() => go({ add: null, for: null })}
      />
    </section>
  );
}

