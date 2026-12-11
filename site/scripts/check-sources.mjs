import { readFileSync } from 'node:fs';

const file = process.argv[2] ?? new URL('../src/data/comparisons.json', import.meta.url);
const TRIES = 3;
const TIMEOUT_MS = 10_000;

export function sources(data) {
  const found = [];
  const visit = (node, where) => {
    if (Array.isArray(node)) return node.forEach((n, i) => visit(n, `${where}[${i}]`));
    if (!node || typeof node !== 'object') return;
    if (typeof node.url === 'string' && node.url.startsWith('https://')) found.push({ where, url: node.url, quote: node.quote });
    for (const [key, value] of Object.entries(node)) visit(value, where ? `${where}.${key}` : key);
  };
  visit(data, '');
  return found;
}

export function normalize(text, html = false) {
  const plain = html ? text.replace(/<(script|style)[^>]*>[\s\S]*?<\/\1>/gi, '').replace(/<[^>]+>/g, '') : text;
  return plain
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&#0?39;|&apos;/g, "'")
    .replace(/&#x27;/gi, "'")
    .replace(/&nbsp;/g, ' ')
    .replace(/&amp;/g, '&')
    .replace(/[‘’]/g, "'")
    .replace(/[“”]/g, '"')
    .replace(/[`*]/g, '')
    .replace(/\s+/g, '')
    .toLowerCase();
}

function rawOf(url) {
  const m = url.match(/^https:\/\/github\.com\/([^/]+)\/([^/]+)\/blob\/(.+)$/);
  return m ? `https://raw.githubusercontent.com/${m[1]}/${m[2]}/${m[3]}` : url;
}

async function get(url) {
  let last;
  for (let i = 0; i < TRIES; i++) {
    try {
      const res = await fetch(url, {
        redirect: 'follow',
        signal: AbortSignal.timeout(TIMEOUT_MS),
        headers: { 'user-agent': 'Mozilla/5.0 (compatible; dcvm-site-source-check)' },
      });
      if (res.ok) return { ok: true, html: /html/.test(res.headers.get('content-type') ?? ''), text: await res.text() };
      last = `HTTP ${res.status}`;
      if (res.status === 404 || res.status === 410) break;
    } catch (err) {
      last = err.name === 'TimeoutError' ? `no answer in ${TIMEOUT_MS / 1000} s` : err.message;
    }
  }
  return { ok: false, error: last };
}

async function main() {
  const list = sources(JSON.parse(readFileSync(file, 'utf8')));
  const pages = new Map();
  const fetchOnce = (url) => {
    if (!pages.has(url)) pages.set(url, get(url));
    return pages.get(url);
  };
  const problems = [];
  for (const { where, url, quote } of list) {
    const page = url.split('#')[0];
    const res = await fetchOnce(page);
    if (!res.ok) {
      problems.push(`${where}: ${url} is dead (${res.error})`);
      continue;
    }
    if (!quote) continue;
    const text = rawOf(page) === page ? res : await fetchOnce(rawOf(page));
    if (!text.ok || !normalize(text.text, text.html).includes(normalize(quote))) problems.push(`${where}: quote not found on ${url}: "${quote}"`);
  }
  console.log(`checked ${list.length} sources on ${new Set(list.map((s) => s.url.split('#')[0])).size} pages`);
  if (problems.length) {
    console.error(problems.join('\n'));
    process.exit(1);
  }
}

if (import.meta.url === `file://${process.argv[1]}`) await main();
