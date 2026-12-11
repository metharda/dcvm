import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { afterEach, describe, expect, it } from 'vitest';

const script = fileURLToPath(new URL('../../scripts/check-release.mjs', import.meta.url));
const siteRoot = fileURLToPath(new URL('../..', import.meta.url));
const run = (root) =>
  spawnSync(process.execPath, [script], { encoding: 'utf8', env: { ...process.env, DCVM_SITE_ROOT: root } });

const tmp = [];
afterEach(() => tmp.splice(0).forEach((d) => rmSync(d, { recursive: true, force: true })));

const fixtureTree = () => {
  const root = mkdtempSync(join(tmpdir(), 'check-release-'));
  tmp.push(root);
  mkdirSync(join(root, 'src/data'), { recursive: true });
  mkdirSync(join(root, 'public/demo'), { recursive: true });
  mkdirSync(join(root, 'bench/results'), { recursive: true });
  writeFileSync(join(root, 'src/data/hero-session.json'), '{"placeholder":false}');
  writeFileSync(join(root, 'src/data/recordings.json'), '[{"id":"a","media":true}]');
  for (const ext of ['webm', 'mp4', 'jpg']) writeFileSync(join(root, `public/demo/a.${ext}`), 'x');
  writeFileSync(join(root, 'bench/results/0000-00-00-placeholder.json'), '{"placeholder":true,"date":"0000-00-00"}');
  writeFileSync(join(root, 'bench/results/2026-12-20.json'), '{"date":"2026-12-20"}');
  return root;
};

describe('check-release.mjs', () => {
  it('fails on the current tree and names the placeholder data', () => {
    const r = run(siteRoot);
    expect(r.status).toBe(1);
    expect(r.stderr).toContain('hero-session.json');
    expect(r.stderr).toContain('recordings');
    expect(r.stderr).toContain('bench');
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
