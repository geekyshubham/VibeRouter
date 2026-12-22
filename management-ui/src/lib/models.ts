/* models — which catalog model to offer first. */
import type { ModelCatalogEntry } from './types';

/** Everyday models, in the order they are offered. Patterns, so new versions need no change here. */
const FAMILIES = [/^claude-sonnet/, /^gpt-\d/, /^gemini-.*flash/, /^kiro\/claude-sonnet/, /^grok-\d/, /^glm-\d/];

/** Version numbers in an ID, without dates such as 20250514. */
const version = (id: string) => (id.match(/\d+/g) ?? []).filter((n) => n.length < 6).map(Number);

function newestFirst(a: string, b: string): number {
  const [x, y] = [version(a), version(b)];
  for (let i = 0; i < Math.max(x.length, y.length); i++) {
    const d = (y[i] ?? 0) - (x[i] ?? 0);
    if (d) return d;
  }
  return a.length - b.length || a.localeCompare(b);
}

/** The newest everyday model that an account can answer for now. */
export function defaultModel(models: ModelCatalogEntry[]): string {
  const served = models.filter((m) => !m.disabled);
  const ready = served.filter((m) => m.available > 0);
  for (const family of FAMILIES) {
    const best = ready.map((m) => m.id).filter((id) => family.test(id)).sort(newestFirst)[0];
    if (best) return best;
  }
  return (ready[0] ?? served[0])?.id ?? '';
}
