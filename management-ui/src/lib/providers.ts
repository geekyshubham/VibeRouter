/* ============================================================================
   providers — one name, one line color and one mark per provider, and how each
   one is signed in to. Colors are tokens: --p-<line> and --on-p-<line>.
   Eight providers have a line of their own. Every other one uses `other`: do
   not add hues.
   ========================================================================== */

export type ProviderLine = 'claude' | 'codex' | 'kiro' | 'antigravity' | 'gemini' | 'cursor' | 'copilot' | 'grok' | 'other';

/** The fixed order of chart segments and legends. */
export const LINE_ORDER: readonly ProviderLine[] = ['claude', 'codex', 'kiro', 'antigravity', 'gemini', 'cursor', 'copilot', 'grok', 'other'];

export interface ProviderMeta {
  /** One id per provider, whatever spelling the backend used. */
  key: string;
  label: string;
  line: ProviderLine;
  /** One or two letters, for the tile of a provider without a logo. */
  short: string;
}

const own = (key: ProviderLine, label: string, short: string): ProviderMeta => ({ key, label, line: key, short });
const other = (key: string, label: string, short: string): ProviderMeta => ({ key, label, line: 'other', short });

const CLAUDE = own('claude', 'Claude', 'C');
const CODEX = own('codex', 'Codex', 'Cx');
const GEMINI = own('gemini', 'Gemini', 'G');
const GROK = own('grok', 'Grok', 'Gr');
const COPILOT = own('copilot', 'Copilot', 'Co');

const META: Record<string, ProviderMeta> = {
  claude: CLAUDE,
  codex: CODEX,
  gemini: GEMINI,
  copilot: COPILOT,
  grok: GROK,
  kiro: own('kiro', 'Kiro', 'Kr'),
  antigravity: own('antigravity', 'Antigravity', 'A'),
  cursor: own('cursor', 'Cursor', 'Cu'),
  vertex: { key: 'vertex', label: 'Vertex AI', line: 'gemini', short: 'V' },
  kimi: other('kimi', 'Kimi', 'Ki'),
  qwen: other('qwen', 'Qwen', 'Q'),
  zai: other('zai', 'Z.ai', 'Z'),
  codebuddy: other('codebuddy', 'CodeBuddy', 'Cb'),
  gitlab: other('gitlab', 'GitLab', 'Gl'),
  kilo: other('kilo', 'Kilo', 'Kl'),
  'opencode-go': other('opencode-go', 'OpenCode Go', 'Go'),
  openrouter: other('openrouter', 'OpenRouter', 'OR'),
  experientiallabs: other('experientiallabs', 'Experiential Labs', 'EL'),
  'openai-compat': other('openai-compat', 'OpenAI-compatible', 'OC'),
  // Ids the backend reports that name a provider above under another spelling.
  anthropic: CLAUDE,
  'gemini-cli': GEMINI,
  'github-copilot': COPILOT,
  xai: GROK,
  openai: { ...CODEX, label: 'OpenAI', short: 'O' },
  /** Every series that is not shown by name in a chart. */
  other: other('other', 'Other', '•'),
  unknown: other('unknown', 'Other', '•'),
};

const FALLBACK = other('unknown', 'Provider', '•');

/** Look up a provider by any id or name the backend uses. */
export function providerMeta(raw: string | undefined | null): ProviderMeta {
  if (!raw) return FALLBACK;
  const k = raw.toLowerCase().trim();
  if (META[k]) return META[k];

  // 1) Honor an explicit bracketed source prefix, e.g. "[Kiro] claude-sonnet" → kiro.
  const tag = k.match(/^\[([^\]]+)\]/)?.[1].trim();
  if (tag && META[tag]) return META[tag];

  // 2) Token-boundary match, longest keys first. Hyphens stay inside tokens so
  //    "claude-sonnet" does NOT match the bare 'claude' key and shadow the real
  //    provider (e.g. a Kiro-served model whose name embeds "claude").
  const tokens = k.split(/[^a-z0-9-]+/).filter(Boolean);
  for (const key of Object.keys(META).sort((a, b) => b.length - a.length)) {
    if (tokens.includes(key)) return META[key];
  }
  // A provider the user named: "my-gateway" reads as "My Gateway".
  const label = raw.trim().replace(/[-_]+/g, ' ').replace(/\b\p{Ll}/gu, (c) => c.toUpperCase());
  return { key: k, label, line: 'other', short: label.slice(0, 2) };
}

/** The provider's line color, for lines, stops and chart segments. */
export const providerColor = (raw: string | undefined | null) => `var(--p-${providerMeta(raw).line})`;

/** Sorts provider ids in the fixed chart order, then by name. */
export function byLineOrder(a: string, b: string): number {
  const [x, y] = [providerMeta(a), providerMeta(b)];
  return LINE_ORDER.indexOf(x.line) - LINE_ORDER.indexOf(y.line) || x.label.localeCompare(y.label);
}

/* --------------------------------------------------------- ADDING ACCOUNTS */

export interface KiroMethod {
  id: 'google' | 'github' | 'aws' | 'organization';
  label: string;
}

export interface AddProvider {
  /** The key of providerMeta. */
  id: string;
  label: string;
  /** What signs in, for the first step. */
  line: string;
  /** 'code': enter a code on the provider's page. 'link': open a link that comes back to this computer. */
  methods: readonly ('code' | 'link')[];
  /** GET, for a sign-in link: add ?is_webui=true. Answers { url, state }. */
  linkEndpoint?: string;
  /** What POST /oauth-callback calls the provider. */
  callbackName?: string;
  /** How to start a code: POST /device-sign-in, or a GET that answers { url, state, user_code, expires_at }. */
  codeEndpoint?: string;
  /** Kiro asks how the plan was bought. */
  kiroMethods?: readonly KiroMethod[];
  /** Gemini takes an optional ?project_id=. */
  takesProject?: boolean;
}

/** Every provider the console signs in to, in the order it offers them (console spec 4.4). */
export const ADD_PROVIDERS: readonly AddProvider[] = [
  { id: 'claude', label: 'Claude', line: 'Claude Pro, Max, Team or Enterprise', methods: ['link'], linkEndpoint: '/anthropic-auth-url', callbackName: 'claude' },
  { id: 'codex', label: 'Codex', line: 'ChatGPT account', methods: ['code', 'link'], linkEndpoint: '/codex-auth-url', callbackName: 'codex', codeEndpoint: '/device-sign-in' },
  {
    id: 'kiro',
    label: 'Kiro',
    line: 'Google, GitHub, AWS Builder ID or your organization',
    methods: ['code'],
    codeEndpoint: '/device-sign-in',
    kiroMethods: [
      { id: 'google', label: 'Google' },
      { id: 'github', label: 'GitHub' },
      { id: 'aws', label: 'AWS Builder ID' },
      { id: 'organization', label: 'Organization' },
    ],
  },
  { id: 'antigravity', label: 'Antigravity', line: 'Google account', methods: ['link'], linkEndpoint: '/antigravity-auth-url', callbackName: 'antigravity' },
  { id: 'gemini', label: 'Gemini', line: 'Google account', methods: ['link'], linkEndpoint: '/gemini-cli-auth-url', callbackName: 'gemini', takesProject: true },
  { id: 'grok', label: 'Grok', line: 'xAI account', methods: ['link'], linkEndpoint: '/xai-auth-url', callbackName: 'grok' },
  { id: 'kimi', label: 'Kimi', line: 'Kimi account', methods: ['code'], codeEndpoint: '/kimi-auth-url' },
];

/** The way to sign in to an account's provider again, if the console can. */
export function addProviderFor(provider: string | undefined | null): AddProvider | undefined {
  const { key } = providerMeta(provider);
  return ADD_PROVIDERS.find((p) => p.id === key);
}

/** Providers the console cannot sign in to. The Mac app can. */
export const OTHER_PROVIDERS = ['copilot', 'cursor', 'qwen', 'codebuddy', 'gitlab', 'kilo'];
