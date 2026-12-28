/* ============================================================================
   StatusBar — the menu bar app's own bar, on every page: whether it runs and
   where tools connect, the account closest to a limit, today's spend, and how
   old the limits are, with a button that checks them now. A part that is not
   known, or that this backend does not have, is left out.
   The hooks below are shared with the phone's top bar.
   ========================================================================== */
import { useMemo } from 'react';
import { Link } from 'react-router-dom';
import { useOnline } from '../../context/OnlineContext';
import { useToast } from '../../context/ToastContext';
import { failed } from '../../lib/errors';
import { absolute, ago, tokens, until, usd } from '../../lib/format';
import { accountPath } from '../../lib/links';
import { hasReset, toneOf, usedText } from '../../lib/quota';
import { nextToRunOut, useAccounts, useCheckLimits, useClientInfo, useUsageToday } from '../../lib/useConsoleData';
import { useNow } from '../../lib/useNow';
import Icon from '../../lib/icons';
import CopyButton from '../CopyButton';

/** Whether the proxy runs and tools can reach it, in two or three words. */
export function useRunState(): { ok: boolean; text: string } {
  const { online } = useOnline();
  const client = useClientInfo();
  if (!online) return { ok: false, text: 'Not answering' };
  if (client.data?.client_port_ok === false) return { ok: false, text: 'Tools cannot connect' };
  return { ok: true, text: 'Running' };
}

export function RunState() {
  const { ok, text } = useRunState();
  return (
    <span className="run-state" role="status">
      <i className={`lamp ${ok ? '' : 'bad'}`} aria-hidden />
      {text}
    </span>
  );
}

/** Today's spend, or tokens when nothing has a price. null while unknown. */
export function useTodayText(): { figure: string; rest: string } | null {
  const { data } = useUsageToday();
  if (!data) return null;
  const { cost_usd: cost, tokens: t, credits } = data.totals;
  const used = `${tokens(t.total)} tokens`;
  if (cost > 0) return { figure: usd(cost), rest: used };
  if (t.total > 0 || credits > 0) return { figure: used, rest: '' };
  return { figure: usd(0), rest: '' };
}

function Closest() {
  const now = useNow();
  const { all } = useAccounts();
  const next = useMemo(() => nextToRunOut(all, now), [all, now]);
  if (!next) return null;
  const w = next.headline;
  return (
    <Link className="sbar-closest" to={accountPath(next.file.name)}>
      <span className="sbar-lead">Closest to a limit: </span>
      <strong>
        {next.provider.label}, {next.name}
      </strong>
      {hasReset(w, now) ? (
        <span> reset since the last check</span>
      ) : (
        <span>
          {' '}
          <span className={`tone-${toneOf(w.used_percent ?? 0)}`}>{usedText(w)}</span>
          {w.resets_at && `, resets ${until(w.resets_at, now)}`}
        </span>
      )}
    </Link>
  );
}

function Freshness() {
  const now = useNow();
  const { toast } = useToast();
  const { quota } = useAccounts();
  const { check, busy } = useCheckLimits();
  const accounts = quota.data?.accounts ?? [];
  const times = (list: typeof accounts) => list.flatMap((a) => (a.checked_at ? [new Date(a.checked_at).getTime()] : []));
  const old = times(accounts.filter((a) => a.state === 'stale'));
  const all = times(accounts);
  const checking = busy || Boolean(quota.data?.checking);
  const text = checking ? 'Checking limits' : old.length ? `Some limits are from ${ago(Math.min(...old), now)}` : all.length ? `Limits checked ${ago(Math.max(...all), now)}` : '';

  return (
    <div className="sbar-fresh">
      {text && (
        <span className={!checking && old.length ? 'tone-warn' : ''} title={absolute(old.length ? Math.min(...old) : all.length ? Math.max(...all) : undefined)}>
          {text}
        </span>
      )}
      <button
        className={`icon-btn ${checking ? 'is-busy' : ''}`}
        aria-label="Update now"
        data-tip="Update now"
        aria-disabled={busy || undefined}
        onClick={() => !busy && check().catch((err) => toast(failed("Couldn't check the limits", err), 'bad'))}
      >
        <Icon.Refresh />
      </button>
    </div>
  );
}

export default function StatusBar() {
  const { endpoints } = useClientInfo();
  const today = useTodayText();
  return (
    <div className="sbar" role="region" aria-label="Status">
      <RunState />
      {endpoints.anthropic && (
        <span className="sbar-address">
          <span className="mono">{endpoints.anthropic.replace(/^https?:\/\//, '')}</span>
          <CopyButton value={endpoints.anthropic} label="Copy the address for tools" toastText="Address copied" />
        </span>
      )}
      <Closest />
      <span className="grow" />
      {today && (
        <Link className="sbar-today" to="/usage">
          Today <strong>{today.figure}</strong>
          {today.rest && ` · ${today.rest}`}
        </Link>
      )}
      <Freshness />
    </div>
  );
}
