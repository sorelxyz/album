import { defineConfig, devices } from '@playwright/test'

// End to end: the engine of the app makes the links, and a browser opens them.
const desktop = { viewport: { width: 1440, height: 900 } }
const { defaultBrowserType, ...iPhone } = devices['iPhone 15']

export default defineConfig({
  testDir: 'engine',
  globalSetup: './support/engine-links.mjs',
  outputDir: 'test-results',
  workers: 2,
  timeout: 40_000,
  expect: { timeout: 10_000 },
  reporter: [['list']],
  projects: [
    { name: 'chromium desktop', use: { ...desktop, browserName: 'chromium' } },
    { name: 'webkit desktop', use: { ...desktop, browserName: 'webkit' } },
    { name: 'webkit iPhone', use: { ...iPhone, browserName: 'webkit' } },
  ],
})
