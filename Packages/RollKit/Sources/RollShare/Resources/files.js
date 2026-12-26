// Getting the files of the share: one at a time for a download, and the previews as the visitor scrolls.

import { decryptBody, fileKey, ShareProblem } from './format.js'

const TYPES = { preview: 'image/jpeg', jpg: 'image/jpeg', raw: 'application/octet-stream', video: 'video/mp4' }
const PAUSES = [500, 2000]
/** The pauses between two rounds for the previews that failed. The last one repeats. */
const ROUNDS = [3000, 6000, 12_000, 24_000]
const AT_ONCE = 4

/** A file of the share as a response, or a `ShareProblem`. The address is relative, so the page works in any folder. */
export async function get(path, options) {
  let response
  try {
    response = await fetch(path, { credentials: 'omit', ...options })
  } catch (error) {
    throw error.name === 'AbortError' ? error : new ShareProblem('offline')
  }
  // A bucket that does not list its files says 403 for a file that is not there.
  if ([403, 404, 410].includes(response.status)) throw new ShareProblem('missing')
  if (!response.ok) throw new ShareProblem('offline')
  return response
}

/** Waits, but not longer than the signal allows. */
const pause = (time, signal) => new Promise((resolve) => {
  const timer = setTimeout(resolve, time)
  signal?.addEventListener('abort', () => {
    clearTimeout(timer)
    resolve()
  }, { once: true })
})

export class Files {
  #shareKey
  #onMissing

  /** `onMissing` runs when the storage does not have a file of the list: perhaps the share was stopped. */
  constructor(shareKey, onMissing) {
    this.#shareKey = shareKey
    this.#onMissing = onMissing
  }

  /** One file of an item, decrypted and checked to its end. `onProgress` gets a part from 0 to 1. */
  async open(item, kind, { signal, onProgress = () => {} } = {}) {
    const size = item.bytes?.[kind]
    const report = (received) => { if (size > 0) onProgress(Math.min(received / size, 1)) }
    for (let attempt = 0; ; attempt++) {
      try {
        const response = await get(`files/${item[kind]}`, { signal })
        const key = await fileKey(this.#shareKey, item[kind])
        return await decryptBody(response.body, key, { type: TYPES[kind], onProgress: report })
      } catch (error) {
        if (signal?.aborted) throw error
        // An error that is not ours comes from a body that stopped half way.
        const problem = error instanceof ShareProblem ? error : new ShareProblem('offline')
        if (problem.kind === 'missing') this.#onMissing()
        if (problem.kind !== 'offline' || attempt === PAUSES.length) throw problem
        await pause(PAUSES[attempt], signal)
        if (signal?.aborted) throw error
      }
    }
  }
}

/**
 * The previews that are in memory: those near the visitor, loaded a few at a time, the nearest first.
 * One that did not load is asked for again until it comes: after a pause, and when the visitor scrolls.
 */
export class Previews {
  #files
  #items
  #onChange
  #wanted = []
  /**
   * index → { url } or { problem, failed: time } or { loading: AbortController }.
   * While a failed one loads again, it keeps its `problem`.
   */
  #entries = new Map()
  #running = 0
  #timer
  #round = 0

  /** `onChange(index)` runs when a preview arrives, fails or goes away. */
  constructor(files, items, onChange) {
    this.#files = files
    this.#items = items
    this.#onChange = onChange
    // A weak signal or a busy storage sends no event, so these only make it faster.
    addEventListener('online', () => this.#startOver())
    document.addEventListener('visibilitychange', () => this.#startOver())
  }

  url(index) { return this.#entries.get(index)?.url }
  problem(index) { return this.#entries.get(index)?.problem }

  /** `load`: the indexes to load, the most important first. `keep`: the ones that may stay. All others are freed. */
  want(load, keep) {
    this.#wanted = load
    const stays = new Set([...load, ...keep])
    for (const [index, entry] of [...this.#entries]) if (!stays.has(index)) this.#free(index, entry)
    // This runs at every frame of a scroll.
    this.#tryAgain(ROUNDS[0])
  }

  /** The browser cannot read the picture, although it is the one that the app wrote. */
  refuse(index) {
    const entry = this.#entries.get(index)
    if (!entry?.url) return
    this.#free(index, entry)
    this.#entries.set(index, { problem: 'damaged' })
    this.#onChange(index)
  }

  clear() {
    this.want([], [])
  }

  #free(index, entry) {
    this.#entries.delete(index)
    entry.loading?.abort()
    // The picture leaves the page first: a revoked address must not be on it.
    this.#onChange(index)
    if (entry.url) URL.revokeObjectURL(entry.url)
  }

  #startOver() {
    this.#round = 0
    clearTimeout(this.#timer)
    this.#timer = undefined
    if (!document.hidden) this.#tryAgain(0)
  }

  /** Loads what is not there, and what failed at least `age` milliseconds ago. */
  #tryAgain(age) {
    for (const entry of this.#entries.values()) {
      if (isOffline(entry) && Date.now() - entry.failed >= age) entry.isDue = true
    }
    this.#pump()
    this.#schedule()
  }

  /** One timer for all that failed. Nobody needs it while the page is hidden. */
  #schedule() {
    const isNeeded = !document.hidden && this.#wanted.some((index) => isOffline(this.#entries.get(index)))
    if (isNeeded && this.#timer === undefined) {
      this.#timer = setTimeout(() => {
        this.#timer = undefined
        this.#round++
        this.#tryAgain(0)
      }, ROUNDS[Math.min(this.#round, ROUNDS.length - 1)])
    } else if (!isNeeded) {
      clearTimeout(this.#timer)
      this.#timer = undefined
    }
  }

  #pump() {
    for (const index of this.#wanted) {
      if (this.#running >= AT_ONCE) return
      const entry = this.#entries.get(index)
      if (!entry || entry.isDue) this.#load(index, entry?.problem)
    }
  }

  async #load(index, problem) {
    const entry = { loading: new AbortController(), problem }
    this.#entries.set(index, entry)
    this.#running++
    let result
    try {
      result = { url: URL.createObjectURL(await this.#files.open(this.#items[index], 'preview', { signal: entry.loading.signal })) }
      this.#round = 0
    } catch (error) {
      result = { problem: error.kind ?? 'offline', failed: Date.now() }
    }
    this.#running--
    if (this.#entries.get(index) === entry) {
      this.#entries.set(index, result)
      // The same problem once more is no news.
      if (result.url || result.problem !== problem) this.#onChange(index)
    } else if (result.url) {
      URL.revokeObjectURL(result.url)
    }
    this.#pump()
    this.#schedule()
  }
}

/** Did not load, and nothing asks for it now. */
const isOffline = (entry) => entry?.problem === 'offline' && !entry.loading
