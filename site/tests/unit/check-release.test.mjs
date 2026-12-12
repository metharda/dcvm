import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { afterEach, describe, expect, it } from 'vitest';

const script = fileURLToPath(new URL('../../scripts/check-release.mjs', import.meta.url));
const run = (root) =>
  spawnSync(process.execPath, [script], { encoding: 'utf8', env: { ...process.env, DCVM_SITE_ROOT: root } });

const tmp = [];
afterEach(() => tmp.splice(0).forEach((d) => rmSync(d, { recursive: true, force: true })));

const stampOg = (root, hero) =>
  writeFileSync(join(root, 'scripts/og-source.sha256'), `${createHash('sha256').update(hero).digest('hex')}  src/data/hero-session.json\n`);

const fixtureTree = () => {
  const root = mkdtempSync(join(tmpdir(), 'check-release-'));
  tmp.push(root);
  for (const dir of ['src/data', 'public/demo', 'bench/results', 'scripts']) mkdirSync(join(root, dir), { recursive: true });
  writeFileSync(join(root, 'src/data/hero-session.json'), '{"placeholder":false}');
  stampOg(root, '{"placeholder":false}');
  writeFileSync(join(root, 'src/data/recordings.json'), '[{"id":"a","media":true}]');
  for (const ext of ['webm', 'mp4', 'jpg']) writeFileSync(join(root, `public/demo/a.${ext}`), 'x');
  writeFileSync(join(root, 'bench/results/0000-00-00-placeholder.json'), '{"placeholder":true,"date":"0000-00-00"}');
  writeFileSync(join(root, 'bench/results/2026-12-20.json'), '{"date":"2026-12-20"}');
  return root;
};

const placeholderTree = () => {
  const root = fixtureTree();
  writeFileSync(join(root, 'src/data/hero-session.json'), '{"placeholder":true}');
  stampOg(root, '{"placeholder":true}');
  writeFileSync(join(root, 'src/data/recordings.json'), '[{"id":"a","media":false}]');
  rmSync(join(root, 'bench/results/2026-12-20.json'));
  return root;
};

describe('check-release.mjs', () => {
  it('fails on placeholder data and names each piece', () => {
    const r = run(placeholderTree());
    expect(r.status).toBe(1);
    expect(r.stderr).toContain('hero-session.json is still a placeholder');
    expect(r.stderr).toContain('recordings: "a" has media: false');
    expect(r.stderr).toContain('bench: newest results (0000-00-00-placeholder.json) are a placeholder');
    expect(r.stderr).not.toContain('og.png');
  });

  it('fails when og.png was made from another hero session, or has no stamp', () => {
    const root = fixtureTree();
    writeFileSync(join(root, 'src/data/hero-session.json'), '{"placeholder":false,"title":"new"}');
    expect(run(root).stderr).toContain('og.png was made from another hero-session.json; run npm run og');
    rmSync(join(root, 'scripts/og-source.sha256'));
    expect(run(root).stderr).toContain('scripts/og-source.sha256 is missing');
    expect(run(root).status).toBe(1);
  });

  it('passes on a complete tree, using the newest bench results', () => {
    const r = run(fixtureTree());
    expect(r.stderr).toBe('');
    expect(r.status).toBe(0);
  });

  it('fails on missing media, oversized files and a fixture build in dist', () => {
    const root = fixtureTree();
    rmSync(join(root, 'public/demo/a.mp4'));
    writeFileSync(join(root, 'public/demo/a.jpg'), Buffer.alloc(81 * 1024));
    mkdirSync(join(root, 'dist/test-fixtures'), { recursive: true });
    const r = run(root);
    expect(r.status).toBe(1);
    expect(r.stderr).toContain('a.mp4 is missing');
    expect(r.stderr).toContain('a.jpg');
    expect(r.stderr).toContain('dist/test-fixtures');
  });
});
