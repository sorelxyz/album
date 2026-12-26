// The page of a shared album: opens the link, asks for the password, and shows the grid. One photo is in viewer.js.

import { Files, get, Previews } from './files.js'
import { deriveShareKey, openList, readLinkKey, readOpenFile, ShareProblem } from './format.js'
import { Viewer } from './viewer.js'
import { captureDate, dateLanguage, dateRange, dateText, say, sayAll } from './words.js'

const GAP = 4

const byID = (id) => document.getElementById(id)
const title = byID('title')
const grid = byID('grid')

// Opening the album

async function start() {
  showHeadline(say('opening'), 'waiting')
  byID('again').hidden = true
  try {
    // The key stays in the address: a reload, a bookmark and a phone that closed the tab need it. It never leaves the
    // browser, and the first visit is in the history anyway.
    const linkKey = readLinkKey(location.hash)
    if (!linkKey) throw new ShareProblem('cutLink')
    if (!globalThis.crypto?.subtle) throw new ShareProblem(isSecureContext ? 'oldBrowser' : 'notSecure')

    // Both can change, so the page asks the storage and not the cache. `share.json` is checked first: without it the share
    // was stopped, and then the list is missing too.
    const fresh = { cache: 'no-cache' }
    const listArrives = get('list', fresh).then((response) => response.arrayBuffer())
    listArrives.catch(() => {})
    const openFile = readOpenFile(await readJSON(await get('share.json', fresh).catch(sayStopped)))
    const stored = new Uint8Array(await listArrives.catch((error) => {
      throw error instanceof ShareProblem ? error : new ShareProblem('offline')
    }))

    const unlock = async (password) => {
      const shareKey = await deriveShareKey({ ...openFile, linkKey, password })
      return { shareKey, list: await openList(stored, shareKey) }
    }
    showAlbum(openFile.needsPassword ? await askPassword(unlock) : await unlock(null))
  } catch (error) {
    if (!(error instanceof ShareProblem)) console.error(error)
    showProblem(error.kind ?? 'damaged')
  }
}

/** Without `share.json` there is no share. */
function sayStopped(problem) {
  throw problem.kind === 'missing' ? new ShareProblem('stopped') : problem
}

async function readJSON(response) {
  const text = await response.text().catch(() => { throw new ShareProblem('offline') })
  try {
    return JSON.parse(text)
  } catch {
    throw new ShareProblem('damaged')
  }
}

function askPassword(unlock) {
  const form = byID('password')
  const typed = byID('typed')
  const wrong = byID('wrong')
  const reveal = byID('reveal')
  showHeadline(say('passwordTitle'), 'sentence')
  typed.setAttribute('aria-label', say('password'))
  typed.placeholder = say('password')
  reveal.setAttribute('aria-label', say('showPassword'))
  form.hidden = false
  typed.focus()

  reveal.onclick = () => {
    const show = typed.type === 'password'
    typed.type = show ? 'text' : 'password'
    reveal.setAttribute('aria-pressed', show)
    typed.focus()
  }
  typed.oninput = () => { wrong.textContent = '' }

  return new Promise((resolve, reject) => {
    form.onsubmit = async (event) => {
      event.preventDefault()
      if (form.ariaBusy === 'true' || typed.value === '') return
      form.ariaBusy = 'true'
      wrong.textContent = ''
      try {
        // A password from a message often brings a space along. The app makes none with a space at its ends.
        const tries = [...new Set([typed.value, typed.value.trim()])]
        const album = await firstThatOpens(tries, unlock)
        if (album) {
          form.hidden = true
          typed.value = ''
          resolve(album)
        } else {
          wrong.textContent = say('wrongPassword')
          typed.select()
        }
      } catch (error) {
        form.hidden = true
        reject(error)
      } finally {
        form.ariaBusy = 'false'
      }
    }
  })
}

async function firstThatOpens(passwords, unlock) {
  for (const password of passwords) {
    try {
      return await unlock(password)
    } catch (error) {
      if (error.kind !== 'damaged') throw error
    }
  }
  return null
}

// The headline: the title of the album, or the one sentence that the page has to say

function showHeadline(text, look) {
  title.textContent = text
  document.body.dataset.look = look
}

function showProblem(kind) {
  showHeadline(say(kind), 'sentence')
  byID('again').hidden = kind !== 'offline'
}

// The album

function showAlbum({ shareKey, list }) {
  const items = list.items
  document.title = list.title || say('untitled')
  if (items.length === 0) return showHeadline(say('empty'), 'sentence')

  showHeadline(list.title || say('untitled'), 'album')
  const videos = items.filter((item) => item.kind === 'video').length
  const photos = items.length - videos
  const counts = { photos: say('photos', { n: photos }), videos: say('videos', { n: videos }) }
  byID('count').textContent = photos === 0 ? counts.videos : videos === 0 ? counts.photos : say('both', counts)
  byID('dates').textContent = dateRange(items.map(captureDate).filter(Boolean))
  byID('dates').lang = dateLanguage

  const files = new Files(shareKey, checkStopped)
  const tiles = new Grid(items, (index) => viewer.open(index))
  const previews = new Previews(files, items, (index) => {
    tiles.show(index)
    viewer.show(index)
  })
  const viewer = new Viewer({ items, files, previews, tiles, allowsRAW: list.allowsRAW })
  tiles.start(previews, viewer)
  viewer.restore()

  let checking = false
  async function checkStopped() {
    if (checking) return
    checking = true
    try {
      await get('share.json', { cache: 'no-store' })
    } catch (problem) {
      if (problem.kind === 'missing') {
        viewer.leave()
        tiles.clear()
        previews.clear()
        document.title = say('untitled')
        for (const id of ['count', 'dates']) byID(id).textContent = ''
        showProblem('stopped')
      }
    }
    checking = false
  }
}

/** The justified grid. Every tile is in the page from the start; the pictures come and go with the scroll. */
class Grid {
  #items
  #tiles
  #places = []
  #rows = []
  #width = 0
  #previews
  #viewer
  #current = 0
  #isWaiting = false
  #isOver = false

  constructor(items, onOpen) {
    this.#items = items
    this.#tiles = items.map((item, index) => {
      const tile = document.createElement('button')
      tile.className = 'tile'
      tile.tabIndex = index === 0 ? 0 : -1
      const date = captureDate(item)
      const what = say(item.kind === 'video' ? 'video' : 'photo', { n: index + 1, total: items.length })
      tile.setAttribute('aria-label', date ? say('withDate', { what, date: dateText(date, 'full') }) : what)
      if (item.kind === 'video') tile.append(playMark())
      tile.onclick = () => onOpen(index)
      tile.onfocus = () => this.#setCurrent(index)
      const cell = document.createElement('li')
      cell.append(tile)
      return tile
    })
    grid.replaceChildren(...this.#tiles.map((tile) => tile.parentElement))
    grid.onkeydown = (event) => this.#move(event)
  }

  start(previews, viewer) {
    this.#previews = previews
    this.#viewer = viewer
    this.layout()
    // A frame later: the layout changes the height of what is observed.
    new ResizeObserver(() => requestAnimationFrame(() => { if (!viewer.isOpen) this.layout() })).observe(grid)
    addEventListener('scroll', () => this.update(), { passive: true })
    addEventListener('resize', () => this.update())
  }

  /** Puts the tiles in rows for the width of the page. The photo at the top of the window stays there. */
  layout() {
    const width = grid.clientWidth
    if (width === this.#width || width === 0 || this.#isOver) return this.update()
    const top = grid.getBoundingClientRect().top
    const anchor = top < 0 ? this.#places.findIndex((place) => place.top + place.height + top > 0) : -1
    const offset = anchor < 0 ? 0 : this.#places[anchor].top + top

    this.#width = width
    const aspects = this.#items.map(({ width, height }) => (width > 0 && height > 0 ? width / height : 1.5))
    this.#rows = justifiedRows(aspects, width, rowHeight(width), GAP)
    this.#places = this.#rows.flatMap((row) => row.places)
    this.#tiles.forEach((tile, index) => {
      const place = this.#places[index]
      for (const side of ['left', 'top', 'width', 'height']) tile.parentElement.style[side] = `${place[side]}px`
    })
    const last = this.#rows.at(-1)
    grid.style.height = `${last.top + last.height}px`
    if (anchor >= 0) scrollBy(0, this.#places[anchor].top + grid.getBoundingClientRect().top - offset)
    this.update()
  }

  /** Asks for the previews around the window, at most once a frame. */
  update() {
    if (this.#isWaiting || this.#isOver) return
    this.#isWaiting = true
    requestAnimationFrame(() => {
      this.#isWaiting = false
      if (this.#isOver) return
      const top = -grid.getBoundingClientRect().top
      const view = innerHeight
      const near = this.#between(top - view, top + 2 * view)
      const middle = top + view / 2
      const distance = (index) => Math.abs(this.#places[index].top + this.#places[index].height / 2 - middle)
      near.sort((a, b) => distance(a) - distance(b))
      const open = this.#viewer.wanted
      this.#previews.want([...open, ...near.filter((index) => !open.includes(index))], this.#between(top - 3 * view, top + 4 * view))
    })
  }

  #between(top, bottom) {
    const rows = this.#rows.filter((row) => row.top + row.height > top && row.top < bottom)
    return rows.flatMap((row) => row.places.map((place) => place.index))
  }

  /** Shows what the previews have for one tile now: a picture, nothing, that it is not there, or that it is tried again. */
  show(index) {
    if (this.#isOver) return
    const tile = this.#tiles[index]
    const url = this.#previews.url(index)
    const problem = this.#previews.problem(index)
    tile.classList.toggle('broken', problem === 'damaged' || problem === 'missing')
    tile.classList.toggle('waiting', problem === 'offline')
    tile.querySelector('img')?.remove()
    if (!url) return
    const image = document.createElement('img')
    image.alt = ''
    image.draggable = false
    image.onload = () => image.classList.add('ready')
    image.onerror = () => { if (image.isConnected) this.#previews.refuse(index) }
    image.src = url
    tile.prepend(image)
  }

  tile(index) { return this.#tiles[index] }

  /** The tile of the photo that the viewer closes on, in sight. */
  reveal(index) {
    this.layout()
    const tile = this.#tiles[index]
    const { top, bottom } = tile.getBoundingClientRect()
    if (bottom < 0 || top > innerHeight) tile.scrollIntoView({ block: 'center', behavior: 'instant' })
    return tile
  }

  clear() {
    this.#isOver = true
    grid.replaceChildren()
    grid.style.height = ''
  }

  // The keyboard: one stop for Tab, and the arrows inside

  #setCurrent(index) {
    this.#tiles[this.#current].tabIndex = -1
    this.#current = index
    this.#tiles[index].tabIndex = 0
  }

  #move(event) {
    if (event.metaKey || event.ctrlKey || event.altKey) return
    const last = this.#tiles.length - 1
    const target = {
      ArrowLeft: () => Math.max(this.#current - 1, 0),
      ArrowRight: () => Math.min(this.#current + 1, last),
      ArrowUp: () => this.#inRow(-1),
      ArrowDown: () => this.#inRow(1),
      Home: () => 0,
      End: () => last,
    }[event.key]?.()
    if (target === undefined) return
    event.preventDefault()
    const tile = this.#tiles[target]
    tile.focus({ preventScroll: true })
    tile.scrollIntoView({ block: 'nearest', behavior: 'instant' })
  }

  /** The photo above or below the current one. */
  #inRow(step) {
    const place = this.#places[this.#current]
    const middle = place.left + place.width / 2
    const row = this.#rows[this.#rows.findIndex((row) => row.places.includes(place)) + step]
    if (!row) return this.#current
    const distance = (other) => Math.abs(other.left + other.width / 2 - middle)
    return row.places.reduce((best, other) => (distance(other) < distance(best) ? other : best)).index
  }
}

function playMark() {
  const mark = document.createElement('span')
  mark.className = 'mark'
  const icon = document.createElementNS('http://www.w3.org/2000/svg', 'svg')
  const use = document.createElementNS('http://www.w3.org/2000/svg', 'use')
  use.setAttribute('href', '#play')
  icon.append(use)
  mark.append(icon)
  return mark
}

/** The height that rows try to have: about four landscape photos in a row on a laptop, one or two on a phone. */
const rowHeight = (width) => (width < 640 ? Math.max(width * 0.52, 160) : Math.min(Math.max(width * 0.19, 220), 380))

/**
 * Rows that fill the width exactly and keep the shape of every photo, like the grid of the app (JustifiedRows). The last
 * row keeps the target height, unless it nearly fills the width. Edges are on whole pixels.
 */
function justifiedRows(aspects, width, target, gap) {
  const rows = []
  let top = 0
  for (let start = 0; start < aspects.length;) {
    let end = start
    let sum = 0
    let height = target
    let isFull = false
    const fill = (count, sum) => (width - gap * (count - 1)) / sum
    while (end < aspects.length && !isFull) {
      sum += aspects[end++]
      const full = fill(end - start, sum)
      if (full > target) continue
      isFull = true
      height = full
      // Without its last photo the row may be closer to the target.
      const without = end - start > 1 ? fill(end - start - 1, sum - aspects[end - 1]) : Infinity
      if (without / target < target / full) {
        height = without
        end--
      }
    }
    if (!isFull && fill(end - start, sum) < target * 1.3) {
      isFull = true
      height = fill(end - start, sum)
    }
    height = Math.round(height)
    let x = 0
    const places = []
    for (let index = start; index < end; index++) {
      const left = Math.round(x)
      x += aspects[index] * height
      const right = isFull && index === end - 1 ? width : Math.min(Math.max(Math.round(x), left + 1), width)
      places.push({ index, left, top, width: right - left, height })
      x += gap
    }
    rows.push({ top, height, places })
    top += height + gap
    start = end
  }
  return rows
}

/** The icon of the tab. It is drawn here, because the policy of the page allows no picture from an address. */
function showIcon() {
  const drawing = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><path fill="#161616" d="M0 0h32v32H0z"/>' +
    '<g fill="#fff"><circle cx="21" cy="10.5" r="3"/><path d="M4 26l9-13 6 8 3-4 6 9z"/></g></svg>'
  const icon = document.createElement('link')
  icon.rel = 'icon'
  icon.type = 'image/svg+xml'
  icon.href = URL.createObjectURL(new Blob([drawing], { type: icon.type }))
  document.head.append(icon)
}

showIcon()
byID('late').remove()
sayAll(document)
byID('again').onclick = start
// Another link to the same album page changes only the part after the "#", and the browser does not load it again.
addEventListener('hashchange', () => location.reload())
start()
