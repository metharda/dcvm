import { copyFileSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { manifest } from './docs-manifest.mjs';
import { UnknownLinkError, toStarlight } from './sync-lib.mjs';

const root = new URL('../../', import.meta.url);
const outDir = new URL('../src/content/docs/docs/', import.meta.url);
const demoOut = new URL('../public/demo/', import.meta.url);

const listed = new Set(manifest.map((e) => e.src));
const missing = ['docs', 'docs/examples']
  .flatMap((d) => readdirSync(new URL(`${d}/`, root)).filter((f) => f.endsWith('.md')).map((f) => `${d}/${f}`))
  .filter((src) => !listed.has(src));
if (missing.length) {
  console.error(`sync-docs: not in docs-manifest.mjs: ${missing.join(', ')}`);
  process.exit(1);
}

const ctx = {
  slugs: new Map(manifest.map((e) => [e.src, e.slug])),
  manifest,
  repo: 'metharda/dcvm',
  branch: 'main',
  site: 'https://metharda.github.io',
  base: '/dcvm',
};

try {
  rmSync(outDir, { recursive: true, force: true });
  for (const entry of manifest) {
    const md = readFileSync(new URL(entry.src, root), 'utf8');
    const target = new URL(`${entry.slug}.md`, outDir);
    mkdirSync(dirname(fileURLToPath(target)), { recursive: true });
    writeFileSync(target, toStarlight(md, entry.src, ctx));
  }
} catch (err) {
  if (!(err instanceof UnknownLinkError)) throw err;
  console.error(`sync-docs: ${err.message}`);
  process.exit(1);
}

mkdirSync(demoOut, { recursive: true });
for (const f of readdirSync(new URL('docs/demo/', root)).filter((n) => n.endsWith('.gif'))) {
  copyFileSync(new URL(`docs/demo/${f}`, root), new URL(f, demoOut));
}
console.log(`sync-docs: wrote ${manifest.length} pages`);
