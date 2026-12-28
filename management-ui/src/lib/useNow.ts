/* useNow — one shared clock per interval, so countdowns move without fetching
   and every one of them moves together. It stops while the tab is hidden and
   catches up when it is seen again. */
import { useSyncExternalStore } from 'react';

interface Clock {
  now: number;
  listeners: Set<() => void>;
  timer?: ReturnType<typeof setInterval>;
}
const clocks = new Map<number, Clock>();

function tick(clock: Clock) {
  if (document.hidden) return;
  clock.now = Date.now();
  clock.listeners.forEach((fn) => fn());
}
document.addEventListener('visibilitychange', () => clocks.forEach(tick));

function clockFor(interval: number): Clock {
  let clock = clocks.get(interval);
  if (!clock) clocks.set(interval, (clock = { now: Date.now(), listeners: new Set() }));
  return clock;
}

/** The time in milliseconds, again every `interval`. */
export function useNow(interval = 60_000): number {
  const clock = clockFor(interval);
  return useSyncExternalStore(
    (fn) => {
      if (clock.listeners.size === 0) {
        clock.timer = setInterval(() => tick(clock), interval);
        // Nothing listened for a while, so the last reading may be old.
        if (Date.now() - clock.now > interval) queueMicrotask(() => tick(clock));
      }
      clock.listeners.add(fn);
      return () => {
        clock.listeners.delete(fn);
        if (clock.listeners.size === 0) clearInterval(clock.timer);
      };
    },
    () => clock.now,
  );
}
