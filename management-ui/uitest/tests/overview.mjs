/* Overview: the condition, what needs attention, the route map, traffic, limits and latest requests. */
import assert from 'node:assert/strict';
import { test, copied, eventually, seen, show, toast, ORIGIN, PHONE, REMOTE_ORIGIN } from '../harness.mjs';

const title = (page) => page.locator('#page-title');

test('every address on screen is the one from the backend', async ({ page, api }) => {
  api.client = { ...api.client, client_base_url: ORIGIN, platform: 'windows' };
  await show(page, 'overview');
  await seen(page.locator('.endpoint-card', { hasText: `${ORIGIN}/v1` }));
  assert.ok(!(await page.locator('.view').innerText()).includes('8317'));
  await show(page, 'tools');
  await seen(page.locator('.code', { hasText: `$env:ANTHROPIC_BASE_URL = "${ORIGIN}"` }));
});

test('the activity chart draws columns', async ({ page }) => {
  await show(page, 'overview');
  await seen(page.locator('.activity-col .seg-ok'));
  const widths = await page.locator('.activity-col .seg-ok').evaluateAll((els) => els.map((e) => [e.offsetWidth, e.offsetHeight]));
  assert.ok(widths.length > 5 && widths.every(([w, h]) => w > 2 && h > 2), JSON.stringify(widths));
});

test('the title says how many accounts are ready, and what runs out first', async ({ page, api }) => {
  await show(page, 'overview');
  await seen(page.getByRole('heading', { name: '14 of 17 accounts are ready' }));
  await seen(page.getByText(/^Claude, Billing reaches its 5-hour limit about .+ at this pace\.$/));
  api.client = { ...api.client, client_port_ok: false };
  await page.reload();
  await seen(page.getByRole('heading', { name: 'Tools cannot connect' }));
  api.client = { ...api.client, client_port_ok: true };
  api.accounts = api.accounts.map((a) => ({ ...a, disabled: true, status: 'disabled' }));
  await page.reload();
  await seen(page.getByRole('heading', { name: 'No account is ready' }));
  await seen(page.getByText('Every account is off.'));
}, { scale: 'large' });

test('Overview names what needs a person, with one action each', async ({ page, api }) => {
  api.settings = { ...api.settings, usage_recording: false };
  api.services[1] = { ...api.services[1], level: 'major', summary: 'Partial outage' };
  api.services[2] = { ...api.services[2], level: 'minor', summary: 'Slow answers' };
  await show(page, 'overview');
  const box = page.getByRole('region', { name: 'Needs attention' });
  await seen(box.getByText('Research needs you to sign in again'));
  await seen(box.getByText('Anthropic reports: Elevated errors on Opus'));
  // Platform team is at a limit, but Codex has other accounts.
  assert.equal(await box.getByText('Platform team').count(), 0);
  assert.equal(await box.locator('li').count(), 4);
  await box.getByRole('button', { name: 'Show 2 more' }).click();
  await seen(box.getByText('idc@example.com is not working.'));
  await box.getByRole('button', { name: 'Turn on usage recording' }).click();
  await toast(page, 'Usage is recorded');
  assert.deepEqual(api.written('PATCH', '/console-settings').map((w) => w.body), [{ usage_recording: true }]);
  await box.getByRole('link', { name: 'Sign in again to Research' }).click();
  await seen(page.getByRole('dialog', { name: 'Sign in again to Research' }));
}, { scale: 'large' });

test('a provider with every account at a limit is listed', async ({ page }) => {
  await show(page, 'overview');
  await seen(page.getByRole('region', { name: 'Needs attention' }).getByText(/^team@example\.com reached its weekly limit\. It resets .+ No other Codex account is on\.$/));
});

test('the route map leaves a gap for a provider with nothing ready', async ({ page }) => {
  await show(page, 'overview');
  await seen(page.locator('.track[data-provider="claude"]'));
  // Codex is at its limit and Antigravity is off.
  assert.deepEqual(await page.locator('.track').evaluateAll((els) => els.map((e) => e.dataset.provider).sort()), ['claude', 'opencode-go']);
  const ends = await page.locator('.track-off').evaluateAll((els) => els.map((e) => e.getBBox().x + e.getBBox().width));
  assert.ok(ends.length === 2 && ends.every((x) => x < 60), JSON.stringify(ends));
  await seen(page.getByRole('link', { name: /Claude.*1 needs sign-in, 1 ready.*9% left on the 5-hour limit/ }));
  await page.getByRole('link', { name: /Codex.*At a limit, resets/ }).click();
  await eventually(() => page.url().endsWith('/accounts?provider=codex'), 'the accounts of Codex');
  await seen(page.getByRole('switch', { name: 'Use Codex' }));
  assert.equal(await page.getByRole('switch', { name: 'Use Claude' }).count(), 0);
});

test('today, limits and latest requests come from the backend', async ({ page }) => {
  await show(page, 'overview');
  const card = page.locator('.endpoint-card');
  await seen(card.getByText('$17.54'));
  await seen(card.getByText('2.4M tokens in 162 requests, 5 failed attempts'));
  await seen(page.locator('.closest').getByRole('link', { name: /team@example\.com 100% used Weekly, resets / }));
  const table = page.getByRole('table', { name: 'Latest requests' });
  assert.equal(await table.locator('tbody tr').count(), 8);
  await seen(table.locator('tr.failed').getByText('This account has reached its limit.'));
  await page.locator('.closest').getByRole('link', { name: /one@example\.com/ }).click();
  await seen(page.getByRole('dialog', { name: 'one@example.com' }));
});

test('usage that is missing or fails is never shown as a number', async ({ page, api }) => {
  api.days = [];
  await show(page, 'overview');
  await seen(page.locator('.endpoint-card').getByText('Nothing recorded today'));
  api.override.set('GET /usage/summary', { status: 500, body: { error: 'No.' } });
  await page.reload();
  await seen(page.locator('.endpoint-card').getByText("Today's usage could not be loaded."));
  assert.equal(await page.locator('.endpoint-card .figure').count(), 0);
  api.override.clear();
  await page.locator('.endpoint-card').getByRole('button', { name: 'Retry' }).click();
  await seen(page.locator('.endpoint-card').getByText('Nothing recorded today'));
});

test('a new installation starts at a provider', async ({ page }) => {
  await show(page, 'overview');
  await seen(page.getByRole('heading', { name: 'Add your first account' }));
  assert.equal(await page.getByText('Closest to a limit').count(), 0);
  await page.getByRole('link', { name: /^Kiro/ }).click();
  await seen(page.getByRole('dialog', { name: 'Add a Kiro account' }));
}, { scale: 'empty' });

for (const [name, viewport] of [['desktop', { width: 1360, height: 900 }], ['phone', PHONE]]) {
  test(`addresses are never cut off: ${name}`, async ({ page, api }) => {
    const long = 'https://raspberrypi-in-the-kitchen.tail12345.ts.net';
    api.client = { ...api.client, public_base_url: long };
    await show(page, 'overview', REMOTE_ORIGIN);
    const codes = page.locator('.address code');
    await seen(codes.getByText(`${long}/v1`));
    const cut = await codes.evaluateAll((els) => els.filter((e) => e.scrollWidth > e.clientWidth + 1 || getComputedStyle(e).textOverflow === 'ellipsis').length);
    assert.equal(cut, 0);
    await page.getByRole('button', { name: 'Copy OpenAI address' }).click();
    await eventually(async () => (await copied(page)) === `${long}/v1`, 'the address on the clipboard');
  }, { scale: 'pi', viewport });
}

/** Claude has answered one more request since the last refresh. */
const answer = (api) => (api.accounts = api.accounts.map((a, i) => (i ? a : { ...a, success: a.success + 1 })));
test('a dot travels the line of a provider that just answered', async ({ page, api }) => {
  await show(page, 'overview');
  await seen(page.locator('.track'));
  assert.equal(await page.locator('.track-dot').count(), 0, 'never on the first load');
  answer(api);
  await page.getByRole('button', { name: 'Update now' }).click();
  await page.locator('.track-dot').first().waitFor({ state: 'attached' });
  assert.equal(await page.locator('.track-dot').count(), 1);
  await page.locator('.track-dot').waitFor({ state: 'detached' });
}, { motion: true });

test('with reduced motion no dot travels', async ({ page, api }) => {
  await show(page, 'overview');
  await seen(page.locator('.track'));
  await page.evaluate(() => {
    window.dots = 0;
    new MutationObserver(() => (window.dots += document.querySelectorAll('.track-dot').length)).observe(document.body, { childList: true, subtree: true });
  });
  answer(api);
  await page.getByRole('button', { name: 'Update now' }).click();
  await seen(page.locator('.sbar').getByText('Limits checked just now'));
  await page.waitForTimeout(300);
  assert.equal(await page.evaluate(() => window.dots), 0);
});

/* -------------------------------------------- WHAT A REAL INSTALLATION SHOWS */

test('Overview does not take a refusal for a limit', async ({ page, api }) => {
  await show(page, 'overview');
  await seen(page.getByRole('heading', { name: '13 of 17 accounts are ready' }));
  const box = page.getByRole('region', { name: 'Needs attention' });
  await seen(box.getByText(/^Claude refused the last request of every account \(429\)\. VibeRouter tries again (at|tomorrow) .+\.$/));
  assert.doesNotMatch(await box.innerText(), /limit|resets/);
  await seen(page.getByRole('link', { name: /Claude.*2 paused.*Paused, tried again in/ }));
  assert.equal(await page.locator('.track[data-provider="claude"]').count(), 0);
  const failed = page.getByRole('table', { name: 'Latest requests' }).locator('tr.failed');
  await seen(failed.getByText(/ refused the request for now \(429\)\.$/));
  assert.equal(await page.getByText('This account has reached its limit.').count(), 0);
  // One at a limit and one paused: only the real limit is called one.
  api.quota.find((q) => q.name.startsWith('claude-atlas')).windows[0].used_percent = 100;
  await page.reload();
  await seen(box.getByText(/^No Claude account is ready\. 1 is at a limit, and Claude refused the last request of 1 \(429\)\./));
}, { scale: 'live' });

test('providers with keys are on the map, with room for long names', async ({ page, api }) => {
  const long = 'the-company-gateway-for-experiments';
  api.compat.push({ ...api.compat[1], name: long });
  await show(page, 'overview');
  await seen(page.getByRole('link', { name: /OpenCode Go.*2 ready.*52% left this week/ }));
  await seen(page.getByRole('link', { name: /Experiential Labs.*\$14\.60 left/ }));
  assert.equal(await page.locator('.map').getByText(/openai-compat/i).count(), 0);
  const heights = await page.locator('.map-line').evaluateAll((els) => els.map((e) => [e.offsetHeight, e.querySelector('b')?.offsetHeight ?? 20]));
  assert.ok(heights.length >= 8 && heights.every(([row, name]) => row === heights[0][0] || name === 20), JSON.stringify(heights));
  assert.ok(heights.every(([, name]) => name <= 20), 'no name on two lines');
}, { scale: 'live' });

for (const width of [1360, 1200, 390]) {
  test(`Closest to a limit shows whole names: ${width}px`, async ({ page }) => {
    await show(page, 'overview');
    const list = page.locator('.closest b');
    await seen(list);
    const cut = await list.evaluateAll((els) => els.filter((e) => e.scrollWidth > e.clientWidth).map((e) => e.textContent));
    // The longest one may be cut on a phone, near its end.
    assert.deepEqual(cut.filter((name) => name.length < 30), []);
    await seen(page.locator('.closest').getByText(/^Gemini weekly, resets /));
  }, { scale: 'live', viewport: { width, height: 900 } });
}
