/* ============================================================================
   privacy — "Hide email addresses" (this browser only) and accountName(), the
   only way any page prints an account.
   In a component use useAccountName(), or the `name` of useAccounts(): both draw
   again when the setting changes. accountName() is for toasts and dialogs.
   ========================================================================== */
import { useCallback, useSyncExternalStore } from 'react';
import type { AuthFile } from './types';

const KEY = 'vr_hide_email';
const listeners = new Set<() => void>();

function read(): boolean {
  try {
    return localStorage.getItem(KEY) === '1';
  } catch {
    return false;
  }
}
let hidden = read();

export function setHideEmail(next: boolean): void {
  hidden = next;
  try {
    if (next) localStorage.setItem(KEY, '1');
    else localStorage.removeItem(KEY);
  } catch {
    /* storage unavailable: the choice lasts until the page closes */
  }
  listeners.forEach((fn) => fn());
}

export function useHideEmail(): [hidden: boolean, setHidden: (next: boolean) => void] {
  const value = useSyncExternalStore(
    (fn) => {
      listeners.add(fn);
      return () => listeners.delete(fn);
    },
    () => hidden,
  );
  return [value, setHideEmail];
}

/** "sam@example.com" → "sa•••@e•••", anywhere in a text. */
const maskEmails = (text: string) => text.replace(/([^\s@<>"]{1,2})[^\s@<>"]*@([^\s@<>"])[^\s@<>"]*/g, '$1•••@$2•••');

/** Masks the addresses in any text when the setting is on, for example a file name. */
export const privateText = (text: string) => (hidden ? maskEmails(text) : text);

type Named = Pick<AuthFile, 'name'> & Partial<Pick<AuthFile, 'nickname' | 'email' | 'label'>>;

/** Nickname, else email, else label, else the file name without .json. */
export function accountName(file: Named): string {
  return privateText(file.nickname?.trim() || file.email?.trim() || file.label?.trim() || file.name.replace(/\.json$/i, ''));
}

/** accountName for components: the returned function changes when the setting does. */
export function useAccountName(): (file: Named) => string {
  const [value] = useHideEmail();
  // eslint-disable-next-line react-hooks/exhaustive-deps -- accountName reads the setting itself
  return useCallback((file: Named) => accountName(file), [value]);
}
