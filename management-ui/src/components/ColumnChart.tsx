/* ============================================================================
   ColumnChart — columns over time, optionally stacked in two parts. One axis,
   recessive grid, a tooltip on hover or keyboard focus, and a spoken summary.
   ========================================================================== */
import { useState } from 'react';

export interface ColumnPart {
  label: string;
  value: number;
  text: string;
  tone: 'ok' | 'bad';
}
export interface Column {
  key: string;
  title: string;
  /** Bottom part first. */
  parts: ColumnPart[];
}

export default function ColumnChart({ columns, summary, first, last }: { columns: Column[]; summary: string; first?: string; last?: string }) {
  const [hover, setHover] = useState<number | null>(null);
  const totals = columns.map((c) => c.parts.reduce((sum, p) => sum + p.value, 0));
  const max = Math.max(...totals) || 1;

  return (
    <div>
      <div className="activity-chart" role="group" aria-label={summary} onMouseLeave={() => setHover(null)}>
        {columns.map((c, i) => {
          const edge = i < columns.length / 4 ? 'edge-l' : i >= (columns.length * 3) / 4 ? 'edge-r' : '';
          const visible = c.parts.filter((p) => p.value > 0);
          return (
            <div
              key={c.key}
              className={`activity-col ${totals[i] === 0 ? 'idle' : ''}`}
              role="img"
              tabIndex={0}
              aria-label={`${c.title}: ${c.parts.map((p) => `${p.text} ${p.label.toLowerCase()}`).join(', ')}`}
              onMouseEnter={() => setHover(i)}
              onFocus={() => setHover(i)}
              onBlur={() => setHover(null)}
            >
              {[...visible].reverse().map((p, n) => (
                <div key={p.label} className={`seg-${p.tone} ${n === 0 ? 'seg-top' : ''}`} style={{ height: `${(p.value / max) * 100}%` }} />
              ))}
              {hover === i && (
                <div className={`tooltip ${edge}`} aria-hidden>
                  <b>{c.title}</b>
                  {c.parts.map((p) => (
                    <div className="tt-row" key={p.label}>
                      <i style={{ background: `var(--chart-${p.tone})` }} />
                      <span>{p.label}</span>
                      <span>{p.text}</span>
                    </div>
                  ))}
                </div>
              )}
            </div>
          );
        })}
      </div>
      <div className="activity-axis" aria-hidden>
        <span>{first}</span>
        <span>{last}</span>
      </div>
    </div>
  );
}
