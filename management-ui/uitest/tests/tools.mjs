/* Tool setup and the Playground. */
import assert from 'node:assert/strict';
import { PHONE, REMOTE_ORIGIN, test, eventually, seen, show, copied, APP_KEY, CLIENT } from '../harness.mjs';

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
  api.reply = { status: 429, body: { error: { message: 'RESOURCE_EXHAUSTED', code: 'quota' } } };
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

test('tool instructions hide the key on screen and copy the real one', async ({ page }) => {
  await show(page, 'tools');
  let before = '';
  for (const tool of ['Claude Code', 'Codex', 'OpenCode', 'Factory Droid', 'Gemini CLI', 'Any other tool']) {
    await page.getByRole('button', { name: tool, exact: true }).click();
    const shown = await page.locator('.code').first().innerText();
    assert.ok(shown.includes(CLIENT), `${tool} shows the address`);
    assert.ok(!shown.includes(APP_KEY), `${tool} hides the key`);
    await page.locator('.snippet').first().getByRole('button').click();
    await eventually(async () => {
      const text = await copied(page);
      // Not what the tool before it left there.
      return text.includes(APP_KEY) && text.includes(CLIENT) && text.split('\n')[0] === shown.split('\n')[0].trimEnd() && text !== before;
    }, `${tool} copies the key`);
    before = await copied(page);
  }
});

test('from another device the tool gets the public address, and either can be chosen', async ({ page }) => {
  await show(page, 'tools', REMOTE_ORIGIN);
  await seen(page.locator('.code', { hasText: `ANTHROPIC_BASE_URL="${REMOTE_ORIGIN}"` }));
  assert.equal(await page.getByText('menu bar').count(), 0);
  await page.getByRole('radio', { name: 'On raspberrypi' }).click();
  await seen(page.locator('.code', { hasText: `ANTHROPIC_BASE_URL="${CLIENT}"` }));
  await page.locator('.snippet').first().getByRole('button').click();
  await eventually(async () => (await copied(page)).includes(CLIENT), 'the copied address');
  await page.locator('#tool-model').fill('gpt 5.5');
  await page.keyboard.press('Enter');
  await page.getByRole('button', { name: 'Test it' }).click();
  await eventually(async () => (await page.inputValue('#pg-model')) === 'gpt-5.5', 'the same model in the Playground');
}, { scale: 'pi' });

test('a reply says what it took and what it costs at list price', async ({ page, api }) => {
  api.reply.body.usage = { prompt_tokens: 20_000, completion_tokens: 1000, total_tokens: 21_000, prompt_tokens_details: { cached_tokens: 10_000 } };
  await show(page, 'playground?model=claude-opus-5-5');
  await page.getByRole('button', { name: 'Say hello in five words.' }).click();
  // 10,000 new at $4, 10,000 cached at $0.40 and 1,000 out at $20 per 1M.
  await seen(page.locator('.msg.assistant', { hasText: '20,000 tokens in, 1,000 out' }).getByText('about $0.06'));
  await page.locator('#pg-model').fill('aion');
  await page.keyboard.press('Enter');
  await page.getByLabel('Message').fill('Hello');
  await page.keyboard.press('Enter');
  const second = page.locator('.msg.assistant', { hasText: 'aion-2.0' });
  await seen(second.getByText('20,000 tokens in'));
  assert.ok(!(await second.innerText()).includes('$'), 'no price, no cost');
});

test('on a phone the model name opens the request settings', async ({ page }) => {
  await show(page, 'playground');
  assert.equal(await page.locator('#pg-model').count(), 0);
  await page.getByRole('button', { name: /^Model claude-sonnet-5-5/ }).click();
  const sheet = page.getByRole('dialog', { name: 'Request' });
  await sheet.locator('#pg-model').fill('opus 5-5');
  await page.keyboard.press('Enter');
  await sheet.getByRole('button', { name: 'Close' }).click();
  await seen(page.getByRole('button', { name: /^Model claude-opus-5-5/ }));
}, { viewport: PHONE });
