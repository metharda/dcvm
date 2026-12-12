import { createHash } from 'node:crypto';
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = process.env.DCVM_SITE_ROOT ?? join(dirname(fileURLToPath(import.meta.url)), '..');
const readJson = (path) => JSON.parse(readFileSync(join(root, path), 'utf8'));
const MAX_VIDEO = 1.5 * 1024 * 1024;
const MAX_POSTER = 80 * 1024;
const problems = [];

if (readJson('src/data/hero-session.json').placeholder) {
  problems.push('hero-session.json is still a placeholder (placeholder: true)');
}

const stamp = join(root, 'scripts/og-source.sha256');
const heroHash = createHash('sha256').update(readFileSync(join(root, 'src/data/hero-session.json'))).digest('hex');
if (!existsSync(stamp)) problems.push('og.png: scripts/og-source.sha256 is missing; run npm run og');
else if (readFileSync(stamp, 'utf8').split(/\s/)[0] !== heroHash) {
  problems.push('og.png was made from another hero-session.json; run npm run og');
}

for (const r of readJson('src/data/recordings.json')) {
  if (r.media === false) problems.push(`recordings: "${r.id}" has media: false`);
  for (const ext of ['webm', 'mp4', 'jpg']) {
    const file = join(root, 'public/demo', `${r.id}.${ext}`);
    if (!existsSync(file)) {
      if (r.media !== false) problems.push(`recordings: public/demo/${r.id}.${ext} is missing`);
      continue;
    }
    const size = statSync(file).size;
    const limit = ext === 'jpg' ? MAX_POSTER : MAX_VIDEO;
    if (size > limit) problems.push(`recordings: public/demo/${r.id}.${ext} is ${size} bytes, over ${limit}`);
  }
}

const resultsDir = join(root, 'bench/results');
const results = existsSync(resultsDir)
  ? readdirSync(resultsDir)
      .filter((f) => f.endsWith('.json'))
      .map((f) => ({ f, data: readJson(`bench/results/${f}`) }))
      .sort((a, b) => String(a.data.date).localeCompare(String(b.data.date)))
  : [];
const newest = results.at(-1);
if (!newest) problems.push('bench: no results in bench/results');
else if (newest.data.placeholder) problems.push(`bench: newest results (${newest.f}) are a placeholder`);

if (existsSync(join(root, 'dist/test-fixtures'))) {
  problems.push('dist/test-fixtures exists: dist is a test-fixture build and must not be deployed');
}

if (problems.length) {
  console.error('Release check failed:');
  for (const p of problems) console.error(`  - ${p}`);
  process.exit(1);
}
console.log('Release check passed');
