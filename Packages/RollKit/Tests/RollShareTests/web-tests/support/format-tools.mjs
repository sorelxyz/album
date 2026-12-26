// What the unit tests share: the page's own format code, and a writer for it made of WebCrypto.

import { readFileSync } from 'node:fs'

export * from '../../../../Sources/RollShare/Resources/format.js'
import { CHUNK, fileKey } from '../../../../Sources/RollShare/Resources/format.js'

export const vectors = JSON.parse(readFileSync(new URL('../../share-vectors.json', import.meta.url), 'utf8'))
export const unhex = (text) => new Uint8Array(Buffer.from(text, 'hex'))
export const hex = (bytes) => Buffer.from(bytes).toString('hex')
export const sha256 = async (bytes) => hex(await crypto.subtle.digest('SHA-256', bytes))

export function pattern(count) {
  const out = new Uint8Array(count)
  for (let i = 0; i < count; i++) out[i] = (i * 31 + (i >> 8) * 7 + (i >> 16)) & 255
  return out
}

/** Encrypts like ShareCipher.swift. Only tests write; the page has no code for it. */
export async function encrypt(plain, shareKey, fileID) {
  const key = await fileKey(shareKey, fileID, ['encrypt'])
  const parts = []
  for (let counter = 0, at = 0; ; counter++, at += CHUNK) {
    const last = at + CHUNK >= plain.length
    const iv = new Uint8Array(12)
    new DataView(iv.buffer).setBigUint64(3, BigInt(counter))
    iv[11] = last ? 1 : 0
    parts.push(Buffer.from(await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, key, plain.subarray(at, at + CHUNK))))
    if (last) return new Uint8Array(Buffer.concat(parts))
  }
}

/** A body that arrives in network pieces of `size` bytes. */
export const stream = (bytes, size = 65_536) => {
  let at = 0
  return new ReadableStream({
    pull(controller) {
      if (at >= bytes.length) return controller.close()
      controller.enqueue(bytes.subarray(at, at + size))
      at += size
    },
  })
}
