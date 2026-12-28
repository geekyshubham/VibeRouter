/* The shared components, on the gallery page (uitest/gallery/main.tsx). */
import assert from 'node:assert/strict';
import { ORIGIN, eventually, focused, seen, test, toast } from '../harness.mjs';
import { lowContrast, offStyle, overflow } from '../checks.mjs';

const open = async (page) => {
  await page.goto(`${ORIGIN}/gallery.html`);
  await seen(page.locator('.view'));
};
const gallery = (name, run, options) => test(name, run, { gallery: true, ...options });

gallery('a sheet takes focus, keeps Tab inside, and gives focus back', async ({ page }) => {
  await open(page);
  const button = page.getByRole('button', { name: 'Open the sheet' });
  await button.focus();
  await page.keyboard.press('Enter');
  const sheet = page.getByRole('dialog', { name: 'Add a Codex account' });
  await seen(sheet);
  assert.equal(await page.evaluate(() => document.activeElement.textContent), 'Add a Codex account', 'focus is on the title');
  for (let i = 0; i < 12; i++) {
    await page.keyboard.press('Tab');
    assert.ok(await sheet.evaluate((e) => e.contains(document.activeElement)), `Tab ${i + 1} stays inside`);
  }
  await sheet.getByRole('button', { name: 'Close' }).focus();
  await page.keyboard.press('Shift+Tab');
  assert.equal(await page.evaluate(() => document.activeElement.textContent), 'Done', 'Shift+Tab goes around');
  await page.keyboard.press('Escape');
  await sheet.waitFor({ state: 'detached' });
  assert.equal(await page.evaluate(() => document.activeElement.textContent), 'Open the sheet');
  await button.click();
  await page.locator('.scrim').click({ position: { x: 20, y: 20 } });
  await sheet.waitFor({ state: 'detached' });
});

gallery('Esc closes only what is on top', async ({ page }) => {
  await open(page);
  await page.getByRole('button', { name: 'Open the sheet' }).click();
  const sheet = page.getByRole('dialog', { name: 'Add a Codex account' });
  await page.getByRole('button', { name: 'More for Codex' }).click();
  await seen(page.getByRole('menu'));
  await page.keyboard.press('Escape');
  await page.getByRole('menu').waitFor({ state: 'detached' });
  assert.ok(await sheet.isVisible(), 'the sheet stays');
  assert.equal(await focused(page), 'More for Codex');
  await page.keyboard.press('Enter');
  await page.keyboard.press('End');
  await page.keyboard.press('Enter');
  await seen(page.getByRole('alertdialog'));
  await page.keyboard.press('Escape');
  await page.getByRole('alertdialog').waitFor({ state: 'detached' });
  assert.ok(await sheet.isVisible(), 'the sheet stays under the dialog');
  await eventually(async () => (await focused(page)) === 'More for Codex', 'focus back on the button');
});

gallery('a menu works with arrow keys, letters and Esc', async ({ page }) => {
  await open(page);
  const button = page.getByRole('button', { name: 'More for this table' });
  const at = () => page.evaluate(() => document.activeElement.querySelector('.menu-text')?.firstChild.textContent);
  await button.focus();
  await page.keyboard.press('ArrowDown');
  await eventually(async () => (await at()) === 'Rename', 'the first item');
  assert.equal(await button.getAttribute('aria-expanded'), 'true');
  await page.keyboard.press('ArrowUp');
  assert.equal(await at(), 'Remove', 'goes around');
  await page.keyboard.press('Home');
  await page.keyboard.press('c');
  assert.equal(await at(), 'Copy file name', 'a letter jumps');
  await page.waitForTimeout(650);
  await page.keyboard.type('ren');
  assert.equal(await at(), 'Rename', 'letters add up');
  await page.keyboard.press('ArrowDown');
  assert.equal(await at(), 'Renew sign-in now');
  await seen(page.getByText('Another program renews this sign-in.'));
  await page.keyboard.press('Enter');
  assert.ok(await page.getByRole('menu').isVisible(), 'a disabled item does nothing');
  await page.keyboard.press('Escape');
  await page.getByRole('menu').waitFor({ state: 'detached' });
  assert.equal(await focused(page), 'More for this table');
  await button.click();
  await page.getByRole('menuitem', { name: 'Copy file name' }).click();
  await toast(page, 'Copied');
  await button.click();
  await page.getByRole('heading', { name: 'Components' }).click();
  await page.getByRole('menu').waitFor({ state: 'detached' });
});

gallery('a menu near the bottom opens upward', async ({ page }) => {
  await open(page);
  const button = page.getByRole('button', { name: 'More for this table' });
  await button.evaluate((e) => window.scrollBy(0, e.getBoundingClientRect().bottom - innerHeight + 20));
  await button.click();
  const [menu, from] = [await page.getByRole('menu').boundingBox(), await button.boundingBox()];
  assert.ok(menu.y + menu.height <= from.y, JSON.stringify({ menu, from }));
});

gallery('columns are one tab stop, and the table has the same numbers', async ({ page }) => {
  await open(page);
  const chart = page.getByRole('group', { name: 'Spend per day by provider' });
  assert.equal(await chart.locator('.activity-col[tabindex="0"]').count(), 1);
  await chart.locator('.activity-col[tabindex="0"]').focus();
  await page.keyboard.press('ArrowLeft');
  const label = await focused(page);
  assert.match(label, /^Dec 27: \$93\.10 in total, Claude \$41\.80, Codex \$19\.00, /);
  assert.match(label, /Other \$6\.65, Failed attempts 5$/, 'the sixth and seventh provider are together');
  await seen(page.locator('.chart-tip', { hasText: '$41.80' }));
  const wide = await chart.locator('.seg-ok').evaluateAll((els) => Math.max(...els.map((e) => e.offsetWidth)));
  assert.ok(wide <= 40, `${wide}px wide`);
  await page.getByRole('button', { name: 'Show as table' }).first().click();
  const row = page.getByRole('row', { name: /^Dec 27/ });
  assert.deepEqual((await row.locator('td').allInnerTexts()).slice(0, 2), ['$41.80', '$19.00']);
  assert.deepEqual((await row.locator('td').allInnerTexts()).slice(-2), ['$93.10', '5']);
});

gallery('a table sorts by its heads, with unknown values last', async ({ page }) => {
  await open(page);
  const table = page.getByRole('table', { name: 'Usage by model' });
  const first = () => table.locator('tbody tr td:first-child').first().innerText();
  await page.getByRole('button', { name: 'Show all 5' }).click();
  const last = async () => (await table.locator('tbody tr td:first-child').last().innerText()).trim();
  assert.equal(await last(), 'grok-4-6');
  await table.getByRole('button', { name: 'Spend' }).click();
  assert.equal(await table.getByRole('columnheader', { name: 'Spend' }).getAttribute('aria-sort'), 'ascending');
  assert.equal((await first()).trim(), 'gemini-3.8-flash-high');
  assert.equal(await last(), 'grok-4-6', 'no price stays last');
  await table.getByRole('button', { name: 'Show details' }).click();
  await seen(page.getByText('This model has no list price'));
});

gallery('gemini-cli and xai show the logo and one name', async ({ page }) => {
  await open(page);
  for (const [key, name] of [['gemini', 'Gemini'], ['grok', 'Grok']]) {
    const tile = page.locator(`.tile[data-provider="${key}"]`).nth(1);
    assert.equal(await tile.locator('i').count(), 1, `${key} has a mark`);
    assert.equal((await tile.locator('xpath=..').innerText()).trim(), name);
  }
});

for (const theme of ['light', 'dark']) {
  for (const width of [1360, 390, 320]) {
    gallery(`components are readable and fit: ${theme}, ${width}px`, async ({ page, context }) => {
      await context.addInitScript((t) => localStorage.setItem('vr_theme', t), theme);
      const problems = [];
      const check = async (where) => {
        for (const p of [...(await page.evaluate(lowContrast)), ...(await page.evaluate(overflow)), ...(await page.evaluate(offStyle))]) problems.push(`${where}: ${p}`);
      };
      await open(page);
      await page.waitForTimeout(300);
      await check('page');
      await page.getByRole('button', { name: 'More for this table' }).click();
      await page.waitForTimeout(100);
      await check('menu');
      await page.keyboard.press('Escape');
      await page.getByRole('button', { name: 'Open the sheet' }).click();
      await page.waitForTimeout(100);
      await check('sheet');
      assert.deepEqual(problems, []);
    }, { viewport: { width, height: 900 } });
  }
}
