import { test, expect, type Page } from '@playwright/test';

const agents = (page: Page) => page.locator('#agents');

test('the exit-code table has a row per status, read from lib/agents.md', async ({ page }) => {
  await page.goto('./');
  const rows = agents(page).locator('table tbody tr');
  await expect(rows).toHaveCount(8);
  await expect(rows.locator('td:first-child')).toHaveText(['0', '1', '2', '69', '70', '75', '77', '130']);
  await expect(rows.filter({ has: page.locator('td:first-child', { hasText: /^77$/ }) })).toContainText('quota-exceeded');
});

test('the section shows figures 1-3 and the three agent recordings', async ({ page }) => {
  await page.goto('./');
  const figures = await agents(page)
    .locator('figure[data-figure]')
    .evaluateAll((els) => els.map((el) => (el as HTMLElement).dataset.figure));
  expect(figures).toEqual(['agent-loop', 'socket', 'isolation']);
  await expect(agents(page).locator('figure.recording h3')).toHaveText([
    'A real coding agent using dcvm',
    'Owners can’t reach each other',
    'Leases, retries and errors',
  ]);
});

test('its doc links point at headings that exist', async ({ page }) => {
  await page.goto('./');
  const hrefs = await agents(page)
    .locator('a[href^="/dcvm/docs/"]')
    .evaluateAll((els) => els.map((el) => el.getAttribute('href')!));
  expect(hrefs).toEqual(['/dcvm/docs/users/#remote-agents-over-ssh', '/dcvm/docs/compatibility/#errors']);
  for (const href of hrefs) {
    const [path, id] = href.split('#');
    await page.goto(path);
    await expect(page.locator(`[id="${id}"]`)).toHaveCount(1);
  }
});

for (const width of [320, 375]) {
  test(`at ${width}px the table scrolls inside its own box`, async ({ page }) => {
    await page.setViewportSize({ width, height: 800 });
    await page.goto('./');
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    const scroll = agents(page).locator('table').locator('..');
    expect(await scroll.evaluate((el) => el.scrollWidth > el.clientWidth)).toBe(true);
  });
}

test('ids on the landing page are unique', async ({ page }) => {
  await page.goto('./');
  const ids = await page.locator('[id]').evaluateAll((els) => els.map((el) => el.id));
  expect(ids.length - new Set(ids).size).toBe(0);
});
