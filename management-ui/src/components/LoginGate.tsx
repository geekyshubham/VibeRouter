/* ============================================================================
   LoginGate — everything shown before the console itself: connecting, proxy not
   running, and locked. Opening the console from VibeRouter signs in by itself,
   so that comes first and pasting the management key is the second choice.
   ========================================================================== */
import { useState, type FormEvent, type ReactNode } from 'react';
import { useAuth } from '../context/AuthContext';
import { AuthError, NetworkError, hostLabel } from '../lib/apiClient';
import { reason } from '../lib/errors';
import { BrandMark } from './BrandMark';
import Icon from '../lib/icons';

// The backend is not available yet, so the browser is the only one to ask.
const onWindows = /Windows/.test(navigator.userAgent);
const openFrom = onWindows
  ? 'Open the console with the Open console button in the VibeRouter window.'
  : 'Open the console from the VibeRouter menu bar icon.';

function GateCard({ children, busy }: { children: ReactNode; busy?: boolean }) {
  return (
    <main className="gate" aria-busy={busy}>
      <div className="backdrop" aria-hidden />
      <div className="gate-card glass">
        <div className="brand-mark">
          <BrandMark size={28} />
        </div>
        {children}
      </div>
    </main>
  );
}

export default function LoginGate() {
  const { phase, notice, retry } = useAuth();
  const [checking, setChecking] = useState(false);

  if (phase === 'connecting') {
    return (
      <GateCard busy>
        <p className="lede">Connecting to the proxy…</p>
      </GateCard>
    );
  }

  if (phase === 'unreachable') {
    return (
      <GateCard>
        <div role="alert">
          <h1>The proxy is not running</h1>
          <p className="lede">
            {onWindows ? 'Start VibeRouter' : 'Start it from the VibeRouter menu bar icon'} and this page continues by itself.
          </p>
        </div>
        <button
          className={`btn btn-primary btn-block ${checking ? 'is-busy' : ''}`}
          aria-disabled={checking}
          onClick={async () => {
            if (checking) return;
            setChecking(true);
            await retry();
            setChecking(false);
          }}
        >
          <Icon.Refresh />
          Try again
        </button>
        <div className="gate-foot">
          No answer from <span className="mono">{hostLabel()}</span>. Checking every few seconds.
        </div>
      </GateCard>
    );
  }

  return (
    <GateCard>
      <div>
        <h1>{notice ? 'Sign in again' : 'Sign in to the console'}</h1>
        <p className="lede" role="status">
          {notice} {openFrom} It signs you in.
        </p>
      </div>
      <KeyForm />
      <div className="gate-foot">
        Connected to <span className="mono">{hostLabel()}</span>
      </div>
    </GateCard>
  );
}

function KeyForm() {
  const { login } = useAuth();
  const [value, setValue] = useState('');
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const [show, setShow] = useState(false);

  async function submit(e: FormEvent) {
    e.preventDefault();
    if (!value.trim() || busy) return;
    setBusy(true);
    setError('');
    try {
      await login(value);
    } catch (err) {
      if (err instanceof AuthError && err.status === 401) setError('That key was not accepted. Copy it again and retry.');
      else if (err instanceof NetworkError) setError('The proxy stopped answering. Start VibeRouter, then retry.');
      else setError(reason(err));
      setBusy(false);
    }
  }

  return (
    <details className="disclosure">
      <summary>
        <Icon.ChevronRight />
        Use the management key instead
      </summary>
      <form className="stack" onSubmit={submit}>
        <div className="field">
          <label htmlFor="mgmt-key">Management key</label>
          <div className="pw-wrap">
            <input
              id="mgmt-key"
              className="inp mono"
              type={show ? 'text' : 'password'}
              autoComplete="current-password"
              placeholder="Paste your key"
              value={value}
              onChange={(e) => setValue(e.target.value)}
              aria-invalid={Boolean(error)}
              aria-describedby="gate-err"
            />
            <button type="button" className="icon-btn" aria-label={show ? 'Hide key' : 'Show key'} onClick={() => setShow((s) => !s)}>
              {show ? <Icon.EyeOff /> : <Icon.Eye />}
            </button>
          </div>
          <div className="gate-err" id="gate-err" role="alert">
            {error}
          </div>
        </div>
        <button className={`btn btn-glass btn-block ${busy ? 'is-busy' : ''}`} type="submit" disabled={busy || !value.trim()}>
          {busy ? <Icon.Refresh /> : <Icon.Lock />}
          {busy ? 'Checking…' : 'Sign in'}
        </button>
      </form>
    </details>
  );
}
