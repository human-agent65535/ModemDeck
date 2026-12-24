// Runs deploy/verify-release-manifest.mjs exactly as install.sh does (script on
// stdin) against a local HTTP server.

import { generateKeyPairSync, sign } from 'node:crypto'
import { spawn } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { createServer } from 'node:http'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..')
const verifier = readFileSync(path.join(repo, 'deploy/verify-release-manifest.mjs'))
const trustedKey = readFileSync(path.join(repo, 'deploy/release-signing-key.pub'), 'utf8')

function fail(message) {
  process.stderr.write(`release-manifest-verifier-test: ${message}\n`)
  process.exit(1)
}

const { privateKey, publicKey } = generateKeyPairSync('ed25519')
const publicKeyPem = publicKey.export({ type: 'spki', format: 'pem' })
const other = generateKeyPairSync('ed25519')
const digest = (fill) => `sha256:${fill.repeat(64)}`

function manifest(overrides = {}) {
  return {
    cloudflared: {
      digest: digest('c'),
      image: 'cloudflare/cloudflared',
      version: '2026.12.0',
    },
    digests: { api: digest('1'), hardware: digest('3'), updater: digest('4'), web: digest('2') },
    images: {
      api: 'ghcr.io/human-agent65535/modemdeck',
      hardware: 'ghcr.io/human-agent65535/modemdeck-hardware',
      updater: 'ghcr.io/human-agent65535/modemdeck-updater',
      web: 'ghcr.io/human-agent65535/modemdeck-web',
    },
    release: 'v1.9.3',
    schema_version: 3,
    ...overrides,
  }
}

// Each release tag in a URL selects one served [manifest bytes, signature].
const releases = new Map()
function publish(tag, body, key = privateKey, signature) {
  const bytes = Buffer.from(typeof body === 'string' ? body : `${JSON.stringify(body, null, 2)}\n`)
  releases.set(tag, [bytes, signature ?? `${sign(null, bytes, key).toString('base64')}\n`])
}

const server = createServer((request, response) => {
  const match = /^\/download\/([^/]+)\/release-manifest\.json(\.sig)?$/.exec(request.url)
  const entry = match && releases.get(match[1])
  if (!entry) {
    response.writeHead(404).end()
    return
  }
  response.writeHead(200).end(match[2] ? entry[1] : entry[0])
})
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve))
const template = `http://127.0.0.1:${server.address().port}/download/%s/release-manifest.json`

// The fixture server shares this event loop, so the verifier runs
// asynchronously.
function verify(release, key = publicKeyPem) {
  return new Promise((resolve) => {
    const child = spawn(process.execPath, ['--input-type=module', '-', release, key, template])
    let stdout = ''
    let stderr = ''
    child.stdout.on('data', (chunk) => { stdout += chunk })
    child.stderr.on('data', (chunk) => { stderr += chunk })
    child.on('close', (status) => resolve({ status, stdout, stderr }))
    child.stdin.end(verifier)
  })
}
async function expectAccepted(release) {
  const result = await verify(release)
  if (result.status !== 0) fail(`${release} was rejected: ${result.stderr}`)
  return result.stdout
}

async function expectRejected(release, reason, key) {
  const result = await verify(release, key)
  if (result.status === 0) fail(`${release} was accepted; expected rejection for ${reason}`)
  if (!result.stderr.includes(reason)) fail(`${release} rejection did not mention "${reason}": ${result.stderr}`)
}

publish('v1.9.3', manifest())
const output = await expectAccepted('v1.9.3')
const expected = [
  `api ghcr.io/human-agent65535/modemdeck ${digest('1')}`,
  `web ghcr.io/human-agent65535/modemdeck-web ${digest('2')}`,
  `hardware ghcr.io/human-agent65535/modemdeck-hardware ${digest('3')}`,
  `updater ghcr.io/human-agent65535/modemdeck-updater ${digest('4')}`,
  `cloudflared 2026.12.0 ${digest('c')}`,
  '',
].join('\n')
if (output !== expected) fail(`unexpected verified output:\n${output}`)

// Tampered bytes, a foreign key, and a malformed signature.
const signed = Buffer.from(`${JSON.stringify(manifest({ release: 'v1.9.4' }), null, 2)}\n`)
const tampered = Buffer.from(signed.toString().replace(digest('1'), digest('9')))
releases.set('v1.9.4', [tampered, `${sign(null, signed, privateKey).toString('base64')}\n`])
await expectRejected('v1.9.4', 'signature verification failed')
publish('v1.9.5', manifest({ release: 'v1.9.5' }), other.privateKey)
await expectRejected('v1.9.5', 'signature verification failed')
publish('v1.9.6', manifest({ release: 'v1.9.6' }), privateKey, 'not-base64!\n')
await expectRejected('v1.9.6', 'signature verification failed')

// A validly signed manifest of another release cannot be replayed.
publish('v1.9.7', manifest({ release: 'v1.9.3' }))
await expectRejected('v1.9.7', 'manifest is for v1.9.3, not v1.9.7')

// Signed but invalid content.
publish('v1.9.8', manifest({ release: 'v1.9.8', schema_version: 2 }))
await expectRejected('v1.9.8', 'unsupported schema_version 2')
publish('v1.9.9', manifest({ release: 'v1.9.9', digests: { api: 'latest', hardware: digest('3'), updater: digest('4'), web: digest('2') } }))
await expectRejected('v1.9.9', 'invalid api image digest')
publish('v1.9.10', manifest({ release: 'v1.9.10', extra: true }))
await expectRejected('v1.9.10', 'manifest has unknown field extra')
publish('v1.9.11', manifest({ release: 'v1.9.11', cloudflared: { digest: digest('c'), image: 'cloudflare/cloudflared', version: 'latest' } }))
await expectRejected('v1.9.11', 'invalid cloudflared image reference')

// Missing assets and bad inputs.
await expectRejected('v1.9.12', 'HTTP 404')
await expectRejected('latest', 'stable vX.Y.Z tag')
await expectRejected('v1.9.3', 'not Ed25519', generateKeyPairSync('rsa', { modulusLength: 2048 }).publicKey.export({ type: 'spki', format: 'pem' }))

// The repository's trusted key is an Ed25519 key the verifier accepts.
publish('v1.9.13', manifest({ release: 'v1.9.13' }))
await expectRejected('v1.9.13', 'signature verification failed', trustedKey)

server.close()
process.stdout.write('release-manifest-verifier-test: ok\n')
