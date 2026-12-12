import { test, expect, type Page } from '@playwright/test';
import session from '../../src/data/hero-session.json' with { type: 'json' };

const transcript = session.steps.flatMap((step) =>
  'cmd' in step ? [step.cmd, ...step.out] : [step.wait, ...(step.out ?? [])],
);

const region = (page: Page) => page.getByRole('region', { name: /recorded session/i });
const live = (page: Page) => region(page).locator('pre[data-live]');
const shownText = (page: Page) => live(page).evaluate((el) => (el as HTMLElement).innerText);

function expectWholeTranscript(text: string) {
  for (const line of transcript) expect(text).toContain(line);
}

test.describe('without JavaScript', () => {
  test.use({ javaScriptEnabled: false });

  test('the terminal already shows the whole session', async ({ page }) => {
    await page.goto('./');
    const pre = region(page).locator('pre');
    await expect(pre).toHaveCount(1);
    await expect(pre).toBeVisible();
    expectWholeTranscript(await pre.evaluate((el) => (el as HTMLElement).innerText));
    await expect(region(page).getByRole('button')).toHaveCount(0);
  });
});

test.describe('with reduced motion', () => {
  test('shows the finished transcript and never types', async ({ page }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await page.goto('./');
    const pre = region(page).locator('pre');
    await expect(pre).toHaveCount(1);
    const before = await pre.evaluate((el) => (el as HTMLElement).innerText);
    expectWholeTranscript(before);
    await page.waitForTimeout(1000);
    expect(await pre.evaluate((el) => (el as HTMLElement).innerText)).toBe(before);
  });
});

test.describe('with motion', () => {
  test.beforeEach(async ({ page }) => {
    await page.emulateMedia({ reducedMotion: 'no-preference' });
    await page.goto('./');
    await expect(live(page)).toHaveCount(1);
  });

  test('types the session, pauses and replays from the first prompt', async ({ page }) => {
    const first = (await shownText(page)).length;
    await page.waitForTimeout(1000);
    expect((await shownText(page)).length).toBeGreaterThan(first);

    const pause = region(page).getByRole('button', { name: 'Pause' });
    await pause.click();
    await expect(pause).toHaveAttribute('aria-pressed', 'true');
    const frozen = await shownText(page);
    await page.waitForTimeout(1000);
    expect(await shownText(page)).toBe(frozen);

    await pause.click();
    await expect(pause).toHaveAttribute('aria-pressed', 'false');
    await expect.poll(() => shownText(page)).not.toBe(frozen);
    await expect.poll(async () => (await shownText(page)).length).toBeGreaterThan(session.prompt.length + 8);

    await region(page).getByRole('button', { name: 'Replay' }).click();
    expect((await shownText(page)).trim()).toBe(session.prompt.trim());
    await expect(pause).toHaveAttribute('aria-pressed', 'false');
  });

  test('shows the whole transcript and stops typing when reduced motion turns on', async ({ page }) => {
    await page.waitForTimeout(500);
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await expect(live(page)).toHaveCount(0);
    const pre = region(page).locator('pre');
    await expect(pre).toHaveCount(1);
    await expect(pre).toBeVisible();
    const before = await pre.evaluate((el) => (el as HTMLElement).innerText);
    expectWholeTranscript(before);
    await expect(region(page).getByRole('button')).toHaveCount(0);
    await page.waitForTimeout(1000);
    expect(await pre.evaluate((el) => (el as HTMLElement).innerText)).toBe(before);
  });

  test('stops while the tab is hidden', async ({ page }) => {
    await page.waitForTimeout(800);
    await page.evaluate(() => {
      Object.defineProperty(document, 'hidden', { configurable: true, get: () => true });
      document.dispatchEvent(new Event('visibilitychange'));
    });
    const frozen = await shownText(page);
    await page.waitForTimeout(1000);
    expect(await shownText(page)).toBe(frozen);
  });

  test('keeps its size while typing', async ({ page }) => {
    const box = region(page);
    const early = await box.boundingBox();
    await page.waitForTimeout(5000);
    expect(await box.boundingBox()).toEqual(early);
  });

  test('is selectable text in a labelled region', async ({ page }) => {
    await expect(region(page)).toHaveAttribute('aria-label', /recorded session/i);
    await page.waitForTimeout(3500);
    const selected = await live(page).evaluate((el) => {
      const range = document.createRange();
      range.selectNodeContents(el);
      const selection = window.getSelection()!;
      selection.removeAllRanges();
      selection.addRange(range);
      return selection.toString();
    });
    expect(selected).toContain(session.prompt + session.steps[0].cmd);
  });
});

test.describe('before the typing starts', () => {
  const withoutHeroScript = async (page: Page) => {
    await page.route('**/dcvm/', async (route) => {
      const response = await route.fetch();
      const html = (await response.text()).replace(/<script type="module">[^<]*charMs[\s\S]*?<\/script>/, '');
      expect(html).not.toContain('charMs');
      await route.fulfill({ response, body: html });
    });
  };

  test.beforeEach(async ({ page }) => {
    await page.emulateMedia({ reducedMotion: 'no-preference' });
  });

  test('the finished transcript is hidden from the moment it is parsed', async ({ page }) => {
    await withoutHeroScript(page);
    await page.addInitScript(() => {
      new MutationObserver((records, observer) => {
        for (const node of records.flatMap((r) => [...r.addedNodes])) {
          if (node instanceof HTMLElement && node.matches('pre[data-transcript]')) {
            (window as unknown as { pendingAtParse: boolean }).pendingAtParse = 'pending' in node.closest<HTMLElement>('[data-hero]')!.dataset;
            observer.disconnect();
          }
        }
      }).observe(document, { childList: true, subtree: true });
    });
    await page.goto('./');
    expect(await page.evaluate(() => (window as unknown as { pendingAtParse: boolean }).pendingAtParse)).toBe(true);
    await page.evaluate(() => (document.querySelector<HTMLElement>('[data-hero]')!.dataset.pending = ''));
    await expect(region(page).locator('pre[data-transcript]')).toBeHidden();
  });

  test('the whole transcript shows if the hero script never runs', async ({ page }) => {
    await withoutHeroScript(page);
    await page.goto('./');
    await page.waitForLoadState('load');
    const pre = region(page).locator('pre');
    await expect(pre).toHaveCount(1);
    await expect(pre).toBeVisible();
    expectWholeTranscript(await pre.evaluate((el) => (el as HTMLElement).innerText));
  });
});
