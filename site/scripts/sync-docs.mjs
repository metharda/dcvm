import { mkdirSync } from 'node:fs';

mkdirSync(new URL('../src/content/docs/docs/', import.meta.url), { recursive: true });
