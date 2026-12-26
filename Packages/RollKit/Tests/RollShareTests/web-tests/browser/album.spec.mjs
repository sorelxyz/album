// The album in a real browser: the grid, one photo, the downloads.

import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { expect, test } from '../support/visitor.mjs'

const isPhone = (page) => page.viewportSize().width < 640
const sha256 = (path) => createHash('sha256').update(readFileSync(path)).digest('hex')

test('opens the album', async ({ page, visitor }) => {
  await visitor.openAlbum()
  await expect(page.getByRole('heading', { level: 1 })).toHaveText('Winter in Bucharest')
  await expect(page).toHaveTitle('Winter in Bucharest')
  await expect(page.locator('#count')).toHaveText('23 photos, 1 video')
  await expect(page.locator('#dates')).toHaveText(/December.*19.*26.*2026/)
  await expect(visitor.tiles).toHaveCount(24)
  await expect(page.locator('footer')).toHaveText('Album')

  // Every full row ends at the edge, with the same small gap, and no photo is out of shape or round.
  const grid = await page.locator('#grid').evaluate((grid) => ({
    width: grid.clientWidth,
    tiles: [...grid.children].map((cell) => ({
      left: cell.offsetLeft, top: cell.offsetTop, width: cell.offsetWidth, height: cell.offsetHeight,
      radius: getComputedStyle(cell.firstChild).borderRadius,
    })),
  }))
  const items = visitor.share('album').items
  const rows = Map.groupBy(grid.tiles, (tile) => tile.top)
  for (const row of [...rows.values()].slice(0, -1)) expect(row.at(-1).left + row.at(-1).width).toBe(grid.width)
  for (const row of rows.values()) {
    for (let i = 1; i < row.length; i++) expect(row[i].left - row[i - 1].left - row[i - 1].width).toBe(4)
  }
  grid.tiles.forEach((tile, index) => {
    expect(tile.radius).toBe('0px')
    expect(Math.abs(tile.width / tile.height / (items[index].width / items[index].height) - 1)).toBeLessThan(0.03)
  })
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true)
})

test('light and dark', async ({ page, visitor }) => {
  await visitor.openAlbum()
  for (const [colorScheme, background, ink] of [
    ['light', 'rgb(255, 255, 255)', 'rgb(22, 22, 22)'], ['dark', 'rgb(23, 23, 23)', 'rgb(243, 243, 243)'],
  ]) {
    await page.emulateMedia({ colorScheme })
    await expect(page.locator('html')).toHaveCSS('background-color', background)
    await expect(visitor.title).toHaveCSS('color', ink)
  }
})

test('pages through with the keyboard', async ({ page, visitor }) => {
  await visitor.openAlbum()
  // One stop for Tab in the grid, then the arrows, then Return.
  await visitor.tiles.first().focus()
  await page.keyboard.press('ArrowRight')
  await page.keyboard.press('ArrowRight')
  await page.keyboard.press('Enter')
  await visitor.isAt(2)
  await expect(page.locator('#previous')).toBeEnabled()
  await page.keyboard.press('ArrowRight')
  await visitor.isAt(3)
  await page.keyboard.press('ArrowLeft')
  await page.keyboard.press('ArrowLeft')
  await visitor.isAt(1)
  await page.keyboard.press('Home')
  await visitor.isAt(0)
  await page.keyboard.press('ArrowLeft')
  await visitor.isAt(0)
  await expect(page.locator('#previous')).toBeDisabled()
  await page.keyboard.press('End')
  await visitor.isAt(23)
  await expect(page.locator('#next')).toBeDisabled()
  await page.keyboard.press('Escape')
  await expect(visitor.viewer).toBeHidden()
  // The focus is on the photo that was open, and it is in sight.
  await expect(visitor.tiles.nth(23)).toBeFocused()
  await expect(visitor.tiles.nth(23)).toBeInViewport()
})

test('a held arrow key ends on the photo that it says', async ({ page, visitor }) => {
  await visitor.openAlbum('many')
  await visitor.openPhoto(0)
  const steps = 60
  for (let i = 0; i < steps; i++) await page.keyboard.down('ArrowRight')
  await page.keyboard.up('ArrowRight')
  await visitor.isAt(steps)
  expect(await visitor.hash(visitor.shown)).toBe(visitor.expectedHash(steps))
  await page.keyboard.press('ArrowLeft')
  await visitor.isAt(steps - 1)
  expect(await visitor.hash(visitor.shown)).toBe(visitor.expectedHash(steps - 1))
  // The grid went along: the tile behind it has the same picture.
  await page.keyboard.press('Escape')
  await expect(visitor.viewer).toBeHidden()
  await visitor.waitForPictures()
  expect(await visitor.hash(visitor.tiles.nth(steps - 1))).toBe(visitor.expectedHash(steps - 1))
})

test('the arrows move by rows in the grid', async ({ page, visitor }) => {
  await visitor.openAlbum()
  await visitor.tiles.first().focus()
  await page.keyboard.press('ArrowDown')
  const place = () => page.evaluate(() => {
    const { offsetTop, offsetLeft } = document.activeElement.parentElement
    return { offsetTop, offsetLeft }
  })
  const down = await place()
  expect(down.offsetTop).toBeGreaterThan(0)
  await page.keyboard.press('ArrowUp')
  expect((await place()).offsetTop).toBe(0)
  await page.keyboard.press('End')
  await expect(visitor.tiles.nth(23)).toBeFocused()
  await expect(visitor.tiles.nth(23)).toBeInViewport()
})

test('pages through with a finger', async ({ page, visitor }) => {
  await visitor.openAlbum()
  await visitor.openPhoto(0)
  const width = page.viewportSize().width
  await visitor.swipe(-width * 0.4)
  await visitor.isAt(1)
  await visitor.swipe(-width * 0.4)
  await visitor.isAt(2)
  await visitor.swipe(width * 0.4)
  await visitor.isAt(1)
  // A finger that goes up or down, and a mouse, do not page.
  await visitor.swipe(-30, 200)
  await visitor.swipe(-width * 0.4, 0, 'mouse')
  await visitor.isAt(1)
  // At the first photo there is nothing before it, and the photo comes back to its place.
  await visitor.swipe(width * 0.4)
  await visitor.swipe(width * 0.4)
  await visitor.isAt(0)
  await expect.poll(async () => Math.abs((await visitor.shown.boundingBox()).x + (await visitor.shown.boundingBox()).width / 2 - width / 2)).toBeLessThan(2)
})

test('two fingers make a photo larger, and then one finger moves in it', async ({ page, visitor, browserName }) => {
  test.skip(browserName !== 'chromium' || !isPhone(page), 'only Chromium can be told to pinch')
  await visitor.openAlbum()
  await visitor.openPhoto(1)
  const devtools = await page.context().newCDPSession(page)
  await devtools.send('Input.synthesizePinchGesture', { x: 180, y: 300, scaleFactor: 2, gestureSourceType: 'touch' })
  await expect.poll(() => page.evaluate(() => visualViewport.scale)).toBeGreaterThan(1.5)
  await expect(visitor.viewer).toHaveClass('zoomed')
  await visitor.swipe(-200)
  await visitor.isAt(1)
  const left = () => page.evaluate(() => visualViewport.offsetLeft)
  const before = await left()
  await devtools.send('Input.synthesizeScrollGesture', { x: 100, y: 200, xDistance: -60, yDistance: 0, gestureSourceType: 'touch' })
  expect(Math.abs((await left()) - before)).toBeGreaterThan(5)
  await visitor.isAt(1)
})

test('pages through with a trackpad and the buttons at the edges', async ({ page, visitor }) => {
  test.skip(isPhone(page), 'a phone has neither')
  await visitor.openAlbum()
  await visitor.openPhoto(0)
  await page.mouse.move(700, 450)
  // One swipe rolls on for a while, and is still one photo.
  for (let i = 0; i < 6; i++) await page.mouse.wheel(60, 2)
  await visitor.isAt(1)
  await page.waitForTimeout(250)
  await page.mouse.wheel(-80, 0)
  await visitor.isAt(0)
  await page.getByRole('button', { name: 'Next photo' }).click()
  await visitor.isAt(1)
  await page.getByRole('button', { name: 'Previous photo' }).click()
  await visitor.isAt(0)
  await page.getByRole('button', { name: 'Back to all photos' }).click()
  await expect(visitor.viewer).toBeHidden()
})

test('the back button closes the photo and a reload keeps it', async ({ page, visitor }) => {
  await visitor.openAlbum()
  await visitor.openPhoto(1)
  await visitor.swipe(-200)
  await visitor.isAt(2)
  await page.waitForTimeout(400)
  await page.reload()
  await expect(visitor.viewer).toBeVisible()
  await visitor.isAt(2)
  expect(page.url()).toBe(visitor.link('album'))
  await page.goBack()
  await expect(visitor.viewer).toBeHidden()
  await expect(visitor.title).toHaveText('Winter in Bucharest')
  await page.goForward()
  await visitor.isAt(2)
})

test('closing twice does not leave the page', async ({ page, visitor }) => {
  await visitor.openAlbum()
  await visitor.openPhoto(1)
  await page.evaluate(() => {
    for (let i = 0; i < 3; i++) dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }))
  })
  await expect(visitor.viewer).toBeHidden()
  await expect(visitor.title).toHaveText('Winter in Bucharest')
  // It opens and closes again.
  await visitor.openPhoto(0)
  await page.keyboard.press('Escape')
  await expect(visitor.viewer).toBeHidden()
  expect(page.url()).toBe(visitor.link('album'))
})

test('names for VoiceOver', async ({ page, visitor }) => {
  await visitor.openAlbum()
  await expect(page.getByRole('list').getByRole('button')).toHaveCount(24)
  await expect(visitor.tiles.first()).toHaveAccessibleName(/^Photo 1 of 24, Saturday, December 19, 2026/)
  await expect(visitor.tiles.nth(5)).toHaveAccessibleName(/^Video 6 of 24, /)
  await visitor.tiles.nth(4).scrollIntoViewIfNeeded()
  await visitor.openPhoto(4)
  await expect(visitor.viewer).toHaveAccessibleName(/Dec.* 20, 2026.* 5 of 24$/)
  await expect(page.getByRole('status')).toHaveText(/^Photo 5 of 24, /)
  await expect(visitor.shown.getByRole('img')).toHaveAccessibleName(/December 20, 2026/)
  await expect(page.locator('#jpg')).toHaveAccessibleName(/^Download JPG, [\d.]+ MB$/)
  await expect(page.locator('#raw')).toHaveAccessibleName('Download RAW, 39 MB')
  for (const name of ['Back to all photos', 'Previous photo', 'Next photo']) {
    await expect(page.getByRole('button', { name })).toHaveCount(1)
  }
  // The grid behind the photo is out of reach.
  await expect(page.locator('#page')).toHaveJSProperty('inert', true)
})

test('dates are in the language of the visitor, with the clock of the camera', async ({ browser, visitor }) => {
  const context = await browser.newContext({ locale: 'de-DE', timezoneId: 'America/New_York' })
  const page = await context.newPage()
  await page.goto(visitor.link('album'))
  await expect(page.locator('#dates')).toHaveText(/^19\..*26\. Dezember 2026$/)
  await expect(page.locator('#dates')).toHaveAttribute('lang', 'de-DE')
  // 06:30 UTC with the camera at +02:00.
  await expect(page.locator('.tile').first()).toHaveAccessibleName(/Samstag, 19\. Dezember 2026.* 0?8:30$/)
  await context.close()
})

test('downloads the JPG and the RAW file, byte for byte', async ({ page, visitor }) => {
  await visitor.openAlbum()
  const item = visitor.share('album').items[4]
  await visitor.tiles.nth(4).scrollIntoViewIfNeeded()
  await visitor.openPhoto(4)
  for (const [id, label, name] of [['jpg', 'Download JPG', 'P1055415.JPG'], ['raw', 'Download RAW', 'P1055415.RW2']]) {
    const button = page.locator(`#${id}`)
    await expect(button).toHaveText(label)
    const arrives = page.waitForEvent('download')
    await button.click()
    const download = await arrives
    expect(download.suggestedFilename()).toBe(name)
    expect(sha256(await download.path())).toBe(visitor.share('album').plain[item[id]])
    await expect(button).toHaveAttribute('aria-busy', 'false')
    await expect(page.getByRole('status')).toHaveText(`${name} is downloaded.`)
  }
})

test('a download fills its button and goes on behind another photo', async ({ page, visitor }) => {
  await visitor.openAlbum()
  const id = visitor.share('album').items[4].raw
  let release
  const waits = new Promise((resolve) => { release = resolve })
  await page.route(`**/files/${id}`, async (route) => {
    await waits
    await route.continue()
  })
  await visitor.tiles.nth(4).scrollIntoViewIfNeeded()
  await visitor.openPhoto(4)
  const arrives = page.waitForEvent('download')
  await page.locator('#raw').click()
  await expect(page.locator('#raw')).toHaveAttribute('aria-busy', 'true')
  await expect(page.locator('#raw')).toHaveText('Download RAW')
  // A second click does not start it again.
  await page.locator('#raw').click()
  await page.keyboard.press('ArrowLeft')
  await visitor.isAt(3)
  await expect(page.locator('#raw')).toBeHidden()
  await expect(page.locator('#jpg')).toHaveAttribute('aria-busy', 'false')
  release()
  expect((await arrives).suggestedFilename()).toBe('P1055415.RW2')
  expect(visitor.requests.filter((request) => request.url().endsWith(id))).toHaveLength(1)
})

test('without RAW there is no trace of it', async ({ page, visitor }) => {
  await visitor.openAlbum('noRAW')
  await visitor.openPhoto(0)
  await expect(page.locator('#jpg')).toBeVisible()
  await expect(page.locator('#raw')).toBeHidden()
  await expect(page.getByRole('button', { name: /RAW/ })).toHaveCount(0)
  // A title is text, whatever is in it.
  await expect(page.locator('#title')).toHaveText('<img src=x onerror=alert(1)> \u201CZăpadă\u201D')
  await expect(page.locator('#title *')).toHaveCount(0)
})

test('plays a video after all of it is here', async ({ page, visitor, browserName }) => {
  await visitor.openAlbum()
  await visitor.tiles.nth(5).scrollIntoViewIfNeeded()
  await visitor.openPhoto(5)
  await expect(page.locator('.downloads .pill:visible')).toHaveCount(0)
  await page.getByRole('button', { name: /^Play the video, / }).click()
  const video = visitor.shown.locator('video')
  await expect(video).toHaveAttribute('src', /^blob:/)
  const played = await video.evaluate(async (video) => {
    const blob = watched.alive.get(video.src)
    const digest = await crypto.subtle.digest('SHA-256', await blob.arrayBuffer())
    return { type: blob.type, sha256: [...new Uint8Array(digest)].map((byte) => byte.toString(16).padStart(2, '0')).join('') }
  })
  const share = visitor.share('album')
  expect(played).toEqual({ type: 'video/mp4', sha256: share.plain[share.items[5].video] })
  // Playwright's Chromium has no H.264.
  if (browserName !== 'chromium') {
    await expect.poll(() => video.evaluate((video) => video.currentTime), { timeout: 15_000 }).toBeGreaterThan(0)
  }
  await page.keyboard.press('Escape')
  await expect(visitor.viewer).toBeHidden()
})

test('a poster that comes late leaves the counting button alone', async ({ page, visitor }) => {
  const item = visitor.share('album').items[5]
  const gates = {}
  for (const id of [item.preview, item.video]) {
    const opens = new Promise((resolve) => { gates[id] = resolve })
    await page.route(`**/files/${id}`, async (route) => {
      await opens
      await route.continue()
    })
  }
  await visitor.open('album')
  await visitor.tiles.nth(5).scrollIntoViewIfNeeded()
  await visitor.tiles.nth(5).click()
  await visitor.shown.getByRole('button').click()
  await expect(visitor.shown.locator('.play')).toHaveText('0%')
  gates[item.preview]()
  await expect(visitor.shown.locator('img')).toBeVisible()
  await expect(visitor.shown.locator('.play')).toHaveText('0%')
  gates[item.video]()
  await expect(visitor.shown.locator('video')).toHaveAttribute('src', /^blob:/)
})

test('a video that did not load can be tried again', async ({ page, visitor }) => {
  const { video } = visitor.share('album').items[5]
  await visitor.openAlbum()
  await visitor.tiles.nth(5).scrollIntoViewIfNeeded()
  await visitor.openPhoto(5)
  await page.route(`**/files/${video}`, (route) => route.fulfill({ status: 503 }))
  const play = visitor.shown.getByRole('button', { name: /^Play the video, / })
  await play.click()
  await expect(page.locator('#note')).toHaveText('The video did not load, so try again.')
  await expect(visitor.shown.locator('img')).toBeVisible()
  await page.unroute(`**/files/${video}`)
  await play.click()
  await expect(visitor.shown.locator('video')).toHaveAttribute('src', /^blob:/)
})

test('300 photos scroll well', async ({ page, visitor }) => {
  await visitor.openAlbum('many')
  await expect(visitor.tiles).toHaveCount(300)
  // Down in steps of a fast finger, with a look at the time of every frame.
  const { times, most } = await page.evaluate(async () => {
    const times = []
    let most = 0
    let last = performance.now()
    while (scrollY + innerHeight < document.documentElement.scrollHeight - 1) {
      scrollBy({ top: 60, behavior: 'instant' })
      const now = await new Promise(requestAnimationFrame)
      times.push(now - last)
      last = now
      most = Math.max(most, document.querySelectorAll('.tile img').length)
    }
    return { times, most }
  })
  await visitor.waitForPictures()
  times.sort((a, b) => a - b)
  const at = (part) => times[Math.floor(times.length * part)].toFixed(1)
  console.log(`  ${test.info().project.name}: ${times.length} frames, median ${at(0.5)} ms, 95 % ${at(0.95)} ms, ` +
    `longest ${times.at(-1).toFixed(0)} ms, at most ${most} pictures`)
  expect(Number(at(0.95))).toBeLessThan(50)

  // Far pictures are gone, and their memory too. Few files are on their way at one time.
  expect(most).toBeLessThan(110)
  expect(await page.evaluate(() => watched.alive.size)).toBeLessThan(110)
  expect(visitor.mostAtOnce).toBeLessThanOrEqual(4)
  await page.evaluate(() => scrollTo({ top: 0, behavior: 'instant' }))
  await visitor.waitForPictures()
  // The pictures came and went, and each tile still has its own.
  for (const index of [0, 1, 2]) expect(await visitor.hash(visitor.tiles.nth(index))).toBe(visitor.expectedHash(index))
})

test('a new width keeps the photo at the top', async ({ page, visitor }) => {
  test.skip(isPhone(page), 'a phone turns: the same code')
  await visitor.openAlbum('many')
  await page.evaluate(() => scrollTo({ top: 6000, behavior: 'instant' }))
  await visitor.waitForPictures()
  const topmost = () => page.evaluate(() => [...document.querySelectorAll('.tile')].findIndex((tile) => tile.getBoundingClientRect().bottom > 0))
  const before = await topmost()
  await page.setViewportSize({ width: 900, height: 900 })
  await expect.poll(() => page.locator('#grid').evaluate((grid) => [...grid.children].every((cell) => cell.offsetLeft + cell.offsetWidth <= grid.clientWidth))).toBe(true)
  expect(Math.abs((await topmost()) - before)).toBeLessThanOrEqual(3)
  await visitor.waitForPictures()
})
