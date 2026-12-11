import { test, expect, type Page } from '@playwright/test';
import AxeBuilder from '@axe-core/playwright';

const FIXTURE = './test-fixtures/figures/';

const labels: Record<string, string[]> = {
  'agent-loop': [
    'create --wait --json',
    'cp',
    'exec',
    'exits with the command’s status',
    'delete --yes',
    '--ttl 2h',
    'a crashed run: the reaper checks every 5 minutes and deletes it after its TTL',
  ],
  socket: [
    'agent (group dcvm)',
    '/run/dcvm/dcvm.sock (0660)',
    'dcvm@.service (root)',
    'who: SO_PEERCRED',
    'role, owner, quota',
    'lock the VM',
    'run the scripts',
    'audit.log',
    'libvirt / KVM',
  ],
  isolation: ['virbr-dc 10.10.10.0/24', 'alice’s VM', 'agent’s VM', 'blocked', 'not even ARP', 'same owner', 'shared', 'dcvm share'],
  'create-flow': [
    'dcvm create web',
    'cloud image',
    'downloaded once',
    'web-disk.qcow2',
    'copy-on-write overlay',
    'cloud-init seed',
    'user, password hash, SSH key, packages',
    'libvirt + KVM',
    'datacenter-net',
    '10.10.10.0/24, NAT + DHCP',
    'dcvm network ports setup',
  ],
};

const names = Object.keys(labels);

async function open(page: Page, width: number) {
  await page.setViewportSize({ width, height: 900 });
  await page.goto(FIXTURE);
  await page.evaluate(() => document.fonts.ready);
}

function visibleSvgReport(page: Page) {
  return page.evaluate(() => {
    const report: Record<string, { svgs: number; text: string; issues: string[] }> = {};
    for (const fig of document.querySelectorAll<HTMLElement>('figure[data-figure]')) {
      const issues: string[] = [];
      const svgs = [...fig.querySelectorAll('svg')].filter((s) => s.getBoundingClientRect().width > 0);
      report[fig.dataset.figure!] = { svgs: svgs.length, text: '', issues };
      if (svgs.length !== 1) continue;
      const svg = svgs[0];
      const vb = svg.viewBox.baseVal;
      const scale = svg.getBoundingClientRect().width / vb.width;
      const texts = [...svg.querySelectorAll('text')];
      const boxes = texts.map((t) => t.getBBox());
      const label = (t: Element) => `"${t.textContent}"`;
      report[fig.dataset.figure!].text = texts.map((t) => t.textContent).join(' ').replace(/\s+/g, ' ');
      for (const t of svg.querySelectorAll('text, tspan')) {
        const px = parseFloat(getComputedStyle(t).fontSize) * scale;
        if (px < 12) issues.push(`${label(t)} renders at ${px.toFixed(1)}px`);
      }
      texts.forEach((t, i) => {
        const b = boxes[i];
        if (b.x < vb.x || b.y < vb.y || b.x + b.width > vb.x + vb.width || b.y + b.height > vb.y + vb.height) {
          issues.push(`${label(t)} leaves the viewBox`);
        }
        for (let j = i + 1; j < texts.length; j++) {
          const o = boxes[j];
          const dx = Math.min(b.x + b.width, o.x + o.width) - Math.max(b.x, o.x);
          const dy = Math.min(b.y + b.height, o.y + o.height) - Math.max(b.y, o.y);
          if (dx > 1 && dy > 0.25 * Math.min(b.height, o.height)) issues.push(`${label(t)} overlaps ${label(texts[j])}`);
        }
      });
      for (const node of svg.querySelectorAll('[data-node]')) {
        const r = node.querySelector('rect')!.getBBox();
        for (const t of node.querySelectorAll('text')) {
          const b = t.getBBox();
          if (b.x < r.x + 4 || b.x + b.width > r.x + r.width - 4 || b.y < r.y || b.y + b.height > r.y + r.height) {
            issues.push(`${label(t)} sticks out of its box`);
          }
        }
      }
    }
    return report;
  });
}

test('the four figures each carry a title, a description and a caption', async ({ page }) => {
  await open(page, 1280);
  const figures = page.locator('figure[data-figure]');
  await expect(figures).toHaveCount(names.length);
  expect(await figures.evaluateAll((els) => els.map((el) => (el as HTMLElement).dataset.figure))).toEqual(names);

  for (const name of names) {
    const figure = page.locator(`figure[data-figure="${name}"]`);
    await expect(figure.locator('figcaption')).not.toBeEmpty();
    const svgs = figure.locator('svg');
    expect(await svgs.count()).toBeGreaterThan(0);
    for (const svg of await svgs.all()) {
      await expect(svg).toHaveAttribute('role', 'img');
      const ids = (await svg.getAttribute('aria-labelledby'))!.split(' ');
      expect(ids).toHaveLength(2);
      const [title, desc] = ids.map((id) => svg.locator(`[id="${id}"]`));
      expect(await title.evaluate((el) => el.tagName)).toBe('title');
      expect(await desc.evaluate((el) => el.tagName)).toBe('desc');
      expect((await title.textContent())!.trim()).not.toBe('');
      expect((await desc.textContent())!.trim().length).toBeGreaterThan(80);
    }
  }

  const ids = await page.locator('[id]').evaluateAll((els) => els.map((el) => el.id));
  expect(new Set(ids).size).toBe(ids.length);
});

for (const width of [320, 375, 768, 860, 1280]) {
  test(`at ${width}px each figure shows one legible diagram that fits`, async ({ page }) => {
    await open(page, width);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    const main = (await page.locator('main').boundingBox())!;
    for (const name of names) {
      const box = (await page.locator(`figure[data-figure="${name}"]`).boundingBox())!;
      expect(box.x).toBeGreaterThanOrEqual(main.x);
      expect(box.x + box.width).toBeLessThanOrEqual(main.x + main.width + 0.5);
    }
    const report = await visibleSvgReport(page);
    for (const name of names) {
      expect(report[name].svgs, name).toBe(1);
      expect(report[name].issues, name).toEqual([]);
      for (const text of labels[name]) expect(report[name].text.toLowerCase(), name).toContain(text.toLowerCase());
    }
  });
}

for (const width of [375, 1280]) {
  test(`no axe violations at ${width}px`, async ({ page }) => {
    await open(page, width);
    const results = await new AxeBuilder({ page }).analyze();
    expect(results.violations).toEqual([]);
  });
}
