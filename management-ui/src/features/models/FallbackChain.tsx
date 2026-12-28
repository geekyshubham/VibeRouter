/* FallbackChain — the models that answer when the requested one has run out,
   as numbered stops on a line, tried from the top. */
import { useMemo, useRef, useState } from 'react';
import { plural } from '../../lib/format';
import { byFamily, providersOf } from '../../lib/models';
import type { ModelCatalogEntry } from '../../lib/types';
import Icon from '../../lib/icons';
import ModelPicker from '../../components/ModelPicker';
import Panel from '../../components/Panel';
import ProviderTile from '../../components/ProviderTile';
import Switch from '../../components/Switch';
import { CHAIN, FAILOVER, type ModelActions } from './useModelActions';

interface Props {
  chain: string[];
  catalog: ModelCatalogEntry[];
  failover: boolean;
  actions: ModelActions;
  onOpen: (id: string) => void;
}

function StepState({ m }: { m: ModelCatalogEntry | undefined }) {
  if (!m) return <span className="chain-state warn">No account offers this any more</span>;
  if (m.disabled) return <span className="chain-state">Off, so it is skipped</span>;
  if (m.available === 0) return <span className="chain-state warn">No account ready</span>;
  return <span className="chain-state">{plural(m.available, 'account')} ready</span>;
}

export default function FallbackChain({ chain, catalog, failover, actions, onOpen }: Props) {
  const { busy } = actions;
  const [adding, setAdding] = useState(false);
  const [picked, setPicked] = useState('');
  const list = useRef<HTMLOListElement>(null);
  const addButton = useRef<HTMLButtonElement>(null);
  const byId = useMemo(() => new Map(catalog.map((m) => [m.id, m])), [catalog]);
  const addable = useMemo(() => catalog.filter((m) => !m.disabled && !chain.includes(m.id)).sort((a, b) => byFamily(a.id, b.id)), [catalog, chain]);
  const locked = busy.has(CHAIN);

  const move = (id: string, delta: -1 | 1) => {
    if (locked) return;
    const to = actions.move(id, delta);
    if (to < 0) return;
    // The row moves in the document, which can drop focus. At either end the pressed arrow goes away, so use the other one.
    const dir = to === 0 ? 'down' : to === chain.length - 1 ? 'up' : delta < 0 ? 'up' : 'down';
    requestAnimationFrame(() => list.current?.querySelector<HTMLElement>(`[data-model="${CSS.escape(id)}"] [data-move="${dir}"]`)?.focus());
  };
  const close = () => {
    setAdding(false);
    setPicked('');
    requestAnimationFrame(() => addButton.current?.focus());
  };

  return (
    <Panel
      id="chain-title"
      title="Fallback chain"
      flush
      className="chain-panel"
      sub={failover ? 'When every account for the requested model is out, this list is tried from the top.' : 'Off. When every account for the requested model is out, the request fails.'}
      actions={<Switch checked={failover} label="Use the fallback chain when a model runs out" busy={busy.has(FAILOVER)} onChange={(v) => void actions.setFailover(v)} />}
    >
      {chain.length > 0 && (
        <ol className={`chain ${failover ? '' : 'is-off'}`} ref={list} aria-label="Fallback chain, tried top to bottom">
          {chain.map((id, i) => {
            const m = byId.get(id);
            return (
              <li key={id} className="chain-step" data-model={id}>
                <span className="chain-num" aria-label={`Step ${i + 1}`}>
                  {i + 1}
                </span>
                <span className="chain-name">
                  <ProviderTile provider={providersOf(m)[0] ?? ''} size={20} />
                  {m ? (
                    <button type="button" className="model-id mono" onClick={() => onOpen(id)} title={id}>
                      {id}
                    </button>
                  ) : (
                    <span className="model-id mono">{id}</span>
                  )}
                </span>
                <StepState m={m} />
                <span className="chain-acts">
                  {(['up', 'down'] as const).map((dir) => {
                    const Arrow = dir === 'up' ? Icon.ArrowUp : Icon.ArrowDown;
                    return (
                      <button
                        key={dir}
                        type="button"
                        className="icon-btn"
                        data-move={dir}
                        aria-label={`Move ${id} ${dir}`}
                        disabled={dir === 'up' ? i === 0 : i === chain.length - 1}
                        aria-disabled={locked || undefined}
                        onClick={() => move(id, dir === 'up' ? -1 : 1)}
                      >
                        <Arrow />
                      </button>
                    );
                  })}
                  <button type="button" className="icon-btn" aria-label={`Remove ${id} from the fallback chain`} data-tip="Remove from the chain" aria-disabled={locked || undefined} onClick={() => !locked && actions.removeFromChain(id)}>
                    <Icon.X />
                  </button>
                </span>
                <span className="chain-switch">{m && <Switch checked={!m.disabled} onChange={(on) => void actions.toggle(id, on)} label={`Serve ${id}`} busy={busy.has(id)} />}</span>
              </li>
            );
          })}
        </ol>
      )}
      <div className="chain-foot">
        {adding ? (
          <form
            className="chain-add"
            onSubmit={(e) => {
              e.preventDefault();
              if (!picked || locked) return;
              actions.addToChain(picked);
              close();
            }}
          >
            <ModelPicker id="chain-model" label="Add a model" models={addable} value={addable.some((m) => m.id === picked) ? picked : ''} onChange={setPicked} autoFocus />
            <button type="submit" className="btn btn-primary" disabled={!picked}>
              Add to chain
            </button>
            <button type="button" className="btn btn-ghost" onClick={close}>
              Cancel
            </button>
          </form>
        ) : (
          <>
            <button ref={addButton} type="button" className="btn btn-ghost btn-sm" disabled={addable.length === 0} onClick={() => setAdding(true)}>
              <Icon.Plus />
              Add a model
            </button>
            {chain.length === 0 && <span className="hint">Choose a model to answer when the one you asked for has run out.</span>}
          </>
        )}
      </div>
    </Panel>
  );
}
