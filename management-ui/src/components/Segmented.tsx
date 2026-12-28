/* Segmented — pick one of a few options (role="radiogroup"). The arrow keys
   move the choice and Tab leaves the group, as in native radio buttons. It is
   drawn like Filters. */
import type { KeyboardEvent, ReactNode } from 'react';

interface Option<T extends string> {
  id: T;
  label: ReactNode;
  /** The name when the label is only an icon. Also its tooltip. */
  name?: string;
}

export default function Segmented<T extends string>({
  label,
  value,
  options,
  onChange,
}: {
  label: string;
  value: T;
  options: readonly Option<T>[];
  onChange: (next: T) => void;
}) {
  const onKeyDown = (e: KeyboardEvent<HTMLDivElement>) => {
    const step = { ArrowRight: 1, ArrowDown: 1, ArrowLeft: -1, ArrowUp: -1 }[e.key];
    if (!step) return;
    e.preventDefault();
    const next = (options.findIndex((o) => o.id === value) + step + options.length) % options.length;
    e.currentTarget.querySelectorAll<HTMLElement>('[role="radio"]')[next]?.focus();
    onChange(options[next].id);
  };
  return (
    <div className="seg" role="radiogroup" aria-label={label} onKeyDown={onKeyDown}>
      {options.map((o) => (
        <button
          key={o.id}
          type="button"
          role="radio"
          aria-checked={o.id === value}
          aria-label={o.name}
          data-tip={o.name}
          tabIndex={o.id === value ? 0 : -1}
          onClick={() => o.id !== value && onChange(o.id)}
        >
          {o.label}
        </button>
      ))}
    </div>
  );
}
