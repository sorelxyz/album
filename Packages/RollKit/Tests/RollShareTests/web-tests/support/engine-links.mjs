// Before the tests in `engine/`: starts a bucket on this Mac, lets the real engine of the app make links in it
// (ShareWebTests.swift), and looks through everything that arrived for something that a person could read.

import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { startS3 } from './s3.mjs'

const packageFolder = fileURLToPath(new URL('../../../..', import.meta.url))
export const BUCKET = 'album-shares'

export default async function makeLinks() {
  const s3 = await startS3({ bucket: BUCKET, accessKey: 'SHAREKEY' })
  const folder = mkdtempSync(join(tmpdir(), 'album-links-'))
  const end = () => {
    s3.close()
    rmSync(folder, { recursive: true, force: true })
  }
  try {
    const links = join(folder, 'links.json')
    // Not `execFileSync`: the bucket is in this process and has to answer.
    const swift = spawn('swift', ['test', '--jobs', '3', '--filter', 'ShareWebTests'], {
      cwd: packageFolder, env: { ...process.env, ROLL_SHARE_S3: s3.endpoint, ROLL_SHARE_LINKS: links },
      stdio: ['ignore', 'pipe', 'inherit'],
    })
    let output = ''
    swift.stdout.on('data', (text) => { output += text })
    const code = await new Promise((resolve) => swift.on('close', resolve))
    assert.equal(code, 0, output.slice(-6000))
    const shares = JSON.parse(readFileSync(links, 'utf8'))
    checkBucket(s3, shares)
    process.env.ROLL_SHARE_LINKS = JSON.stringify({ address: `${s3.endpoint}/${BUCKET}/`, shares })
  } catch (error) {
    end()
    throw error
  }
  return end
}

function checkBucket({ objects, uploads, received }, shares) {
  assert.ok(objects.size > 20 && received.length > objects.size, 'the engine did not use this bucket')
  assert.equal(uploads.size, 0, 'an unfinished upload is left')
  for (const [key, { isPublic, cache }] of objects) {
    assert.ok(isPublic, `${key} is not public`)
    assert.equal(cache, key.includes('/files/') ? 'public, max-age=3600' : 'no-cache', key)
  }
  assert.ok(!objects.keys().some((key) => key.includes(shares.stopped.id)), 'a stopped link has files')

  // Also the names in the library, of the deleted photo and of the stopped album.
  const secrets = Object.values(shares).flatMap((share) => [share.title, share.fragment, share.password]).filter(Boolean)
    .concat('Fountain', 'Mistake', 'P1055415', 'P1055416', 'Scooter', 'Evening', 'Secret garden', 'share-secret-key')
  assert.equal(secrets.length, 15)
  for (const { what, body } of received) {
    for (const secret of secrets) {
      assert.ok(!what.includes(secret), 'a request names a secret')
      assert.ok(!body.includes(secret), `a file has a name in it: ${what.split(' ')[1]}`)
    }
    // No picture and no video as it is: JPEG, TIFF and RW2, MP4.
    for (const start of ['ffd8ff', '49492a00', '49495500', '4d4d002a']) {
      assert.ok(!body.subarray(0, 4).toString('hex').startsWith(start), `${what.split(' ')[1]} is not encrypted`)
    }
    assert.notEqual(body.subarray(4, 8).toString('latin1'), 'ftyp')
  }
}
