/* ============================================================================
   ModelsTab — model routing policy:
     - which models may be served at all (disabled-models)
     - the fallback chain (model-priority): when every account of the requested
       model is out, the next model in the chain (any provider) answers instead
   All state lives in GET /routing/models. Turning models on or off names only
   those models, so a list that is old or failed to load can never overwrite the
   rest. Changes show at once and are taken back if the write fails; only the row
   being saved locks.
   ========================================================================== */
import { memo, useCallback, useMemo, useRef, useState } from 'react';
import { useSearchParams } from 'react-router-dom';
import { useQueryClient } from '@tanstack/react-query';
import apiClient, { asArray, pluckArray } from '../lib/apiClient';
import type { ModelCatalogEntry, ModelRoutingResponse } from '../lib/types';
import { providerMeta } from '../lib/providers';
import { plural } from '../lib/format';
import { failed } from '../lib/errors';
import { matchesWords } from '../lib/search';
import { useRouting } from '../lib/useConsoleData';
import { hasFailed } from '../lib/useManagementQuery';
import { useBusy } from '../lib/useBusy';
import { useOptimisticWrite } from '../lib/useOptimisticWrite';
import Icon from '../lib/icons';
import PageHeader from '../components/PageHeader';
import SectionHeader from '../components/SectionHeader';
import EmptyState from '../components/EmptyState';
import LoadingBlock from '../components/LoadingBlock';
import QueryError, { StaleNotice } from '../components/QueryError';
import ProviderLogo from '../components/ProviderLogo';
import Segmented from '../components/Segmented';
import Switch from '../components/Switch';
import ModelPicker, { providerNames } from '../components/ModelPicker';
import { useToast } from '../context/ToastContext';
import { useConfirm } from '../context/ConfirmContext';

const PATH = '/routing/models';
/** Busy marker for the chain, whose order is one value and is saved as one. */
const CHAIN = '#chain';
const UNDO_MS = 10_000;

type State = 'all' | 'on' | 'off';
const STATES = [
  { id: 'all', label: 'All' },
  { id: 'on', label: 'On' },
  { id: 'off', label: 'Off' },
] as const;

const setDisabled = (ids: ReadonlySet<string>, disabled: boolean) => (d: ModelRoutingResponse) => ({
  ...d,
  models: asArray<ModelCatalogEntry>(d.models).map((m) => (ids.has(m.id) ? { ...m, disabled } : m)),
});
const setChain = (chain: string[]) => (d: ModelRoutingResponse) => ({ ...d, 'model-priority': chain });

function Availability({ m }: { m: ModelCatalogEntry }) {
  return (
    <span className={`pill ${m.disabled ? '' : m.available > 0 ? 'ok' : 'warn'}`}>
      {m.disabled ? 'Off' : m.available > 0 ? `${plural(m.available, 'account')} ready` : 'No account ready'}
    </span>
  );
}

const ModelRow = memo(function ModelRow({
  m,
  busy,
  chainBusy,
  onToggle,
  onChain,
}: {
  m: ModelCatalogEntry;
  busy: boolean;
  chainBusy: boolean;
  onToggle: (id: string, on: boolean) => void;
  onChain: (id: string) => void;
}) {
  return (
    <div className="list-row" data-model={m.id}>
      <div className="row-main">
        <ProviderLogo provider={asArray<string>(m.providers)[0]} size={28} />
        <div className="row-info">
          <div className="row-title">
            <span className="mono model-id">{m.id}</span>
          </div>
          <div className="row-meta">{providerNames(m) || 'No active account'}</div>
        </div>
      </div>
      <div className="row-aside">
        <Availability m={m} />
        <div className="row-actions">
          {!m.disabled && (
            <button className="btn btn-ghost btn-sm" aria-disabled={chainBusy} onClick={() => !chainBusy && onChain(m.id)} aria-label={`Add ${m.id} to the fallback chain`}>
              <Icon.Plus />
              Chain
            </button>
          )}
          <Switch checked={!m.disabled} onChange={(on) => onToggle(m.id, on)} label={`Serve ${m.id}`} busy={busy} />
        </div>
      </div>
    </div>
  );
});

export default function ModelsTab() {
  const qc = useQueryClient();
  const { toast } = useToast();
  const confirm = useConfirm();
  const q = useRouting();
  const [params, setParams] = useSearchParams();
  const { busy, run } = useBusy();
  const write = useOptimisticWrite<ModelRoutingResponse>(PATH);
  const [provider, setProvider] = useState('all');
  const [state, setState] = useState<State>('all');
  // Rows just switched stay in the On/Off view until it changes, so a row does not vanish under the pointer.
  const [touched, setTouched] = useState<ReadonlySet<string>>(new Set());
  const [adding, setAdding] = useState('');
  const chainRef = useRef<HTMLOListElement>(null);
  const search = params.get('q') ?? '';

  const catalog = useMemo(() => pluckArray<ModelCatalogEntry>(q.data, 'models'), [q.data]);
  const chain = useMemo(() => pluckArray<string>(q.data, 'model-priority'), [q.data]);
  const failover = Boolean(q.data?.['model-failover']);
  const byID = useMemo(() => new Map(catalog.map((m) => [m.id, m])), [catalog]);

  const outside = useMemo(() => {
    const chained = new Set(chain);
    return catalog.filter((m) => !chained.has(m.id)).sort((a, b) => a.id.localeCompare(b.id));
  }, [catalog, chain]);
  const providerIds = useMemo(() => {
    const counts = new Map<string, number>();
    outside.forEach((m) => asArray<string>(m.providers).forEach((p) => counts.set(p, (counts.get(p) ?? 0) + 1)));
    return [...counts.entries()].sort((a, b) => b[1] - a[1]);
  }, [outside]);
  const rows = outside.filter(
    (m) =>
      (provider === 'all' || asArray<string>(m.providers).includes(provider)) &&
      (state === 'all' || (state === 'on') === !m.disabled || touched.has(m.id)) &&
      matchesWords(search, m.id, m.display_name, providerNames(m)),
  );
  const rowsOn = rows.filter((m) => !m.disabled).length;
  const addable = outside.filter((m) => !m.disabled);
  const filtered = Boolean(search.trim()) || provider !== 'all' || state !== 'all';
  const chainBusy = busy.has(CHAIN);

  const currentChain = useCallback(() => pluckArray<string>(qc.getQueryData<ModelRoutingResponse>(['mgmt', PATH]), 'model-priority'), [qc]);

  const saveChain = useCallback(
    async (next: string[], done?: string, undo?: () => void) => {
      const before = currentChain();
      try {
        await run(CHAIN, () => write(setChain(next), setChain(before), () => apiClient.put('/routing/model-priority', { value: next })));
        if (done) toast(done, 'ok', undo && { action: { label: 'Undo', run: undo }, duration: UNDO_MS });
      } catch (err) {
        toast(failed("Couldn't save the fallback chain", err), 'bad');
      }
    },
    [currentChain, run, write, toast],
  );

  const putBack = useCallback(
    (id: string, index: number) => {
      const now = currentChain();
      if (!now.includes(id)) return saveChain([...now.slice(0, index), id, ...now.slice(index)]);
    },
    [currentChain, saveChain],
  );

  const addToChain = useCallback(
    (id: string) => {
      const now = currentChain();
      if (!now.includes(id)) void saveChain([...now, id], `${id} added to the fallback chain`);
    },
    [currentChain, saveChain],
  );

  const removeFromChain = (id: string) => {
    const now = currentChain();
    void saveChain(
      now.filter((m) => m !== id),
      `${id} removed from the fallback chain`,
      () => void putBack(id, now.indexOf(id)),
    );
  };

  const toggle = useCallback(
    async (id: string, on: boolean) => {
      setTouched((t) => new Set(t).add(id));
      const ids = new Set([id]);
      try {
        await run(id, () => write(setDisabled(ids, !on), setDisabled(ids, on), () => apiClient.patch('/routing/disabled-models', { model: id, disabled: !on })));
      } catch (err) {
        toast(failed(`Couldn't turn ${on ? 'on' : 'off'} ${id}`, err), 'bad');
        return;
      }
      // A step that is off keeps its place, but losing a fallback is worth saying.
      if (!on && currentChain().includes(id)) {
        toast(`${id} is off. The fallback chain skips it.`, 'ok', { duration: UNDO_MS, action: { label: 'Undo', run: () => void toggle(id, true) } });
      }
    },
    [currentChain, run, write, toast],
  );

  /** Turns every model in the current view on or off in one write. Chained models are not in the view. */
  const setShown = async (on: boolean) => {
    const ids = rows.filter((m) => m.disabled === on).map((m) => m.id);
    if (ids.length === 0) return;
    const ok =
      on ||
      (await confirm({
        title: `Turn off ${plural(ids.length, 'model')}?`,
        body: 'They leave the model list of every connected tool, and requests for them are refused.',
        confirmLabel: `Turn off ${ids.length}`,
        danger: true,
      }));
    if (!ok) return;
    const set = new Set(ids);
    setTouched((t) => new Set([...t, ...ids]));
    try {
      await run('#shown', () => write(setDisabled(set, !on), setDisabled(set, on), () => apiClient.patch('/routing/disabled-models', { models: ids, disabled: !on })));
      toast(`${plural(ids.length, 'model')} turned ${on ? 'on' : 'off'}`, 'ok');
    } catch (err) {
      toast(failed(`Couldn't turn ${on ? 'on' : 'off'} ${plural(ids.length, 'model')}`, err), 'bad');
    }
  };

  const move = (id: string, delta: -1 | 1) => {
    if (chainBusy) return;
    const next = currentChain();
    const from = next.indexOf(id);
    const to = from + delta;
    if (from < 0 || to < 0 || to >= next.length) return;
    [next[from], next[to]] = [next[to], next[from]];
    void saveChain(next);
    // The row moves in the document, which can drop focus. At either end the pressed arrow goes away, so use the other one.
    const dir = to === 0 ? 'down' : to === next.length - 1 ? 'up' : delta < 0 ? 'up' : 'down';
    requestAnimationFrame(() => chainRef.current?.querySelector<HTMLElement>(`[data-model="${CSS.escape(id)}"] [data-move="${dir}"]`)?.focus());
  };

  const setFailover = async (on: boolean) => {
    const set = (v: boolean) => (d: ModelRoutingResponse) => ({ ...d, 'model-failover': v });
    try {
      await run('#failover', () => write(set(on), set(!on), () => apiClient.patch('/routing/model-failover', { value: on })));
    } catch (err) {
      toast(failed("Couldn't change the fallback chain", err), 'bad');
    }
  };

  return (
    <section className="view" aria-labelledby="page-title">
      <PageHeader
        title="Models"
        sub={
          catalog.length
            ? `${catalog.filter((m) => !m.disabled).length} of ${catalog.length} models are on. A model you turn off leaves the list in every connected tool.`
            : 'Choose which models your tools can use, and what answers when one runs out.'
        }
      />
      <StaleNotice what="models" query={q} />

      {q.isLoading ? (
        <LoadingBlock rows={6} />
      ) : hasFailed(q) ? (
        <QueryError what="models" query={q} />
      ) : (
        <>
          <section className="glass panel" aria-labelledby="chain-title">
            <SectionHeader
              id="chain-title"
              Glyph={Icon.List}
              title="Fallback chain"
              sub={
                failover
                  ? 'When every account for the requested model is out, this list is tried from the top.'
                  : 'Off. When every account for the requested model is out, the request fails.'
              }
              actions={<Switch checked={failover} label="Use the fallback chain when a model runs out" busy={busy.has('#failover')} onChange={(v) => void setFailover(v)} />}
            />
            {chain.length === 0 ? (
              <EmptyState Glyph={Icon.List} title="No fallbacks yet">
                Choose a model below to answer when the one you asked for has run out.
              </EmptyState>
            ) : (
              <ol className="chain" ref={chainRef} aria-label="Fallback chain, tried top to bottom">
                {chain.map((id, i) => {
                  const m = byID.get(id);
                  return (
                    <li key={id} className="chain-step">
                      <div className="list-row" data-model={id}>
                        <div className="row-main">
                          <span className="tag accent" aria-label={`Step ${i + 1}`}>
                            {i + 1}
                          </span>
                          <ProviderLogo provider={asArray<string>(m?.providers)[0] ?? ''} size={28} />
                          <div className="row-info">
                            <div className="row-title">
                              <span className="mono model-id">{id}</span>
                            </div>
                            <div className="row-meta">{!m ? 'No account offers this any more. You can remove it.' : m.disabled ? 'Off, so this step is skipped' : providerNames(m) || 'No active account'}</div>
                          </div>
                        </div>
                        <div className="row-aside">
                          {m && <Availability m={m} />}
                          <div className="row-actions">
                            {(['up', 'down'] as const).map((dir) => {
                              const off = dir === 'up' ? i === 0 : i === chain.length - 1;
                              const Arrow = dir === 'up' ? Icon.ArrowUp : Icon.ArrowDown;
                              return (
                                <button
                                  key={dir}
                                  className="icon-btn"
                                  data-move={dir}
                                  aria-label={`Move ${id} ${dir}`}
                                  disabled={off}
                                  aria-disabled={chainBusy || undefined}
                                  onClick={() => move(id, dir === 'up' ? -1 : 1)}
                                >
                                  <Arrow />
                                </button>
                              );
                            })}
                            <button
                              className="icon-btn"
                              aria-label={`Remove ${id} from the fallback chain`}
                              title="Remove from chain"
                              aria-disabled={chainBusy || undefined}
                              onClick={() => !chainBusy && removeFromChain(id)}
                            >
                              <Icon.X />
                            </button>
                            {m && <Switch checked={!m.disabled} onChange={(on) => void toggle(id, on)} label={`Serve ${id}`} busy={busy.has(id)} />}
                          </div>
                        </div>
                      </div>
                    </li>
                  );
                })}
              </ol>
            )}
            <form
              className="chain-add"
              onSubmit={(e) => {
                e.preventDefault();
                if (!adding || chainBusy) return;
                addToChain(adding);
                setAdding('');
              }}
            >
              <ModelPicker id="chain-model" label="Add a model" models={addable} value={addable.some((m) => m.id === adding) ? adding : ''} onChange={setAdding} />
              <button type="submit" className="btn btn-primary" disabled={!adding}>
                <Icon.Plus />
                Add to chain
              </button>
            </form>
          </section>

          <section className="glass panel" aria-labelledby="all-title">
            <SectionHeader
              id="all-title"
              Glyph={Icon.Boxes}
              title={chain.length ? 'Other models' : 'All models'}
              sub={`${plural(rows.length, 'model')}${filtered ? ' shown' : ''} · ${rowsOn} on`}
              actions={
                <>
                  <button className="btn btn-ghost btn-sm" disabled={rowsOn === rows.length} aria-disabled={busy.has('#shown') || undefined} onClick={() => void setShown(true)}>
                    {filtered ? 'Turn on shown' : 'Turn all on'}
                  </button>
                  <button className="btn btn-ghost btn-sm" disabled={rowsOn === 0} aria-disabled={busy.has('#shown') || undefined} onClick={() => void setShown(false)}>
                    {filtered ? 'Turn off shown' : 'Turn all off'}
                  </button>
                </>
              }
            />
            <div className="toolbar">
              <label className="search">
                <Icon.Search />
                <input
                  className="inp"
                  placeholder="Search models"
                  value={search}
                  onChange={(e) => {
                    const next = new URLSearchParams(params);
                    if (e.target.value) next.set('q', e.target.value);
                    else next.delete('q');
                    setParams(next, { replace: true });
                  }}
                  aria-label="Search models"
                />
              </label>
              <Segmented
                label="Show models that are"
                value={state}
                options={STATES}
                onChange={(next) => {
                  setState(next);
                  setTouched(new Set());
                }}
              />
              {providerIds.length > 1 && (
                <div className="chips" role="group" aria-label="Filter by provider">
                  <button className="chip" aria-pressed={provider === 'all'} onClick={() => setProvider('all')}>
                    Every provider
                  </button>
                  {providerIds.map(([id, n]) => (
                    <button key={id} className="chip" aria-pressed={provider === id} onClick={() => setProvider(id)}>
                      {providerMeta(id).label}
                      <span className="n">{n}</span>
                    </button>
                  ))}
                </div>
              )}
            </div>
            {rows.length === 0 ? (
              <EmptyState Glyph={Icon.Search} title={catalog.length ? 'No matching models' : 'No models yet'}>
                {catalog.length ? 'Try another search or filter.' : 'Sign in to a provider on the Accounts page and its models appear here.'}
              </EmptyState>
            ) : (
              <div className="list">
                {rows.map((m) => (
                  <ModelRow key={m.id} m={m} busy={busy.has(m.id)} chainBusy={chainBusy} onToggle={toggle} onChain={addToChain} />
                ))}
              </div>
            )}
          </section>
        </>
      )}
    </section>
  );
}
