/* ============================================================================
   ModelPicker — a searchable model list (combobox). Typing filters by ID, name
   and provider in any word order; arrows move, Enter picks, Esc closes.
   ========================================================================== */
import { useEffect, useRef, useState } from 'react';
import { providersOf } from '../lib/models';
import { providerMeta } from '../lib/providers';
import { matchesWords } from '../lib/search';
import type { ModelCatalogEntry } from '../lib/types';
import ProviderTile from './ProviderTile';

const MAX_SHOWN = 80;

export const providerNames = (m: Pick<ModelCatalogEntry, 'providers'>) => [...new Set(providersOf(m).map((p) => providerMeta(p).label))].join(', ');

interface Props {
  id: string;
  label: string;
  models: ModelCatalogEntry[];
  value: string;
  onChange: (model: string) => void;
  /** For a picker that a button just revealed. */
  autoFocus?: boolean;
}

export default function ModelPicker({ id, label, models, value, onChange, autoFocus }: Props) {
  const [query, setQuery] = useState<string | null>(null); // null = closed
  const [active, setActive] = useState(0);
  const listRef = useRef<HTMLDivElement>(null);
  const open = query !== null;
  const typed = query?.trim().toLowerCase() ?? '';
  // What was typed word for word comes before the same words elsewhere: "sonnet 5-5" also finds sonnet-5.
  const literal = (m: ModelCatalogEntry) => Number(m.id.toLowerCase().includes(typed.replace(/\s+/g, '-')));
  const matching = open ? models.filter((m) => matchesWords(query, m.id, m.display_name, providerNames(m))).sort((a, b) => literal(b) - literal(a)) : [];
  const shown = matching.slice(0, MAX_SHOWN);
  const current = models.find((m) => m.id === value);

  useEffect(() => {
    listRef.current?.querySelector('[aria-selected="true"]')?.scrollIntoView({ block: 'nearest' });
  }, [active, open]);

  const start = () => {
    if (open) return;
    setQuery('');
    setActive(Math.max(0, models.slice(0, MAX_SHOWN).findIndex((m) => m.id === value)));
  };
  const pick = (model: string | undefined) => {
    if (model) onChange(model);
    setQuery(null);
  };

  return (
    <div className="field">
      <label htmlFor={id}>{label}</label>
      <div className={`combo ${current && !open ? 'has-tile' : ''}`}>
        {current && !open && <ProviderTile provider={providersOf(current)[0]} size={20} />}
        <input
          id={id}
          className="inp mono"
          role="combobox"
          aria-expanded={open}
          aria-controls={`${id}-list`}
          aria-autocomplete="list"
          aria-activedescendant={open && shown[active] ? `${id}-${active}` : undefined}
          autoComplete="off"
          autoFocus={autoFocus}
          spellCheck={false}
          disabled={models.length === 0}
          placeholder={models.length === 0 ? 'No models' : open ? value || 'Search models' : 'Choose a model'}
          value={query ?? value}
          onFocus={start}
          onClick={start}
          onBlur={() => setQuery(null)}
          onChange={(e) => {
            setQuery(e.target.value);
            setActive(0);
          }}
          onKeyDown={(e) => {
            if (!open) {
              if (e.key === 'ArrowDown') {
                e.preventDefault();
                start();
              }
              return;
            }
            if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
              e.preventDefault();
              setActive((a) => Math.max(0, Math.min(shown.length - 1, a + (e.key === 'ArrowDown' ? 1 : -1))));
            } else if (e.key === 'Enter') {
              e.preventDefault();
              pick(shown[active]?.id);
            } else if (e.key === 'Escape') {
              // Closes the list, not the sheet it may stand in.
              e.preventDefault();
              setQuery(null);
            }
          }}
        />
        {open && (
          <div className="combo-list" id={`${id}-list`} role="listbox" aria-label={label} ref={listRef} onMouseDown={(e) => e.preventDefault()}>
            {shown.map((m, i) => (
              <div key={m.id} id={`${id}-${i}`} className="combo-item" role="option" aria-selected={i === active} onMouseMove={() => setActive(i)} onClick={() => pick(m.id)}>
                <ProviderTile provider={providersOf(m)[0]} size={20} />
                <span className="mono">{m.id}</span>
                <span className="hint">{providerNames(m)}</span>
              </div>
            ))}
            {matching.length === 0 && <p className="hint combo-note">No model matches “{query}”.</p>}
            {matching.length > shown.length && <p className="hint combo-note">{matching.length - shown.length} more. Keep typing to narrow the list.</p>}
          </div>
        )}
      </div>
    </div>
  );
}
