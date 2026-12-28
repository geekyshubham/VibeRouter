/* OtherProviders — providers with an OpenAI-style API, added by address. On a
   backend without /providers they are listed and cannot be changed here. */
import { useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import apiClient, { asArray, pluckArray } from '../../lib/apiClient';
import { failed } from '../../lib/errors';
import { plural } from '../../lib/format';
import type { CompatProvider } from '../../lib/types';
import { useBusy } from '../../lib/useBusy';
import { useProviders } from '../../lib/useConsoleData';
import { hasFailed, useManagementQuery } from '../../lib/useManagementQuery';
import { useOptimisticWrite } from '../../lib/useOptimisticWrite';
import Icon from '../../lib/icons';
import Menu from '../../components/Menu';
import Panel from '../../components/Panel';
import ProviderTile from '../../components/ProviderTile';
import QueryError, { StaleNotice } from '../../components/QueryError';
import Skeleton from '../../components/Skeleton';
import Switch from '../../components/Switch';
import { useConfirm } from '../../context/ConfirmContext';
import { useToast } from '../../context/ToastContext';
import { AddKeySheet, AddProviderSheet, EditModelsSheet, compatLabel } from './ProviderSheets';

const PATH = '/openai-compatibility';
interface List {
  'openai-compatibility': CompatProvider[] | null;
}

export default function OtherProviders() {
  const qc = useQueryClient();
  const { toast } = useToast();
  const confirm = useConfirm();
  const { busy, run } = useBusy();
  const q = useManagementQuery<List>(PATH);
  const known = useProviders();
  const write = useOptimisticWrite<List>(PATH);
  const [adding, setAdding] = useState(false);
  const [models, setModels] = useState<CompatProvider | null>(null);
  const [key, setKey] = useState<CompatProvider | null>(null);

  const providers = pluckArray<CompatProvider>(q.data, 'openai-compatibility').filter((p) => p && p.name);
  const editable = known.data !== null;

  // The model list and the provider switches elsewhere depend on this list.
  const refresh = () => Promise.all([PATH, '/providers', '/routing/models'].map((path) => qc.invalidateQueries({ queryKey: ['mgmt', path] })));

  async function toggle(p: CompatProvider, on: boolean) {
    const set = (disabled: boolean) => (d: List) => ({ ...d, 'openai-compatibility': asArray<CompatProvider>(d['openai-compatibility']).map((x) => (x.name === p.name ? { ...x, disabled } : x)) });
    try {
      await run(p.name, () => write(set(!on), set(on), () => apiClient.patch('/providers/status', { provider: p.name, disabled: !on })));
      void refresh();
    } catch (err) {
      toast(failed(`Couldn't turn ${on ? 'on' : 'off'} ${compatLabel(p)}`, err), 'bad');
    }
  }

  async function remove(p: CompatProvider) {
    const ok = await confirm({
      title: `Remove ${compatLabel(p)}?`,
      body: 'Its address, keys and models are deleted here. Tools that use one of its models get an error until you pick another.',
      confirmLabel: 'Remove provider',
      danger: true,
    });
    if (!ok) return;
    try {
      await apiClient.del(`${PATH}?name=${encodeURIComponent(p.name)}`);
      await refresh();
      toast(`${compatLabel(p)} removed`, 'ok');
    } catch (err) {
      toast(failed(`Couldn't remove ${compatLabel(p)}`, err), 'bad');
    }
  }

  return (
    <Panel
      id="other-title"
      title="Other providers"
      sub="Any service that works like OpenAI's API, such as OpenRouter or Z.ai, with your own key."
      flush
      className="rows"
      actions={
        editable &&
        q.data !== undefined && (
          <button className="btn btn-glass btn-sm" onClick={() => setAdding(true)}>
            <Icon.Plus />
            Add a provider
          </button>
        )
      }
    >
      {q.isError && q.data !== undefined && (
        <div className="rows-note">
          <StaleNotice what="providers" query={q} />
        </div>
      )}
      {q.isLoading ? (
        <div className="rows-note">
          <Skeleton rows={2} height={52} />
        </div>
      ) : hasFailed(q) ? (
        <div className="rows-note">
          <QueryError what="other providers" query={q} />
        </div>
      ) : providers.length === 0 ? (
        <p className="rows-empty">None added.</p>
      ) : (
        <ul>
          {providers.map((p) => {
            const label = compatLabel(p);
            const [count, keys] = [asArray(p.models).length, asArray(p['api-key-entries']).length];
            return (
              <li key={p.name} className={`key-provider ${p.disabled ? 'is-off' : ''}`}>
                <ProviderTile provider={p.name} />
                <div className="kp-text">
                  <div className="kp-name">{label}</div>
                  <div className="kp-url mono" title={p['base-url']}>
                    {p['base-url']}
                  </div>
                </div>
                <span className="kp-count">
                  {plural(count, 'model')}, {keys ? plural(keys, 'key') : 'no key'}
                </span>
                {editable ? (
                  <span className="kp-acts">
                    <Menu
                      label={`More for ${label}`}
                      items={[
                        { label: 'Add key', icon: Icon.Key, onSelect: () => setKey(p) },
                        { label: 'Edit models', icon: Icon.Layers, onSelect: () => setModels(p) },
                        { label: 'Remove', icon: Icon.Trash, danger: true, onSelect: () => void remove(p) },
                      ]}
                    />
                    <Switch checked={!p.disabled} label={`Use ${label}`} busy={busy.has(p.name)} onChange={(on) => void toggle(p, on)} />
                  </span>
                ) : (
                  p.disabled && <span className="muted">Off</span>
                )}
              </li>
            );
          })}
        </ul>
      )}
      <AddProviderSheet open={adding} onClose={() => setAdding(false)} onSaved={refresh} />
      <EditModelsSheet provider={models} onClose={() => setModels(null)} onSaved={refresh} />
      <AddKeySheet provider={key} onClose={() => setKey(null)} onSaved={refresh} />
    </Panel>
  );
}
