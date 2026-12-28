/* ============================================================================
   useModelActions — turns models on or off. Used by the page and by the model
   sheet. Changes show at once and are taken back when the write fails; only
   what is being saved locks. A write names the models it changes, so an old
   list never overwrites the rest.
   ========================================================================== */
import { useCallback, useMemo } from 'react';
import apiClient, { asArray } from '../../lib/apiClient';
import { failed } from '../../lib/errors';
import { plural } from '../../lib/format';
import type { ModelCatalogEntry, ModelRoutingResponse } from '../../lib/types';
import { useBusy } from '../../lib/useBusy';
import { useOptimisticWrite } from '../../lib/useOptimisticWrite';
import { useConfirm } from '../../context/ConfirmContext';
import { useToast } from '../../context/ToastContext';

const PATH = '/routing/models';
/** Busy marker of a change to several models. */
export const SHOWN = '#shown';

const setDisabled = (ids: ReadonlySet<string>, disabled: boolean) => (d: ModelRoutingResponse) => ({
  ...d,
  models: asArray<ModelCatalogEntry>(d.models).map((m) => (ids.has(m.id) ? { ...m, disabled } : m)),
});
export function useModelActions() {
  const { toast } = useToast();
  const confirm = useConfirm();
  const { busy, run } = useBusy();
  const write = useOptimisticWrite<ModelRoutingResponse>(PATH);

  const toggle = useCallback(
    async (id: string, on: boolean) => {
      const ids = new Set([id]);
      try {
        await run(id, () => write(setDisabled(ids, !on), setDisabled(ids, on), () => apiClient.patch('/routing/disabled-models', { model: id, disabled: !on })));
      } catch (err) {
        toast(failed(`Couldn't turn ${on ? 'on' : 'off'} ${id}`, err), 'bad');
      }
    },
    [run, write, toast],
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

  return useMemo(() => ({ busy, toggle, toggleMany }), [busy, toggle, toggleMany]);
}
export type ModelActions = ReturnType<typeof useModelActions>;
