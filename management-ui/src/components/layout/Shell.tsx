/* ============================================================================
   Shell — the frame around every page. Desktop: sidebar, a status bar that
   stays on top, and the page. Phone (900px and under): a top bar, the page, and
   a tab bar whose last tab opens the sidebar as a drawer. Also the ⌘K palette,
   the page title, and focus on the new page after navigation.
   ========================================================================== */
import { useEffect, useRef, useState } from 'react';
import { Navigate, Outlet, useLocation } from 'react-router-dom';
import Sidebar from './Sidebar';
import StatusBar from './StatusBar';
import { PhoneBar, TabBar } from './PhoneNav';
import OfflineBanner from './OfflineBanner';
import CommandPalette from './CommandPalette';
import { restoreFocus, useScrollLock } from '../Overlay';
import { useOnline } from '../../context/OnlineContext';
import { useMediaQuery } from '../../lib/useMediaQuery';
import { NAV_ITEMS } from '../../lib/nav';

export default function Shell() {
  const { online } = useOnline();
  const location = useLocation();
  const narrow = useMediaQuery('(max-width: 900px)');
  const [drawer, setDrawer] = useState(false);
  const mainRef = useRef<HTMLElement>(null);
  const firstRender = useRef(true);
  const opened = narrow && drawer;
  useScrollLock(opened);

  // Title + focus follow the route.
  useEffect(() => {
    const page = NAV_ITEMS.find((n) => location.pathname.startsWith(n.to));
    document.title = page ? `${page.label} · VibeRouter` : 'VibeRouter';
    setDrawer(false);
    if (firstRender.current) {
      firstRender.current = false;
      return;
    }
    mainRef.current?.focus({ preventScroll: true });
    window.scrollTo({ top: 0 });
  }, [location.pathname]);

  useEffect(() => {
    if (location.hash) document.getElementById(location.hash.slice(1))?.scrollIntoView({ block: 'start' });
  }, [location.pathname, location.hash]);

  // The drawer is a dialog while it is open: focus goes in, and back when it closes.
  useEffect(() => {
    if (!opened) return;
    const before = document.activeElement as HTMLElement | null;
    document.querySelector<HTMLElement>('#rail .nav-link.active, #rail .nav-link')?.focus({ preventScroll: true });
    return () => {
      if (document.getElementById('rail')?.contains(document.activeElement)) restoreFocus(before);
    };
  }, [opened]);

  // Usage had its own panel on Overview before it had its own page.
  if (location.pathname === '/overview' && location.hash === '#usage-title') return <Navigate to="/usage" replace />;

  return (
    <>
      <a
        className="skip-link"
        href="#main"
        onClick={(e) => {
          e.preventDefault();
          mainRef.current?.focus();
        }}
      >
        Skip to content
      </a>
      <div className="app">
        <Sidebar drawer={narrow} open={!narrow || drawer} onClose={() => setDrawer(false)} />
        {opened && <div className="scrim" onClick={() => setDrawer(false)} />}
        <div className="content">
          {narrow ? <PhoneBar /> : <StatusBar />}
          {!online && <OfflineBanner />}
          <main className="main" id="main" ref={mainRef} tabIndex={-1}>
            <Outlet />
          </main>
        </div>
        {narrow && <TabBar expanded={drawer} onMore={() => setDrawer(true)} />}
      </div>
      <CommandPalette />
    </>
  );
}
