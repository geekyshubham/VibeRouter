/* PhoneNav — the two bars of the phone layout. The top bar says whether it runs
   and what today cost; the tab bar has the four pages used most, and More, which
   opens the sidebar. */
import { Link, NavLink, useLocation } from 'react-router-dom';
import { usePalette } from '../../context/PaletteContext';
import { NAV_GROUPS, TAB_ITEMS } from '../../lib/nav';
import Icon from '../../lib/icons';
import BrandMark from '../BrandMark';
import { RunState, useTodayText } from './StatusBar';

export function PhoneBar() {
  const { setOpen } = usePalette();
  const today = useTodayText();
  return (
    <header className="topbar">
      <BrandMark size={24} />
      <RunState />
      {today && (
        <Link className="sbar-today" to="/usage">
          Today <strong>{today.figure}</strong>
        </Link>
      )}
      <button className="icon-btn" aria-label="Search" onClick={() => setOpen(true)}>
        <Icon.Search />
      </button>
    </header>
  );
}

export function TabBar({ expanded, onMore }: { expanded: boolean; onMore: () => void }) {
  const { pathname } = useLocation();
  const elsewhere = NAV_GROUPS.slice(1).some((g) => g.items.some((n) => pathname.startsWith(n.to)));
  return (
    <nav className="tabbar" aria-label="Main pages">
      {TAB_ITEMS.map(({ to, label, Glyph }) => (
        <NavLink key={to} to={to} className="tab">
          <Glyph size={20} />
          {label}
        </NavLink>
      ))}
      <button className={`tab ${elsewhere ? 'active' : ''}`} aria-label="Open navigation" aria-expanded={expanded} aria-controls="rail" onClick={onMore}>
        <Icon.More size={20} />
        More
      </button>
    </nav>
  );
}
