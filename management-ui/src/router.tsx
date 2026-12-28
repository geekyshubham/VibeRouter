/* ============================================================================
   router — hash router so the SPA works when served statically from the backend
   at /management.html with no server-side rewrites. /config redirects to the
   renamed /settings so old bookmarks keep working, and Shell sends
   /overview#usage-title to /usage.
   ========================================================================== */
import { createHashRouter, Navigate } from 'react-router-dom';
import Shell from './components/layout/Shell';
import OverviewTab from './tabs/OverviewTab';
import PlaygroundTab from './tabs/PlaygroundTab';
import ToolsTab from './tabs/ToolsTab';
import AccountsTab from './tabs/AccountsTab';
import UsageTab from './tabs/UsageTab';
import ModelsTab from './tabs/ModelsTab';
import KeysTab from './tabs/KeysTab';
import LogsTab from './tabs/LogsTab';
import SettingsTab from './tabs/SettingsTab';

export const router = createHashRouter([
  {
    path: '/',
    element: <Shell />,
    children: [
      { index: true, element: <Navigate to="/overview" replace /> },
      { path: 'overview', element: <OverviewTab /> },
      { path: 'accounts', element: <AccountsTab /> },
      { path: 'usage', element: <UsageTab /> },
      { path: 'models', element: <ModelsTab /> },
      { path: 'tools', element: <ToolsTab /> },
      { path: 'keys', element: <KeysTab /> },
      { path: 'playground', element: <PlaygroundTab /> },
      { path: 'logs', element: <LogsTab /> },
      { path: 'settings', element: <SettingsTab /> },
      { path: 'config', element: <Navigate to="/settings" replace /> },
      { path: '*', element: <Navigate to="/overview" replace /> },
    ],
  },
]);
