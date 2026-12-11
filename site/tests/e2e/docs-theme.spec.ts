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
