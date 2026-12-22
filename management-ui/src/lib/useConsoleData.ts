/* ============================================================================
   useConsoleData — the shared queries the shell and several pages read. Every
   caller uses the same query keys, so the rail badges, Overview, and the
   palette share one cache entry and one request per resource.
   ========================================================================== */
import { useMemo } from 'react';
import { useManagementQuery } from './useManagementQuery';
import { pluckArray } from './apiClient';
import type { AuthFile, ClientInfo, ModelCatalogEntry, ModelRoutingResponse } from './types';

export function useAuthFiles() {
  const q = useManagementQuery<{ files: AuthFile[] | null }>('/auth-files', { refetchInterval: 30_000 });
  const files = useMemo(
    () => pluckArray<AuthFile>(q.data, 'files').filter((f) => f && f.name && !f.name.split(/[\\/]/).pop()?.startsWith('.')),
    [q.data],
  );
  return { ...q, files };
}

export function useRouting() {
  const q = useManagementQuery<ModelRoutingResponse>('/routing/models', { refetchInterval: 30_000 });
  // Kiro reaches the backend as a claude-api-key bridge (see ConfigComposer.swift),
  // so the backend reports its models as "claude". They are Kiro's.
  const data = useMemo(
    () =>
      q.data && {
        ...q.data,
        models: pluckArray<ModelCatalogEntry>(q.data, 'models').map((m) => (m.id.startsWith('kiro/') ? { ...m, providers: ['kiro'] } : m)),
      },
    [q.data],
  );
  return { ...q, data } as typeof q;
}

/** The key VibeRouter made for the tools it sets up (LocalAPIKey.swift: "vr-" and
 *  64 hex digits), or the one every install shared before that. Generated access
 *  keys are shorter, so the two cannot be confused. */
const isAppKey = (key: string) => key === 'viberouter' || /^vr-[0-9a-f]{64}$/.test(key);

export function useAccessKeys() {
  const q = useManagementQuery<{ 'api-keys': string[] | null }>('/api-keys');
  return useMemo(() => {
    const all = pluckArray<string>(q.data, 'api-keys');
    const keys = all.filter((k) => !isAppKey(k));
    return {
      query: q,
      loaded: q.data !== undefined,
      /** The user's own keys. */
      keys,
      /** A key that works now, for the Playground and setup instructions; '' when none is needed. */
      usable: all.find((k) => isAppKey(k) && k !== 'viberouter') ?? all[0] ?? '',
      required: all.length > 0,
    };
  }, [q]);
}

/** Where tools connect. The backend knows: 8317 on a Mac, its own port elsewhere. */
export function useClientInfo() {
  const q = useManagementQuery<ClientInfo>('/client-info', { refetchInterval: 30_000 });
  const root = q.data?.client_base_url?.replace(/\/+$/, '') ?? '';
  return { ...q, endpoints: { anthropic: root, openai: root && `${root}/v1` } };
}
