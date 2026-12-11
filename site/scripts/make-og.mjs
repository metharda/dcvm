import { fileURLToPath } from 'node:url';
import { dev } from 'astro';
import { chromium } from '@playwright/test';

const root = fileURLToPath(new URL('..', import.meta.url));
const out = fileURLToPath(new URL('../public/og.png', import.meta.url));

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
  console.log(`wrote ${out}`);
} finally {
  await browser.close();
  await server.stop();
}
