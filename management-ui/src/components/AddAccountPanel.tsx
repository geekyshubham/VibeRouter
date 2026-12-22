/* AddAccountPanel — sign in another account from the console. The backend makes a
   fresh OAuth link and listens for its callback; the link can be copied into any
   browser or profile (for example a Workspace one) or opened here. */
import { useEffect, useRef, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import apiClient, { ApiError, errorMessageOf } from '../lib/apiClient';
import Icon from '../lib/icons';
import ProviderLogo from './ProviderLogo';
import CopyButton from './CopyButton';
import { useToast } from '../context/ToastContext';

const PROVIDERS = [
  { id: 'antigravity', label: 'Antigravity', endpoint: '/antigravity-auth-url', note: 'Personal Google or Workspace team account' },
  { id: 'claude', label: 'Claude', endpoint: '/anthropic-auth-url', note: 'Claude Pro or Max' },
  { id: 'codex', label: 'Codex', endpoint: '/codex-auth-url', note: 'ChatGPT account' },
  { id: 'grok', label: 'xAI Grok', endpoint: '/xai-auth-url', note: 'xAI account' },
] as const;

type Pending = { provider: (typeof PROVIDERS)[number]; url: string; state: string };

export default function AddAccountPanel({ onClose }: { onClose: () => void }) {
  const qc = useQueryClient();
  const { toast } = useToast();
  const [pending, setPending] = useState<Pending | null>(null);
  const [loading, setLoading] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [pasted, setPasted] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const poll = useRef<ReturnType<typeof setInterval>>();

  useEffect(() => () => clearInterval(poll.current), []);

  const start = async (provider: Pending['provider']) => {
    clearInterval(poll.current);
    setPending(null);
    setError(null);
    setLoading(provider.id);
    try {
      const res = await apiClient.get<{ url?: string; state?: string; error?: string }>(`${provider.endpoint}?is_webui=true`);
      if (!res?.url || !res.state) throw new Error(res?.error || 'No sign-in link came back');
      const next = { provider, url: res.url, state: res.state };
      setPending(next);
      setPasted('');
      watch(next);
    } catch (e) {
      const message = e instanceof ApiError ? errorMessageOf(e.body) : null;
      setError(
        message === 'failed to start callback server'
          ? `Another ${provider.label} sign-in is still waiting (in the VibeRouter app or another tab). Finish or cancel it, then try again.`
          : message || `Couldn't get a ${provider.label} sign-in link.`,
      );
    } finally {
      setLoading(null);
    }
  };

  const watch = (p: Pending) => {
    poll.current = setInterval(async () => {
      try {
        const res = await apiClient.get<{ status?: string; error?: string }>(`/get-auth-status?state=${encodeURIComponent(p.state)}`);
        if (res?.status === 'wait') return;
        clearInterval(poll.current);
        setPending(null);
        if (res?.status === 'ok') {
          toast(`${p.provider.label} account added`, 'ok');
          void qc.invalidateQueries({ queryKey: ['mgmt', '/auth-files'] });
        } else {
          setError(`${p.provider.label} sign-in failed: ${res?.error || 'unknown error'}. Get a new link and try again.`);
        }
      } catch {
        /* transient: keep waiting */
      }
    }, 2000);
  };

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
      const message = e instanceof ApiError ? errorMessageOf(e.body) : null;
      setError(message ? `Couldn't finish sign-in: ${message}. Get a new link and try again.` : "Couldn't finish sign-in.");
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <section className="glass panel" aria-labelledby="add-account-title">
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
          <button className="icon-btn" aria-label="Close add account" onClick={onClose}>
            <Icon.X />
          </button>
        </div>
      </div>

      <div className="chips" role="group" aria-label="Provider to sign in to">
        {PROVIDERS.map((p) => (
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
                <div className="row-meta">
                  Waiting for you to finish signing in… Each link works once and expires after about 5 minutes; if Google shows an
                  error, get a new link instead of reloading the page.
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
                <button
                  className="btn btn-ghost btn-sm"
                  onClick={() => {
                    clearInterval(poll.current);
                    setPending(null);
                  }}
                >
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
                <div className="row-meta">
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
        <p className="row-meta" role="alert" style={{ marginTop: 'var(--s-3)', color: 'var(--bad)' }}>
          {error}
        </p>
      )}
    </section>
  );
}
