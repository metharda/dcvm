import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dev } from 'astro';
import { chromium } from '@playwright/test';

const root = fileURLToPath(new URL('..', import.meta.url));
const out = fileURLToPath(new URL('../public/og.png', import.meta.url));
const hero = new URL('../src/data/hero-session.json', import.meta.url);
const stamp = fileURLToPath(new URL('og-source.sha256', import.meta.url));

const ogRoute = {
  name: 'dcvm-og-card',
  hooks: {
    'astro:config:setup': ({ injectRoute }) => {
      injectRoute({ pattern: '/og-card', entrypoint: './scripts/og-card.astro' });
    },
  },
};

const server = await dev({ root, logLevel: 'warn', devToolbar: { enabled: false }, integrations: [ogRoute] });
const browser = await chromium.launch();
try {
  const page = await browser.newPage({ viewport: { width: 1200, height: 630 }, reducedMotion: 'reduce' });
  await page.goto(`http://localhost:${server.address.port}/dcvm/og-card/`);
  await page.evaluate(() => document.fonts.ready);
  await page.screenshot({ path: out });
  writeFileSync(stamp, `${createHash('sha256').update(readFileSync(hero)).digest('hex')}  src/data/hero-session.json\n`);
  console.log(`wrote ${out} and ${stamp}`);
} finally {
  await browser.close();
  await server.stop();
}
