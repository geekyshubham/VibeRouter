/* Filters — a row of buttons that narrow a list. Several rows of options scroll
   sideways on phones instead of wrapping. For one choice out of a few that is
   not a filter (a period, a unit), use Segmented: it looks the same but works
   like radio buttons. */
import type { ReactNode } from 'react';
import { num } from '../lib/format';

interface Option<T extends string> {
  id: T;
  label: ReactNode;
  count?: number;
}

export default function Filters<T extends string>({ label, value, options, onChange }: { label: string; value: T; options: readonly Option<T>[]; onChange: (next: T) => void }) {
  return (
    <div className="filters chips" role="group" aria-label={label}>
      {options.map((o) => (
        <button key={o.id} type="button" className="chip" aria-pressed={o.id === value} onClick={() => onChange(o.id)}>
          {o.label}
          {o.count !== undefined && <span className="n">{num(o.count)}</span>}
        </button>
      ))}
    </div>
  );
}
