/* ModelChecklist — choose which models of a provider to use. A provider that
   does not list its models still works: type an id and add it. */
import { useMemo, useRef, useState } from 'react';
import { num } from '../../lib/format';
import { matchesWords } from '../../lib/search';
import Icon from '../../lib/icons';

interface Props {
  /** Every id on offer. Chosen ids that are not among them are listed too. */
  ids: string[];
  chosen: ReadonlySet<string>;
  onChange: (next: Set<string>) => void;
}

export default function ModelChecklist({ ids, chosen, onChange }: Props) {
  const [query, setQuery] = useState('');
  const input = useRef<HTMLInputElement>(null);
  const [added, setAdded] = useState<string[]>([]);
  const all = useMemo(() => [...new Set([...added, ...ids, ...chosen])], [ids, chosen, added]);
  const shown = all.filter((id) => matchesWords(query, id));
  const typed = query.trim();
  const canAdd = typed !== '' && !/\s/.test(typed) && !all.includes(typed);
  const every = shown.length > 0 && shown.every((id) => chosen.has(id));

  const set = (list: string[], on: boolean) => {
    const next = new Set(chosen);
    for (const id of list) {
      if (on) next.add(id);
      else next.delete(id);
    }
    onChange(next);
  };
  const add = () => {
    setAdded((list) => [typed, ...list]);
    set([typed], true);
    setQuery('');
    input.current?.focus();
  };

  return (
    <fieldset className="checklist">
      <legend className="label">
        Models <span className="muted">{num(chosen.size)} chosen</span>
      </legend>
      <div className="search">
        <Icon.Search />
        <input
          ref={input}
          className="inp"
          placeholder="Search, or type a model id"
          aria-label="Search or add models"
          value={query}
          spellCheck={false}
          autoComplete="off"
          onChange={(e) => setQuery(e.target.value)}
          onKeyDown={(e) => {
            if (e.key !== 'Enter') return;
            // Not the form around it.
            e.preventDefault();
            if (canAdd && shown.length === 0) add();
          }}
        />
      </div>
      <div className="checklist-box">
        {shown.length > 1 && (
          <label className="check all">
            <input type="checkbox" checked={every} ref={(el) => el && (el.indeterminate = !every && shown.some((id) => chosen.has(id)))} onChange={() => set(shown, !every)} />
            <span>{typed ? `All ${num(shown.length)} found` : `All ${num(shown.length)}`}</span>
          </label>
        )}
        <div className="checklist-scroll">
          {shown.map((id) => (
            <label className="check" key={id}>
              <input type="checkbox" checked={chosen.has(id)} onChange={(e) => set([id], e.target.checked)} />
              <span className="mono">{id}</span>
            </label>
          ))}
          {shown.length === 0 && !canAdd && <p className="hint">{typed ? 'No model matches.' : 'Type a model id to add it.'}</p>}
        </div>
        {canAdd && (
          <button type="button" className="btn btn-ghost btn-sm checklist-add" onClick={add}>
            <Icon.Plus />
            <span>Add “{typed}”</span>
          </button>
        )}
      </div>
    </fieldset>
  );
}
