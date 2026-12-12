import AxeBuilder from '@axe-core/playwright';
import { test, expect, type Page } from '@playwright/test';

const toggle = (page: Page, panel: 'nav' | 'toc') => page.locator(`header .panel-toggle[data-panel="${panel}"]`);
const box = async (page: Page, selector: string) => (await page.locator(selector).first().boundingBox())!;

test.use({ viewport: { width: 1920, height: 1000 } });

test('the text starts at the left of its column, and code uses the whole column up to "On this page"', async ({ page }) => {
  await page.goto('docs/usage/');
  const nav = await box(page, '#starlight__sidebar');
  const title = await box(page, '.main-pane h1');
  const code = await box(page, '.main-pane .expressive-code');
  const toc = await box(page, '#dcvm-toc');
  expect(title.x - (nav.x + nav.width)).toBeLessThan(64);
  expect(toc.x - (code.x + code.width)).toBeLessThan(64);
  expect(toc.x + toc.width).toBe(1920);
});

const drag = async (page: Page, panel: 'nav' | 'toc', toX: number) => {
  const handle = await box(page, `.resizer[data-panel="${panel}"]`);
  await page.mouse.move(handle.x + handle.width / 2, 500);
  await page.mouse.down();
  await page.mouse.move(toX, 500, { steps: 6 });
  await page.mouse.up();
};

test('dragging an edge resizes a sidebar, and the width stays after a reload', async ({ page }) => {
  await page.goto('docs/usage/');
  await drag(page, 'nav', 240);
  await drag(page, 'toc', 1920 - 360);
  await page.reload();
  expect(Math.round((await box(page, '#starlight__sidebar')).width)).toBe(240);
  expect(Math.round((await box(page, '#dcvm-toc')).width)).toBe(360);
  await expect(page.locator('.resizer[data-panel="nav"]')).toHaveAttribute('aria-valuenow', '240');
});

test('dragging past the edge hides a sidebar, dragging back out shows it, double-click resets it', async ({ page }) => {
  await page.goto('docs/usage/');
  await drag(page, 'nav', 40);
  await expect(page.locator('#starlight__sidebar')).toBeHidden();
  await expect(toggle(page, 'nav')).toHaveAttribute('aria-expanded', 'false');
  await drag(page, 'nav', 260);
  await expect(page.locator('#starlight__sidebar')).toBeVisible();
  expect(Math.round((await box(page, '#starlight__sidebar')).width)).toBe(260);
  await page.locator('.resizer[data-panel="nav"]').dblclick();
  expect(Math.round((await box(page, '#starlight__sidebar')).width)).toBe(300);
});

test('the edges resize from the keyboard too', async ({ page }) => {
  await page.goto('docs/usage/');
  const handle = page.locator('.resizer[data-panel="toc"]');
  await handle.focus();
  await page.keyboard.press('ArrowLeft');
  await expect(handle).toHaveAttribute('aria-valuenow', '256');
  await page.keyboard.press('End');
  await expect(handle).toHaveAttribute('aria-valuenow', '480');
  await page.keyboard.press('Enter');
  await expect(page.locator('#dcvm-toc')).toBeHidden();
  await expect(handle).toHaveAttribute('aria-valuenow', '0');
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
  const results = await new AxeBuilder({ page }).include('header .panel-toggle').include('.resizer').include('#dcvm-toc').include('#starlight__sidebar').analyze();
  expect(results.violations).toEqual([]);
});

test.describe('on a phone', () => {
  test.use({ viewport: { width: 390, height: 800 } });

  test('the toggles stay out of the way of the mobile menu', async ({ page }) => {
    await page.goto('docs/usage/');
    await expect(toggle(page, 'nav')).toBeHidden();
    await expect(toggle(page, 'toc')).toBeHidden();
    await expect(page.locator('.resizer')).toHaveCount(2);
    for (const handle of await page.locator('.resizer').all()) await expect(handle).toBeHidden();
    await expect(page.locator('mobile-starlight-toc summary')).toBeVisible();
  });
});
