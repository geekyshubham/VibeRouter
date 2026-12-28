/* ============================================================================
   useSignIn — one sign-in at a time, from the first request to the saved
   account. A sign-in is a link that comes back to this computer, or a code
   entered on the provider's page. The backend waits for the provider; this asks
   it every 2 seconds how it went. Starting another one, cancelling, or leaving
   ends the one that is waiting (DELETE /oauth-session).
   ========================================================================== */
import { useCallback, useEffect, useRef, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import apiClient, { ApiError, pluckArray } from '../../lib/apiClient';
import { failed } from '../../lib/errors';
import type { AddProvider } from '../../lib/providers';
import type { AuthFile, DeviceSignIn, DeviceSignInRequest, SignInProgress } from '../../lib/types';
import { useManagementFetch } from '../../lib/useManagementQuery';

export interface SignInRequest {
  provider: AddProvider;
  kind: 'link' | 'code';
  /** How Kiro was bought. */
  kiro?: Pick<DeviceSignInRequest, 'method' | 'start_url' | 'region'>;
  /** Google Cloud project, for Gemini. */
  project?: string;
}
export interface Session {
  request: SignInRequest;
  state: string;
  url: string;
  /** '' for a link, or when the provider shows the code itself. */
  code: string;
  urlHasCode: boolean;
  /** null when the backend does not say. */
  expiresAt: number | null;
}
export type SignIn =
  | { at: 'idle' }
  | { at: 'starting'; request: SignInRequest }
  | { at: 'waiting'; session: Session }
  | { at: 'failed'; request: SignInRequest; problem: string }
  /** `file` is the account's file name, when it is known. `known`: it was here before. */
  | { at: 'done'; request: SignInRequest; file: string | undefined; known: boolean };

const cancelSession = (state: string) =>
  // Nothing to tell the user if this fails: the sign-in also expires by itself.
  void apiClient.del(`/oauth-session?state=${encodeURIComponent(state)}`).catch(() => undefined);

/** A time that is already over when it arrives means that the clocks differ, not that the code is old. */
const readExpiry = (iso: string | undefined) => {
  const t = iso ? new Date(iso).getTime() : NaN;
  return t > Date.now() ? t : null;
};

async function ask({ provider, kind, kiro, project }: SignInRequest): Promise<DeviceSignIn> {
  if (kind === 'code' && provider.codeEndpoint === '/device-sign-in') {
    return apiClient.post<DeviceSignIn>('/device-sign-in', { provider: provider.id, ...kiro });
  }
  const query = new URLSearchParams({ is_webui: 'true', ...(project && { project_id: project }) });
  return apiClient.get<DeviceSignIn>(`${kind === 'code' ? provider.codeEndpoint : provider.linkEndpoint}?${query}`);
}

export function useSignIn() {
  const qc = useQueryClient();
  const fetchPath = useManagementFetch();
  const [signIn, setSignIn] = useState<SignIn>({ at: 'idle' });
  const waiting = useRef<Session | null>(null);
  /** Goes up with every start and cancel, so that a late answer is recognised. */
  const run = useRef(0);
  /** The accounts before the sign-in: file name to the time it changed. */
  const before = useRef(new Map<string, string>());

  const readAccounts = useCallback(async () => {
    const res = await fetchPath<{ files: AuthFile[] | null }>('/auth-files');
    return new Map(pluckArray<AuthFile>(res, 'files').map((f) => [f.name, f.modtime]));
  }, [fetchPath]);

  const cancel = useCallback(() => {
    run.current++;
    if (waiting.current) cancelSession(waiting.current.state);
    waiting.current = null;
    setSignIn({ at: 'idle' });
  }, []);
  useEffect(() => cancel, [cancel]);

  const start = useCallback(
    async (request: SignInRequest) => {
      cancel();
      const mine = run.current;
      setSignIn({ at: 'starting', request });
      const { label } = request.provider;
      try {
        before.current = await readAccounts();
        if (run.current !== mine) return;
        const res = await ask(request);
        if (run.current !== mine) {
          if (res?.state) cancelSession(res.state);
          return;
        }
        if (!res?.url || !res.state) throw new ApiError(200, res);
        const code = request.kind === 'code' ? (res.user_code ?? '') : '';
        const session: Session = {
          request,
          state: res.state,
          url: res.url,
          code,
          urlHasCode: Boolean(code) && (res.url_has_code ?? res.url.includes(code)),
          expiresAt: readExpiry(res.expires_at),
        };
        waiting.current = session;
        setSignIn({ at: 'waiting', session });
      } catch (err) {
        if (run.current !== mine) return;
        const old = err instanceof ApiError && err.status === 404;
        setSignIn({
          at: 'failed',
          request,
          problem: old ? `This version of VibeRouter cannot sign in to ${label} with a ${request.kind}. Update VibeRouter first.` : failed(`Couldn't get a ${label} sign-in ${request.kind}`, err),
        });
      }
    },
    [cancel, readAccounts],
  );

  const session = signIn.at === 'waiting' ? signIn.session : null;
  const state = session?.state;
  const expiresAt = session?.expiresAt ?? null;

  useEffect(() => {
    if (!state || !waiting.current) return;
    const { request } = waiting.current;
    const { label } = request.provider;
    const end = (next: SignIn) => {
      if (waiting.current?.state !== state) return; // cancelled or replaced meanwhile
      waiting.current = null;
      setSignIn(next);
      for (const path of ['/auth-files', '/routing/models', '/providers', '/quota']) void qc.invalidateQueries({ queryKey: ['mgmt', path] });
    };
    /** The accounts that are new or changed since the sign-in began. */
    const arrived = async () => [...(await readAccounts())].filter(([name, changed]) => before.current.get(name) !== changed).map(([name]) => name);

    let asking = false;
    const check = async () => {
      if (asking) return;
      asking = true;
      try {
        const res = await apiClient.get<SignInProgress>(`/get-auth-status?state=${encodeURIComponent(state)}`);
        if (res?.status === 'wait') {
          const next = readExpiry(res.expires_at);
          if (next) setSignIn((s) => (s.at === 'waiting' && s.session.state === state && s.session.expiresAt !== next ? { at: 'waiting', session: { ...s.session, expiresAt: next } } : s));
        } else if (res?.status === 'ok') {
          // An earlier backend does not say which account it was.
          const file = res.account?.name ?? (await arrived())[0];
          end({ at: 'done', request, file, known: file !== undefined && before.current.has(file) });
        } else if (res?.status === 'error') {
          end({ at: 'failed', request, problem: failed(`${label} sign-in did not finish`, new ApiError(200, res)) });
        } else {
          // The backend no longer knows this sign-in, for example after a restart. Only the account list can tell.
          const [file] = await arrived();
          end(
            file
              ? { at: 'done', request, file, known: before.current.has(file) }
              : { at: 'failed', request, problem: `VibeRouter restarted or lost track of this ${label} sign-in, and no account was added. Get a new ${request.kind}.` },
          );
        }
      } catch {
        /* no answer right now: keep waiting */
      } finally {
        asking = false;
      }
    };
    void check();
    const timer = setInterval(() => void check(), 2000);
    // Coming back from the provider's tab, where timers here run slowly.
    const onVisible = () => !document.hidden && void check();
    document.addEventListener('visibilitychange', onVisible);
    return () => {
      clearInterval(timer);
      document.removeEventListener('visibilitychange', onVisible);
    };
  }, [state, qc, readAccounts]);

  useEffect(() => {
    if (!state || !expiresAt) return;
    const timer = setTimeout(() => {
      const old = waiting.current;
      if (old?.state !== state) return;
      cancel();
      setSignIn({ at: 'failed', request: old.request, problem: `This ${old.request.kind} has expired.` });
    }, expiresAt - Date.now());
    return () => clearTimeout(timer);
  }, [state, expiresAt, cancel]);

  /** Hands over the address the browser ended on. Answers the problem, or null. */
  const paste = useCallback(async (address: string): Promise<string | null> => {
    const current = waiting.current;
    if (!current) return null;
    let query: URLSearchParams | null = null;
    try {
      query = new URL(address.trim()).searchParams;
    } catch {
      /* not an address */
    }
    if (!query?.get('state') || !(query.get('code') || query.get('error'))) {
      return 'Paste the full address from the browser’s address bar. It starts with http://localhost and contains code= and state=.';
    }
    if (query.get('state') !== current.state) {
      return 'That address belongs to a different sign-in link. Use the address from the link shown here, or get a new link.';
    }
    try {
      await apiClient.post('/oauth-callback', { provider: current.request.provider.callbackName ?? current.request.provider.id, redirect_url: address.trim() });
      return null;
    } catch (err) {
      return `${failed("Couldn't finish the sign-in", err)} Get a new link and try again.`;
    }
  }, []);

  return { signIn, start, cancel, paste };
}
