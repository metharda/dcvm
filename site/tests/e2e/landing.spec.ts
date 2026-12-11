import { test, expect } from '@playwright/test';
import AxeBuilder from '@axe-core/playwright';
import site from '../../src/data/site.json' with { type: 'json' };
import { readDcvmVersion } from '../../src/lib/version';

test('h1 is the tagline', async ({ page }) => {
  await page.goto('./');
  await expect(page.locator('h1')).toHaveText(site.tagline);
});

test('header shows the dcvm version', async ({ page }) => {
  await page.goto('./');
  await expect(page.locator('header')).toContainText(`v${readDcvmVersion('../dcvm')}`);
});

test('copy button puts exactly the install command on the clipboard', async ({ page, context }) => {
  await context.grantPermissions(['clipboard-read', 'clipboard-write']);
  await page.goto('./');
  const button = page.getByRole('button', { name: /copy the install command/i }).first();
  await button.click();
  await expect(button).toHaveAttribute('data-copied', '');
  await expect(page.locator('.copy', { has: button }).locator('[aria-live="polite"]')).toHaveText('Copied');
  expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(site.install);
});

test('"Read it first" links to the installation docs', async ({ page }) => {
  await page.goto('./');
  await expect(page.getByRole('link', { name: 'Read it first' })).toHaveAttribute('href', '/dcvm/docs/installation/');
});

for (const [width, height] of [[320, 640], [375, 812]]) {
  test(`no sideways scroll at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height });
    await page.goto('./');
    const fits = await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth);
    expect(fits).toBe(true);
  });
}

test('section anchors exist in order', async ({ page }) => {
  await page.goto('./');
  const ids = await page.locator('main section[id]').evaluateAll((els) => els.map((el) => el.id));
  expect(ids).toEqual(['uses', 'agents', 'how', 'compare', 'install']);
});

test('no axe violations', async ({ page }) => {
  await page.goto('./');
  const results = await new AxeBuilder({ page }).analyze();
  expect(results.violations).toEqual([]);
});

test('every root-relative link is under /dcvm/', async ({ page }) => {
  await page.goto('./');
  const hrefs = await page.locator('a[href^="/"]').evaluateAll((els) => els.map((el) => el.getAttribute('href')));
  expect(hrefs.length).toBeGreaterThan(0);
  for (const href of hrefs) expect(href).toMatch(/^\/dcvm\//);
});
