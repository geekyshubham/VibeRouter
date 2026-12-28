/* MiddleName — a name on one line. A long one loses its middle, not its end:
   two addresses of one company often differ only there. */
import { useMemo } from 'react';
import { useSize } from '../../lib/useSize';

const TAIL = 12;
let canvas: CanvasRenderingContext2D | null = null;

/** The longest "start…end" that fits, in the font of account names. */
function shorten(name: string, width: number): string {
  canvas ??= document.createElement('canvas').getContext('2d');
  if (!canvas || !width) return name;
  canvas.font = `500 14px ${getComputedStyle(document.body).fontFamily}`;
  const fits = (text: string) => canvas!.measureText(text).width <= width - 1;
  if (fits(name)) return name;
  const letters = [...name];
  // "….com" would read as four dots.
  const end = letters.slice(-TAIL).join('').replace(/^[^\p{L}\p{N}]+/u, '');
  let [low, high] = [1, letters.length - TAIL];
  while (low < high) {
    const middle = Math.ceil((low + high) / 2);
    if (fits(`${letters.slice(0, middle).join('')}…${end}`)) low = middle;
    else high = middle - 1;
  }
  return `${letters.slice(0, low).join('').replace(/[^\p{L}\p{N}]+$/u, '')}…${end}`;
}

export default function MiddleName({ children: name }: { children: string }) {
  const [ref, { width }] = useSize<HTMLSpanElement>();
  const shown = useMemo(() => (name.length > 16 ? shorten(name, width) : name), [name, width]);
  return (
    <span className="mid-name" ref={ref} title={shown === name ? undefined : name}>
      {shown === name ? (
        name
      ) : (
        <>
          <span aria-hidden>{shown}</span>
          <span className="sr-only">{name}</span>
        </>
      )}
    </span>
  );
}
