/* ============================================================================
   useOptimisticWrite — show a change at once, send it, and take back only that
   change if the write fails. Writes to other rows can run at the same time, so
   the cache is refreshed after the last one ends, not after each.
   ========================================================================== */
import { useCallback, useRef } from 'react';
import { useQueryClient } from '@tanstack/react-query';

export function useOptimisticWrite<T>(path: string) {
  const qc = useQueryClient();
  const running = useRef(0);
  return useCallback(
    async (apply: (data: T) => T, revert: (data: T) => T, send: () => Promise<unknown>) => {
      const queryKey = ['mgmt', path];
      const patch = (fn: (data: T) => T) => qc.setQueryData<T>(queryKey, (d) => (d === undefined ? d : fn(d)));
      running.current++;
      try {
        await qc.cancelQueries({ queryKey });
        patch(apply);
        try {
          await send();
        } catch (err) {
          patch(revert);
          throw err;
        }
      } finally {
        if (--running.current === 0) void qc.invalidateQueries({ queryKey });
      }
    },
    [qc, path],
  );
}
