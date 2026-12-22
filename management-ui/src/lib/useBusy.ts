/* useBusy — which rows have a write in flight, so only those lock. */
import { useCallback, useState } from 'react';

export function useBusy() {
  const [ids, setIds] = useState<ReadonlySet<string>>(() => new Set());
  const run = useCallback(async <T>(id: string, work: () => Promise<T>): Promise<T> => {
    setIds((s) => new Set(s).add(id));
    try {
      return await work();
    } finally {
      setIds((s) => {
        const next = new Set(s);
        next.delete(id);
        return next;
      });
    }
  }, []);
  return { busy: ids, run };
}
