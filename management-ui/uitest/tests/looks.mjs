/* Looks: contrast, fit and the rules of the design on every page. */
import assert from 'node:assert/strict';
import { PAGES, show, test } from '../harness.mjs';
import { lowContrast, offStyle, overflow } from '../checks.mjs';

const settle = (page) => page.waitForTimeout(300);
const light = (context, theme) => context.addInitScript((t) => localStorage.setItem('vr_theme', t), theme);

for (const theme of ['light', 'dark']) {
  for (const width of [1360, 390, 320]) {
    test(`every page is readable and fits: ${theme}, ${width}px`, async ({ page, context }) => {
      await light(context, theme);
      const problems = [];
      const check = async (where) => {
        for (const p of [...(await page.evaluate(lowContrast)), ...(await page.evaluate(overflow)), ...(await page.evaluate(offStyle))]) problems.push(`${where}: ${p}`);
      };
      for (const path of PAGES) {
        await show(page, path);
        await settle(page);
        if (path === 'keys') await page.getByRole('button', { name: 'Add Anthropic (Claude) key' }).click();
        if (path === 'accounts') await page.getByRole('button', { name: 'Add account' }).first().click();
        await settle(page);
        assert.equal(await page.evaluate(() => document.documentElement.dataset.theme), theme);
        await check(path);
      }
      assert.deepEqual(problems, []);
    }, { viewport: { width, height: 900 } });
  }
  test(`twenty accounts fit on a phone: ${theme}`, async ({ page, context }) => {
    await light(context, theme);
    const problems = [];
    for (const path of ['overview', 'accounts', 'usage', 'models']) {
      await show(page, path);
      await settle(page);
      for (const p of [...(await page.evaluate(lowContrast)), ...(await page.evaluate(overflow)), ...(await page.evaluate(offStyle))]) problems.push(`${path}: ${p}`);
    }
    assert.deepEqual(problems, []);
  }, { scale: 'large', viewport: { width: 390, height: 844 } });
}
