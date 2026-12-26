// One photo or video over the whole window: arrow keys, swipes, the video player and the downloads.

import { captureDate, dateLanguage, dateText, say, sizeText } from './words.js'

const byID = (id) => document.getElementById(id)
const page = byID('page')
const root = byID('viewer')
const stage = byID('stage')
const track = byID('track')
const calm = matchMedia('(prefers-reduced-motion: reduce)')
const narrow = matchMedia('(max-width: 640px)')

const MOTION = { duration: 280, easing: 'cubic-bezier(0.3, 0, 0.1, 1)' }

export class Viewer {
  #items
  #files
  #previews
  #tiles
  #allowsRAW
  #index = -1
  /** index → the slide in the page: the shown photo and its neighbours. */
  #slides = new Map()
  #downloads

  constructor({ items, files, previews, tiles, allowsRAW }) {
    this.#items = items
    this.#files = files
    this.#previews = previews
    this.#tiles = tiles
    this.#allowsRAW = allowsRAW
    this.#downloads = new Downloads(files)

    byID('back').onclick = () => this.close()
    byID('previous').onclick = () => this.step(-1)
    byID('next').onclick = () => this.step(1)
    for (const kind of ['jpg', 'raw']) byID(kind).onclick = () => this.#downloads.start(this.#items[this.#index], kind)
    addEventListener('keydown', (event) => this.#key(event))
    // The back button of the browser and the back swipe of a phone close the photo. A reload opens it again.
    addEventListener('popstate', () => this.restore())
    narrow.addEventListener('change', () => { if (this.isOpen) this.#describe() })
    new Swipes(this)
  }

  get isOpen() { return this.#index >= 0 }

  /** The previews that the viewer needs, the shown one first. */
  get wanted() {
    if (!this.isOpen) return []
    return [this.#index, this.#index + 1, this.#index - 1, this.#index + 2].filter((index) => index in this.#items)
  }

  // Opening and closing

  open(index) {
    // The viewer closes on the photo that was open last, not where the page was before.
    history.scrollRestoration = 'manual'
    history.pushState({ photo: index }, '')
    this.#enter(index)
    this.#grow(this.#tiles.tile(index), 'normal')
  }

  #isClosing = false

  close() {
    // Going back takes a moment, and twice would leave the page.
    if (!this.isOpen || this.#isClosing) return
    this.#isClosing = true
    history.back()
  }

  /** Follows the state of the history: on it is the photo that is open, or none. */
  restore() {
    const index = history.state?.photo
    if (Number.isInteger(index) && index in this.#items) {
      if (this.isOpen) this.#go(index)
      else this.#enter(index)
    } else if (this.isOpen) {
      this.leave()
    }
  }

  leave() {
    if (!this.isOpen) return
    const index = this.#index
    clearTimeout(this.#savesPlace)
    this.#stopVideo()
    document.documentElement.classList.remove('viewing')
    page.inert = false
    root.inert = true
    this.#index = -1
    const tile = this.#tiles.reveal(index)
    tile.focus({ preventScroll: true })
    this.#grow(tile, 'reverse', index).then(() => {
      // Another photo may be open by now.
      if (this.isOpen) return
      root.hidden = true
      history.scrollRestoration = 'auto'
      for (const at of [...this.#slides.keys()]) this.#removeSlide(at)
      this.#tiles.update()
    })
  }

  #enter(index) {
    this.#isClosing = false
    root.hidden = false
    root.inert = false
    // Without the scroll bar the page gets wider: the grid waits with its new layout until the viewer closes.
    document.documentElement.classList.add('viewing')
    page.inert = true
    this.#go(index)
    root.focus({ preventScroll: true })
  }

  /** The photo grows out of its tile, or shrinks back into it. */
  async #grow(tile, direction, index = this.#index) {
    const picture = this.#slides.get(index)?.querySelector('.picture')
    if (!picture || calm.matches) return
    const from = tile.getBoundingClientRect()
    const to = picture.getBoundingClientRect()
    if (to.width === 0 || from.width === 0) return
    const motion = { ...MOTION, direction, fill: 'both' }
    const scale = `${from.width / to.width}, ${from.height / to.height}`
    const small = `translate(${from.left - to.left}px, ${from.top - to.top}px) scale(${scale})`
    const animations = [
      picture.animate([{ transform: small }, { transform: 'none' }], motion),
      root.animate([{ backgroundColor: 'transparent' }, {}], motion),
      ...root.querySelectorAll('.bar, .downloads, .edge'),
    ].map((one) => (one instanceof Element ? one.animate([{ opacity: 0 }, {}], motion) : one))
    tile.classList.add('away')
    await Promise.allSettled(animations.map((one) => one.finished))
    tile.classList.remove('away')
    // The last picture of the way out must stay until the viewer is hidden.
    requestAnimationFrame(() => animations.forEach((one) => one.cancel()))
  }

  // Paging

  step(by) {
    const index = this.#index + by
    if (this.isOpen && index in this.#items) this.#go(index)
  }

  #savesPlace

  #go(index) {
    if (index !== this.#index) this.#stopVideo()
    this.#index = index
    track.style.setProperty('--at', index)
    for (const at of [...this.#slides.keys()]) if (Math.abs(at - index) > 1) this.#removeSlide(at)
    for (const at of [index, index - 1, index + 1]) {
      if (at in this.#items && !this.#slides.has(at)) this.#addSlide(at)
      const slide = this.#slides.get(at)
      if (slide) slide.inert = at !== index
    }
    this.#describe()
    this.#tiles.update()
    // Safari allows 100 changes in half a minute, and a held arrow key makes more.
    clearTimeout(this.#savesPlace)
    this.#savesPlace = setTimeout(() => history.replaceState({ photo: index }, ''), 300)
  }

  #describe() {
    const index = this.#index
    const item = this.#items[index]
    const date = captureDate(item)
    const position = { n: index + 1, total: this.#items.length }
    byID('when').textContent = date ? dateText(date, narrow.matches ? 'short' : 'full') : ''
    byID('when').lang = dateLanguage
    byID('place').textContent = say('place', position)
    byID('name').textContent = item.name
    byID('previous').disabled = index === 0
    byID('next').disabled = index === this.#items.length - 1

    const what = say(item.kind === 'video' ? 'video' : 'photo', position)
    byID('spoken').textContent = date ? say('withDate', { what, date: dateText(date, 'full') }) : what
    this.#downloads.show(item, { jpg: Boolean(item.jpg), raw: Boolean(this.#allowsRAW && item.raw) })
  }

  // Slides

  #addSlide(index) {
    const item = this.#items[index]
    const slide = document.createElement('div')
    slide.className = 'slide'
    slide.style.setProperty('--index', index)
    slide.style.setProperty('--shape', item.width > 0 && item.height > 0 ? item.width / item.height : 1.5)
    slide.style.setProperty('--widest', `${item.posterSize?.width || 2048}px`)
    const picture = document.createElement('div')
    picture.className = 'picture'
    slide.append(picture)
    track.append(slide)
    this.#slides.set(index, slide)
    this.show(index)
  }

  #removeSlide(index) {
    this.#slides.get(index).remove()
    this.#slides.delete(index)
  }

  /** A preview arrived, failed or went away. */
  show(index) {
    const picture = this.#slides.get(index)?.firstElementChild
    if (!picture || picture.querySelector('video')) return
    const item = this.#items[index]
    const url = this.#previews.url(index)
    const problem = this.#previews.problem(index)
    // The play button stays: it can count up now, or have the focus.
    for (const child of [...picture.children]) if (!child.matches('.play')) child.remove()
    if (url) {
      const image = document.createElement('img')
      const date = captureDate(item)
      image.alt = date ? dateText(date, 'full') : item.name
      image.draggable = false
      image.src = url
      picture.prepend(image)
    } else if (problem) {
      picture.prepend(sentence(PHOTO_PROBLEMS[problem] ?? PHOTO_PROBLEMS.offline))
    }
    if (item.kind === 'video' && item.video && !picture.querySelector('.play')) picture.append(this.#playButton(index))
  }

  // Video

  #video

  #playButton(index) {
    const button = document.createElement('button')
    button.className = 'play'
    button.setAttribute('aria-label', say('withSize', { what: say('play'), size: sizeText(this.#items[index].bytes?.video ?? 0) }))
    button.append(byID('back').querySelector('svg').cloneNode(true))
    button.querySelector('use').setAttribute('href', '#play')
    button.onclick = () => this.#play(index, button)
    return button
  }

  /** The whole video is loaded and checked before it plays. The button counts up meanwhile. */
  async #play(index, button) {
    if (this.#video) return
    const video = { loading: new AbortController() }
    this.#video = video
    const picture = button.parentElement
    const percent = new Intl.NumberFormat(undefined, { style: 'percent' })
    const count = document.createElement('span')
    count.textContent = percent.format(0)
    button.replaceChildren(count)
    try {
      const blob = await this.#files.open(this.#items[index], 'video', {
        signal: video.loading.signal, onProgress: (part) => { count.textContent = percent.format(part) },
      })
      if (this.#video !== video) return
      const player = document.createElement('video')
      player.controls = true
      player.playsInline = true
      player.src = video.url = URL.createObjectURL(blob)
      player.poster = this.#previews.url(index) ?? ''
      picture.replaceChildren(player)
      player.focus()
      // The browser can want another click after a long download. The controls are there for it.
      player.play().catch(() => {})
    } catch (error) {
      if (this.#video !== video) return
      this.#video = undefined
      picture.replaceChildren()
      this.show(index)
      this.#downloads.complain(say(VIDEO_PROBLEMS[error.kind] ?? VIDEO_PROBLEMS.offline))
    }
  }

  #stopVideo() {
    const video = this.#video
    if (!video) return
    this.#video = undefined
    video.loading.abort()
    const picture = this.#slides.get(this.#index)?.firstElementChild
    picture?.querySelector('video')?.pause()
    picture?.replaceChildren()
    if (video.url) URL.revokeObjectURL(video.url)
    this.show(this.#index)
  }

  // Keys

  #key(event) {
    if (!this.isOpen || event.metaKey || event.ctrlKey || event.altKey) return
    const onVideo = event.target instanceof HTMLVideoElement
    const action = {
      Escape: () => this.close(),
      ArrowLeft: () => this.step(-1),
      ArrowRight: () => this.step(1),
      Home: () => this.#go(0),
      End: () => this.#go(this.#items.length - 1),
    }[event.key]
    // The player has its own arrows.
    if (!action || (onVideo && event.key !== 'Escape')) return
    event.preventDefault()
    action()
  }
}

const PHOTO_PROBLEMS = { damaged: 'photoDamaged', missing: 'photoMissing', offline: 'photoOffline' }
const VIDEO_PROBLEMS = { damaged: 'videoDamaged', missing: 'videoMissing', offline: 'videoOffline' }
const DOWNLOAD_PROBLEMS = { damaged: 'downloadDamaged', missing: 'downloadMissing', offline: 'downloadOffline' }

function sentence(key) {
  const text = document.createElement('p')
  text.textContent = say(key)
  return text
}

/** One finger on a phone, two on a trackpad. The photo follows the finger. */
class Swipes {
  #viewer
  #touch = null
  #wheel = { sum: 0, isDone: false, rest: 0 }

  constructor(viewer) {
    this.#viewer = viewer
    stage.addEventListener('pointerdown', (event) => this.#down(event))
    stage.addEventListener('pointermove', (event) => this.#moved(event))
    stage.addEventListener('pointerup', (event) => this.#up(event))
    stage.addEventListener('pointercancel', () => this.#settle(0))
    track.addEventListener('transitionend', () => track.classList.remove('settling'))
    // A swipe is not also a click on what is under the finger.
    stage.addEventListener('click', (event) => { if (this.#swiped) event.stopPropagation() }, true)
    root.addEventListener('wheel', (event) => this.#scroll(event), { passive: false })
    visualViewport?.addEventListener('resize', () => root.classList.toggle('zoomed', this.#isZoomed))
  }

  #swiped = false

  get #isZoomed() { return (visualViewport?.scale ?? 1) > 1.01 }

  #down(event) {
    this.#swiped = false
    if (event.pointerType === 'mouse') return
    // A second finger zooms, and a zoomed page moves under one finger. The bar of the video player has its own slider.
    const video = event.target.closest('video')?.getBoundingClientRect()
    if (this.#touch || this.#isZoomed || (video && event.clientY > video.bottom - 80)) return this.#settle(0)
    this.#touch = { id: event.pointerId, x: event.clientX, y: event.clientY, at: event.timeStamp, isSwipe: false }
  }

  #moved(event) {
    const touch = this.#touch
    if (touch?.id !== event.pointerId) return
    const x = event.clientX - touch.x
    if (!touch.isSwipe) {
      if (Math.hypot(x, event.clientY - touch.y) < 8) return
      if (Math.abs(x) < Math.abs(event.clientY - touch.y)) return this.#settle(0)
      touch.isSwipe = this.#swiped = true
      track.classList.remove('settling')
    }
    const atEnd = byID(x > 0 ? 'previous' : 'next').disabled
    track.style.setProperty('--drag', `${atEnd ? x / 3 : x}px`)
  }

  #up(event) {
    const touch = this.#touch
    if (touch?.id !== event.pointerId) return
    const x = event.clientX - touch.x
    const speed = Math.abs(x) / Math.max(event.timeStamp - touch.at, 1)
    const isFar = Math.abs(x) > stage.clientWidth / 4 || (speed > 0.4 && Math.abs(x) > 24)
    this.#settle(touch.isSwipe && isFar ? -Math.sign(x) : 0)
  }

  #settle(step) {
    if (this.#touch?.isSwipe) track.classList.add('settling')
    this.#touch = null
    track.style.setProperty('--drag', '0px')
    if (step !== 0) this.#viewer.step(step)
  }

  /** One swipe on a trackpad is one photo, however long it rolls on. */
  #scroll(event) {
    // A pinch on a trackpad comes as a wheel with the control key.
    if (event.ctrlKey) return
    event.preventDefault()
    const wheel = this.#wheel
    clearTimeout(wheel.rest)
    wheel.rest = setTimeout(() => { this.#wheel = { sum: 0, isDone: false, rest: 0 } }, 120)
    if (Math.abs(event.deltaX) > Math.abs(event.deltaY)) wheel.sum += event.deltaX
    if (wheel.isDone || Math.abs(wheel.sum) < 40) return
    wheel.isDone = true
    this.#viewer.step(Math.sign(wheel.sum))
  }
}

/** "Download JPG" and "Download RAW". A running download goes on when the visitor looks at another photo. */
class Downloads {
  #files
  #item
  /** file id → the part that is done, from 0 to 1 */
  #running = new Map()
  #isRead = true

  constructor(files) {
    this.#files = files
  }

  show(item, has) {
    this.#item = item
    if (this.#isRead) byID('note').textContent = ''
    this.#isRead = true
    for (const kind of ['jpg', 'raw']) {
      const button = byID(kind)
      button.hidden = !has[kind]
      if (button.hidden) continue
      const what = button.textContent
      const size = item.bytes?.[kind]
      button.setAttribute('aria-label', size > 0 ? say('withSize', { what, size: sizeText(size) }) : what)
      button.title = size > 0 ? sizeText(size) : ''
    }
    this.#update()
  }

  /** A sentence that comes while the grid is shown waits for the next photo. */
  complain(text) {
    byID('note').textContent = text
    this.#isRead = !root.hidden
  }

  #update() {
    for (const kind of ['jpg', 'raw']) {
      const button = byID(kind)
      const part = this.#running.get(this.#item[kind])
      button.ariaBusy = String(part !== undefined)
      button.style.setProperty('--part', part ?? 0)
    }
  }

  async start(item, kind) {
    const id = item[kind]
    if (this.#running.has(id)) return
    const name = kind === 'raw' ? item.rawName ?? item.name : jpgName(item.name)
    byID('note').textContent = ''
    this.#running.set(id, 0)
    this.#update()
    try {
      const blob = await this.#files.open(item, kind, {
        onProgress: (part) => {
          this.#running.set(id, part)
          this.#update()
        },
      })
      save(blob, name)
      byID('spoken').textContent = say('saved', { name })
    } catch (error) {
      this.complain(say(DOWNLOAD_PROBLEMS[error.kind] ?? DOWNLOAD_PROBLEMS.offline, { name }))
    }
    this.#running.delete(id)
    this.#update()
  }
}

/** The JPG of a photo that was made from a HEIC or a RAW file is a JPG. */
const jpgName = (name) => (/\.jpe?g$/i.test(name) ? name : `${name.replace(/\.[^.]*$/, '')}.jpg`)

function save(blob, name) {
  const link = document.createElement('a')
  link.href = URL.createObjectURL(blob)
  link.download = name
  document.body.append(link)
  link.click()
  link.remove()
  // The browser copies the file after the click and does not say when it is done.
  setTimeout(() => URL.revokeObjectURL(link.href), 120_000)
}
