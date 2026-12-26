// The share format, version 1, for the page: the link, the keys and the decryption. No DOM in here, so Node can test it.
// ShareSecret.swift, ShareCipher.swift and ShareManifest.swift write what this reads, and describe the bytes.

export const CHUNK = 1024 * 1024
const TAG = 16
const EDITION = 16
const FILE_ID = /^[0-9a-f]{32}$/
const encoder = new TextEncoder()

/** `kind` is a word of the page's own table: 'damaged', 'version', 'missing', 'offline'. */
export class ShareProblem extends Error {
  constructor(kind) {
    super(kind)
    this.kind = kind
  }
}

// The link

/**
 * The 32 bytes of the link key in the part of the address after the `#`, or null when they are not there.
 *
 * Apps that pass links on can escape characters, break the line, or take in a dot, a bracket or a quote around the link.
 * All of these are outside the alphabet of the key, so a key is the one run of 43 characters between them. A key never
 * ends in `-` or `_`, so those at its end came from the text around it. Two keys, or no run of that length, are not clear.
 */
export function readLinkKey(fragment) {
  let text = fragment
  for (let round = 0; round < 3 && /%[0-9a-f]{2}/i.test(text); round++) text = unescape(text)
  // A space ends the link or, in a broken line, is inside the key.
  const keys = keysIn(text)
  const found = keys.length > 0 ? keys : keysIn(text.replace(/[\s\u00ad\u200b-\u200f\u2060\ufeff]/g, ''))
  return found.length === 1 ? decodeBase64URL(found[0]) : null
}

const keysIn = (text) =>
  (text.match(/[\w-]+/g) ?? []).map((run) => run.replace(/[-_]+$/, '')).filter((run) => run.length === 43)

function unescape(text) {
  try {
    return decodeURIComponent(text)
  } catch {
    // A lone "%" at the end, or half a character. The letters of a key are plain ASCII.
    return text.replace(/%([0-9a-f]{2})/gi, (_, code) => String.fromCharCode(parseInt(code, 16)))
  }
}

/** Null unless `text` is 32 bytes in the one form that the app writes. */
function decodeBase64URL(text) {
  if (!/^[\w-]{42}[AEIMQUYcgkosw048]$/.test(text)) return null
  return Uint8Array.from(atob(text.replaceAll('-', '+').replaceAll('_', '/')), (letter) => letter.charCodeAt(0))
}

// The keys

/** Checks `share.json`. The storage can change this file, so nothing weaker than the app writes is accepted. */
export function readOpenFile(json) {
  if (!Number.isInteger(json?.version)) throw new ShareProblem('damaged')
  if (json.version !== 1) throw new ShareProblem('version')
  const { needsPassword, iterations } = json
  const salt = typeof json.salt === 'string' ? decodeBase64URL(json.salt) : null
  const isGood = salt && typeof needsPassword === 'boolean' && Number.isInteger(iterations) &&
    iterations >= 600_000 && iterations <= 10_000_000
  if (!isGood) throw new ShareProblem('damaged')
  return { salt, needsPassword, iterations }
}

/** `password` is null for a share without one. */
export async function deriveShareKey({ linkKey, salt, iterations, password }) {
  let material = linkKey
  if (password !== null) {
    const typed = await crypto.subtle.importKey('raw', encoder.encode(password.normalize('NFC')), 'PBKDF2', false, ['deriveBits'])
    const stretched = await crypto.subtle.deriveBits({ name: 'PBKDF2', hash: 'SHA-256', salt, iterations }, typed, 256)
    material = new Uint8Array([...linkKey, ...new Uint8Array(stretched)])
  }
  const key = await crypto.subtle.importKey('raw', material, 'HKDF', false, ['deriveBits'])
  const bits = await crypto.subtle.deriveBits(hkdf(salt, 'album-share-v1'), key, 256)
  return crypto.subtle.importKey('raw', bits, 'HKDF', false, ['deriveKey'])
}

/** The AES key of one file. Its id is part of it, so a file under another name does not open. */
export function fileKey(shareKey, fileID, usages = ['decrypt'], extractable = false) {
  return crypto.subtle.deriveKey(
    hkdf(encoder.encode(fileID), 'album-share-file-v1'), shareKey, { name: 'AES-GCM', length: 256 }, extractable, usages)
}

const hkdf = (salt, info) => ({ name: 'HKDF', hash: 'SHA-256', salt, info: encoder.encode(info) })

// The files

/**
 * Decrypts a response body chunk by chunk, as it arrives, into a Blob of `type`. The browser can keep the finished parts
 * of a Blob on disk, so a large RAW file is never in memory as a whole.
 *
 * Fails closed: there is no Blob before the last chunk was checked. A chunk is the last one when nothing follows it, and
 * only the writer's own last chunk opens as one, so a file that was cut at a chunk fails too.
 */
export async function decryptBody(body, key, { type, onProgress = () => {} }) {
  const reader = body.getReader()
  const sealed = new Uint8Array(CHUNK + TAG)
  const parts = []
  let filled = 0
  let received = 0

  const open = async (last) => {
    // An empty chunk is right only when the whole file is empty.
    if (filled < TAG || (filled === TAG && parts.length > 0)) throw new ShareProblem('damaged')
    parts.push(new Blob([await openChunk(sealed.subarray(0, filled), key, parts.length, last)]))
    filled = 0
  }

  try {
    for (;;) {
      const { done, value } = await reader.read()
      if (done) break
      for (let at = 0; at < value.length;) {
        if (filled === sealed.length) await open(false)
        const piece = value.subarray(at, at + sealed.length - filled)
        sealed.set(piece, filled)
        filled += piece.length
        at += piece.length
      }
      received += value.length
      onProgress(received)
    }
    await open(true)
  } catch (error) {
    reader.cancel().catch(() => {})
    throw error
  }
  return new Blob(parts, { type })
}

async function openChunk(sealed, key, counter, last) {
  // An 11-byte big-endian counter, then the mark of the last chunk.
  const iv = new Uint8Array(12)
  new DataView(iv.buffer).setBigUint64(3, BigInt(counter))
  iv[11] = last ? 1 : 0
  try {
    return await crypto.subtle.decrypt({ name: 'AES-GCM', iv }, key, sealed)
  } catch {
    throw new ShareProblem('damaged')
  }
}

/** Opens the bytes of the file `list`: 16 bytes that are new for every version, then the encrypted JSON. */
export async function openList(stored, shareKey) {
  const edition = Array.from(stored.subarray(0, EDITION), (byte) => byte.toString(16).padStart(2, '0')).join('')
  const key = await fileKey(shareKey, `list.${edition}`)
  const json = await decryptBody(new Blob([stored.subarray(EDITION)]).stream(), key, { type: '' })
  const list = JSON.parse(await json.text())
  if (list.version !== 1) throw new ShareProblem('version')
  // The ids become addresses, and the downloads are saved under the name.
  const isGood = (item) => typeof item.name === 'string' && FILE_ID.test(item.preview) &&
    [item.jpg, item.raw, item.video].every((id) => id === undefined || FILE_ID.test(id))
  if (!Array.isArray(list.items) || !list.items.every(isGood)) throw new ShareProblem('damaged')
  return list
}
