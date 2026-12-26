// Opens a share folder that Swift wrote, with the page's own format code, for ShareInteropTests.swift:
//   node open-share.mjs <folder>   (stdin: {"fragment", "password"})
// Prints, for every file of every item, the SHA-256 of its plaintext and of the same bytes encrypted again in JavaScript.

import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { decryptBody, deriveShareKey, encrypt, fileKey, openList, readLinkKey, readOpenFile, sha256, stream } from './format-tools.mjs'

const folder = process.argv[2]
const { fragment, password = null } = JSON.parse(readFileSync(0, 'utf8'))
const read = (name) => new Uint8Array(readFileSync(join(folder, name)))

const openFile = readOpenFile(JSON.parse(readFileSync(join(folder, 'share.json'), 'utf8')))
if (openFile.needsPassword !== (password !== null)) throw new Error('share.json is wrong about the password')
const shareKey = await deriveShareKey({ ...openFile, linkKey: readLinkKey('#' + fragment), password })
const list = await openList(read('list'), shareKey)

const files = {}
for (const id of list.items.flatMap((item) => [item.preview, item.jpg, item.raw, item.video]).filter(Boolean)) {
  const plain = await decryptBody(stream(read(`files/${id}`)), await fileKey(shareKey, id), { type: '' })
  const bytes = new Uint8Array(await plain.arrayBuffer())
  files[id] = { plain: await sha256(bytes), sealed: await sha256(await encrypt(bytes, shareKey, id)) }
}
console.log(JSON.stringify({ title: list.title, names: list.items.map((item) => item.name), files }))
