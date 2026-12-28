/* ============================================================================
   StackedColumns — amounts over time, one color per provider. Segments keep one
   fixed order (LINE_ORDER) with the first on top, so a color always sits in the
   same place. At most five providers are named; the rest join Other. Failures
   get a lane of red squares under the baseline, because red next to Claude's
   orange cannot be told apart.
     <StackedColumns label="Requests by provider" format={num} data={windows}
                     first="Time" height={132} />
   One tab stop: arrow keys move between columns. "Show as table" swaps it for a
   table with the same numbers. Pass every column, also empty ones: gaps in time
   are part of the picture.
   ========================================================================== */
import { useMemo, useState, type CSSProperties, type KeyboardEvent, type ReactNode } from 'react';
import { num } from '../lib/format';
import { LINE_ORDER, providerMeta, type ProviderLine } from '../lib/providers';
import { useSize } from '../lib/useSize';

export interface ColumnData {
  key: string;
  /** Heads the tooltip and the table row: "Dec 24", "9:40 to 9:50 AM". */
  title: string;
  /** Under the column: "24", "9:40 AM". Labels that would touch are left out. Defaults to the title. */
  tick?: string;
  /** Provider id → amount. Any spelling of the id. */
  values: Record<string, number>;
  failed?: number;
}

interface Props {
  /** What it shows, for screen readers and the table: "Spend per day by provider". */
  label: string;
  data: readonly ColumnData[];
  /** Prints an amount: usd, tokens or num. */
  format: (value: number) => string;
  /** Head of the first table column: "Day". */
  first?: string;
  /** Height of the plot in pixels. */
  height?: number;
  /** Counts have no half steps on the axis. */
  whole?: boolean;
  /** Controls on the right of the legend. */
  actions?: ReactNode;
  /** While other data loads, the last picture stays at 60%. */
  busy?: boolean;
}

const MAX_NAMED = 5;
const MIN_SEGMENT = 3;
const GAP = 2;

/** Which lines get a name, in fixed order, and each column summed into them. */
function fold(data: readonly ColumnData[]) {
  const totals = new Map<ProviderLine, number>();
  const labels = new Map<ProviderLine, Set<string>>();
  const byLine = data.map((d) => {
    const sums = new Map<ProviderLine, number>();
    for (const [id, value] of Object.entries(d.values)) {
      if (!(value > 0)) continue;
      const { line, label } = providerMeta(id);
      sums.set(line, (sums.get(line) ?? 0) + value);
      totals.set(line, (totals.get(line) ?? 0) + value);
      labels.set(line, (labels.get(line) ?? new Set()).add(label));
    }
    return sums;
  });
  const named = new Set<ProviderLine>([...totals.keys()].filter((l) => l !== 'other').sort((a, b) => totals.get(b)! - totals.get(a)!).slice(0, MAX_NAMED));
  const series = LINE_ORDER.filter((l) => named.has(l) || (l === 'other' && totals.size > named.size));
  // Other is a single provider: say which one.
  const only = totals.size - named.size === 1 && totals.has('other') && labels.get('other')?.size === 1 ? [...labels.get('other')!][0] : 'Other';
  return {
    series: series.map((line) => ({ line, label: line === 'other' ? only : providerMeta(line).label })),
    columns: byLine.map((sums) =>
      series.map((line) => (line === 'other' ? [...sums].reduce((n, [l, v]) => (named.has(l) ? n : n + v), 0) : (sums.get(line) ?? 0))),
    ),
  };
}

/** A round step so that three of them reach the top. */
function axisStep(max: number, whole: boolean): number {
  if (max <= 0) return 1;
  const raw = max / 3;
  const unit = 10 ** Math.floor(Math.log10(raw));
  const step = unit * ([1, 1.5, 2, 2.5, 3, 4, 5, 6, 8, 10].find((n) => n * unit >= raw - unit * 1e-9) ?? 10);
  return whole ? Math.max(1, Math.ceil(step)) : step;
}

export default function StackedColumns({ label, data, format, first = 'Time', height = 160, whole, actions, busy }: Props) {
  const { series, columns } = useMemo(() => fold(data), [data]);
  const [table, setTable] = useState(false);
  const [hover, setHover] = useState<number | null>(null);
  const [stop, setStop] = useState(data.length - 1);
  const [plot, { width }] = useSize<HTMLDivElement>();

  const totals = columns.map((c) => c.reduce((a, b) => a + b, 0));
  const step = axisStep(Math.max(0, ...totals), Boolean(whole));
  const top = step * 3;
  const ticks = [1, 2, 3].map((n) => ({ at: (n / 3) * 100, text: format(step * n).replace(/\.00$/, '') }));
  const axisWidth = Math.max(...ticks.map((t) => t.text.length));
  const hasFailures = data.some((d) => (d.failed ?? 0) > 0);
  const tabStop = Math.min(stop, data.length - 1);

  // Every nth label, counted from the last column, so none touch.
  const slot = data.length ? width / data.length : 0;
  const labelWidth = Math.max(...data.map((d) => (d.tick ?? d.title).length), 1) * 7 + 12;
  const every = slot ? Math.max(1, Math.ceil(labelWidth / slot)) : data.length;

  const onKeyDown = (e: KeyboardEvent<HTMLDivElement>) => {
    const to = { ArrowLeft: tabStop - 1, ArrowRight: tabStop + 1, Home: 0, End: data.length - 1 }[e.key];
    if (e.key === 'Escape') setHover(null);
    if (to === undefined || to < 0 || to >= data.length) return;
    e.preventDefault();
    setStop(to);
    e.currentTarget.querySelectorAll<HTMLElement>('.activity-col')[to]?.focus();
  };

  const lines = (i: number) => [
    ...series.map((s, n) => ({ ...s, value: columns[i][n] })).filter((s) => s.value > 0).map((s) => ({ key: s.line as string, color: `var(--p-${s.line})`, label: s.label, text: format(s.value) })),
    ...((data[i].failed ?? 0) > 0 ? [{ key: 'failed', color: 'var(--bad)', label: 'Failed attempts', text: num(data[i].failed) }] : []),
  ];

  return (
    <div className="chart" data-busy={busy || undefined}>
      <div className="chart-bar">
        <ul className="legend" aria-label="Colors">
          {series.map((s) => (
            <li key={s.line}>
              <i style={{ background: `var(--p-${s.line})` }} />
              {s.label}
            </li>
          ))}
          {hasFailures && (
            <li>
              <i className="fail" />
              Failed attempts
            </li>
          )}
        </ul>
        <div className="chart-actions">
          {actions}
          <button type="button" className="btn btn-ghost btn-sm" onClick={() => setTable((t) => !t)}>
            {table ? 'Show as chart' : 'Show as table'}
          </button>
        </div>
      </div>

      {table ? (
        <div className="chart-table" tabIndex={0} role="region" aria-label={label}>
          <table>
            <thead>
              <tr>
                <th scope="col">{first}</th>
                {series.map((s) => (
                  <th scope="col" key={s.line}>
                    {s.label}
                  </th>
                ))}
                {series.length > 1 && <th scope="col">Total</th>}
                {hasFailures && <th scope="col">Failed attempts</th>}
              </tr>
            </thead>
            <tbody>
              {data.map((d, i) => (
                <tr key={d.key}>
                  <th scope="row">{d.title}</th>
                  {columns[i].map((v, n) => (
                    <td key={series[n].line}>{format(v)}</td>
                  ))}
                  {series.length > 1 && <td>{format(totals[i])}</td>}
                  {hasFailures && <td>{num(d.failed ?? 0)}</td>}
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      ) : (
        <div className="columns" style={{ '--h': `${height}px`, '--axis': `${axisWidth}ch` } as CSSProperties}>
          <div className="columns-axis" aria-hidden>
            {ticks.map((t) => (
              <span key={t.at} style={{ bottom: `${t.at}%` }}>
                {t.text}
              </span>
            ))}
          </div>
          <div className="columns-plot" ref={plot} role="group" aria-label={label} onKeyDown={onKeyDown} onMouseLeave={() => setHover(null)}>
            {ticks.map((t) => (
              <i key={t.at} className="grid-line" style={{ bottom: `${t.at}%` }} />
            ))}
            {data.map((d, i) => {
              const parts = series.map((s, n) => ({ ...s, value: columns[i][n] })).filter((p) => p.value > 0);
              const spoken = lines(i).map((l) => `${l.label} ${l.text}`);
              return (
                <div
                  key={d.key}
                  className="activity-col"
                  role="img"
                  tabIndex={i === tabStop ? 0 : -1}
                  aria-label={`${d.title}: ${spoken.length ? [series.length > 1 && `${format(totals[i])} in total`, ...spoken].filter(Boolean).join(', ') : 'nothing'}`}
                  onMouseEnter={() => setHover(i)}
                  onFocus={() => {
                    setStop(i);
                    setHover(i);
                  }}
                  onBlur={() => setHover(null)}
                >
                  {parts.map((p, n) => (
                    <i
                      key={p.line}
                      className="seg-ok"
                      style={{ background: `var(--p-${p.line})`, height: Math.max(MIN_SEGMENT, (p.value / top) * height - (n < parts.length - 1 ? GAP : 0)) }}
                    />
                  ))}
                </div>
              );
            })}
            {hover !== null && data[hover] && (
              <div
                className="chart-tip"
                aria-hidden
                style={{ left: `${((hover + 0.5) / data.length) * 100}%`, transform: `translateX(-${Math.round(((hover + 0.5) / data.length) * 100)}%)` }}
              >
                <b>{data[hover].title}</b>
                {lines(hover).map((l) => (
                  <div key={l.key}>
                    <i style={{ background: l.color }} />
                    <span>{l.label}</span>
                    <span>{l.text}</span>
                  </div>
                ))}
                {totals[hover] > 0 && lines(hover).filter((l) => l.key !== 'failed').length > 1 && (
                  <div className="sum">
                    <span>Total</span>
                    <span>{format(totals[hover])}</span>
                  </div>
                )}
                {lines(hover).length === 0 && <div>Nothing</div>}
              </div>
            )}
          </div>
          {hasFailures && (
            <div className="fail-lane" aria-hidden>
              {data.map((d) => (
                <span key={d.key}>{(d.failed ?? 0) > 0 && <i />}</span>
              ))}
            </div>
          )}
          <div className="columns-ticks" aria-hidden>
            {data.map((d, i) => {
              const seen = (data.length - 1 - i) % every === 0;
              const edge = slot < labelWidth ? (i === data.length - 1 ? 'end' : i * slot < labelWidth / 2 ? 'start' : '') : '';
              return <span key={d.key}>{seen && width > 0 && <b className={edge}>{d.tick ?? d.title}</b>}</span>;
            })}
          </div>
        </div>
      )}
    </div>
  );
}
