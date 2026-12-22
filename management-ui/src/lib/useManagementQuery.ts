/* ============================================================================
   useManagementQuery — thin wrapper over React Query that fetches through
   apiClient and keeps OnlineContext in step: any answer means the proxy is
   running, no answer means it is not.
   When a refresh fails, `data` keeps the last good answer and `isError` is
   true. Pages show their error state only when there is no data (hasFailed) and
   mark old data with <StaleNotice/>.
   ========================================================================== */
import { useCallback } from 'react';
import { useQuery, type UseQueryResult } from '@tanstack/react-query';
import apiClient, { NetworkError } from './apiClient';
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

/** Failed and nothing to show. */
export const hasFailed = (q: { isError: boolean; data: unknown }) => q.isError && q.data === undefined;
