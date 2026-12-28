/* ============================================================================
   harness — what every test file uses. A file in tests/ only calls test():
     import { test, show, seen } from '../harness.mjs';
     test('name', async ({ page, api, context }) => { … }, { scale: 'large' });
   `api` is the pretend backend (mock.mjs): change its data, read its `writes`.
   Options:
     scale     'large', 'empty' or 'pi' (fixtures.mjs)
     old       a backend without the new endpoints: they answer 404
     viewport  { width, height }; 1360 x 900 when left out
     origin    REMOTE_ORIGIN opens the console as from another device
     touch     a touch screen
     motion    keeps animations; tests otherwise ask for reduced motion
     gallery   uses /gallery.html, the page of components (gallery/main.tsx)
     signedIn  false starts at the sign-in screen
   ========================================================================== */
import assert from 'node:assert/strict';
import { ORIGIN } from './mock.mjs';

export { APP_KEY, CLIENT, MGMT_KEY, ORIGIN, REMOTE_ORIGIN, localDay } from './mock.mjs';

export const tests = [];
export const test = (name, run, options = {}) => tests.push({ name, run, options });

export const PAGES = ['overview', 'accounts', 'usage', 'models', 'tools', 'keys', 'playground', 'logs', 'logs?view=failed', 'settings'];
export const PHONE = { width: 390, height: 844 };

export const eventually = async (check, what, ms = 15_000) => {
  const end = Date.now() + ms;
  for (;;) {
    if (await check()) return;
    if (Date.now() > end) assert.fail(`timed out waiting for: ${what}`);
    await new Promise((r) => setTimeout(r, 50));
  }
};
export const seen = (locator) => locator.first().waitFor({ timeout: 15_000 });
export const toast = (page, text) => seen(page.locator('.toast', { hasText: text }));
/** What has keyboard focus: its label, else its tag. */
export const focused = (page) => page.evaluate(() => document.activeElement?.getAttribute('aria-label') ?? document.activeElement?.tagName);
/** Opens a page of the console: 'accounts?add=1'. */
export const show = async (page, path, origin = ORIGIN) => {
  await page.goto(`${origin}/management.html#/${path}`);
  await seen(page.locator('.view'));
};
/** Waits until what was opened has loaded and stands still. A page still fading in has no contrast. */
export const settled = async (page, ms = 300) => {
  await page.waitForTimeout(ms);
  await eventually(
    () => page.evaluate(() => document.getAnimations().every((a) => a.playState === 'finished' || a.effect?.getComputedTiming().iterations === Infinity)),
    'the animations to end',
  );
};
export const copied = (page) => page.evaluate(() => navigator.clipboard.readText());
