/* CopyButton — copies a value; the icon turns into a check for a moment.
   `text` shows a word instead of an icon, for the main thing to copy on a page. */
import { useEffect, useRef, useState } from 'react';
import Icon from '../lib/icons';
import { useCopy } from '../lib/useCopy';

interface Props {
  value: string;
  /** What it copies: "Copy OpenAI address". */
  label: string;
  toastText?: string;
  /** "Copy", "Copy link". */
  text?: string;
  /** Classes for the button with text. */
  className?: string;
}

export default function CopyButton({ value, label, toastText, text, className = 'btn btn-glass btn-sm' }: Props) {
  const copy = useCopy();
  const [done, setDone] = useState(false);
  const timer = useRef<ReturnType<typeof setTimeout>>();
  useEffect(() => () => clearTimeout(timer.current), []);
  return (
    <button
      type="button"
      className={`${text ? className : 'icon-btn'} ${done ? 'copied' : ''}`}
      aria-label={label}
      data-tip={text ? undefined : label}
      onClick={async () => {
        if (await copy(value, toastText)) {
          setDone(true);
          clearTimeout(timer.current);
          timer.current = setTimeout(() => setDone(false), 1400);
        }
      }}
    >
      {done ? <Icon.Check /> : <Icon.Copy />}
      {text}
    </button>
  );
}
