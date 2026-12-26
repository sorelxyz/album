import assert from 'node:assert/strict'
import { test } from 'node:test'
import {
  CHUNK, decryptBody, deriveShareKey, encrypt, fileKey, hex, openList, pattern, readLinkKey, readOpenFile, sha256, stream,
  unhex, vectors,
} from '../support/format-tools.mjs'

const STORED = CHUNK + 16
const ID = '0123456789abcdef0123456789abcdef'
const keys = new Map()

async function shareKey(name) {
  if (!keys.has(name)) {
    const vector = vectors.secrets.find((one) => one.name === name)
    keys.set(name, await deriveShareKey({
      linkKey: unhex(vector.linkKey), salt: unhex(vector.salt), iterations: vector.iterations, password: vector.password,
    }))
  }
  return keys.get(name)
}

const open = async (bytes, key, options = {}) =>
  new Uint8Array(await (await decryptBody(stream(bytes, options.pieces), key, { type: 'image/jpeg', ...options })).arrayBuffer())

const damaged = { kind: 'damaged' }

// MARK: Vectors

test('the keys match the vectors', async () => {
  for (const vector of vectors.files) {
    // The share key cannot be read out of WebCrypto, so the key of a file under it is compared.
    const key = await fileKey(await shareKey(vector.secret), vector.fileID, ['decrypt'], true)
    assert.equal(hex(await crypto.subtle.exportKey('raw', key)), vector.fileKey)
  }
  for (const vector of vectors.secrets) assert.deepEqual(readLinkKey('#' + vector.fragment), unhex(vector.linkKey))
})

test('the page cannot read its own keys out', async () => {
  const key = await fileKey(await shareKey('no password'), ID)
  assert.equal(key.extractable, false)
  assert.deepEqual(key.usages, ['decrypt'])
})

test('files match the vectors in both directions', async () => {
  for (const vector of vectors.files) {
    const secret = await shareKey(vector.secret)
    const plain = pattern(vector.plainBytes)
    const stored = await encrypt(plain, secret, vector.fileID)
    assert.equal(stored.length, vector.storedBytes)
    assert.equal(await sha256(stored), vector.storedSHA256)
    if (vector.stored) assert.equal(hex(stored), vector.stored)
    const opened = await open(stored, await fileKey(secret, vector.fileID))
    assert.ok(Buffer.from(opened).equals(Buffer.from(plain)), `${vector.plainBytes} bytes`)
  }
})

test('the list matches the vector', async () => {
  const list = await openList(unhex(vectors.list.stored), await shareKey(vectors.list.secret))
  assert.deepEqual(list, JSON.parse(vectors.list.json))
})

// MARK: Reading

test('the pieces of the network do not matter', async () => {
  const secret = await shareKey('no password')
  const key = await fileKey(secret, ID)
  for (const size of [0, 1, CHUNK, 2 * CHUNK + 9]) {
    const plain = pattern(size)
    const stored = await encrypt(plain, secret, ID)
    for (const pieces of [7919, STORED - 1, STORED, STORED + 1, stored.length + 1]) {
      const seen = []
      const opened = await open(stored, key, { pieces, onProgress: (received) => seen.push(received) })
      assert.ok(Buffer.from(opened).equals(Buffer.from(plain)), `${size} bytes in pieces of ${pieces}`)
      assert.equal(seen.at(-1), stored.length)
    }
  }
})

test('every change of the stored bytes fails', async () => {
  const secret = await shareKey('password')
  const key = await fileKey(secret, ID)
  const plain = pattern(3 * CHUNK + 100)
  const stored = Buffer.from(await encrypt(plain, secret, ID))
  const other = Buffer.from(await encrypt(plain, secret, 'fedcba9876543210fedcba9876543210'))
  const chunk = [0, 1, 2, 3].map((i) => stored.subarray(i * STORED, (i + 1) * STORED))
  const join = (...parts) => Buffer.concat(parts)
  const cases = {
    'empty': join(),
    'shorter than a tag': stored.subarray(0, 15),
    'cut inside the last chunk': stored.subarray(0, -1),
    'cut to the tag of the last chunk': stored.subarray(0, 3 * STORED + 16),
    'without the last chunk': stored.subarray(0, 3 * STORED),
    'only the first chunk': chunk[0],
    'only the last chunk': chunk[3],
    'one byte more': join(stored, Buffer.alloc(1)),
    'the last chunk twice': join(stored, chunk[3]),
    'two chunks in the wrong order': join(chunk[1], chunk[0], chunk[2], chunk[3]),
    'a chunk twice': join(chunk[0], chunk[0], chunk[2], chunk[3]),
    'a chunk left out': join(chunk[0], chunk[2], chunk[3]),
    'a chunk of another file': join(other.subarray(0, STORED), chunk[1], chunk[2], chunk[3]),
    'another file': other,
  }
  for (const at of [0, CHUNK, STORED - 1, STORED, 2 * STORED + 5, stored.length - 17, stored.length - 1]) {
    cases[`byte ${at} changed`] = Buffer.from(stored)
    cases[`byte ${at} changed`][at] ^= 0x40
  }
  for (const [name, bytes] of Object.entries(cases)) await assert.rejects(open(new Uint8Array(bytes), key), damaged, name)
  assert.equal((await open(new Uint8Array(stored), key)).length, plain.length)
})

test('an empty last chunk is only for an empty file', async () => {
  const secret = await shareKey('no password')
  const key = await fileKey(secret, ID, ['encrypt', 'decrypt'])
  const seal = (counter, last, plain) => {
    const iv = new Uint8Array(12)
    iv[10] = counter
    iv[11] = last
    return crypto.subtle.encrypt({ name: 'AES-GCM', iv }, key, plain)
  }
  const bytes = Buffer.concat([await seal(0, 0, pattern(CHUNK)), await seal(1, 1, new Uint8Array())].map((part) => Buffer.from(part)))
  await assert.rejects(open(new Uint8Array(bytes), key), damaged)
})

test('a body that stops with an error gives no blob and stops the download', async () => {
  const secret = await shareKey('no password')
  const stored = await encrypt(pattern(2 * CHUNK), secret, ID)
  let pulls = 0
  const broken = new ReadableStream({
    pull(controller) {
      const at = pulls++ * 65_536
      if (pulls === 20) controller.error(new TypeError('connection lost'))
      else controller.enqueue(stored.subarray(at, at + 65_536))
    },
  })
  await assert.rejects(decryptBody(broken, await fileKey(secret, ID), { type: '' }), TypeError)

  let cancelled = false
  const bad = new ReadableStream({
    pull(controller) { controller.enqueue(new Uint8Array(STORED)) },
    cancel() { cancelled = true },
  })
  await assert.rejects(decryptBody(bad, await fileKey(secret, ID), { type: '' }), damaged)
  assert.ok(cancelled, 'the rest of a damaged file is not downloaded')
})

test('a wrong password, a changed list and a newer list', async () => {
  const stored = unhex(vectors.list.stored)
  await assert.rejects(openList(stored, await shareKey('no password')), damaged)
  for (const at of [0, 16, stored.length - 1]) {
    const changed = stored.slice()
    changed[at] ^= 1
    await assert.rejects(openList(changed, await shareKey('password')), damaged)
  }
  await assert.rejects(openList(stored.slice(0, 10), await shareKey('password')), damaged)

  const secret = await shareKey('password')
  const seal = async (value) => {
    const edition = new Uint8Array(16)
    const text = new TextEncoder().encode(JSON.stringify(value))
    return new Uint8Array(Buffer.concat([edition, await encrypt(text, secret, 'list.' + hex(edition))]))
  }
  await assert.rejects(openList(await seal({ version: 2 }), secret), { kind: 'version' })
  const item = { kind: 'photo', name: 'a.jpg', width: 3, height: 2, preview: '../../../other' }
  await assert.rejects(openList(await seal({ version: 1, title: 'a', allowsRAW: true, items: [item] }), secret), damaged)
  await assert.rejects(openList(await seal({ version: 1, title: 'a', allowsRAW: true }), secret), damaged)
  // Every item needs a name: the downloads are saved under it.
  const good = { ...item, preview: ID }
  assert.equal((await openList(await seal({ version: 1, items: [good] }), secret)).items.length, 1)
  for (const name of [undefined, null, 7]) {
    await assert.rejects(openList(await seal({ version: 1, items: [good, { ...good, name }] }), secret), damaged)
  }
})

test('the open file', () => {
  const salt = Buffer.alloc(32, 7).toString('base64url')
  const good = { version: 1, salt, needsPassword: true, iterations: 600_000 }
  assert.deepEqual(readOpenFile(good), { salt: new Uint8Array(32).fill(7), needsPassword: true, iterations: 600_000 })
  assert.throws(() => readOpenFile({ ...good, version: 2 }), { kind: 'version' })
  for (const bad of [
    { iterations: 1000 }, { iterations: 1e9 }, { iterations: 'many' }, { salt: 'short' }, { salt: undefined },
    { needsPassword: 'no' }, { version: undefined },
  ]) assert.throws(() => readOpenFile({ ...good, ...bad }), damaged, JSON.stringify(bad))
  assert.throws(() => readOpenFile(null), damaged)
})

// MARK: The link

test('a link that an app changed still opens when it is clear', () => {
  // A key with both special characters.
  const bytes = unhex(vectors.secrets[1].linkKey)
  const key = vectors.secrets[1].fragment
  assert.match(key, /-/)
  const escaped = [...key].map((letter) => '%' + letter.charCodeAt(0).toString(16)).join('')
  const same = [
    key, key + '.', key + ')', key + ']', key + '>', key + '),', key + '%20', key + '%29.', key + '…', key + '”', `"${key}"`,
    key + '\u200b', `%E2%80%8B${key}`, key + '*', `*${key}*`, key + '_', key + '**_', '#' + key, key.replaceAll('-', '%2D'),
    key.replaceAll('-', '%252d'), escaped, `${key.slice(0, 20)}\n ${key.slice(20)}`, `${key.slice(0, 20)}%0D%0A${key.slice(20)}`,
    `${key.slice(0, 20)}\u00ad${key.slice(20)}`, key + '?utm_source=chat', key + '&fbclid=IwAR0abc', key + '%', key + '%20See%20you', `Photos: ${key} and more`,
  ]
  for (const text of same) assert.deepEqual(readLinkKey('#' + text), bytes, text)
})

test('a link that is cut or not clear does not open', () => {
  const key = vectors.secrets[1].fragment
  const other = vectors.secrets[0].fragment
  const wrong = [
    '', '#', '.', key.slice(0, 42), key.slice(1), key.slice(0, 20), key + 'and', key + 'A', `${key}.${other}`, `${key} ${other}`,
    // The last character carries two bits that are always zero.
    key.slice(0, 42) + 'X', key.slice(0, 42) + '-', `${key.slice(0, 20)}/${key.slice(20)}`,
  ]
  for (const text of wrong) assert.equal(readLinkKey('#' + text), null, text)
})
