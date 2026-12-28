/* order — which provider and account stands where. The order is worked out when
   the page opens and when a filter, the sort or the set of accounts changes. New
   numbers never move a row: a switch must not slip away under the pointer. */
import { useRef } from 'react';
import type { AccountState } from '../../lib/health';
import type { ProviderMeta } from '../../lib/providers';
import { hasReset } from '../../lib/quota';
import type { Account } from '../../lib/useConsoleData';

export type Sort = 'urgent' | 'name';

export interface Group {
  provider: ProviderMeta;
  /** All accounts of the provider, also those the filter hides. */
  all: Account[];
  shown: Account[];
}

const FIRST: Record<AccountState, number> = { sign_in: 0, failing: 1, paused: 1.5, limited: 2, ready: 2, off: 4 };

/** Sign-ins to renew, then what fails, then by how much is used, then without numbers, then off. */
function urgency(a: Account): number {
  const used = a.headline && !hasReset(a.headline, Date.now()) ? a.headline.used_percent : a.headline ? 0 : null;
  const step = FIRST[a.state];
  if (step !== 2) return step * 1000;
  return used == null ? 3000 : 2000 + (100 - used);
}

function rank(accounts: readonly Account[], sort: Sort): Map<string, number> {
  const byName = (a: Account, b: Account) => a.name.localeCompare(b.name, 'en', { numeric: true, sensitivity: 'base' });
  const sorted = [...accounts].sort((a, b) => (sort === 'urgent' ? urgency(a) - urgency(b) : a.provider.label.localeCompare(b.provider.label)) || byName(a, b));
  return new Map(sorted.map((a, i) => [a.file.name, i]));
}

export function useGroups(accounts: readonly Account[], matches: (a: Account) => boolean, { sort, filter, limitsKnown }: { sort: Sort; filter: string; limitsKnown: boolean }): Group[] {
  const key = [sort, filter, limitsKnown, ...accounts.map((a) => a.file.name).sort()].join('\n');
  const order = useRef({ key: '', at: new Map<string, number>() });
  if (order.current.key !== key) order.current = { key, at: rank(accounts, sort) };
  const { at } = order.current;

  const groups = new Map<string, Group>();
  for (const a of [...accounts].sort((x, y) => at.get(x.file.name)! - at.get(y.file.name)!)) {
    const group = groups.get(a.provider.key) ?? { provider: a.provider, all: [], shown: [] };
    group.all.push(a);
    if (matches(a)) group.shown.push(a);
    groups.set(a.provider.key, group);
  }
  // A group stands where its first shown account does.
  return [...groups.values()].filter((g) => g.shown.length).sort((a, b) => at.get(a.shown[0].file.name)! - at.get(b.shown[0].file.name)!);
}
