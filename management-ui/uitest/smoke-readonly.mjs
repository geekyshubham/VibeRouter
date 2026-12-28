/* Read-only smoke test against a running backend: the installed one (:8318) or the throwaway one of scripts/test-console.sh.
   NO mutations: every request that is not a GET is aborted. Just load, log in if needed, visit every page in both
   themes, assert render + no crash. Safe to run against real user data. */
import { chromium } from 'playwright';

const BASE = process.argv[3] || 'http://127.0.0.1:8318';
const KEY = process.argv[2] || '';
const out = [];
const rec = (n, ok, d = '') => {
  out.push({ n, ok });
  console.log(`${ok ? 'PASS' : 'FAIL'}  ${n}${d ? ' — ' + d : ''}`);
};

const pageErrors = [];
const browser = await chromium.launch({ channel: 'chrome', headless: true });
const page = await browser.newPage({ viewport: { width: 1360, height: 900 } });
await page.route('**/*', (route) => (route.request().method() === 'GET' ? route.continue() : route.abort()));
page.on('pageerror', (e) => pageErrors.push(String(e)));

await page.goto(`${BASE}/management.html`, { waitUntil: 'load', timeout: 15000 });
rec('page loads', true, await page.title());
await page.waitForSelector('.gate-card, .app', { timeout: 8000 });
if (await page.$('#mgmt-key')) {
  // Beside a desktop app the key is the second way in, so it is folded away.
  const fold = page.locator('summary:has-text("Use the management key")');
  if (await fold.count()) await fold.click();
  await page.fill('#mgmt-key', KEY);
  await page.getByRole('button', { name: 'Sign in', exact: true }).click();
}
await page.waitForSelector('.app', { timeout: 8000 });
rec('console reached', true);

for (const theme of ['dark', 'light']) {
  await page.evaluate((t) => localStorage.setItem('vr_theme', t), theme);
  await page.reload({ waitUntil: 'load' });
  await page.waitForSelector('.app');
  for (const label of ['Overview', 'Accounts', 'Usage', 'Models', 'Tool setup', 'API keys', 'Playground', 'Logs', 'Settings']) {
    const before = pageErrors.length;
    await page.click(`.rail .nav-link:has-text("${label}")`);
    await page.waitForTimeout(600);
    rec(`${theme}: ${label}`, !!(await page.$('.view')) && pageErrors.length === before);
  }
}
rec('no uncaught page errors', pageErrors.length === 0, pageErrors.slice(0, 3).join(' | ') || 'clean');

await browser.close();
const failed = out.filter((r) => !r.ok);
console.log(`\n${out.length - failed.length}/${out.length} checks passed`);
process.exit(failed.length ? 1 : 0);
