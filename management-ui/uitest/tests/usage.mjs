/* Usage: ranges, totals, the breakdown and export. */
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { overflow } from '../checks.mjs';
import { usageSummary } from '../fixtures.mjs';
import { PHONE, eventually, localDay, seen, show, test, toast } from '../harness.mjs';

/** The query of every GET /usage/summary the page sends. */
const summaries = (page) => {
  const list = [];
  page.on('request', (r) => {
    const url = new URL(r.url());
    if (url.pathname.endsWith('/usage/summary')) list.push(Object.fromEntries(url.searchParams));
  });
  return list;
};
const total = (page, text) => seen(page.locator('.usage-total', { hasText: text }));
/** Answers /usage/summary with a changed copy of the normal answer. */
const answerWith = (api, change) =>
  api.override.set('GET /usage/summary', {
    status: 200,
    get body() {
      const from = localDay(-6);
      const s = usageSummary({ from, to: localDay() }, api);
      change(s);
      return s;
    },
  });

test('usage covers a range of days and exports it', async ({ page }) => {
  await show(page, 'usage');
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

test('a range is one request, and stays in the address', async ({ page, api }) => {
  const asked = summaries(page);
  await show(page, 'usage');
  await total(page, '$52.62');
  asked.length = 0;
  await page.getByRole('radio', { name: '30 days' }).click();
  await total(page, '$70.16');
  assert.deepEqual(asked.map((q) => [q.from, q.to, q.source]), [[localDay(-29), localDay(), 'router']]);
  assert.ok(asked[0].tz);
  assert.equal(api.reads.filter((p) => p === '/usage-daily').length, 0, 'nothing is read day by day');
  await page.reload();
  await total(page, '$70.16');
  assert.equal(await page.getByRole('radio', { name: '30 days' }).getAttribute('aria-checked'), 'true');
});

test('one day is shown by the hour, and the arrows step through days', async ({ page }) => {
  await show(page, 'usage');
  await page.getByRole('radio', { name: 'Today' }).click();
  await seen(page.getByRole('heading', { name: 'Spend per hour' }));
  await total(page, '$17.54');
  assert.ok((await page.locator('.activity-col').count()) >= 23, 'every hour of the day');
  assert.ok(await page.getByRole('button', { name: 'Next day' }).isDisabled());
  await page.getByRole('button', { name: 'Previous day' }).click();
  await seen(page.locator('.usage-total', { hasText: 'Yesterday' }));
  await page.getByRole('button', { name: 'Next day' }).click();
  await eventually(async () => (await page.getByRole('radio', { name: 'Today' }).getAttribute('aria-checked')) === 'true', 'back on today');
  await page.getByRole('radio', { name: 'Custom' }).click();
  await page.getByLabel('From', { exact: true }).fill(localDay(-9));
  await total(page, '$70.16');
});

test('chart, table and total agree', async ({ page }) => {
  await show(page, 'usage');
  await total(page, '$52.62');
  for (const [unit, sum] of [['Spend', '$17.54'], ['Tokens', '2.4M'], ['Requests', '162']]) {
    await page.getByRole('radio', { name: unit, exact: true }).click();
    await seen(page.getByRole('heading', { name: `${unit} per day` }));
    assert.match(await page.locator('.activity-col').last().getAttribute('aria-label'), new RegExp(`^Today: ${sum.replace(/[$.]/g, '\\$&')} in total`));
    await page.getByRole('button', { name: 'Show as table' }).click();
    const cells = await page.locator('.chart-table tbody tr').last().locator('td').allInnerTexts();
    assert.equal(cells.at(-2), sum, `${unit} in the table`);
    await page.getByRole('button', { name: 'Show as chart' }).click();
  }
});

test('usage is split by model, provider and account', async ({ page }) => {
  await show(page, 'usage');
  const row = (name, table) => page.getByRole('table', { name: table }).getByRole('row', { name });
  await seen(row(/claude-opus-5-5 .*\$4\.00 \/ \$20\.00 \$37\.50/, 'Usage by model'));
  await seen(row(/=claude, "quoted" 6 4\.5 credits .*Paid in credits \$0\.12/, 'Usage by model'));
  await page.getByRole('radio', { name: 'Provider' }).click();
  await seen(row(/Claude .*90% \$47\.25/, 'Usage by provider'));
  await page.getByRole('radio', { name: 'Account' }).click();
  await seen(page.getByRole('link', { name: 'one@example.com' }));
  await seen(row(/old@example\.com removed/, 'Usage by account'));
  await page.getByRole('table').getByRole('link', { name: 'one@example.com' }).click();
  assert.match(page.url(), /\/accounts\?account=claude-one%40example\.com\.json$/);
});

test('a model without a list price is named and is not $0', async ({ page, api }) => {
  answerWith(api, (s) => {
    s.models.push({ ...s.models[0], provider: 'openrouter', model: 'aion-2.0', price: null, requests: 7, cost_usd: 0, unpriced_tokens: 97_000 });
    s.totals.unpriced_tokens = 97_000;
  });
  await show(page, 'usage');
  await total(page, '$52.62');
  await seen(page.getByText('aion-2.0 has no list price, so its 97K tokens are not in the total.'));
  const row = page.getByRole('table').getByRole('row', { name: /aion-2\.0/ });
  assert.match(await row.innerText(), /No list price\s+No price/);
  assert.ok(!(await row.innerText()).includes('$0'));
});

test('when nothing has a price the figure is tokens', async ({ page, api }) => {
  answerWith(api, (s) => {
    s.models = [{ ...s.models[0], model: 'aion-2.0', price: null, cost_usd: 0, unpriced_tokens: s.models[0].tokens.total }];
    s.totals = { ...s.totals, cost_usd: 0, unpriced_tokens: s.totals.tokens.total };
  });
  await show(page, 'usage');
  await seen(page.locator('.usage-total.big', { hasText: '7.2M tokens' }));
  assert.equal(await page.locator('.usage-totals').getByText('$').count(), 0);
});

test('the days before are compared only when they are complete', async ({ page, api }) => {
  await show(page, 'usage');
  await total(page, '$52.62');
  assert.equal(await page.getByText(/than the 7 days before/).count(), 0);
  answerWith(api, (s) => Object.assign(s.previous, { complete: true, cost_usd: 40.82 }));
  await page.reload();
  await seen(page.getByText('$11.80 more than the 7 days before'));
});

test('the two histories are shown one at a time and never added', async ({ page, api }) => {
  const asked = summaries(page);
  await show(page, 'usage');
  await total(page, '$52.62');
  await seen(page.getByText('These overlap, so they are never added together.'));
  asked.length = 0;
  await page.getByRole('radio', { name: 'All tools on this Mac' }).click();
  await seen(page.getByText('What the tools on this Mac used'));
  await total(page, '$52.62');
  assert.deepEqual(asked.map((q) => q.source), ['device']);
  assert.equal(await page.locator('.usage-totals, .chart').getByText('Failed attempts').count(), 0);
  assert.equal(await page.getByRole('radio', { name: 'Account' }).count(), 0);
  await page.getByRole('radio', { name: 'Today' }).click();
  await seen(page.getByText('Hours are not recorded for this source.'));
  // Only the Mac's history: it is shown without a choice.
  api.days = [];
  await show(page, 'models');
  await show(page, 'usage');
  await page.reload();
  await seen(page.getByText('What the tools on this Mac used'));
  await total(page, '$52.62');
  assert.equal(await page.getByRole('radio', { name: 'Through VibeRouter' }).count(), 0);
});

test('usage says why it is empty', async ({ page, api }) => {
  await show(page, 'usage');
  await seen(page.getByRole('heading', { name: 'Nothing recorded yet' }));
  assert.ok(await page.getByRole('button', { name: 'Export CSV' }).isDisabled());
  assert.ok(!(await page.locator('.view').innerText()).includes('$'), 'no made-up zero');
  api.days = [localDay(-9)];
  await page.reload();
  await seen(page.getByRole('heading', { name: 'No usage in these days' }));
  await seen(page.getByText('Recorded history starts'));
  api.settings.usage_recording = false;
  await page.reload();
  await seen(page.getByText('Usage is not being recorded.'));
  await page.getByRole('button', { name: 'Turn on' }).click();
  await toast(page, 'Usage is being recorded');
  await page.getByText('Usage is not being recorded.').waitFor({ state: 'detached' });
  assert.deepEqual(api.written('PATCH', '/console-settings').map((w) => w.body), [{ usage_recording: true }]);
}, { scale: 'empty' });

test('usage that cannot be loaded says so', async ({ page, api }) => {
  api.override.set('GET /usage/summary', { status: 500, body: { error: 'The usage history could not be read.' } });
  await show(page, 'usage');
  await seen(page.getByText("Couldn't load usage. The usage history could not be read."));
  api.override.clear();
  await page.getByRole('button', { name: 'Retry' }).click();
  await total(page, '$52.62');
});

test('usage works on a phone', async ({ page }) => {
  await show(page, 'usage');
  await total(page, '$52.62');
  const item = page.getByRole('list', { name: 'Usage by model' }).getByRole('listitem').first();
  assert.match((await item.innerText()).replace(/\s+/g, ' '), /claude-opus-5-5 \$37\.50 Requests 240 New input 504K From cache 2\.9M Output 108K/);
  await page.getByRole('radio', { name: 'Custom' }).click();
  await seen(page.getByLabel('To', { exact: true }));
  assert.deepEqual(await page.evaluate(overflow), []);
}, { viewport: PHONE });
