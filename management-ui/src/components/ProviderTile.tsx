/* ============================================================================
   ProviderTile — a provider's mark, cut out of a solid tile in its line color.
   The shapes are the ones the Mac app ships. A provider without a shape gets
   letters on a quieter gray tile, which reads as "no logo", not as broken.
   A tile never stands alone: write the provider's or model's name next to it.
   20 in tables, 24 in rows, 32 in group and sheet headers.
   ========================================================================== */
import type { CSSProperties } from 'react';
import { providerMeta } from '../lib/providers';

import antigravity from '../assets/providers/icon-antigravity.png';
import claude from '../assets/providers/icon-claude.png';
import codex from '../assets/providers/icon-codex.png';
import copilot from '../assets/providers/icon-copilot.png';
import gemini from '../assets/providers/icon-gemini.png';
import grok from '../assets/providers/icon-grok.png';
import kiro from '../assets/providers/icon-kiro.png';
import qwen from '../assets/providers/icon-qwen.png';
import zai from '../assets/providers/icon-zai.png';

/** By provider key: the shape, and a factor that makes all of them look the same size. */
const MARKS: Record<string, [url: string, optical: number]> = {
  claude: [claude, 0.96],
  codex: [codex, 1],
  copilot: [copilot, 1.04],
  gemini: [gemini, 1.08],
  vertex: [gemini, 1.08], // Vertex serves Gemini models.
  antigravity: [antigravity, 0.98],
  grok: [grok, 1],
  kiro: [kiro, 0.96],
  qwen: [qwen, 1],
  zai: [zai, 1.06],
};

export default function ProviderTile({ provider, size = 24 }: { provider: string | undefined | null; size?: 20 | 24 | 32 }) {
  const meta = providerMeta(provider);
  const mark = MARKS[meta.key];
  const vars = {
    '--size': `${size}px`,
    '--tile': mark ? `var(--p-${meta.line})` : 'var(--mono-tile)',
    '--on-tile': mark ? `var(--on-p-${meta.line})` : 'var(--ink)',
  };
  return (
    <span className="tile" data-provider={meta.key} style={vars as CSSProperties} aria-hidden>
      {mark ? <i style={{ '--mark': `url("${mark[0]}")`, '--optical': mark[1] } as CSSProperties} /> : meta.short}
    </span>
  );
}
