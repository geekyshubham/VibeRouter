/* ============================================================================
   models — which catalog model to offer first, the order of a list, and how a
   list price is written. A price that is not known stays "No price", never $0.
   ========================================================================== */
import { asArray } from './apiClient';
import { shortDay, updatedDay } from './usage';
import type { ModelCatalogEntry, ModelPrice, PriceRates, Pricing } from './types';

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

/** Families from A to Z, the newest version of each first: opus-5-6, opus-5-5, sonnet-5-6. */
export function byFamily(a: string, b: string): number {
  const family = (id: string) => id.replace(/[-.]?\d+/g, '');
  return family(a).localeCompare(family(b)) || newestFirst(a, b);
}

export const providersOf = (m: Pick<ModelCatalogEntry, 'providers'> | undefined) => asArray<string>(m?.providers);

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

/* ----------------------------------------------------------------- PRICES */

/** A list price per 1M tokens: "$4.00", "$0.075", "$0.0075", "Free", or "No price" when unknown. */
export function rate(value: number | undefined | null): string {
  if (value == null || Number.isNaN(value)) return 'No price';
  if (value === 0) return 'Free';
  if (value < 0.0001) return `$${value.toPrecision(2)}`;
  const decimals = String(Number(value.toFixed(4))).split('.')[1]?.length ?? 0;
  return `$${value.toFixed(Math.max(2, decimals))}`;
}

/** Where a price comes from and how old it is, as a sentence without its full stop. */
export function priceSource(pricing: Pricing, from: ModelPrice['from'] = 'feed'): string {
  if (from === 'free') return 'Free models cost nothing';
  if (from === 'builtin' || !pricing.updated_at) return `Prices that come with VibeRouter, checked ${shortDay(pricing.builtin_checked_on)}`;
  return `Prices from ${pricing.source.name}, updated ${updatedDay(pricing.updated_at)}`;
}

/** What a reply cost at list prices, or null when that cannot be told. `input` includes `cached`. */
export function listCost(price: ModelPrice | undefined, { input, cached, output }: { input: number; cached: number; output: number }): number | null {
  // Pictures have a rate of their own, and the reply does not say how many tokens they were.
  if (!price || price.image_output != null) return null;
  const tier = [...(price.tiers ?? [])].sort((a, b) => b.above_prompt_tokens - a.above_prompt_tokens).find((t) => input > t.above_prompt_tokens);
  const rates: PriceRates = tier ?? price;
  if (rates.input == null || rates.output == null) return null;
  return ((input - cached) * rates.input + cached * (rates.cache_read ?? rates.input) + output * rates.output) / 1_000_000;
}
