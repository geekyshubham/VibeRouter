/* Stop — one account on its provider's line. The shape says the state: a filled
   circle is ready, a diamond is at a limit, a hollow diamond is
   paused after a refusal, a square needs someone, a hollow
   circle is off. 12px on account rows, 10px in the route map. */
import type { CSSProperties } from 'react';
import { STATE_LABEL, type AccountState } from '../lib/health';
import { providerColor } from '../lib/providers';

interface Props {
  state: AccountState;
  provider: string | undefined | null;
  size?: 10 | 12;
  /** Leaves a gap of surface color around it, for a stop that stands on a line. */
  ring?: boolean;
  /** Set when the state is already written next to it. */
  decorative?: boolean;
}

export default function Stop({ state, provider, size = 12, ring, decorative }: Props) {
  return (
    <span
      className={`stop ${state} ${ring ? 'ring' : ''}`}
      style={{ '--p': providerColor(provider), '--size': `${size}px` } as CSSProperties}
      {...(decorative ? { 'aria-hidden': true } : { role: 'img', 'aria-label': STATE_LABEL[state] })}
    >
      <i />
    </span>
  );
}
