/* ============================================================================
   ModelsTab — which models the tools may use, at what list price, and what
   answers when one runs out:
     - the fallback chain (model-priority): tried in order when every account of
       the requested model is out
     - the model table: on or off (disabled-models), accounts, prices
     - the model sheet: /models?model=<id>
   Models come from GET /routing/models, prices from GET /pricing under the same
   ids. Prices are extra: without them the page still does everything else.
   ========================================================================== */
import { useCallback, useMemo, useState } from 'react';
import { Link, useSearchParams } from 'react-router-dom';
import { pluckArray } from '../lib/apiClient';
import type { ModelCatalogEntry } from '../lib/types';
import { num, plural } from '../lib/format';
import { priceSource, providersOf } from '../lib/models';
import { providerMeta } from '../lib/providers';
import { matchesWords } from '../lib/search';
import { usePricing, useRouting } from '../lib/useConsoleData';
import { hasFailed } from '../lib/useManagementQuery';
import Icon from '../lib/icons';
import PageHeader from '../components/PageHeader';
import Panel, { PanelHead } from '../components/Panel';
import EmptyState from '../components/EmptyState';
import Skeleton from '../components/Skeleton';
import QueryError, { StaleNotice } from '../components/QueryError';
import Segmented from '../components/Segmented';
import { providerNames } from '../components/ModelPicker';
import FallbackChain from '../features/models/FallbackChain';
import ModelSheet from '../features/models/ModelSheet';
import ModelTable, { type SortBy } from '../features/models/ModelTable';
import { SHOWN, useModelActions } from '../features/models/useModelActions';

type State = 'all' | 'on' | 'off';
const STATES = [
  { id: 'all', label: 'All' },
  { id: 'on', label: 'On' },
  { id: 'off', label: 'Off' },
] as const;
const SORTS = [
  { id: 'provider', label: 'By provider' },
  { id: 'name', label: 'Name' },
  { id: 'price', label: 'Price' },
] as const;

const NONE: ReadonlySet<string> = new Set();

export default function ModelsTab() {
  const q = useRouting();
  const pricing = usePricing();
  const actions = useModelActions();
  const [params, setParams] = useSearchParams();
  const [provider, setProvider] = useState('all');
  const [state, setState] = useState<State>('all');
  const [sort, setSort] = useState<SortBy>('provider');
  // Rows just switched stay in the On/Off view until it changes, so a row does not vanish under the pointer.
  const [touched, setTouched] = useState(NONE);
  const search = params.get('q') ?? '';
  const opened = params.get('model');

  const catalog = useMemo(() => pluckArray<ModelCatalogEntry>(q.data, 'models'), [q.data]);
  const chain = useMemo(() => pluckArray<string>(q.data, 'model-priority'), [q.data]);
  const outside = useMemo(() => {
    const chained = new Set(chain);
    return catalog.filter((m) => !chained.has(m.id));
  }, [catalog, chain]);
  const providers = useMemo(() => {
    const counts = new Map<string, number>();
    for (const m of outside) for (const key of new Set(providersOf(m).map((p) => providerMeta(p).key))) counts.set(key, (counts.get(key) ?? 0) + 1);
    return [...counts].sort((a, b) => b[1] - a[1]);
  }, [outside]);

  const matches = useCallback(
    (m: ModelCatalogEntry) => (provider === 'all' || providersOf(m).some((p) => providerMeta(p).key === provider)) && matchesWords(search, m.id, m.display_name, providerNames(m)),
    [provider, search],
  );
  const rows = useMemo(() => outside.filter((m) => (state === 'all' || (state === 'on') === !m.disabled || touched.has(m.id)) && matches(m)), [outside, state, touched, matches]);
  const on = rows.filter((m) => !m.disabled).length;
  const filtered = Boolean(search.trim()) || provider !== 'all' || state !== 'all';
  const inChain = search.trim() ? catalog.filter((m) => chain.includes(m.id) && matches(m)) : [];
  const modelsOn = catalog.filter((m) => !m.disabled).length;

  const { toggle: toggleModel, toggleMany } = actions;
  const toggle = useCallback(
    (id: string, next: boolean) => {
      setTouched((t) => new Set(t).add(id));
      void toggleModel(id, next);
    },
    [toggleModel],
  );
  /** Everything in the current view, in one write. Models in the chain are not in the view. */
  const toggleShown = async (next: boolean) => {
    const ids = rows.filter((m) => m.disabled === next).map((m) => m.id);
    setTouched((t) => new Set([...t, ...ids]));
    await toggleMany(ids, next);
  };

  const setParam = useCallback(
    (key: string, value: string | null, replace = true) =>
      setParams(
        (now) => {
          const next = new URLSearchParams(now);
          if (value) next.set(key, value);
          else next.delete(key);
          return next;
        },
        { replace },
      ),
    [setParams],
  );
  // The browser's Back closes the sheet.
  const open = useCallback((id: string) => setParam('model', id, false), [setParam]);

  const prices = pricing.data === null ? null : pricing.data?.models;

  return (
    <section className="view" aria-labelledby="page-title">
      <PageHeader
        title="Models"
        sub={catalog.length ? `${num(modelsOn)} of ${num(catalog.length)} are on. A model you turn off leaves the list in every connected tool.` : 'Which models your tools can use, and what answers when one runs out.'}
      />
      <StaleNotice what="models" query={q} />

      {q.isLoading ? (
        <>
          <Panel label="Fallback chain">
            <Skeleton shape="table" rows={3} height={48} />
          </Panel>
          <Panel label="Models">
            <Skeleton shape="table" rows={8} />
          </Panel>
        </>
      ) : hasFailed(q) ? (
        <QueryError what="models" query={q} />
      ) : catalog.length === 0 && chain.length === 0 ? (
        <Panel label="Models">
          <EmptyState
            Glyph={Icon.Layers}
            title="No models yet"
            action={
              <Link className="btn btn-primary" to="/accounts?add=1">
                <Icon.Plus />
                Add account
              </Link>
            }
          >
            Sign in to a provider and its models appear here with their list prices.
          </EmptyState>
        </Panel>
      ) : (
        <>
          <FallbackChain chain={chain} catalog={catalog} failover={Boolean(q.data?.['model-failover'])} actions={actions} onOpen={open} />

          <div className="toolbar models-bar">
            <label className="search">
              <Icon.Search />
              <input className="inp" placeholder="Search models" value={search} onChange={(e) => setParam('q', e.target.value)} aria-label="Search models" />
            </label>
            <Segmented
              label="Show models that are"
              value={state}
              options={STATES}
              onChange={(next) => {
                setState(next);
                setTouched(NONE);
              }}
            />
            {providers.length > 1 && (
              <select className="inp" aria-label="Provider" value={provider} onChange={(e) => setProvider(e.target.value)}>
                <option value="all">All providers</option>
                {providers.map(([key, n]) => (
                  <option key={key} value={key}>
                    {providerMeta(key).label} ({n})
                  </option>
                ))}
              </select>
            )}
            <span className="grow" />
            <Segmented label="Sort" value={sort} options={prices === null ? SORTS.slice(0, 2) : SORTS} onChange={setSort} />
          </div>

          {pricing.isError && pricing.data === undefined ? <QueryError what="prices" query={pricing} /> : <StaleNotice what="prices" query={pricing} />}

          <section className="glass panel flush models-panel" aria-labelledby="all-title">
            <PanelHead
              id="all-title"
              title={chain.length ? 'Other models' : 'All models'}
              sub={`${plural(rows.length, 'model')}${filtered ? ' shown' : ''}, ${num(on)} on`}
              actions={
                <>
                  <button className="btn btn-ghost btn-sm" disabled={on === rows.length} aria-disabled={actions.busy.has(SHOWN) || undefined} onClick={() => void toggleShown(true)}>
                    {filtered ? 'Turn on shown' : 'Turn all on'}
                  </button>
                  <button className="btn btn-ghost btn-sm" disabled={on === 0} aria-disabled={actions.busy.has(SHOWN) || undefined} onClick={() => void toggleShown(false)}>
                    {filtered ? 'Turn off shown' : 'Turn all off'}
                  </button>
                </>
              }
            />
            {rows.length === 0 ? (
              <EmptyState
                Glyph={Icon.Search}
                title="No matching models"
                action={
                  <button
                    className="btn btn-glass btn-sm"
                    onClick={() => {
                      setProvider('all');
                      setState('all');
                      setParam('q', null);
                    }}
                  >
                    Clear filters
                  </button>
                }
              >
                {inChain.length ? `${inChain.map((m) => m.id).join(', ')} ${inChain.length === 1 ? 'is' : 'are'} in the fallback chain above.` : 'Try another search or filter.'}
              </EmptyState>
            ) : (
              <ModelTable view={`${search}|${provider}|${state}|${sort}`} rows={rows} prices={prices} sort={sort} filtered={filtered} actions={actions} onOpen={open} onToggle={toggle} />
            )}
            {rows.length > 0 && (inChain.length > 0 || pricing.data) && (
              <div className="models-foot">
                {inChain.length > 0 && (
                  <p>
                    Also found in the fallback chain above: <span className="mono">{inChain.map((m) => m.id).join(', ')}</span>
                  </p>
                )}
                {pricing.data && (
                  <p>
                    US dollars per 1M tokens. {priceSource(pricing.data)}. <Link to="/settings#limits-title">Change in Settings</Link>
                  </p>
                )}
              </div>
            )}
          </section>
        </>
      )}
      <ModelSheet
        id={q.data ? opened : null}
        model={catalog.find((m) => m.id === opened)}
        chain={chain}
        pricing={pricing.data}
        actions={actions}
        onToggle={toggle}
        onClose={() => setParam('model', null)}
      />
    </section>
  );
}
