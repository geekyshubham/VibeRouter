/* PageHeader — the title of a page, one line about it, and its buttons. The
   page's section is labelled by it: <section className="view" aria-labelledby="page-title">. */
import type { ReactNode } from 'react';

export default function PageHeader({ title, sub, actions }: { title: ReactNode; sub?: ReactNode; actions?: ReactNode }) {
  return (
    <header className="page-head">
      <div className="page-titles">
        <h1 className="page-title" id="page-title">
          {title}
        </h1>
        {sub && <p className="page-sub">{sub}</p>}
      </div>
      {actions && <div className="page-actions">{actions}</div>}
    </header>
  );
}
