import { metricRows, summarize, type Results } from './bench';

export type Value = 'yes' | 'no' | 'partial' | 'not documented';
export type Cell = { value: Value; note?: string; url?: string; quote?: string };
export type TextCell = { text: string; url?: string; quote?: string };

export type Start =
  | { source: 'measured'; tool: string; note?: string }
  | { source: 'quoted'; value: number; unit: 's' | 'ms'; note?: string; url: string; quote: string }
  | { source: 'not documented'; note?: string; url?: string; quote?: string };

export type Approach = {
  id: string;
  name: string;
  own_kernel: Cell;
  full_distro: Cell;
  docker_inside: Cell;
  needs_root: TextCell;
  boundary: TextCell;
  start: Start;
};

export type Comparisons = {
  approaches: Approach[];
  features: { tools: string[]; rows: { feature: string; cells: Record<string, Cell> }[] };
};

const TOOLS = ['dcvm', 'multipass', 'vagrant', 'virt-install', 'docker'];
const VALUES: Value[] = ['yes', 'no', 'partial', 'not documented'];
const CELLS = ['own_kernel', 'full_distro', 'docker_inside'] as const;
const TEXTS = ['needs_root', 'boundary'] as const;

function checkUrl(where: string, url: string | undefined, dcvm: boolean, missing?: string): string[] {
  if (url === undefined) return missing ? [`${where}: ${missing}`] : [];
  if (dcvm) return url.startsWith('docs/') ? [] : [`${where}: url must start with docs/`];
  return url.startsWith('https://') ? [] : [`${where}: url must start with https://`];
}

function checkCell(where: string, cell: Cell | undefined, dcvm: boolean): string[] {
  if (!cell) return [`${where}: missing`];
  if (!VALUES.includes(cell.value)) return [`${where}: value must be one of ${VALUES.join(', ')}`];
  const sourced = cell.value !== 'not documented';
  if (!sourced && (cell.url || cell.quote)) return [`${where}: "not documented" can't have a source`];
  const problems = checkUrl(where, cell.url, dcvm, sourced ? `"${cell.value}" needs a url` : undefined);
  if (dcvm && cell.quote) problems.push(`${where}: dcvm cells link to the docs instead of quoting`);
  return problems;
}

function checkText(where: string, cell: TextCell | undefined, dcvm: boolean): string[] {
  if (!cell?.text) return [`${where}: missing`];
  const problems = checkUrl(where, cell.url, dcvm, 'needs a url');
  if (dcvm && cell.quote) problems.push(`${where}: dcvm cells link to the docs instead of quoting`);
  return problems;
}

function checkStart(where: string, start: Start, results: Results): string[] {
  if (start.source === 'measured') {
    const problems: string[] = [];
    if ('value' in start || 'unit' in start) problems.push(`${where}: measured values come from the results, not the file`);
    if (!results.tools.some((t) => t.id === start.tool)) problems.push(`${where}: tool "${start.tool}" is not in the results`);
    return problems;
  }
  if (start.source === 'quoted') {
    const problems: string[] = [];
    problems.push(...checkUrl(where, start.url, false, 'quoted needs a url'));
    if (!start.quote) problems.push(`${where}: quoted needs a quote`);
    if (!(typeof start.value === 'number' && start.value > 0) || !['s', 'ms'].includes(start.unit)) problems.push(`${where}: quoted needs a value in s or ms`);
    return problems;
  }
  if (start.source === 'not documented') {
    if ('value' in start || 'unit' in start) return [`${where}: "not documented" can't have a value or unit`];
    return start.quote && !start.url ? [`${where}: a quote needs a url`] : checkUrl(where, start.url, false);
  }
  return [`${where}: source must be measured, quoted or not documented`];
}

export function validateComparisons(c: Comparisons, results: Results): string[] {
  const problems: string[] = [];
  const ids = new Set<string>();
  for (const a of c.approaches) {
    const where = `approaches ${a.id}`;
    if (ids.has(a.id)) problems.push(`${where}: duplicate id`);
    ids.add(a.id);
    const dcvm = a.id === 'dcvm';
    for (const key of CELLS) problems.push(...checkCell(`${where} ${key}`, a[key], dcvm));
    for (const key of TEXTS) problems.push(...checkText(`${where} ${key}`, a[key], dcvm));
    problems.push(...checkStart(`${where} start`, a.start, results));
  }
  if (c.features.tools.join() !== TOOLS.join()) problems.push(`features tools: must be ${TOOLS.join(', ')}`);
  for (const row of c.features.rows) {
    for (const tool of TOOLS) problems.push(...checkCell(`features "${row.feature}" ${tool}`, row.cells[tool], tool === 'dcvm'));
    for (const tool of Object.keys(row.cells)) if (!TOOLS.includes(tool)) problems.push(`features "${row.feature}" ${tool}: not a compared tool`);
  }
  return problems;
}

export type StartShown = {
  source: Start['source'];
  value: number | null;
  unit: 's' | 'ms' | null;
  runs: number;
  oneshot?: number | null;
  note?: string;
  url?: string;
  quote?: string;
};

export function startOf(a: Approach, results: Results): StartShown {
  const { start } = a;
  if (start.source === 'quoted') return { ...start, runs: 0 };
  if (start.source === 'not documented') return { ...start, value: null, unit: null, runs: 0 };
  const tool = results.tools.find((t) => t.id === start.tool);
  const ok = (tool?.runs ?? []).filter((r) => r.ok && r.usable_s !== null).map((r) => r.usable_s!);
  const shown: StartShown = { source: 'measured', value: ok.length ? summarize(ok).median : null, unit: 's', runs: ok.length, note: start.note };
  if (tool?.kind === 'container') shown.oneshot = metricRows(results, 'oneshot_s', 'container').find((r) => r.id === tool.id)?.median ?? null;
  return shown;
}
