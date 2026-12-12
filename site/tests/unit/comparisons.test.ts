import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import { loadLatestResults, type Results } from '../../src/lib/bench';
import { startOf, validateComparisons, type Comparisons } from '../../src/lib/comparisons';

const real: Comparisons = JSON.parse(readFileSync('src/data/comparisons.json', 'utf8'));
const sample: Results = JSON.parse(readFileSync('tests/fixtures/bench/sample.json', 'utf8'));
const placeholder: Results = JSON.parse(readFileSync('tests/fixtures/bench/placeholder.json', 'utf8'));
const copy = (): Comparisons => structuredClone(real);
const approach = (c: Comparisons, id: string) => c.approaches.find((a) => a.id === id)!;

describe('validateComparisons', () => {
  it('finds nothing wrong with the real file, against the newest results and the sample', () => {
    expect(validateComparisons(real, loadLatestResults('bench/results'))).toEqual([]);
    expect(validateComparisons(real, sample)).toEqual([]);
    expect(validateComparisons(real, placeholder)).toEqual([]);
  });

  it('reports a non-dcvm feature cell that says yes, no or partial without a source', () => {
    for (const value of ['yes', 'no', 'partial'] as const) {
      const c = copy();
      c.features.rows[0].cells.multipass = { value };
      expect(validateComparisons(c, sample)).toEqual([`features "${c.features.rows[0].feature}" multipass: "${value}" needs a url`]);
    }
  });

  it('lets a cell nobody can source say "not documented" without a url', () => {
    const c = copy();
    c.features.rows[0].cells.vagrant = { value: 'not documented' };
    expect(validateComparisons(c, sample)).toEqual([]);
  });

  it('reports a non-dcvm approach cell without a source', () => {
    const c = copy();
    approach(c, 'firecracker').own_kernel = { value: 'yes' };
    approach(c, 'docker').boundary = { text: 'the host kernel' };
    expect(validateComparisons(c, sample)).toEqual([
      'approaches docker boundary: needs a url',
      'approaches firecracker own_kernel: "yes" needs a url',
    ]);
  });

  it('reports a dcvm cell that links outside the docs', () => {
    const c = copy();
    c.features.rows[0].cells.dcvm = { value: 'yes', url: 'https://example.com/' };
    expect(validateComparisons(c, sample)).toEqual([`features "${c.features.rows[0].feature}" dcvm: url must start with docs/`]);
  });

  it('reports a quote on a dcvm text cell', () => {
    const c = copy();
    approach(c, 'dcvm').boundary = { ...approach(c, 'dcvm').boundary, quote: 'KVM' };
    expect(validateComparisons(c, sample)).toEqual(['approaches dcvm boundary: dcvm cells link to the docs instead of quoting']);
  });

  it('reports a value or unit on a "not documented" start', () => {
    const c = copy();
    approach(c, 'cloud').start = { ...approach(c, 'cloud').start, value: 60, unit: 's' } as never;
    expect(validateComparisons(c, sample)).toEqual(['approaches cloud start: "not documented" can\'t have a value or unit']);
  });

  it('reports a quoted start without a url and a quote', () => {
    const c = copy();
    approach(c, 'firecracker').start = { source: 'quoted', value: 125, unit: 'ms' } as never;
    expect(validateComparisons(c, sample)).toEqual(['approaches firecracker start: quoted needs a url', 'approaches firecracker start: quoted needs a quote']);
  });

  it('reports a measured start whose tool is not in the results', () => {
    const c = copy();
    approach(c, 'docker').start = { source: 'measured', tool: 'podman' };
    expect(validateComparisons(c, sample)).toEqual(['approaches docker start: tool "podman" is not in the results']);
  });

  it('reports a measured start with a value typed in', () => {
    const c = copy();
    approach(c, 'dcvm').start = { source: 'measured', tool: 'dcvm', value: 12 } as never;
    expect(validateComparisons(c, sample)).toEqual(['approaches dcvm start: measured values come from the results, not the file']);
  });

  it('reports a feature row that leaves a tool out', () => {
    const c = copy();
    delete (c.features.rows[1].cells as Record<string, unknown>)['virt-install'];
    expect(validateComparisons(c, sample)).toEqual([`features "${c.features.rows[1].feature}" virt-install: missing`]);
  });
});

describe('startOf', () => {
  it('takes the median time to a usable machine from the results', () => {
    expect(startOf(approach(real, 'dcvm'), sample)).toMatchObject({ value: 38.4, unit: 's', source: 'measured' });
    expect(startOf(approach(real, 'docker'), sample)).toMatchObject({ value: 0.9, unit: 's', source: 'measured' });
  });

  it('has no value while the results are a placeholder', () => {
    expect(startOf(approach(real, 'dcvm'), placeholder)).toMatchObject({ value: null, source: 'measured' });
    expect(startOf(approach(real, 'docker'), placeholder)).toMatchObject({ value: null, oneshot: null });
  });

  it('adds the median one-shot run to a container start, and only to it', () => {
    expect(startOf(approach(real, 'docker'), sample).oneshot).toBe(0.7);
    expect(startOf(approach(real, 'dcvm'), sample)).not.toHaveProperty('oneshot');
  });

  it('passes a quoted start through', () => {
    expect(startOf(approach(real, 'firecracker'), sample)).toMatchObject({ value: 125, unit: 'ms', source: 'quoted' });
  });
});
