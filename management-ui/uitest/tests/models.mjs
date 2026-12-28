/* Models: on and off, the fallback chain, prices, and the model sheet. */
import assert from 'node:assert/strict';
import { PHONE, test, eventually, seen, toast, focused, show } from '../harness.mjs';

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

/** The text of one row of the table, on one line. */
const rowText = async (page, id) => (await page.locator(`section[aria-labelledby="all-title"] [data-model="${id}"]`).innerText()).replace(/\s+/g, ' ');

test('prices are those of the price list, and Free is not No price', async ({ page, api }) => {
  api.models = api.models.slice(0, 16);
  api.pricing.models['example-model-1'] = { ...api.pricing.models['example-model-1'], input: 0.0375, output: 0 };
  await show(page, 'models');
  await seen(page.locator('[data-model="claude-opus-5-5"]', { hasText: '$4.00' }));
  assert.match(await rowText(page, 'claude-opus-5-5'), /2 ready \$4\.00 \$20\.00/);
  assert.match(await rowText(page, 'example-model-1'), /Off \$0\.0375 Free/, 'a small price is not rounded');
  await page.getByLabel('Search models', { exact: true }).fill('aion');
  assert.match(await rowText(page, 'aion-2.0'), /No price No price/);
  assert.ok(!(await rowText(page, 'aion-2.0')).includes('$'));
  await seen(page.getByText('Prices from models.dev, updated'));
});

test('models work without prices', async ({ page, api }) => {
  api.override.set('GET /pricing', { status: 500, body: { error: 'The price list could not be read.' } });
  await show(page, 'models');
  await seen(page.getByText("Couldn't load prices. The price list could not be read."));
  assert.match(await rowText(page, 'claude-opus-5-5'), /2 ready — —/);
  await page.getByRole('switch', { name: 'Serve claude-opus-5-5' }).click();
  await eventually(() => api.writes.length === 1, 'the write');
  // Before the first download the built-in prices are used, and say so.
  api.override.clear();
  api.pricing.updated_at = '';
  await page.reload();
  await seen(page.getByText('Prices that come with VibeRouter, checked Dec 22.'));
});

test('sorting by price puts the cheapest first and unknown prices last', async ({ page }) => {
  await show(page, 'models');
  await page.getByRole('radio', { name: 'Price' }).click();
  const ids = await page.locator('section[aria-labelledby="all-title"] .list-row').evaluateAll((rows) => rows.map((r) => r.dataset.model));
  assert.equal(ids[0], 'example-model-7', 'the free one');
  assert.equal(ids.at(-1), 'aion-2.0');
  assert.equal(await page.locator('.mt-group').count(), 0);
});

test('hundreds of models stay light, and search finds a model in a closed group', async ({ page }) => {
  await show(page, 'models');
  await seen(page.locator('.mt-group', { hasText: '240 models, 206 on' }));
  const nodes = await page.evaluate(() => document.querySelectorAll('body *').length);
  assert.ok(nodes <= 1500, `${nodes} elements`);
  const rows = page.locator('section[aria-labelledby="all-title"] .list-row');
  const closed = await rows.count();
  assert.equal(await page.locator('[data-model="vendor-12/example-model-204"]').count(), 0);
  await page.getByLabel('Search models', { exact: true }).fill('example-model-204');
  await seen(page.locator('[data-model="vendor-12/example-model-204"]'));
  await page.getByLabel('Search models', { exact: true }).fill('');
  await eventually(async () => (await rows.count()) === closed, 'the groups closed again');
  await page.getByRole('button', { name: /OpenRouter/ }).click();
  assert.equal(await rows.count(), 100, 'one page of rows');
  await page.getByRole('button', { name: 'Show 100 more' }).click();
  assert.equal(await rows.count(), 200);
  await page.getByLabel('Provider', { exact: true }).selectOption('codex');
  await seen(page.locator('[data-model="gpt-5.5-codex"]'));
  assert.equal(await rows.count(), 7);
  await page.getByLabel('Provider', { exact: true }).selectOption('all');
  await page.getByLabel('Search models', { exact: true }).fill('gpt-6-sol');
  await seen(page.getByText('Also found in the fallback chain above: gpt-6-sol'));
}, { scale: 'large' });

test('the model sheet has every price, who serves it, and closes with Back', async ({ page, api }) => {
  api.pricing.models['claude-haiku-5-5'].image_output = 30;
  await show(page, 'models');
  await page.getByRole('button', { name: 'claude-haiku-5-5', exact: true }).click();
  const sheet = page.getByRole('dialog', { name: 'claude-haiku-5-5' });
  await seen(sheet.getByText('4 of 6 accounts ready'));
  await seen(sheet.getByText('Prompts over 100K tokens'));
  const table = await sheet.getByRole('row').evaluateAll((rows) => rows.slice(1).map((r) => [...r.cells].map((c) => c.textContent)));
  assert.deepEqual(table, [
    ['New input', '$0.10', '$0.50'],
    ['Cached input', '$0.01', '$0.05'],
    ['Cache write, 5 min', '$0.125', '$0.625'],
    ['Cache write, 1 hour', '$0.20', '$1.00'],
    ['Output', '$0.50', '$2.50'],
    ['Image output', '$30.00', '—'],
  ]);
  await sheet.getByRole('button', { name: 'Add to chain' }).click();
  await toast(page, 'claude-haiku-5-5 added to the fallback chain');
  await seen(sheet.getByText('Step 4 in the fallback chain.'));
  await page.goBack();
  await sheet.waitFor({ state: 'detached' });
  await show(page, 'models?model=aion-2.0');
  await seen(page.getByRole('dialog').getByText('No list price is known for this model'));
  await show(page, 'models?model=claude-opus-5-5');
  await seen(page.getByRole('dialog').getByText('$37.50'));
  await page.getByRole('link', { name: 'Try in Playground' }).click();
  await eventually(async () => (await page.inputValue('#pg-model')) === 'claude-opus-5-5', 'the model in the Playground');
}, { scale: 'large' });

test('a model joins the chain from the picker', async ({ page, api }) => {
  await show(page, 'models');
  await page.getByRole('button', { name: 'Add a model' }).click();
  await page.locator('#chain-model').fill('sonnet 5-5');
  await page.keyboard.press('Enter');
  await page.locator('.chain-add button[type="submit"]').click();
  await eventually(() => api.chain.at(-1) === 'claude-sonnet-5-5', 'the new step');
  await eventually(async () => (await page.evaluate(() => document.activeElement.textContent)) === 'Add a model', 'focus back on the button');
});

test('a model row on a phone is two lines', async ({ page }) => {
  await show(page, 'models');
  await seen(page.locator('[data-model="claude-opus-5-5"]', { hasText: '2 ready · $4.00 in, $20.00 out' }));
  assert.equal((await page.locator('[data-model="claude-opus-5-5"]').boundingBox()).height, 60);
}, { viewport: PHONE, touch: true });
