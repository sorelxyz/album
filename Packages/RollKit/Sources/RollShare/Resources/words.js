// Every word that the page says. A translation is another version of this one table.
// `{n}` and the like are filled in; a pair of `one` and `other` is chosen by the number `n`.

const words = {
  album: 'Album',
  untitled: 'Shared photos',
  opening: 'Opening',
  photos: { one: '{n} photo', other: '{n} photos' },
  videos: { one: '{n} video', other: '{n} videos' },
  both: '{photos}, {videos}',

  // The password
  passwordTitle: 'This album has a password',
  password: 'Password',
  showPassword: 'Show the password',
  open: 'Open',
  wrongPassword: 'That password is not right.',

  // One photo
  photo: 'Photo {n} of {total}',
  video: 'Video {n} of {total}',
  withDate: '{what}, {date}',
  place: '{n} of {total}',
  back: 'Back to all photos',
  previous: 'Previous photo',
  next: 'Next photo',
  play: 'Play the video',
  downloadJPG: 'Download JPG',
  downloadRAW: 'Download RAW',
  withSize: '{what}, {size}',
  saved: '{name} is downloaded.',

  // The whole page, when it cannot show the album
  tryAgain: 'Try again',
  empty: 'There are no photos in this album.',
  cutLink: 'Part of this link is missing, so copy all of it or ask for it again.',
  damaged: 'This link does not open the album, so ask for a new one.',
  missing: 'Part of this album is missing, so ask for a new link.',
  stopped: 'This album is no longer shared.',
  offline: 'The album did not load, so check your connection.',
  version: 'This page is too old for the album, so reload it.',
  notSecure: 'This album opens only at an address that starts with https.',
  oldBrowser: 'This browser is too old for the album, so update it or use another one.',

  // One photo that cannot be shown, and a download that failed
  photoDamaged: 'This photo is damaged, so it is not shown.',
  photoMissing: 'This photo is no longer here.',
  photoOffline: 'This photo did not load yet, so the page keeps trying.',
  videoDamaged: 'This video is damaged, so it does not play.',
  videoMissing: 'This video is no longer here.',
  videoOffline: 'The video did not load, so try again.',
  downloadDamaged: '{name} is damaged, so nothing was saved.',
  downloadMissing: '{name} is no longer here.',
  downloadOffline: 'The download of {name} stopped, so try again.',
}

const plural = new Intl.PluralRules('en')
const number = new Intl.NumberFormat()

export function say(key, values = {}) {
  let text = words[key]
  if (typeof text !== 'string') text = text[plural.select(values.n)]
  return text.replace(/\{(\w+)\}/g, (_, name) => {
    const value = values[name]
    return typeof value === 'number' ? number.format(value) : value
  })
}

/** Fills in the static parts of index.html. */
export function sayAll(root) {
  for (const element of root.querySelectorAll('[data-word]')) element.textContent = say(element.dataset.word)
  for (const element of root.querySelectorAll('[data-label]')) element.setAttribute('aria-label', say(element.dataset.label))
}

// Dates, in the visitor's language. A date of the list is "2026-05-02T14:03:22+02:00". The page shows the clock of the
// camera, so it leaves the time zone out and formats the rest as if it were UTC.

export const dateLanguage = new Intl.DateTimeFormat().resolvedOptions().locale

const formats = {
  full: { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric', hour: 'numeric', minute: '2-digit' },
  short: { day: 'numeric', month: 'short', year: 'numeric', hour: 'numeric', minute: '2-digit' },
  day: { day: 'numeric', month: 'long', year: 'numeric' },
}
for (const [name, options] of Object.entries(formats)) {
  formats[name] = new Intl.DateTimeFormat(undefined, { ...options, timeZone: 'UTC' })
}

/** The date of an item, or null. */
export function captureDate(item) {
  const clock = /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d/.exec(item.date ?? '')
  const date = clock && new Date(clock[0] + 'Z')
  return date && !Number.isNaN(date.getTime()) ? date : null
}

export const dateText = (date, format) => formats[format].format(date)

/** "19–27 December 2026", or one day. */
export function dateRange(dates) {
  if (dates.length === 0) return ''
  const times = dates.map(Number)
  const first = times.reduce((a, b) => Math.min(a, b))
  const last = times.reduce((a, b) => Math.max(a, b))
  return formats.day.formatRange(first, last)
}

/** "38 MB". */
export function sizeText(bytes) {
  const megabytes = bytes / 1_000_000
  return new Intl.NumberFormat(undefined, {
    style: 'unit', unit: 'megabyte', maximumFractionDigits: megabytes < 10 ? 1 : 0,
  }).format(Math.max(megabytes, 0.1))
}
