/* ============================================================================
   run-ui-tests.mjs — drives the built console (dist/index.html) in Chrome
   against the pretend backend in mock.mjs. Nothing real is contacted.

   Usage: npm run build && npm run test:ui [-- name-filter]
   PART=1/3 runs the first third, so parts can run side by side.
   Tests are independent and run a few at a time. Each one also fails on an
   uncaught page error or a request that the mock does not know.
   ========================================================================== */
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { chromium } from 'playwright';
import { APP_KEY, Backend, CLIENT, MGMT_KEY, ORIGIN, localDay } from './mock.mjs';

const PAGES = ['overview', 'playground', 'tools', 'accounts', 'models', 'keys', 'logs', 'logs?view=failed', 'settings'];
const PARALLEL = 6;
const tests = [];
const test = (name, run, options = {}) => tests.push({ name, run, options });

const eventually = async (check, what, ms = 5000) => {
  const end = Date.now() + ms;
  for (;;) {
    if (await check()) return;
    if (Date.now() > end) assert.fail(`timed out waiting for: ${what}`);
    await new Promise((r) => setTimeout(r, 50));
  }
};
const seen = (locator) => locator.first().waitFor({ timeout: 5000 });
const toast = (page, text) => seen(page.locator('.toast', { hasText: text }));
const focused = (page) => page.evaluate(() => document.activeElement?.getAttribute('aria-label') ?? document.activeElement?.tagName);
const show = async (page, path) => {
  await page.goto(`${ORIGIN}/management.html#/${path}`);
  await seen(page.locator('.view'));
};

/* ------------------------------------------------------------- SIGNING IN */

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

/* --------------------------------------------------------------- API KEYS */

test('adding and removing an access key touches only that key', async ({ page, api }) => {
  await show(page, 'keys');
  await seen(page.getByText('You have not added a key.'));
  assert.equal(await page.getByRole('button', { name: /Remove access key/ }).count(), 0, "VibeRouter's own key is not listed");
  await page.fill('#new-key', 'my-test-access-key');
  await page.getByRole('button', { name: 'Add key' }).click();
  await toast(page, 'Key added');
  await page.getByRole('button', { name: 'Remove access key 1' }).click();
  await page.getByRole('button', { name: 'Remove key', exact: true }).last().click();
  await toast(page, 'Key removed');
  assert.deepEqual(api.accessKeys, [APP_KEY]);
  assert.deepEqual(api.writes.map((w) => w.method), ['PATCH', 'DELETE']);
});

test('provider keys are added and removed one at a time and stay masked', async ({ page, api }) => {
  await show(page, 'keys');
  await seen(page.getByText('sk-a...abcd'));
  await page.getByRole('button', { name: 'Add Anthropic (Claude) key' }).click();
  await page.getByLabel('Anthropic (Claude) API key').fill('sk-ant-example-0002-wxyz');
  await page.getByRole('button', { name: 'Save' }).click();
  await toast(page, 'key added');
  assert.deepEqual(api.written('POST', '/claude-api-key').map((w) => w.body), [{ 'api-key': 'sk-ant-example-0002-wxyz' }]);
  await seen(page.getByText('sk-a...wxyz'));
  await page.getByRole('button', { name: 'Remove Anthropic (Claude) key 1' }).click();
  await page.getByRole('button', { name: 'Remove key', exact: true }).last().click();
  await toast(page, 'key removed');
  assert.deepEqual(api.written('DELETE', '/claude-api-key')[0].query, { 'api-key': 'sk-a...abcd', 'base-url': '' });
  assert.deepEqual(api.providerKeys['claude-api-key'].map((e) => e['api-key']), ['sk-ant-example-0002-wxyz']);
  assert.equal(api.writes.filter((w) => w.method === 'PUT').length, 0);
});

test('a key list that failed to load cannot be written', async ({ page, api }) => {
  api.override.set('GET /api-keys', { status: 500, body: { error: 'The settings file could not be read.' } });
  api.override.set('GET /claude-api-key', { status: 500, body: { error: 'The settings file could not be read.' } });
  await show(page, 'keys');
  await seen(page.getByText("Couldn't load access keys. The settings file could not be read."));
  assert.ok(await page.locator('#new-key').isDisabled());
  assert.ok(await page.getByRole('button', { name: 'Add key' }).isDisabled());
  assert.equal(await page.getByRole('button', { name: 'Add Anthropic (Claude) key' }).count(), 0);
  assert.equal(await page.getByText('No key is needed').count(), 0);
});

test('the reason the server gives is shown', async ({ page, api }) => {
  await show(page, 'keys');
  await page.getByRole('button', { name: 'Add Anthropic (Claude) key' }).click();
  await page.getByLabel('Anthropic (Claude) API key').fill('sk-ant-example-0001-abcd');
  await page.getByRole('button', { name: 'Save' }).click();
  await toast(page, 'This key is already saved.');
  api.override.set('PATCH /debug', { status: 500, body: { error: 'The settings file is read-only.' } });
  await show(page, 'settings');
  await page.getByRole('switch', { name: 'Debug output' }).click();
  await toast(page, "Couldn't save that setting. The settings file is read-only.");
  assert.equal(await page.getByRole('switch', { name: 'Debug output' }).getAttribute('aria-checked'), 'false');
});

/* ----------------------------------------------------------------- MODELS */

test('turning a model off names only that model, keeps focus and locks only its row', async ({ page, api }) => {
  api.override.set('PATCH /routing/disabled-models', { delay: 600 });
  await show(page, 'models');
  const row = page.getByRole('switch', { name: 'Serve claude-opus-5-5' });
  await row.focus();
  await page.keyboard.press('Space');
  await eventually(async () => (await row.getAttribute('aria-disabled')) === 'true', 'the row to lock');
  assert.equal(await page.getByRole('switch', { name: 'Serve claude-sonnet-5-5' }).getAttribute('aria-disabled'), null);
  await page.getByRole('switch', { name: 'Serve claude-sonnet-5-5' }).click();
  await eventually(async () => (await row.getAttribute('aria-disabled')) === null, 'the row to unlock');
  await eventually(() => api.written('PATCH', '/routing/disabled-models').length === 2, 'both writes');
  assert.deepEqual(api.written('PATCH', '/routing/disabled-models').map((w) => w.body), [
    { model: 'claude-opus-5-5', disabled: true },
    { model: 'claude-sonnet-5-5', disabled: true },
  ]);
  assert.equal(await row.getAttribute('aria-checked'), 'false');
  await row.focus();
  await page.keyboard.press('Space');
  await eventually(() => api.written('PATCH', '/routing/disabled-models').length === 3, 'the third write');
  assert.equal(await focused(page), 'Serve claude-opus-5-5');
});

test('turning models off in bulk asks first and names only the shown ones', async ({ page, api }) => {
  await show(page, 'models');
  await page.getByLabel('Search models', { exact: true }).fill('opus claude');
  await page.getByRole('button', { name: 'Turn off shown' }).click();
  await page.getByRole('button', { name: /^Turn off \d/ }).click();
  await eventually(() => api.writes.length === 1, 'one write');
  assert.deepEqual(api.writes[0].body, { models: ['claude-opus-5-5', 'kiro/claude-opus-5.5'], disabled: true });
});

test('models are found by words in any order, by name and by state', async ({ page }) => {
  await show(page, 'models');
  const list = page.locator('section[aria-labelledby="all-title"] .list-row');
  const search = page.getByLabel('Search models', { exact: true });
  for (const [query, id] of [['5.5 opus', 'claude-opus-5-5'], ['sonnet 5', 'claude-sonnet-5'], ['Claude Opus 5.5', 'claude-opus-5-5']]) {
    await search.fill(query);
    await seen(page.locator(`section[aria-labelledby="all-title"] [data-model="${id}"]`));
  }
  await search.fill('');
  await page.getByRole('radio', { name: 'Off', exact: true }).click();
  await eventually(async () => (await list.getByText('Off', { exact: true }).count()) === (await list.count()), 'only models that are off');
  const before = await list.count();
  await list.first().getByRole('switch').click();
  await page.waitForTimeout(200);
  assert.equal(await list.count(), before, 'a row just turned on stays until the filter changes');
});

test('the fallback chain keeps focus on a moved row and offers Undo', async ({ page, api }) => {
  await show(page, 'models');
  await page.getByRole('button', { name: 'Move glm-5.3-flash up' }).focus();
  await page.keyboard.press('Enter');
  await eventually(() => api.chain[0] === 'glm-5.3-flash', 'the new order');
  await eventually(async () => (await focused(page)) === 'Move glm-5.3-flash down', 'focus to stay on the row');
  await page.getByRole('button', { name: 'Remove gpt-6-sol from the fallback chain' }).click();
  await toast(page, 'removed from the fallback chain');
  await page.getByRole('button', { name: 'Undo' }).click();
  await eventually(() => api.chain.join() === 'glm-5.3-flash,gpt-6-sol,gemini-3.8-flash-high', 'the step back in its place');
  await page.getByRole('switch', { name: 'Serve gpt-6-sol' }).click();
  await toast(page, 'The fallback chain skips it.');
  await page.locator('.toast', { hasText: 'skips it' }).getByRole('button', { name: 'Undo' }).click();
  await eventually(() => api.models.find((m) => m.id === 'gpt-6-sol').disabled === false, 'the model on again');
});

test('a chain change that fails is taken back', async ({ page, api }) => {
  api.override.set('PUT /routing/model-priority', { status: 500, body: { error: 'The settings file is read-only.' } });
  await show(page, 'models');
  await page.getByRole('button', { name: 'Remove gpt-6-sol from the fallback chain' }).click();
  await toast(page, 'The settings file is read-only.');
  await seen(page.locator('.chain [data-model="gpt-6-sol"]'));
});

/* --------------------------------------------------------------- ACCOUNTS */

test('account problems are plain sentences with a way to sign in again', async ({ page, api }) => {
  await show(page, 'accounts');
  await seen(page.getByText('Sign-in expired. Sign in again.'));
  await seen(page.getByText('Usage limit reached. It works again when the limit resets.'));
  const text = await page.locator('.view').innerText();
  assert.doesNotMatch(text, /invalid_grant|RESOURCE_EXHAUSTED|429|\{"/);
  await page.getByRole('button', { name: 'Sign in again to two@example.com' }).click();
  await seen(page.getByLabel('Claude sign-in link'));
  await page.getByRole('button', { name: 'Cancel', exact: true }).click();
  await eventually(() => api.written('DELETE', '/oauth-session').length === 1, 'the cancel');
  assert.deepEqual(api.written('DELETE', '/oauth-session')[0].query, { state: 'test-state' });
});

test('a sign-in the backend no longer knows is not a success', async ({ page, api }) => {
  await show(page, 'accounts?add=1');
  await seen(page.getByText('Other providers'));
  await seen(page.locator('.tags', { hasText: 'Kiro' }));
  api.oauth = 'unknown';
  await page.locator('.chip', { hasText: 'Codex' }).click();
  await seen(page.getByText('no account was added'));
  assert.equal(await page.locator('.toast', { hasText: 'account added' }).count(), 0);
});

test('turning an account off can be undone', async ({ page, api }) => {
  await show(page, 'accounts');
  await page.getByRole('switch', { name: 'Use one@example.com' }).click();
  await toast(page, 'one@example.com turned off');
  await page.getByRole('button', { name: 'Undo' }).click();
  await eventually(() => api.accounts[0].disabled === false && api.writes.length === 2, 'the account on again');
});

/* ------------------------------------------------------- DATA THAT IS OLD */

test('a failed refresh keeps the data and says how old it is', async ({ page, api }) => {
  await show(page, 'accounts');
  await seen(page.getByText('one@example.com', { exact: true }));
  api.override.set('GET /auth-files', { status: 500, body: { error: 'The accounts folder could not be read.' } });
  await page.getByRole('button', { name: 'Refresh' }).click();
  await seen(page.locator('.stale', { hasText: "Couldn't refresh accounts." }));
  await seen(page.getByText('one@example.com', { exact: true }));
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
  await eventually(() => api.writes.length === 1, 'a write');
});

/* ------------------------------------------------------------------- LOGS */

test('Logs shows its own errors instead of an empty log', async ({ page, api }) => {
  api.override.set('GET /logs', { status: 500, body: { error: 'The log file could not be opened.' } });
  await show(page, 'logs');
  await seen(page.getByText("Couldn't load the log. The log file could not be opened."));
  assert.equal(await page.getByText('Nothing logged yet').count(), 0);
  api.override.set('GET /config', { status: 500, body: { error: 'The settings file could not be read.' } });
  await page.reload();
  await seen(page.getByText("Couldn't load the logging setting."));
  assert.equal(await page.getByText('File logging is off').count(), 0);
});

test('selected log text survives new lines', async ({ page, api }) => {
  await show(page, 'logs');
  await seen(page.getByText('example event 29'));
  await page.evaluate(() => {
    const line = [...document.querySelectorAll('.log-msg')].find((e) => e.textContent.includes('event 29'));
    getSelection().selectAllChildren(line);
  });
  api.logLines = [...api.logLines, '[2026-12-22 11:00:00] [a1b2] [info ] [server.go:1] a newer event'];
  await seen(page.getByText('a newer event'));
  assert.match(await page.evaluate(() => getSelection().toString()), /event 29/);
});

test('a failed request without its text still says what went wrong', async ({ page, api }) => {
  api.errorLog = '=== REQUEST INFO ===\nURL: /v1/messages\nMethod: POST\n\n=== REQUEST BODY ===\n\n\n=== RESPONSE ===\nStatus: 401\nContent-Type: application/json\n\n';
  await show(page, 'logs?view=failed');
  await page.locator('.failed-head').first().click();
  await seen(page.getByText('The provider rejected the account. Sign in to it again on the Accounts page.'));
  await seen(page.getByText('Prompts and replies are left out.'));
});

test('failed requests explain themselves', async ({ page }) => {
  await show(page, 'logs');
  await page.getByRole('radio', { name: 'Failed requests' }).click();
  await page.locator('.failed-head', { hasText: 'Chat' }).click();
  await seen(page.getByText('Every account for this model has reached its limit.'));
  await seen(page.locator('.failed-details', { hasText: 'gpt-6-sol' }));
  assert.equal(await page.getByText('RESOURCE_EXHAUSTED').count(), 0);
  const [file] = await Promise.all([page.waitForEvent('download'), page.getByRole('button', { name: 'Download' }).click()]);
  assert.match(await readFile(await file.path(), 'utf8'), /=== RESPONSE ===/);
});

/* ------------------------------------------------- PLAYGROUND, TOOLS, USAGE */

test('the Playground uses the address tools use and survives leaving the page', async ({ page, api }) => {
  api.reply.delay = 700;
  await show(page, 'playground');
  await eventually(async () => (await page.inputValue('#pg-model')) === 'claude-sonnet-5-5', 'a sensible default model');
  await page.getByLabel('Message').fill('Hello there');
  await page.keyboard.press('Enter');
  await page.getByRole('link', { name: /Models/ }).click();
  await seen(page.getByRole('heading', { name: 'Models', exact: true }));
  await page.getByRole('link', { name: 'Playground' }).click();
  await seen(page.getByText('Hello from the example model.'));
  await seen(page.getByText('Hello there'));
  const [sent] = api.written('POST', 'CLIENT/v1/chat/completions');
  assert.equal(sent.headers['x-api-key'], APP_KEY);
  assert.equal(sent.headers.authorization, undefined);
  assert.equal(sent.body.model, 'claude-sonnet-5-5');
  api.reply = { status: 429, body: { error: { message: 'RESOURCE_EXHAUSTED' } } };
  await page.getByLabel('Message').fill('Again');
  await page.keyboard.press('Enter');
  await seen(page.getByText('Every account for this model has reached its limit.'));
});

test('the model picker searches and works with the keyboard', async ({ page }) => {
  await show(page, 'playground');
  await page.locator('#pg-model').click();
  await page.locator('#pg-model').fill('sol gpt');
  assert.equal(await page.getByRole('option').count(), 1);
  await page.keyboard.press('Enter');
  assert.equal(await page.inputValue('#pg-model'), 'gpt-6-sol');
});

test('every address on screen is the one from the backend', async ({ page, api }) => {
  api.client = { ...api.client, client_base_url: ORIGIN, platform: 'windows' };
  await show(page, 'overview');
  await seen(page.locator('.endpoint-card', { hasText: `${ORIGIN}/v1` }));
  assert.ok(!(await page.locator('.view').innerText()).includes('8317'));
  await show(page, 'tools');
  await seen(page.locator('.code', { hasText: `$env:ANTHROPIC_BASE_URL = "${ORIGIN}"` }));
});

test('tool instructions hide the key on screen and copy the real one', async ({ page }) => {
  await show(page, 'tools');
  for (const tool of ['Claude Code', 'Codex', 'OpenCode', 'Factory Droid', 'Gemini CLI', 'Any other tool']) {
    await page.getByRole('button', { name: tool, exact: true }).click();
    const shown = await page.locator('.code').first().innerText();
    assert.ok(shown.includes(CLIENT), `${tool} shows the address`);
    assert.ok(!shown.includes(APP_KEY), `${tool} hides the key`);
    await page.locator('.snippet').first().getByRole('button').click();
    await eventually(async () => {
      const copied = await page.evaluate(() => navigator.clipboard.readText());
      return copied.includes(APP_KEY) && copied.includes(CLIENT);
    }, `${tool} copies the key`);
  }
});

test('the activity chart draws columns', async ({ page }) => {
  await show(page, 'overview');
  await seen(page.locator('.activity-col .seg-ok'));
  const widths = await page.locator('.activity-col .seg-ok').evaluateAll((els) => els.map((e) => [e.offsetWidth, e.offsetHeight]));
  assert.ok(widths.length > 5 && widths.every(([w, h]) => w > 2 && h > 2), JSON.stringify(widths));
});

test('usage covers a range of days and exports it', async ({ page }) => {
  await show(page, 'overview');
  await page.getByRole('radio', { name: '7 days' }).click();
  await seen(page.getByText('Spend per day'));
  await seen(page.locator('.usage-total', { hasText: '$52.62' }));
  const [file] = await Promise.all([page.waitForEvent('download'), page.getByRole('button', { name: 'Export CSV' }).click()]);
  assert.equal(file.suggestedFilename(), `viberouter-usage-${localDay(-6)}-to-${localDay()}.csv`);
  const lines = (await readFile(await file.path(), 'utf8')).trim().split('\r\n');
  assert.equal(lines.length, 1 + 3 * 4);
  assert.equal(lines[1], `${localDay(-2)},Claude,claude-opus-5-5,1200000,tokens,80,12.5`);
  assert.ok(lines[4].includes(`"'=claude, ""quoted"""`), 'a formula-like name is made harmless');
});

/* ------------------------------------------------------- LOOKS AND LAYOUT */

/** Text whose contrast with what is behind it is under 4.5:1 (3:1 when large). */
const lowContrast = () => {
  const canvas = document.createElement('canvas').getContext('2d', { willReadFrequently: true });
  const rgba = (color) => {
    canvas.clearRect(0, 0, 1, 1);
    canvas.fillStyle = color;
    canvas.fillRect(0, 0, 1, 1);
    const [r, g, b, a] = canvas.getImageData(0, 0, 1, 1).data;
    return [r, g, b, a / 255];
  };
  const over = (top, under) => [0, 1, 2].map((i) => top[i] * top[3] + under[i] * (1 - top[3]));
  const light = (c) => {
    const [r, g, b] = c.map((v) => ((v /= 255) <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4));
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
  };
  const bad = [];
  const walker = document.createTreeWalker(document.querySelector('#root'), NodeFilter.SHOW_TEXT);
  while (walker.nextNode()) {
    const el = walker.currentNode.parentElement;
    const text = walker.currentNode.textContent.trim();
    if (!text || el.closest(':disabled, [aria-disabled="true"], .sr-only, .skip-link') || !el.checkVisibility()) continue;
    const layers = [];
    let opacity = 1;
    for (let e = el; e; e = e.parentElement) {
      layers.push(rgba(getComputedStyle(e).backgroundColor));
      opacity *= Number(getComputedStyle(e).opacity);
    }
    const back = layers.reverse().reduce((under, layer) => over(layer, under), [255, 255, 255]);
    const ink = rgba(getComputedStyle(el).color);
    const front = over([ink[0], ink[1], ink[2], ink[3] * opacity], back);
    const [hi, lo] = [light(front), light(back)].sort((a, b) => b - a);
    const size = parseFloat(getComputedStyle(el).fontSize);
    const ratio = (hi + 0.05) / (lo + 0.05);
    if (ratio < (size >= 24 ? 3 : 4.5)) bad.push(`${ratio.toFixed(2)} "${text.slice(0, 40)}" (${el.className || el.tagName})`);
  }
  return [...new Set(bad)];
};

/** Controls and text that stick out of the window or of their panel. */
const overflow = () => {
  const wide = document.documentElement.scrollWidth > innerWidth ? [`page is ${document.documentElement.scrollWidth}px wide`] : [];
  const out = [...document.querySelectorAll('.view button, .view input, .view a, .view .pill, .view .switch')].filter((e) => {
    if (!e.checkVisibility()) return false;
    const box = e.getBoundingClientRect();
    const panel = e.closest('.glass')?.getBoundingClientRect() ?? { left: 0, right: innerWidth };
    return box.right > panel.right + 1 || box.left < panel.left - 1;
  });
  return [...wide, ...out.map((e) => `${e.tagName} ${e.getAttribute('aria-label') ?? e.textContent.trim().slice(0, 40)}`)];
};

for (const theme of ['light', 'dark']) {
  for (const width of [1360, 390, 320]) {
    test(`every page is readable and fits: ${theme}, ${width}px`, async ({ page, context }) => {
      await context.addInitScript((t) => localStorage.setItem('vr_theme', t), theme);
      const problems = [];
      for (const path of PAGES) {
        await show(page, path);
        await page.waitForTimeout(500); // the entrance fade changes contrast
        if (path === 'keys') await page.getByRole('button', { name: 'Add Anthropic (Claude) key' }).click();
        if (path === 'accounts') await page.getByRole('button', { name: 'Add account' }).first().click();
        assert.equal(await page.evaluate(() => document.documentElement.dataset.theme), theme);
        for (const p of [...(await page.evaluate(lowContrast)), ...(await page.evaluate(overflow))]) problems.push(`${path}: ${p}`);
      }
      assert.deepEqual(problems, []);
    }, { viewport: { width, height: 900 } });
  }
}

/* ----------------------------------------------------------------- RUNNER */

const filter = process.argv[2]?.toLowerCase() ?? '';
const [part, parts] = (process.env.PART ?? '1/1').split('/').map(Number);
const wanted = tests.filter((t) => t.name.toLowerCase().includes(filter)).filter((_, i) => i % parts === part - 1);
if (wanted.length === 0) {
  console.error('No test matches, so nothing was checked.');
  process.exit(1);
}
const browser = await chromium.launch({ channel: 'chrome', headless: true });
let failures = 0;

async function runOne({ name, run, options }) {
  const started = Date.now();
  const api = new Backend();
  const context = await browser.newContext({ viewport: options.viewport ?? { width: 1360, height: 900 }, reducedMotion: 'reduce' });
  await context.grantPermissions(['clipboard-read', 'clipboard-write'], { origin: ORIGIN });
  await api.attach(context);
  if (options.signedIn !== false) await context.addInitScript(() => sessionStorage.setItem('vp_mgmt_key', 'vrs_test-session'));
  const page = await context.newPage();
  page.setDefaultTimeout(7000);
  const errors = [];
  page.on('pageerror', (e) => errors.push(String(e)));
  page.on('console', (m) => /Content Security Policy/.test(m.text()) && errors.push(m.text()));
  try {
    await run({ page, api, context });
    assert.deepEqual(errors, [], 'page errors');
    assert.deepEqual(api.unmocked, [], 'requests the mock does not know');
    console.log(`PASS  ${name} (${((Date.now() - started) / 1000).toFixed(1)} s)`);
  } catch (err) {
    failures++;
    console.log(`FAIL  ${name}\n      ${String(err.message).split('\n').slice(0, 40).join('\n      ')}`);
  } finally {
    await context.close();
  }
}

const queue = [...wanted];
await Promise.all(Array.from({ length: PARALLEL }, async () => {
  while (queue.length) await runOne(queue.shift());
}));
await browser.close();
console.log(`\n${wanted.length - failures}/${wanted.length} passed`);
process.exit(failures ? 1 : 0);
