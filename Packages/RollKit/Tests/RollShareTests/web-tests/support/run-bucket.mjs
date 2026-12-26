// The bucket of the complete run (scripts/e2e.sh): prints its address, then the names of all its files for each line that it
// reads, and ends when nobody holds its input any more.

import { createInterface } from 'node:readline'
import { startS3 } from './s3.mjs'

const bucket = process.argv[2]
const s3 = await startS3({ bucket, accessKey: 'SHAREKEY' })
console.log(JSON.stringify({ endpoint: s3.endpoint, address: `${s3.endpoint}/${bucket}/` }))
for await (const _ of createInterface({ input: process.stdin })) console.log(JSON.stringify([...s3.objects.keys()]))
s3.close()
