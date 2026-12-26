// A bucket on this Mac: it answers like S3 for public objects. It knows exact names only, ignores what follows a "?",
// has no index pages and no redirects, and says 403 for everything that is not there.
//
//   node support/store.mjs [port]   prints the links of the shares, to look at the page by hand

import { createReadStream, readFileSync, statSync } from 'node:fs'
import { createServer } from 'node:http'
import { extname, join, normalize } from 'node:path'
import { fileURLToPath } from 'node:url'
import makeShares, { bucket, pageFolder, readShares } from './shares.mjs'

/** The bucket has a name in the address, like at a provider with path addresses. */
export const PREFIX = '/album-shares/'

export function startStore(port = 0) {
  const types = JSON.parse(readFileSync(join(bucket, 'types.json'), 'utf8'))
  const server = createServer((request, response) => {
    const path = normalize(decodeURIComponent(request.url.split('?')[0]))
    const name = path.split('/').at(-1)
    // The page comes from the sources (SharePageTests checks that the app has the same bytes).
    const file = name in types ? join(pageFolder, name) : join(bucket, path.slice(PREFIX.length))
    const isObject = path.startsWith(PREFIX + 's/') && statSync(file, { throwIfNoEntry: false })?.isFile()
    if (!isObject || request.method !== 'GET') {
      response.writeHead(403, { 'Content-Type': 'application/xml' })
      return response.end('<Error><Code>AccessDenied</Code></Error>')
    }
    const type = types[name] ?? (extname(name) === '.json' ? 'application/json' : 'application/octet-stream')
    response.writeHead(200, { 'Content-Type': type, 'Content-Length': statSync(file).size })
    createReadStream(file).pipe(response)
  })
  return new Promise((resolve) => server.listen(port, '127.0.0.1', () => {
    resolve({ server, address: `http://127.0.0.1:${server.address().port}${PREFIX}` })
  }))
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  makeShares()
  const { address } = await startStore(Number(process.argv[2] ?? 8790))
  for (const [name, share] of Object.entries(readShares())) {
    console.log(`${name}: ${address}${share.path}#${share.fragment}${share.password ? `  (${share.password})` : ''}`)
  }
}
