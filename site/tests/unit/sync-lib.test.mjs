import { readdirSync, readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import {
  UnknownLinkError,
  convertAlerts,
  dropAnchorToc,
  extractTitle,
  firstParagraph,
  rewriteLinks,
  toStarlight,
} from '../../scripts/sync-lib.mjs';
import { manifest } from '../../scripts/docs-manifest.mjs';

const repoRoot = new URL('../../../', import.meta.url);
const slugs = new Map(manifest.map((e) => [e.src, e.slug]));
const ctx = { slugs, repo: 'metharda/dcvm', branch: 'main', base: '/dcvm' };

describe('extractTitle', () => {
  it('takes the first H1 and removes it', () => {
    const r = extractTitle('# Users and agents without root\n\nSince…');
    expect(r.title).toBe('Users and agents without root');
    expect(r.body.startsWith('\nSince')).toBe(true);
  });
  it('strips inline code backticks', () => {
    expect(extractTitle('# What `dcvm create` does\n').title).toBe('What dcvm create does');
  });
});

describe('firstParagraph', () => {
  it('cuts non-goals at a word boundary within 160 chars', () => {
    const p = firstParagraph(readFileSync(new URL('docs/non-goals.md', repoRoot), 'utf8'));
    expect(p.startsWith('dcvm runs throwaway and long-lived Linux VMs')).toBe(true);
    expect(p.length).toBeLessThanOrEqual(160);
    expect(p.endsWith('…')).toBe(true);
  });
  it('skips lists, tables, code and quotes and strips Markdown', () => {
    const md = '# T\n\n- a\n\n| a |\n\n```\nx\n```\n\n> q\n\nSee [the **guide**](x.md) and `code`.\n';
    expect(firstParagraph(md)).toBe('See the guide and code.');
  });
});

describe('dropAnchorToc', () => {
  it('removes an all-anchor list', () => {
    expect(dropAnchorToc('a\n\n- [Roles](#roles)\n- [Adding users](#adding-users)\n\nb\n')).toBe('a\n\n\nb\n');
  });
  it('keeps mixed lists', () => {
    const md = '- [Usage](usage.md)\n- [Roles](#roles)\n';
    expect(dropAnchorToc(md)).toBe(md);
  });
});

describe('convertAlerts', () => {
  it('converts a warning', () => {
    expect(convertAlerts('> [!WARNING]\n> `dcvm delete` does not ask\n')).toBe(
      ':::caution\n`dcvm delete` does not ask\n:::\n',
    );
  });
  it.each([
    ['NOTE', 'note'],
    ['TIP', 'tip'],
    ['IMPORTANT', 'note'],
    ['CAUTION', 'danger'],
  ])('maps %s to %s', (from, to) => {
    expect(convertAlerts(`> [!${from}]\n> x\n\nafter\n`)).toBe(`:::${to}\nx\n:::\n\nafter\n`);
  });
  it('leaves fenced code alone', () => {
    const md = '```\n> [!NOTE]\n> x\n```\n';
    expect(convertAlerts(md)).toBe(md);
  });
});

describe('rewriteLinks', () => {
  it('maps a synced page with anchor', () => {
    expect(rewriteLinks('[x](usage.md#creating-a-vm)', 'docs/networking.md', ctx)).toBe(
      '[x](/dcvm/docs/usage/#creating-a-vm)',
    );
  });
  it('sends files outside the synced set to GitHub', () => {
    expect(rewriteLinks('[c](../CHANGELOG.md)', 'docs/usage.md', ctx)).toBe(
      '[c](https://github.com/metharda/dcvm/blob/main/CHANGELOG.md)',
    );
  });
  it('resolves links from docs/examples/ upward', () => {
    expect(rewriteLinks('[u](../usage.md)', 'docs/examples/basic-vm-creation.md', ctx)).toBe(
      '[u](/dcvm/docs/usage/)',
    );
  });
  it('resolves links from docs/ into examples/', () => {
    expect(rewriteLinks('[e](examples/basic-vm-creation.md)', 'docs/usage.md', ctx)).toBe(
      '[e](/dcvm/docs/examples/basic-vm-creation/)',
    );
  });
  it('resolves links from lib/agents.md', () => {
    expect(rewriteLinks('[u](../docs/users.md)', 'lib/agents.md', ctx)).toBe('[u](/dcvm/docs/users/)');
  });
  it('keeps anchors on headings that contain code', () => {
    expect(rewriteLinks('[a](architecture.md#what-dcvm-create-does)', 'docs/usage.md', ctx)).toBe(
      '[a](/dcvm/docs/architecture/#what-dcvm-create-does)',
    );
  });
  it('maps demo gifs to the site copies', () => {
    expect(rewriteLinks('![g](demo/hero.gif)', 'docs/x.md', ctx)).toBe('![g](/dcvm/demo/hero.gif)');
  });
  it('sends an existing directory to its GitHub tree', () => {
    expect(rewriteLinks('[d](examples/)', 'docs/usage.md', ctx)).toBe(
      '[d](https://github.com/metharda/dcvm/tree/main/docs/examples)',
    );
  });
  it('leaves absolute URLs and bare anchors alone', () => {
    const md = '[a](https://example.com/x.md) [b](#top) [c](mailto:a@b.c)';
    expect(rewriteLinks(md, 'docs/usage.md', ctx)).toBe(md);
  });
  it('leaves fenced code and inline code alone', () => {
    const md = '```md\n[x](nope.md)\n```\n\n`[y](nope.md)`\n';
    expect(rewriteLinks(md, 'docs/usage.md', ctx)).toBe(md);
  });
  it('throws UnknownLinkError for a missing path', () => {
    const run = () => rewriteLinks('[n](nope.md)', 'docs/usage.md', ctx);
    expect(run).toThrow(UnknownLinkError);
    expect(run).toThrow(/docs\/usage\.md.*nope\.md/s);
  });
});

describe('toStarlight', () => {
  it('composes frontmatter and body', () => {
    const md = readFileSync(new URL('../fixtures/docs/sample.md', import.meta.url), 'utf8');
    const out = toStarlight(md, 'docs/usage.md', {
      ...ctx,
      manifest: [{ src: 'docs/usage.md', slug: 'usage', group: 'Start', order: 2, label: 'Usage' }],
      root: new URL('../fixtures/', import.meta.url),
    });
    expect(out).toContain('title: "The sample page"');
    expect(out).toContain('description: "A short intro with a link and code."');
    expect(out).toContain('editUrl: "https://github.com/metharda/dcvm/edit/main/docs/usage.md"');
    expect(out).toContain('order: 2');
    expect(out).toContain(':::tip\nTry it.\n:::');
    expect(out).not.toContain('- [Part](#part)');
  });
  it('uses manifest description, seoTitle and emits JSON-LD in head', () => {
    const md = readFileSync(new URL('../fixtures/docs/sample.md', import.meta.url), 'utf8');
    const out = toStarlight(md, 'docs/usage.md', {
      ...ctx,
      site: 'https://metharda.github.io',
      manifest: [
        {
          src: 'docs/usage.md',
          slug: 'usage',
          group: 'Start',
          order: 2,
          label: 'Usage',
          seoTitle: 'Custom Usage Title | dcvm',
          description: 'Custom concise description for the usage reference page.',
        },
      ],
      root: new URL('../fixtures/', import.meta.url),
    });
    expect(out).toContain('description: "Custom concise description for the usage reference page."');
    expect(out).toContain('  - tag: title\n    content: "Custom Usage Title | dcvm"');
    const m = out.match(/type: application\/ld\+json\n    content: ("(?:\\.|[^"])*")/);
    expect(m).not.toBeNull();
    const ld = JSON.parse(JSON.parse(m[1]));
    expect(ld['@graph']).toEqual(
      expect.arrayContaining([
        expect.objectContaining({
          '@type': 'TechArticle',
          headline: 'The sample page',
          url: 'https://metharda.github.io/dcvm/docs/usage/',
        }),
        expect.objectContaining({ '@type': 'BreadcrumbList' }),
      ]),
    );
  });
});

describe('manifest', () => {
  it('lists every docs page and example', () => {
    const srcs = new Set(manifest.map((e) => e.src));
    for (const dir of ['docs', 'docs/examples']) {
      for (const f of readdirSync(new URL(`${dir}/`, repoRoot)).filter((n) => n.endsWith('.md'))) {
        expect(srcs.has(`${dir}/${f}`), `${dir}/${f}`).toBe(true);
      }
    }
    expect(srcs.has('lib/agents.md')).toBe(true);
  });

  it('gives every page a non-truncated description and concise seoTitle', () => {
    for (const e of manifest) {
      expect(e.description, e.src).toBeTruthy();
      expect(e.description.length, e.src).toBeGreaterThanOrEqual(110);
      expect(e.description.length, e.src).toBeLessThanOrEqual(160);
      expect(e.description.endsWith('…'), e.src).toBe(false);
      expect(e.seoTitle, e.src).toBeTruthy();
      expect(e.seoTitle.length, e.src).toBeLessThanOrEqual(65);
    }
  });
});
