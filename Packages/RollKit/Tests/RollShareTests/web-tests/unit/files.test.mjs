// The loader of the previews, with a clock and a storage that the tests hold in their hands.

import assert from 'node:assert/strict'
import { afterEach, beforeEach, mock, test } from 'node:test'
import { ShareProblem } from '../support/format-tools.mjs'

const listeners = {}
const listen = (name, action) => { listeners[name] = action }
globalThis.addEventListener = listen
globalThis.document = { hidden: false, addEventListener: listen }
const { Files, Previews } = await import('../../../../Sources/RollShare/Resources/files.js')

const offline = () => { throw new ShareProblem('offline') }
/** Lets every promise that is ready go on. */
const settle = async () => { for (let i = 0; i < 20; i++) await Promise.resolve() }
const pass = async (seconds) => {
  for (let i = 0; i < seconds * 10; i++) {
    mock.timers.tick(100)
    await settle()
  }
}

/** Previews over a storage that answers with `answer(index)`, and the indexes that were asked, in order. */
function loader(count, answer) {
  const asked = []
  const changed = []
  const items = Array.from({ length: count }, (_, index) => ({ index }))
  const files = {
    async open(item) {
      asked.push(item.index)
      return answer(item.index)
    },
  }
  return { asked, changed, previews: new Previews(files, items, (index) => changed.push(index)) }
}

beforeEach(() => {
  document.hidden = false
  mock.timers.enable({ apis: ['setTimeout', 'Date'] })
})
afterEach(() => mock.timers.reset())

test('previews that failed come by themselves when the storage answers again', async () => {
  let isDown = true
  const { previews, asked } = loader(2, () => (isDown ? offline() : new Blob(['picture'])))
  previews.want([0, 1], [])
  await pass(12)
  assert.equal(previews.problem(0), 'offline')
  // The pauses grow: a storage that is busy gets few questions.
  assert.ok(asked.length >= 4 && asked.length <= 8, `${asked.length} questions in 12 s`)
  isDown = false
  await pass(20)
  assert.ok(previews.url(0) && previews.url(1))
  const questions = asked.length
  await pass(60)
  assert.equal(asked.length, questions, 'nothing is asked again when all is there')
})

test('a scroll tries again what failed some seconds ago, and not at every frame', async () => {
  let isDown = true
  const { previews, asked } = loader(1, () => (isDown ? offline() : new Blob(['picture'])))
  previews.want([0], [])
  await pass(60)
  isDown = false
  // The next try of the timer can be far away.
  const before = asked.length
  previews.want([0], [])
  await settle()
  if (asked.length === before) {
    await pass(3)
    previews.want([0], [])
    await settle()
  }
  assert.ok(previews.url(0))

  const down = loader(1, offline)
  down.previews.want([0], [])
  await settle()
  for (let frame = 0; frame < 60; frame++) down.previews.want([0], [])
  await settle()
  assert.equal(down.asked.length, 1)
})

test('nothing is tried while the page is hidden', async () => {
  let isDown = true
  const { previews, asked } = loader(1, () => (isDown ? offline() : new Blob(['picture'])))
  previews.want([0], [])
  await settle()
  document.hidden = true
  listeners.visibilitychange()
  const before = asked.length
  await pass(120)
  assert.equal(asked.length, before)
  isDown = false
  document.hidden = false
  listeners.visibilitychange()
  await settle()
  assert.ok(previews.url(0), 'and at once when it is seen again')
})

test('a damaged or missing preview is not tried again', async () => {
  const kinds = ['damaged', 'missing']
  const { previews, asked } = loader(2, (index) => { throw new ShareProblem(kinds[index]) })
  previews.want([0, 1], [])
  await pass(60)
  previews.want([0, 1], [])
  await pass(5)
  assert.deepEqual(asked, [0, 1])
})

test('a failed preview that nobody wants any more is left alone', async () => {
  const { previews, asked } = loader(2, offline)
  previews.want([0], [])
  await settle()
  previews.want([], [])
  await pass(60)
  assert.deepEqual(asked, [0])
})

test('a load that is not wanted ends at once, also in the pause between two tries', async () => {
  let questions = 0
  globalThis.fetch = async () => {
    questions++
    return new Response('', { status: 503 })
  }
  const stop = new AbortController()
  let isOver = false
  const open = new Files(null, () => {}).open({ preview: 'a' }, 'preview', { signal: stop.signal })
  open.catch(() => { isOver = true })
  await pass(1)
  assert.equal(questions, 2)
  assert.equal(isOver, false)
  stop.abort()
  await settle()
  assert.ok(isOver, 'its place is free without waiting for the clock')
  await pass(5)
  assert.equal(questions, 2)
})
