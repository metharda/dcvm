import { existsSync, statSync } from 'node:fs';
import { posix } from 'node:path';

const defaultRoot = new URL('../../', import.meta.url);
const FENCE = /^\s*(```|~~~)/;
const ALERTS = { NOTE: 'note', TIP: 'tip', IMPORTANT: 'note', WARNING: 'caution', CAUTION: 'danger' };

export class UnknownLinkError extends Error {
  constructor(src, link) {
    super(`${src}: link target does not exist: ${link}`);
    this.name = 'UnknownLinkError';
  }
}

function mapOutsideFences(md, fn) {
  let fence = null;
  return md
    .split('\n')
    .map((line) => {
      const m = line.match(FENCE);
      if (m) {
        if (!fence) fence = m[1];
        else if (m[1] === fence) fence = null;
        return line;
      }
      return fence ? line : fn(line);
    })
    .join('\n');
}

export function extractTitle(md) {
  const lines = md.split('\n');
  let fence = null;
  for (let i = 0; i < lines.length; i++) {
    const m = lines[i].match(FENCE);
    if (m) {
      if (!fence) fence = m[1];
      else if (m[1] === fence) fence = null;
      continue;
    }
    if (!fence && lines[i].startsWith('# ')) {
      const title = lines[i].slice(2).trim().replace(/`/g, '');
      lines.splice(i, 1);
      return { title, body: lines.join('\n') };
    }
  }
  return { title: '', body: md };
}

function stripInline(s) {
  return s
    .replace(/!\[[^\]]*\]\([^)]*\)/g, '')
    .replace(/\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/`([^`]*)`/g, '$1')
    .replace(/(\*\*|__)(.+?)\1/g, '$2')
    .replace(/(\*|_)(.+?)\1/g, '$2')
    .replace(/\s+/g, ' ')
    .trim();
}

export function firstParagraph(md, max = 160) {
  let fence = null;
  let para = [];
  const paragraphs = [];
  const flush = () => {
    if (para.length) paragraphs.push(para);
    para = [];
  };
  for (const line of md.split('\n')) {
    const m = line.match(FENCE);
    if (m) {
      flush();
      if (!fence) fence = m[1];
      else if (m[1] === fence) fence = null;
      continue;
    }
    if (fence) continue;
    if (line.trim() === '') flush();
    else para.push(line);
  }
  flush();
  const prose = paragraphs.find((p) => !/^(#|[-*+] |\d+[.)] |\||>|:::|    |\t|<)/.test(p[0]));
  if (!prose) return '';
  const text = stripInline(prose.join(' '));
  if (text.length <= max) return text;
  const cut = text.slice(0, max - 1);
  const at = cut.lastIndexOf(' ');
  return `${(at > 0 ? cut.slice(0, at) : cut).replace(/[\s,;:.-]+$/, '')}…`;
}

export function dropAnchorToc(md) {
  const lines = md.split('\n');
  const item = /^\s*[-*+] \S/;
  const anchorOnly = /^\s*[-*+] \[[^\]]+\]\(#[^)]*\)\s*$/;
  let fence = null;
  for (let i = 0; i < lines.length; i++) {
    const m = lines[i].match(FENCE);
    if (m) {
      if (!fence) fence = m[1];
      else if (m[1] === fence) fence = null;
      continue;
    }
    if (fence || !item.test(lines[i])) continue;
    let j = i;
    while (j < lines.length && item.test(lines[j])) j++;
    if (lines.slice(i, j).every((l) => anchorOnly.test(l))) {
      lines.splice(i, j - i);
      return lines.join('\n');
    }
    i = j - 1;
  }
  return md;
}

export function convertAlerts(md) {
  const lines = md.split('\n');
  const out = [];
  let fence = null;
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    const f = line.match(FENCE);
    if (f) {
      if (!fence) fence = f[1];
      else if (f[1] === fence) fence = null;
    }
    const a = !fence && line.match(/^>\s*\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*$/);
    if (!a) {
      out.push(line);
      continue;
    }
    out.push(`:::${ALERTS[a[1]]}`);
    while (i + 1 < lines.length && lines[i + 1].startsWith('>')) {
      out.push(lines[++i].replace(/^> ?/, ''));
    }
    out.push(':::');
  }
  return out.join('\n');
}

function rewriteTarget(target, srcRel, ctx) {
  if (/^([a-z][a-z0-9+.-]*:|\/\/|#|\/)/i.test(target)) return target;
  const hash = target.indexOf('#');
  const pathPart = hash === -1 ? target : target.slice(0, hash);
  const anchor = hash === -1 ? '' : target.slice(hash);
  const rel = posix.normalize(posix.join(posix.dirname(srcRel), pathPart));
  const slug = ctx.slugs.get(rel);
  if (slug) return `${ctx.base}/docs/${slug}/${anchor}`;
  const demo = rel.match(/^docs\/demo\/([^/]+\.gif)$/);
  if (demo) return `${ctx.base}/demo/${demo[1]}${anchor}`;
  const abs = new URL(rel, ctx.root ?? defaultRoot);
  const gh = `https://github.com/${ctx.repo}`;
  if (!rel.startsWith('..') && existsSync(abs)) {
    const kind = statSync(abs).isDirectory() ? 'tree' : 'blob';
    return `${gh}/${kind}/${ctx.branch}/${rel.replace(/\/$/, '')}${anchor}`;
  }
  throw new UnknownLinkError(srcRel, target);
}

export function rewriteLinks(md, srcRel, ctx) {
  return mapOutsideFences(md, (line) =>
    line
      .split(/(`[^`]*`)/)
      .map((seg) =>
        seg.startsWith('`')
          ? seg
          : seg.replace(/(\]\()([^)\s]+)((?:\s+"[^"]*")?\))/g, (_, open, target, close) => open + rewriteTarget(target, srcRel, ctx) + close),
      )
      .join(''),
  );
}

export function toStarlight(md, srcRel, ctx) {
  const { title, body } = extractTitle(md);
  const entry = ctx.manifest?.find((e) => e.src === srcRel);
  const description = entry?.description || firstParagraph(body);
  const sidebar = [`  order: ${entry?.order ?? 0}`];
  if (entry?.label) sidebar.push(`  label: ${JSON.stringify(entry.label)}`);
  const head = [];
  if (entry?.seoTitle) {
    head.push('  - tag: title', `    content: ${JSON.stringify(entry.seoTitle)}`);
  }
  const slug = entry?.slug ?? ctx.slugs?.get(srcRel);
  if (slug) {
    const siteOrigin = (ctx.site ?? 'https://metharda.github.io').replace(/\/$/, '');
    const homeUrl = `${siteOrigin}${ctx.base}/`;
    const pageUrl = `${siteOrigin}${ctx.base}/docs/${slug}/`;
    const structuredData = {
      '@context': 'https://schema.org',
      '@graph': [
        {
          '@type': 'TechArticle',
          headline: title,
          description,
          url: pageUrl,
          isPartOf: { '@type': 'WebSite', name: 'dcvm', url: homeUrl },
          about: { '@type': 'SoftwareApplication', name: 'dcvm', url: homeUrl },
        },
        {
          '@type': 'BreadcrumbList',
          itemListElement: [
            { '@type': 'ListItem', position: 1, name: 'dcvm', item: homeUrl },
            { '@type': 'ListItem', position: 2, name: 'Docs', item: `${siteOrigin}${ctx.base}/docs/installation/` },
            { '@type': 'ListItem', position: 3, name: entry?.label || title, item: pageUrl },
          ],
        },
      ],
    };
    const jsonLd = JSON.stringify(structuredData).replace(/</g, '\\u003c');
    head.push(
      '  - tag: script',
      '    attrs:',
      '      type: application/ld+json',
      `    content: ${JSON.stringify(jsonLd)}`,
    );
  }
  const front = [
    '---',
    `title: ${JSON.stringify(title)}`,
    `description: ${JSON.stringify(description)}`,
    `editUrl: ${JSON.stringify(`https://github.com/${ctx.repo}/edit/${ctx.branch}/${srcRel}`)}`,
    'sidebar:',
    ...sidebar,
    ...(head.length ? ['head:', ...head] : []),
    '---',
    '',
  ].join('\n');
  const text = rewriteLinks(convertAlerts(dropAnchorToc(body)), srcRel, ctx);
  return front + text.replace(/^\n+/, '');
}
