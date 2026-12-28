/* Tooltip — one layer for the whole console. Any element with data-tip="…" gets
   a tooltip on hover and on keyboard focus. It repeats what aria-label already
   says, so it is hidden from screen readers. Not for text that must be read. */
import { useEffect, useLayoutEffect, useRef, useState } from 'react';
import { Overlay } from './Overlay';

const DELAY = 350;

export default function TooltipLayer() {
  const [tip, setTip] = useState<{ text: string; box: DOMRect } | null>(null);
  const [left, setLeft] = useState(0);
  const ref = useRef<HTMLDivElement>(null);

  useEffect(() => {
    let timer: ReturnType<typeof setTimeout>;
    let on: Element | null = null;
    const hide = () => {
      clearTimeout(timer);
      on = null;
      setTip(null);
    };
    const show = (e: Event) => {
      const el = (e.target as Element | null)?.closest?.('[data-tip]') ?? null;
      if (el === on) return;
      hide();
      if (!el || (e.type === 'focusin' && !el.matches(':focus-visible'))) return;
      on = el;
      timer = setTimeout(
        () => {
          const text = el.getAttribute('data-tip');
          if (text && el.isConnected) setTip({ text, box: el.getBoundingClientRect() });
        },
        e.type === 'focusin' ? 0 : DELAY,
      );
    };
    // Touch has no hover, and a tooltip under a finger helps nobody.
    const over = (e: PointerEvent) => e.pointerType !== 'touch' && show(e);
    const key = (e: KeyboardEvent) => e.key === 'Escape' && hide();
    document.addEventListener('pointerover', over);
    document.addEventListener('focusin', show);
    document.addEventListener('focusout', hide);
    document.addEventListener('pointerdown', hide);
    document.addEventListener('scroll', hide, true);
    document.addEventListener('keydown', key);
    return () => {
      hide();
      document.removeEventListener('pointerover', over);
      document.removeEventListener('focusin', show);
      document.removeEventListener('focusout', hide);
      document.removeEventListener('pointerdown', hide);
      document.removeEventListener('scroll', hide, true);
      document.removeEventListener('keydown', key);
    };
  }, []);

  useLayoutEffect(() => {
    if (!tip || !ref.current) return;
    const w = ref.current.offsetWidth;
    setLeft(Math.max(8, Math.min(tip.box.left + tip.box.width / 2 - w / 2, window.innerWidth - w - 8)));
  }, [tip]);

  if (!tip) return null;
  const above = tip.box.top > 44;
  return (
    <Overlay>
      <div ref={ref} className="tip" aria-hidden style={above ? { left, bottom: window.innerHeight - tip.box.top + 6 } : { left, top: tip.box.bottom + 6 }}>
        {tip.text}
      </div>
    </Overlay>
  );
}
