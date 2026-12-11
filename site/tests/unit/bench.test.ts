import { copyFileSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import { loadLatest, loadLatestResults, metricRows, summarize, type Results } from '../../src/lib/bench';

const sample: Results = JSON.parse(readFileSync('tests/fixtures/bench/sample.json', 'utf8'));
const copy = (): Results => structuredClone(sample);

function dirWith(files: Record<string, unknown>) {
  const dir = mkdtempSync(join(tmpdir(), 'dcvm-bench-'));
  for (const [name, data] of Object.entries(files)) writeFileSync(join(dir, name), JSON.stringify(data));
  return dir;
}

describe('summarize', () => {
  it('gives the median, min, max and count', () => {
    expect(summarize([3, 1, 2])).toEqual({ median: 2, min: 1, max: 3, n: 3 });
  });

  it('takes the mean of the middle two for an even count', () => {
    expect(summarize([4, 1, 3, 2]).median).toBe(2.5);
  });
});

describe('metricRows', () => {
  it('leaves containers out and ranks the VM tools fastest first', () => {
    const rows = metricRows(sample, 'usable_s');
    expect(rows.map((r) => r.id)).toEqual(['virt-install', 'dcvm', 'multipass', 'vagrant']);
    const medians = rows.map((r) => r.median!);
    expect(medians).toEqual([...medians].sort((a, b) => a - b));
  });

  it('summarizes only the successful runs of a tool with a failed run', () => {
    const multipass = metricRows(sample, 'usable_s').find((r) => r.id === 'multipass')!;
    expect(sample.tools.find((t) => t.id === 'multipass')!.runs.map((r) => r.ok)).toEqual([true, true, false, true, true]);
    expect(multipass).toMatchObject({ okRuns: 4, totalRuns: 5, median: 60.6, min: 58.7, max: 63.4 });
    expect(multipass.runs).toEqual([61.0, 58.7, null, 63.4, 60.2]);
  });

  it('ignores a value recorded by a failed run', () => {
    const multipass = metricRows(sample, 'delete_s').find((r) => r.id === 'multipass')!;
    expect(multipass).toMatchObject({ okRuns: 4, max: 4.8 });
    expect(multipass.runs[2]).toBeNull();
  });

  it('puts a tool whose runs all failed last, without a median', () => {
    const data = copy();
    const fastest = data.tools.find((t) => t.id === 'virt-install')!;
    fastest.runs = fastest.runs.map((r) => ({ ...r, ok: false, usable_s: null }));
    const rows = metricRows(data, 'usable_s');
    expect(rows.at(-1)).toMatchObject({ id: 'virt-install', median: null, min: null, max: null, okRuns: 0, totalRuns: 5 });
    expect(rows[0].id).toBe('dcvm');
  });

  it('reads extra disk as one value per tool', () => {
    const rows = metricRows(sample, 'extra_disk_mb');
    expect(rows.map((r) => r.id)).toEqual(['virt-install', 'dcvm', 'vagrant', 'multipass']);
    expect(rows[1]).toMatchObject({ median: 212.4, min: 212.4, max: 212.4, okRuns: 1, totalRuns: 1, runs: [212.4] });
  });

  it('returns the container rows when asked for them', () => {
    expect(metricRows(sample, 'usable_s', 'container').map((r) => r.id)).toEqual(['docker']);
  });

  it('reads the one-shot docker run time of a container', () => {
    expect(metricRows(sample, 'oneshot_s', 'container')[0]).toMatchObject({ id: 'docker', median: 0.7, okRuns: 5, totalRuns: 5 });
  });
});

describe('loadLatestResults', () => {
  it('returns the file with the newest date, whatever the file names', () => {
    const older = { ...copy(), date: '2026-03-04' };
    const newer = { ...copy(), date: '2026-11-30' };
    expect(loadLatestResults(dirWith({ 'b.json': older, 'a.json': newer })).date).toBe('2026-11-30');
    expect(loadLatest(dirWith({ 'b.json': older, 'a.json': newer })).file).toBe('a.json');
  });

  it('throws on an invalid file, naming the file and the field', () => {
    const bad = copy();
    (bad.tools[1].runs[0] as unknown as { usable_s: string }).usable_s = 'fast';
    expect(() => loadLatestResults(dirWith({ 'good.json': sample, 'bad.json': bad }))).toThrow(
      /bad\.json.*\/tools\/1\/runs\/0\/usable_s/,
    );
  });

  it('names a missing field', () => {
    const { date: _, ...undated } = copy();
    expect(() => loadLatestResults(dirWith({ 'undated.json': undated }))).toThrow(/undated\.json.*'date'/);
  });

  it('refuses a successful run without its times', () => {
    const bad = copy();
    bad.tools[0].runs[0].create_s = null;
    expect(() => loadLatestResults(dirWith({ 'bad.json': bad }))).toThrow(/\/tools\/0\/runs\/0\/create_s/);
  });

  it('requires the one-shot time on container runs and refuses it on VM runs', () => {
    const missing = copy();
    delete missing.tools[4].runs[0].oneshot_s;
    expect(() => loadLatestResults(dirWith({ 'missing.json': missing }))).toThrow(/\/tools\/4\/runs\/0 .*'oneshot_s'/);
    const extra = copy();
    extra.tools[0].runs[0].oneshot_s = 1;
    expect(() => loadLatestResults(dirWith({ 'extra.json': extra }))).toThrow(/extra\.json.*\/tools\/0\/runs\/0/);
  });

  it('accepts the committed placeholder, whose loop scripts match site/bench/loops', () => {
    const dir = mkdtempSync(join(tmpdir(), 'dcvm-bench-'));
    copyFileSync('bench/results/0000-00-00-placeholder.json', join(dir, 'placeholder.json'));
    const placeholder = loadLatestResults(dir);
    expect(placeholder.placeholder).toBe(true);
    for (const tool of placeholder.tools) {
      expect(tool.runs).toEqual([]);
      expect([tool.version, tool.extra_disk_mb, tool.idle_mem_mb]).toEqual([null, null, null]);
      const script = readFileSync(`bench/loops/${tool.id}.sh`, 'utf8').replace(/^#!.*\n/, '');
      expect(tool.loop_script, tool.id).toBe(script);
      expect(tool.loop_lines, tool.id).toBe(script.split('\n').filter((l) => l.trim()).length);
    }
  });
});
