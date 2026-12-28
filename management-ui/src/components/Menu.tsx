/* ============================================================================
   Menu — a button with a list of actions (role="menu"). Arrow keys, Home, End
   and typing a letter move; Enter runs; Esc closes. A disabled item keeps its
   place and says why on a second line.
     <Menu label={`More for ${name}`} items={[
       { label: 'Rename', icon: Icon.Pencil, onSelect: rename },
       { label: 'Remove', icon: Icon.Trash, danger: true, onSelect: remove },
     ]} />
   ========================================================================== */
import { useEffect, useRef, useState, type KeyboardEvent, type ReactNode } from 'react';
import Icon, { type IconType } from '../lib/icons';
import Popover from './Popover';

export interface MenuItem {
  label: string;
  icon?: IconType;
  /** Destructive. The first one is set apart by a line. */
  danger?: boolean;
  disabled?: boolean;
  /** Why it is disabled, or what it does. Shown as a second line. */
  reason?: string;
  onSelect: () => void;
}

interface Props {
  /** Names the button and the list: "More for Billing". */
  label: string;
  items: readonly MenuItem[];
  /** What the button shows. Three dots when left out. */
  children?: ReactNode;
  className?: string;
  align?: 'start' | 'end';
  disabled?: boolean;
}

export default function Menu({ label, items, children, className, align = 'end', disabled }: Props) {
  const [open, setOpen] = useState<false | 'first' | 'last'>(false);
  const button = useRef<HTMLButtonElement>(null);
  return (
    <>
      <button
        ref={button}
        type="button"
        className={className ?? (children ? 'btn btn-glass btn-sm' : 'icon-btn')}
        aria-label={label}
        aria-haspopup="menu"
        aria-expanded={Boolean(open)}
        disabled={disabled}
        onClick={() => setOpen((o) => (o ? false : 'first'))}
        onKeyDown={(e) => {
          if (e.key !== 'ArrowDown' && e.key !== 'ArrowUp') return;
          e.preventDefault();
          setOpen(e.key === 'ArrowDown' ? 'first' : 'last');
        }}
      >
        {children ?? <Icon.More />}
      </button>
      {open && <MenuList label={label} items={items} from={open} align={align} anchor={button} onClose={() => setOpen(false)} />}
    </>
  );
}

function MenuList({ label, items, from, align, anchor, onClose }: Pick<Props, 'label' | 'items' | 'align'> & { from: 'first' | 'last'; anchor: React.RefObject<HTMLButtonElement>; onClose: () => void }) {
  const list = useRef<HTMLDivElement>(null);
  const typed = useRef({ text: '', at: 0 });
  const all = () => [...(list.current?.querySelectorAll<HTMLElement>('[role="menuitem"]') ?? [])];
  const firstDanger = items.findIndex((i) => i.danger);

  useEffect(() => {
    const stops = all();
    stops[from === 'first' ? 0 : stops.length - 1]?.focus({ preventScroll: true });
  }, [from]);

  const onKeyDown = (e: KeyboardEvent) => {
    const stops = all();
    const at = stops.indexOf(document.activeElement as HTMLElement);
    const go = (i: number) => {
      e.preventDefault();
      stops[(i + stops.length) % stops.length]?.focus();
    };
    if (e.key === 'ArrowDown') go(at + 1);
    else if (e.key === 'ArrowUp') go(at < 0 ? -1 : at - 1);
    else if (e.key === 'Home') go(0);
    else if (e.key === 'End') go(-1);
    else if (e.key.length === 1 && e.key !== ' ' && !e.metaKey && !e.ctrlKey && !e.altKey) {
      const now = Date.now();
      const text = (now - typed.current.at < 600 ? typed.current.text : '') + e.key.toLowerCase();
      typed.current = { text, at: now };
      // The same letter again goes on to the next match.
      const start = text.length === 1 ? at + 1 : at;
      const found = items.findIndex((_, i) => items[(start + i) % items.length].label.toLowerCase().startsWith(text));
      if (found >= 0) go((start + found) % items.length);
    }
  };

  return (
    <Popover open onClose={onClose} anchor={anchor} align={align} label={label} role="menu" className="menu" onKeyDown={onKeyDown}>
      <div ref={list}>
        {items.map((item, i) => (
          <button
            key={item.label}
            type="button"
            role="menuitem"
            tabIndex={-1}
            className={`menu-item ${item.danger ? 'danger' : ''} ${i === firstDanger && i > 0 ? 'apart' : ''}`}
            aria-disabled={item.disabled || undefined}
            onMouseMove={(e) => e.currentTarget.focus({ preventScroll: true })}
            onClick={() => {
              if (item.disabled) return;
              onClose();
              // After focus is back on the button, so a dialog it opens returns there.
              requestAnimationFrame(item.onSelect);
            }}
          >
            {item.icon && <item.icon />}
            <span className="menu-text">
              {item.label}
              {item.reason && <span className="menu-reason">{item.reason}</span>}
            </span>
          </button>
        ))}
      </div>
    </Popover>
  );
}
