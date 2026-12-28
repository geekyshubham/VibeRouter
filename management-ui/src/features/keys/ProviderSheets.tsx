/* ============================================================================
   The three sheets for providers with an OpenAI-style API:
     AddProviderSheet  a preset or any address, a key, and the models to use
     EditModelsSheet   which models of a saved provider are used
     AddKeySheet       one more key for a saved provider
   A key is sent once and never comes back: the backend answers with a mask.
   ========================================================================== */
import { useEffect, useState, type FormEvent, type ReactNode } from 'react';
import apiClient, { asArray, pluckArray } from '../../lib/apiClient';
import { reason } from '../../lib/errors';
import { providerMeta } from '../../lib/providers';
import type { CompatKeyEntry, CompatModel, CompatProvider } from '../../lib/types';
import Icon from '../../lib/icons';
import Notice from '../../components/Notice';
import ProviderTile from '../../components/ProviderTile';
import Sheet from '../../components/Sheet';
import { useToast } from '../../context/ToastContext';
import ModelChecklist from './ModelChecklist';

interface Preset {
  /** The name it is saved under. providerMeta knows its label. */
  id: string;
  url: string;
  headers?: Record<string, string>;
}
const PRESETS: Preset[] = [
  { id: 'openrouter', url: 'https://openrouter.ai/api/v1' },
  { id: 'zai', url: 'https://api.z.ai/api/coding/paas/v4' },
  // It answers 400 without these two headers (config.yaml of the app).
  { id: 'opencode-go', url: 'https://opencode.ai/zen/go/v1', headers: { 'User-Agent': 'viberouter/1.0', 'x-opencode-session': 'viberouter' } },
  { id: 'experientiallabs', url: 'https://api.experientiallabs.ai/v1' },
];

export const compatLabel = (p: Pick<CompatProvider, 'name' | 'display-name'>) => p['display-name'] || providerMeta(p.name).label;
const toModels = (ids: Iterable<string>, saved: CompatModel[] = []): CompatModel[] => [...ids].map((name) => saved.find((m) => m.name === name) ?? { name, alias: name });
const validUrl = (text: string) => /^https?:\/\/[^\s/]+/i.test(text.trim());

/** A button that says when it works. */
function Submit({ busy, disabled, form, children }: { busy: boolean; disabled: boolean; form: string; children: ReactNode }) {
  return (
    <button type="submit" form={form} className={`btn btn-primary ${busy ? 'is-busy' : ''}`} disabled={disabled} aria-disabled={busy || undefined}>
      {busy && <Icon.Refresh />}
      {children}
    </button>
  );
}

/* -------------------------------------------------------------------- ADD */

interface AddProps {
  open: boolean;
  onClose: () => void;
  onSaved: () => Promise<unknown>;
}

export function AddProviderSheet({ open, onClose, onSaved }: AddProps) {
  const { toast } = useToast();
  /** undefined: not chosen yet. null: another provider. */
  const [preset, setPreset] = useState<Preset | null | undefined>();
  const [name, setName] = useState('');
  const [url, setUrl] = useState('');
  const [key, setKey] = useState('');
  const [found, setFound] = useState<string[] | null>(null);
  const [chosen, setChosen] = useState<Set<string>>(new Set());
  const [busy, setBusy] = useState<'find' | 'save' | null>(null);
  const [error, setError] = useState('');

  const choose = (next: Preset | null | undefined) => {
    setPreset(next);
    setName(next?.id ?? '');
    setUrl(next?.url ?? '');
    setKey('');
    setFound(null);
    setChosen(new Set());
    setError('');
  };
  // Nothing typed, least of all a key, waits in a closed sheet.
  useEffect(() => {
    if (!open) choose(undefined);
  }, [open]);

  const address = { 'base-url': url.trim(), 'api-key': key.trim(), headers: preset?.headers ?? {} };
  const ready = validUrl(url) && name.trim() !== '';

  async function find() {
    if (busy || !validUrl(url)) return;
    setBusy('find');
    setError('');
    try {
      setFound(pluckArray<string>(await apiClient.post('/openai-compatibility/models', address), 'models'));
    } catch (err) {
      setError(reason(err));
      setFound((list) => list ?? []);
    } finally {
      setBusy(null);
    }
  }

  async function save(e: FormEvent) {
    e.preventDefault();
    if (busy) return;
    if (found === null) return find();
    if (!ready || chosen.size === 0) return;
    setBusy('save');
    setError('');
    try {
      await apiClient.post('/openai-compatibility', { name: name.trim(), ...address, models: toModels(chosen) });
      await onSaved();
      toast(`${providerMeta(name).label} added`, 'ok');
      onClose();
    } catch (err) {
      setError(reason(err));
    } finally {
      setBusy(null);
    }
  }

  const title = preset ? `Add ${providerMeta(preset.id).label}` : 'Add a provider';
  return (
    <Sheet
      open={open}
      onRequestClose={onClose}
      title={title}
      tile={preset && <ProviderTile provider={preset.id} size={32} />}
      footer={
        preset !== undefined && (
          <>
            {found === null ? (
              <Submit form="add-provider" busy={busy === 'find'} disabled={!ready}>
                Find models
              </Submit>
            ) : (
              <Submit form="add-provider" busy={busy === 'save'} disabled={!ready || chosen.size === 0}>
                Add provider
              </Submit>
            )}
            <button type="button" className="btn btn-ghost" onClick={() => choose(undefined)}>
              Back
            </button>
            {found !== null && chosen.size === 0 && <span className="hint">Choose at least one model.</span>}
          </>
        )
      }
    >
      {preset === undefined ? (
        <>
          <p className="sheet-lede">Any service that works like OpenAI's API. Its models join the list of every connected tool and are paid with your key.</p>
          <ul className="presets">
            {[...PRESETS, null].map((p) => (
              <li key={p?.id ?? 'other'}>
                <button type="button" onClick={() => choose(p)}>
                  <ProviderTile provider={p?.id ?? 'openai-compat'} />
                  <span>
                    <b>{p ? providerMeta(p.id).label : 'Other'}</b>
                    <small className={p ? 'mono' : undefined}>{p ? p.url.replace('https://', '') : 'Enter the address yourself'}</small>
                  </span>
                  <Icon.ChevronRight />
                </button>
              </li>
            ))}
          </ul>
        </>
      ) : (
        <form id="add-provider" className="sheet-form" onSubmit={(e) => void save(e)}>
          <div className="field">
            <label htmlFor="cp-name">Name</label>
            <input id="cp-name" className="inp" value={name} maxLength={60} placeholder="my-gateway" autoComplete="off" spellCheck={false} onChange={(e) => setName(e.target.value)} />
          </div>
          <div className="field">
            <label htmlFor="cp-url">Base URL</label>
            <input
              id="cp-url"
              className="inp mono"
              value={url}
              placeholder="https://api.example.com/v1"
              autoComplete="off"
              spellCheck={false}
              aria-invalid={url.trim() !== '' && !validUrl(url)}
              onChange={(e) => setUrl(e.target.value)}
            />
          </div>
          <div className="field">
            <label htmlFor="cp-key">API key</label>
            <input id="cp-key" className="inp mono" value={key} placeholder="Paste the key" autoComplete="off" spellCheck={false} onChange={(e) => setKey(e.target.value)} />
            <span className="hint">It is not shown again after you save it.</span>
          </div>
          {error && (
            <Notice tone="bad" role="alert">
              {error}
              {found?.length === 0 && ' You can also type the model ids yourself.'}
            </Notice>
          )}
          {found !== null && (
            <>
              <ModelChecklist ids={found} chosen={chosen} onChange={setChosen} />
              <button type="button" className={`btn btn-ghost btn-sm again ${busy === 'find' ? 'is-busy' : ''}`} aria-disabled={busy !== null || undefined} onClick={() => void find()}>
                <Icon.Refresh />
                Find models again
              </button>
            </>
          )}
        </form>
      )}
    </Sheet>
  );
}

/* ----------------------------------------------------------------- MODELS */

interface EditProps {
  provider: CompatProvider | null;
  onClose: () => void;
  onSaved: () => Promise<unknown>;
}

export function EditModelsSheet({ provider, onClose, onSaved }: EditProps) {
  const { toast } = useToast();
  const saved = asArray<CompatModel>(provider?.models);
  const [found, setFound] = useState<string[]>([]);
  const [chosen, setChosen] = useState<Set<string>>(new Set());
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [looking, setLooking] = useState(false);
  const name = provider?.name;

  useEffect(() => {
    if (!name) return;
    let gone = false;
    setChosen(new Set(saved.map((m) => m.name)));
    setFound(saved.map((m) => m.name));
    setError('');
    setLooking(true);
    apiClient
      .post<{ models: string[] | null }>('/openai-compatibility/models', { name })
      .then(
        (r) => !gone && setFound((list) => [...new Set([...list, ...pluckArray<string>(r, 'models')])]),
        (err) => !gone && setError(reason(err)),
      )
      .finally(() => !gone && setLooking(false));
    return () => {
      gone = true;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps -- starts over only for another provider, not when the list is read again
  }, [name]);

  async function save(e: FormEvent) {
    e.preventDefault();
    if (!provider || busy || chosen.size === 0) return;
    setBusy(true);
    setError('');
    try {
      await apiClient.patch('/openai-compatibility', { name: provider.name, value: { models: toModels(chosen, saved) } });
      await onSaved();
      toast(`${compatLabel(provider)} models saved`, 'ok');
      onClose();
    } catch (err) {
      setError(reason(err));
    } finally {
      setBusy(false);
    }
  }

  return (
    <Sheet
      open={provider !== null}
      onRequestClose={onClose}
      title={provider ? `${compatLabel(provider)} models` : ''}
      tile={<ProviderTile provider={name} size={32} />}
      footer={
        <>
          <Submit form="edit-models" busy={busy} disabled={chosen.size === 0}>
            Save
          </Submit>
          <button type="button" className="btn btn-ghost" onClick={onClose}>
            Cancel
          </button>
          {chosen.size === 0 && <span className="hint">Choose at least one model.</span>}
        </>
      }
    >
      <form id="edit-models" className="sheet-form" onSubmit={(e) => void save(e)}>
        {looking && (
          <p className="hint" role="status">
            Asking the provider for its models…
          </p>
        )}
        {error && (
          <Notice tone="warn" role="alert">
            {error}
          </Notice>
        )}
        {name && <ModelChecklist key={name} ids={found} chosen={chosen} onChange={setChosen} />}
      </form>
    </Sheet>
  );
}

/* -------------------------------------------------------------------- KEY */

export function AddKeySheet({ provider, onClose, onSaved }: EditProps) {
  const { toast } = useToast();
  const [key, setKey] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  useEffect(() => {
    setKey('');
    setError('');
  }, [provider?.name]);

  async function save(e: FormEvent) {
    e.preventDefault();
    if (!provider || !key.trim() || busy) return;
    setBusy(true);
    setError('');
    try {
      // The saved keys go back masked; the backend knows them by their mask.
      const entries = [...asArray<CompatKeyEntry>(provider['api-key-entries']), { 'api-key': key.trim() }];
      await apiClient.patch('/openai-compatibility', { name: provider.name, value: { 'api-key-entries': entries } });
      await onSaved();
      toast('Key added', 'ok');
      onClose();
    } catch (err) {
      setError(reason(err));
    } finally {
      setBusy(false);
    }
  }

  return (
    <Sheet
      open={provider !== null}
      onRequestClose={onClose}
      title={provider ? `Add a key for ${compatLabel(provider)}` : ''}
      tile={<ProviderTile provider={provider?.name} size={32} />}
      footer={
        <>
          <Submit form="add-key" busy={busy} disabled={!key.trim()}>
            Add key
          </Submit>
          <button type="button" className="btn btn-ghost" onClick={onClose}>
            Cancel
          </button>
        </>
      }
    >
      <form id="add-key" className="sheet-form" onSubmit={(e) => void save(e)}>
        <div className="field">
          <label htmlFor="ck-key">API key</label>
          <input id="ck-key" className="inp mono" value={key} placeholder="Paste the key" autoComplete="off" spellCheck={false} onChange={(e) => setKey(e.target.value)} />
          <span className="hint">VibeRouter takes turns between the keys of a provider. This one is not shown again after you save it.</span>
        </div>
        {error && (
          <Notice tone="bad" role="alert">
            {error}
          </Notice>
        )}
      </form>
    </Sheet>
  );
}
