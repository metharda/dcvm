import AxeBuilder from '@axe-core/playwright';
import { test, expect, type Page } from '@playwright/test';

const toggle = (page: Page, panel: 'nav' | 'toc') => page.locator(`header .panel-toggle[data-panel="${panel}"]`);
const box = async (page: Page, selector: string) => (await page.locator(selector).first().boundingBox())!;

test.use({ viewport: { width: 1920, height: 1000 } });

test('"On this page" sits next to the text, not at the far edge', async ({ page }) => {
  await page.goto('docs/usage/');
  const text = await box(page, '.main-pane .sl-markdown-content');
  const toc = await box(page, '#dcvm-toc');
  expect(toc.x - (text.x + text.width)).toBeLessThan(64);
});

test('both sidebars slide away and back, and stay as left after a reload', async ({ page }) => {
  await page.goto('docs/usage/');
  for (const [panel, pane] of [
    ['nav', '#starlight__sidebar'],
    ['toc', '#dcvm-toc'],
  ] as const) {
    await expect(toggle(page, panel)).toHaveAttribute('aria-expanded', 'true');
    await toggle(page, panel).click();
    await expect(toggle(page, panel)).toHaveAttribute('aria-expanded', 'false');
    await expect(toggle(page, panel)).toHaveAccessibleName(/^Show the /);
    await expect(page.locator(pane)).toBeHidden();
  }
  await page.reload();
  await expect(page.locator('#starlight__sidebar')).toBeHidden();
  await expect(page.locator('#dcvm-toc')).toBeHidden();
  await toggle(page, 'nav').click();
  await toggle(page, 'toc').click();
  await expect(page.locator('#starlight__sidebar')).toBeVisible();
  await expect(page.locator('#dcvm-toc')).toBeVisible();
  await expect(toggle(page, 'toc')).toHaveAccessibleName('Hide the page outline');
});

test('a hidden sidebar takes its links out of the tab order', async ({ page }) => {
  await page.goto('docs/usage/');
  await toggle(page, 'nav').click();
  await expect(page.locator('#starlight__sidebar')).toBeHidden();
  for (let i = 0; i < 6; i++) await page.keyboard.press('Tab');
  expect(await page.evaluate(() => !!document.activeElement?.closest('#starlight__sidebar'))).toBe(false);
});

test('no axe violations in the toggles and sidebars', async ({ page }) => {
  await page.goto('docs/usage/');
  const results = await new AxeBuilder({ page }).include('header .panel-toggle').include('#dcvm-toc').include('#starlight__sidebar').analyze();
  expect(results.violations).toEqual([]);
});

test.describe('on a phone', () => {
  test.use({ viewport: { width: 390, height: 800 } });

  test('the toggles stay out of the way of the mobile menu', async ({ page }) => {
    await page.goto('docs/usage/');
    await expect(toggle(page, 'nav')).toBeHidden();
    await expect(toggle(page, 'toc')).toBeHidden();
    await expect(page.locator('mobile-starlight-toc summary')).toBeVisible();
  });
});
