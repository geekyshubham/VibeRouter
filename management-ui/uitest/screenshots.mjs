/* Screenshots of every page in both themes at desktop and phone width, from the
   built console and the pretend backend. Usage: node uitest/screenshots.mjs [folder] */
import { mkdirSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { join } from 'node:path';
import { chromium } from 'playwright';
import { Backend, ORIGIN } from './mock.mjs';

const OUT = process.argv[2] ?? fileURLToPath(new URL('./shots', import.meta.url));
const PAGES = { overview: 'overview', playground: 'playground', tools: 'tools', accounts: 'accounts?add=1', models: 'models', keys: 'keys', logs: 'logs', failed: 'logs?view=failed', settings: 'settings' };
mkdirSync(OUT, { recursive: true });

const browser = await chromium.launch({ channel: 'chrome', headless: true });
async function shoot(theme, width) {
  const context = await browser.newContext({ viewport: { width, height: 900 }, reducedMotion: 'reduce' });
  const api = new Backend();
  api.accessKeys.push('example-access-key-000001');
  api.models = api.models.slice(0, 14);
  await api.attach(context);
  await context.addInitScript((t) => {
    localStorage.setItem('vr_theme', t);
    sessionStorage.setItem('vp_mgmt_key', 'vrs_test-session');
  }, theme);
  const page = await context.newPage();
  const save = (name) => page.screenshot({ path: join(OUT, `${theme}-${width}-${name}.png`), fullPage: true });
  for (const [name, path] of Object.entries(PAGES)) {
    await page.goto(`${ORIGIN}/management.html#/${path}`);
    await page.locator('.view').waitFor();
    if (name === 'playground') {
      await page.getByRole('button', { name: 'Say hello in five words.' }).click();
      await page.getByText('Hello from the example model.').waitFor();
    }
    if (name === 'failed') {
      await page.locator('.failed-head').first().click();
      await page.locator('.failed-details').waitFor();
    }
    await page.waitForTimeout(500);
    await save(name);
  }
  if (width < 900) {
    await page.getByRole('button', { name: 'Open navigation' }).click();
    await page.waitForTimeout(300);
    await page.screenshot({ path: join(OUT, `${theme}-${width}-menu.png`) });
  }
  // The two screens before signing in.
  await context.addInitScript(() => sessionStorage.clear());
  await page.reload();
  await page.locator('.gate-card h1').waitFor();
  await save('sign-in');
  api.override.set('GET /auth-mode', { abort: true });
  await page.reload();
  await page.getByText('The proxy is not running').waitFor();
  await save('not-running');
  await context.close();
}
await Promise.all(['light', 'dark'].flatMap((theme) => [1360, 390].map((width) => shoot(theme, width))));
await browser.close();
