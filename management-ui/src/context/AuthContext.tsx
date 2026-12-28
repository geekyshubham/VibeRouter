/* ============================================================================
   AuthContext — who may see the console. A one-time ticket from the VibeRouter
   app (lib/session.ts) is traded for a session token, kept in sessionStorage.
   Phases:
     connecting   first contact with the backend
     unreachable  the proxy is not running; retried every few seconds. A key is
                  never asked for here, because it could not help.
     locked       running, but there is no valid session
     ready        signed in
   `app` is the desktop app that runs the server, so the gate can say where to go.
   ========================================================================== */
import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState, type ReactNode } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import apiClient, { AuthError, NetworkError, registerAuthErrorHandler, setCredential } from '../lib/apiClient';
import { reason } from '../lib/errors';
import { playground } from '../lib/playground';
import { pendingTicket } from '../lib/session';
import type { AuthMode, DesktopApp } from '../lib/types';
import { useOnline } from './OnlineContext';

const TOKEN_STORAGE = 'vp_mgmt_key';
/** Kept so the gate can still say how to start a server that does not answer. */
const APP_STORAGE = 'vr_app';
const RETRY_MS = 3000;

type Phase = 'connecting' | 'unreachable' | 'locked' | 'ready';

interface AuthCtx {
  phase: Phase;
  /** Why the console is locked, when there is something to say. */
  notice: string;
  /** Which desktop app runs the server; undefined when an older backend does not say. */
  app: DesktopApp | undefined;
  /** Try the backend again now. */
  retry: () => Promise<void>;
  login: (key: string) => Promise<void>;
  lock: () => void;
}

const Ctx = createContext<AuthCtx | null>(null);

function keep(token: string) {
  setCredential(token);
  if (token) sessionStorage.setItem(TOKEN_STORAGE, token);
  else sessionStorage.removeItem(TOKEN_STORAGE);
}

function savedApp(): DesktopApp | undefined {
  const app = localStorage.getItem(APP_STORAGE);
  return app === 'mac' || app === 'windows' || app === 'none' ? app : undefined;
}

export function AuthProvider({ children }: { children: ReactNode }) {
  const qc = useQueryClient();
  const { setOnline } = useOnline();
  const [phase, setPhase] = useState<Phase>('connecting');
  const [notice, setNotice] = useState('');
  const [app, setApp] = useState(savedApp);
  const phaseRef = useRef(phase);
  phaseRef.current = phase;
  const attempt = useRef<Promise<void> | null>(null);

  const connect = useCallback(async () => {
    let problem = '';
    try {
      const ticket = pendingTicket.get();
      if (ticket) {
        try {
          const session = await apiClient.post<{ token?: string }>('/session', { ticket });
          if (session?.token) keep(session.token);
        } catch (err) {
          if (err instanceof NetworkError) throw err;
          problem = 'That sign-in link was already used or has expired.';
        }
        pendingTicket.clear();
      }

      const stored = sessionStorage.getItem(TOKEN_STORAGE) ?? '';
      setCredential(stored);
      if (!stored) {
        // /auth-mode needs no key, so this only asks whether the backend answers at all.
        const mode = await apiClient.get<AuthMode>('/auth-mode').catch((err) => {
          if (err instanceof NetworkError) throw err;
          return undefined;
        });
        setApp(mode?.app);
        if (mode?.app) localStorage.setItem(APP_STORAGE, mode.app);
        else localStorage.removeItem(APP_STORAGE);
        setNotice(problem);
        setPhase('locked');
        return;
      }
      try {
        await apiClient.get('/config');
      } catch (err) {
        if (err instanceof NetworkError) throw err;
        if (err instanceof AuthError) {
          keep('');
          setNotice(problem || (err.status === 403 ? reason(err) : 'Your session has ended.'));
          setPhase('locked');
          return;
        }
        // Any other answer means the session was accepted; the pages show what failed.
      }
      setNotice('');
      setOnline();
      setPhase('ready');
    } catch {
      setPhase('unreachable');
    }
  }, [setOnline]);

  // One attempt at a time: a ticket must not be sent twice.
  const retry = useCallback(() => {
    attempt.current ??= connect().finally(() => {
      attempt.current = null;
    });
    return attempt.current;
  }, [connect]);

  useEffect(() => {
    void retry();
    pendingTicket.onArrival(() => void retry());
  }, [retry]);

  useEffect(() => {
    if (phase !== 'unreachable') return;
    const timer = setInterval(() => void retry(), RETRY_MS);
    return () => clearInterval(timer);
  }, [phase, retry]);

  const end = useCallback(
    (why: string) => {
      keep('');
      setNotice(why);
      setPhase('locked');
      // Keys, logs and chats must not stay in memory behind the lock screen.
      qc.clear();
      playground.reset();
    },
    [qc],
  );
  const lock = useCallback(() => {
    // Ends the session on the backend too. Locking must work even if that fails; it also expires by itself.
    apiClient.del('/session').catch(() => undefined);
    end('');
  }, [end]);

  useEffect(() => {
    registerAuthErrorHandler(() => {
      if (phaseRef.current === 'ready') end('Your session has ended.');
    });
  }, [end]);

  const login = useCallback(
    async (key: string) => {
      const candidate = key.trim();
      setCredential(candidate);
      try {
        await apiClient.get('/config');
      } catch (err) {
        setCredential('');
        throw err;
      }
      keep(candidate);
      setNotice('');
      setOnline();
      setPhase('ready');
    },
    [setOnline],
  );

  const value = useMemo(() => ({ phase, notice, app, retry, login, lock }), [phase, notice, app, retry, login, lock]);
  return <Ctx.Provider value={value}>{children}</Ctx.Provider>;
}

export function useAuth(): AuthCtx {
  const ctx = useContext(Ctx);
  if (!ctx) throw new Error('useAuth must be used within AuthProvider');
  return ctx;
}
