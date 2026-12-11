import { defineConfig } from '@playwright/test';

export default defineConfig({
  testDir: 'tests/e2e',
  use: { baseURL: 'http://localhost:4321/dcvm/' },
  webServer: {
    command: 'npm run build && npm run preview',
    url: 'http://localhost:4321/dcvm/',
    reuseExistingServer: !process.env.CI,
    timeout: 300_000,
  },
});
