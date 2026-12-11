import { test, expect } from '@playwright/test';

test.use({ colorScheme: 'light' });

test('docs stay dark when the OS prefers light', async ({ page }) => {
  await page.goto('docs/usage/');
  const state = await page.evaluate(() => ({
    theme: document.documentElement.dataset.theme,
    scheme: getComputedStyle(document.documentElement).colorScheme,
    bg: getComputedStyle(document.body).backgroundColor,
  }));
  expect(state.theme).toBe('dark');
  expect(state.scheme).toBe('dark');
  expect(state.bg).toBe('rgb(24, 24, 37)');
});

test("docs load the site's fonts, with the wordmark in the text face", async ({ page }) => {
  await page.goto('docs/users/');
  await page.evaluate(() => document.fonts.ready);
  const state = await page.evaluate(() => ({
    loaded: [...document.fonts].filter((f) => f.status === 'loaded').map((f) => f.family).sort(),
    title: getComputedStyle(document.querySelector('.site-title')!).fontFamily,
  }));
  expect(state.loaded).toEqual(['Atkinson Hyperlegible Next Variable', 'JetBrains Mono Variable']);
  expect(state.title).toMatch(/^"Atkinson Hyperlegible Next Variable"/);
});
