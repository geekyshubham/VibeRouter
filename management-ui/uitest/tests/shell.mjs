/* The frame around the pages: signing in, sidebar, status bar, phone bars, palette, and losing the proxy. */
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { CLIENT, MGMT_KEY, ORIGIN, PAGES, PHONE, REMOTE_ORIGIN, copied, eventually, focused, seen, show, test } from '../harness.mjs';

test('a sign-in ticket is traded for a session and leaves the address', async ({ page, api }) => {
  await page.goto(`${ORIGIN}/management.html#ticket=good-ticket`);
  await seen(page.locator('.app'));
  assert.ok(!page.url().includes('ticket'));
  assert.deepEqual(api.written('POST', '/session').map((w) => w.body), [{ ticket: 'good-ticket' }]);
  assert.equal(api.written('POST', '/session')[0].headers.authorization, undefined);
  assert.equal(await page.evaluate(() => sessionStorage.getItem('vp_mgmt_key')), 'vrs_test-session');
  assert.equal(await page.evaluate(() => Object.values({ ...localStorage }).some((v) => v.includes('vrs_'))), false);
  await page.reload();
  await seen(page.locator('.app'));
  assert.equal(api.written('POST', '/session').length, 1);
}, { signedIn: false });

test('a used ticket says so and the management key still works', async ({ page }) => {
  await page.goto(`${ORIGIN}/management.html#ticket=used-ticket`);
  await seen(page.getByText('already used or has expired'));
  await seen(page.getByText('menu bar icon'));
  await page.getByText('Use the management key instead').click();
  await page.fill('#mgmt-key', 'wrong');
  await page.getByRole('button', { name: 'Sign in', exact: true }).click();
  await seen(page.getByText('That key was not accepted'));
  await page.fill('#mgmt-key', MGMT_KEY);
  await page.getByRole('button', { name: 'Sign in', exact: true }).click();
  await seen(page.locator('.app'));
}, { signedIn: false });

test('a proxy that is not running never asks for a key, and keeps the ticket until it is', async ({ page, api }) => {
  api.override.set('POST /session', { abort: true });
  api.override.set('GET /auth-mode', { abort: true });
  await page.goto(`${ORIGIN}/management.html#ticket=good-ticket`);
  await seen(page.getByRole('heading', { name: 'The proxy is not running' }));
  assert.equal(await page.locator('#mgmt-key').count(), 0);
  api.override.clear();
  await page.getByRole('button', { name: 'Try again' }).click();
  await seen(page.locator('.app'));
}, { signedIn: false });

test('an ended session returns to the sign-in screen, and Lock ends it on the backend', async ({ page, api }) => {
  await show(page, 'overview');
  await page.getByRole('button', { name: 'Lock' }).click();
  await seen(page.getByRole('heading', { name: 'Sign in to the console' }));
  assert.equal(api.written('DELETE', '/session').length, 1);
  assert.equal(await page.evaluate(() => sessionStorage.length), 0);
});

test('a proxy that stops keeps the page, says so, and recovers by itself', async ({ page, api, context }) => {
  await show(page, 'accounts');
  api.down = true;
  // The browser calling itself offline must not stop calls to this computer.
  await context.setOffline(false);
  await page.getByRole('button', { name: 'Refresh' }).click();
  await seen(page.locator('.banner', { hasText: 'The proxy is not running' }));
  await seen(page.getByText('one@example.com', { exact: true }));
  api.down = false;
  await page.locator('.banner').waitFor({ state: 'detached', timeout: 12_000 });
});

test('the console works while the computer has no internet', async ({ page, api }) => {
  await page.addInitScript(() => Object.defineProperty(navigator, 'onLine', { get: () => false }));
  await show(page, 'accounts');
  await page.evaluate(() => window.dispatchEvent(new Event('offline')));
  const before = api.reads.filter((p) => p === '/auth-files').length;
  await page.getByRole('button', { name: 'Refresh' }).click();
  await eventually(() => api.reads.filter((p) => p === '/auth-files').length > before, 'a refresh');
  await page.getByRole('switch', { name: 'Use one@example.com' }).click();
  await eventually(() => api.written('PATCH', '/auth-files/status').length === 1, 'a write');
});

/* ---------------------------------------------------- STATUS BAR AND PHONE */

test('the status bar shows state, address, closest limit and today, and copies the address', async ({ page, api }) => {
  await show(page, 'overview');
  const bar = page.locator('.sbar');
  await seen(bar.getByText('Running'));
  await seen(bar.getByText('localhost:58317'));
  await seen(bar.getByRole('link', { name: /Closest to a limit: Claude, one@example\.com 91% used, resets in 1h 1\dm/ }));
  await seen(bar.getByRole('link', { name: 'Today $17.54 · 2.4M tokens' }));
  await seen(bar.getByText('Limits checked 2 min ago'));
  await bar.getByRole('button', { name: 'Copy the address for tools' }).click();
  await eventually(async () => (await copied(page)) === CLIENT, 'the address on the clipboard');
  await bar.getByRole('button', { name: 'Update now' }).click();
  await seen(bar.getByText('Limits checked just now'));
  assert.deepEqual(api.written('POST', '/quota/refresh').map((w) => w.body), [{}]);
  await bar.getByRole('link', { name: /Closest to a limit/ }).click();
  assert.match(page.url(), /#\/accounts\?account=claude-one%40example\.com\.json$/);
  await seen(page.getByRole('dialog', { name: 'one@example.com' }));
  await page.keyboard.press('Escape');
  await bar.getByRole('link', { name: /Today/ }).click();
  await seen(page.getByRole('heading', { name: 'Usage', exact: true }));
});

test('the status bar warns about old limits and a dead port', async ({ page, api }) => {
  api.client = { ...api.client, client_port_ok: false };
  await show(page, 'overview');
  await seen(page.locator('.sbar .tone-warn', { hasText: 'Some limits are from 40 min ago' }));
  await seen(page.locator('.sbar').getByText('Tools cannot connect'));
  await seen(page.locator('.sbar').getByText('Claude, Billing'));
}, { scale: 'large' });

test('what nothing is known about is left out of the status bar', async ({ page }) => {
  await show(page, 'overview');
  await seen(page.locator('.sbar').getByText('Running'));
  await page.waitForTimeout(400);
  assert.equal(await page.getByText('Closest to a limit').count(), 0);
  assert.equal(await page.locator('.sbar').getByText('Limits checked').count(), 0);
}, { scale: 'empty' });

for (const width of [901, 1040, 1180, 1360]) {
  test(`the status bar fits in one line at ${width}px`, async ({ page }) => {
    await show(page, 'overview');
    await seen(page.locator('.sbar-today'));
    const box = await page.locator('.sbar').evaluate((e) => [e.scrollWidth, e.clientWidth, e.offsetHeight]);
    assert.ok(box[0] <= box[1] && box[2] === 48, JSON.stringify(box));
    assert.ok(await page.getByRole('button', { name: 'Update now' }).isVisible());
    assert.equal(await page.locator('.sbar-address').isVisible(), width > 1040);
    assert.equal(await page.locator('.sbar-fresh > span').isVisible(), width > 1180);
  }, { scale: 'large', viewport: { width, height: 900 } });
}

test('the phone tab bar goes to pages, and More opens the navigation', async ({ page }) => {
  await show(page, 'overview');
  await seen(page.locator('.topbar').getByText('Running'));
  await seen(page.locator('.topbar').getByText('Today $17.54'));
  const tabs = page.getByRole('navigation', { name: 'Main pages' });
  for (const name of ['Accounts', 'Usage', 'Models', 'Overview']) {
    await tabs.getByRole('link', { name }).click();
    await eventually(async () => (await page.title()).startsWith(name), `the ${name} page`);
    assert.equal(await tabs.getByRole('link', { name }).getAttribute('aria-current'), 'page');
  }
  const more = page.getByRole('button', { name: 'Open navigation' });
  await more.click();
  const rail = page.getByRole('dialog', { name: 'Main navigation' });
  await seen(rail.getByRole('link', { name: 'Settings' }));
  assert.ok(await rail.evaluate((e) => e.contains(document.activeElement)), 'focus goes into the drawer');
  await page.keyboard.press('Escape');
  await rail.waitFor({ state: 'hidden' });
  await eventually(async () => (await focused(page)) === 'Open navigation', 'focus back on More');
  await more.click();
  await rail.getByRole('link', { name: 'Settings' }).click();
  await seen(page.getByRole('heading', { name: 'Settings', exact: true }));
  await rail.waitFor({ state: 'hidden' });
}, { viewport: PHONE });

test('one link to each page, and old addresses still work', async ({ page }) => {
  await show(page, 'overview');
  assert.equal(await page.getByRole('link', { name: 'Playground' }).count(), 1);
  await show(page, 'overview#usage-title');
  await seen(page.getByRole('heading', { name: 'Usage', exact: true }));
  await show(page, 'config');
  await seen(page.getByRole('heading', { name: 'Settings', exact: true }));
});

test('the command palette finds accounts and models and runs actions', async ({ page, api }) => {
  await show(page, 'settings');
  const run = async (text) => {
    await page.keyboard.press('Control+k');
    await page.getByLabel('Search commands').fill(text);
    // Accounts and models are found once they have loaded.
    await seen(page.getByRole('dialog', { name: 'Command menu' }).getByRole('option', { selected: true }));
    await page.keyboard.press('Enter');
    // The shortcut also closes the menu, so the next one must not come before it is gone.
    await page.getByRole('dialog', { name: 'Command menu' }).waitFor({ state: 'detached' });
  };
  await run('one example');
  await eventually(() => page.url().endsWith('/accounts?account=claude-one%40example.com.json'), 'the account');
  await run('opus 5-5 antigravity');
  await eventually(() => page.url().endsWith('/models?model=claude-opus-5-5'), 'the model');
  await run('check limits');
  await eventually(() => api.written('POST', '/quota/refresh').length === 1, 'the check');
  await run('copy openai');
  await eventually(async () => (await copied(page)) === `${CLIENT}/v1`, 'the address');
  const [file] = await Promise.all([page.waitForEvent('download'), run("this week's usage")]);
  assert.equal((await readFile(await file.path(), 'utf8')).trim().split('\r\n').length, 1 + 3 * 4);
  await run('hide email');
  await seen(page.locator('.sbar').getByText('Claude, on•••@e•••'));
  assert.ok(!(await page.locator('.sbar').innerText()).includes('one@example.com'));
});

test('a page that finishes opening behind the command menu leaves it the keyboard', async ({ page }) => {
  await show(page, 'settings');
  await page.keyboard.press('Control+k');
  await seen(page.getByLabel('Search commands'));
  await page.evaluate(() => document.getElementById('main').focus());
  await page.keyboard.type('usage');
  assert.equal(await page.getByLabel('Search commands').inputValue(), 'usage');
  await page.keyboard.press('Escape');
  await page.getByRole('dialog', { name: 'Command menu' }).waitFor({ state: 'detached' });
});

test('every page works on a backend without the new endpoints', async ({ page, api }) => {
  for (const path of PAGES) {
    await show(page, path);
    await page.waitForTimeout(150);
    assert.equal(await page.getByText("Couldn't").count(), 0, path);
  }
  await seen(page.locator('.sbar').getByText('Running'));
  assert.equal(await page.locator('.sbar').getByText(/Closest|Today|Limits/).count(), 0);
  await page.getByRole('button', { name: 'Update now' }).click();
  await page.waitForTimeout(300);
  assert.equal(await page.locator('.toast.bad').count(), 0);
  const asked = api.reads.filter((p) => p === '/quota').length;
  assert.ok(asked >= 1);
}, { old: true });

test('from another device every address is the public one', async ({ page }) => {
  await show(page, 'overview', REMOTE_ORIGIN);
  await seen(page.locator('.sbar').getByText('pi.example.ts.net'));
  await seen(page.locator('.endpoint-card', { hasText: `${REMOTE_ORIGIN}/v1` }));
  assert.ok(!(await page.locator('body').innerText()).includes('localhost'));
}, { scale: 'pi' });

test('the sidebar shows the release, and Settings the whole version', async ({ page }) => {
  await show(page, 'settings');
  const version = page.locator('.rail-version');
  await seen(version);
  assert.equal(await version.innerText(), '1.3.4');
  assert.ok((await version.evaluate((e) => e.offsetHeight)) <= 16, 'on one line');
  await version.hover();
  await seen(page.locator('.tip', { hasText: '1.3.4-109-gd3bfcfc' }));
  await seen(page.locator('.view').getByText('1.3.4-109-gd3bfcfc'));
}, { scale: 'live' });

/* ------------------------------------------------------ BEFORE SIGNING IN */

test('without a desktop app the gate asks for the key and says where it is', async ({ page, api }) => {
  await page.goto(`${REMOTE_ORIGIN}/management.html`);
  await seen(page.getByText('Enter the console key.'));
  await seen(page.getByText('sudo cat /var/lib/viberouter/keys.txt'));
  assert.equal(await page.getByText(/menu bar|Use the management key instead/).count(), 0);
  api.override.set('GET /auth-mode', { abort: true });
  await page.reload();
  await seen(page.getByRole('heading', { name: 'The proxy is not running' }));
  await seen(page.getByText('sudo systemctl restart viberouter'));
  assert.equal(await page.getByText('menu bar').count(), 0);
  api.override.clear();
  await seen(page.getByText('Enter the console key.'));
  await page.fill('#mgmt-key', MGMT_KEY);
  await page.getByRole('button', { name: 'Sign in', exact: true }).click();
  await seen(page.locator('.app'));
}, { signedIn: false, scale: 'pi' });

test('the gate names the Windows app, and guesses on an older backend', async ({ page, api }) => {
  api.client = { ...api.client, app: 'windows' };
  await page.goto(`${ORIGIN}/management.html`);
  await seen(page.getByText('Open console button in the VibeRouter window'));
  api.old = true;
  await page.reload();
  await seen(page.getByText('menu bar icon'));
}, { signedIn: false });
