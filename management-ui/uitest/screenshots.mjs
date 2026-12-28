/* Screenshots of every page in both themes at desktop and phone width, from the
   built console and the pretend backend, and of the component gallery.
     node uitest/screenshots.mjs [folder] [scale] [page,page]
   scale is a fixture: normal, large, empty or pi. CONSOLE_DIST picks the build. */
import { mkdirSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { join } from 'node:path';
import { chromium } from 'playwright';
import { buildGallery } from './gallery/build.mjs';
import { Backend, DIST, ORIGIN, REMOTE_ORIGIN } from './mock.mjs';

const OUT = process.argv[2] ?? fileURLToPath(new URL('./shots', import.meta.url));
const SCALE = process.argv[3] ?? 'normal';
const only = process.argv[4]?.split(',');
const origin = SCALE === 'pi' ? REMOTE_ORIGIN : ORIGIN;
const PAGES = {
  overview: 'overview', accounts: 'accounts', add: 'accounts?add=1', usage: 'usage', models: 'models', tools: 'tools', keys: 'keys', playground: 'playground',
  logs: 'logs', failed: 'logs?view=failed', settings: 'settings',
};
const wants = (name) => !only || only.includes(name);
mkdirSync(OUT, { recursive: true });
if (wants('gallery')) await buildGallery(DIST);

const browser = await chromium.launch({ channel: 'chrome', headless: true });
async function shoot(theme, width) {
  const context = await browser.newContext({ viewport: { width, height: width < 900 ? 844 : 900 }, reducedMotion: 'reduce' });
  const api = new Backend({ scale: SCALE });
  api.accessKeys.push('example-access-key-000001');
  if (SCALE === 'normal') api.models = api.models.slice(0, 14);
  await api.attach(context);
  await context.addInitScript((t) => {
    localStorage.setItem('vr_theme', t);
    sessionStorage.setItem('vp_mgmt_key', 'vrs_test-session');
  }, theme);
  const page = await context.newPage();
  const save = (name, fullPage = true) => page.screenshot({ path: join(OUT, `${theme}-${width}-${name}.png`), fullPage });
  for (const [name, path] of Object.entries(PAGES).filter(([n]) => wants(n))) {
    await page.goto(`${origin}/management.html#/${path}`);
    await page.locator('.view').waitFor();
    if (name === 'playground' && api.models.length) {
      await page.getByRole('button', { name: 'Say hello in five words.' }).click();
      await page.getByText('Hello from the example model.').waitFor();
    }
    if (name === 'failed') {
      await page.locator('.failed-head').first().click();
      await page.locator('.failed-details').waitFor();
    }
    await page.waitForTimeout(400);
    // A sheet covers the window, not the page.
    await save(name, (await page.locator('.sheet').count()) === 0);
  }
  if (wants('menu') && width < 900) {
    await page.goto(`${origin}/management.html#/overview`);
    await page.getByRole('button', { name: 'Open navigation' }).click();
    await page.waitForTimeout(300);
    await save('menu', false);
  }
  if (wants('palette')) {
    await page.goto(`${origin}/management.html#/overview`);
    await page.locator('.view').waitFor();
    await page.waitForTimeout(300);
    await page.keyboard.press('Control+k');
    await page.waitForTimeout(200);
    await save('palette', false);
  }
  if (wants('gallery')) {
    await page.goto(`${origin}/gallery.html`);
    await page.locator('.view').waitFor();
    await page.waitForTimeout(400);
    await save('gallery');
    await page.getByRole('button', { name: 'More for this table' }).click();
    await page.waitForTimeout(200);
    await save('gallery-menu', false);
    await page.keyboard.press('Escape');
    await page.getByRole('button', { name: 'Open the sheet' }).click();
    await page.waitForTimeout(300);
    await save('gallery-sheet', false);
  }
  // The two screens before signing in.
  if (wants('sign-in')) {
    await context.addInitScript(() => sessionStorage.clear());
    await page.goto(`${origin}/management.html`);
    await page.locator('.gate-card h1').waitFor();
    await save('sign-in');
    api.override.set('GET /auth-mode', { abort: true });
    await page.reload();
    await page.getByText('The proxy is not running').waitFor();
    await save('not-running');
  }
  await context.close();
}
await Promise.all(['light', 'dark'].flatMap((theme) => [1360, 390].map((width) => shoot(theme, width))));
await browser.close();
