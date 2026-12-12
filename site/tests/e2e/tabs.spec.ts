import { test, expect, type Browser, type Locator, type Page } from '@playwright/test';
import AxeBuilder from '@axe-core/playwright';
import recordings from '../../src/data/recordings.json' with { type: 'json' };

const tabbed = recordings.filter((r) => r.tab);
const FIXTURE = './test-fixtures/recordings/';

const uses = (page: Page) => page.locator('#uses');
const frame = (scope: Locator) => scope.locator('[data-frame]');
const isPaused = (video: Locator) => video.evaluate((el) => (el as HTMLVideoElement).paused);

async function makeMedia(browser: Browser) {
  const page = await browser.newPage();
  const [webm, jpg] = await page.evaluate(async () => {
    const canvas = Object.assign(document.createElement('canvas'), { width: 120, height: 72 });
    const ctx = canvas.getContext('2d')!;
    const recorder = new MediaRecorder(canvas.captureStream(10), { mimeType: 'video/webm;codecs=vp8' });
    const chunks: Blob[] = [];
    recorder.ondataavailable = (e) => chunks.push(e.data);
    recorder.start();
    for (let i = 0; i < 10; i++) {
      ctx.fillStyle = `hsl(${i * 36} 60% 50%)`;
      ctx.fillRect(0, 0, 120, 72);
      await new Promise((r) => setTimeout(r, 100));
    }
    const stopped = new Promise((r) => (recorder.onstop = r));
    recorder.stop();
    await stopped;
    const bytes = new Uint8Array(await new Blob(chunks).arrayBuffer());
    let binary = '';
    bytes.forEach((b) => (binary += String.fromCharCode(b)));
    return [btoa(binary), canvas.toDataURL('image/jpeg').split(',')[1]];
  });
  await page.close();
  return { webm: Buffer.from(webm, 'base64'), jpg: Buffer.from(jpg, 'base64') };
}

test.describe('use-case tabs', () => {
  test('follow the ARIA tabs pattern', async ({ page }) => {
    await page.goto('./');
    const tablist = uses(page).getByRole('tablist');
    const tabs = tablist.getByRole('tab');
    await expect(tabs).toHaveText(tabbed.map((r) => r.tab!));

    for (let i = 0; i < tabbed.length; i++) {
      const tab = tabs.nth(i);
      const panel = page.locator(`#${await tab.getAttribute('aria-controls')}`);
      await expect(panel).toHaveAttribute('role', 'tabpanel');
      await expect(panel).toHaveAttribute('aria-labelledby', (await tab.getAttribute('id'))!);
    }

    const expectSelected = async (i: number) => {
      for (let j = 0; j < tabbed.length; j++) {
        await expect(tabs.nth(j)).toHaveAttribute('aria-selected', String(i === j));
        await expect(tabs.nth(j)).toHaveAttribute('tabindex', i === j ? '0' : '-1');
      }
      await expect(tabs.nth(i)).toBeFocused();
      await expect(uses(page).getByRole('tabpanel')).toHaveCount(1);
      await expect(uses(page).getByRole('tabpanel', { name: tabbed[i].tab })).toBeVisible();
      await expect(uses(page).getByRole('heading', { level: 3, name: tabbed[i].title })).toBeVisible();
    };

    await tabs.first().focus();
    await expect(tabs.first()).toHaveAttribute('aria-selected', 'true');
    await page.keyboard.press('ArrowRight');
    await expectSelected(1);
    await page.keyboard.press('ArrowLeft');
    await expectSelected(0);
    await page.keyboard.press('ArrowLeft');
    await expectSelected(tabbed.length - 1);
    await page.keyboard.press('ArrowRight');
    await expectSelected(0);
    await page.keyboard.press('End');
    await expectSelected(tabbed.length - 1);
    await page.keyboard.press('Home');
    await expectSelected(0);
    await tabs.nth(2).click();
    await expectSelected(2);
  });

  test('copy button copies the panel commands', async ({ page, context }) => {
    await context.grantPermissions(['clipboard-read', 'clipboard-write']);
    await page.goto('./');
    await uses(page).getByRole('tab', { name: tabbed[1].tab }).click();
    await uses(page).getByRole('tabpanel').getByRole('button', { name: /copy the commands/i }).click();
    expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(tabbed[1].commands.join('\n'));
  });

  test('a switched-to panel has no axe violations', async ({ page }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await page.goto('./');
    await uses(page).getByRole('tab', { name: tabbed[3].tab }).click();
    const results = await new AxeBuilder({ page }).include('#uses').analyze();
    expect(results.violations).toEqual([]);
  });

  test('at 375px the commands sit under the video', async ({ page }) => {
    await page.setViewportSize({ width: 375, height: 812 });
    await page.goto('./');
    const panel = uses(page).getByRole('tabpanel');
    const pre = panel.locator('pre');
    await pre.scrollIntoViewIfNeeded();
    await expect(pre).toBeVisible();
    const box = (await frame(panel).boundingBox())!;
    const text = (await pre.boundingBox())!;
    expect(text.y).toBeGreaterThanOrEqual(box.y + box.height);
    expect(text.x + text.width).toBeLessThanOrEqual(375);
  });
});

test.describe('use cases without JavaScript', () => {
  test.use({ javaScriptEnabled: false });

  test('every panel is visible, stacked, with its heading', async ({ page }) => {
    await page.goto('./');
    await expect(uses(page).locator('[role="tablist"]')).toBeHidden();
    const figures = uses(page).locator('figure');
    await expect(figures).toHaveCount(tabbed.length);
    let bottom = -Infinity;
    for (let i = 0; i < tabbed.length; i++) {
      const figure = figures.nth(i);
      await expect(figure).toBeVisible();
      await expect(figure.getByRole('heading', { level: 3 })).toHaveText(tabbed[i].title);
      await expect(figure.locator('pre')).toBeVisible();
      const box = (await figure.boundingBox())!;
      expect(box.y).toBeGreaterThanOrEqual(bottom);
      bottom = box.y + box.height;
    }
  });
});

test('after a script error every panel is visible', async ({ page }) => {
  await page.addInitScript(() => {
    const original = document.querySelectorAll.bind(document);
    document.querySelectorAll = ((selector: string) => {
      if (selector === '[data-tabs]') throw new Error('broken on purpose');
      return original(selector);
    }) as typeof document.querySelectorAll;
  });
  await page.goto('./');
  const figures = uses(page).locator('figure');
  await expect(figures).toHaveCount(tabbed.length);
  for (const figure of await figures.all()) await expect(figure).toBeVisible();
});

test.describe('recordings with media', () => {
  let media: { webm: Buffer; jpg: Buffer };
  let requests: string[];

  test.beforeAll(async ({ browser }) => {
    media = await makeMedia(browser);
  });

  async function open(page: Page, { missing = false } = {}) {
    requests = [];
    page.on('request', (req) => {
      if (req.url().includes('/demo/')) requests.push(new URL(req.url()).pathname);
    });
    await page.route('**/demo/fixture-*', (route) => {
      const url = route.request().url();
      if (url.endsWith('.jpg')) return route.fulfill({ contentType: 'image/jpeg', body: media.jpg });
      if (url.endsWith('.webm') && !missing) return route.fulfill({ contentType: 'video/webm', body: media.webm });
      return route.fulfill({ status: 404, body: '' });
    });
    const res = await page.goto(FIXTURE);
    expect(res?.status(), 'fixture page missing: build with DCVM_SITE_FIXTURES=1').toBe(200);
  }

  const panelVideo = (page: Page) => page.getByRole('tabpanel').locator('video');

  test('only the selected panel loads its video, and plays while in view', async ({ page }) => {
    await page.emulateMedia({ reducedMotion: 'no-preference' });
    await open(page);
    await page.waitForTimeout(500);
    expect(requests.filter((u) => /\.(webm|mp4)$/.test(u))).toEqual([]);

    await page.getByRole('tabpanel').scrollIntoViewIfNeeded();
    await expect.poll(() => isPaused(panelVideo(page))).toBe(false);
    expect(requests.filter((u) => !u.includes('fixture-one'))).toEqual([]);

    await page.getByRole('tab', { name: 'Two' }).click();
    await expect.poll(() => isPaused(panelVideo(page))).toBe(false);
    expect(await isPaused(page.locator('#uses-fixture-one video'))).toBe(true);
    expect(requests.some((u) => u.includes('fixture-two.webm'))).toBe(true);
    expect(requests.filter((u) => u.includes('fixture-three'))).toEqual([]);

    await page.evaluate(() => window.scrollTo(0, 0));
    await expect.poll(() => isPaused(panelVideo(page))).toBe(true);
  });

  test('the pause button stops and resumes the video', async ({ page }) => {
    await page.emulateMedia({ reducedMotion: 'no-preference' });
    await open(page);
    await page.getByRole('tabpanel').scrollIntoViewIfNeeded();
    await expect.poll(() => isPaused(panelVideo(page))).toBe(false);
    const pause = page.getByRole('tabpanel').getByRole('button', { name: 'Pause' });
    await pause.click();
    await expect.poll(() => isPaused(panelVideo(page))).toBe(true);
    await page.getByRole('tabpanel').getByRole('button', { name: 'Play' }).click();
    await expect.poll(() => isPaused(panelVideo(page))).toBe(false);
  });

  test('pauses when reduced motion turns on', async ({ page }) => {
    await page.emulateMedia({ reducedMotion: 'no-preference' });
    await open(page);
    await page.getByRole('tabpanel').scrollIntoViewIfNeeded();
    await expect.poll(() => isPaused(panelVideo(page))).toBe(false);
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await expect.poll(() => isPaused(panelVideo(page))).toBe(true);
    await expect(page.getByRole('tabpanel').getByRole('button', { name: 'Play' })).toBeVisible();
  });

  test('never autoplays under reduced motion', async ({ page }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await open(page);
    await page.getByRole('tabpanel').scrollIntoViewIfNeeded();
    await page.waitForTimeout(1000);
    for (const video of await page.locator('video').all()) expect(await isPaused(video)).toBe(true);
    expect(requests.filter((u) => /\.(webm|mp4)$/.test(u))).toEqual([]);
    await expect(page.getByRole('tabpanel').locator('img')).toBeVisible();

    await page.getByRole('tabpanel').getByRole('button', { name: 'Play' }).click();
    await expect.poll(() => isPaused(panelVideo(page))).toBe(false);
  });

  test('a recording whose videos 404 shows its poster without changing size', async ({ page }) => {
    await page.emulateMedia({ reducedMotion: 'no-preference' });
    await open(page, { missing: true });
    const figure = page.getByRole('tabpanel').locator('figure');
    const before = (await frame(figure).boundingBox())!;
    await figure.scrollIntoViewIfNeeded();
    await expect(figure).toHaveAttribute('data-failed', '');
    expect(requests).toEqual(
      expect.arrayContaining(['/dcvm/demo/fixture-one.webm', '/dcvm/demo/fixture-one.mp4']),
    );
    const poster = figure.locator('img');
    await expect(poster).toBeVisible();
    await expect.poll(() => poster.evaluate((el) => (el as HTMLImageElement).naturalWidth)).toBeGreaterThan(0);
    await expect(figure.locator('video')).toBeHidden();
    await expect(figure.getByRole('button', { name: /pause|play/i })).toBeHidden();
    const after = (await frame(figure).boundingBox())!;
    expect(after.height).toBe(before.height);
    expect(after.width).toBe(before.width);
  });
});
