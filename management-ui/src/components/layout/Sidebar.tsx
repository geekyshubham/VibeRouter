/* ============================================================================
   Sidebar — where to go. Brand, the ⌘K search, the pages in three groups set
   apart by space, and at the bottom the theme, Lock, Help and the version. On
   phones it is the drawer behind More.
   The numbers are plain text: accounts that need someone, in amber and only
   when there are any, and models that are on.
   ========================================================================== */
import { NavLink } from 'react-router-dom';
import { useAuth } from '../../context/AuthContext';
import { usePalette } from '../../context/PaletteContext';
import { useTheme, type ThemeChoice } from '../../lib/theme';
import { useAccounts, useClientInfo, useRouting } from '../../lib/useConsoleData';
import { num, plural } from '../../lib/format';
import { NAV_GROUPS } from '../../lib/nav';
import { HELP_URL } from '../../lib/links';
import Icon, { type IconType } from '../../lib/icons';
import { trapTab } from '../Overlay';
import BrandMark from '../BrandMark';
import Segmented from '../Segmented';

const THEMES: { id: ThemeChoice; label: string; Glyph: IconType }[] = [
  { id: 'light', label: 'Light', Glyph: Icon.Sun },
  { id: 'dark', label: 'Dark', Glyph: Icon.Moon },
  { id: 'system', label: 'Auto', Glyph: Icon.Monitor },
];

const isMac = typeof navigator !== 'undefined' && /Mac|iPhone|iPad/.test(navigator.platform);

/** `compact` shows icons with tooltips, for the sidebar. */
export function ThemeSwitch({ compact }: { compact?: boolean }) {
  const { choice, setChoice } = useTheme();
  return (
    <Segmented
      label="Theme"
      value={choice}
      onChange={setChoice}
      options={THEMES.map(({ id, label, Glyph }) => ({
        id,
        name: compact ? `${label} theme` : undefined,
        label: compact ? (
          <Glyph />
        ) : (
          <>
            <Glyph />
            {label}
          </>
        ),
      }))}
    />
  );
}

export default function Sidebar({ drawer, open, onClose }: { drawer: boolean; open: boolean; onClose: () => void }) {
  const { lock } = useAuth();
  const { setOpen } = usePalette();
  const { attention } = useAccounts();
  const routing = useRouting();
  const version = useClientInfo().data?.version;
  // A build between two releases is named 1.3.4-109-gd3bfcfc. Settings has all of it.
  const release = version && (/^v?\d+(\.\d+)*/.exec(version)?.[0] ?? version);
  const models = (routing.data?.models ?? []).filter((m) => !m.disabled).length;

  const count: Record<string, { n: number; warn?: boolean; say: string } | undefined> = {
    '/accounts': attention ? { n: attention, warn: true, say: `${num(attention)} ${attention === 1 ? 'needs' : 'need'} attention` } : undefined,
    '/models': models ? { n: models, say: `${plural(models, 'model')} on` } : undefined,
  };

  return (
    <aside
      className="rail"
      id="rail"
      data-open={open}
      aria-label="Main navigation"
      {...(drawer && open ? { role: 'dialog', 'aria-modal': true } : {})}
      onKeyDown={(e) => {
        if (!drawer) return;
        if (e.key === 'Escape') onClose();
        trapTab(e);
      }}
    >
      <div className="brand">
        <BrandMark />
        <span>VibeRouter</span>
        {drawer && (
          <button className="icon-btn" aria-label="Close navigation" onClick={onClose}>
            <Icon.X />
          </button>
        )}
      </div>

      <button
        className="search-trigger"
        onClick={() => {
          onClose();
          setOpen(true);
        }}
        aria-keyshortcuts="Meta+K Control+K"
      >
        <Icon.Search />
        <span>Search</span>
        <kbd>{isMac ? '⌘K' : 'Ctrl K'}</kbd>
      </button>

      {NAV_GROUPS.map((group) => (
        <nav className="nav-group" key={group.label} aria-label={group.label}>
          {group.items.map(({ to, label, Glyph }) => {
            const c = count[to];
            return (
              <NavLink key={to} to={to} className="nav-link" onClick={onClose}>
                <Glyph />
                <span>{label}</span>
                {c && (
                  <span className={`nav-count ${c.warn ? 'warn' : ''}`}>
                    <span aria-hidden>{num(c.n)}</span>
                    <span className="sr-only">, {c.say}</span>
                  </span>
                )}
              </NavLink>
            );
          })}
        </nav>
      ))}

      <div className="rail-foot">
        <div className="rail-links">
          <button className="btn btn-ghost btn-sm" onClick={lock}>
            <Icon.Lock />
            Lock
          </button>
          <a className="btn btn-ghost btn-sm" href={HELP_URL} target="_blank" rel="noreferrer">
            <Icon.Help />
            Help
          </a>
        </div>
        <div className="rail-links">
          <ThemeSwitch compact />
          {version && (
            <span className="rail-version" data-tip={release === version ? undefined : version}>
              {release}
            </span>
          )}
        </div>
      </div>
    </aside>
  );
}
