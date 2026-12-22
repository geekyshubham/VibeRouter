/* ============================================================================
   providers — provider display metadata, and where each one is added. Colors map to the --p-* CSS tint
   tokens (see styles/app.css). Used to tint swatches/logos across tabs.
   ========================================================================== */

export interface ProviderMeta {
  key: string;
  label: string;
  /** CSS var holding the brand tint. */
  tintVar: string;
  /** Single-letter/short logo text when no SVG is available. */
  short: string;
}

const META: Record<string, ProviderMeta> = {
  claude: { key: 'claude', label: 'Claude', tintVar: '--p-claude', short: 'C' },
  codex: { key: 'codex', label: 'Codex', tintVar: '--p-codex', short: 'Cx' },
  gemini: { key: 'gemini', label: 'Gemini', tintVar: '--p-gemini', short: 'G' },
  copilot: { key: 'copilot', label: 'Copilot', tintVar: '--p-copilot', short: 'Co' },
  antigravity: { key: 'antigravity', label: 'Antigravity', tintVar: '--p-antigravity', short: 'A' },
  kimi: { key: 'kimi', label: 'Kimi', tintVar: '--p-kimi', short: 'Ki' },
  kiro: { key: 'kiro', label: 'Kiro', tintVar: '--p-kiro', short: 'Kr' },
  grok: { key: 'grok', label: 'Grok', tintVar: '--p-grok', short: 'Gr' },
  qwen: { key: 'qwen', label: 'Qwen', tintVar: '--p-qwen', short: 'Q' },
  zai: { key: 'zai', label: 'Z.ai', tintVar: '--p-zai', short: 'Z' },
  cursor: { key: 'cursor', label: 'Cursor', tintVar: '--p-cursor', short: 'Cu' },
  codebuddy: { key: 'codebuddy', label: 'CodeBuddy', tintVar: '--p-codebuddy', short: 'Cb' },
  gitlab: { key: 'gitlab', label: 'GitLab', tintVar: '--p-gitlab', short: 'Gl' },
  kilo: { key: 'kilo', label: 'Kilo', tintVar: '--p-kilo', short: 'Kl' },
  vertex: { key: 'vertex', label: 'Vertex AI', tintVar: '--p-gemini', short: 'V' },
  'opencode-go': { key: 'opencode-go', label: 'OpenCode Go', tintVar: '--p-opencode', short: 'Go' },
  openrouter: { key: 'openrouter', label: 'OpenRouter', tintVar: '--p-compat', short: 'OR' },
  experientiallabs: { key: 'experientiallabs', label: 'Experiential Labs', tintVar: '--p-experiential', short: 'EL' },
  // Ids the backend reports that name a provider above under another spelling.
  'github-copilot': { key: 'copilot', label: 'GitHub Copilot', tintVar: '--p-copilot', short: 'Co' },
  xai: { key: 'grok', label: 'xAI Grok', tintVar: '--p-grok', short: 'x' },
  openai: { key: 'codex', label: 'OpenAI', tintVar: '--p-codex', short: 'O' },
  'openai-compat': { key: 'openai-compat', label: 'OpenAI-compatible', tintVar: '--p-compat', short: 'OC' },
  unknown: { key: 'unknown', label: 'Other', tintVar: '--accent', short: '•' },
};

const FALLBACK: ProviderMeta = {
  key: 'unknown',
  label: 'Provider',
  tintVar: '--accent',
  short: '•',
};

/** Look up provider metadata by a loose key (case-insensitive, token aware). */
export function providerMeta(raw: string | undefined | null): ProviderMeta {
  if (!raw) return FALLBACK;
  const k = raw.toLowerCase().trim();
  if (META[k]) return META[k];

  // 1) Honor an explicit bracketed source prefix, e.g. "[Kiro] claude-sonnet" → kiro.
  const bracket = k.match(/^\[([^\]]+)\]/);
  if (bracket) {
    const tag = bracket[1].trim();
    if (META[tag]) return META[tag];
  }

  // 2) Token-boundary match, longest keys first. Hyphens stay inside tokens so
  //    "claude-sonnet" does NOT match the bare 'claude' key and shadow the real
  //    provider (e.g. a Kiro-served model whose name embeds "claude").
  const tokens = k.split(/[^a-z0-9-]+/).filter(Boolean);
  for (const key of Object.keys(META).sort((a, b) => b.length - a.length)) {
    if (tokens.includes(key)) return META[key];
  }
  // A provider the user named: "my-gateway" reads as "My Gateway".
  const label = raw.trim().replace(/[-_]+/g, ' ').replace(/\b\p{Ll}/gu, (c) => c.toUpperCase());
  return { ...FALLBACK, label, short: label.slice(0, 2) };
}

/** CSS color value for a provider's tint (resolves the var at call sites). */
export function providerTint(raw: string | undefined | null): string {
  return `var(${providerMeta(raw).tintVar})`;
}

/* --------------------------------------------------------- ADDING ACCOUNTS */

export interface SignInProvider {
  /** The provider name the backend uses in /oauth-callback. */
  id: string;
  label: string;
  endpoint: string;
  note: string;
}

/** Providers the console can sign in to by itself. */
export const SIGN_IN_PROVIDERS: SignInProvider[] = [
  { id: 'antigravity', label: 'Antigravity', endpoint: '/antigravity-auth-url', note: 'Personal Google or Workspace team account' },
  { id: 'claude', label: 'Claude', endpoint: '/anthropic-auth-url', note: 'Claude Pro or Max' },
  { id: 'codex', label: 'Codex', endpoint: '/codex-auth-url', note: 'ChatGPT account' },
  { id: 'grok', label: 'xAI Grok', endpoint: '/xai-auth-url', note: 'xAI account' },
];

/** Providers added in the Mac app: they read another app's login or need a pasted key. */
export const APP_PROVIDERS = ['gemini', 'github-copilot', 'kiro', 'cursor', 'kimi', 'zai', 'qwen', 'opencode-go', 'codebuddy', 'gitlab', 'kilo'];

/** The console sign-in for an account's provider, if there is one. */
export function signInFor(provider: string | undefined | null): SignInProvider | undefined {
  const { key } = providerMeta(provider);
  return SIGN_IN_PROVIDERS.find((p) => p.id === key);
}
