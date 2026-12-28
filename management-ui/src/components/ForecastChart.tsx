/* ============================================================================
   ForecastChart — how much of a provider's limits is left: measured as a solid
   line, projected as dashes, "Now" between them, and an amber dot where it runs
   out. Takes a pool of GET /quota/forecast.
     <ForecastChart provider="claude" label="Claude, weekly limits" pool={p.long} />
   ========================================================================== */
import { useMemo, useState, type KeyboardEvent } from 'react';
import { absolute, moment } from '../lib/format';
import { providerColor } from '../lib/providers';
import { percent } from '../lib/quota';
import { useNow } from '../lib/useNow';
import { useSize } from '../lib/useSize';
import type { ForecastPool } from '../lib/types';

interface Props {
  provider: string;
  label: string;
  pool: ForecastPool;
  height?: number;
  busy?: boolean;
}

const PAD = { left: 40, right: 12, top: 20, bottom: 24 };
const DAY = 24 * 3600_000;

export default function ForecastChart({ provider, label, pool, height = 180, busy }: Props) {
  const now = useNow();
  const [box, { width }] = useSize<HTMLDivElement>();
  const [table, setTable] = useState(false);
  const [at, setAt] = useState<number | null>(null);

  const points = useMemo(() => {
    const read = (list: ForecastPool['history'], projected: boolean) =>
      (list ?? []).map(([time, left]) => ({ t: new Date(time).getTime(), left: Math.max(0, Math.min(100, left)), projected })).filter((p) => !Number.isNaN(p.t));
    return [...read(pool.history, false), ...read(pool.projection, true)].sort((a, b) => a.t - b.t || Number(a.projected) - Number(b.projected));
  }, [pool]);
  if (points.length < 2) return null;

  const [start, end] = [points[0].t, points[points.length - 1].t];
  const span = end - start || 1;
  const inner = Math.max(0, width - PAD.left - PAD.right);
  const x = (t: number) => PAD.left + ((t - start) / span) * inner;
  const y = (left: number) => PAD.top + (1 - left / 100) * (height - PAD.top - PAD.bottom);
  const path = (projected: boolean) =>
    points
      .filter((p) => p.projected === projected)
      .map((p, i) => `${i ? 'L' : 'M'}${x(p.t).toFixed(1)} ${y(p.left).toFixed(1)}`)
      .join('');
  const nowIn = now >= start && now <= end;
  const empty = pool.empty_at ? new Date(pool.empty_at).getTime() : NaN;
  const emptyIn = empty >= start && empty <= end;

  // The label of the dot: to its right when there is room, else to the left and above the falling line.
  const labelRight = x(empty) <= width - 130;
  const run = Math.max(1, x(empty) - x(Math.max(now, start)));
  const emptyY = labelRight ? y(0) - 10 : y(Math.min(100, (pool.left_percent * Math.min(120, run)) / run)) - 8;

  // One label per day at local midnight, fewer when they would touch.
  const days: number[] = [];
  for (let d = new Date(start).setHours(24, 0, 0, 0); d < end; d = new Date(d).setHours(24, 0, 0, 0)) days.push(d);
  const every = Math.max(1, Math.ceil(56 / ((DAY / span) * (inner || 1))));

  const nearest = (clientX: number, left: number) => {
    const t = start + ((clientX - left - PAD.left) / (inner || 1)) * span;
    return points.reduce((best, p, i) => (Math.abs(p.t - t) < Math.abs(points[best].t - t) ? i : best), 0);
  };
  const onKeyDown = (e: KeyboardEvent) => {
    const to = { ArrowLeft: (at ?? points.length) - 1, ArrowRight: (at ?? -1) + 1, Home: 0, End: points.length - 1 }[e.key];
    if (e.key === 'Escape') setAt(null);
    if (to === undefined) return;
    e.preventDefault();
    setAt(Math.max(0, Math.min(points.length - 1, to)));
  };
  const picked = at === null ? null : points[at];
  const say = (p: (typeof points)[number]) => `${moment(p.t, now)}: ${percent(p.left)} left${p.projected ? ', projected' : ''}`;
  const color = providerColor(provider);

  return (
    <div className="chart" data-busy={busy || undefined}>
      <div className="chart-bar">
        <ul className="legend" aria-label="Lines">
          <li>
            <svg width="16" height="10" aria-hidden>
              <path d="M0 5H16" stroke={color} strokeWidth="2" />
            </svg>
            Measured
          </li>
          <li>
            <svg width="18" height="10" aria-hidden>
              <path d="M0 5H18" stroke={color} strokeWidth="2" strokeDasharray="4 3" />
            </svg>
            At this pace
          </li>
        </ul>
        <div className="chart-actions">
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
                <th scope="col">Time</th>
                <th scope="col">Left</th>
                <th scope="col">Reading</th>
              </tr>
            </thead>
            <tbody>
              {points.map((p, i) => (
                <tr key={i}>
                  <th scope="row">{absolute(p.t)}</th>
                  <td>{percent(p.left)}</td>
                  <td>{p.projected ? 'Projected' : 'Measured'}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      ) : (
        <div
          ref={box}
          className="forecast"
          style={{ height }}
          role="slider"
          tabIndex={0}
          aria-label={label}
          aria-valuemin={0}
          aria-valuemax={points.length - 1}
          aria-valuenow={at ?? points.length - 1}
          aria-valuetext={picked ? say(picked) : `${percent(pool.left_percent)} left now${pool.empty_at ? `, runs out about ${moment(pool.empty_at, now)}` : ''}`}
          onKeyDown={onKeyDown}
          onBlur={() => setAt(null)}
          onPointerMove={(e) => setAt(nearest(e.clientX, e.currentTarget.getBoundingClientRect().left))}
          onPointerLeave={() => setAt(null)}
        >
          {width > 0 && (
            <svg width={width} height={height} aria-hidden>
              {[0, 50, 100].map((v) => (
                <g key={v}>
                  <path d={`M${PAD.left} ${y(v)}H${width - PAD.right}`} stroke={v ? 'var(--line)' : 'var(--line-strong)'} />
                  <text x={PAD.left - 8} y={y(v) + 4} textAnchor="end">
                    {v}%
                  </text>
                </g>
              ))}
              {days.map((d, i) =>
                i % every === 0 && x(d) > PAD.left + 16 && x(d) < width - PAD.right - 16 ? (
                  <text key={d} x={x(d)} y={height - 4} textAnchor="middle">
                    {new Date(d).toLocaleDateString('en-US', { weekday: 'short' })} {new Date(d).getDate()}
                  </text>
                ) : null,
              )}
              {nowIn && (
                <>
                  <path d={`M${x(now)} ${PAD.top - 4}V${y(0)}`} stroke="var(--ctl)" />
                  <text x={x(now)} y={PAD.top - 8} textAnchor="middle" className="strong">
                    Now
                  </text>
                </>
              )}
              <path d={path(false)} fill="none" stroke={color} strokeWidth="2" strokeLinejoin="round" strokeLinecap="round" />
              <path d={path(true)} fill="none" stroke={color} strokeWidth="2" strokeDasharray="4 3" />
              {emptyIn && (
                <>
                  <circle cx={x(empty)} cy={y(0)} r="4" fill="var(--warn-mark)" stroke="var(--surface)" strokeWidth="2" paintOrder="stroke" />
                  <text x={x(empty) + (labelRight ? 6 : 0)} y={emptyY} textAnchor={labelRight ? 'start' : 'end'} className="strong">
                    {moment(empty, now)}
                  </text>
                </>
              )}
              {picked && (
                <>
                  <path d={`M${x(picked.t)} ${PAD.top}V${y(0)}`} stroke="var(--line-strong)" />
                  <circle cx={x(picked.t)} cy={y(picked.left)} r="4" fill={color} stroke="var(--surface)" strokeWidth="2" />
                </>
              )}
            </svg>
          )}
          {picked && width > 0 && (
            <div className="chart-tip" aria-hidden style={{ left: x(picked.t), transform: `translateX(-${Math.round(((x(picked.t) - PAD.left) / (inner || 1)) * 100)}%)` }}>
              <b>{moment(picked.t, now)}</b>
              <div>
                <i style={{ background: color }} />
                <span>{picked.projected ? 'Left, projected' : 'Left'}</span>
                <span>{percent(picked.left)}</span>
              </div>
            </div>
          )}
        </div>
      )}
    </div>
  );
}
