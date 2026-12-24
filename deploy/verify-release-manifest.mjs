// Verifies a published release manifest before install.sh pulls any image.
//
// install.sh runs this with the Node image pinned in the Dockerfile, as
//   node --input-type=module - RELEASE PUBLIC_KEY_PEM URL_TEMPLATE < this file
// It downloads URL_TEMPLATE (with %s replaced by RELEASE) and the detached
// base64 Ed25519 signature at the same URL plus ".sig", verifies the exact
// manifest bytes against the public key from deploy/release-signing-key.pub,
// validates the manifest as the updater does (internal/ota/manifest.go), and
// prints one "component image digest" line per ModemDeck image, then
// "cloudflared version digest" for the connector.

import { createPublicKey, verify } from 'node:crypto'

const maximumManifestBytes = 64 << 10
const maximumSignatureBytes = 1 << 10
const signedManifestSchema = 3
const components = ['api', 'web', 'hardware', 'updater']
const stableTag = /^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$/
const digestPattern = /^sha256:[0-9a-f]{64}$/
const imageTagPattern = /^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$/

function fail(message) {
  process.stderr.write(`release manifest: ${message}\n`)
  process.exit(1)
}

async function download(url, limit) {
  const response = await fetch(url, { redirect: 'follow', signal: AbortSignal.timeout(30_000) })
  if (response.status !== 200) {
    throw new Error(`${url} returned HTTP ${response.status}`)
  }
  const body = Buffer.from(await response.arrayBuffer())
  if (body.length > limit) {
    throw new Error(`${url} exceeds ${limit} bytes`)
  }
  return body
}

function requireExactKeys(value, keys, name) {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) {
    fail(`${name} is not an object`)
  }
  for (const key of Object.keys(value)) {
    if (!keys.includes(key)) {
      fail(`${name} has unknown field ${key}`)
    }
  }
}

const [, , release, publicKeyPem, urlTemplate] = process.argv
if (!stableTag.test(release ?? '')) {
  fail(`release must be a stable vX.Y.Z tag: ${release}`)
}
if (!(urlTemplate ?? '').includes('%s')) {
  fail('the manifest URL template must contain %s')
}

let publicKey
try {
  publicKey = createPublicKey(publicKeyPem)
} catch (error) {
  fail(`release signing key is not a PEM public key: ${error.message}`)
}
if (publicKey.asymmetricKeyType !== 'ed25519') {
  fail('release signing key is not Ed25519')
}

const manifestURL = urlTemplate.replace('%s', release)
let manifestBytes
let signatureText
try {
  manifestBytes = await download(manifestURL, maximumManifestBytes)
  signatureText = (await download(`${manifestURL}.sig`, maximumSignatureBytes)).toString('ascii').trim()
} catch (error) {
  fail(`download failed: ${error.message}`)
}

// The signature covers the exact downloaded bytes and is checked before they
// are parsed.
const signature = Buffer.from(signatureText, 'base64')
if (
  !/^[A-Za-z0-9+/]+={0,2}$/.test(signatureText) ||
  signature.length !== 64 ||
  !verify(null, manifestBytes, publicKey, signature)
) {
  fail(`signature verification failed for ${manifestURL}`)
}

let manifest
try {
  manifest = JSON.parse(manifestBytes.toString('utf8'))
} catch (error) {
  fail(`manifest is not JSON: ${error.message}`)
}
requireExactKeys(manifest, ['schema_version', 'release', 'images', 'digests', 'cloudflared'], 'manifest')
if (manifest.schema_version !== signedManifestSchema) {
  fail(`unsupported schema_version ${manifest.schema_version}`)
}
// A validly signed manifest of another release must not be replayed as this
// one.
if (manifest.release !== release) {
  fail(`manifest is for ${manifest.release}, not ${release}`)
}
requireExactKeys(manifest.images, components, 'images')
requireExactKeys(manifest.digests, components, 'digests')
requireExactKeys(manifest.cloudflared, ['image', 'version', 'digest'], 'cloudflared')
for (const component of components) {
  const image = manifest.images[component]
  if (typeof image !== 'string' || image.trim() === '' || /\s/.test(image)) {
    fail(`invalid ${component} image repository`)
  }
  if (!digestPattern.test(manifest.digests[component] ?? '')) {
    fail(`invalid ${component} image digest`)
  }
}
if (
  manifest.cloudflared.image !== 'cloudflare/cloudflared' ||
  !imageTagPattern.test(manifest.cloudflared.version ?? '') ||
  manifest.cloudflared.version.toLowerCase() === 'latest' ||
  !digestPattern.test(manifest.cloudflared.digest ?? '')
) {
  fail('invalid cloudflared image reference')
}

for (const component of components) {
  process.stdout.write(`${component} ${manifest.images[component]} ${manifest.digests[component]}\n`)
}
process.stdout.write(`cloudflared ${manifest.cloudflared.version} ${manifest.cloudflared.digest}\n`)
