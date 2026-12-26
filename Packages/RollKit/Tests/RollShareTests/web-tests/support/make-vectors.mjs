// Writes ../../share-vectors.json: the fixed test vectors of the share format.
//
// They are made with Node's own crypto (OpenSSL), so neither side under test (CryptoKit in Swift, WebCrypto in the
// page) made the numbers it is checked against. Run `npm run vectors` only when the format gets a new version.

import { createCipheriv, createHash, hkdfSync, pbkdf2Sync } from 'node:crypto'
import { writeFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'

const CHUNK = 1024 * 1024

const bytes = (count, step) => Buffer.from(Array.from({ length: count }, (_, i) => (i * step + 1) & 255))
const hkdf = (ikm, salt, info) => Buffer.from(hkdfSync('sha256', ikm, salt, info, 32))

/** The plaintext of the larger files: byte i of the pattern that both test suites know. */
export const pattern = (count) => {
  const out = Buffer.alloc(count)
  for (let i = 0; i < count; i++) out[i] = (i * 31 + (i >> 8) * 7 + (i >> 16)) & 255
  return out
}

function secret(name, step, password) {
  const linkKey = bytes(32, step)
  const salt = bytes(32, step + 2)
  const iterations = 600_000
  const ikm = password === null
    ? linkKey
    : Buffer.concat([linkKey, pbkdf2Sync(Buffer.from(password.normalize('NFC'), 'utf8'), salt, iterations, 32, 'sha256')])
  return { name, linkKey, salt, password, iterations, shareKey: hkdf(ikm, salt, 'album-share-v1') }
}

function encrypt(plain, fileKey) {
  const parts = []
  for (let counter = 0, at = 0; ; counter++, at += CHUNK) {
    const last = at + CHUNK >= plain.length
    const nonce = Buffer.alloc(12)
    nonce.writeBigUInt64BE(BigInt(counter), 3)
    nonce[11] = last ? 1 : 0
    const cipher = createCipheriv('aes-256-gcm', fileKey, nonce)
    parts.push(cipher.update(plain.subarray(at, at + CHUNK)), cipher.final(), cipher.getAuthTag())
    if (last) return Buffer.concat(parts)
  }
}

const secrets = [
  secret('no password', 7, null),
  secret('password', 11, 'kanu-tobi-lise-mora'),
  // Typed with separate accents, the Angstrom sign and Hangul letters: NFC makes one form of each.
  secret('password with accents', 13, 'Cafe\u0301 \u212Bngstro\u0308m \u1112\u1161\u11ab'),
]
const byName = Object.fromEntries(secrets.map((one) => [one.name, one]))

const file = (secretName, fileID, plain) => {
  const { shareKey } = byName[secretName]
  const fileKey = hkdf(shareKey, Buffer.from(fileID, 'utf8'), 'album-share-file-v1')
  const stored = encrypt(plain, fileKey)
  return {
    secret: secretName, fileID, plainBytes: plain.length, fileKey: fileKey.toString('hex'), storedBytes: stored.length,
    storedSHA256: createHash('sha256').update(stored).digest('hex'),
    ...(stored.length <= 256 ? { stored: stored.toString('hex') } : {}),
  }
}

// The list: 16 random bytes in the open (fixed here), then the JSON under a file id that contains them.
const manifest = {
  version: 1, title: 'Zăpadă în București', createdAt: '2026-12-24T18:00:00Z', updatedAt: '2026-12-24T18:30:00Z',
  allowsRAW: true,
  items: [{
    kind: 'photo', name: 'P1055415.jpg', width: 6000, height: 4000, date: '2026-12-19T14:03:22+02:00',
    preview: '0123456789abcdef0123456789abcdef', jpg: '1123456789abcdef0123456789abcdef',
    raw: '2123456789abcdef0123456789abcdef', rawName: 'P1055415.RW2',
    posterSize: { width: 2048, height: 1365 }, bytes: { preview: 700000, jpg: 9000000, raw: 38865408 },
  }],
}
const edition = bytes(16, 17)
const listJSON = JSON.stringify(manifest)
const listKey = hkdf(
  byName['password'].shareKey, Buffer.from(`list.${edition.toString('hex')}`, 'utf8'), 'album-share-file-v1')
const list = {
  secret: 'password', edition: edition.toString('hex'), json: listJSON,
  stored: Buffer.concat([edition, encrypt(Buffer.from(listJSON, 'utf8'), listKey)]).toString('hex'),
}

const vectors = {
  about: 'Test vectors of the share format, version 1. Made by web-tests/support/make-vectors.mjs with Node\'s own crypto.',
  secrets: secrets.map((one) => ({
    name: one.name, linkKey: one.linkKey.toString('hex'), fragment: one.linkKey.toString('base64url'),
    salt: one.salt.toString('hex'), password: one.password, iterations: one.iterations,
    shareKey: one.shareKey.toString('hex'),
  })),
  files: [
    file('no password', '00000000000000000000000000000000', Buffer.alloc(0)),
    file('no password', '0123456789abcdef0123456789abcdef', pattern(1)),
    file('password', '0123456789abcdef0123456789abcdef', pattern(100)),
    file('password with accents', 'fedcba9876543210fedcba9876543210', pattern(100)),
    file('no password', 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa1', pattern(CHUNK - 1)),
    file('no password', 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa2', pattern(CHUNK)),
    file('no password', 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa3', pattern(CHUNK + 1)),
    file('password', 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa4', pattern(3 * CHUNK + 5)),
  ],
  list,
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const target = new URL('../../share-vectors.json', import.meta.url)
  writeFileSync(target, JSON.stringify(vectors, null, 2) + '\n')
  console.log(`wrote ${fileURLToPath(target)}`)
}
