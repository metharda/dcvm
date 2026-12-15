import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';
import starlightLinksValidator from 'starlight-links-validator';
import starlightLlmsTxt from 'starlight-llms-txt';
import mermaid from 'astro-mermaid';
import { manifest, external } from './scripts/docs-manifest.mjs';
import siteData from './src/data/site.json' with { type: 'json' };

const fixtures = process.env.DCVM_SITE_FIXTURES === '1' && {
  name: 'dcvm-test-fixtures',
  hooks: {
    'astro:config:setup': ({ injectRoute }) => {
      injectRoute({ pattern: '/test-fixtures/recordings', entrypoint: './tests/fixtures/recordings-page.astro' });
      injectRoute({ pattern: '/test-fixtures/figures', entrypoint: './tests/fixtures/figures-page.astro' });
      injectRoute({ pattern: '/test-fixtures/charts', entrypoint: './tests/fixtures/charts-page.astro' });
      injectRoute({ pattern: '/test-fixtures/compare/[...variant]', entrypoint: './tests/fixtures/compare-page.astro' });
    },
  },
};

const toItem = (e) => ({ label: e.label, slug: `docs/${e.slug}` });
const inGroup = (g) => manifest.filter((e) => e.group === g && !e.subgroup);
const subgroup = (g) => manifest.filter((e) => e.group === g && e.subgroup);

const sidebar = ['Start', 'Guides', 'Reference', 'Project'].map((group) => {
  const items = inGroup(group).map(toItem);
  if (group === 'Start') {
    items.push({ label: 'Examples', items: subgroup('Start').map(toItem) });
  }
  if (group === 'Project') {
    items.push(...external.filter((e) => e.group === group).map(({ label, link }) => ({ label, link })));
  }
  return { label: group, items };
});

const site = 'https://metharda.github.io';
const base = '/dcvm';
const ogImage = `${site}${base}/og.png`;

export default defineConfig({
  outDir: fixtures ? './dist-fixtures' : './dist',
  site,
  base,
  trailingSlash: 'always',
  prefetch: false,
  redirects: { '/docs': '/dcvm/docs/installation/' },
  integrations: [
    mermaid({
      theme: 'dark',
      autoTheme: false,
      enableLog: false,
      mermaidConfig: {
        themeVariables: {
          background: '#181825',
          primaryColor: '#1E1E2E',
          primaryTextColor: '#CDD6F4',
          primaryBorderColor: '#0E7490',
          lineColor: '#A6ADC8',
          secondaryColor: '#1E1E2E',
          tertiaryColor: '#181825',
          fontFamily: "'Atkinson Hyperlegible Next Variable', system-ui, sans-serif",
        },
      },
    }),
    starlight({
      title: 'dcvm',
      description: siteData.description,
      head: [
        { tag: 'meta', attrs: { name: 'theme-color', content: '#181825' } },
        { tag: 'link', attrs: { rel: 'icon', type: 'image/png', sizes: '96x96', href: `${base}/favicon-96x96.png` } },
        { tag: 'link', attrs: { rel: 'icon', sizes: '48x48', href: `${base}/favicon.ico` } },
        { tag: 'link', attrs: { rel: 'apple-touch-icon', sizes: '180x180', href: `${base}/apple-touch-icon.png` } },
        {
          tag: 'meta',
          attrs: {
            name: 'google-site-verification',
            content: 'YNyJlem7pDFFlJCWKBxj1EH0hc4kOo_aoACmVGy5fUg',
          },
        },
        { tag: 'meta', attrs: { property: 'og:image', content: ogImage } },
        { tag: 'meta', attrs: { name: 'twitter:image', content: ogImage } },
      ],
      social: [{ icon: 'github', label: 'GitHub', href: 'https://github.com/metharda/dcvm' }],
      customCss: ['./src/styles/fonts.css', './src/styles/tokens.css', './src/styles/starlight.css'],
      expressiveCode: { themes: ['catppuccin-mocha'] },
      components: {
        SiteTitle: './src/components/starlight/SiteTitle.astro',
        ThemeSelect: './src/components/starlight/ThemeSelect.astro',
        ThemeProvider: './src/components/starlight/ThemeProvider.astro',
        TwoColumnContent: './src/components/starlight/TwoColumnContent.astro',
      },
      sidebar,
      plugins: [starlightLinksValidator(), starlightLlmsTxt()],
    }),
    fixtures,
  ],
});
