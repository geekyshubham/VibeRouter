/* timeZone — the browser's IANA zone, so "today" means the reader's day. */
export function timeZone(): string {
  return Intl.DateTimeFormat().resolvedOptions().timeZone || 'UTC';
}
