/* nav — the console's destinations, shared by the sidebar, the phone tab bar
   and the ⌘K palette. */
import Icon, { type IconType } from './icons';

export interface NavItem {
  to: string;
  label: string;
  hint: string;
  Glyph: IconType;
  keywords?: string;
}

/** The groups are told apart by space. Their names are for screen readers. */
export const NAV_GROUPS: { label: string; items: NavItem[] }[] = [
  {
    label: 'Accounts and usage',
    items: [
      { to: '/overview', label: 'Overview', hint: 'What needs attention, and where traffic goes', Glyph: Icon.Gauge, keywords: 'home dashboard status' },
      { to: '/accounts', label: 'Accounts', hint: 'Limits, sign-ins and forecast', Glyph: Icon.Users, keywords: 'oauth login providers credentials quota limits forecast' },
      { to: '/usage', label: 'Usage', hint: 'Spend, tokens and requests', Glyph: Icon.Chart, keywords: 'cost spend analytics tokens csv history' },
      { to: '/models', label: 'Models', hint: 'What is served, in what order, at what price', Glyph: Icon.Layers, keywords: 'priority failover fallback disable price' },
    ],
  },
  {
    label: 'Connect tools',
    items: [
      { to: '/tools', label: 'Tool setup', hint: 'Point your coding tools at VibeRouter', Glyph: Icon.Plug, keywords: 'connect claude code codex opencode factory gemini cursor config client' },
      { to: '/keys', label: 'API keys', hint: 'Access keys and provider keys', Glyph: Icon.Key, keywords: 'auth token secret bearer openrouter provider' },
      { to: '/playground', label: 'Playground', hint: 'Send a test request', Glyph: Icon.Message, keywords: 'chat test try prompt' },
    ],
  },
  {
    label: 'This installation',
    items: [
      { to: '/logs', label: 'Logs', hint: 'Proxy log and failed requests', Glyph: Icon.Terminal, keywords: 'errors debug trace' },
      { to: '/settings', label: 'Settings', hint: 'Routing, limits, privacy and theme', Glyph: Icon.Sliders, keywords: 'config proxy retry debug version help about theme' },
    ],
  },
];

export const NAV_ITEMS: NavItem[] = NAV_GROUPS.flatMap((g) => g.items);

/** The first four tabs on a phone. The fifth, More, opens the sidebar. */
export const TAB_ITEMS: NavItem[] = NAV_GROUPS[0].items;
