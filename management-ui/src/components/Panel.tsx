/* Panel — the one kind of box. Title left, actions right. Inside, separate
   things with hairlines or space, never with another bordered box.
     <Panel id="closest-title" title="Closest to a limit">…</Panel>
   `flush` drops the padding, for rows and tables that reach both edges. */
import type { ReactNode } from 'react';

interface Props {
  title?: ReactNode;
  sub?: ReactNode;
  actions?: ReactNode;
  /** The id of the title: the section is labelled by it, and /page#id scrolls to it. */
  id?: string;
  /** Names the section when there is no title. */
  label?: string;
  flush?: boolean;
  className?: string;
  children?: ReactNode;
}

export default function Panel({ title, sub, actions, id, label, flush, className = '', children }: Props) {
  return (
    <section className={`glass panel ${flush ? 'flush' : ''} ${className}`} aria-labelledby={title ? id : undefined} aria-label={label}>
      {(title || actions) && <PanelHead id={id} title={title} sub={sub} actions={actions} />}
      {children}
    </section>
  );
}

/** The header row alone, for a page that draws its own section. */
export function PanelHead({ id, title, sub, actions }: Pick<Props, 'id' | 'title' | 'sub' | 'actions'>) {
  return (
    <div className="panel-head">
      <div className="panel-titles">
        {title && (
          <h2 className="panel-title" id={id}>
            {title}
          </h2>
        )}
        {sub && <div className="panel-sub">{sub}</div>}
      </div>
      {actions && <div className="panel-actions">{actions}</div>}
    </div>
  );
}
