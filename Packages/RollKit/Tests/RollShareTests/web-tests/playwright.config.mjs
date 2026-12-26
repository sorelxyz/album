import { defineConfig, devices } from '@playwright/test'

// The size and touch of an iPhone in every engine. Firefox has no mobile mode, so it gets the size only.
const { defaultBrowserType, isMobile, ...iPhone } = devices['iPhone 15']
const desktop = { viewport: { width: 1440, height: 900 } }

const project = (browserName, name, use) => ({ name: `${browserName} ${name}`, use: { ...use, browserName } })

export default defineConfig({
  testDir: 'browser',
  globalSetup: './support/shares.mjs',
  outputDir: 'test-results',
  // Four agents can share this Mac.
  workers: 3,
  timeout: 40_000,
  expect: { timeout: 10_000 },
  reporter: [['list']],
  projects: [
    project('chromium', 'desktop', desktop),
    project('webkit', 'desktop', desktop),
    project('firefox', 'desktop', desktop),
    project('chromium', 'iPhone', { ...iPhone, isMobile }),
    project('webkit', 'iPhone', { ...iPhone, isMobile }),
    project('firefox', 'iPhone', { ...iPhone, userAgent: undefined }),
  ],
})
