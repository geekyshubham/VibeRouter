/* ModelSheet — one model: who serves it, every list price it has, and what it
   used in the last 7 days. Opened by /models?model=<id>. */
import { useMemo } from 'react';
import { Link } from 'react-router-dom';
import { num, plural, shiftDay, todayKey, tokens, usd } from '../../lib/format';
import { accountsPath } from '../../lib/links';
import { priceSource, providersOf, rate } from '../../lib/models';
import { providerMeta } from '../../lib/providers';
import type { ModelCatalogEntry, ModelPrice, PriceRates, Pricing } from '../../lib/types';
import { creditsText } from '../../lib/usage';
import { useAccounts, useProviders, useUsageSummary } from '../../lib/useConsoleData';
import Icon from '../../lib/icons';
import CopyButton from '../../components/CopyButton';
import Notice from '../../components/Notice';
import ProviderTile from '../../components/ProviderTile';
import Sheet from '../../components/Sheet';
import Switch from '../../components/Switch';
import { CHAIN, type ModelActions } from './useModelActions';

interface Props {
  /** null while closed. */
  id: string | null;
  model: ModelCatalogEntry | undefined;
  chain: string[];
  pricing: Pricing | undefined | null;
  actions: ModelActions;
  onToggle: (id: string, on: boolean) => void;
  onClose: () => void;
}

export default function ModelSheet({ id, model, chain, pricing, actions, onToggle, onClose }: Props) {
  const step = id ? chain.indexOf(id) : -1;
  const locked = actions.busy.has(CHAIN);
  const name = model?.display_name && model.display_name !== id ? model.display_name : '';
  return (
    <Sheet
      open={id !== null}
      onRequestClose={onClose}
      title={name || <span className="mono model-title">{id}</span>}
      tile={<ProviderTile provider={providersOf(model)[0] ?? ''} size={32} />}
      actions={model && !name && <CopyButton value={model.id} label="Copy the model id" toastText="Model id copied" />}
      footer={
        model && (
          <>
            <Link className="btn btn-primary" to={`/playground?model=${encodeURIComponent(model.id)}`}>
              <Icon.Message />
              Try in Playground
            </Link>
            {step < 0 ? (
              <button type="button" className="btn btn-glass" disabled={model.disabled} aria-disabled={locked || undefined} onClick={() => !locked && actions.addToChain(model.id)}>
                Add to chain
              </button>
            ) : (
              <button type="button" className="btn btn-glass" aria-disabled={locked || undefined} onClick={() => !locked && actions.removeFromChain(model.id)}>
                Remove from chain
              </button>
            )}
            <span className="grow" />
            <span className="sheet-switch">
              <span aria-hidden>{model.disabled ? 'Off' : 'On'}</span>
              <Switch checked={!model.disabled} onChange={(on) => onToggle(model.id, on)} label={`Serve ${model.id}`} busy={actions.busy.has(model.id)} />
            </span>
          </>
        )
      }
    >
      {id && model ? <Body model={model} named={Boolean(name)} step={step} pricing={pricing} /> : <Notice tone="warn">No account offers this model any more, so there is nothing to show for it.</Notice>}
    </Sheet>
  );
}

function Body({ model: m, named, step, pricing }: { model: ModelCatalogEntry; named: boolean; step: number; pricing: Pricing | undefined | null }) {
  return (
    <>
      {named && (
        <div className="ms-id">
          <code>{m.id}</code>
          <CopyButton value={m.id} label="Copy the model id" toastText="Model id copied" />
        </div>
      )}
      {m.disabled ? (
        <Notice>Off. It is not in the model list of your tools, and requests for it are refused.</Notice>
      ) : (
        m.available === 0 && <Notice tone="warn">No account is ready for this model right now.{step >= 0 ? '' : ' A request for it goes to the fallback chain, or fails.'}</Notice>
      )}
      <ServedBy model={m} />
      {pricing !== null && <PriceTable price={pricing?.models[m.id]} pricing={pricing} kiro={m.id.startsWith('kiro/')} />}
      <LastWeek id={m.id} />
      {step >= 0 && <p className="ms-step">Step {step + 1} in the fallback chain.</p>}
    </>
  );
}

function ServedBy({ model }: { model: ModelCatalogEntry }) {
  const { all: accounts } = useAccounts();
  const { providers } = useProviders();
  const list = [...new Set(providersOf(model))];
  return (
    <section aria-labelledby="ms-served">
      <h3 id="ms-served">Served by</h3>
      {list.length === 0 ? (
        <p className="ms-none">No active account.</p>
      ) : (
        <ul className="ms-list">
          {list.map((p) => {
            const { key, label } = providerMeta(p);
            const own = accounts.filter((a) => a.provider.key === key);
            const entry = providers.find((e) => e.kind === 'compatible' && providerMeta(e.id).key === key);
            const ready = own.filter((a) => a.state === 'ready').length;
            const text = own.length ? `${num(ready)} of ${plural(own.length, own[0].isKey ? 'key' : 'account')} ready` : entry ? (entry.disabled ? 'Off' : 'With an API key') : '';
            const row = (
              <>
                <ProviderTile provider={p} />
                <span className="ms-name">{label}</span>
                <span className={own.length && !ready ? 'tone-warn' : 'muted'}>{text}</span>
              </>
            );
            return <li key={p}>{own.length || entry ? <Link to={own.length ? accountsPath({ provider: key }) : '/keys'}>{row}</Link> : <span>{row}</span>}</li>;
          })}
        </ul>
      )}
    </section>
  );
}

const RATES: [key: keyof PriceRates | 'image_output', label: string][] = [
  ['input', 'New input'],
  ['cache_read', 'Cached input'],
  ['cache_write', 'Cache write, 5 min'],
  ['cache_write_1h', 'Cache write, 1 hour'],
  ['output', 'Output'],
  ['image_output', 'Image output'],
];

function PriceTable({ price, pricing, kiro }: { price: ModelPrice | undefined; pricing: Pricing | undefined; kiro: boolean }) {
  const tiers = useMemo(() => [...(price?.tiers ?? [])].sort((a, b) => a.above_prompt_tokens - b.above_prompt_tokens), [price]);
  const columns: (Partial<ModelPrice> | PriceRates)[] = price ? [price, ...tiers] : [];
  const value = (c: (typeof columns)[number], key: (typeof RATES)[number][0]) => (c as Partial<Record<typeof key, number | null>>)[key];
  const rows = RATES.filter(([key]) => columns.some((c) => value(c, key) != null));
  return (
    <section aria-labelledby="ms-price">
      <h3 id="ms-price">List price</h3>
      {!pricing ? (
        <p className="ms-none">The price list is not here yet.</p>
      ) : !price ? (
        <p className="ms-none">No price. No list price is known for this model, so its tokens are shown on Usage but not counted in the spend.</p>
      ) : (
        <>
          <table className="ms-prices" aria-labelledby="ms-price">
            <thead>
              <tr>
                <th scope="col">Per 1M tokens</th>
                <th scope="col">{tiers.length ? `Prompts up to ${tokens(tiers[0].above_prompt_tokens)}` : 'Price'}</th>
                {tiers.map((t) => (
                  <th scope="col" key={t.above_prompt_tokens}>
                    Prompts over {tokens(t.above_prompt_tokens)} tokens
                  </th>
                ))}
              </tr>
            </thead>
            <tbody>
              {rows.map(([key, label]) => (
                <tr key={key}>
                  <th scope="row">{label}</th>
                  {columns.map((c, i) => {
                    const v = value(c, key);
                    return <td key={i}>{v == null ? '—' : rate(v)}</td>;
                  })}
                </tr>
              ))}
            </tbody>
          </table>
          <p className="ms-source">
            {priceSource(pricing, price.from)}. {kiro ? 'Kiro plans pay in credits; this is what the model costs through its API.' : 'Your plans are not billed at these prices.'}
          </p>
        </>
      )}
    </section>
  );
}

/** What went through VibeRouter for this model. Shares its request with the Usage page. */
function LastWeek({ id }: { id: string }) {
  const today = todayKey();
  const { data } = useUsageSummary({ from: shiftDay(today, -6), to: today });
  if (!data) return null;
  const rows = data.models.filter((r) => r.model === id);
  const sum = (pick: (r: (typeof rows)[number]) => number) => rows.reduce((n, r) => n + pick(r), 0);
  const [cost, all, credits] = [sum((r) => r.cost_usd), sum((r) => r.tokens.total), sum((r) => r.credits)];
  return (
    <section aria-labelledby="ms-used">
      <h3 id="ms-used">Last 7 days</h3>
      {rows.length === 0 ? (
        <p className="ms-none">Not used.</p>
      ) : (
        <dl className="ms-used">
          <div>
            <dt>Requests</dt>
            <dd>{num(sum((r) => r.requests))}</dd>
          </div>
          <div>
            <dt>{all || !credits ? 'Tokens' : 'Credits'}</dt>
            <dd>{all || !credits ? tokens(all) : creditsText(credits).split(' ')[0]}</dd>
          </div>
          <div>
            <dt>Spend</dt>
            <dd>{cost > 0 || sum((r) => r.unpriced_tokens) === 0 ? usd(cost) : 'No price'}</dd>
          </div>
        </dl>
      )}
    </section>
  );
}
