/* ============================================================================
   useModelActions — everything that changes models: on or off, and the fallback
   chain. Used by the page and by the model sheet. Changes show at once and are
   taken back when the write fails; only what is being saved locks. A write
   names the models it changes, so an old list never overwrites the rest.
   ========================================================================== */
import { useCallback, useMemo } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import apiClient, { asArray, pluckArray } from '../../lib/apiClient';
import { failed } from '../../lib/errors';
import { plural } from '../../lib/format';
import type { ModelCatalogEntry, ModelRoutingResponse } from '../../lib/types';
import { useBusy } from '../../lib/useBusy';
import { useOptimisticWrite } from '../../lib/useOptimisticWrite';
import { useConfirm } from '../../context/ConfirmContext';
import { useToast } from '../../context/ToastContext';

const PATH = '/routing/models';
/** Busy markers. The chain's order is one value and is saved as one. */
export const CHAIN = '#chain';
export const FAILOVER = '#failover';
export const SHOWN = '#shown';
const UNDO_MS = 10_000;

const setDisabled = (ids: ReadonlySet<string>, disabled: boolean) => (d: ModelRoutingResponse) => ({
  ...d,
  models: asArray<ModelCatalogEntry>(d.models).map((m) => (ids.has(m.id) ? { ...m, disabled } : m)),
});
const setChain = (chain: string[]) => (d: ModelRoutingResponse) => ({ ...d, 'model-priority': chain });

export function useModelActions() {
  const qc = useQueryClient();
  const { toast } = useToast();
  const confirm = useConfirm();
  const { busy, run } = useBusy();
  const write = useOptimisticWrite<ModelRoutingResponse>(PATH);

  const currentChain = useCallback(() => pluckArray<string>(qc.getQueryData<ModelRoutingResponse>(['mgmt', PATH]), 'model-priority'), [qc]);

  const saveChain = useCallback(
    async (next: string[], done?: string, undo?: () => void) => {
      const before = currentChain();
      try {
        await run(CHAIN, () => write(setChain(next), setChain(before), () => apiClient.put('/routing/model-priority', { value: next })));
        if (done) toast(done, 'ok', undo && { action: { label: 'Undo', run: undo }, duration: UNDO_MS });
      } catch (err) {
        toast(failed("Couldn't save the fallback chain", err), 'bad');
      }
    },
    [currentChain, run, write, toast],
  );

  const addToChain = useCallback(
    (id: string) => {
      const now = currentChain();
      if (!now.includes(id)) void saveChain([...now, id], `${id} added to the fallback chain`);
    },
    [currentChain, saveChain],
  );

  const removeFromChain = useCallback(
    (id: string) => {
      const now = currentChain();
      const index = now.indexOf(id);
      const putBack = () => {
        const later = currentChain();
        if (!later.includes(id)) void saveChain([...later.slice(0, index), id, ...later.slice(index)]);
      };
      void saveChain(now.filter((m) => m !== id), `${id} removed from the fallback chain`, putBack);
    },
    [currentChain, saveChain],
  );

  /** Swaps a step with its neighbor. Returns where it went, or -1 when it cannot move. */
  const move = useCallback(
    (id: string, delta: -1 | 1): number => {
      const next = [...currentChain()];
      const from = next.indexOf(id);
      const to = from + delta;
      if (from < 0 || to < 0 || to >= next.length) return -1;
      [next[from], next[to]] = [next[to], next[from]];
      void saveChain(next);
      return to;
    },
    [currentChain, saveChain],
  );

  const toggle = useCallback(
    async (id: string, on: boolean) => {
      const ids = new Set([id]);
      try {
        await run(id, () => write(setDisabled(ids, !on), setDisabled(ids, on), () => apiClient.patch('/routing/disabled-models', { model: id, disabled: !on })));
      } catch (err) {
        toast(failed(`Couldn't turn ${on ? 'on' : 'off'} ${id}`, err), 'bad');
        return;
      }
      // A step that is off keeps its place, but losing a fallback is worth saying.
      if (!on && currentChain().includes(id)) {
        toast(`${id} is off. The fallback chain skips it.`, 'ok', { duration: UNDO_MS, action: { label: 'Undo', run: () => void toggle(id, true) } });
      }
    },
    [currentChain, run, write, toast],
  );

  /** Turns several models on or off in one write. False when the owner says no. */
  const toggleMany = useCallback(
    async (ids: string[], on: boolean): Promise<boolean> => {
      if (ids.length === 0) return false;
      const sure =
        on ||
        (await confirm({
          title: `Turn off ${plural(ids.length, 'model')}?`,
          body: 'They leave the model list of every connected tool, and requests for them are refused.',
          confirmLabel: `Turn off ${ids.length}`,
          danger: true,
        }));
      if (!sure) return false;
      const set = new Set(ids);
      try {
        await run(SHOWN, () => write(setDisabled(set, !on), setDisabled(set, on), () => apiClient.patch('/routing/disabled-models', { models: ids, disabled: !on })));
        toast(`${plural(ids.length, 'model')} turned ${on ? 'on' : 'off'}`, 'ok');
      } catch (err) {
        toast(failed(`Couldn't turn ${on ? 'on' : 'off'} ${plural(ids.length, 'model')}`, err), 'bad');
      }
      return true;
    },
    [confirm, run, write, toast],
  );

  const setFailover = useCallback(
    async (on: boolean) => {
      const set = (v: boolean) => (d: ModelRoutingResponse) => ({ ...d, 'model-failover': v });
      try {
        await run(FAILOVER, () => write(set(on), set(!on), () => apiClient.patch('/routing/model-failover', { value: on })));
      } catch (err) {
        toast(failed("Couldn't change the fallback chain", err), 'bad');
      }
    },
    [run, write, toast],
  );

  return useMemo(() => ({ busy, addToChain, removeFromChain, move, toggle, toggleMany, setFailover }), [busy, addToChain, removeFromChain, move, toggle, toggleMany, setFailover]);
}
export type ModelActions = ReturnType<typeof useModelActions>;
