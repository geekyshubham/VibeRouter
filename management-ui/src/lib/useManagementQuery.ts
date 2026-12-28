/* ============================================================================
   useManagementQuery — thin wrapper over React Query that fetches through
   apiClient and keeps OnlineContext in step: any answer means the proxy is
   running, no answer means it is not.
   When a refresh fails, `data` keeps the last good answer and `isError` is
   true. Pages show their error state only when there is no data (hasFailed) and
   mark old data with <StaleNotice/>.
   useOptionalQuery — the same for an endpoint an older backend may not have.
   A 404 is then an answer, not an error: `data` is null, and polling stops.
   Polling also stops while the tab is hidden (React Query's default).
   ========================================================================== */
import { useCallback } from 'react';
import { keepPreviousData, useQuery, type UseQueryResult } from '@tanstack/react-query';
import apiClient, { ApiError, NetworkError } from './apiClient';
import { useOnline } from '../context/OnlineContext';

export function useManagementFetch() {
  const { setOffline, setOnline } = useOnline();
  return useCallback(
    async <T>(path: string): Promise<T> => {
      try {
        const data = await apiClient.get<T>(path);
        setOnline();
        return data;
      } catch (err) {
        if (err instanceof NetworkError) setOffline();
        else setOnline();
        throw err;
      }
    },
    [setOffline, setOnline],
  );
}

export function useManagementQuery<T>(path: string, options?: { enabled?: boolean; refetchInterval?: number }): UseQueryResult<T> {
  const fetchPath = useManagementFetch();
  return useQuery<T>({
    queryKey: ['mgmt', path],
    enabled: options?.enabled ?? true,
    refetchInterval: options?.refetchInterval,
    queryFn: () => fetchPath<T>(path),
  });
}

interface OptionalQuery<T> {
  enabled?: boolean;
  /** Milliseconds, or worked out from the last answer. */
  refetchInterval?: number | ((data: T | undefined) => number | false);
  /** Keep showing the last answer while another path of the same hook loads (isPlaceholderData is then true). */
  keepPrevious?: boolean;
}

/** `data` is null when this backend does not have the endpoint. Leave that part of the page out. */
export function useOptionalQuery<T>(path: string, options: OptionalQuery<T> = {}): UseQueryResult<T | null> {
  const fetchPath = useManagementFetch();
  const { refetchInterval: every } = options;
  return useQuery<T | null>({
    queryKey: ['mgmt', path],
    enabled: options.enabled ?? true,
    placeholderData: options.keepPrevious ? keepPreviousData : undefined,
    refetchInterval: (query) => {
      const data = query.state.data;
      if (data === null || every === undefined) return false;
      return typeof every === 'function' ? every(data) : every;
    },
    queryFn: async () => {
      try {
        return await fetchPath<T>(path);
      } catch (err) {
        if (err instanceof ApiError && err.status === 404) return null;
        throw err;
      }
    },
  });
}

/** Failed and nothing to show. */
export const hasFailed = (q: { isError: boolean; data: unknown }) => q.isError && q.data === undefined;
