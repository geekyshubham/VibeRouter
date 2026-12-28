/* BrandMark — VibeRouter's mark, three tracks joining into one, on the only
   violet tile in the console. 28 in the sidebar, 24 on phones, 40 before signing in. */
import type { CSSProperties } from 'react';
import glyphUrl from '../assets/glyph.png';

export default function BrandMark({ size = 28 }: { size?: 24 | 28 | 40 }) {
  return (
    <span className="brand-mark" style={{ '--size': `${size}px` } as CSSProperties} aria-hidden>
      <img src={glyphUrl} alt="" />
    </span>
  );
}
