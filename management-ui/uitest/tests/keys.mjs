/* API keys, other providers, settings, and errors the server explains. */
import assert from 'node:assert/strict';
import { test, eventually, seen, toast, show, copied, APP_KEY } from '../harness.mjs';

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

/* ------------------------------------------------------- OTHER PROVIDERS */

test('a provider is added from a preset with the models its key can use', async ({ page, api }) => {
  await show(page, 'keys');
  await page.getByRole('button', { name: 'Add a provider' }).click();
  const sheet = page.getByRole('dialog');
  await sheet.getByRole('button', { name: /OpenCode Go/ }).click();
  assert.equal(await sheet.getByLabel('Base URL').inputValue(), 'https://opencode.ai/zen/go/v1');
  await sheet.getByLabel('API key').fill('example-secret-key-7777');
  await sheet.getByRole('button', { name: 'Find models' }).click();
  await seen(sheet.getByText('example/coder-small'));
  const save = sheet.getByRole('button', { name: 'Add provider' });
  assert.ok(await save.isDisabled(), 'at least one model');
  await sheet.getByLabel('example/coder-small').check();
  // The name is taken, and the sheet keeps everything.
  await save.click();
  await seen(sheet.getByText('A provider with this name is already saved.'));
  await sheet.getByLabel('Name').fill('opencode-work');
  await save.click();
  await toast(page, 'added');
  await sheet.waitFor({ state: 'detached' });
  const headers = { 'User-Agent': 'viberouter/1.0', 'x-opencode-session': 'viberouter' };
  assert.deepEqual(api.written('POST', '/openai-compatibility').at(-1).body, {
    name: 'opencode-work', 'base-url': 'https://opencode.ai/zen/go/v1', 'api-key': 'example-secret-key-7777', headers, models: [{ name: 'example/coder-small', alias: 'example/coder-small' }],
  });
  await seen(page.locator('.key-provider', { hasText: 'Opencode Work' }).getByText('1 model, 1 key'));
  assert.ok(!(await page.evaluate(() => document.body.outerHTML + [...document.querySelectorAll('input')].map((i) => i.value).join())).includes('7777'), 'the key is gone from the page');
  await page.getByRole('button', { name: 'Add a provider' }).click();
  await page.getByRole('dialog').getByRole('button', { name: /Other/ }).click();
  assert.equal(await page.getByRole('dialog').getByLabel('API key').inputValue(), '');
});

test('models can be typed when a provider does not list them', async ({ page, api }) => {
  api.override.set('POST /openai-compatibility/models', { status: 502, body: { error: 'That address did not return a list of models. Check it and the key.' } });
  await show(page, 'keys');
  await page.getByRole('button', { name: 'Add a provider' }).click();
  const sheet = page.getByRole('dialog');
  await sheet.getByRole('button', { name: /Other/ }).click();
  await sheet.getByLabel('Name').fill('my-gateway');
  await sheet.getByLabel('Base URL').fill('https://gateway.example.com/v1');
  await sheet.getByRole('button', { name: 'Find models' }).click();
  await seen(sheet.getByText('That address did not return a list of models.'));
  await sheet.getByLabel('Search or add models').fill('house/model-1');
  await page.keyboard.press('Enter');
  await sheet.getByRole('button', { name: 'Add provider' }).click();
  await eventually(() => api.compat.some((p) => p.name === 'my-gateway' && p.models[0].name === 'house/model-1'), 'the provider');
});

test('a saved provider is switched, given a key and other models, and removed', async ({ page, api }) => {
  await show(page, 'keys');
  await page.getByRole('switch', { name: 'Use OpenCode Go' }).click();
  await eventually(() => api.compat[0].disabled, 'the provider off');
  assert.deepEqual(api.writes.at(-1).body, { provider: 'opencode-go', disabled: true });
  const menu = async (item) => {
    await page.getByRole('button', { name: 'More for OpenCode Go' }).click();
    await page.getByRole('menuitem', { name: item }).click();
  };
  await menu('Add key');
  await page.getByRole('dialog').getByLabel('API key').fill('example-secret-key-8888');
  await page.getByRole('dialog').getByRole('button', { name: 'Add key' }).click();
  await seen(page.getByText('1 model, 2 keys'));
  assert.equal(api.writes.at(-1).body.value['api-key-entries'].length, 2, 'the saved key goes along, masked');
  await menu('Edit models');
  await page.getByRole('dialog').getByLabel('example/chat').check();
  await page.getByRole('dialog').getByRole('button', { name: 'Save' }).click();
  await seen(page.getByText('2 models, 2 keys'));
  assert.deepEqual(api.compat[0].models.map((m) => m.name), ['glm-5.3-flash', 'example/chat']);
  await menu('Remove');
  await page.getByRole('button', { name: 'Remove provider' }).click();
  await seen(page.getByText('None added.'));
});

/* -------------------------------------------------------------- SETTINGS */

test('settings of the console are saved one at a time', async ({ page, api }) => {
  await show(page, 'settings');
  await page.getByLabel('Check limits every').selectOption('15');
  await toast(page, 'Limits are checked every 15 minutes');
  await page.getByLabel('Keep usage for').selectOption('90');
  await page.getByRole('button', { name: 'Cancel' }).click();
  assert.equal(api.settings.usage_keep_days, 400, 'deleting older days needs a yes');
  assert.equal(await page.getByLabel('Keep usage for').inputValue(), '400');
  await page.getByLabel('Keep usage for').selectOption('90');
  await page.getByRole('button', { name: 'Delete older usage' }).click();
  await eventually(() => api.settings.usage_keep_days === 90, 'the shorter time');
  await page.getByRole('switch', { name: 'Record usage' }).click();
  await page.getByRole('switch', { name: 'Keep prices up to date' }).click();
  await eventually(() => api.settings.prices_auto_update === false, 'the last write');
  assert.deepEqual(api.written('PATCH', '/console-settings').map((w) => w.body), [{ limits_refresh_minutes: 15 }, { usage_keep_days: 90 }, { usage_recording: false }, { prices_auto_update: false }]);
  await page.reload();
  await seen(page.getByLabel('Check limits every'));
  assert.equal(await page.getByLabel('Check limits every').inputValue(), '15');
  assert.equal(await page.getByRole('switch', { name: 'Record usage' }).getAttribute('aria-checked'), 'false');
  await page.getByRole('button', { name: 'Update prices' }).click();
  await seen(page.getByText('Prices from models.dev, updated today.'));
  await page.getByRole('button', { name: 'Delete usage history' }).click();
  await page.getByRole('button', { name: 'Delete history' }).click();
  await toast(page, 'Usage history deleted');
  await seen(page.getByText('Nothing is recorded yet.'));
});

test('the 5-hour limit of Codex can start by itself, except where the Mac app does it', async ({ page, api }) => {
  await show(page, 'settings');
  await seen(page.getByLabel('Check limits every'));
  const codex = page.getByRole('switch', { name: 'Start again after a reset' });
  assert.equal(await codex.count(), 0);
  api.client = { ...api.client, platform: 'linux', app: 'none' };
  await page.reload();
  await codex.click();
  await toast(page, 'Codex limits start again by themselves');
  await page.getByLabel('Wait after the reset').selectOption('10');
  await eventually(() => api.settings.auto_start_wait_minutes === 10, 'the wait');
  assert.deepEqual(api.written('PATCH', '/console-settings').map((w) => w.body), [{ auto_start_codex: true }, { auto_start_wait_minutes: 10 }]);
  assert.equal(await codex.getAttribute('aria-checked'), 'true');
});

test('a failed settings backend takes down only its own panel', async ({ page, api }) => {
  api.override.set('GET /console-settings', { status: 503, body: { error: 'VibeRouter is still starting.' } });
  await show(page, 'settings');
  await seen(page.getByText("Couldn't load these settings. VibeRouter is still starting."));
  await seen(page.getByRole('switch', { name: 'Debug output' }));
  await seen(page.getByText('Running since'));
});

test('diagnostics have no names, keys or addresses', async ({ page }) => {
  await show(page, 'settings');
  await seen(page.getByText('example-mac, macOS'));
  await page.getByRole('switch', { name: 'Hide email addresses' }).click();
  assert.equal(await page.evaluate(() => localStorage.getItem('vr_hide_email')), '1');
  await page.getByRole('button', { name: 'Copy diagnostics' }).click();
  await toast(page, 'It has no names, keys or addresses.');
  const text = await copied(page);
  assert.match(text, /VibeRouter 1\.5\.0[^]*Accounts: 4 \(ready 1, /);
  assert.doesNotMatch(text, /@|localhost|example|vr-/);
});
