// The doors of a share: the link, the password, and everything that can be wrong. Each gets one plain sentence.

import { expect, test } from '../support/visitor.mjs'

const NOT_COMPLETE = 'Part of this link is missing, so copy all of it or ask for it again.'
const NOT_THIS_KEY = 'This link does not open the album, so ask for a new one.'

const changeByte = (at) => async (route) => {
  const body = await (await route.fetch()).body()
  body[at < 0 ? body.length + at : at] ^= 1
  await route.fulfill({ body })
}

// The password

test('a wrong password, then the right one', async ({ page, visitor }) => {
  await visitor.open('password')
  await expect(visitor.title).toHaveText('This album has a password')
  // Nothing about the album before the password.
  await expect(page).toHaveTitle('Shared photos')
  await expect(visitor.tiles).toHaveCount(0)
  const typed = page.getByLabel('Password', { exact: true })
  await expect(typed).toBeFocused()
  const before = visitor.requests.length

  await typed.fill('caf\u00e9-tobi-lisa')
  await page.getByRole('button', { name: 'Open' }).click()
  await expect(page.getByRole('alert').first()).toHaveText('That password is not right.')
  await expect(typed).toBeFocused()
  await expect(visitor.tiles).toHaveCount(0)
  expect(visitor.requests, 'a try of a password asks nobody').toHaveLength(before)

  // Swift got the password with a separate accent, and a message brings a space along.
  await typed.fill('caf\u00e9-tobi-lise ')
  await expect(page.getByRole('alert').first()).toBeEmpty()
  await page.keyboard.press('Enter')
  await expect(page.getByRole('alert').first()).toHaveText('That password is not right.')
  await typed.fill('Caf\u00e9-tobi-lise ')
  await page.keyboard.press('Enter')
  await expect(visitor.title).toHaveText('Only for the family')
  await expect(typed).toBeHidden()
  await visitor.waitForPictures()
  await expect(visitor.tiles).toHaveCount(5)
})

test('the password can be shown', async ({ page, visitor }) => {
  await visitor.open('password')
  const typed = page.getByLabel('Password', { exact: true })
  const show = page.getByRole('button', { name: 'Show the password' })
  await expect(typed).toHaveAttribute('type', 'password')
  await show.click()
  await expect(typed).toHaveAttribute('type', 'text')
  await expect(show).toHaveAttribute('aria-pressed', 'true')
  await show.click()
  await expect(typed).toHaveAttribute('type', 'password')
})

// The link

test('a link that is cut', async ({ page, visitor }) => {
  const { fragment } = visitor.share('album')
  for (const cut of ['', fragment.slice(0, 30), fragment.slice(0, 42)]) {
    await page.goto('about:blank')
    await visitor.open('album', { fragment: cut })
    await expect(visitor.title).toHaveText(NOT_COMPLETE)
  }
  expect(visitor.requests.some((request) => /list$|share\.json$/.test(request.url())), 'nothing to ask for').toBe(false)
})

test('a link that a chat app changed still opens', async ({ page, visitor }) => {
  const { fragment } = visitor.share('album')
  const escaped = [...fragment].map((letter) => '%' + letter.charCodeAt(0).toString(16)).join('')
  for (const changed of [fragment + '.', fragment + ')', fragment + '%5D', escaped]) {
    await page.goto('about:blank')
    await visitor.open('album', { fragment: changed, query: '?utm_source=chat' })
    await expect(visitor.title).toHaveText('Winter in Bucharest')
  }
})

test('the key of another link', async ({ page, visitor }) => {
  await visitor.open('album', { fragment: visitor.share('many').fragment })
  await expect(visitor.title).toHaveText(NOT_THIS_KEY)
  await expect(page.locator('#again')).toBeHidden()
  // The right link pasted over it opens, although only the part after the "#" is new.
  await visitor.open('album')
  await expect(visitor.title).toHaveText('Winter in Bucharest')
  await visitor.waitForPictures()
})

test('the key stays in the address, so a reload works', async ({ page, visitor }) => {
  await visitor.openAlbum()
  expect(page.url()).toBe(visitor.link('album'))
  await page.reload()
  await visitor.waitForPictures()
})

// The storage

for (const status of [403, 404]) {
  test(`a stopped link (${status})`, async ({ page, visitor }) => {
    await page.route('**/share.json', (route) => route.fulfill({ status }))
    await page.route('**/list', (route) => route.fulfill({ status }))
    await visitor.open('album')
    await expect(visitor.title).toHaveText('This album is no longer shared.')
    await expect(page.locator('#again')).toBeHidden()
  })
}

test('a link that is stopped while the page is open', async ({ page, visitor }) => {
  await visitor.openAlbum('many')
  await visitor.openPhoto(0)
  await page.route('**/s/**', (route) => route.fulfill({ status: 403 }))
  await page.keyboard.press('End')
  await expect(visitor.title).toHaveText('This album is no longer shared.')
  await expect(visitor.viewer).toBeHidden()
  await expect(visitor.tiles).toHaveCount(0)
  await expect(page.locator('#count')).toBeEmpty()
  await expect(page).toHaveTitle('Shared photos')
  // Only the icon of the tab is left in memory.
  await expect.poll(() => page.evaluate(() => watched.alive.size)).toBe(1)
})

test('a missing list', async ({ page, visitor }) => {
  await page.route('**/list', (route) => route.fulfill({ status: 403 }))
  await visitor.open('album')
  await expect(visitor.title).toHaveText('Part of this album is missing, so ask for a new link.')
})

test('no connection, then it is back', async ({ page, visitor }) => {
  await page.route('**/list', (route) => route.abort())
  await visitor.open('album')
  await expect(visitor.title).toHaveText('The album did not load, so check your connection.')
  await page.unroute('**/list')
  await page.getByRole('button', { name: 'Try again' }).click()
  await expect(visitor.title).toHaveText('Winter in Bucharest')
  await expect(page.locator('#again')).toBeHidden()
  await visitor.waitForPictures()
})

test('a changed list and a changed share.json', async ({ page, visitor }) => {
  for (const at of [3, 40, -1]) {
    await page.route('**/list', changeByte(at))
    await visitor.open('album')
    await expect(visitor.title).toHaveText(NOT_THIS_KEY)
    await page.unroute('**/list')
    await page.goto('about:blank')
  }
  const { salt } = await (await page.request.get(visitor.link('album').replace(/index\.html.*/, 'share.json'))).json()
  for (const [json, sentence] of [
    [{ version: 1, salt, needsPassword: false, iterations: 1 }, NOT_THIS_KEY],
    ['<html>', NOT_THIS_KEY],
    [{ version: 2 }, 'This page is too old for the album, so reload it.'],
  ]) {
    await page.route('**/share.json', (route) => route.fulfill({ body: typeof json === 'string' ? json : JSON.stringify(json) }))
    await visitor.open('album')
    await expect(visitor.title).toHaveText(sentence)
    await page.unroute('**/share.json')
    await page.goto('about:blank')
  }
})

test('a storage that lies about the password gets nothing', async ({ page, visitor }) => {
  const lie = (needsPassword) => page.route('**/share.json', async (route) => {
    const response = await route.fetch()
    await route.fulfill({ json: { ...(await response.json()), needsPassword } })
  })
  // "No password" for an album that has one: nothing opens, and nothing about the album is on the page.
  await lie(false)
  await visitor.open('password')
  await expect(visitor.title).toHaveText(NOT_THIS_KEY)
  await expect(page).toHaveTitle('Shared photos')
  await expect(visitor.tiles).toHaveCount(0)
  expect(await page.locator('html').evaluate((html) => html.outerHTML)).not.toContain('family')
  expect(visitor.requests.some((request) => request.url().includes('/files/'))).toBe(false)
  await page.unroute('**/share.json')
  await page.goto('about:blank')

  // "A password" for an album without one: what is typed opens nothing and goes nowhere.
  await lie(true)
  await visitor.open('album')
  // The field comes when the page has all that it needs, so from here on it has nothing to ask.
  const field = page.getByLabel('Password', { exact: true })
  await expect(field).toBeVisible()
  const before = visitor.requests.length
  await field.fill('something private')
  await page.keyboard.press('Enter')
  await expect(page.getByRole('alert').first()).toHaveText('That password is not right.')
  await expect(visitor.tiles).toHaveCount(0)
  expect(visitor.requests).toHaveLength(before)
})

test('an album without photos', async ({ visitor }) => {
  await visitor.open('empty')
  await expect(visitor.title).toHaveText('There are no photos in this album.')
})

test('a browser or an address without WebCrypto', async ({ page, visitor }) => {
  await page.addInitScript(() => {
    Object.defineProperty(globalThis, 'isSecureContext', { value: false })
    Object.defineProperty(crypto, 'subtle', { value: undefined })
  })
  await visitor.open('album')
  await expect(visitor.title).toHaveText('This album opens only at an address that starts with https.')
})

// One file

test('a changed photo is never shown, not even in part', async ({ page, visitor }) => {
  const { items } = visitor.share('album')
  await page.route(`**/files/${items[0].preview}`, changeByte(-1))
  await visitor.open('album')
  await expect(visitor.tiles.nth(1).locator('img.ready')).toBeVisible()
  await expect(visitor.tiles.first()).toHaveClass(/broken/)
  await expect(visitor.tiles.first().locator('img')).toHaveCount(0)
  await visitor.tiles.first().click()
  await expect(visitor.shown).toHaveText('This photo is damaged, so it is not shown.')
  await expect(visitor.shown.locator('img')).toHaveCount(0)
  await page.keyboard.press('ArrowRight')
  await visitor.isAt(1)
})

test('a missing photo in an album that is still shared', async ({ page, visitor }) => {
  const { items } = visitor.share('album')
  await page.route(`**/files/${items[0].preview}`, (route) => route.fulfill({ status: 403 }))
  await visitor.open('album')
  await expect(visitor.tiles.first()).toHaveClass(/broken/)
  await visitor.tiles.first().click()
  await expect(visitor.shown).toHaveText('This photo is no longer here.')
  await expect(page).toHaveTitle('Winter in Bucharest')
})

test('photos come back by themselves after an outage', async ({ page, visitor }) => {
  await page.route('**/files/*', (route) => route.fulfill({ status: 503 }))
  await visitor.open('album')
  // Past the last try of the first round. The browser is online all the time, so it sends no event.
  await expect(visitor.tiles.first()).toHaveClass(/waiting/)
  await page.waitForTimeout(12_000)
  await expect(page.locator('.tile img')).toHaveCount(0)
  await page.unroute('**/files/*')
  await visitor.waitForPictures()
  await expect(page.locator('.tile.waiting')).toHaveCount(0)
})

test('an open photo says that it is tried again, and then it comes', async ({ page, visitor }) => {
  await page.route('**/files/*', (route) => route.abort())
  await visitor.open('album')
  await visitor.tiles.nth(1).click()
  await expect(visitor.shown).toHaveText('This photo did not load yet, so the page keeps trying.')
  await page.unroute('**/files/*')
  await visitor.isAt(1)
  await expect(visitor.shown).toHaveText('')
  expect(await visitor.hash(visitor.shown)).toBe(visitor.expectedHash(1))
})

test('a busy storage is asked again', async ({ page, visitor }) => {
  let refused = 0
  await page.route('**/files/*', (route) => (refused++ < 3 ? route.fulfill({ status: 503 }) : route.continue()))
  await visitor.openAlbum()
  expect(refused).toBeGreaterThan(3)
})

test('a RAW file that is cut or changed saves nothing', async ({ page, visitor }) => {
  await visitor.openAlbum()
  const { raw } = visitor.share('album').items[4]
  let downloads = 0
  page.on('download', () => { downloads++ })
  await visitor.tiles.nth(4).scrollIntoViewIfNeeded()
  await visitor.openPhoto(4)
  const chunk = 1024 * 1024 + 16
  for (const spoil of [
    // Whole chunks only: every byte that arrives is right, and the end is missing.
    (body) => body.subarray(0, 3 * chunk),
    (body) => Buffer.concat([body.subarray(chunk, 2 * chunk), body.subarray(0, chunk), body.subarray(2 * chunk)]),
  ]) {
    await page.route(`**/files/${raw}`, async (route) => {
      await route.fulfill({ body: spoil(await (await route.fetch()).body()) })
    })
    await page.locator('#raw').click()
    await expect(page.locator('#note')).toHaveText('P1055415.RW2 is damaged, so nothing was saved.')
    await expect(page.locator('#raw')).toHaveAttribute('aria-busy', 'false')
    await page.unroute(`**/files/${raw}`)
    await page.keyboard.press('ArrowRight')
    await expect(page.locator('#note')).toBeEmpty()
    await page.keyboard.press('ArrowLeft')
  }
  expect(downloads).toBe(0)
})

test('a page whose script does not arrive says so', async ({ page, visitor }) => {
  await page.route('**/viewer.js', (route) => route.abort())
  await visitor.open('album')
  await expect(page.locator('#late')).toHaveText('The page did not load completely, so reload it.')
  await expect(page.locator('#late')).toHaveCSS('animation-delay', '15s')
})
