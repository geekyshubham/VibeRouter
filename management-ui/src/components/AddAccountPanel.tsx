/* AddAccountPanel — sign in another account from the console. The backend makes a
   fresh sign-in link and listens for its callback; the link can be copied into any
   browser or profile (for example a Workspace one) or opened here. Providers the
   console cannot sign in to are listed with where to add them. */
import { useCallback, useEffect, useRef, useState } from 'react';
import { Link } from 'react-router-dom';
import { useQueryClient } from '@tanstack/react-query';
import apiClient, { ApiError, pluckArray } from '../lib/apiClient';
import { failed } from '../lib/errors';
import { APP_PROVIDERS, SIGN_IN_PROVIDERS, providerMeta, type SignInProvider } from '../lib/providers';
import type { AuthFile } from '../lib/types';
import { useClientInfo } from '../lib/useConsoleData';
import { useManagementFetch } from '../lib/useManagementQuery';
import Icon from '../lib/icons';
import ProviderLogo from './ProviderLogo';
import CopyButton from './CopyButton';
import { useToast } from '../context/ToastContext';

type Pending = { provider: SignInProvider; url: string; state: string; before: Map<string, string> };

const cancelSession = (state: string) =>
  // Nothing to tell the user if this fails: the link also expires by itself.
  apiClient.del(`/oauth-session?state=${encodeURIComponent(state)}`).catch(() => undefined);

export default function AddAccountPanel({ request, onClose }: { request: { provider?: SignInProvider }; onClose: () => void }) {
  const qc = useQueryClient();
  const { toast } = useToast();
  const fetchPath = useManagementFetch();
  const client = useClientInfo();
  const [pending, setPending] = useState<Pending | null>(null);
  const [loading, setLoading] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [pasted, setPasted] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const panelRef = useRef<HTMLElement>(null);
  const waiting = useRef<Pending | null>(null);

  const accounts = useCallback(async () => {
    const res = await fetchPath<{ files: AuthFile[] | null }>('/auth-files');
    return new Map(pluckArray<AuthFile>(res, 'files').map((f) => [f.name, f.modtime]));
  }, [fetchPath]);

  const setWaiting = (next: Pending | null) => {
    waiting.current = next;
    setPending(next);
  };

  const cancel = () => {
    if (waiting.current) void cancelSession(waiting.current.state);
    setWaiting(null);
  };

  const start = async (provider: SignInProvider) => {
    cancel();
    setError(null);
    setPasted('');
    setLoading(provider.id);
    try {
      const before = await accounts();
      const res = await apiClient.get<{ url?: string; state?: string; error?: string }>(`${provider.endpoint}?is_webui=true`);
      if (!res?.url || !res.state) throw new ApiError(200, res);
      setWaiting({ provider, url: res.url, state: res.state, before });
    } catch (e) {
      setError(failed(`Couldn't get a ${provider.label} sign-in link`, e));
    } finally {
      setLoading(null);
    }
  };

  // Opened from "Sign in again": go straight to that provider.
  const startRef = useRef(start);
  startRef.current = start;
  useEffect(() => {
    panelRef.current?.focus({ preventScroll: true });
    panelRef.current?.scrollIntoView({ block: 'nearest' });
    if (request.provider) void startRef.current(request.provider);
  }, [request]);

  useEffect(() => {
    if (!pending) return;
    const { provider, state, before } = pending;
    const finish = (problem?: string) => {
      if (waiting.current?.state !== state) return; // cancelled or replaced meanwhile
      setWaiting(null);
      if (problem) setError(problem);
      else toast(`${provider.label} account added`, 'ok');
      void qc.invalidateQueries({ queryKey: ['mgmt', '/auth-files'] });
      void qc.invalidateQueries({ queryKey: ['mgmt', '/routing/models'] });
    };
    const check = async () => {
      try {
        const res = await apiClient.get<{ status?: string; error?: string }>(`/get-auth-status?state=${encodeURIComponent(state)}`);
        if (res?.status === 'wait') return;
        if (res?.status === 'ok') return finish();
        if (res?.status === 'error') {
          return finish(failed(`${provider.label} sign-in did not finish`, new ApiError(200, res)));
        }
        // The backend no longer knows this sign-in, for example after a restart. Only the account list can tell.
        const now = await accounts();
        const arrived = [...now].some(([name, modified]) => before.get(name) !== modified);
        finish(arrived ? undefined : `VibeRouter restarted or lost track of this ${provider.label} sign-in, and no account was added. Get a new link.`);
      } catch {
        /* no answer right now: keep waiting */
      }
    };
    const timer = setInterval(() => void check(), 2000);
    return () => clearInterval(timer);
  }, [pending, accounts, qc, toast]);

  /** Finishes a sign-in done on another computer, whose browser could not reach this Mac's callback. */
  const submitPasted = async () => {
    if (!pending) return;
    const value = pasted.trim();
    let parsed: URL | null = null;
    try {
      parsed = new URL(value);
    } catch {
      parsed = null;
    }
    if (!parsed || !parsed.searchParams.get('state') || !(parsed.searchParams.get('code') || parsed.searchParams.get('error'))) {
      setError('Paste the full address from the other computer’s address bar. It starts with http://localhost and contains code= and state=.');
      return;
    }
    if (parsed.searchParams.get('state') !== pending.state) {
      setError('That address belongs to a different sign-in link. Use the address from the link shown here, or get a new link.');
      return;
    }
    setSubmitting(true);
    setError(null);
    try {
      await apiClient.post('/oauth-callback', { provider: pending.provider.id, redirect_url: value });
      setPasted('');
    } catch (e) {
      setError(`${failed("Couldn't finish the sign-in", e)} Get a new link and try again.`);
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <section className="glass panel" aria-labelledby="add-account-title" ref={panelRef} tabIndex={-1}>
      <div className="sec-head">
        <div className="sec-icon" aria-hidden>
          <Icon.Plus />
        </div>
        <div className="sec-titles">
          <h2 className="sec-title" id="add-account-title">
            Add account
          </h2>
          <div className="sec-sub">
            Get a sign-in link, then open it here or copy it into any browser or profile signed in to the account you want.
          </div>
        </div>
        <div className="sec-actions">
          <button className="icon-btn" aria-label="Close add account" onClick={() => { cancel(); onClose(); }}>
            <Icon.X />
          </button>
        </div>
      </div>

      <div className="chips" role="group" aria-label="Provider to sign in to">
        {SIGN_IN_PROVIDERS.map((p) => (
          <button
            key={p.id}
            className="chip"
            aria-pressed={pending?.provider.id === p.id}
            disabled={loading !== null}
            onClick={() => void start(p)}
            title={p.note}
          >
            <ProviderLogo provider={p.id} size={16} />
            {loading === p.id ? 'Getting link…' : p.label}
          </button>
        ))}
      </div>

      {pending && (
        <div className="list" style={{ marginTop: 'var(--s-3)' }}>
          <div className="list-row">
            <div className="row-main">
              <div className="row-info" style={{ minWidth: 0 }}>
                <div className="row-title">{pending.provider.label} sign-in link</div>
                <input
                  className="inp mono"
                  readOnly
                  value={pending.url}
                  aria-label={`${pending.provider.label} sign-in link`}
                  onFocus={(e) => e.currentTarget.select()}
                  style={{ width: '100%', marginTop: 'var(--s-1)' }}
                />
                <div className="row-note" role="status">
                  Waiting for you to finish signing in. The link works once and expires after about 5 minutes. If the{' '}
                  {pending.provider.label} page shows an error, get a new link instead of reloading it.
                </div>
              </div>
            </div>
            <div className="row-aside">
              <div className="row-actions">
                <CopyButton value={pending.url} label="Copy sign-in link" toastText="Sign-in link copied" />
                <a className="btn btn-ghost btn-sm" href={pending.url} target="_blank" rel="noopener noreferrer">
                  <Icon.Globe />
                  Open
                </a>
                <button className="btn btn-ghost btn-sm" onClick={cancel}>
                  Cancel
                </button>
              </div>
            </div>
          </div>
          <form
            className="list-row"
            onSubmit={(e) => {
              e.preventDefault();
              void submitPasted();
            }}
          >
            <div className="row-main">
              <div className="row-info" style={{ minWidth: 0, width: '100%' }}>
                <label className="row-title" htmlFor="pasted-callback">
                  Signed in on another computer?
                </label>
                <input
                  id="pasted-callback"
                  className="inp mono"
                  placeholder="http://localhost:…/…?state=…&code=…"
                  value={pasted}
                  onChange={(e) => setPasted(e.target.value)}
                  autoComplete="off"
                  spellCheck={false}
                  style={{ width: '100%', marginTop: 'var(--s-1)' }}
                />
                <div className="row-note">
                  After you approve, that browser opens a localhost page that fails to load. Copy its full address and paste it here.
                </div>
              </div>
            </div>
            <div className="row-aside">
              <button type="submit" className="btn btn-primary btn-sm" disabled={submitting || !pasted.trim()}>
                {submitting ? 'Finishing…' : 'Finish sign-in'}
              </button>
            </div>
          </form>
        </div>
      )}

      {error && (
        <p className="row-note" role="alert" style={{ marginTop: 'var(--s-3)', color: 'var(--bad)' }}>
          {error}
        </p>
      )}

      <div className="elsewhere">
        <div className="label">Other providers</div>
        <p className="row-note">
          {client.data?.platform === 'windows' || client.data?.platform === 'linux'
            ? 'These can only be added with VibeRouter on a Mac.'
            : 'Click the VibeRouter menu bar icon, open Settings, find the provider and choose Add Account.'}
        </p>
        <ul className="tags">
          {APP_PROVIDERS.map((id) => (
            <li key={id}>
              <ProviderLogo provider={id} size={18} />
              {providerMeta(id).label}
            </li>
          ))}
        </ul>
        <p className="row-note">
          Have an API key for Claude, OpenAI, Gemini or Vertex AI? Add it on the <Link to="/keys">API keys</Link> page.
        </p>
      </div>
    </section>
  );
}
