// The shares that the browser tests open. Swift writes them once into `.shares` (see ShareWebFixtureTests.swift), and
// again when the format or the pictures changed.

import { execFileSync } from 'node:child_process'
import { existsSync, readdirSync, readFileSync, rmSync, statSync } from 'node:fs'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

const tests = fileURLToPath(new URL('../..', import.meta.url))
const packageFolder = join(tests, '../..')
export const bucket = join(tests, 'web-tests/.shares')
export const pageFolder = join(packageFolder, 'Sources/RollShare/Resources')

export default function makeShares() {
  const code = join(packageFolder, 'Sources/RollShare')
  const sources = readdirSync(code).filter((name) => name.endsWith('.swift')).map((name) => join(code, name))
    .concat(join(tests, 'ShareWebFixtureTests.swift'))
  const made = join(bucket, 'shares.json')
  const changed = Math.max(...sources.map((file) => statSync(file).mtimeMs))
  if (existsSync(made) && statSync(made).mtimeMs > changed) return
  rmSync(bucket, { recursive: true, force: true })
  execFileSync('swift', ['test', '--jobs', '3', '--filter', 'ShareWebFixtureTests'], {
    cwd: packageFolder, env: { ...process.env, ROLL_SHARE_WEB: bucket }, stdio: ['ignore', 'ignore', 'inherit'],
  })
}

export const readShares = () => JSON.parse(readFileSync(join(bucket, 'shares.json'), 'utf8'))
