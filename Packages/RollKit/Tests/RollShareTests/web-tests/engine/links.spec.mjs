// The links that the app's own engine made, in a browser, from a bucket on this Mac.

import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { expect, test as base } from '../support/visitor.mjs'

const made = JSON.parse(process.env.ROLL_SHARE_LINKS)
const sha256 = (path) => createHash('sha256').update(readFileSync(path)).digest('hex')

const test = base.extend({ store: [async ({}, use) => { await use(made) }, { scope: 'worker' }] })

test('the link of the app opens the album', async ({ page, visitor }) => {
  const share = visitor.share('rome')
  // To the letter what "Copy" gives.
  expect(visitor.link('rome')).toBe(share.url)
  await visitor.openAlbum('rome')
  await expect(visitor.title).toHaveText('A summer in Rome')
  await expect(page.locator('#count')).toHaveText('3 photos, 1 video')
  // After the update: the deleted photo is out, the new one is in. The names say what the files are now.
  expect(share.items.map((item) => item.name)).toEqual(['Fountain.jpg', 'P1055415.jpg', 'Scooter.mp4', 'Evening.jpg'])
  await expect(visitor.tiles).toHaveCount(4)
  for (const index of [0, 1, 3]) {
    await visitor.tiles.nth(index).scrollIntoViewIfNeeded()
    await visitor.openPhoto(index)
    expect(await visitor.hash(visitor.shown)).toBe(visitor.expectedHash(index))
    await page.keyboard.press('Escape')
    await expect(visitor.viewer).toBeHidden()
  }
})

test('the JPG and the RAW file arrive as they are in the library', async ({ page, visitor }) => {
  await visitor.openAlbum('rome')
  const { items, plain, rawFile } = visitor.share('rome')
  await visitor.tiles.nth(1).scrollIntoViewIfNeeded()
  await visitor.openPhoto(1)
  for (const [id, name] of [['jpg', 'P1055415.jpg'], ['raw', 'P1055415.RW2']]) {
    const arrives = page.waitForEvent('download')
    await page.locator(`#${id}`).click()
    const download = await arrives
    expect(download.suggestedFilename()).toBe(name)
    const hash = sha256(await download.path())
    expect(hash).toBe(plain[items[1][id]])
    if (id === 'raw') expect(hash).toBe(rawFile)
  }
})

test('the video plays', async ({ page, visitor, browserName }) => {
  await visitor.openAlbum('rome')
  await visitor.tiles.nth(2).scrollIntoViewIfNeeded()
  await visitor.openPhoto(2)
  await page.getByRole('button', { name: /^Play the video, / }).click()
  const video = visitor.shown.locator('video')
  await expect(video).toHaveAttribute('src', /^blob:/)
  // Playwright's Chromium has no H.264.
  if (browserName !== 'chromium') {
    await expect.poll(() => video.evaluate((video) => video.currentTime), { timeout: 15_000 }).toBeGreaterThan(0)
  }
})

test('a link with a password says nothing before the password', async ({ page, visitor }) => {
  const share = visitor.share('family')
  await visitor.open('family')
  await expect(visitor.title).toHaveText('This album has a password')
  await expect(page).toHaveTitle('Shared photos')
  const typed = page.getByLabel('Password', { exact: true })
  await typed.fill(share.password.slice(0, -1))
  await page.keyboard.press('Enter')
  await expect(page.getByRole('alert').first()).toHaveText('That password is not right.')
  await expect(visitor.tiles).toHaveCount(0)
  await typed.fill(share.password)
  await page.keyboard.press('Enter')
  await expect(visitor.title).toHaveText('Only for the family')
  await visitor.waitForPictures()
  await expect(visitor.tiles).toHaveCount(1)
  // Without RAW files there is no button for them.
  await visitor.openPhoto(0)
  await expect(page.locator('#raw')).toBeHidden()
})

test('a stopped link serves nothing', async ({ page, request, visitor }) => {
  const share = visitor.share('stopped')
  expect(share.names.length).toBeGreaterThan(8)
  for (const name of share.names) expect((await request.get(`${made.address}s/${share.id}/${name}`)).status(), name).toBe(403)
  expect((await page.goto(share.url)).status()).toBe(403)
})

test('nobody lists the bucket, and a photo that left is gone', async ({ request, visitor }) => {
  for (const query of ['', '?list-type=2', '?versions', '?uploads', `?list-type=2&prefix=s/${visitor.share('rome').id}/`]) {
    expect((await request.get(made.address + query)).status(), query).toBe(403)
  }
  const { id, left } = visitor.share('rome')
  expect(left.length).toBeGreaterThan(1)
  for (const file of left) expect((await request.get(`${made.address}s/${id}/files/${file}`)).status()).toBe(403)
})
