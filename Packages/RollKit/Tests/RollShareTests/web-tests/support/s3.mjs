// A bucket on this Mac with the part of S3 that the app uses. The app writes to it with its own client; a browser reads
// from it without a key.
//
// It is as strict as a real one: without a key only an object with the ACL "public-read" opens, and nobody can list the
// bucket. It keeps every body that ever arrived, also of deleted objects, to look for names in them.

import { createHash, randomUUID } from 'node:crypto'
import { createServer } from 'node:http'

const escape = (text) => text.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;')

export async function startS3({ bucket, accessKey }) {
  const objects = new Map()
  const uploads = new Map()
  /** @type {{ what: string, body: Buffer }[]} */
  const received = []

  const answer = (response, status, body = '', headers = {}) => {
    response.writeHead(status, { 'Content-Type': 'application/xml', ...headers })
    response.end(body && `<?xml version="1.0" encoding="UTF-8"?>${body}`)
  }
  const refuse = (response, status, code) => answer(response, status, `<Error><Code>${code}</Code></Error>`)
  const etag = (body) => `"${createHash('md5').update(body).digest('hex')}"`

  const list = (response, query) => {
    const prefix = query.get('prefix') ?? '', after = query.get('start-after') ?? ''
    const keys = [...objects.keys()].filter((key) => key.startsWith(prefix) && key > after).sort()
    const end = '<IsTruncated>false</IsTruncated>'
    const each = (tag, more) => keys.map((key) => `<${tag}><Key>${escape(key)}</Key>${more}</${tag}>`).join('')
    if (query.has('versions')) {
      const version = '<VersionId>null</VersionId><IsLatest>true</IsLatest>'
      return answer(response, 200, `<ListVersionsResult>${end}${each('Version', version)}</ListVersionsResult>`)
    }
    if (query.has('uploads')) {
      const open = [...uploads].filter(([, upload]) => upload.key.startsWith(prefix))
        .map(([id, { key }]) => `<Upload><Key>${escape(key)}</Key><UploadId>${id}</UploadId></Upload>`).join('')
      return answer(response, 200, `<ListMultipartUploadsResult>${end}${open}</ListMultipartUploadsResult>`)
    }
    answer(response, 200, `<ListBucketResult>${end}${each('Contents', '<Size>1</Size>')}</ListBucketResult>`)
  }

  const server = createServer(async (request, response) => {
    const url = new URL(request.url, 'http://bucket')
    const [, name, ...rest] = decodeURIComponent(url.pathname).split('/')
    const key = rest.join('/'), query = url.searchParams, { method, headers } = request
    const chunks = []
    for await (const chunk of request) chunks.push(chunk)
    const body = Buffer.concat(chunks)
    if (name !== bucket) return refuse(response, 404, 'NoSuchBucket')

    if (!headers.authorization) {
      const object = objects.get(key)
      if (method !== 'GET' || !object?.isPublic) return refuse(response, 403, 'AccessDenied')
      response.writeHead(200, {
        'Content-Type': object.type, 'Content-Length': object.body.length, 'Cache-Control': object.cache, ETag: etag(object.body),
      })
      return response.end(object.body)
    }
    if (!headers.authorization.includes(`Credential=${accessKey}/`)) return refuse(response, 403, 'InvalidAccessKeyId')
    // Also the addresses and headers: a title in one of them is as bad as in a file.
    received.push({ what: `${method} ${request.url} ${JSON.stringify(headers)}`, body })

    const kind = { type: headers['content-type'], cache: headers['cache-control'], isPublic: headers['x-amz-acl'] === 'public-read' }
    const upload = uploads.get(query.get('uploadId'))
    if (query.has('uploadId') && !upload) return refuse(response, 404, 'NoSuchUpload')
    if (!key && method === 'GET') return list(response, query)
    if (method === 'POST' && query.has('uploads')) {
      const id = randomUUID()
      uploads.set(id, { key, kind, parts: new Map() })
      return answer(response, 200, `<InitiateMultipartUploadResult><UploadId>${id}</UploadId></InitiateMultipartUploadResult>`)
    }
    if (method === 'PUT' && upload) {
      upload.parts.set(Number(query.get('partNumber')), body)
      return answer(response, 200, '', { ETag: etag(body) })
    }
    if (method === 'POST' && upload) {
      const parts = [...upload.parts].sort(([a], [b]) => a - b).map(([, part]) => part)
      objects.set(key, { ...upload.kind, body: Buffer.concat(parts) })
      uploads.delete(query.get('uploadId'))
      return answer(response, 200, `<CompleteMultipartUploadResult><Key>${escape(key)}</Key></CompleteMultipartUploadResult>`)
    }
    if (method === 'PUT' && key) {
      // This would be stored with its frames in it, and the page could not open it.
      if (headers['content-encoding']?.includes('aws-chunked')) return refuse(response, 501, 'NotImplemented')
      objects.set(key, { ...kind, body })
      return answer(response, 200, '', { ETag: etag(body) })
    }
    if (method === 'DELETE' && key) {
      if (upload) uploads.delete(query.get('uploadId'))
      else objects.delete(key)
      return answer(response, 204)
    }
    refuse(response, 501, 'NotImplemented')
  })
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve))
  return {
    endpoint: `http://127.0.0.1:${server.address().port}`, objects, uploads, received,
    close() {
      server.close()
      server.closeAllConnections()
    },
  }
}
