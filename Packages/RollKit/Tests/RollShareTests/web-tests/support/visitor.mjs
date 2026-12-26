// The test object of the browser tests: a visitor with a share link. Every test also checks that the page talks to its
// own storage only, that nothing secret is in a request, and that the page's own policy blocked nothing.

import { test as base, expect } from '@playwright/test'
import { readShares } from './shares.mjs'
import { startStore } from './store.mjs'

export { expect }

export const test = base.extend({
  store: [async ({}, use) => {
    const { server, address } = await startStore()
    await use({ address, shares: readShares() })
    server.close()
    server.closeAllConnections()
  }, { scope: 'worker' }],

  visitor: async ({ page, store }, use) => {
    const visitor = new Visitor(page, store)
    await page.addInitScript(watchThePage)
    await use(visitor)
    await visitor.checkRequests()
    if (!page.isClosed()) expect(await page.evaluate(() => globalThis.watched?.violations ?? [])).toEqual([])
    expect(visitor.errors).toEqual([])
  },
})

/** Runs in the page before its own scripts: keeps the blobs whose addresses are alive, and hears the policy. */
function watchThePage() {
  const watched = globalThis.watched = { alive: new Map(), violations: [] }
  const { createObjectURL, revokeObjectURL } = URL
  URL.createObjectURL = (blob) => {
    const url = createObjectURL.call(URL, blob)
    watched.alive.set(url, blob)
    return url
  }
  URL.revokeObjectURL = (url) => {
    watched.alive.delete(url)
    revokeObjectURL.call(URL, url)
  }
  addEventListener('securitypolicyviolation', (event) => {
    // Firefox tries this by itself before the page has its icon. The policy stops it, and nothing leaves the browser.
    if (event.blockedURI.endsWith('/favicon.ico')) return
    watched.violations.push(`${event.effectiveDirective} ${event.blockedURI}`)
  })
}

class Visitor {
  requests = []
  errors = []
  /** The largest number of files of the share that were on their way at one time. */
  mostAtOnce = 0

  constructor(page, store) {
    this.page = page
    this.store = store
    this.title = page.locator('#title')
    this.tiles = page.locator('.tile')
    this.viewer = page.getByRole('dialog')
    this.shown = page.locator('.slide:not([inert]) .picture')
    let open = 0
    const isFile = (request) => request.url().includes('/files/')
    page.on('request', (request) => {
      this.requests.push(request)
      if (isFile(request)) this.mostAtOnce = Math.max(this.mostAtOnce, ++open)
    })
    for (const end of ['requestfinished', 'requestfailed']) page.on(end, (request) => { if (isFile(request)) open-- })
    page.on('pageerror', (error) => this.errors.push(String(error)))
  }

  share(name) { return this.store.shares[name] }

  link(name, { fragment = this.share(name).fragment, query = '' } = {}) {
    return `${this.store.address}${this.share(name).path}${query}#${fragment}`
  }

  async open(name, options) {
    this.name = name
    await this.page.goto(this.link(name, options))
  }

  /** Opens a share and waits for the pictures in the window. */
  async openAlbum(name = 'album', options) {
    await this.open(name, options)
    await this.waitForPictures()
  }

  waitForPictures() {
    return expect.poll(() => this.page.evaluate(() => {
      const tiles = [...document.querySelectorAll('.tile')].filter((tile) => {
        const { top, bottom } = tile.getBoundingClientRect()
        return bottom > 0 && top < innerHeight
      })
      return tiles.length > 0 && tiles.every((tile) => tile.querySelector('img.ready')?.naturalWidth > 0)
    })).toBe(true)
  }

  async openPhoto(index) {
    await this.tiles.nth(index).click()
    await expect(this.viewer).toBeVisible()
    await this.isAt(index)
  }

  async isAt(index) {
    await expect(this.page.locator('#place')).toHaveText(`${index + 1} of ${this.share(this.name).items.length}`)
    await expect.poll(() => this.shown.locator('img').evaluate((image) => image.naturalWidth)).toBeGreaterThan(0)
  }

  /** A finger that moves by `x` and `y` over the photo. */
  swipe(x, y = 0, pointerType = 'touch') {
    return this.page.evaluate(async ([x, y, pointerType]) => {
      const stage = document.getElementById('stage')
      const { width, height } = stage.getBoundingClientRect()
      const send = (type, part) => stage.dispatchEvent(new PointerEvent(type, {
        bubbles: true, cancelable: true, pointerId: 7, isPrimary: true, pointerType,
        clientX: width / 2 + x * part, clientY: height / 2 + y * part,
      }))
      send('pointerdown', 0)
      for (let part = 0.1; part <= 1; part += 0.1) {
        send('pointermove', part)
        await new Promise(requestAnimationFrame)
      }
      send('pointerup', 1)
    }, [x, y, pointerType])
  }

  /** The SHA-256 of the picture that is shown in `place`, to compare it with the file of an item. */
  hash(place) {
    return place.locator('img').evaluate(async (image) => {
      const digest = await crypto.subtle.digest('SHA-256', await watched.alive.get(image.src).arrayBuffer())
      return [...new Uint8Array(digest)].map((byte) => byte.toString(16).padStart(2, '0')).join('')
    })
  }

  /** What `hash` must be for the photo at `index`. */
  expectedHash(index) {
    const { items, plain } = this.share(this.name)
    return plain[items[index].preview]
  }

  async checkRequests() {
    const { origin } = new URL(this.store.address)
    const secrets = Object.values(this.store.shares).flatMap(({ fragment, password }) => [fragment, password]).filter(Boolean)
    for (const request of this.requests) {
      const url = request.url()
      if (url.startsWith('blob:')) continue
      expect(new URL(url).origin, 'the page talks to its own storage only').toBe(origin)
      expect(request.method()).toBe('GET')
      // All headers, also those that the browser adds at the end.
      const headers = await request.allHeaders()
      expect(headers.referer ?? '').toBe('')
      const sent = decodeURIComponent(url.split('#')[0]) + JSON.stringify(headers)
      for (const secret of secrets) expect(sent.includes(secret), 'no key in a request').toBe(false)
    }
  }
}
