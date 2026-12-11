import { readdirSync, readFileSync } from 'node:fs';
import { basename, join } from 'node:path';
import Ajv2020 from 'ajv/dist/2020.js';
import schema from '../../bench/schema.json' with { type: 'json' };

export type Run = {
  ok: boolean;
  usable_s: number | null;
  create_s: number | null;
  delete_s: number | null;
  oneshot_s?: number | null;
};

export type Tool = {
  id: 'dcvm' | 'multipass' | 'vagrant' | 'virt-install' | 'docker';
  name: string;
  version: string | null;
  kind: 'vm' | 'container';
  image: string;
  runs: Run[];
  extra_disk_mb: number | null;
  idle_mem_mb: number | null;
  loop_lines: number;
  loop_script: string;
};

export type Results = {
  schema: 1;
  placeholder: boolean;
  date: string;
  host: { name: string | null; cpu: string | null; ram_gb: number | null; disk: string | null; os: string | null; kernel: string | null };
  libvirtd_mem_mb?: number | null;
  tools: Tool[];
};

export type Metric = 'usable_s' | 'create_s' | 'delete_s' | 'oneshot_s' | 'extra_disk_mb';

export type Row = {
  id: Tool['id'];
  name: string;
  median: number | null;
  min: number | null;
  max: number | null;
  okRuns: number;
  totalRuns: number;
  runs: (number | null)[];
};

export function summarize(values: number[]) {
  if (!values.length) throw new Error('summarize needs at least one value');
  const sorted = [...values].sort((a, b) => a - b);
  const mid = sorted.length >> 1;
  const median = sorted.length % 2 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
  return { median, min: sorted[0], max: sorted.at(-1)!, n: sorted.length };
}

function values(tool: Tool, metric: Metric): (number | null)[] {
  if (metric === 'extra_disk_mb') return tool.runs.length ? [tool.extra_disk_mb] : [];
  return tool.runs.map((run) => (run.ok ? (run[metric] ?? null) : null));
}

export function metricRows(results: Results, metric: Metric, kind: Tool['kind'] = 'vm'): Row[] {
  const rows = results.tools
    .filter((tool) => tool.kind === kind)
    .map((tool) => {
      const runs = values(tool, metric);
      const ok = runs.filter((v): v is number => v !== null);
      const stats = ok.length ? summarize(ok) : { median: null, min: null, max: null };
      return { id: tool.id, name: tool.name, median: stats.median, min: stats.min, max: stats.max, okRuns: ok.length, totalRuns: runs.length, runs };
    });
  return rows.sort((a, b) => (a.median ?? Infinity) - (b.median ?? Infinity) || a.name.localeCompare(b.name));
}

let validate: ReturnType<Ajv2020['compile']> | undefined;

function check(file: string, data: unknown): Results {
  validate ??= new Ajv2020({ allErrors: true, allowUnionTypes: true }).compile(schema);
  if (!validate(data)) {
    const errors = validate.errors!.map((e) => `${e.instancePath || '/'} ${e.message}`);
    throw new Error(`${file} does not match bench/schema.json: ${errors.join('; ')}`);
  }
  return data as Results;
}

export function newestOf(files: Record<string, unknown>, where: string): { file: string; results: Results } {
  const all = Object.entries(files).map(([path, data]) => ({ file: basename(path), results: check(path, data) }));
  if (!all.length) throw new Error(`${where} has no results file`);
  return all.reduce((newest, r) => (r.results.date > newest.results.date ? r : newest));
}

export function loadLatest(dir: string): { file: string; results: Results } {
  const files = readdirSync(dir).filter((f) => f.endsWith('.json'));
  return newestOf(Object.fromEntries(files.map((f) => [join(dir, f), JSON.parse(readFileSync(join(dir, f), 'utf8'))])), dir);
}

export function loadLatestResults(dir: string): Results {
  return loadLatest(dir).results;
}
