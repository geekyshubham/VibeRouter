/* Meter — how much of a limit is used. Always "used", never "left", and always
   with the number written. Gray under 80%, amber from there, red from 95%.
     <Meter label="5-hour" used={91.2} note="Runs out about 3:05 PM" />
   LimitMeter takes a window of GET /quota and works the texts out. */
import { hasReset, percent, toneOf, usedText, windowNote, windowTime, type Tone } from '../lib/quota';
import { absolute } from '../lib/format';
import { useNow } from '../lib/useNow';
import type { QuotaWindow } from '../lib/types';

interface Props {
  label: string;
  /** 0 to 100; null draws an empty track and a dash. */
  used: number | null;
  /** The line under the bar. */
  note?: string;
  /** The exact time behind the note. */
  noteTitle?: string;
  /** Worked out from `used` when left out. */
  tone?: Tone;
  /** Replaces "91% used": "3,880 of 10,000". */
  amount?: string;
}

export default function Meter({ label, used, note, noteTitle, tone, amount }: Props) {
  const text = amount ?? (used == null ? '—' : `${percent(used)} used`);
  const width = used == null ? 0 : Math.max(0, Math.min(100, used));
  return (
    <div className="meter">
      <div className="meter-head">
        <span className="meter-label">{label}</span>
        <span className="meter-used">{text}</span>
      </div>
      <div
        className="meter-track"
        role="meter"
        aria-label={label}
        aria-valuemin={0}
        aria-valuemax={100}
        aria-valuenow={Math.round(width)}
        aria-valuetext={used == null ? 'Not known' : [text, note && note[0].toLowerCase() + note.slice(1)].filter(Boolean).join(', ')}
      >
        <i data-tone={tone ?? toneOf(width)} style={{ width: `${width}%` }} />
      </div>
      {note && (
        <div className="meter-note" title={noteTitle}>
          {note}
        </div>
      )}
    </div>
  );
}

/** A meter for one window of GET /quota. */
export function LimitMeter({ window: w, label }: { window: QuotaWindow; label?: string }) {
  const now = useNow();
  const reset = hasReset(w, now);
  // After a reset the old number is no longer true, and the new one is not known yet.
  return <Meter label={label ?? w.label} used={reset ? null : w.used_percent} amount={reset ? '—' : usedText(w)} note={windowNote(w, now)} noteTitle={absolute(windowTime(w))} />;
}
