/* ============================================================================
   ProviderLogo — a provider's mark in its brand color (.plogo). Uses the same
   icon-*.png shapes and tints as the Mac app, so both show the same marks.
   Providers without a shipped icon get tinted initials.
   ========================================================================== */
import type { CSSProperties } from 'react';
import { providerMeta } from '../lib/providers';

import iconAntigravity from '../assets/providers/icon-antigravity.png';
import iconClaude from '../assets/providers/icon-claude.png';
import iconCodex from '../assets/providers/icon-codex.png';
import iconCopilot from '../assets/providers/icon-copilot.png';
import iconGemini from '../assets/providers/icon-gemini.png';
import iconGrok from '../assets/providers/icon-grok.png';
import iconKiro from '../assets/providers/icon-kiro.png';
import iconQwen from '../assets/providers/icon-qwen.png';
import iconZai from '../assets/providers/icon-zai.png';

// Provider key → brand icon. Keys match providers.ts. Missing → initials.
const ICONS: Record<string, string> = {
  antigravity: iconAntigravity,
  claude: iconClaude,
  codex: iconCodex,
  copilot: iconCopilot,
  gemini: iconGemini,
  vertex: iconGemini, // Vertex serves Gemini models — reuse the Gemini mark.
  grok: iconGrok,
  kiro: iconKiro,
  qwen: iconQwen,
  zai: iconZai,
};

export default function ProviderLogo({ provider, size = 20 }: { provider: string | undefined | null; size?: number }) {
  const meta = providerMeta(provider);
  const tint = `var(${meta.tintVar})`;
  const icon = ICONS[meta.key];

  return icon ? (
    <div className="plogo" style={{ width: size, height: size, color: tint }} title={meta.label} aria-hidden>
      <i style={{ width: size, height: size, '--mark': `url("${icon}")` } as CSSProperties} />
    </div>
  ) : (
    <div
      className="plogo text"
      style={{ width: size, height: size, background: `color-mix(in oklch, ${tint} 24%, transparent)`, fontSize: size < 20 ? 9 : undefined }}
      title={meta.label}
      aria-hidden
    >
      {meta.short}
    </div>
  );
}
