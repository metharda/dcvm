import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';

export default defineConfig({
  site: 'https://metharda.github.io',
  base: '/dcvm',
  trailingSlash: 'always',
  integrations: [starlight({ title: 'dcvm' })],
});
