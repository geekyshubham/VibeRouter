/* ============================================================================
   KeysTab — three kinds of key, kept apart:
     1. Access keys (/api-keys): what the user's own tools send to reach the
        proxy. VibeRouter's own key is not listed here; the tools it sets up
        use that one, so nothing on this page can lock them out.
     2. Provider keys (/{claude,codex,gemini,vertex}-api-key): keys the proxy
        itself uses, as an alternative to signing in.
     3. Other providers (/openai-compatibility), see OtherProviders.
   Every change names one key. A whole list is never written back, so a list
   that failed to load, or another tab's change, cannot be lost.
   ========================================================================== */
import { useEffect, useRef, useState, type ReactNode } from 'react';
import { useSearchParams } from 'react-router-dom';
import { useQueryClient } from '@tanstack/react-query';
import { hasFailed, useManagementQuery } from '../lib/useManagementQuery';
import apiClient, { pluckArray } from '../lib/apiClient';
import { maskKey, plural } from '../lib/format';
import { failed } from '../lib/errors';
import { useAccessKeys } from '../lib/useConsoleData';
import Icon from '../lib/icons';
import PageHeader from '../components/PageHeader';
import Panel from '../components/Panel';
import Skeleton from '../components/Skeleton';
import Notice from '../components/Notice';
import QueryError, { StaleNotice } from '../components/QueryError';
import CopyButton from '../components/CopyButton';
import ProviderTile from '../components/ProviderTile';
import { useToast } from '../context/ToastContext';
import { useConfirm } from '../context/ConfirmContext';
import OtherProviders from '../features/keys/OtherProviders';

/** One saved provider key. The backend sends 'api-key' masked and accepts the mask to delete it. */
interface ProviderKeyEntry {
  'api-key': string;
  'base-url'?: string;
  'auth-index'?: string;
}

const PROVIDER_KEYS = [
  { path: '/claude-api-key', field: 'claude-api-key', label: 'Anthropic (Claude)', provider: 'claude' },
  { path: '/codex-api-key', field: 'codex-api-key', label: 'OpenAI (Codex)', provider: 'codex' },
  { path: '/gemini-api-key', field: 'gemini-api-key', label: 'Google Gemini', provider: 'gemini' },
  { path: '/vertex-api-key', field: 'vertex-api-key', label: 'Vertex AI', provider: 'vertex' },
] as const;

/** 24 random bytes → "vr-" + base64url. Uses the Web Crypto CSPRNG. */
function generateKey(): string {
  const bytes = new Uint8Array(24);
  crypto.getRandomValues(bytes);
  const b64 = btoa(String.fromCharCode(...bytes)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
  return `vr-${b64}`;
}

/** One key: the masked text, what it is for, and its buttons. */
function KeyRow({ text, shown, note, label, onRemove, children }: { text: string; shown?: boolean; note?: string; label: string; onRemove: () => void; children?: ReactNode }) {
  return (
    <li className="key-row">
      <span className={`secret ${shown ? 'shown' : ''}`}>{text}</span>
      {note && <span className="key-note mono">{note}</span>}
      <span className="kp-acts">
        {children}
        <button className="icon-btn danger" aria-label={`Remove ${label}`} data-tip="Remove key" onClick={onRemove}>
          <Icon.Trash />
        </button>
      </span>
    </li>
  );
}

function AccessKeyRow({ value, label, onRemove }: { value: string; label: string; onRemove: () => void }) {
  const [shown, setShown] = useState(false);
  return (
    <KeyRow text={shown ? value : maskKey(value, 6)} shown={shown} label={label} onRemove={onRemove}>
      <button className="icon-btn" aria-label={shown ? `Hide ${label}` : `Show ${label}`} data-tip={shown ? 'Hide' : 'Show'} onClick={() => setShown((v) => !v)}>
        {shown ? <Icon.EyeOff /> : <Icon.Eye />}
      </button>
      <CopyButton value={value} label={`Copy ${label}`} toastText="Key copied" />
    </KeyRow>
  );
}

export default function KeysTab() {
  const qc = useQueryClient();
  const { toast } = useToast();
  const confirm = useConfirm();
  const { query: q, keys, required, loaded } = useAccessKeys();
  const [params, setParams] = useSearchParams();
  const [draft, setDraft] = useState('');
  const [saving, setSaving] = useState(false);
  const inputRef = useRef<HTMLInputElement>(null);

  // Deep link from the palette / setup checklist: /keys?new=1
  useEffect(() => {
    if (params.get('new')) {
      setDraft((d) => d || generateKey());
      inputRef.current?.focus();
      const next = new URLSearchParams(params);
      next.delete('new');
      setParams(next, { replace: true });
    }
  }, [params, setParams]);

  const refresh = () => qc.invalidateQueries({ queryKey: ['mgmt', '/api-keys'] });

  async function add() {
    const v = draft.trim();
    if (!v || !loaded || saving) return;
    if (keys.includes(v)) {
      toast('That key is already in the list', 'bad');
      return;
    }
    setSaving(true);
    try {
      // PATCH replaces `old` with `new`, or appends `new` when `old` is not in the list.
      await apiClient.patch('/api-keys', { old: v, new: v });
      await refresh();
      setDraft('');
      toast('Key added', 'ok');
    } catch (err) {
      toast(failed("Couldn't add the key", err), 'bad');
    } finally {
      setSaving(false);
    }
  }

  async function remove(key: string) {
    const ok = await confirm({
      title: 'Remove this access key?',
      body: 'Tools that use this key stop working until you give them another one.',
      confirmLabel: 'Remove key',
      danger: true,
    });
    if (!ok) return;
    try {
      await apiClient.del(`/api-keys?value=${encodeURIComponent(key)}`);
      await refresh();
      toast('Key removed', 'ok');
    } catch (err) {
      toast(failed("Couldn't remove the key", err), 'bad');
    }
  }

  return (
    <section className="view" aria-labelledby="page-title">
      <PageHeader title="API keys" sub="Keys your tools use to reach VibeRouter, and keys VibeRouter uses to reach providers." />

      <Panel
        id="access-title"
        title="Access keys"
        sub="For tools you set up yourself. They send one of these as their API key."
        flush
        className="rows"
        actions={loaded && <span className="pill">{required ? 'Required' : 'Not required'}</span>}
      >
        <div className="rows-note">
          <StaleNotice what="access keys" query={q} />
          {hasFailed(q) && <QueryError what="access keys" query={q} />}
          {loaded && keys.length === 0 && (
            <Notice>
              {required ? (
                <>
                  <b>You have not added a key.</b> Tools that VibeRouter set up already have their own and keep working. Add a key for each tool you set up yourself.
                </>
              ) : (
                <>
                  <b>No key is needed right now.</b> Every tool that reaches this address can use VibeRouter. If you add a key, tools you set up yourself must send it. Tools that VibeRouter set up keep working.
                </>
              )}
            </Notice>
          )}
          <form
            className="field new-key"
            onSubmit={(e) => {
              e.preventDefault();
              void add();
            }}
          >
            <label htmlFor="new-key">New access key</label>
            <div className="input-row">
              <input
                id="new-key"
                ref={inputRef}
                className="inp mono"
                placeholder="Paste a key or generate one"
                value={draft}
                onChange={(e) => setDraft(e.target.value)}
                autoComplete="off"
                spellCheck={false}
                disabled={!loaded}
              />
              <button type="button" className="btn btn-glass" disabled={!loaded} onClick={() => setDraft(generateKey())}>
                Generate
              </button>
              <button type="submit" className="btn btn-primary" disabled={!draft.trim() || saving || !loaded}>
                Add key
              </button>
            </div>
            <span className="hint">You can show and copy a key here at any time.</span>
          </form>
        </div>
        {q.isLoading ? (
          <div className="rows-note">
            <Skeleton shape="table" rows={2} />
          </div>
        ) : (
          keys.length > 0 && (
            <ul>
              {keys.map((k, i) => (
                <AccessKeyRow key={k} value={k} label={`access key ${i + 1}`} onRemove={() => void remove(k)} />
              ))}
            </ul>
          )
        )}
      </Panel>

      <Panel id="upstream-title" title="Provider API keys" sub="Optional. Paid per token and used together with your signed-in accounts." flush className="rows">
        <ul>
          {PROVIDER_KEYS.map((p) => (
            <ProviderKeyBlock key={p.path} {...p} />
          ))}
        </ul>
      </Panel>

      <OtherProviders />
    </section>
  );
}

function ProviderKeyBlock({ path, field, label, provider }: { path: string; field: string; label: string; provider: string }) {
  const qc = useQueryClient();
  const { toast } = useToast();
  const confirm = useConfirm();
  const q = useManagementQuery<Record<string, ProviderKeyEntry[] | null>>(path);
  const [draft, setDraft] = useState('');
  const [open, setOpen] = useState(false);
  const [saving, setSaving] = useState(false);
  const loaded = q.data !== undefined;
  const entries = pluckArray<ProviderKeyEntry>(q.data, field).filter((e) => e && typeof e['api-key'] === 'string');

  async function add() {
    const v = draft.trim();
    if (!v || saving) return;
    setSaving(true);
    try {
      await apiClient.post(path, { 'api-key': v });
      await q.refetch();
      setDraft('');
      setOpen(false);
      toast(`${label} key added`, 'ok');
    } catch (err) {
      toast(failed("Couldn't add the key", err), 'bad');
    } finally {
      setSaving(false);
    }
  }

  async function remove(entry: ProviderKeyEntry) {
    const ok = await confirm({ title: `Remove this ${label} key?`, body: 'VibeRouter stops using it at once.', confirmLabel: 'Remove key', danger: true });
    if (!ok) return;
    try {
      // The same key can be saved for two addresses, so the address is part of its name.
      const which = new URLSearchParams({ 'api-key': entry['api-key'], 'base-url': entry['base-url'] ?? '' });
      await apiClient.del(`${path}?${which}`);
      await qc.invalidateQueries({ queryKey: ['mgmt', path] });
      toast(`${label} key removed`, 'ok');
    } catch (err) {
      toast(failed("Couldn't remove the key", err), 'bad');
    }
  }

  return (
    <li className="key-group">
      <div className="key-provider">
        <ProviderTile provider={provider} />
        <div className="kp-text">
          <div className="kp-name">{label}</div>
        </div>
        <span className="kp-count">{entries.length ? plural(entries.length, 'key') : loaded ? 'No keys' : ''}</span>
        {loaded && (
          <button className="btn btn-glass btn-sm" onClick={() => setOpen(true)} disabled={open} aria-label={`Add ${label} key`}>
            <Icon.Plus />
            Add
          </button>
        )}
      </div>
      {q.isError && (
        <div className="key-under">{hasFailed(q) ? <QueryError what={`${label} keys`} query={q} /> : <StaleNotice what={`${label} keys`} query={q} />}</div>
      )}
      {entries.length > 0 && (
        <ul className="key-under">
          {entries.map((e, i) => (
            <KeyRow
              key={`${e['api-key']} ${e['base-url'] ?? ''} ${i}`}
              text={e['api-key']}
              note={e['base-url']}
              label={`${label} key ${i + 1}`}
              onRemove={() => void remove(e)}
            />
          ))}
        </ul>
      )}
      {open && (
        <form
          className="input-row key-under key-form"
          onSubmit={(e) => {
            e.preventDefault();
            void add();
          }}
          onKeyDown={(e) => {
            if (e.key === 'Escape') setOpen(false);
          }}
        >
          <input
            className="inp mono"
            placeholder={`${label} API key`}
            value={draft}
            onChange={(e) => setDraft(e.target.value)}
            aria-label={`${label} API key`}
            autoFocus
            autoComplete="off"
            spellCheck={false}
          />
          <button type="submit" className="btn btn-primary" disabled={!draft.trim() || saving}>
            Save
          </button>
          <button
            type="button"
            className="btn btn-ghost"
            onClick={() => {
              setOpen(false);
              setDraft('');
            }}
          >
            Cancel
          </button>
        </form>
      )}
    </li>
  );
}
