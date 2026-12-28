/* Notice — a sentence that explains or warns, with one action at most.
     <Notice tone="warn" action={<button className="btn btn-glass btn-sm">Turn on</button>}>…</Notice>
   For a failed load use QueryError, and for old data StaleNotice. */
import type { ReactNode } from 'react';
import Icon, { type IconType } from '../lib/icons';

interface Props {
  tone?: 'info' | 'warn' | 'bad';
  icon?: IconType;
  action?: ReactNode;
  /** 'alert' interrupts a screen reader: only for something that just went wrong. */
  role?: 'alert' | 'status' | 'note';
  className?: string;
  children: ReactNode;
}

export default function Notice({ tone = 'info', icon, action, role, className = '', children }: Props) {
  const Glyph = icon ?? (tone === 'info' ? Icon.Info : Icon.Alert);
  return (
    <div className={`notice ${tone} ${className}`} role={role}>
      <Glyph />
      <div className="notice-text">{children}</div>
      {action}
    </div>
  );
}
