/* search — word search: every word must match, in any order. "opus 5.5",
   "5-5 opus" and "claude opus" all find claude-opus-5-5. */

const words = (text: string) =>
  text
    .toLowerCase()
    .split(/[^\p{L}\p{N}]+/u)
    .filter(Boolean);

export function matchesWords(query: string, ...fields: (string | undefined | null)[]): boolean {
  const wanted = words(query);
  if (wanted.length === 0) return true;
  const have = words(fields.filter(Boolean).join(' '));
  const joined = have.join('');
  // Short terms ("5") only match the start of a word, or they would match almost everything.
  return wanted.every((w) => have.some((h) => h.startsWith(w)) || (w.length > 2 && joined.includes(w)));
}
