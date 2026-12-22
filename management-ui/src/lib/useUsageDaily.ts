/* ============================================================================
   useUsageDaily — one day's usage report. useUsageRange — every recorded day in
   a range, one request per day. Both key on the path, so a day is fetched once
   however many views show it.

   Each response also carries the recorded-day bounds (earliestDay, latestDay,
   availableDays), so the pickers need no separate index request.
   ========================================================================== */
import { useQueries, type UseQueryResult } from '@tanstack/react-query';
import { useManagementFetch, useManagementQuery } from './useManagementQuery';
import { asArray } from './apiClient';
import { todayKey } from './format';
import type { UsageDailyResponse } from './types';

// encodeURIComponent so a malformed day can never smuggle extra query params
// into the request; the server validates the format regardless.
const dayPath = (day: string) => `/usage-daily?date=${encodeURIComponent(day)}`;

export function useUsageDaily(day: string): UseQueryResult<UsageDailyResponse> {
  return useManagementQuery<UsageDailyResponse>(dayPath(day), { enabled: Boolean(day), refetchInterval: 30_000 });
}

export function useUsageRange(from: string, to: string, enabled: boolean) {
  const fetchPath = useManagementFetch();
  const today = todayKey();
  const index = useUsageDaily(today);
  const wanted = enabled ? asArray<string>(index.data?.availableDays).filter((d) => d >= from && d <= to) : [];
  const results = useQueries({
    queries: wanted.map((day) => ({
      queryKey: ['mgmt', dayPath(day)],
      queryFn: () => fetchPath<UsageDailyResponse>(dayPath(day)),
      // Past days hardly change; only today needs to stay fresh.
      staleTime: day === today ? 15_000 : 5 * 60_000,
    })),
  });
  return {
    index,
    days: results.flatMap((r) => (r.data ? [r.data] : [])),
    loading: index.isLoading || results.some((r) => r.isLoading),
    missing: results.filter((r) => r.isError && !r.data),
    retry: () => results.forEach((r) => r.isError && void r.refetch()),
  };
}
