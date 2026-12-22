/* ============================================================================
   AccountsTab — OAuth credentials under ~/.cli-proxy-api, grouped by provider.
   Filter by state (all / active / needs attention / disabled) or search. Each
   account can be switched on or off in place (optimistic, with Undo), have its
   path copied, or be removed after an explicit confirmation. A broken account
   says what is wrong in plain words and offers to sign in again.
   Endpoints: GET /auth-files · PATCH /auth-files/status · DELETE /auth-files
   ========================================================================== */
import { useEffect, useMemo, useState } from 'react';
import { useSearchParams } from 'react-router-dom';
import { useQueryClient } from '@tanstack/react-query';
import apiClient from '../lib/apiClient';
import type { AuthFile } from '../lib/types';
import { plural, timeAgo } from '../lib/format';
import { providerMeta, signInFor, type SignInProvider } from '../lib/providers';
import { failed } from '../lib/errors';
import { matchesWords } from '../lib/search';
import { accountProblem, accountState, STATE_LABEL, STATE_TONE, type AccountState } from '../lib/health';
import { useAuthFiles } from '../lib/useConsoleData';
import { hasFailed } from '../lib/useManagementQuery';
import { useBusy } from '../lib/useBusy';
import { useOptimisticWrite } from '../lib/useOptimisticWrite';
import Icon from '../lib/icons';
import PageHeader from '../components/PageHeader';
import EmptyState from '../components/EmptyState';
import LoadingBlock from '../components/LoadingBlock';
import QueryError, { StaleNotice } from '../components/QueryError';
import ProviderLogo from '../components/ProviderLogo';
import Sparkline from '../components/Sparkline';
import Switch from '../components/Switch';
import CopyButton from '../components/CopyButton';
import { useToast } from '../context/ToastContext';
import { useConfirm } from '../context/ConfirmContext';
import AddAccountPanel from '../components/AddAccountPanel';

type Filter = 'all' | AccountState;
const FILTERS: { id: Filter; label: string }[] = [
  { id: 'all', label: 'All' },
  { id: 'active', label: 'Active' },
  { id: 'issue', label: 'Needs attention' },
  { id: 'disabled', label: 'Disabled' },
];
type FilesResponse = { files: AuthFile[] | null };

export default function AccountsTab() {
  const qc = useQueryClient();
  const { toast } = useToast();
  const confirm = useConfirm();
  const q = useAuthFiles();
  const [params, setParams] = useSearchParams();
  const { busy, run } = useBusy();
  const write = useOptimisticWrite<FilesResponse>('/auth-files');
  const [adding, setAdding] = useState<{ provider?: SignInProvider } | null>(null);

  // Deep link from the setup checklist: /accounts?add=1
  useEffect(() => {
    if (!params.get('add')) return;
    setAdding({});
    const next = new URLSearchParams(params);
    next.delete('add');
    setParams(next, { replace: true });
  }, [params, setParams]);

  const search = params.get('q') ?? '';
  const filter = (params.get('state') as Filter) || 'all';
  const setParam = (key: string, value: string) => {
    const next = new URLSearchParams(params);
    if (value && value !== 'all') next.set(key, value);
    else next.delete(key);
    setParams(next, { replace: true });
  };

  const files = q.files;
  const counts = useMemo(() => {
    const c: Record<Filter, number> = { all: files.length, active: 0, issue: 0, disabled: 0 };
    files.forEach((f) => c[accountState(f)]++);
    return c;
  }, [files]);

  const groups = useMemo(() => {
    const matching = files.filter(
      (f) => (filter === 'all' || accountState(f) === filter) && matchesWords(search, f.label, f.name, providerMeta(f.provider || f.type).label),
    );
    const map = new Map<string, AuthFile[]>();
    for (const f of matching) {
      const key = providerMeta(f.provider || f.type || f.name).label;
      map.set(key, [...(map.get(key) ?? []), f]);
    }
    return [...map.entries()].sort((a, b) => a[0].localeCompare(b[0]));
  }, [files, search, filter]);

  const setDisabled = async (file: AuthFile, disabled: boolean, undoable = true) => {
    const name = file.label || file.name;
    const patch = (value: boolean) => (d: FilesResponse) => ({
      ...d,
      files: (d.files ?? []).map((f) => (f.name === file.name ? { ...f, disabled: value } : f)),
    });
    try {
      await run(file.name, () =>
        // PatchAuthFileStatus reads both fields from the JSON body; a name in the
        // query string alone is rejected with 400.
        write(patch(disabled), patch(!disabled), () => apiClient.patch('/auth-files/status', { name: file.name, disabled })),
      );
      if (undoable) {
        toast(`${name} turned ${disabled ? 'off' : 'on'}`, 'ok', {
          action: { label: 'Undo', run: () => void setDisabled({ ...file, disabled }, !disabled, false) },
        });
      }
    } catch (err) {
      toast(failed(`Couldn't turn ${disabled ? 'off' : 'on'} ${name}`, err), 'bad');
    } finally {
      void qc.invalidateQueries({ queryKey: ['mgmt', '/routing/models'] });
    }
  };

  const remove = async (file: AuthFile) => {
    const ok = await confirm({
      title: `Remove ${file.label || file.name}?`,
      body: 'This deletes the saved sign-in from disk. To use the account again, sign in with Add account.',
      confirmLabel: 'Remove account',
      danger: true,
    });
    if (!ok) return;
    try {
      await run(file.name, async () => {
        await apiClient.del(`/auth-files?name=${encodeURIComponent(file.name)}`);
        await qc.invalidateQueries({ queryKey: ['mgmt', '/auth-files'] });
      });
      toast('Account removed', 'ok');
      void qc.invalidateQueries({ queryKey: ['mgmt', '/routing/models'] });
    } catch (err) {
      toast(failed("Couldn't remove the account", err), 'bad');
    }
  };

  return (
    <section className="view" aria-labelledby="page-title">
      <PageHeader
        title="Accounts"
        sub="The accounts VibeRouter picks from. Turn one off to stop using it without signing out."
        actions={
          <>
            <button className="btn btn-primary" onClick={() => setAdding({})}>
              <Icon.Plus />
              Add account
            </button>
            <button className="btn btn-glass" onClick={() => void q.refetch()} disabled={q.isFetching}>
              <Icon.Refresh />
              Refresh
            </button>
          </>
        }
      />

      {adding && <AddAccountPanel request={adding} onClose={() => setAdding(null)} />}

      <div className="glass panel">
        <StaleNotice what="accounts" query={q} />
        <div className="toolbar">
          <label className="search">
            <Icon.Search />
            <input
              className="inp"
              placeholder="Search accounts"
              value={search}
              onChange={(e) => setParam('q', e.target.value)}
              aria-label="Search accounts"
            />
          </label>
          <div className="chips" role="group" aria-label="Filter by state">
            {FILTERS.map((f) => (
              <button
                key={f.id}
                className="chip"
                aria-pressed={filter === f.id}
                onClick={() => setParam('state', f.id)}
                disabled={f.id !== 'all' && counts[f.id] === 0 && filter !== f.id}
              >
                {f.label}
                <span className="n">{counts[f.id]}</span>
              </button>
            ))}
          </div>
        </div>

        {q.isLoading ? (
          <LoadingBlock rows={5} />
        ) : hasFailed(q) ? (
          <QueryError what="accounts" query={q} />
        ) : files.length === 0 ? (
          <EmptyState
            Glyph={Icon.Users}
            title="No accounts yet"
            action={
              <button className="btn btn-primary" onClick={() => setAdding({})}>
                <Icon.Plus />
                Add account
              </button>
            }
          >
            Sign in to a provider you pay for. The account appears here as soon as the sign-in finishes.
          </EmptyState>
        ) : groups.length === 0 ? (
          <EmptyState
            Glyph={Icon.Search}
            title="No matching accounts"
            action={
              <button className="btn btn-glass btn-sm" onClick={() => setParams({}, { replace: true })}>
                Clear filters
              </button>
            }
          >
            Nothing matches {search ? `“${search}”` : 'this filter'}.
          </EmptyState>
        ) : (
          groups.map(([label, list]) => (
            <div className="pgroup" key={label}>
              <div className="pgroup-head">
                <ProviderLogo provider={list[0].provider || list[0].type} size={26} />
                <span className="pgroup-name">{label}</span>
                <span className="pgroup-count">{plural(list.length, 'account')}</span>
              </div>
              <div className="list">
                {list.map((file) => {
                  const state = accountState(file);
                  const name = file.label || file.name;
                  const problem = state === 'issue' ? accountProblem(file) : null;
                  const signIn = problem?.signIn ? signInFor(file.provider || file.type) : undefined;
                  return (
                    <div className={`list-row ${state === 'disabled' ? 'dim' : ''}`} key={file.name}>
                      <div className="row-main">
                        <ProviderLogo provider={file.provider || file.type} />
                        <div className="row-info">
                          <div className="row-title">
                            <span title={name}>{name}</span>
                          </div>
                          {problem ? (
                            <div className="row-note">
                              {problem.text}
                              {problem.signIn && !signIn && ' Do this in the VibeRouter app, under Settings.'}
                            </div>
                          ) : (
                            <div className="row-meta mono" title={file.name}>
                              {file.name}
                            </div>
                          )}
                        </div>
                      </div>
                      <div className="row-aside">
                        {signIn && (
                          <button className="btn btn-glass btn-sm" onClick={() => setAdding({ provider: signIn })} aria-label={`Sign in again to ${name}`}>
                            Sign in again
                          </button>
                        )}
                        <Sparkline values={file.recent_requests} />
                        <span className={`pill ${STATE_TONE[state]}`}>
                          <span className={`dot ${STATE_TONE[state] === 'mut' ? '' : STATE_TONE[state]}`} aria-hidden />
                          {STATE_LABEL[state]}
                        </span>
                        <span className="small tnum" style={{ minWidth: 56, textAlign: 'right' }} title="Last updated">
                          {timeAgo(file.updated_at || file.modtime)}
                        </span>
                        <div className="row-actions">
                          <Switch
                            checked={!file.disabled}
                            onChange={(on) => void setDisabled(file, !on)}
                            label={`Use ${name}`}
                            busy={busy.has(file.name)}
                          />
                          <CopyButton value={file.path || file.name} label="Copy file path" toastText="Path copied" />
                          <button
                            className="icon-btn danger"
                            aria-label={`Remove ${name}`}
                            title="Remove account"
                            disabled={busy.has(file.name)}
                            onClick={() => void remove(file)}
                          >
                            <Icon.Trash />
                          </button>
                        </div>
                      </div>
                    </div>
                  );
                })}
              </div>
            </div>
          ))
        )}
      </div>
    </section>
  );
}
