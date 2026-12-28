/* useSize — the width and height of an element, kept up to date. Zero until it is on screen. */
import { useCallback, useState } from 'react';

export function useSize<T extends HTMLElement>(): [ref: (el: T | null) => void, size: { width: number; height: number }] {
  const [size, setSize] = useState({ width: 0, height: 0 });
  const [observer] = useState(
    () =>
      new ResizeObserver(([entry]) => {
        const { width, height } = entry.contentRect;
        setSize((s) => (s.width === width && s.height === height ? s : { width, height }));
      }),
  );
  const ref = useCallback(
    (el: T | null) => {
      observer.disconnect();
      if (el) observer.observe(el);
    },
    [observer],
  );
  return [ref, size];
}
