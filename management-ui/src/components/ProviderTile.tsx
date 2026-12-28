/* ============================================================================
   Tiles — a logo cut out of a solid tile (lib/logos.ts).
     <ProviderTile provider="kiro" />            who serves it
     <ModelTile id="kiro/claude-opus-5.5" … />   who made it, or who serves it
                                                 when the id does not say
   A provider the owner named has no logo: it gets letters on a quieter tile,
   which reads as "no logo", not as broken. A tile never stands alone: write the
   provider's or model's name next to it.
   20 in tables, 24 in rows, 32 in group and sheet headers.
   ========================================================================== */
import type { CSSProperties } from 'react';
import { logoOf, makerOf } from '../lib/logos';
import { providersOf } from '../lib/models';
import { providerMeta } from '../lib/providers';
import type { ModelCatalogEntry } from '../lib/types';

type Size = 16 | 20 | 24 | 32;

export default function ProviderTile({ provider, size = 24 }: { provider: string | undefined | null; size?: Size }) {
  const { key, short } = providerMeta(provider);
  const logo = logoOf(key);
  const vars = {
    '--size': `${size}px`,
    '--tile': logo ? logo.tile : 'var(--mono-tile)',
    '--on-tile': logo ? logo.mark : 'var(--ink)',
  };
  return (
    <span className="tile" data-provider={key} style={vars as CSSProperties} aria-hidden>
      {logo ? <i style={{ '--mark': `url("${logo.url}")`, '--optical': logo.optical } as CSSProperties} /> : short}
    </span>
  );
}

export function ModelTile({ model, size = 20 }: { model: Pick<ModelCatalogEntry, 'id' | 'providers'>; size?: Size }) {
  return <ProviderTile provider={makerOf(model.id) ?? providersOf(model)[0]} size={size} />;
}
