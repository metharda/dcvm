import { readFileSync } from 'node:fs';
import { test, expect, type Page } from '@playwright/test';
import AxeBuilder from '@axe-core/playwright';
import type { Comparisons } from '../../src/lib/comparisons';

const FIXTURE = './test-fixtures/compare/';
const data: Comparisons = JSON.parse(readFileSync('src/data/comparisons.json', 'utf8'));
const compare = (page: Page) => page.locator('#compare');
const startCell = (page: Page, id: string) => compare(page).locator(`td[data-col="${id}"][data-start]`);

test('the landing page shows the four charts, both tables and the non-goals link', async ({ page }) => {
  await page.goto('./');
  await expect(compare(page).locator('h2')).toHaveText('How it compares');
  await expect(compare(page).locator('figure[data-chart] h3')).toHaveText([
    'Time to a usable VM',
    'Create command returns',
    'Delete',
    'Extra disk per VM',
  ]);
  await expect(compare(page).locator('table.approaches thead th')).toHaveText(data.approaches.map((a) => a.name));
  await expect(compare(page).locator('table.features tbody th')).toHaveText(data.features.rows.map((r) => r.feature));
  await expect(compare(page).getByRole('link', { name: 'What dcvm will not become, and what to use instead' })).toHaveAttribute(
    'href',
    '/dcvm/docs/non-goals/',
  );
});

test('with the placeholder results, nothing measured shows a number', async ({ page }) => {
  await page.goto('./');
  await expect(compare(page).locator('figure[data-chart] .caption')).toHaveText(Array(4).fill('Not measured yet.'));
  await expect(startCell(page, 'dcvm').locator('.value')).toHaveText('Not measured yet');
  await expect(startCell(page, 'docker').locator('.value')).toHaveText('Not measured yet');
  await expect(startCell(page, 'dcvm').locator('.note')).toHaveCount(0);
  await expect(compare(page).locator('.block .caption')).not.toContainText('benchmark host');
  await expect(compare(page).locator('.method')).toContainText('Not measured yet.');
});

test('with results, the start times are the measured medians and the quoted figure', async ({ page }) => {
  await page.goto(FIXTURE);
  await expect(startCell(page, 'dcvm').locator('.value')).toHaveText('38.4 s');
  await expect(startCell(page, 'docker').locator('.value')).toHaveText('0.9 s');
  await expect(startCell(page, 'firecracker').locator('.value')).toHaveText('≤ 125 ms');
  await expect(startCell(page, 'firecracker')).toContainText('Quoted');
  await expect(startCell(page, 'dcvm').locator('.note')).toHaveText('Measured, median of 5 runs: dcvm create until SSH answers.');
  await expect(compare(page).locator('.block .caption')).toContainText('benchmark host');
  await expect(startCell(page, 'cloud').locator('.value')).toHaveText('Not documented');
  const method = compare(page).locator('.method');
  await expect(method).toContainText('Measured on node3');
  await expect(method.getByRole('link', { name: 'the raw results' })).toHaveAttribute(
    'href',
    'https://github.com/metharda/dcvm/blob/main/site/bench/results/sample.json',
  );
  await expect(method.getByRole('link', { name: 'How it was measured' })).toHaveAttribute(
    'href',
    'https://github.com/metharda/dcvm/blob/main/site/bench/README.md',
  );
});

test('every sourced answer links to its source, and "not documented" links nowhere', async ({ page }) => {
  await page.goto(FIXTURE);
  for (const row of data.features.rows) {
    const cells = compare(page).locator('table.features tbody tr', { has: page.locator('th', { hasText: row.feature }) }).locator('td');
    for (const [i, tool] of data.features.tools.entries()) {
      const cell = row.cells[tool];
      const link = cells.nth(i).locator('a');
      if (cell.url) await expect(link.first(), `${row.feature} ${tool}`).toHaveAttribute('href', cell.url.startsWith('https://') ? cell.url : `/dcvm/${cell.url}`);
      else await expect(link, `${row.feature} ${tool}`).toHaveCount(0);
    }
  }
});

test('its doc links point at pages and headings that exist', async ({ page }) => {
  await page.goto(FIXTURE);
  const hrefs = [...new Set(await compare(page).locator('a[href^="/dcvm/docs/"]').evaluateAll((els) => els.map((el) => el.getAttribute('href')!)))];
  expect(hrefs.length).toBeGreaterThan(5);
  for (const href of hrefs) {
    const [path, id] = href.split('#');
    const res = await page.goto(path);
    expect(res?.status(), href).toBe(200);
    if (id) await expect(page.locator(`[id="${id}"]`), href).toHaveCount(1);
  }
});

for (const width of [320, 375]) {
  test(`at ${width}px both tables scroll inside their own box`, async ({ page }) => {
    await page.setViewportSize({ width, height: 800 });
    await page.goto(FIXTURE);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    for (const table of ['approaches', 'features']) {
      const scroll = compare(page).locator(`table.${table}`).locator('..');
      expect(await scroll.evaluate((el) => el.scrollWidth > el.clientWidth), table).toBe(true);
    }
  });
}

test('no axe violations in the comparison', async ({ page }) => {
  await page.goto(FIXTURE);
  const results = await new AxeBuilder({ page }).include('#compare').analyze();
  expect(results.violations).toEqual([]);
});
