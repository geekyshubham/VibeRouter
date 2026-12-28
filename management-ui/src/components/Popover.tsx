/* Popover — a small box tied to a button: below it, or above when there is no
   room. Esc and a press outside close it. Menu is built on it; use it directly
   for content that is not a list of actions, such as service incidents.
     <Popover open={open} onClose={() => setOpen(false)} anchor={ref} label="…">…</Popover> */
import { useEffect, useLayoutEffect, useRef, useState, type HTMLAttributes, type ReactNode, type RefObject } from 'react';
import { Overlay, trapTab } from './Overlay';

interface Props extends Pick<HTMLAttributes<HTMLDivElement>, 'className' | 'onKeyDown'> {
  open: boolean;
  /** The page sets `open` to false. Focus goes back to the anchor by itself. */
  onClose: () => void;
  anchor: RefObject<HTMLElement>;
  label: string;
  /** Which edge lines up with the anchor. */
  align?: 'start' | 'end';
  role?: 'dialog' | 'menu';
  children: ReactNode;
}

const GAP = 6;
const EDGE = 8;

export default function Popover(props: Props) {
  return props.open ? <PopoverBody {...props} /> : null;
}

function PopoverBody({ onClose, anchor, label, align = 'end', role = 'dialog', children, className = '', onKeyDown }: Props) {
  const box = useRef<HTMLDivElement>(null);
  const [at, setAt] = useState<{ left: number; top: number } | null>(null);
  const close = useRef(onClose);
  close.current = onClose;

  useLayoutEffect(() => {
    const place = () => {
      const [a, b] = [anchor.current?.getBoundingClientRect(), box.current];
      if (!a || !b) return;
      const { offsetWidth: w, offsetHeight: h } = b;
      const up = a.bottom + GAP + h > window.innerHeight - EDGE && a.top - GAP - h > EDGE;
      const left = align === 'end' ? a.right - w : a.left;
      setAt({ left: Math.max(EDGE, Math.min(left, window.innerWidth - w - EDGE)), top: up ? a.top - GAP - h : a.bottom + GAP });
    };
    place();
    window.addEventListener('resize', place);
    window.addEventListener('scroll', place, true);
    return () => {
      window.removeEventListener('resize', place);
      window.removeEventListener('scroll', place, true);
    };
  }, [anchor, align]);

  useEffect(() => {
    const button = anchor.current;
    const onDown = (e: PointerEvent) => {
      const to = e.target as Node;
      if (!box.current?.contains(to) && !button?.contains(to)) close.current();
    };
    document.addEventListener('pointerdown', onDown, true);
    if (!box.current?.contains(document.activeElement)) box.current?.focus({ preventScroll: true });
    return () => {
      document.removeEventListener('pointerdown', onDown, true);
      // Only when focus is still in here: a press elsewhere has already moved it.
      if (!document.activeElement || document.activeElement === document.body || box.current?.contains(document.activeElement)) button?.focus({ preventScroll: true });
    };
  }, [anchor]);

  return (
    <Overlay>
      <div
        ref={box}
        className={`popover ${className}`}
        role={role}
        aria-label={label}
        tabIndex={-1}
        // Not visibility: a hidden element cannot take focus.
        style={{ left: at?.left ?? 0, top: at?.top ?? 0, opacity: at ? undefined : 0 }}
        onKeyDown={(e) => {
          onKeyDown?.(e);
          // This closes, not the sheet it may stand in.
          if (e.key === 'Escape') {
            e.preventDefault();
            close.current();
          } else if (role === 'menu') {
            if (e.key === 'Tab') close.current();
          } else trapTab(e);
          e.stopPropagation();
        }}
      >
        {children}
      </div>
    </Overlay>
  );
}
