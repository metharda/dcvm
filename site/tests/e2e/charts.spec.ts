import { readFileSync } from 'node:fs';
import { test, expect, type Page } from '@playwright/test';
import AxeBuilder from '@axe-core/playwright';
import { metricRows, type Metric, type Results } from '../../src/lib/bench';
import { formatValue } from '../../src/lib/chart';

const FIXTURE = './test-fixtures/charts/';
const sample: Results = JSON.parse(readFileSync('tests/fixtures/bench/sample.json', 'utf8'));
const metrics: Metric[] = ['usable_s', 'create_s', 'delete_s', 'extra_disk_mb'];
const chart = (page: Page, id: string) => page.locator(`#${id}`);

test('each chart has a bar per VM tool, fastest first, dcvm in the accent', async ({ page }) => {
  await page.goto(FIXTURE);
  for (const metric of metrics) {
    const rows = metricRows(sample, metric);
    const bars = chart(page, `chart-${metric}`).locator('[data-bar]');
    await expect(bars).toHaveCount(rows.length);
    expect(await bars.evaluateAll((els) => els.map((el) => (el as HTMLElement).dataset.bar))).toEqual(rows.map((r) => r.id));
  }
  const fill = (id: string) =>
    chart(page, 'chart-usable_s')
      .locator(`[data-bar="${id}"] rect.bar`)
      .first()
      .evaluate((el) => getComputedStyle(el).fill);
  expect(await fill('dcvm')).toBe('rgb(31, 167, 192)');
  expect(await fill('vagrant')).toBe('rgb(108, 112, 134)');
});

for (const width of [375, 1280]) {
  test(`gridlines sit on their tick labels at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 });
    await page.goto(FIXTURE);
    const c = chart(page, 'chart-delete_s');
    const centre = (els: Element[]) =>
      els.map((el) => {
        const box = el.getBoundingClientRect();
        return Math.round(box.left + box.width / 2);
      });
    const lines = await c.locator('.grid line').evaluateAll(centre);
    const ticks = await c.locator('.axis span').evaluateAll(centre);
    expect(lines).toHaveLength(5);
    lines.forEach((x, i) => expect(Math.abs(x - ticks[i])).toBeLessThanOrEqual(1));
  });
}

test('Tab focuses each bar and its tooltip lists every run', async ({ page }) => {
  await page.goto(FIXTURE);
  const rows = metricRows(sample, 'usable_s');
  for (const row of rows) {
    await page.keyboard.press('Tab');
    const focused = page.locator('[data-bar]:focus');
    await expect(focused).toHaveAttribute('data-bar', row.id);
    const tip = focused.locator('[role="tooltip"]');
    await expect(tip).toBeVisible();
    await expect(tip.locator('li')).toHaveCount(5);
    await expect(tip.locator('li span:last-child')).toHaveText(row.runs.map((v) => (v === null ? 'failed' : `${formatValue(v)} s`)));
  }
  await page.keyboard.press('Escape');
  await expect(page.locator('[data-bar]:focus [role="tooltip"]')).toBeHidden();
});

test('the extra-disk tooltip says its one value was measured once', async ({ page }) => {
  await page.goto(FIXTURE);
  const tip = chart(page, 'chart-extra_disk_mb').locator('[data-bar="dcvm"] [role="tooltip"]');
  await expect(tip.locator('li span:first-child')).toHaveText(['Measured once']);
  await expect(chart(page, 'chart-usable_s').locator('[data-bar="dcvm"] [role="tooltip"] li span:first-child').first()).toHaveText('Run 1');
});

test('a tool with a failed run says so and keeps its rank by the runs that worked', async ({ page }) => {
  await page.goto(FIXTURE);
  const multipass = chart(page, 'chart-usable_s').locator('[data-bar="multipass"]');
  await expect(multipass.locator('.note')).toHaveText('4 of 5 runs succeeded');
  await expect(multipass).toHaveAttribute('aria-label', 'Multipass, median 60.6 s, 4 of 5 runs succeeded');
  await expect(chart(page, 'chart-usable_s').locator('[data-bar="dcvm"] .note')).toHaveCount(0);
});

test('a tool whose runs all failed comes last, with no bar', async ({ page }) => {
  await page.goto(FIXTURE);
  const bars = chart(page, 'chart-failed').locator('[data-bar]');
  await expect(bars.first()).not.toHaveAttribute('data-bar', 'virt-install');
  const last = bars.last();
  await expect(last).toHaveAttribute('data-bar', 'virt-install');
  await expect(last.locator('rect')).toHaveCount(0);
  await expect(last.locator('.note')).toHaveText('0 of 5 runs succeeded');
});

test('"Show as table" reveals a table with the same medians', async ({ page }) => {
  await page.goto(FIXTURE);
  for (const metric of metrics) {
    const c = chart(page, `chart-${metric}`);
    const toggle = c.getByRole('button', { name: 'Show as table' });
    const table = c.locator('table');
    await expect(toggle).toHaveAttribute('aria-expanded', 'false');
    await expect(table).toBeHidden();
    await toggle.click();
    await expect(toggle).toHaveAttribute('aria-expanded', 'true');
    await expect(table).toBeVisible();
    const rows = metricRows(sample, metric);
    await expect(table.locator('tbody th')).toHaveText(rows.map((r) => r.name));
    await expect(table.locator('tbody td:nth-child(2)')).toHaveText(rows.map((r) => formatValue(r.median!)));
    const labels = await c.locator('[data-bar] text').allTextContents();
    expect(labels.map((l) => l.split(' ')[0])).toEqual(rows.map((r) => formatValue(r.median!)));
    await toggle.click();
    await expect(table).toBeHidden();
  }
});

test('with JavaScript the tables are hidden by the stylesheet, not by chart.ts, so nothing shifts', async ({ page }) => {
  await page.route('**/test-fixtures/charts/', async (route) => {
    const response = await route.fetch();
    const html = (await response.text()).replace(/<script type="module">[^<]*\[data-chart\] \.toggle[\s\S]*?<\/script>/, '');
    expect(html).not.toContain('[data-chart] .toggle');
    await route.fulfill({ response, body: html });
  });
  await page.goto(FIXTURE);
  for (const metric of metrics) await expect(chart(page, `chart-${metric}`).locator('.table')).toBeHidden();
});

test.describe('without JavaScript', () => {
  test.use({ javaScriptEnabled: false });

  test('every table is shown and no toggle is offered', async ({ page }) => {
    await page.goto(FIXTURE);
    for (const metric of metrics) {
      const c = chart(page, `chart-${metric}`);
      await expect(c.locator('table')).toBeVisible();
      await expect(c.locator('.toggle')).toBeHidden();
    }
  });
});

test('the placeholder results show "Not measured yet" and no bars', async ({ page }) => {
  await page.goto(FIXTURE);
  const c = chart(page, 'chart-placeholder');
  await expect(c).toContainText('Not measured yet.');
  await expect(c.locator('[data-bar], button')).toHaveCount(0);
});

for (const width of [320, 375, 1280]) {
  test(`no sideways scroll at ${width}px, with a tooltip and the tables open`, async ({ page }) => {
    await page.setViewportSize({ width, height: 800 });
    await page.goto(FIXTURE);
    for (const toggle of await page.getByRole('button', { name: 'Show as table' }).all()) await toggle.click();
    await page.locator('#chart-usable_s [data-bar]').first().focus();
    const fits = await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth);
    expect(fits).toBe(true);
  });
}

test('no axe violations, with a tooltip and the tables open', async ({ page }) => {
  await page.goto(FIXTURE);
  for (const toggle of await page.getByRole('button', { name: 'Show as table' }).all()) await toggle.click();
  await page.locator('#chart-usable_s [data-bar]').first().focus();
  const results = await new AxeBuilder({ page }).analyze();
  expect(results.violations).toEqual([]);
});
