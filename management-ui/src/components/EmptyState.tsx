/* EmptyState — what an empty list says: what belongs here, and the next step. */
import type { ReactNode } from 'react';
import type { IconType } from '../lib/icons';

interface Props {
  Glyph: IconType;
  title: string;
  children?: ReactNode;
  action?: ReactNode;
}

export default function EmptyState({ Glyph, title, children, action }: Props) {
  return (
    <div className="empty">
      <Glyph size={20} />
      <h3>{title}</h3>
      {children && <p>{children}</p>}
      {action}
    </div>
  );
}
