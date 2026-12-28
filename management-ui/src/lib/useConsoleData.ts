/* ============================================================================
   useConsoleData — the shared queries the shell and the pages read. Every
   caller uses the same query keys, so the sidebar, the status bar, the pages
   and the palette share one cache entry and one request per resource.

   Start with useAccounts(): it joins the account files, their limits and the
   provider switches, and decides each account's name and state once.
   Hooks marked "new" return `data: null` on a backend without the endpoint.
   ========================================================================== */
import { useCallback, useMemo, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { useManagementQuery, useOptionalQuery } from './useManagementQuery';
import apiClient, { ApiError, asArray, pluckArray } from './apiClient';
import { todayKey } from './format';
import { accountState, currentProblem, needsAttention, type AccountState } from './health';
import { useAccountName } from './privacy';
import { providerMeta, type ProviderMeta } from './providers';
import { headlineWindow, isUsedUp, limitLabel, usedUpWindow } from './quota';
import { timeZone } from './timeZone';
import { useNow } from './useNow';
import type {
  AccountPlan,
  AccountQuota,
  AuthFile,
  ClientInfo,
  CompatProvider,
  CompatKeyEntry,
  ConsoleSettings,
  ForecastPool,
  ModelCatalogEntry,
  ModelRoutingResponse,
  Pricing,
  ProviderEntry,
  ProviderStatusResponse,
  QuotaForecast,
  QuotaGroup,
  QuotaResponse,
  QuotaWindow,
  RequestEntry,
  ServiceStatus,
  UsageSource,
  UsageSummary,
} from './types';

const MINUTE = 60_000;

/* --------------------------------------------------------------- ACCOUNTS */

/** A file that only holds an API key of a provider in the configuration. It is no account: the
 *  provider is listed with its keys, and switching the file changes nothing. */
const isKeyFile = (f: AuthFile) => (f.provider || f.type)?.toLowerCase() === 'openai-compat';

export function useAuthFiles() {
  const q = useManagementQuery<{ files: AuthFile[] | null }>('/auth-files', { refetchInterval: 30_000 });
  const files = useMemo(
    () => pluckArray<AuthFile>(q.data, 'files').filter((f) => f && f.name && !f.name.split(/[\\/]/).pop()?.startsWith('.') && !isKeyFile(f)),
    [q.data],
  );
  return { ...q, files };
}

/** New. Limits of every account. Asks every 2 seconds while a check is running, else every minute. */
export function useQuota() {
  const q = useOptionalQuery<QuotaResponse>('/quota', { refetchInterval: (d) => (d?.checking ? 2000 : MINUTE) });
  const accounts = useMemo(() => pluckArray<AccountQuota>(q.data, 'accounts').map(withPlainLabels), [q.data]);
  const byName = useMemo(() => new Map(accounts.map((a) => [a.name, a])), [accounts]);
  /** Two keys of one provider share a name, so keys are found by their index. */
  const byIndex = useMemo(() => new Map(accounts.map((a) => [a.auth_index, a])), [accounts]);
  return { ...q, byName, byIndex };
}
const plain = (w: QuotaWindow) => ({ ...w, label: limitLabel(w.label) });
const withPlainLabels = (a: AccountQuota): AccountQuota => ({
  ...a,
  windows: asArray<QuotaWindow>(a.windows).map(plain),
  groups: asArray<QuotaGroup>(a.groups).map((g) => ({ ...g, windows: asArray<QuotaWindow>(g.windows).map(plain) })),
});

/** New. How long the limits of each provider last together. */
export function useForecast(enabled = true) {
  const q = useOptionalQuery<QuotaForecast>('/quota/forecast', { enabled, refetchInterval: 5 * MINUTE });
  const data = useMemo(() => {
    const named = <T extends ForecastPool>(pool: T | null) => pool && { ...pool, title: limitLabel(pool.title) };
    return q.data && { ...q.data, providers: asArray<QuotaForecast['providers'][number]>(q.data.providers).map((p) => ({ ...p, short: named(p.short), long: named(p.long) })) };
  }, [q.data]);
  return { ...q, data } as typeof q;
}

/** New. Provider switches and account counts. */
export function useProviders() {
  const q = useOptionalQuery<{ providers: ProviderEntry[] | null }>('/providers', { refetchInterval: MINUTE });
  const providers = useMemo(() => pluckArray<ProviderEntry>(q.data, 'providers'), [q.data]);
  /** Takes any spelling of the provider's id. */
  const isOff = useCallback((id: string) => providers.some((p) => p.disabled && (p.id === id || providerMeta(p.id).key === providerMeta(id).key)), [providers]);
  return { ...q, providers, isOff };
}

/** New. Whether each provider's own service is working. */
export function useProviderStatus() {
  const q = useOptionalQuery<ProviderStatusResponse>('/provider-status', { refetchInterval: 5 * MINUTE });
  const services = useMemo(() => pluckArray<ServiceStatus>(q.data, 'providers'), [q.data]);
  /** The service behind a provider, if there is a feed for it. */
  const statusOf = useCallback(
    (id: string) => services.find((s) => asArray<string>(s.covers).some((c) => providerMeta(c).key === providerMeta(id).key)),
    [services],
  );
  return { ...q, services, statusOf };
}

/** One account with everything the console knows about it. */
export interface Account {
  file: AuthFile;
  /** Ready to print: nickname or email, with "Hide email addresses" applied. */
  name: string;
  provider: ProviderMeta;
  state: AccountState;
  quota: AccountQuota | undefined;
  plan: AccountPlan | undefined;
  /** The window that matters most, when the account reports limits. */
  headline: QuotaWindow | undefined;
  /** The limit that is used up, when that is why the account is not ready. */
  usedUp: QuotaWindow | undefined;
  providerOff: boolean;
  /** An API key of a provider in the configuration. It has no file, so it is managed on the API keys page. */
  isKey?: boolean;
  /** The key as the backend shows it: its first and last characters. */
  maskedKey?: string;
  /** False when the backend does not count its requests. */
  counted?: boolean;
}

interface KeyUsage {
  success: number;
  failed: number;
  recent_requests: AuthFile['recent_requests'];
}

/** The API keys of the providers added by address, each like an account: "Key 1", "Key 2". */
function useProviderKeys(byIndex: Map<string, AccountQuota>, limitsKnown: boolean, now: number): { keys: Account[]; keysLoaded: boolean } {
  const known = useProviders();
  const list = useOptionalQuery<{ 'openai-compatibility': CompatProvider[] | null }>('/openai-compatibility', { refetchInterval: MINUTE });
  const usage = useOptionalQuery<Record<string, Record<string, KeyUsage>>>('/api-key-usage', { refetchInterval: 30_000 });
  const keys = useMemo(() => {
    // Without /providers they cannot be switched, and there is nothing to say about them.
    if (!known.data) return [];
    return pluckArray<CompatProvider>(list.data, 'openai-compatibility')
      .filter((p) => p?.name)
      .flatMap((p) => {
        const id = p.name.toLowerCase();
        const meta = providerMeta(p.name);
        // The switch shows at once in /providers.
        const off = known.providers.find((e) => e.kind === 'compatible' && e.id === p.name)?.disabled ?? p.disabled;
        const provider: ProviderMeta = { ...meta, key: id, label: p['display-name'] || meta.label };
        return asArray<CompatKeyEntry>(p['api-key-entries']).map((entry, i): Account => {
          const index = entry['auth-index'] ?? '';
          const counts = usage.data?.[id]?.[`${p['base-url']}|${entry['api-key']}`];
          const file = {
            name: `key:${p.name}:${i + 1}`, id: `key:${p.name}:${i + 1}`, auth_index: index, provider: p.name, type: p.name, label: `Key ${i + 1}`,
            disabled: off, status: off ? 'disabled' : 'active', status_message: '', unavailable: false,
            success: counts?.success ?? 0, failed: counts?.failed ?? 0, recent_requests: counts?.recent_requests ?? [],
          } as unknown as AuthFile;
          const q = byIndex.get(index) ?? (limitsKnown ? ({ state: 'unsupported', windows: [], groups: [] } as unknown as AccountQuota) : undefined);
          const state = accountState(file, q, off, now);
          return {
            file,
            name: file.label,
            provider,
            // A refused key is replaced, not signed in to.
            state: state === 'sign_in' ? 'failing' : state,
            quota: q,
            plan: q?.plan ?? undefined,
            headline: headlineWindow(q),
            usedUp: usedUpWindow(q, now),
            providerOff: off,
            isKey: true,
            maskedKey: entry['api-key'],
            counted: Boolean(counts),
          };
        });
      });
  }, [known.data, known.providers, list.data, usage.data, byIndex, limitsKnown, now]);
  return { keys, keysLoaded: !known.isLoading && !list.isLoading };
}

/** Accounts joined with their limits and provider switches. isLoading, isError and refetch are those of /auth-files.
 *  `keys` are the API keys of providers added by address: shown beside the accounts, and never counted as accounts.
 *  `all` is both. */
export function useAccounts() {
  const auth = useAuthFiles();
  const quota = useQuota();
  const { isOff } = useProviders();
  const nameOf = useAccountName();
  const now = useNow(MINUTE);
  const { files } = auth;
  const { byName, byIndex } = quota;
  const { keys, keysLoaded } = useProviderKeys(byIndex, Boolean(quota.data), now);
  const accounts = useMemo<Account[]>(
    () =>
      files.map((file) => {
        const provider = providerMeta(file.provider || file.type || file.name);
        const q = byName.get(file.name);
        const providerOff = isOff(file.provider || file.type);
        return {
          file,
          name: nameOf(file),
          provider,
          state: accountState(file, q, providerOff, now),
          quota: q,
          plan: q?.plan ?? file.plan ?? undefined,
          headline: headlineWindow(q),
          usedUp: usedUpWindow(q, now, currentProblem(file, now)?.refused),
          providerOff,
        };
      }),
    [files, byName, isOff, nameOf, now],
  );
  const counts = useMemo(() => {
    const c: Record<AccountState, number> = { ready: 0, limited: 0, paused: 0, sign_in: 0, failing: 0, off: 0 };
    accounts.forEach((a) => c[a.state]++);
    return c;
  }, [accounts]);
  const all = useMemo(() => [...accounts, ...keys], [accounts, keys]);
  return { ...auth, accounts, keys, keysLoaded, all, counts, quota, attention: all.filter((a) => needsAttention(a.state)).length };
}

/** Accounts that report how much is used, most used first. Off accounts are left out. */
export function closestToLimit(accounts: Account[]): (Account & { headline: QuotaWindow })[] {
  return accounts
    .filter((a): a is Account & { headline: QuotaWindow } => a.state !== 'off' && a.headline?.used_percent != null)
    .sort((a, b) => (b.headline.used_percent ?? 0) - (a.headline.used_percent ?? 0));
}

/** The account to watch: the most used one that still has something left, else one that is used up. */
export function nextToRunOut(accounts: Account[], now: number) {
  const list = closestToLimit(accounts);
  return list.find((a) => !isUsedUp(a.headline, now)) ?? list[0];
}

/** Checks the limits now (all, or one account), then reads accounts and limits again. */
export function useCheckLimits() {
  const qc = useQueryClient();
  const [busy, setBusy] = useState(false);
  const check = useCallback(
    async (authIndex?: string) => {
      setBusy(true);
      try {
        await apiClient.post('/quota/refresh', authIndex ? { auth_index: authIndex } : {}).catch((err) => {
          // An older backend has no limits to check; the accounts are still read again.
          if (!(err instanceof ApiError && err.status === 404)) throw err;
        });
      } finally {
        await Promise.all(['/auth-files', '/quota'].map((path) => qc.refetchQueries({ queryKey: ['mgmt', path] })));
        setBusy(false);
      }
    },
    [qc],
  );
  return { check, busy };
}

/* ----------------------------------------------------------------- MODELS */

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

/** New. List prices by model id, exactly as in /routing/models. */
export function usePricing() {
  return useOptionalQuery<Pricing>('/pricing', { refetchInterval: 30 * MINUTE });
}

/* ------------------------------------------------------------------ USAGE */

/** New. Totals, buckets and breakdowns for a range of days ("2026-12-28"). */
export function useUsageSummary({ from, to, source = 'router', enabled = true }: { from: string; to: string; source?: UsageSource; enabled?: boolean }) {
  const query = new URLSearchParams({ from, to, tz: timeZone(), source });
  return useOptionalQuery<UsageSummary>(`/usage/summary?${query}`, {
    enabled,
    keepPrevious: true,
    // Only a range that includes today still changes.
    refetchInterval: to >= todayKey() ? MINUTE : undefined,
  });
}

/** New. Today's usage through VibeRouter, as the status bar and Overview show it. */
export function useUsageToday() {
  useNow(MINUTE); // moves on to the new day at midnight
  const day = todayKey();
  const q = useUsageSummary({ from: day, to: day });
  // At midnight the previous day must not pass for today.
  return q.isPlaceholderData ? { ...q, data: undefined } : q;
}

/** New. The latest requests, newest first. */
export function useUsageRequests(limit = 50, refetchInterval = 10_000) {
  const q = useOptionalQuery<{ requests: RequestEntry[] | null }>(`/usage/requests?limit=${limit}`, { refetchInterval });
  const requests = useMemo(() => pluckArray<RequestEntry>(q.data, 'requests'), [q.data]);
  return { ...q, requests };
}

/* --------------------------------------------------------------- SETTINGS */

/** New. Recording, retention and check intervals. Write with PATCH, which answers the full object. */
export function useConsoleSettings() {
  return useOptionalQuery<ConsoleSettings>('/console-settings');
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

/* ---------------------------------------------------------------- ADDRESS */

/** The console is open on another device than the one that runs VibeRouter. */
export const isRemote = !['localhost', '127.0.0.1', '::1', '[::1]', ''].includes(location.hostname);

const trimmed = (url: string | undefined) => url?.replace(/\/+$/, '') ?? '';

/** Where tools connect. `endpoints` is the address that works from the device this page is open on. */
export function useClientInfo() {
  const q = useManagementQuery<ClientInfo>('/client-info', { refetchInterval: 30_000 });
  const local = trimmed(q.data?.client_base_url);
  const pub = trimmed(q.data?.public_base_url);
  // Until the answer is here, no address is better than one that may be wrong.
  const root = q.data ? (isRemote ? pub || location.origin : local) : '';
  return {
    ...q,
    endpoints: { anthropic: root, openai: root && `${root}/v1` },
    /** For a tool on the computer that runs VibeRouter. */
    local,
    /** For a tool on another device, or '' when this server has no address of its own. */
    public: pub,
  };
}

/** The address for tools on this device, without a path: "http://localhost:8317". '' until it is known. */
export function useToolBase(): string {
  return useClientInfo().endpoints.anthropic;
}
