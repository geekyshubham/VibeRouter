/* ============================================================================
   LoginGate — everything shown before the console itself: connecting, proxy not
   running, and locked. Where VibeRouter has a desktop app, that signs in by
   itself, so it comes first and pasting the key is the second choice. On a
   server without one, the key is the way in, and the card says where it is.
   ========================================================================== */
import { useState, type FormEvent, type ReactNode } from 'react';
import { useAuth } from '../context/AuthContext';
import { AuthError, NetworkError, hostLabel } from '../lib/apiClient';
import { reason } from '../lib/errors';
import type { DesktopApp } from '../lib/types';
import BrandMark from './BrandMark';
import CopyButton from './CopyButton';
import Icon from '../lib/icons';

const KEY_COMMAND = 'sudo cat /var/lib/viberouter/keys.txt';
const START_COMMAND = 'sudo systemctl restart viberouter';

/** An older backend does not say which app runs it, so the browser is the only one to ask. */
const guess = (): DesktopApp => (/Windows/.test(navigator.userAgent) ? 'windows' : 'mac');

const OPEN_FROM: Record<'mac' | 'windows', string> = {
  mac: 'Open the console from the VibeRouter menu bar icon.',
  windows: 'Open the console with the Open console button in the VibeRouter window.',
};

function GateCard({ children, busy }: { children: ReactNode; busy?: boolean }) {
  return (
    <main className="gate" aria-busy={busy}>
      <div className="gate-card glass">
        <BrandMark size={40} />
        {children}
      </div>
    </main>
  );
}

function Command({ text, label }: { text: string; label: string }) {
  return (
    <div className="gate-command">
      <code>{text}</code>
      <CopyButton value={text} label={label} toastText="Command copied" />
    </div>
  );
}

export default function LoginGate() {
  const { phase, notice, app = guess(), retry } = useAuth();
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
            {app === 'none'
              ? 'Start it on that computer, for example with the command below. This page continues by itself.'
              : app === 'windows'
                ? 'Start VibeRouter and this page continues by itself.'
                : 'Start it from the VibeRouter menu bar icon and this page continues by itself.'}
          </p>
        </div>
        {app === 'none' && <Command text={START_COMMAND} label="Copy the command" />}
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
        <p className="gate-foot">
          No answer from <span className="mono">{hostLabel()}</span>. Checking every few seconds.
        </p>
      </GateCard>
    );
  }

  return (
    <GateCard>
      <div>
        <h1>{notice ? 'Sign in again' : 'Sign in to the console'}</h1>
        <p className="lede" role="status">
          {notice} {app === 'none' ? 'Enter the console key.' : `${OPEN_FROM[app]} It signs you in.`}
        </p>
      </div>
      {app === 'none' ? (
        <>
          <KeyForm label="Console key" primary />
          <div className="gate-where">
            <p>On the computer that runs VibeRouter, it is in the file made when it was installed:</p>
            <Command text={KEY_COMMAND} label="Copy the command" />
          </div>
        </>
      ) : (
        <details className="disclosure">
          <summary>
            <Icon.ChevronRight />
            Use the management key instead
          </summary>
          <KeyForm label="Management key" />
        </details>
      )}
      <p className="gate-foot">
        Connected to <span className="mono">{hostLabel()}</span>
      </p>
    </GateCard>
  );
}

function KeyForm({ label, primary }: { label: string; primary?: boolean }) {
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
    <form className="gate-form" onSubmit={submit}>
      <div className="field">
        <label htmlFor="mgmt-key">{label}</label>
        <div className="pw-wrap">
          <input
            id="mgmt-key"
            className="inp mono"
            type={show ? 'text' : 'password'}
            autoComplete="current-password"
            autoFocus={primary}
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
      <button className={`btn ${primary ? 'btn-primary' : 'btn-glass'} btn-block ${busy ? 'is-busy' : ''}`} type="submit" disabled={busy || !value.trim()}>
        {busy && <Icon.Refresh />}
        {busy ? 'Checking…' : 'Sign in'}
      </button>
    </form>
  );
}
