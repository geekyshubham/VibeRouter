/* ============================================================================
   ModelTable — every model outside the fallback chain with its accounts, list
   prices and switch, grouped by provider. Long groups start closed and at most
   100 rows are drawn, so a catalog of hundreds stays quick.
   ========================================================================== */
import { memo, useMemo, useState } from 'react';
import { num } from '../../lib/format';
import { byFamily, providersOf, rate } from '../../lib/models';
import { byLineOrder, providerMeta } from '../../lib/providers';
import type { ModelCatalogEntry, ModelPrice } from '../../lib/types';
import { useMediaQuery } from '../../lib/useMediaQuery';
import Icon from '../../lib/icons';
import ProviderTile from '../../components/ProviderTile';
import Switch from '../../components/Switch';
import { CHAIN, type ModelActions } from './useModelActions';

export type SortBy = 'provider' | 'name' | 'price';
/** undefined while the price list loads or after it failed, null on a backend without prices. */
export type Prices = Record<string, ModelPrice> | undefined | null;

const PAGE = 100;
/** A group with more models than this starts closed. */
const LONG = 12;

/** What a price cell says: a dash while the list is not here, which is not the same as "No price". */
const cell = (prices: Prices, price: ModelPrice | undefined, key: 'input' | 'output') => (prices ? rate(price?.[key]) : '—');

interface RowProps {
  m: ModelCatalogEntry;
  input: string | null;
  output: string | null;
  busy: boolean;
  chainBusy: boolean;
  phone: boolean;
  onOpen: (id: string) => void;
  onToggle: (id: string, on: boolean) => void;
  onChain: (id: string) => void;
}

const quiet = (text: string | null) => (text === 'No price' || text === '—' ? ' muted' : '');

const ModelRow = memo(function ModelRow({ m, input, output, busy, chainBusy, phone, onOpen, onToggle, onChain }: RowProps) {
  const [first, ...others] = providersOf(m);
  const ready = m.disabled ? 'Off' : m.available > 0 ? `${num(m.available)} ready` : 'None ready';
  const tone = !m.disabled && m.available === 0 ? 'tone-warn' : m.disabled ? 'muted' : undefined;
  const name = (
    <span className="mt-name" role="cell">
      <ProviderTile provider={first} size={20} />
      <button type="button" className="model-id mono" onClick={() => onOpen(m.id)} title={m.id}>
        {m.id}
      </button>
      {others.map((p) => (
        <span key={p} className="mt-also" data-tip={`Also from ${providerMeta(p).label}`}>
          <ProviderTile provider={p} size={20} />
        </span>
      ))}
    </span>
  );
  const control = (
    <span className="mt-switch" role="cell">
      <Switch checked={!m.disabled} onChange={(on) => onToggle(m.id, on)} label={`Serve ${m.id}`} busy={busy} />
    </span>
  );

  if (phone) {
    const price = input === null ? '' : input === output ? input : `${input} in, ${output} out`;
    return (
      <div className="list-row mt-row" role="row" data-model={m.id}>
        {name}
        {control}
        <span className="mt-line" role="cell">
          <span className={tone}>{ready}</span>
          {price && ` · ${price}`}
        </span>
      </div>
    );
  }
  return (
    <div className="list-row mt-row" role="row" data-model={m.id}>
      {name}
      <span className={`mt-num ${tone ?? ''}`} role="cell">
        {ready}
      </span>
      {input !== null && (
        <>
          <span className={`mt-num${quiet(input)}`} role="cell">
            {input}
          </span>
          <span className={`mt-num${quiet(output)}`} role="cell">
            {output}
          </span>
        </>
      )}
      <span className="mt-add" role="cell">
        {!m.disabled && (
          <button type="button" className="btn btn-ghost btn-sm" aria-disabled={chainBusy || undefined} onClick={() => !chainBusy && onChain(m.id)} aria-label={`Add ${m.id} to the fallback chain`}>
            Add to chain
          </button>
        )}
      </span>
      {control}
    </div>
  );
});

interface Props {
  /** Changes with the search, the filters and the sort. */
  view: string;
  rows: ModelCatalogEntry[];
  prices: Prices;
  sort: SortBy;
  /** A search or filter is on, so every group is open. */
  filtered: boolean;
  actions: ModelActions;
  onOpen: (id: string) => void;
  onToggle: (id: string, on: boolean) => void;
}

export default function ModelTable({ view, rows, prices, sort, filtered, actions, onOpen, onToggle }: Props) {
  const phone = useMediaQuery('(max-width: 640px)');
  const [limit, setLimit] = useState(PAGE);
  // Another search or sort starts at the first page again.
  const [seen, setSeen] = useState(view);
  if (seen !== view) {
    setSeen(view);
    setLimit(PAGE);
  }
  /** Groups the reader opened or closed. */
  const [flipped, setFlipped] = useState<ReadonlySet<string>>(new Set());

  const groups = useMemo(() => {
    if (sort !== 'provider') {
      const known = (m: ModelCatalogEntry) => prices?.[m.id]?.input ?? null;
      const cheapest = (a: ModelCatalogEntry, b: ModelCatalogEntry) => {
        const [x, y] = [known(a), known(b)];
        if (x === null || y === null) return Number(x === null) - Number(y === null);
        return x - y || (prices?.[a.id]?.output ?? 0) - (prices?.[b.id]?.output ?? 0);
      };
      const byName = (a: ModelCatalogEntry, b: ModelCatalogEntry) => a.id.localeCompare(b.id, 'en', { numeric: true });
      return [{ key: '', label: '', models: [...rows].sort((a, b) => (sort === 'price' ? cheapest(a, b) : 0) || byName(a, b)) }];
    }
    const map = new Map<string, { key: string; label: string; provider: string; models: ModelCatalogEntry[] }>();
    for (const m of rows) {
      const provider = providersOf(m)[0] ?? '';
      const { key, label } = providerMeta(provider);
      const group = map.get(key) ?? { key, label: provider ? label : 'No active account', provider, models: [] };
      group.models.push(m);
      map.set(key, group);
    }
    for (const g of map.values()) g.models.sort((a, b) => byFamily(a.id, b.id));
    return [...map.values()].sort((a, b) => byLineOrder(a.provider, b.provider));
  }, [rows, sort, prices]);

  const isOpen = (g: { key: string; models: unknown[] }) => sort !== 'provider' || filtered || groups.length === 1 || g.models.length <= LONG !== flipped.has(g.key);
  const open = groups.filter(isOpen).reduce((n, g) => n + g.models.length, 0);
  let left = limit;

  const flip = (key: string) =>
    setFlipped((now) => {
      const next = new Set(now);
      if (!next.delete(key)) next.add(key);
      return next;
    });

  return (
    <div className={`mt ${prices === null ? 'no-prices' : ''}`} role="table" aria-label="Models" aria-rowcount={rows.length + 1}>
      {!phone && (
        <div className="mt-head" role="row">
          <span role="columnheader">Model</span>
          <span role="columnheader" className="mt-num">
            Accounts
          </span>
          {prices !== null && (
            <>
              <span role="columnheader" className="mt-num" aria-sort={sort === 'price' ? 'ascending' : undefined}>
                Input per 1M
              </span>
              <span role="columnheader" className="mt-num">
                Output per 1M
              </span>
            </>
          )}
          <span role="columnheader" className="mt-add">
            <span className="sr-only">Fallback chain</span>
          </span>
          <span role="columnheader">
            <span className="sr-only">On or off</span>
          </span>
        </div>
      )}
      {groups.map((g) => {
        const shown = isOpen(g) ? g.models.slice(0, Math.max(0, left)) : [];
        left -= shown.length;
        const on = g.models.filter((m) => !m.disabled).length;
        const canFlip = !filtered && groups.length > 1;
        const title = (
          <>
            <ProviderTile provider={'provider' in g ? (g.provider as string) : ''} size={20} />
            <span className="mt-group-name">{g.label}</span>
            <span className="mt-group-count">
              {num(g.models.length)} {g.models.length === 1 ? 'model' : 'models'}, {num(on)} on
            </span>
          </>
        );
        // Everything after the limit waits behind the button, headers too.
        if (isOpen(g) && shown.length === 0 && g.models.length > 0) return null;
        return (
          <div key={g.key} role="rowgroup" className="mt-body">
            {sort === 'provider' && (
              <div className="mt-group" role="row">
                <span role="cell" className="mt-group-cell">
                  {canFlip ? (
                    <button type="button" className="mt-group-button" aria-expanded={isOpen(g)} onClick={() => flip(g.key)}>
                      {title}
                      <Icon.ChevronDown />
                    </button>
                  ) : (
                    <span className="mt-group-button">{title}</span>
                  )}
                </span>
              </div>
            )}
            {shown.map((m) => {
              const price = prices?.[m.id];
              return (
                <ModelRow
                  key={m.id}
                  m={m}
                  input={prices === null ? null : cell(prices, price, 'input')}
                  output={prices === null ? null : cell(prices, price, 'output')}
                  busy={actions.busy.has(m.id)}
                  chainBusy={actions.busy.has(CHAIN)}
                  phone={phone}
                  onOpen={onOpen}
                  onToggle={onToggle}
                  onChain={actions.addToChain}
                />
              );
            })}
          </div>
        );
      })}
      {open > limit && (
        <div className="dt-more">
          <button type="button" className="btn btn-ghost btn-sm" onClick={() => setLimit((n) => n + PAGE)}>
            Show {num(Math.min(PAGE, open - limit))} more
          </button>
        </div>
      )}
    </div>
  );
}
