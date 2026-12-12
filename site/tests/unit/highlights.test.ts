import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import { loadLatestResults, metricRows, type Results } from '../../src/lib/bench';
import type { Comparisons } from '../../src/lib/comparisons';
import { strengths, tradeoffs } from '../../src/lib/highlights';

const real: Comparisons = JSON.parse(readFileSync('src/data/comparisons.json', 'utf8'));
const sample: Results = JSON.parse(readFileSync('tests/fixtures/bench/sample.json', 'utf8'));
const placeholder: Results = JSON.parse(readFileSync('tests/fixtures/bench/placeholder.json', 'utf8'));

describe('strengths', () => {
  it('names only the VM tools dcvm beats, with their medians', () => {
    const text = strengths(sample, real);
    expect(text).toContain('A VM answers SSH in 38.4 s, sooner than Multipass (60.6 s) and Vagrant (72.3 s).');
    expect(text.join(' ')).not.toContain('virt-install (');
  });

  it('compares idle memory only with tools that hold some, and loop length only with longer loops', () => {
    const text = strengths(sample, real);
    expect(text).toContain('Nothing of its own stays in memory between commands, against Multipass’s 41.7 MB.');
    expect(text).toContain('An agent’s create, test and delete loop is 5 lines of shell, against 7 for Vagrant and 12 for virt-install.');
  });

  it('counts the agent rows where dcvm is the only yes', () => {
    const only = real.features.rows.filter((r) => Object.entries(r.cells).every(([id, c]) => id === 'dcvm' || c.value !== 'yes')).length;
    expect(strengths(placeholder, real)).toEqual([
      `A yes in all ${real.features.rows.length} rows of what an agent needs, and the only yes in ${only} of them.`,
    ]);
  });

  it('drops the agent line when dcvm misses a row', () => {
    const c = structuredClone(real);
    c.features.rows[0].cells.dcvm.value = 'partial';
    expect(strengths(placeholder, c)).toEqual([]);
  });

  it('drops a speed claim dcvm no longer wins', () => {
    const r = structuredClone(sample);
    for (const run of r.tools.find((t) => t.id === 'dcvm')!.runs) run.usable_s = 99;
    expect(strengths(r, real).join(' ')).not.toContain('answers SSH');
  });

  it('holds for the newest results: every tool named as behind really is', () => {
    const latest = loadLatestResults('bench/results');
    for (const [metric, lead] of [
      ['usable_s', 'A VM answers SSH in'],
      ['create_s', 'The create command returns in'],
    ] as const) {
      const line = strengths(latest, real).find((t) => t.startsWith(lead));
      if (!line) continue;
      const rows = metricRows(latest, metric);
      const own = rows.find((r) => r.id === 'dcvm')!.median!;
      for (const r of rows) if (line.includes(`${r.name} (`)) expect(r.median!).toBeGreaterThan(own);
    }
  });
});

describe('tradeoffs', () => {
  it('explains delete and extra disk with dcvm’s own numbers', () => {
    const [del, disk] = tradeoffs(sample);
    expect(del.metric).toBe('delete_s');
    expect(del.text).toMatch(/^Delete takes 2\.0 s because dcvm asks the guest to shut down/);
    expect(disk.metric).toBe('extra_disk_mb');
    expect(disk.text).toMatch(/^Each VM adds 212 MB because on first boot dcvm installs the updates/);
  });

  it('says nothing before anything is measured', () => {
    expect(tradeoffs(placeholder)).toEqual([]);
  });
});
