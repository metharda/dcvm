import { mkdirSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { chromium } from '@playwright/test';

const usage = 'usage: node scripts/shots.mjs <out-dir> [base-url]  (serve the site first: npm run build && npm run preview)';
const [outArg, baseArg = 'http://localhost:4321/dcvm/'] = process.argv.slice(2);
if (!outArg) {
  console.error(usage);
  process.exit(2);
}

const out = resolve(outArg);
const pages = [
  { name: 'landing', path: '' },
  { name: 'docs-users', path: 'docs/users/' },
];
const widths = [320, 375, 768, 1280, 1600];
const motions = (process.env.SHOTS_MOTION ?? 'reduce').split(',');

mkdirSync(out, { recursive: true });
const browser = await chromium.launch();
try {
  for (const motion of motions) {
    for (const width of widths) {
      const context = await browser.newContext({ viewport: { width, height: 900 }, reducedMotion: motion });
      const page = await context.newPage();
      for (const { name, path } of pages) {
        await page.goto(new URL(path, baseArg).href, { waitUntil: 'networkidle' });
        await page.evaluate(() => document.fonts.ready);
        const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
        const file = join(out, `${name}-${width}${motion === 'reduce' ? '' : `-${motion}`}.png`);
        await page.screenshot({ path: file, fullPage: true });
        console.log(`${file}${overflow > 0 ? `  scrolls sideways by ${overflow}px` : ''}`);
      }
      await context.close();
    }
  }
} finally {
  await browser.close();
}
