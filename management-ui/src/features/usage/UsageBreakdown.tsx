/* UsageBreakdown — where it went: by provider, model or account, most spent
   first. A model without a list price says so and is named under the table;
   its tokens are never counted as $0. */
import { useMemo, type ReactNode } from 'react';
import { Link } from 'react-router-dom';
import { num, tokens, usd } from '../../lib/format';
import { accountPath, accountsPath, modelPath } from '../../lib/links';
import { priceSource, rate } from '../../lib/models';
import { privateText } from '../../lib/privacy';
import { providerColor, providerMeta } from '../../lib/providers';
import { percent } from '../../lib/quota';
import type { UsageAccountRow, UsageFigures, UsageModelRow, UsageProviderRow, UsageSummary } from '../../lib/types';
import { creditsText, shortDay } from '../../lib/usage';
import { useAccounts, usePricing, useRouting } from '../../lib/useConsoleData';
import { useMediaQuery } from '../../lib/useMediaQuery';
import DataTable, { type Column } from '../../components/DataTable';
import Panel from '../../components/Panel';
import ProviderTile from '../../components/ProviderTile';
import Segmented from '../../components/Segmented';

export type GroupBy = 'provider' | 'model' | 'account';
const GROUPS = [
  { id: 'provider', label: 'Provider' },
  { id: 'model', label: 'Model' },
  { id: 'account', label: 'Account' },
] as const;

interface Row extends UsageFigures {
  key: string;
  provider: string;
  name: string;
  to?: string;
  removed?: boolean;
  /** Only for models. */
  price?: UsageModelRow['price'];
}

/** Nothing in the row could be priced. */
const unpriced = (r: Row) => r.cost_usd === 0 && (r.unpriced_tokens > 0 || (r.price === null && r.credits === 0));

/** Credits and estimates have no split, so they stand in the first token column. */
function inputText(r: Row): string {
  const parts = [r.tokens.total > 0 && tokens(r.tokens.input), r.credits > 0 && creditsText(r.credits), r.tokens.total === 0 && r.estimated_tokens > 0 && `${tokens(r.estimated_tokens)} estimated`].filter(Boolean);
  return parts.join(' + ') || '0';
}
const split = (r: Row, value: number) => (r.tokens.total === 0 && (r.credits > 0 || r.estimated_tokens > 0) ? '' : tokens(value));

/** "a", "a and b", "a, b and 3 more" */
function names(list: string[]): ReactNode {
  const shown = list.length > 4 ? list.slice(0, 3) : list;
  const rest = list.length - shown.length;
  return shown.map((id, i) => (
    <span key={id}>
      {i > 0 && (i === shown.length - 1 && !rest ? ' and ' : ', ')}
      <span className="mono">{id}</span>
      {i === shown.length - 1 && rest > 0 && ` and ${rest} more`}
    </span>
  ));
}

export default function UsageBreakdown({ data, by, onBy, busy }: { data: UsageSummary; by: GroupBy; onBy: (by: GroupBy) => void; busy: boolean }) {
  const { accounts } = useAccounts();
  const catalog = useRouting().data?.models;
  const pricing = usePricing().data;
  // Between the phone layout and a wide table, the columns that are also on the Models page go first.
  const wide = useMediaQuery('(min-width: 1180px)');
  const device = data.source === 'device';
  const group = device && by === 'account' ? 'model' : by;

  const rows = useMemo<Row[]>(() => {
    if (group === 'provider') {
      const known = new Set(accounts.map((a) => a.provider.key));
      return data.providers.map((r: UsageProviderRow) => {
        const { key, label } = providerMeta(r.provider);
        return { ...r, key: r.provider, name: key === 'unknown' ? r.label : label, to: known.has(key) ? accountsPath({ provider: key }) : undefined };
      });
    }
    if (group === 'account') {
      const saved = new Map(accounts.map((a) => [a.file.name, a.name]));
      return data.accounts.map((r: UsageAccountRow) => ({
        ...r,
        key: `${r.provider} ${r.account} ${r.label}`,
        name: saved.get(r.account) ?? (privateText(r.label || r.account) || `${providerMeta(r.provider).label}, account not known`),
        to: saved.has(r.account) ? accountPath(r.account) : undefined,
        removed: !r.present,
      }));
    }
    const served = new Set((catalog ?? []).map((m) => m.id));
    return data.models.map((r) => ({ ...r, key: `${r.provider} ${r.model}`, name: r.model, to: served.has(r.model) ? modelPath(r.model) : undefined }));
  }, [data, group, accounts, catalog]);

  const total = data.totals.cost_usd;
  const share = (r: Row) => (total > 0 && r.cost_usd > 0 ? (r.cost_usd / total) * 100 : null);
  const head = GROUPS.find((g) => g.id === group)!.label;

  const columns: Column<Row>[] = [
    {
      id: 'name',
      head,
      phone: 'main',
      value: (r) => r.name,
      cell: (r) => {
        const text = <span className={group === 'model' ? 'mono' : 'cell-strong'}>{r.name}</span>;
        return (
          <span className="cell-name usage-name">
            <ProviderTile provider={r.provider} size={20} />
            {r.to ? (
              <Link to={r.to} title={r.name}>
                {text}
              </Link>
            ) : (
              <span title={r.name}>{text}</span>
            )}
            {r.removed && <span className="muted usage-removed">removed</span>}
          </span>
        );
      },
    },
    { id: 'requests', head: 'Requests', align: 'right', phoneLabel: 'Requests', value: (r) => r.requests, cell: (r) => num(r.requests) },
    { id: 'input', head: 'New input', align: 'right', phoneLabel: 'New input', value: (r) => r.tokens.input, cell: inputText },
    ...(wide && !device ? [{ id: 'write', head: 'To cache', align: 'right', phone: 'hide', value: (r) => r.tokens.cache_write, cell: (r) => split(r, r.tokens.cache_write) } satisfies Column<Row>] : []),
    { id: 'cache', head: 'From cache', align: 'right', phoneLabel: 'From cache', value: (r) => r.tokens.cache_read, cell: (r) => split(r, r.tokens.cache_read) },
    { id: 'output', head: 'Output', align: 'right', phoneLabel: 'Output', value: (r) => r.tokens.output, cell: (r) => split(r, r.tokens.output) },
    ...(group === 'model' && wide
      ? [
          {
            id: 'price',
            head: 'List price in / out per 1M',
            align: 'right',
            phone: 'hide',
            cell: (r) => <span className={r.price ? undefined : 'muted'}>{r.price ? `${rate(r.price.input)} / ${rate(r.price.output)}` : r.credits > 0 ? 'Paid in credits' : 'No list price'}</span>,
          } satisfies Column<Row>,
        ]
      : []),
    ...(group !== 'model' && wide && total > 0
      ? [
          {
            id: 'share',
            head: 'Share of spend',
            align: 'right',
            phone: 'hide',
            cell: (r) => {
              const part = share(r);
              return part === null ? (
                ''
              ) : (
                <span className="share">
                  <span className="share-track" aria-hidden>
                    <i style={{ width: `${Math.max(2, part)}%`, background: providerColor(r.provider) }} />
                  </span>
                  <span>{percent(part)}</span>
                </span>
              );
            },
          } satisfies Column<Row>,
        ]
      : []),
    {
      id: 'spend',
      head: 'Spend',
      align: 'right',
      phone: 'figure',
      value: (r) => (unpriced(r) ? null : r.cost_usd),
      cell: (r) => (unpriced(r) ? <span className="muted">No price</span> : <span className="cell-strong">{usd(r.cost_usd)}</span>),
    },
  ];

  const nameless = data.models.filter((m) => m.unpriced_tokens > 0);
  const ids = [...new Set(nameless.map((m) => m.model))];
  const lost = data.totals.unpriced_tokens;
  const first = data.sources.find((s) => s.id === data.source)?.first_day;

  return (
    <Panel
      id="where-title"
      title="Where it went"
      className="where-panel"
      flush
      actions={<Segmented label="Group by" value={group} options={device ? GROUPS.slice(0, 2) : GROUPS} onChange={onBy} />}
    >
      <DataTable key={group} label={`Usage by ${group}`} columns={columns} rows={rows} rowKey={(r) => r.key} defaultSort={{ id: 'spend', desc: true }} limit={10} busy={busy} />
      <ul className="usage-notes">
        {lost > 0 && (
          <li>
            {ids.length > 0 ? names(ids) : 'Some models'} {ids.length === 1 ? 'has' : 'have'} no list price, so {ids.length === 1 ? 'its' : 'their'} {tokens(lost)} tokens are not in the total.
          </li>
        )}
        {data.notes.map((note) => (
          <li key={note}>{note}</li>
        ))}
        {first && first > data.from && <li>Recording started {shortDay(first)}, so earlier days are not included.</li>}
        {pricing && (
          <li>
            {priceSource(pricing)}. <Link to="/settings#limits-title">Change in Settings</Link>
          </li>
        )}
        {device && <li>Hours, accounts and failed attempts are not recorded for this source.</li>}
      </ul>
    </Panel>
  );
}

