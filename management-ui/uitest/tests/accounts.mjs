/* Accounts: limits and states, order, names, switches, the sheets, and signing in. */
import assert from 'node:assert/strict';
import { test, copied, eventually, seen, show, toast, PHONE, REMOTE_ORIGIN } from '../harness.mjs';
import { lowContrast, offStyle, overflow } from '../checks.mjs';
import { at } from '../fixtures.mjs';

const row = (page, name) => page.locator('.acct-row', { hasText: name });
const names = (page) => page.locator('.acct-name').evaluateAll((els) => els.map((e) => e.textContent));
const sheet = (page, name) => page.getByRole('dialog', { name });
const cancelled = (api) => api.written('DELETE', '/oauth-session').length;

/* ------------------------------------------------------ STATES AND LIMITS */

test('account problems are plain sentences with a way to sign in again', async ({ page, api }) => {
  // Without a message of the limits check, the last failed request explains it.
  api.quota = [];
  await show(page, 'accounts');
  await seen(page.getByText('Sign-in expired. Sign in again.'));
  await seen(page.getByText('Usage limit reached. It works again when the limit resets.'));
  const text = await page.locator('.view').innerText();
  assert.doesNotMatch(text, /invalid_grant|RESOURCE_EXHAUSTED|429|\{"/);
  await page.getByRole('link', { name: 'Sign in again to two@example.com' }).click();
  await seen(page.getByLabel('Claude sign-in link'));
  await page.getByRole('button', { name: 'Cancel', exact: true }).click();
  await eventually(() => cancelled(api) === 1, 'the cancel');
  assert.deepEqual(api.written('DELETE', '/oauth-session')[0].query, { state: 'test-state' });
  await sheet(page, /Sign in again/).waitFor({ state: 'detached' });
});

test('every state of the limits says what it is', async ({ page }) => {
  await show(page, 'accounts');
  await seen(row(page, 'Billing').getByText('91% used'));
  const says = {
    Billing: [/Max 20x/, /5-hour\s*91% used/, /Runs out about/, /Weekly\s*47% used/, /Resets/],
    Research: [/This sign-in has ended\./],
    'ops@example.com': [/Limits are not checked while it is off\./],
    'sam@example.com': [/Weekly Opus\s*72% used/, /and 2 more/],
    'a-rather-long': [/Limits are from 40 min ago\./, /88% used/],
    'Night shift': [/Reset since the last check/],
    'Platform team': [/Weekly limit reached\./, /100% used/],
    'new@example.com': [/Reading limits/],
    'AWS work': [/3,880 of 10,000/],
    'idc@example.com': [/Kiro could not be reached\./, /Used again after/],
    Dev: [/41% used/, /and 2 more/],
    'design@example.com': [/Antigravity does not say how much is left\./],
    'kimi-one': [/Kimi does not say how much is left\./],
  };
  for (const [name, wanted] of Object.entries(says)) {
    const text = await row(page, name).first().innerText();
    for (const w of wanted) assert.match(text, w, name);
  }
  assert.equal(await row(page, 'Research').getByRole('link', { name: 'Sign in again to Research' }).count(), 1);
  assert.doesNotMatch(await row(page, 'Night shift').innerText(), /3% used/, 'a limit that has reset keeps no old number');
}, { scale: 'large' });

test('percent and reset time are the ones of the backend', async ({ page, api }) => {
  const [w] = api.quota[0].windows;
  Object.assign(w, { used_percent: 63.4, runs_out_at: null, resets_at: at(2 * 3600_000 + 40 * 60_000 + 30_000) });
  await show(page, 'accounts');
  const meter = row(page, 'one@example.com').getByRole('meter', { name: '5-hour' });
  await seen(meter);
  assert.equal(await meter.getAttribute('aria-valuetext'), '63% used, resets in 2h 40m');
});

test('twenty accounts stay short, on a desktop and on a phone', async ({ page }) => {
  await show(page, 'accounts');
  await seen(row(page, 'Billing').getByText('91% used'));
  const height = () => page.evaluate(() => document.documentElement.scrollHeight);
  assert.ok((await height()) <= 2400, `${await height()}px at 1360`);
  await page.setViewportSize(PHONE);
  await page.waitForTimeout(200);
  assert.ok((await height()) <= 3600, `${await height()}px at 390`);
  assert.equal(await row(page, 'Billing').getByRole('meter').count(), 1, 'one meter for each account');
  await seen(row(page, 'Billing').getByText('1 more limit'));
}, { scale: 'large' });

test('new numbers never move a row; a new sort does', async ({ page, api }) => {
  await show(page, 'accounts');
  await seen(row(page, 'Billing').getByText('91% used'));
  const before = await names(page);
  assert.equal(before[0], 'Research');
  const billing = api.quota.find((q) => q.name.includes('billing'));
  billing.windows[0].used_percent = 2;
  billing.windows[1].used_percent = 1;
  await page.getByRole('button', { name: 'Refresh' }).click();
  await seen(row(page, 'Billing').getByText('2% used'));
  assert.deepEqual(await names(page), before);
  await page.getByRole('radio', { name: 'Name' }).click();
  assert.deepEqual((await names(page)).slice(0, 3), ['design@example.com', 'Dev', 'qa@example.com']);
  await page.reload();
  await seen(page.getByRole('radio', { name: 'Name', checked: true }));
}, { scale: 'large' });

test('filters, search and old links narrow the list', async ({ page }) => {
  await show(page, 'accounts?state=issue');
  await seen(row(page, 'Research'));
  assert.deepEqual((await names(page)).sort(), ['Platform team', 'Research', 'idc@example.com']);
  await page.getByRole('button', { name: /^Needs sign-in/ }).click();
  await eventually(async () => (await names(page)).length === 1, 'one account');
  await page.getByRole('button', { name: /^All/ }).click();
  await page.getByLabel('Search accounts').fill('kiro aws');
  await eventually(async () => (await names(page)).join() === 'AWS work', 'the search');
  await page.getByLabel('Search accounts').fill('nobody');
  await page.getByRole('button', { name: 'Clear filters' }).click();
  await eventually(async () => (await names(page)).length === 23, 'all accounts and keys');
}, { scale: 'large' });

test('a failed refresh keeps the data and says how old it is', async ({ page, api }) => {
  await show(page, 'accounts');
  await seen(page.getByText('one@example.com', { exact: true }));
  api.override.set('GET /auth-files', { status: 500, body: { error: 'The accounts folder could not be read.' } });
  await page.getByRole('button', { name: 'Refresh' }).click();
  await seen(page.locator('.stale', { hasText: "Couldn't refresh accounts." }));
  await seen(page.getByText('one@example.com', { exact: true }));
});

test('without limits the accounts still work', async ({ page, api }) => {
  api.override.set('GET /quota', { status: 500, body: { error: 'The limits could not be read.' } });
  await show(page, 'accounts');
  await seen(page.getByText("Couldn't load the limits."));
  assert.equal(await page.getByRole('meter').count(), 0);
  await page.getByRole('switch', { name: 'Use one@example.com' }).click();
  await toast(page, 'one@example.com turned off');
});

test('gemini-cli shows as Gemini with its logo', async ({ page }) => {
  await show(page, 'accounts');
  await seen(page.locator('.tile[data-provider="gemini"] i'));
  await seen(page.getByText('Gemini', { exact: true }));
  assert.equal(await page.getByText('Gemini Cli').count(), 0);
}, { scale: 'large' });

test('a provider with problems says so and links to its status page', async ({ page }) => {
  await show(page, 'accounts');
  await page.getByRole('button', { name: 'Service is having problems' }).click();
  const box = sheet(page, 'Anthropic status');
  await seen(box.getByRole('link', { name: 'Elevated errors on Opus' }));
  await seen(box.getByText(/Investigating, 25 min ago/));
  assert.equal(await box.getByRole('link', { name: 'Open status page' }).getAttribute('href'), 'https://status.anthropic.example');
  await page.keyboard.press('Escape');
  await box.waitFor({ state: 'detached' });
  assert.equal(await page.getByRole('region', { name: 'Kiro' }).getByText(/Service/).count(), 0, 'no feed, nothing to say');
}, { scale: 'large' });

/* ------------------------------------------------------------- ON AND OFF */

test('turning an account off can be undone', async ({ page, api }) => {
  await show(page, 'accounts');
  await page.getByRole('switch', { name: 'Use one@example.com' }).click();
  await toast(page, 'one@example.com turned off');
  await page.getByRole('button', { name: 'Undo' }).click();
  await eventually(() => api.accounts[0].disabled === false && api.writes.length === 2, 'the account on again');
});

test('turning off the last account of a provider says so', async ({ page }) => {
  await show(page, 'accounts');
  await page.getByRole('switch', { name: 'Use team@example.com' }).click();
  await toast(page, 'team@example.com turned off. No Codex account is left on.');
});

test('a provider is switched off as a whole, and undone', async ({ page, api }) => {
  await show(page, 'accounts');
  await page.getByRole('switch', { name: 'Use Grok', exact: true }).click();
  await toast(page, 'Grok turned off');
  await seen(page.getByText('Off. Its accounts and models are not used.'));
  assert.ok(await page.getByRole('switch', { name: 'Use grok@example.com' }).isDisabled());
  assert.deepEqual(api.written('PATCH', '/providers/status').map((w) => w.body), [{ provider: 'xai', disabled: true }], 'the id of the backend');
  await page.getByRole('button', { name: 'Undo' }).click();
  await eventually(() => !api.providersOff.has('xai') && api.written('PATCH', '/providers/status').length === 2, 'Grok on again');
  await page.getByRole('switch', { name: 'Use grok@example.com', disabled: false }).waitFor();
}, { scale: 'large' });

test('all accounts of a provider go off, and undo brings back only those', async ({ page, api }) => {
  await show(page, 'accounts');
  await page.getByRole('button', { name: 'More for Claude' }).click();
  await page.getByRole('menuitem', { name: 'Turn all accounts off' }).click();
  await toast(page, '5 Claude accounts turned off');
  const claude = () => api.accounts.filter((a) => a.provider === 'claude');
  assert.ok(claude().every((a) => a.disabled));
  await page.getByRole('button', { name: 'Undo' }).click();
  await eventually(() => claude().filter((a) => a.disabled).length === 1, 'the four others on again');
  assert.ok(api.accounts.find((a) => a.label === 'ops@example.com').disabled, 'it was off before');
}, { scale: 'large' });

/* --------------------------------------------------------- ACCOUNT SHEET */

test('a name is saved, cancelled and cleared', async ({ page, api }) => {
  await show(page, 'accounts');
  await page.getByRole('button', { name: 'More for one@example.com' }).click();
  await page.getByRole('menuitem', { name: 'Rename' }).click();
  const field = page.getByRole('textbox', { name: 'Name', exact: true });
  await field.fill('  Billing ');
  await page.keyboard.press('Enter');
  await seen(sheet(page, 'Billing'));
  await eventually(() => api.written('PATCH', '/auth-files/fields').length === 1, 'the write');
  assert.deepEqual(api.written('PATCH', '/auth-files/fields')[0].body, { name: 'claude-one@example.com.json', nickname: 'Billing' });
  await page.getByRole('button', { name: 'Rename Billing' }).click();
  await field.fill('Something else');
  await page.keyboard.press('Escape');
  await seen(sheet(page, 'Billing'));
  await page.getByRole('button', { name: 'Rename Billing' }).click();
  await field.fill('');
  await page.keyboard.press('Enter');
  await seen(sheet(page, 'one@example.com'));
  await eventually(() => api.written('PATCH', '/auth-files/fields').length === 2, 'the second write');
  assert.equal(api.written('PATCH', '/auth-files/fields')[1].body.nickname, '');
});

test('the account sheet shows every limit, group, reset, model and detail', async ({ page, api }) => {
  await show(page, 'accounts?account=codex-platform%40example.com.json');
  const box = sheet(page, 'Platform team');
  await seen(box.getByText('ChatGPT Business · Acme'));
  await seen(box.getByText('This workspace could not be read.'));
  await seen(box.getByText('8 served'));
  await seen(box.getByText('platform@example.com', { exact: true }));
  await box.getByText('Show technical detail').click();
  await seen(box.getByText(/RESOURCE_EXHAUSTED/));
  await box.getByRole('button', { name: 'Renew sign-in now' }).click();
  await toast(page, 'Sign-in of Platform team renewed');
  assert.deepEqual(api.written('POST', '/auth-files/refresh').map((w) => w.body), [{ name: 'codex-platform@example.com.json' }]);
  await page.keyboard.press('Escape');
  await box.waitFor({ state: 'detached' });
  assert.ok(!page.url().includes('account='));
  await page.getByRole('button', { name: 'Billing', exact: true }).click();
  await seen(sheet(page, 'Billing').getByText(/^2 saved resets\. The first one expires /));
}, { scale: 'large' });

test('a saved reset is used only after a yes, and once', async ({ page, api }) => {
  await show(page, 'accounts?account=claude-one%40example.com.json');
  const use = page.getByRole('button', { name: 'Use a saved reset' });
  await use.click();
  await seen(page.getByRole('alertdialog').getByText(/1 of 2 saved resets and cannot be undone/));
  await page.getByRole('button', { name: 'Cancel' }).click();
  assert.equal(api.written('POST', '/quota/use-reset').length, 0);
  await use.click();
  await page.getByRole('button', { name: 'Use reset', exact: true }).click();
  await toast(page, 'Reset used. The limit is empty again.');
  const [q] = api.quota;
  assert.deepEqual(api.written('POST', '/quota/use-reset').map((w) => w.body), [{ auth_index: q.auth_index }]);
  await seen(page.getByText(/^1 saved reset\. It expires /));
  api.override.set('POST /quota/use-reset', { status: 409, body: { error: 'Claude did not use the reset, because this account is not at a limit.' } });
  await use.click();
  await page.getByRole('button', { name: 'Use reset', exact: true }).click();
  await toast(page, 'Claude did not use the reset, because this account is not at a limit.');
});

test('the 5-hour limit is started from the account sheet, and failures are explained', async ({ page, api }) => {
  const q = api.quota.find((one) => one.start);
  await show(page, `accounts?account=${encodeURIComponent(q.name)}`);
  const start = page.getByRole('button', { name: 'Start the 5-hour limit' });
  api.override.set('POST /quota/start', { status: 409, body: { error: 'Codex could not be reached. Try again later.' } });
  await start.click();
  await toast(page, 'Codex could not be reached. Try again later.');
  api.override.delete('POST /quota/start');
  await start.click();
  await toast(page, 'Codex answered, so the 5-hour limit is counting now.');
  await seen(page.getByText('Started just now.'));
  await start.waitFor({ state: 'detached' });
  assert.deepEqual(api.written('POST', '/quota/start').at(-1).body, { auth_index: q.auth_index });
}, { scale: 'large' });

test('removing an account asks first and closes its sheet', async ({ page, api }) => {
  await show(page, 'accounts?account=claude-one%40example.com.json');
  await sheet(page, 'one@example.com').getByRole('button', { name: 'Remove' }).click();
  await seen(page.getByRole('alertdialog'));
  assert.equal(api.written('DELETE', '/auth-files').length, 0);
  await page.getByRole('button', { name: 'Remove account' }).click();
  await toast(page, 'Account removed');
  await page.getByRole('dialog').waitFor({ state: 'detached' });
  assert.equal(await page.getByText('one@example.com', { exact: true }).count(), 0);
});

test('hidden email addresses are hidden everywhere on Accounts', async ({ page, context }) => {
  await context.addInitScript(() => localStorage.setItem('vr_hide_email', '1'));
  await show(page, 'accounts?account=claude-one%40example.com.json');
  await seen(sheet(page, 'on•••@e•••'));
  await page.waitForTimeout(200);
  assert.doesNotMatch(await page.locator('body').innerText(), /@example\.com/);
  const titles = await page.locator('.view [title], .sheet [title], .sheet [aria-label]').evaluateAll((els) => els.map((e) => `${e.title} ${e.getAttribute('aria-label')}`).join());
  assert.doesNotMatch(titles, /@example\.com/);
});

test('the forecast says how long the accounts last together', async ({ page }) => {
  await show(page, 'accounts');
  await page.getByRole('radio', { name: 'Forecast' }).click();
  const claude = page.getByRole('region', { name: 'Claude' });
  await seen(claude.getByText('4 accounts together'));
  await seen(claude.getByText(/^At the pace of the last 6 hours, all 4 accounts run out about .+\.$/));
  await seen(claude.getByText(/^Resets in 2h 1\dm, then 78% left$/));
  await seen(claude.getByText('Not counted: 1 account that needs you to sign in again.'));
  await seen(claude.locator('.forecast svg'));
  await seen(page.getByRole('region', { name: 'Codex' }).getByText('Nothing was used in the last 6 hours.'));
  await seen(page.getByRole('region', { name: 'Kiro' }).getByText('At the pace of the last 6 hours, this lasts at least 7 days.'));
  const google = page.getByRole('region', { name: 'Antigravity' });
  await seen(google.getByText('The forecast starts after about 10 minutes of readings.'));
  assert.equal(await google.locator('.forecast').count(), 0);
}, { scale: 'large' });

/* ------------------------------------------------------------ SIGNING IN */

test('a sign-in the backend no longer knows is not a success', async ({ page, api }) => {
  await show(page, 'accounts?add=1');
  await seen(page.getByText('Other providers'));
  await seen(page.locator('.tags', { hasText: 'Copilot' }));
  await seen(page.locator('.chip', { hasText: 'Kiro' }));
  api.oauth = 'unknown';
  await page.locator('.chip', { hasText: 'Codex' }).click();
  await seen(page.getByText('no account was added'));
  assert.equal(await page.getByText('account added').count(), 0);
});

test('Claude signs in by a link that can be copied', async ({ page, api }) => {
  await show(page, 'accounts?add=1');
  await page.locator('.chip', { hasText: 'Claude' }).click();
  const box = sheet(page, 'Add a Claude account');
  await seen(box.getByLabel('Claude sign-in link'));
  await box.getByRole('button', { name: 'Copy link' }).click();
  await eventually(async () => (await copied(page)) === 'https://login.example.com/authorize?state=test-state', 'the link on the clipboard');
  assert.equal(await box.locator('#pasted-callback').isVisible(), false, 'on this computer the paste step is behind a question');
  await box.getByText('Signed in on another computer?').click();
  await box.locator('#pasted-callback').fill('http://localhost:54545/callback?state=other&code=1');
  await box.getByRole('button', { name: 'Finish sign-in' }).click();
  await seen(box.getByText('That address belongs to a different sign-in link.'));
  assert.equal(api.written('POST', '/oauth-callback').length, 0);
});

test('the last step names the account, and saves a name for it', async ({ page, api }) => {
  api.oauth = 'ok';
  await show(page, 'accounts?add=claude');
  const box = sheet(page, 'Claude account added');
  await seen(box.getByText('new@example.com'));
  await eventually(() => api.written('POST', '/quota/refresh').length === 1, 'the check of its limits');
  assert.deepEqual(api.written('POST', '/quota/refresh')[0].body, { auth_index: 'claude-new@example.com.json' });
  await box.getByLabel('Name').fill('Work');
  await box.getByRole('button', { name: 'Done' }).click();
  await box.waitFor({ state: 'detached' });
  await seen(page.getByRole('button', { name: 'Work', exact: true }));
  assert.deepEqual(api.written('PATCH', '/auth-files/fields').map((w) => w.body), [{ name: 'claude-new@example.com.json', nickname: 'Work' }]);
  assert.equal(cancelled(api), 0);
});

test('signing in again as someone else says so', async ({ page, api }) => {
  api.oauth = 'ok';
  await show(page, 'accounts');
  await page.getByRole('link', { name: 'Sign in again to two@example.com' }).click();
  await seen(page.getByText('You signed in as new@example.com, which was added as a new account.'));
});

test('Codex signs in by a code, and changing to a link cancels it', async ({ page, api }) => {
  await show(page, 'accounts?add=codex');
  const box = sheet(page, 'Add a Codex account');
  await seen(box.getByLabel('Codex sign-in link'));
  await box.getByRole('radio', { name: 'Enter a code' }).click();
  await seen(box.getByText('WDJB-MJHT'));
  await seen(box.getByText('2. Enter this code there'));
  await seen(box.getByText(/The code works for 14:\d\d more\./));
  assert.equal(cancelled(api), 1, 'the link before it');
  assert.deepEqual(api.written('POST', '/device-sign-in').map((w) => w.body), [{ provider: 'codex' }]);
  await box.getByRole('button', { name: 'Copy code' }).click();
  await eventually(async () => (await copied(page)) === 'WDJB-MJHT', 'the code on the clipboard');
  await box.getByRole('button', { name: 'Close' }).click();
  await eventually(() => cancelled(api) === 2, 'closing cancels');
});

test('Kiro signs in the way the plan was bought', async ({ page, api }) => {
  await show(page, 'accounts?add=kiro');
  const box = sheet(page, 'Add a Kiro account');
  for (const name of [/^Google/, /^GitHub/, /^AWS Builder ID/]) {
    await box.getByRole('button', { name }).click();
    await seen(box.getByText('2. Check that the page shows this code'));
    await box.getByRole('button', { name: 'Cancel' }).click();
  }
  await box.getByRole('button', { name: /^Organization/ }).click();
  await box.getByLabel('Start URL').fill('acme');
  await box.getByRole('button', { name: 'Get a code' }).click();
  await seen(box.getByText('Enter the full start URL, beginning with https://.'));
  await box.getByLabel('Start URL').fill('https://acme.awsapps.com/start');
  await box.getByRole('button', { name: 'Get a code' }).click();
  await seen(box.getByText('WDJB-MJHT', { exact: true }));
  assert.deepEqual(api.written('POST', '/device-sign-in').map((w) => w.body), [
    { provider: 'kiro', method: 'google' },
    { provider: 'kiro', method: 'github' },
    { provider: 'kiro', method: 'aws' },
    { provider: 'kiro', method: 'organization', start_url: 'https://acme.awsapps.com/start', region: 'us-east-1' },
  ]);
  assert.equal(cancelled(api), 3);
});

test('from another device the paste step is in view, and a code comes first', async ({ page, api }) => {
  await show(page, 'accounts?add=1', REMOTE_ORIGIN);
  await seen(page.getByText('VibeRouter on this computer cannot use these yet.'));
  await page.locator('.chip', { hasText: 'Codex' }).click();
  await seen(page.getByRole('radio', { name: 'Enter a code', checked: true }));
  await seen(page.getByText('WDJB-MJHT'));
  await page.getByRole('button', { name: 'Cancel' }).click();
  await page.locator('.chip', { hasText: 'Claude' }).click();
  await seen(page.getByText('2. Paste the address you end on'));
  const address = 'http://localhost:54545/callback?code=abc&state=test-state';
  await page.locator('#pasted-callback').fill(address);
  await page.getByRole('button', { name: 'Finish sign-in' }).click();
  await eventually(() => api.written('POST', '/oauth-callback').length === 1, 'the address');
  assert.deepEqual(api.written('POST', '/oauth-callback')[0].body, { provider: 'claude', redirect_url: address });
  for (const path of ['accounts', 'accounts?add=1', 'overview']) {
    await show(page, path, REMOTE_ORIGIN);
    assert.doesNotMatch(await page.locator('body').innerText(), /menu bar|Mac app|on a Mac/i, path);
  }
}, { scale: 'pi' });

test('an expired code says so and offers a new one', async ({ page, api }) => {
  api.signInExpires = new Date(Date.now() + 2500).toISOString();
  await show(page, 'accounts?add=kimi');
  await seen(page.getByText('KMXR-2210', { exact: true }));
  await seen(page.getByText('This code has expired.'));
  await eventually(() => cancelled(api) === 1, 'the cancel');
  api.signInExpires = at(10 * 60_000);
  await page.getByRole('button', { name: 'Get a new code' }).click();
  await seen(page.getByText('KMXR-2210', { exact: true }));
});

test('a late answer after closing does not leave a sign-in behind', async ({ page, api }) => {
  api.override.set('GET /anthropic-auth-url', { delay: 600 });
  await show(page, 'accounts?add=claude');
  await seen(page.getByText('Getting a sign-in link'));
  await page.keyboard.press('Escape');
  await eventually(() => cancelled(api) === 1, 'the cancel of the late link');
  assert.equal(await page.getByRole('dialog').count(), 0);
});

test('a pasted sign-in is checked before it is sent, and replacing asks', async ({ page, api }) => {
  await show(page, 'accounts?add=file');
  const box = sheet(page, 'Add a sign-in file');
  const text = box.getByLabel('Or paste JSON');
  const add = box.getByRole('button', { name: 'Add account' });
  for (const [value, problem] of [
    ['{"type":', 'This is not valid JSON.'],
    ['[1]', 'This is JSON, but not a sign-in file.'],
    ['{"email":"x@example.com"}', 'it does not say which provider it is for'],
  ]) {
    await text.fill(value);
    await add.click();
    await seen(box.getByText(problem));
  }
  assert.equal(api.written('POST', '/auth-files').length, 0);
  await text.fill('{"type":"claude","email":"one@example.com","access_token":"example"}');
  await add.click();
  await seen(page.getByRole('alertdialog', { name: 'Replace claude-one@example.com.json?' }));
  await page.getByRole('alertdialog').getByRole('button', { name: 'Cancel' }).click();
  assert.equal(api.written('POST', '/auth-files').length, 0);
  await text.fill('{"type":"claude","email":"file@example.com","access_token":"example"}');
  await add.click();
  await seen(box.getByText('claude-file@example.com.json'));
  assert.deepEqual(api.written('POST', '/auth-files').map((w) => w.query), [{ name: 'claude-file@example.com.json' }]);
  assert.equal(await text.inputValue(), '', 'the sign-in does not stay on the screen');
  await box.locator('input[type=file]').setInputFiles([
    { name: 'kiro-a.json', mimeType: 'application/json', buffer: Buffer.from('{"type":"kiro"}') },
    { name: 'notes.json', mimeType: 'application/json', buffer: Buffer.from('hello') },
  ]);
  await seen(box.locator('.file-results li', { hasText: 'kiro-a.json' }).getByText('Added'));
  await seen(box.locator('.file-results li', { hasText: 'notes.json' }).getByText('not valid JSON'));
});

/* -------------------------------------------- WHAT A REAL INSTALLATION SHOWS */

const FALSE_LIMIT = /at a limit|limit reached|reached its|when the limit resets/i;

test('a refusal is not a used-up limit', async ({ page }) => {
  await show(page, 'accounts');
  const claude = page.getByRole('region', { name: 'Claude' });
  await seen(claude.getByText(/^Claude refused the last request \(429\)\. VibeRouter tries this account again (at|tomorrow) .+\.$/));
  assert.doesNotMatch(await claude.innerText(), FALSE_LIMIT);
  await seen(claude.getByRole('meter', { name: 'Weekly' }));
  // The real ones keep their words.
  await seen(row(page, 'birch@example.com').getByText('Gemini weekly limit reached.'));
  await page.getByRole('button', { name: /^Paused/ }).click();
  await eventually(async () => (await names(page)).length === 2, 'the two paused accounts');
  await page.getByRole('button', { name: 'work@example.org', exact: true }).click();
  const box = sheet(page, 'work@example.org');
  await seen(box.getByText('Paused', { exact: true }));
  await seen(box.getByText(/refused the last request \(429\)/));
  assert.doesNotMatch(await box.innerText(), FALSE_LIMIT);
}, { scale: 'live' });

test('a refusal is over after its pause, or once anything was answered', async ({ page, api }) => {
  const [first, second] = api.accounts.filter((a) => a.provider === 'claude');
  first.last_failure.retry_at = first.next_retry_after = at(-60_000);
  second.last_failure.answered_since = true;
  await show(page, 'accounts');
  await seen(page.getByRole('region', { name: 'Claude' }).getByRole('img', { name: 'Ready' }));
  assert.equal(await page.getByText(/refused the last request/).count(), 0);
  assert.equal(await page.getByRole('button', { name: /^Paused/ }).count(), 0);
}, { scale: 'live' });

test('a used-up limit is still named after a refusal, and without a limits check the provider is believed', async ({ page, api }) => {
  const [first, second] = api.accounts.filter((a) => a.provider === 'claude');
  api.quota.find((q) => q.name === first.name).windows[0].used_percent = 100;
  api.quota = api.quota.filter((q) => q.name !== second.name);
  second.status_message = '{"error":{"type":"usage_limit_reached","message":"The usage limit has been reached"}}';
  await show(page, 'accounts');
  await seen(row(page, first.label).getByText('Weekly limit reached.'));
  await seen(row(page, second.label).getByText('Usage limit reached. It works again when the limit resets.'));
}, { scale: 'live' });

test('files that only hold API keys are no accounts, and the keys show their limits', async ({ page, api }) => {
  await show(page, 'accounts');
  await seen(page.getByText('13 of 17 ready. 3 API keys of other providers.'));
  assert.equal(await page.getByText(/openai-compat/i).count(), 0);
  const go = page.getByRole('region', { name: 'OpenCode Go' });
  // Both keys have the same name in the limits, and different numbers.
  await seen(go.locator('.acct-row').nth(0).getByText('48% used'));
  await seen(go.locator('.acct-row').nth(1).getByText('3% used'));
  assert.match(await go.locator('.acct-row').nth(0).innerText(), /Key 1[\s\S]*0001[\s\S]*4\s*requests/);
  assert.equal(await go.getByRole('switch').count(), 1, 'only the provider has a switch');
  await seen(page.getByRole('region', { name: 'Experiential Labs' }).getByText('$5.40 of $20.00'));
  await go.getByRole('switch', { name: 'Use OpenCode Go' }).click();
  await toast(page, 'OpenCode Go turned off');
  assert.deepEqual(api.written('PATCH', '/providers/status').map((w) => w.body), [{ provider: 'opencode-go', disabled: true }]);
  await seen(go.getByText('Off. Its keys and models are not used.'));
  await page.getByRole('button', { name: 'Undo' }).click();
  await eventually(() => api.compat[0].disabled === false, 'the provider on again');
  await go.getByRole('link', { name: 'Manage OpenCode Go, Key 1' }).click();
  await seen(page.getByRole('heading', { name: 'Other providers' }));
}, { scale: 'live' });

test('a key has a sheet with every limit, and a link opens it', async ({ page }) => {
  await show(page, 'accounts?account=key%3Aopencode-go%3A1');
  const box = sheet(page, 'OpenCode Go, Key 1');
  for (const name of ['5-hour', 'Weekly', 'Monthly']) await seen(box.getByRole('meter', { name }));
  assert.equal(await box.getByRole('button', { name: /Rename|Remove|Renew/ }).count(), 0);
  await seen(box.getByRole('link', { name: 'Manage keys' }));
}, { scale: 'live' });

test('limits have one name, whatever the provider calls them', async ({ page }) => {
  await show(page, 'accounts');
  await seen(row(page, 'cedar@example.com').getByRole('meter', { name: 'Gemini weekly' }));
  await seen(row(page, 'cedar@example.com').getByRole('meter', { name: 'Gemini 5-hour' }));
  await seen(page.getByRole('region', { name: 'Codex' }).getByRole('meter', { name: '5-hour' }));
  assert.doesNotMatch(await page.locator('.view').innerText(), /Five Hour|Weekly Limit|Session \(/);
}, { scale: 'live' });

/* ------------------------------------------------------------------ LOOKS */

const SHEETS = ['account=claude-one%40example.com.json', 'account=claude-two%40example.com.json', 'view=forecast', 'add=1', 'add=claude', 'add=codex', 'add=kiro', 'add=gemini', 'add=file', 'add=claude&for=claude-two%40example.com.json'];
for (const width of [1360, 390, 320]) {
  test(`a real installation is readable and fits: ${width}px`, async ({ page }) => {
    const problems = [];
    for (const path of ['overview', 'accounts', 'accounts?account=claude-work%40example.org.json', 'accounts?account=key%3Aopencode-go%3A1']) {
      await show(page, path);
      await page.waitForTimeout(300);
      for (const check of [lowContrast, overflow, offStyle]) problems.push(...(await page.evaluate(check)).map((p) => `${path}: ${p}`));
    }
    assert.deepEqual(problems, []);
  }, { scale: 'live', viewport: { width, height: 844 } });
}
for (const theme of ['light', 'dark']) {
  for (const viewport of [{ width: 1360, height: 900 }, { width: 1024, height: 768 }, PHONE, { width: 320, height: 700 }]) {
    test(`both sheets are readable and fit: ${theme}, ${viewport.width}px`, async ({ page, context }) => {
      await context.addInitScript((t) => localStorage.setItem('vr_theme', t), theme);
      const problems = [];
      for (const path of ['accounts', 'overview', ...SHEETS.map((s) => `accounts?${s}`)]) {
        await show(page, path);
        await page.waitForTimeout(250);
        for (const check of [lowContrast, overflow, offStyle]) problems.push(...(await page.evaluate(check)).map((p) => `${path}: ${p}`));
      }
      assert.deepEqual(problems, []);
    }, { viewport });
  }
}
