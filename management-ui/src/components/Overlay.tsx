/* Overlay — what sheets, menus and tooltips share: they are drawn in
   #overlays (index.html), so no panel can clip them, and they know how to hold
   focus, stop the page from scrolling and leave with a short animation. */
import { useEffect, useLayoutEffect, useState, type KeyboardEvent, type ReactNode } from 'react';
import { createPortal } from 'react-dom';

export function Overlay({ children }: { children: ReactNode }) {
  return createPortal(children, document.getElementById('overlays') ?? document.body);
}

/** Stays true for `exit` ms after `open` turns false, so the exit can be seen. */
export function usePresence(open: boolean, exit = 120): boolean {
  const [present, setPresent] = useState(open);
  if (open && !present) setPresent(true);
  useEffect(() => {
    if (open) return;
    const timer = setTimeout(() => setPresent(false), exit);
    return () => clearTimeout(timer);
  }, [open, exit]);
  return open || present;
}

let locks = 0;
/** Keeps the page behind a sheet or dialog still, without a jump where the scroll bar was. */
export function useScrollLock(active: boolean): void {
  useLayoutEffect(() => {
    if (!active) return;
    const root = document.documentElement;
    if (locks++ === 0) {
      root.style.paddingRight = `${window.innerWidth - root.clientWidth}px`;
      root.style.overflow = 'hidden';
    }
    return () => {
      if (--locks > 0) return;
      root.style.paddingRight = '';
      root.style.overflow = '';
    };
  }, [active]);
}

const FOCUSABLE = 'a[href], button:not(:disabled), input:not(:disabled), select:not(:disabled), textarea:not(:disabled), summary, [tabindex]:not([tabindex="-1"])';

/** For onKeyDown of a dialog: Tab goes around inside it. */
export function trapTab(e: KeyboardEvent<HTMLElement>): void {
  if (e.key !== 'Tab') return;
  const stops = [...e.currentTarget.querySelectorAll<HTMLElement>(FOCUSABLE)].filter((el) => el.tabIndex >= 0 && el.checkVisibility());
  if (stops.length === 0) return e.preventDefault();
  const [first, last] = [stops[0], stops[stops.length - 1]];
  const at = document.activeElement;
  const outside = !stops.includes(at as HTMLElement);
  if (e.shiftKey ? at === first || outside : at === last) {
    e.preventDefault();
    (e.shiftKey ? last : first).focus();
  }
}

/** Puts focus back where it was, or on the page when that is gone. */
export function restoreFocus(to: HTMLElement | null): void {
  if (to && to !== document.body && to.isConnected) to.focus({ preventScroll: true });
  else document.getElementById('main')?.focus({ preventScroll: true });
}
