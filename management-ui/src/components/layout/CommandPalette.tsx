/* ============================================================================
   CommandPalette — ⌘K. Jump to any page, run a common action (add an account,
   check the limits, copy an address), or open an account or a model.
   Arrow keys move, Enter runs, Esc closes; focus returns to the trigger.
   ========================================================================== */
import { useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { usePalette } from '../../context/PaletteContext';
import { useTheme } from '../../lib/theme';
import { useCopy } from '../../lib/useCopy';
import { useAccounts, useCheckLimits, useClientInfo, useRouting } from '../../lib/useConsoleData';
import { useToast } from '../../context/ToastContext';
import { failed } from '../../lib/errors';
import { shiftDay, todayKey } from '../../lib/format';
import { STATE_LABEL } from '../../lib/health';
import { accountPath, addAccountPath, modelPath } from '../../lib/links';
import { useHideEmail } from '../../lib/privacy';
import { exportUsage } from '../../lib/usage';
import { matchesWords } from '../../lib/search';
import { providerMeta } from '../../lib/providers';
import { NAV_ITEMS } from '../../lib/nav';
import Icon, { type IconType } from '../../lib/icons';
import ProviderTile from '../ProviderTile';
import { restoreFocus, useScrollLock } from '../Overlay';

interface Command {
  id: string;
  group: string;
  label: string;
  hint?: string;
  Glyph?: IconType;
  /** Shows this provider's tile instead of an icon. */
  provider?: string;
  mono?: boolean;
  keywords?: string;
  run: () => void;
}

export default function CommandPalette() {
  const { open, setOpen } = usePalette();
  const navigate = useNavigate();
  const { toast } = useToast();
  const { setChoice, resolved } = useTheme();
  const copy = useCopy();
  const { all: accounts } = useAccounts();
  const { check } = useCheckLimits();
  const [hideEmail, setHideEmail] = useHideEmail();
  const routing = useRouting();
  const { anthropic, openai } = useClientInfo().endpoints;
  const [query, setQuery] = useState('');
  const [active, setActive] = useState(0);
  const inputRef = useRef<HTMLInputElement>(null);
  const listRef = useRef<HTMLDivElement>(null);
  const returnFocus = useRef<HTMLElement | null>(null);

  const commands = useMemo<Command[]>(() => {
    const pages: Command[] = NAV_ITEMS.map((n) => ({
      id: `go:${n.to}`,
      group: 'Go to',
      label: n.label,
      hint: n.hint,
      Glyph: n.Glyph,
      keywords: n.keywords,
      run: () => navigate(n.to),
    }));
    /** Runs something that can fail, and says so in either case. */
    const attempt = (what: string, done: string, work: () => Promise<unknown>) => () =>
      void work().then(
        () => toast(done, 'ok'),
        (err) => toast(failed(what, err), 'bad'),
      );
    const actions: Command[] = [
      { id: 'act:add', group: 'Actions', label: 'Add account', Glyph: Icon.Plus, keywords: 'sign in login provider', run: () => navigate(addAccountPath()) },
      { id: 'act:limits', group: 'Actions', label: 'Check limits now', Glyph: Icon.Refresh, keywords: 'refresh quota update', run: attempt("Couldn't check the limits", 'Limits are being checked', check) },
      ...(anthropic
        ? [
            { id: 'copy:openai', group: 'Actions', label: 'Copy OpenAI address', hint: openai, Glyph: Icon.Copy, keywords: 'endpoint base url v1', run: () => void copy(openai, 'Address copied') },
            { id: 'copy:anthropic', group: 'Actions', label: 'Copy Anthropic address', hint: anthropic, Glyph: Icon.Copy, keywords: 'claude code endpoint base url', run: () => void copy(anthropic, 'Address copied') },
          ]
        : []),
      { id: 'act:key', group: 'Actions', label: 'Create an access key', Glyph: Icon.Key, run: () => navigate('/keys?new=1') },
      {
        id: 'act:export',
        group: 'Actions',
        label: "Export this week's usage",
        hint: 'CSV',
        Glyph: Icon.Download,
        keywords: 'spend cost csv download 7 days',
        run: attempt("Couldn't export the usage", 'Usage exported', () => exportUsage(shiftDay(todayKey(), -6), todayKey())),
      },
      {
        id: 'act:email',
        group: 'Actions',
        label: hideEmail ? 'Show email addresses' : 'Hide email addresses',
        Glyph: hideEmail ? Icon.Eye : Icon.EyeOff,
        keywords: 'privacy screen share',
        run: () => setHideEmail(!hideEmail),
      },
      {
        id: 'act:theme',
        group: 'Actions',
        label: resolved === 'dark' ? 'Switch to light theme' : 'Switch to dark theme',
        Glyph: resolved === 'dark' ? Icon.Sun : Icon.Moon,
        keywords: 'appearance mode',
        run: () => setChoice(resolved === 'dark' ? 'light' : 'dark'),
      },
    ];
    const people: Command[] = accounts.map((a) => ({
      id: `acct:${a.file.name}`,
      group: 'Accounts',
      label: a.isKey ? `${a.provider.label}, ${a.name}` : a.name,
      hint: `${a.provider.label}, ${STATE_LABEL[a.state].toLowerCase()}`,
      provider: a.provider.key,
      run: () => navigate(accountPath(a.file.name)),
    }));
    const models: Command[] = (routing.data?.models ?? []).map((m) => ({
      id: `model:${m.id}`,
      group: 'Models',
      label: m.id,
      keywords: m.display_name,
      hint: (m.providers ?? []).map((p) => providerMeta(p).label).join(', '),
      provider: m.providers?.[0] ?? '',
      mono: true,
      run: () => navigate(modelPath(m.id)),
    }));
    return [...pages, ...actions, ...people, ...models];
  }, [navigate, copy, toast, check, setChoice, resolved, hideEmail, setHideEmail, routing.data, accounts, anthropic, openai]);

  const results = useMemo(() => {
    if (!query.trim()) return commands.filter((c) => c.group === 'Go to' || c.group === 'Actions');
    return commands.filter((c) => matchesWords(query, c.label, c.hint, c.keywords, c.group)).slice(0, 40);
  }, [commands, query]);

  // Runs before paint: remember where focus was, reset, then focus the input
  // so keystrokes typed right after ⌘K land in the search box.
  useLayoutEffect(() => {
    if (!open) return;
    returnFocus.current = document.activeElement as HTMLElement | null;
    setQuery('');
    setActive(0);
    inputRef.current?.focus();
  }, [open]);

  useEffect(() => setActive(0), [query]);
  useScrollLock(open);

  useEffect(() => {
    listRef.current?.querySelector<HTMLElement>(`[data-idx="${active}"]`)?.scrollIntoView({ block: 'nearest' });
  }, [active]);

  if (!open) return null;

  const close = () => {
    setOpen(false);
    requestAnimationFrame(() => restoreFocus(returnFocus.current));
  };
  const run = (c: Command | undefined) => {
    if (!c) return;
    setOpen(false);
    c.run();
  };

  let lastGroup = '';
  return (
    <>
      <div className="scrim over" onClick={close} />
      <div className="cmdk-wrap">
        <div
          className="cmdk"
          role="dialog"
          aria-modal="true"
          aria-label="Command menu"
          onKeyDown={(e) => {
            if (e.key === 'Escape') {
              e.preventDefault();
              close();
            } else if (e.key === 'ArrowDown') {
              e.preventDefault();
              setActive((a) => Math.min(a + 1, results.length - 1));
            } else if (e.key === 'ArrowUp') {
              e.preventDefault();
              setActive((a) => Math.max(a - 1, 0));
            } else if (e.key === 'Enter') {
              e.preventDefault();
              run(results[active]);
            } else if (e.key === 'Tab') {
              e.preventDefault();
            }
          }}
        >
          <div className="cmdk-input">
            <Icon.Search />
            <input
              ref={inputRef}
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              // A page that finishes opening behind the menu takes the focus.
              onBlur={() => queueMicrotask(() => inputRef.current?.focus())}
              placeholder="Search pages, accounts, models"
              role="combobox"
              aria-expanded="true"
              aria-controls="cmdk-list"
              aria-activedescendant={results[active] ? `cmdk-${active}` : undefined}
              aria-label="Search commands"
            />
          </div>
          <div className="cmdk-list" id="cmdk-list" role="listbox" ref={listRef}>
            {results.length === 0 && <p className="cmdk-none">Nothing matches “{query}”.</p>}
            {results.map((c, i) => {
              const header = c.group !== lastGroup ? c.group : null;
              lastGroup = c.group;
              return (
                <div key={c.id}>
                  {header && <div className="cmdk-group">{header}</div>}
                  <button
                    id={`cmdk-${i}`}
                    data-idx={i}
                    className="cmdk-item"
                    role="option"
                    aria-selected={i === active}
                    onMouseMove={() => setActive(i)}
                    onClick={() => run(c)}
                  >
                    {c.Glyph ? <c.Glyph /> : <ProviderTile provider={c.provider} size={20} />}
                    <span className={c.mono ? 'mono' : undefined}>{c.label}</span>
                    {c.hint && <span className="hint-r">{c.hint}</span>}
                  </button>
                </div>
              );
            })}
          </div>
          <div className="cmdk-foot" aria-hidden>
            <span>
              <kbd>↑↓</kbd> move
            </span>
            <span>
              <kbd>↵</kbd> open
            </span>
            <span>
              <kbd>esc</kbd> close
            </span>
          </div>
        </div>
      </div>
    </>
  );
}
