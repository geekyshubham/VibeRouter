/* condition — the one sentence at the top of Overview, and the line under it.
   The first that applies wins (console spec 4.2). */
import { moment, num, until } from '../../lib/format';
import { retryAt, type AccountState } from '../../lib/health';
import { allWindows } from '../../lib/quota';
import type { Account } from '../../lib/useConsoleData';
import { isCredit, limitName } from '../accounts/words';

interface Input {
  online: boolean;
  /** False when nothing answers at the address for tools. */
  portOk: boolean;
  address: string;
  loaded: boolean;
  failed: boolean;
  accounts: Account[];
  /** API keys of other providers, which work without an account. */
  keys: number;
  counts: Record<AccountState, number>;
  now: number;
}

const who = (a: Account) => `${a.provider.label}, ${a.name}`;
const time = (iso: string | null | undefined) => (iso ? new Date(iso).getTime() : NaN);

/** The account that comes back first after a limit, or after the provider's own pause. */
function firstBack(accounts: Account[], now: number): { account: Account; at: number } | undefined {
  return accounts
    .filter((a) => a.state === 'limited' || a.state === 'failing' || a.state === 'paused')
    // Only a limit that is known to be used up has a reset to wait for.
    .map((account) => ({ account, at: account.usedUp ? time(account.usedUp.resets_at) : (retryAt(account.file) ?? NaN) }))
    .filter((x) => x.at > now)
    .sort((a, b) => a.at - b.at)[0];
}

/** The account that reaches a limit first at its current pace. */
function firstOut(accounts: Account[], now: number) {
  return accounts
    .filter((a) => a.state === 'ready')
    .flatMap((account) => allWindows(account.quota).filter(({ window: w }) => !w.optional && time(w.runs_out_at) > now).map(({ window }) => ({ account, window })))
    .sort((a, b) => time(a.window.runs_out_at) - time(b.window.runs_out_at))[0];
}

export function condition({ online, portOk, address, loaded, failed, accounts, keys, counts, now }: Input): { title: string; sub?: string } {
  if (!online) return { title: 'VibeRouter is not answering', sub: 'Start it, and this page continues by itself.' };
  if (!portOk) return { title: 'Tools cannot connect', sub: `Nothing answers at ${address}. Restart VibeRouter. If this stays, another program uses that port.` };
  if (failed) return { title: 'The accounts could not be read' };
  if (!loaded) return { title: 'Looking at your accounts' };
  if (accounts.length === 0 && keys > 0) return { title: 'Only API keys are in use', sub: 'Sign in with a plan you already pay for to use it through the same address.' };
  if (accounts.length === 0) return { title: 'Add your first account', sub: 'Sign in with a plan you already pay for. Your tools then use it through one address.' };

  const on = accounts.length - counts.off;
  // With others ready, a short pause is not worth a sentence here.
  const back = firstBack(counts.ready ? accounts.filter((a) => a.usedUp) : accounts, now);
  if (counts.ready === 0) {
    if (on === 0) return { title: 'No account is ready', sub: 'Every account is off. Turn one on to use it.' };
    return { title: 'No account is ready', sub: back && `${who(back.account)} ${back.account.usedUp ? 'comes back' : 'is tried again'} ${until(back.at, now)}.` };
  }
  const out = firstOut(accounts, now);
  const sub = out
    ? isCredit(out.window)
      ? `${who(out.account)} runs out of credits about ${moment(out.window.runs_out_at, now)} at this pace.`
      : `${who(out.account)} reaches its ${limitName(out.window)} about ${moment(out.window.runs_out_at, now)} at this pace.`
    : back?.account.usedUp && `${who(back.account)} is at a limit and comes back ${until(back.at, now)}.`;
  if (counts.ready === on) return { title: on === 1 ? 'Your account is ready' : `All ${num(on)} accounts are ready`, sub };
  return { title: `${num(counts.ready)} of ${num(on)} accounts ${counts.ready === 1 ? 'is' : 'are'} ready`, sub };
}
