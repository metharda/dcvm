import { metricRows, type Metric, type Results } from './bench';
import { formatValue } from './chart';
import type { Comparisons } from './comparisons';

const and = (items: string[]) => (items.length < 2 ? items.join('') : `${items.slice(0, -1).join(', ')} and ${items.at(-1)}`);
const amount = (v: number, unit: string) => `${formatValue(v)} ${unit}`;

function sooner(results: Results, metric: Metric, lead: string): string | null {
  const rows = metricRows(results, metric);
  const own = rows.find((r) => r.id === 'dcvm')?.median;
  if (own == null) return null;
  const behind = rows.filter((r) => r.id !== 'dcvm' && r.median !== null && r.median > own);
  if (!behind.length) return null;
  return `${lead} ${amount(own, 's')}, sooner than ${and(behind.map((r) => `${r.name} (${amount(r.median!, 's')})`))}.`;
}

export function strengths(results: Results, comparisons: Comparisons): string[] {
  const out: (string | null)[] = [];
  if (!results.placeholder) {
    out.push(sooner(results, 'usable_s', 'A VM answers SSH in'));
    out.push(sooner(results, 'create_s', 'The create command returns in'));
    const vms = results.tools.filter((t) => t.kind === 'vm');
    const own = vms.find((t) => t.id === 'dcvm');
    const heavy = vms.filter((t) => t.id !== 'dcvm' && (t.idle_mem_mb ?? 0) > 0);
    if (own?.idle_mem_mb === 0 && heavy.length) {
      const held = heavy.map((t) => `${t.name}’s ${amount(t.idle_mem_mb!, 'MB')}`);
      out.push(`Nothing of its own stays in memory between commands, against ${and(held)}.`);
    }
    const longer = vms.filter((t) => own && t.id !== 'dcvm' && t.loop_lines > own.loop_lines);
    if (own && longer.length) {
      const lines = longer.map((t) => `${t.loop_lines} for ${t.name}`);
      out.push(`An agent’s create, test and delete loop is ${own.loop_lines} lines of shell, against ${and(lines)}.`);
    }
  }
  const rows = comparisons.features.rows;
  if (rows.length && rows.every((r) => r.cells.dcvm.value === 'yes')) {
    const only = rows.filter((r) => Object.entries(r.cells).every(([id, c]) => id === 'dcvm' || c.value !== 'yes')).length;
    out.push(
      `A yes in all ${rows.length} rows of what an agent needs${only ? `, and the only yes in ${only} of them` : ''}.`,
    );
  }
  return out.filter((s): s is string => s !== null);
}

export function tradeoffs(results: Results): { metric: Metric; text: string }[] {
  if (results.placeholder) return [];
  const own = results.tools.find((t) => t.id === 'dcvm');
  const del = metricRows(results, 'delete_s').find((r) => r.id === 'dcvm')?.median;
  const out: { metric: Metric; text: string }[] = [];
  if (del != null) {
    out.push({
      metric: 'delete_s',
      text:
        `Delete takes ${amount(del, 's')} because dcvm asks the guest to shut down and waits for it, up to 10 s, then ` +
        'removes its DHCP lease, port forwards and static IP and checks that they are gone. Here Vagrant and virt-install ' +
        'switch the VM off at once (`vagrant destroy -f`, `virsh destroy`).',
    });
  }
  if (own?.extra_disk_mb != null) {
    out.push({
      metric: 'extra_disk_mb',
      text:
        `Each VM adds ${amount(own.extra_disk_mb, 'MB')} because on first boot dcvm installs the updates published since ` +
        'the cloud image was built, and tools such as `curl`, `rsync`, `htop` and `vim`; the disk is measured after that. ' +
        'The other tools here boot the image as it is; the extra space buys a VM that is up to date when you log in.',
    });
  }
  return out;
}
