/* ============================================================================
   useAccountActions — every change the console makes to accounts: on and off
   (one, all of a provider, or the provider itself; shown at once, with Undo),
   a name, a renewed sign-in, and removing after a confirmation.
   Endpoints: PATCH /auth-files/status · PATCH /auth-files/fields
              POST /auth-files/refresh · DELETE /auth-files · PATCH /providers/status
   ========================================================================== */
import { useQueryClient } from '@tanstack/react-query';
import apiClient from './apiClient';
import type { AuthFile, ProviderEntry } from './types';
import { failed } from './errors';
import { plural } from './format';
import { accountName } from './privacy';
import { providerMeta } from './providers';
import { useAuthFiles } from './useConsoleData';
import { useBusy } from './useBusy';
import { useOptimisticWrite } from './useOptimisticWrite';
import { useToast } from '../context/ToastContext';
import { useConfirm } from '../context/ConfirmContext';

type FilesResponse = { files: AuthFile[] | null };
type ProvidersResponse = { providers: ProviderEntry[] | null } | null;

const keyOf = (f: AuthFile) => providerMeta(f.provider || f.type || f.name).key;
export const NAME_LIMIT = 60;

export function useAccountActions() {
  const qc = useQueryClient();
  const { toast } = useToast();
  const confirm = useConfirm();
  const { busy, run } = useBusy();
  const { files } = useAuthFiles();
  const writeFiles = useOptimisticWrite<FilesResponse>('/auth-files');
  const writeProviders = useOptimisticWrite<ProvidersResponse>('/providers');

  const patchFile = (name: string, change: (f: AuthFile) => Partial<AuthFile>) => (d: FilesResponse) => ({
    ...d,
    files: (d.files ?? []).map((f) => (f.name === name ? { ...f, ...change(f) } : f)),
  });
  /** What depends on which accounts are on. */
  const refreshRest = (...paths: string[]) => ['/routing/models', '/quota', '/providers', ...paths].forEach((path) => void qc.invalidateQueries({ queryKey: ['mgmt', path] }));

  /** PatchAuthFileStatus reads both fields from the JSON body; a name in the query string alone is rejected with 400. */
  const send = (file: AuthFile, disabled: boolean) =>
    run(file.name, () =>
      writeFiles(
        patchFile(file.name, (f) => ({ disabled, status: disabled ? 'disabled' : f.status === 'disabled' ? 'active' : f.status })),
        patchFile(file.name, () => ({ disabled: file.disabled, status: file.status })),
        () => apiClient.patch('/auth-files/status', { name: file.name, disabled }),
      ),
    );

  const setDisabled = async (file: AuthFile, disabled: boolean, undoable = true): Promise<void> => {
    const name = accountName(file);
    const last = disabled && !files.some((f) => f.name !== file.name && keyOf(f) === keyOf(file) && !f.disabled);
    try {
      await send(file, disabled);
      if (undoable) {
        toast(`${name} turned ${disabled ? 'off' : 'on'}.${last ? ` No ${providerMeta(file.provider || file.type).label} account is left on.` : ''}`, 'ok', {
          action: { label: 'Undo', run: () => void setDisabled({ ...file, disabled }, !disabled, false) },
        });
      }
    } catch (err) {
      toast(failed(`Couldn't turn ${disabled ? 'off' : 'on'} ${name}`, err), 'bad');
    } finally {
      refreshRest();
    }
  };

  /** Turns every account of a provider on or off. Undo changes back only those that this changed. */
  const setAll = async (label: string, list: readonly AuthFile[], disabled: boolean, undoable = true): Promise<void> => {
    const changing = list.filter((f) => f.disabled !== disabled);
    const results = await Promise.allSettled(changing.map((f) => send(f, disabled)));
    refreshRest();
    const done = changing.filter((_, i) => results[i].status === 'fulfilled');
    const problem = results.find((r): r is PromiseRejectedResult => r.status === 'rejected');
    if (problem) toast(failed(`Couldn't turn ${disabled ? 'off' : 'on'} ${plural(changing.length - done.length, `${label} account`)}`, problem.reason), 'bad');
    if (done.length && undoable) {
      toast(`${plural(done.length, `${label} account`)} turned ${disabled ? 'off' : 'on'}`, 'ok', {
        action: { label: 'Undo', run: () => void setAll(label, done.map((f) => ({ ...f, disabled })), !disabled, false) },
      });
    }
  };

  /** The provider as a whole; its accounts keep their own switches. `ids` are the ids the backend uses. */
  const setProviderDisabled = async (label: string, ids: readonly string[], disabled: boolean, undoable = true): Promise<void> => {
    const patch = (value: boolean) => (d: ProvidersResponse) => d && { ...d, providers: (d.providers ?? []).map((p) => (ids.includes(p.id) ? { ...p, disabled: value } : p)) };
    try {
      await run(`provider:${label}`, () =>
        writeProviders(patch(disabled), patch(!disabled), async () => {
          for (const provider of ids) await apiClient.patch('/providers/status', { provider, disabled });
        }),
      );
      if (undoable) {
        toast(`${label} turned ${disabled ? 'off' : 'on'}`, 'ok', { action: { label: 'Undo', run: () => void setProviderDisabled(label, ids, !disabled, false) } });
      }
    } catch (err) {
      toast(failed(`Couldn't turn ${disabled ? 'off' : 'on'} ${label}`, err), 'bad');
    } finally {
      refreshRest('/auth-files', '/openai-compatibility');
    }
  };

  /** Empty goes back to the default name. Answers whether it was saved. */
  const rename = async (file: AuthFile, next: string): Promise<boolean> => {
    const nickname = next.trim().slice(0, NAME_LIMIT);
    if (nickname === (file.nickname ?? '')) return true;
    try {
      await run(file.name, () =>
        writeFiles(
          patchFile(file.name, () => ({ nickname: nickname || undefined })),
          patchFile(file.name, () => ({ nickname: file.nickname })),
          () => apiClient.patch('/auth-files/fields', { name: file.name, nickname }),
        ),
      );
      return true;
    } catch (err) {
      toast(failed("Couldn't save the name", err), 'bad');
      return false;
    }
  };

  const renew = async (file: AuthFile): Promise<void> => {
    try {
      await run(file.name, () => apiClient.post('/auth-files/refresh', { name: file.name }));
      toast(`Sign-in of ${accountName(file)} renewed`, 'ok');
      refreshRest('/auth-files');
    } catch (err) {
      toast(failed(`Couldn't renew the sign-in of ${accountName(file)}`, err), 'bad');
    }
  };

  /** Answers whether it was removed. */
  const remove = async (file: AuthFile): Promise<boolean> => {
    const ok = await confirm({
      title: `Remove ${accountName(file)}?`,
      body: 'This deletes the saved sign-in from disk. To use the account again, sign in with Add account.',
      confirmLabel: 'Remove account',
      danger: true,
    });
    if (!ok) return false;
    try {
      await run(file.name, async () => {
        await apiClient.del(`/auth-files?name=${encodeURIComponent(file.name)}`);
        await qc.invalidateQueries({ queryKey: ['mgmt', '/auth-files'] });
      });
      toast('Account removed', 'ok');
      refreshRest();
      return true;
    } catch (err) {
      toast(failed("Couldn't remove the account", err), 'bad');
      return false;
    }
  };

  return { busy, setDisabled, setAll, setProviderDisabled, rename, renew, remove };
}

export type AccountActions = ReturnType<typeof useAccountActions>;
