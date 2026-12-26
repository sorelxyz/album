// A link of the complete run (E2ETests.swift): the app's engine made it in a bucket on this Mac.
//
// The run compares the downloaded files with the originals itself. Here a browser only opens, looks and saves.

import { join } from 'node:path'
import { expect, test as base } from '../support/visitor.mjs'

const made = JSON.parse(process.env.ROLL_E2E_LINK)
const test = base.extend({ store: [async ({}, use) => { await use(made) }, { scope: 'worker' }] })

test('open', async ({ page, visitor }) => {
  const share = visitor.share('album')
  expect(visitor.link('album')).toBe(share.url)
  await visitor.open('album')
  await expect(visitor.title).toHaveText('This album has a password')
  await expect(visitor.tiles).toHaveCount(0)
  await page.getByLabel('Password', { exact: true }).fill(share.password)
  await page.keyboard.press('Enter')
  await expect(visitor.title).toHaveText(share.title)
  await expect(visitor.tiles).toHaveCount(share.items.length)
  await visitor.waitForPictures()
  for (const [index, item] of share.items.entries()) {
    await visitor.tiles.nth(index).scrollIntoViewIfNeeded()
    await visitor.openPhoto(index)
    expect(await visitor.hash(visitor.shown), `the picture of ${item.name}`).toBe(visitor.expectedHash(index))
    for (const [id, name] of [['jpg', item.name], ['raw', item.rawName]]) {
      if (!name) continue
      const arrives = page.waitForEvent('download')
      await page.locator(`#${id}`).click()
      const download = await arrives
      expect(download.suggestedFilename()).toBe(name)
      await download.saveAs(join(process.env.ROLL_E2E_DOWNLOADS, name))
    }
    await page.keyboard.press('Escape')
    await expect(visitor.viewer).toBeHidden()
  }
})

test('gone', async ({ page, request }) => {
  const share = made.shares.album
  expect(share.names.length).toBeGreaterThan(10)
  for (const name of share.names) {
    expect((await request.get(`${made.address}s/${share.id}/${name}`)).status(), `${name} after the stop`).toBe(403)
  }
  expect((await page.goto(share.url)).status()).toBe(403)
  await expect(page.locator('.tile')).toHaveCount(0)
})
