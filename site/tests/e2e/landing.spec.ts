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
  await expect(page.locator('header')).toContainText(`v${readDcvmVersion(new URL('../../../dcvm', import.meta.url))}`);
});

test('copy button puts exactly the install command on the clipboard', async ({ page, context }) => {
  await context.grantPermissions(['clipboard-read', 'clipboard-write']);
  await page.goto('./');
  const button = page.getByRole('button', { name: /copy the install command/i }).first();
  await button.click();
  await expect(button).toHaveAttribute('data-copied', '');
  await expect(button.locator('..').locator('[aria-live="polite"]')).toHaveText('Copied');
  expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(site.install);
});

test('both install blocks copy the install command', async ({ page, context }) => {
  await context.grantPermissions(['clipboard-read', 'clipboard-write']);
  await page.goto('./');
  const buttons = page.getByRole('button', { name: /copy the install command/i });
  await expect(buttons).toHaveCount(2);
  for (const button of await buttons.all()) {
    await page.evaluate(() => navigator.clipboard.writeText(''));
    await button.click();
    await expect(button.locator('..').locator('[aria-live="polite"]')).toHaveText('Copied');
    expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(site.install);
  }
  await expect(page.locator('#install').getByRole('button', { name: /copy the install command/i })).toHaveCount(1);
});

test('"Read it first" links to the installation docs', async ({ page }) => {
  await page.goto('./');
  const links = page.getByRole('link', { name: 'Read it first' });
  await expect(links).toHaveCount(2);
  for (const link of await links.all()) await expect(link).toHaveAttribute('href', '/dcvm/docs/installation/');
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

test('every link with a fragment lands on an element with that id', async ({ page }) => {
  await page.goto('./');
  const hrefs = [...new Set(await page.locator('a[href^="/dcvm/"][href*="#"]').evaluateAll((els) => els.map((el) => el.getAttribute('href')!)))];
  expect(hrefs.length).toBeGreaterThan(0);
  for (const href of hrefs) {
    const [path, id] = href.split('#');
    const res = await page.goto(path);
    expect(res?.status(), href).toBe(200);
    await expect(page.locator(`[id="${decodeURIComponent(id)}"]`), href).toHaveCount(1);
  }
});

test('page metadata uses absolute URLs under the site', async ({ page }) => {
  await page.goto('./');
  await expect(page).toHaveTitle('dcvm — Linux KVM/libvirt VM Manager CLI, One Command Each');
  const meta = (sel: string) => page.locator(sel).getAttribute('content');
  const description = (await meta('meta[name="description"]')) ?? '';
  expect(description.length).toBeGreaterThanOrEqual(50);
  expect(description.length).toBeLessThanOrEqual(160);
  await expect(page.locator('link[rel="canonical"]')).toHaveAttribute('href', 'https://metharda.github.io/dcvm/');
  expect(await meta('meta[property="og:url"]')).toBe('https://metharda.github.io/dcvm/');
  expect(await meta('meta[property="og:image"]')).toBe('https://metharda.github.io/dcvm/og.png');
  expect(await meta('meta[name="twitter:card"]')).toBe('summary_large_image');
  expect(await meta('meta[name="twitter:image"]')).toBe('https://metharda.github.io/dcvm/og.png');
  expect(await meta('meta[property="og:description"]')).toBe(description);
  await expect(page.locator('link[rel="sitemap"]')).toHaveAttribute('href', '/dcvm/sitemap-index.xml');
  await expect(page.locator('link[rel="icon"][type="image/svg+xml"]')).toHaveAttribute('href', '/dcvm/favicon.svg');
  await expect(page.locator('link[rel="icon"][type="image/png"]')).toHaveAttribute('href', '/dcvm/favicon-96x96.png');
  await expect(page.locator('link[rel="icon"][sizes="48x48"]')).toHaveAttribute('href', '/dcvm/favicon.ico');
  await expect(page.locator('link[rel="apple-touch-icon"]')).toHaveAttribute('href', '/dcvm/apple-touch-icon.png');
  const ldRaw = (await page.locator('script[type="application/ld+json"]').textContent()) ?? '';
  const ld = JSON.parse(ldRaw) as { '@graph': Array<Record<string, unknown>> };
  expect(ld['@graph']).toEqual(
    expect.arrayContaining([
      expect.objectContaining({ '@type': 'WebSite', name: 'dcvm', url: 'https://metharda.github.io/dcvm/' }),
      expect.objectContaining({
        '@type': 'SoftwareApplication',
        name: 'dcvm',
        url: 'https://metharda.github.io/dcvm/',
        sameAs: ['https://github.com/metharda/dcvm'],
      }),
    ]),
  );
});

test('og.png is a 1200x630 PNG and the favicon is served', async ({ request }) => {
  const png = await (await request.get('og.png')).body();
  expect(png.subarray(1, 4).toString()).toBe('PNG');
  expect([png.readUInt32BE(16), png.readUInt32BE(20)]).toEqual([1200, 630]);
  const icon = await request.get('favicon.svg');
  expect(icon.ok()).toBe(true);
  expect(await icon.text()).toContain('<svg');
  for (const [file, w, h] of [
    ['favicon-96x96.png', 96, 96],
    ['apple-touch-icon.png', 180, 180],
  ] as const) {
    const res = await request.get(file);
    expect(res.ok(), file).toBe(true);
    const body = await res.body();
    expect(body.subarray(1, 4).toString(), file).toBe('PNG');
    expect([body.readUInt32BE(16), body.readUInt32BE(20)], file).toEqual([w, h]);
  }
  const ico = await request.get('favicon.ico');
  expect(ico.ok()).toBe(true);
  const icoBody = await ico.body();
  expect([icoBody.readUInt16LE(0), icoBody.readUInt16LE(2)]).toEqual([0, 1]);
});

test('docs pages share the favicon and the social card', async ({ page }) => {
  await page.goto('docs/usage/');
  await expect(page).toHaveTitle('CLI Usage & Command Reference for Linux VMs | dcvm');
  await expect(page.locator('link[rel="shortcut icon"]')).toHaveAttribute('href', '/dcvm/favicon.svg');
  await expect(page.locator('link[rel="icon"][type="image/png"]')).toHaveAttribute('href', '/dcvm/favicon-96x96.png');
  await expect(page.locator('link[rel="icon"][sizes="48x48"]')).toHaveAttribute('href', '/dcvm/favicon.ico');
  await expect(page.locator('meta[property="og:image"]')).toHaveAttribute('content', 'https://metharda.github.io/dcvm/og.png');
  const ldRaw = (await page.locator('script[type="application/ld+json"]').textContent()) ?? '';
  const ld = JSON.parse(ldRaw) as { '@graph': Array<Record<string, unknown>> };
  expect(ld['@graph']).toEqual(
    expect.arrayContaining([
      expect.objectContaining({ '@type': 'TechArticle', url: 'https://metharda.github.io/dcvm/docs/usage/' }),
      expect.objectContaining({ '@type': 'BreadcrumbList' }),
    ]),
  );
});

test('how it works shows the create figure and the four steps in order', async ({ page }) => {
  await page.goto('./');
  const how = page.locator('#how');
  await expect(how.getByRole('heading', { level: 2 })).toHaveText('How it works');
  await expect(how.locator('figure[data-figure="create-flow"]')).toBeVisible();
  const steps = how.locator('ol > li');
  await expect(steps).toHaveCount(4);
  expect(await steps.locator('strong').allTextContents()).toEqual(['Image.', 'Disk.', 'Seed.', 'Boot.']);
});

test('install lists the requirements', async ({ page }) => {
  await page.goto('./');
  const install = page.locator('#install');
  await expect(install.getByRole('heading', { level: 2 })).toHaveText('Install');
  expect(await install.locator('dt').allTextContents()).toEqual(['CPU', 'Memory', 'Disk', 'Host OS', 'Access']);
});
