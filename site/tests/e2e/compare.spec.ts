import { readdirSync, readFileSync } from 'node:fs';
import { test, expect, type Page } from '@playwright/test';
import AxeBuilder from '@axe-core/playwright';
import type { Results } from '../../src/lib/bench';
import type { Comparisons } from '../../src/lib/comparisons';

const FIXTURE = './test-fixtures/compare/';
const PLACEHOLDER = './test-fixtures/compare/placeholder/';
const data: Comparisons = JSON.parse(readFileSync('src/data/comparisons.json', 'utf8'));
const sample: Results = JSON.parse(readFileSync('tests/fixtures/bench/sample.json', 'utf8'));
const placeholder: Results = JSON.parse(readFileSync('tests/fixtures/bench/placeholder.json', 'utf8'));
const vms = (results: Results) => results.tools.filter((t) => t.kind === 'vm');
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
  await page.goto(PLACEHOLDER);
  await expect(compare(page).locator('figure[data-chart] .caption')).toHaveText(Array(4).fill('Not measured yet.'));
  await expect(startCell(page, 'dcvm').locator('.value')).toHaveText('Not measured yet');
  await expect(startCell(page, 'docker').locator('.value')).toHaveText('Not measured yet');
  await expect(startCell(page, 'dcvm').locator('.note')).toHaveCount(0);
  await expect(compare(page).locator('[data-approaches-caption]')).not.toContainText('benchmark host');
  await expect(compare(page).locator('.method')).toContainText('Not measured yet.');
  await expect(compare(page).locator('table.loops td[data-mem]')).toHaveText(Array(vms(placeholder).length).fill('Not measured yet'));
  await expect(compare(page).locator('[data-libvirt]')).toContainText('counted once, separately: not measured yet.');
  await expect(startCell(page, 'docker').locator('.note')).toHaveCount(0);
});

test('the landing page shows "Not measured yet" exactly when its newest results are a placeholder', async ({ page }) => {
  const dir = 'bench/results';
  const newest = readdirSync(dir)
    .filter((f) => f.endsWith('.json'))
    .map((f) => JSON.parse(readFileSync(`${dir}/${f}`, 'utf8')) as Results)
    .reduce((a, b) => (b.date > a.date ? b : a));
  await page.goto('./');
  const method = compare(page).locator('.method');
  if (newest.placeholder) await expect(method).toContainText('Not measured yet.');
  else await expect(method).toContainText(`Measured on ${newest.host.name}`);
});

test('what an agent writes: lines, idle memory and the script of each VM tool', async ({ page }) => {
  await page.goto(FIXTURE);
  const rows = compare(page).locator('table.loops tbody tr');
  await expect(rows.locator('th')).toHaveText(vms(sample).map((t) => t.name));
  await expect(rows.locator('td[data-lines]')).toHaveText(vms(sample).map((t) => String(t.loop_lines)));
  await expect(rows.locator('td[data-mem]').locator('.value')).toHaveText(['0 MB', '41.7 MB', '0 MB', '0 MB']);
  await expect(compare(page).locator('tr[data-tool="dcvm"] .note')).toHaveText('Nothing of its own stays running');
  await expect(compare(page).locator('tr[data-tool="multipass"] .note')).toHaveCount(0);
  await expect(compare(page).locator('[data-libvirt]')).toContainText(
    'libvirt’s daemons, which every libvirt tool needs, are counted once, separately: 38.2 MB.',
  );
  await expect(compare(page).locator('table.loops')).not.toContainText('Docker');
  for (const tool of vms(sample)) {
    const details = compare(page).locator(`details[data-tool="${tool.id}"]`);
    await expect(details.locator('summary')).toHaveText(`The ${tool.name} script, ${tool.loop_lines} lines`);
    await details.locator('summary').click();
    expect(await details.locator('pre').textContent()).toBe(tool.loop_script);
  }
});

test('the Docker start note gives the one-shot run when it was measured', async ({ page }) => {
  await page.goto(FIXTURE);
  await expect(startCell(page, 'docker').locator('.note')).toContainText('Median of a one-off docker run --rm ubuntu:24.04 true: 0.7 s.');
  await expect(startCell(page, 'dcvm').locator('.note')).not.toContainText('docker run --rm');
});

test('with results, the start times are the measured medians and the quoted figure', async ({ page }) => {
  await page.goto(FIXTURE);
  await expect(startCell(page, 'dcvm').locator('.value')).toHaveText('38.4 s');
  await expect(startCell(page, 'docker').locator('.value')).toHaveText('0.9 s');
  await expect(startCell(page, 'firecracker').locator('.value')).toHaveText('≤ 125 ms');
  await expect(startCell(page, 'firecracker')).toContainText('Quoted');
  await expect(startCell(page, 'dcvm').locator('.note')).toHaveText('Measured, median of 5 runs: dcvm create until SSH answers.');
  await expect(compare(page).locator('[data-approaches-caption]')).toContainText('benchmark host');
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
  test(`at ${width}px the tables and scripts scroll inside their own box`, async ({ page }) => {
    await page.setViewportSize({ width, height: 800 });
    await page.goto(FIXTURE);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    for (const table of ['approaches', 'features']) {
      const scroll = compare(page).locator(`table.${table}`).locator('..');
      expect(await scroll.evaluate((el) => el.scrollWidth > el.clientWidth), table).toBe(true);
    }
    await page.goto(PLACEHOLDER);
    for (const summary of await compare(page).locator('details summary').all()) await summary.click();
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    const script = compare(page).locator('details[data-tool="virt-install"] pre');
    expect(await script.evaluate((el) => el.scrollWidth > el.clientWidth)).toBe(true);
  });
}

for (const url of [FIXTURE, PLACEHOLDER]) {
  test(`no axe violations in the comparison at ${url}, with the scripts open`, async ({ page }) => {
    await page.goto(url);
    for (const summary of await compare(page).locator('details summary').all()) await summary.click();
    const results = await new AxeBuilder({ page }).include('#compare').analyze();
    expect(results.violations).toEqual([]);
  });
}

test('reading the numbers: where dcvm is ahead and why delete and disk cost more', async ({ page }) => {
  await page.goto(FIXTURE);
  const reading = compare(page).locator('[data-reading]');
  await expect(reading.locator('.ahead li').first()).toHaveText('A VM answers SSH in 38.4 s, sooner than Multipass (60.6 s) and Vagrant (72.3 s).');
  await expect(reading.locator('.slower li[data-metric="delete_s"]')).toContainText('asks the guest to shut down');
  await expect(reading.locator('.slower li[data-metric="extra_disk_mb"] code')).toHaveText(['curl', 'rsync', 'htop', 'vim']);
});

test('with the placeholder results, reading the numbers keeps only what is not measured', async ({ page }) => {
  await page.goto(PLACEHOLDER);
  const reading = compare(page).locator('[data-reading]');
  await expect(reading.locator('.ahead li')).toHaveCount(1);
  await expect(reading.locator('.ahead li')).toContainText('rows of what an agent needs');
  await expect(reading.locator('.slower')).toHaveCount(0);
});
