/* ============================================================================
   DataTable — a real table: sortable heads, a head that stays in view, 44px
   rows, numbers on the right. Under 640px every row becomes two lines: the
   `main` cell and the `figure`, then the rest as a caption.
     <Panel title="Where it went" flush>
       <DataTable label="Usage by model" rows={rows} rowKey={(r) => r.model}
                  columns={[
                    { id: 'model', head: 'Model', phone: 'main', cell: (r) => <ModelName … /> },
                    { id: 'requests', head: 'Requests', align: 'right', value: (r) => r.requests, cell: (r) => num(r.requests) },
                    { id: 'spend', head: 'Spend', align: 'right', phone: 'figure', value: (r) => r.cost_usd, cell: (r) => usd(r.cost_usd) },
                  ]}
                  defaultSort={{ id: 'spend', desc: true }} limit={10} />
     </Panel>
   Put it in a flush Panel, so its lines reach both edges.
   ========================================================================== */
import { Fragment, useMemo, useState, type ReactNode } from 'react';
import { num } from '../lib/format';
import { useMediaQuery } from '../lib/useMediaQuery';
import Icon from '../lib/icons';

export interface Column<T> {
  id: string;
  head: string;
  cell: (row: T) => ReactNode;
  /** What to sort by. Without it the column cannot be sorted. null goes last either way. */
  value?: (row: T) => number | string | null | undefined;
  /** Numbers go right. Left when left out. */
  align?: 'left' | 'right';
  /** A CSS width, for the columns that must not stretch. */
  width?: string;
  /** Where it goes under 640px. 'caption' when left out; the caption reads "label value" when `phoneLabel` is set. */
  phone?: 'main' | 'figure' | 'caption' | 'hide';
  phoneLabel?: string;
  /** Hides the head from view, for a column of buttons. It is still read aloud. */
  quietHead?: boolean;
}

export interface Sort {
  id: string;
  desc: boolean;
}

interface Props<T> {
  /** Names the table for screen readers. */
  label: string;
  columns: readonly Column<T>[];
  rows: readonly T[];
  rowKey: (row: T) => string | number;
  /** Rows keep the given order when left out. */
  defaultSort?: Sort;
  /** Shows this many, then a button. */
  limit?: number;
  /** How many more the button shows: "Show 100 more". All of them when left out: "Show all 34". */
  step?: number;
  rowClass?: (row: T) => string | undefined;
  /** Opens a row. Returns what stands under it, or null for a row that does not open. */
  detail?: (row: T) => ReactNode;
  /** While other data loads, the last rows stay at 60%. */
  busy?: boolean;
}

function compare(a: number | string | null | undefined, b: number | string | null | undefined, desc: boolean): number {
  if (a == null || b == null) return Number(a == null) - Number(b == null);
  const order = typeof a === 'string' || typeof b === 'string' ? String(a).localeCompare(String(b), 'en', { numeric: true }) : a - b;
  return desc ? -order : order;
}

export default function DataTable<T>({ label, columns, rows, rowKey, defaultSort, limit, step, rowClass, detail, busy }: Props<T>) {
  const phone = useMediaQuery('(max-width: 640px)');
  const [sort, setSort] = useState<Sort | undefined>(defaultSort);
  const [extra, setExtra] = useState(0);
  const [open, setOpen] = useState<ReadonlySet<string | number>>(new Set());

  const sorted = useMemo(() => {
    const value = columns.find((c) => c.id === sort?.id)?.value;
    return value && sort ? [...rows].sort((a, b) => compare(value(a), value(b), sort.desc)) : rows;
    // eslint-disable-next-line react-hooks/exhaustive-deps -- columns are written inline; the sort column decides
  }, [rows, sort]);
  const shown = limit === undefined ? sorted : sorted.slice(0, limit + extra);
  const rest = sorted.length - shown.length;

  const toggle = (key: string | number) =>
    setOpen((now) => {
      const next = new Set(now);
      if (!next.delete(key)) next.add(key);
      return next;
    });
  const opener = (key: string | number) => (
    <button type="button" className="icon-btn dt-open" aria-label={open.has(key) ? 'Hide details' : 'Show details'} aria-expanded={open.has(key)} onClick={() => toggle(key)}>
      <Icon.ChevronRight />
    </button>
  );

  const more = limit !== undefined && (rest > 0 || extra > 0) && (
    <div className="dt-more">
      <button type="button" className="btn btn-ghost btn-sm" onClick={() => setExtra(rest > 0 ? extra + Math.min(step ?? rest, rest) : 0)}>
        {rest === 0 ? 'Show fewer' : step && rest > step ? `Show ${num(step)} more` : step ? `Show ${num(rest)} more` : `Show all ${num(sorted.length)}`}
      </button>
    </div>
  );

  if (phone) {
    const main = columns.find((c) => c.phone === 'main') ?? columns[0];
    const figure = columns.find((c) => c.phone === 'figure');
    const caption = columns.filter((c) => c !== main && c !== figure && c.phone !== 'hide');
    return (
      <div className="dt" data-busy={busy || undefined}>
        <ul className="dt-list" aria-label={label}>
          {shown.map((row) => {
            const key = rowKey(row);
            const under = detail?.(row);
            return (
              <li key={key} className={rowClass?.(row)}>
                <div className="dt-line">
                  <div className="dt-main">{main.cell(row)}</div>
                  {figure && <div className="dt-figure">{figure.cell(row)}</div>}
                  {under != null && opener(key)}
                </div>
                <div className="dt-caption">
                  {caption.map((c) => {
                    const cell = c.cell(row);
                    return cell == null || cell === '' ? null : (
                      <span key={c.id}>
                        {c.phoneLabel && `${c.phoneLabel} `}
                        {cell}
                      </span>
                    );
                  })}
                </div>
                {under != null && open.has(key) && <div className="dt-detail">{under}</div>}
              </li>
            );
          })}
        </ul>
        {more}
      </div>
    );
  }

  return (
    <div className="dt" data-busy={busy || undefined}>
      <table aria-label={label}>
        <thead>
          <tr>
            {columns.map((c) => {
              const active = sort?.id === c.id;
              return (
                <th key={c.id} scope="col" className={c.align === 'right' ? 'num' : undefined} style={{ width: c.width }} aria-sort={active ? (sort.desc ? 'descending' : 'ascending') : undefined}>
                  {c.value ? (
                    <button
                      type="button"
                      // Numbers are asked for from the top, names from A.
                      onClick={() => setSort({ id: c.id, desc: active ? !sort.desc : c.align === 'right' })}
                    >
                      {c.head}
                      {active ? sort.desc ? <Icon.ChevronDown /> : <Icon.ChevronUp /> : <Icon.Sort className="dt-idle" />}
                    </button>
                  ) : (
                    <span className={c.quietHead ? 'sr-only' : undefined}>{c.head}</span>
                  )}
                </th>
              );
            })}
            {detail && (
              <th scope="col" className="dt-open-col">
                <span className="sr-only">Details</span>
              </th>
            )}
          </tr>
        </thead>
        <tbody>
          {shown.map((row) => {
            const key = rowKey(row);
            const under = detail?.(row);
            return (
              <Fragment key={key}>
                <tr className={rowClass?.(row)}>
                  {columns.map((c) => (
                    <td key={c.id} className={c.align === 'right' ? 'num' : undefined}>
                      {c.cell(row)}
                    </td>
                  ))}
                  {detail && <td className="dt-open-col">{under != null && opener(key)}</td>}
                </tr>
                {under != null && open.has(key) && (
                  <tr className="dt-detail-row">
                    <td colSpan={columns.length + 1}>
                      <div className="dt-detail">{under}</div>
                    </td>
                  </tr>
                )}
              </Fragment>
            );
          })}
        </tbody>
      </table>
      {more}
    </div>
  );
}
