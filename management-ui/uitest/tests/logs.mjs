/* Logs and failed requests. */
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { PHONE, test, seen, show } from '../harness.mjs';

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

test('a failed request shows its model and reason before it is opened', async ({ page, api }) => {
  api.errorLogs.push({ name: 'error-v1-messages-2026-12-21T101500-cd34.log', size: 5_000_000, modified: 1_798_000_000 });
  await show(page, 'logs?view=failed');
  await seen(page.locator('.failed-head', { hasText: 'gpt-6-sol' }).getByText('Every account for this model has reached its limit.'));
  await seen(page.locator('.failed-head', { hasText: 'Messages' }).getByText('Open to see why'));
  assert.equal(api.reads.filter((p) => p.includes('cd34')).length, 0, 'a very large file waits');
});

test('on a phone the level of a log line is a mark', async ({ page }) => {
  await show(page, 'logs');
  const mark = page.locator('.log-lvl.error').first();
  await seen(mark);
  const box = await mark.boundingBox();
  assert.deepEqual([box.width, box.height], [6, 6]);
  assert.equal(await mark.textContent(), 'error');
}, { viewport: PHONE });

test('a failed request with a bare 429 is not called a limit', async ({ page, api }) => {
  api.errorLog = api.errorLog.replace(/\{"error":.*\}\n$/, '{"type":"error","error":{"type":"rate_limit_error","message":"Error"}}\n');
  await show(page, 'logs?view=failed');
  await seen(page.locator('.failed-why', { hasText: 'The provider refused the request for now (429).' }));
  assert.equal(await page.getByText(/reached its limit/).count(), 0);
});
