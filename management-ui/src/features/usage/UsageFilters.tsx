/* UsageFilters — which days, and whose requests. Everything it changes is in
   the address, so a reload or a shared link shows the same page. */
import Icon from '../../lib/icons';
import { shiftDay, todayKey } from '../../lib/format';
import type { UsageSource } from '../../lib/types';
import { MAX_DAYS, PERIODS, rangeTitle, type Period, type Range } from '../../lib/usage';
import Segmented from '../../components/Segmented';

const SOURCES = [
  { id: 'router', label: 'Through VibeRouter' },
  { id: 'device', label: 'All tools on this Mac' },
] as const;

interface Props {
  range: Range & { period: Period };
  /** The first day with anything recorded. */
  firstDay?: string;
  source: UsageSource;
  /** Both histories have data, so there is a choice. */
  choice: boolean;
  onPeriod: (period: Period) => void;
  onRange: (range: Range) => void;
  onSource: (source: UsageSource) => void;
}

export default function UsageFilters({ range, firstDay, source, choice, onPeriod, onRange, onSource }: Props) {
  const today = todayKey();
  const { period, from, to } = range;
  const step = (days: number) => {
    const day = shiftDay(from, days);
    if (day === today) onPeriod('today');
    else onRange({ from: day, to: day });
  };
  const oldest = firstDay && firstDay < today ? firstDay : undefined;

  return (
    <div className="usage-filters">
      <div className="toolbar">
        <Segmented label="Usage period" value={period} options={PERIODS} onChange={onPeriod} />
        {from === to && (
          <div className="day-step" role="group" aria-label="Day">
            <button type="button" className="icon-btn" aria-label="Previous day" data-tip="Previous day" disabled={!oldest || from <= oldest} onClick={() => step(-1)}>
              <Icon.ChevronLeft />
            </button>
            {period === 'custom' && <span aria-live="polite">{rangeTitle(range)}</span>}
            <button type="button" className="icon-btn" aria-label="Next day" data-tip="Next day" disabled={from >= today} onClick={() => step(1)}>
              <Icon.ChevronRight />
            </button>
          </div>
        )}
        {period === 'custom' && (
          <div className="day-range" role="group" aria-label="Days">
            <input
              className="inp"
              type="date"
              aria-label="From"
              value={from}
              min={shiftDay(to, 1 - MAX_DAYS)}
              max={to}
              onChange={(e) => e.target.value && e.target.value <= to && onRange({ from: e.target.value, to })}
            />
            <span>to</span>
            <input className="inp" type="date" aria-label="To" value={to} min={from} max={today} onChange={(e) => e.target.value && e.target.value >= from && e.target.value <= today && onRange({ from, to: e.target.value })} />
          </div>
        )}
      </div>
      {choice && (
        <div className="usage-source">
          <Segmented label="Whose requests" value={source} options={SOURCES} onChange={onSource} />
          <p>These overlap, so they are never added together.</p>
        </div>
      )}
    </div>
  );
}
