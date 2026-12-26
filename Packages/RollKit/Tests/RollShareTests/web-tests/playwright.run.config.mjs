import { defineConfig } from '@playwright/test'

// One link of the complete run (scripts/e2e.sh). The run starts this itself, twice: while the link is open, and after its end.
export default defineConfig({
  testDir: 'run',
  outputDir: 'test-results/run',
  workers: 1,
  timeout: 60_000,
  expect: { timeout: 15_000 },
  reporter: [['list']],
  use: { browserName: 'chromium', viewport: { width: 1440, height: 900 } },
})
