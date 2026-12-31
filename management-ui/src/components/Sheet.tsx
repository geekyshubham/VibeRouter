/* ============================================================================
   Sheet — a dialog from the right side, full screen on phones. It takes focus,
   keeps Tab inside, and gives focus back when it closes.
     <Sheet open={Boolean(account)} onRequestClose={close} title="Billing"
            tile={<ProviderTile provider="claude" size={32} />}>…</Sheet>
   Esc, the scrim and the close button only ask: the sheet closes when `open`
   turns false, so the page can refuse. Keep it mounted and switch `open`; the
   last content stays while it slides out.
   ========================================================================== */
import { useEffect, useId, useLayoutEffect, useRef, type ReactNode } from 'react';
import Icon from '../lib/icons';
import { Overlay, restoreFocus, trapTab, usePresence, useScrollLock } from './Overlay';

interface Props {
  open: boolean;
  onRequestClose: () => void;
  title: ReactNode;
  /** A ProviderTile of size 32, before the title. */
  tile?: ReactNode;
  /** Buttons between the title and the close button. */
  actions?: ReactNode;
  /** Stays in view at the bottom. */
  footer?: ReactNode;
  children: ReactNode;
}

export default function Sheet(props: Props) {
  const present = usePresence(props.open);
  // While it leaves, the page has often dropped the data already.
  const last = useRef(props);
  if (props.open) last.current = props;
  if (!present) return null;
  return <SheetBody {...last.current} open={props.open} />;
}

function SheetBody({ open, onRequestClose, title, tile, actions, footer, children }: Props) {
  const id = useId();
  const titleRef = useRef<HTMLHeadingElement>(null);
  useScrollLock(open);

  // Before it is drawn, so that Escape works as soon as it can be seen.
  const before = useRef<HTMLElement | null>(null);
  useLayoutEffect(() => {
    if (!open) return;
    before.current = document.activeElement as HTMLElement | null;
    titleRef.current?.focus({ preventScroll: true });
  }, [open]);
  // Afterwards, because React keeps the focus where it was while it changes the page.
  useEffect(() => {
    if (open) return () => restoreFocus(before.current);
  }, [open]);

  return (
    <Overlay>
      <div className="scrim" data-closing={!open || undefined} onClick={onRequestClose} />
      <div
        className="sheet"
        role="dialog"
        aria-modal="true"
        aria-labelledby={id}
        tabIndex={-1}
        data-closing={!open || undefined}
        onKeyDown={(e) => {
          if (e.key === 'Escape' && !e.defaultPrevented) {
            e.preventDefault();
            onRequestClose();
          }
          trapTab(e);
        }}
      >
        <header className="sheet-head">
          {tile}
          <h2 id={id} className="sheet-title" ref={titleRef} tabIndex={-1}>
            {title}
          </h2>
          {actions}
          <button className="icon-btn" aria-label="Close" onClick={onRequestClose}>
            <Icon.X />
          </button>
        </header>
        <div className="sheet-body">{children}</div>
        {footer && <footer className="sheet-foot">{footer}</footer>}
      </div>
    </Overlay>
  );
}
