/* Attention — what needs a person, with the one thing to do about each. An
   account at a limit is normal and shown on the route map; it is listed only when
   the provider has no other account left. */
import { useState, type ReactNode } from 'react';
import { Link } from 'react-router-dom';
import { useQueryClient } from '@tanstack/react-query';
import Panel from '../../components/Panel';
import ProviderTile from '../../components/ProviderTile';
import { useToast } from '../../context/ToastContext';
import apiClient from '../../lib/apiClient';
import { failed } from '../../lib/errors';
import { until } from '../../lib/format';
import { atTime, retryAt } from '../../lib/health';
import Icon from '../../lib/icons';
import { accountPath, accountsPath } from '../../lib/links';
import { useProviderStatus, useUsageToday, type Account } from '../../lib/useConsoleData';
import { useNow } from '../../lib/useNow';
import { isTroubled, serviceText } from '../accounts/ServiceState';
import { accountReason, isCredit, limitName, signInAgainPath } from '../accounts/words';

interface Row {
  id: string;
  tone: 'bad' | 'warn';
  provider?: string;
  text: ReactNode;
  action: ReactNode;
}
const MOST = 4;

/** The providers whose accounts that are on are all at a limit or paused, so none can answer. */
function waitingProviders(accounts: Account[]): Account[][] {
  const groups = new Map<string, Account[]>();
  for (const a of accounts) if (a.state !== 'off') groups.set(a.provider.key, [...(groups.get(a.provider.key) ?? []), a]);
  return [...groups.values()].filter((list) => list.every((a) => a.state === 'limited' || a.state === 'paused'));
}

export default function Attention({ accounts }: { accounts: Account[] }) {
  const now = useNow();
  const qc = useQueryClient();
  const { toast } = useToast();
  const { services } = useProviderStatus();
  const usage = useUsageToday();
  const [all, setAll] = useState(false);

  const button = (to: string, text: string, label: string) => (
    <Link className="btn btn-glass btn-sm" to={to} aria-label={label}>
      {text}
    </Link>
  );
  const record = async () => {
    try {
      await apiClient.patch('/console-settings', { usage_recording: true });
      toast('Usage is recorded from now on', 'ok');
      void qc.invalidateQueries({ queryKey: ['mgmt'] });
    } catch (err) {
      toast(failed("Couldn't turn on recording", err), 'bad');
    }
  };

  const rows: Row[] = [];
  for (const a of accounts.filter((x) => x.state === 'sign_in')) {
    const path = signInAgainPath(a);
    rows.push({
      id: a.file.name,
      tone: 'bad',
      provider: a.provider.key,
      text: (
        <>
          <b>{a.name}</b> needs you to sign in again
        </>
      ),
      action: path ? button(path, 'Sign in again', `Sign in again to ${a.name}`) : button(accountPath(a.file.name), 'Details', `Details of ${a.name}`),
    });
  }
  for (const s of services.filter(isTroubled)) {
    rows.push({
      id: `service ${s.id}`,
      tone: s.level === 'critical' ? 'bad' : 'warn',
      provider: s.covers[0],
      text: (
        <>
          <b>{s.name}</b> {s.summary && s.method !== 'probe' ? `reports: ${s.summary}` : serviceText(s).replace(/^Service /, '')}
        </>
      ),
      action: s.page_url && (
        <a className="btn btn-glass btn-sm" href={s.page_url} target="_blank" rel="noopener noreferrer" aria-label={`Status page of ${s.name}`}>
          Status page
        </a>
      ),
    });
  }
  for (const a of accounts.filter((x) => x.state === 'failing')) {
    rows.push({
      id: a.file.name,
      tone: 'bad',
      provider: a.provider.key,
      text: (
        <>
          <b>{a.isKey ? `${a.provider.label}, ${a.name}` : a.name}</b> is not working. {accountReason(a, now)?.text}
        </>
      ),
      action: button(accountPath(a.file.name), 'Details', `Details of ${a.name}`),
    });
  }
  for (const list of waitingProviders(accounts)) {
    const [a] = list;
    const { label } = a.provider;
    const [one, every] = a.isKey ? ['key', `Every ${label} key`] : ['account', `Every ${label} account`];
    const paused = list.filter((x) => x.state === 'paused');
    const soonest = (times: (number | null)[]) => times.filter((t): t is number => t !== null && t > now).sort((x, y) => x - y)[0];
    const retry = soonest(paused.map((x) => retryAt(x.file)));
    // Only a limit that is used up has a reset to name.
    const next = soonest(list.map((x) => (x.usedUp?.resets_at ? new Date(x.usedUp.resets_at).getTime() : null)));
    const reset = next ? ` It resets ${until(next, now)}.` : '';
    const again = retry ? atTime(retry, now) : 'by itself';
    const details = list.length === 1 ? button(accountPath(a.file.name), 'Details', `Details of ${a.name}`) : button(accountsPath({ provider: a.provider.key }), 'Details', `${label} ${one}s`);
    if (paused.length) {
      const limited = list.length - paused.length;
      rows.push({
        id: `limit ${a.provider.key}`,
        tone: 'warn',
        provider: a.provider.key,
        text:
          list.length === 1 ? (
            <>
              <b>{a.name}</b> is paused. {label} refused the last request (429). VibeRouter tries this account again {again}.
            </>
          ) : limited ? (
            <>
              <b>No {label} account is ready.</b> {limited} {limited === 1 ? 'is' : 'are'} at a limit, and {label} refused the last request of {paused.length} (429). VibeRouter tries again {again}.
            </>
          ) : (
            <>
              <b>{label}</b> refused the last request of every account (429). VibeRouter tries again {again}.
            </>
          ),
        action: details,
      });
      continue;
    }
    rows.push({
      id: `limit ${a.provider.key}`,
      tone: 'warn',
      provider: a.provider.key,
      text:
        list.length === 1 ? (
          <>
            <b>{a.isKey ? `${label}, ${a.name}` : a.name}</b> {a.usedUp && isCredit(a.usedUp) ? 'used all its credits' : `reached its ${a.usedUp ? limitName(a.usedUp) : 'limit'}`}.{reset}
            {!a.isKey && ` No other ${label} account is on.`}
          </>
        ) : (
          <>
            <b>{every}</b> is at a limit.{next && ` The first one resets ${until(next, now)}.`}
          </>
        ),
      action: details,
    });
  }
  if (usage.data && !usage.data.recording) {
    rows.push({
      id: 'recording',
      tone: 'warn',
      text: 'Usage is not being recorded',
      action: (
        <button className="btn btn-glass btn-sm" onClick={() => void record()} aria-label="Turn on usage recording">
          Turn on
        </button>
      ),
    });
  }
  if (rows.length === 0) return null;

  const hidden = rows.length - MOST;
  return (
    <Panel flush label="Needs attention" className="attention">
      <ul>
        {(all ? rows : rows.slice(0, MOST)).map((r) => (
          <li key={r.id}>
            <Icon.Alert className={`tone-${r.tone}`} />
            {r.provider ? <ProviderTile provider={r.provider} /> : <span />}
            <p>{r.text}</p>
            {r.action}
          </li>
        ))}
      </ul>
      {hidden > 0 && (
        <button className="btn btn-ghost btn-sm" onClick={() => setAll((v) => !v)}>
          {all ? 'Show fewer' : `Show ${hidden} more`}
        </button>
      )}
    </Panel>
  );
}
