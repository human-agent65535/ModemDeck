import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import test from 'node:test'
import { createContactAvatar } from '../src/utils/contactAvatar.ts'
import { translate } from '../src/i18n/index.ts'

const globalNames = ['createImageBitmap', 'document', 'FileReader', 'URL']

function installBrowser(t, { decode }) {
  const saved = new Map(globalNames.map(name => [name, Object.getOwnPropertyDescriptor(globalThis, name)]))
  t.after(() => {
    for (const [name, descriptor] of saved) {
      if (descriptor) Object.defineProperty(globalThis, name, descriptor)
      else delete globalThis[name]
    }
  })
  const drawn = []
  const bitmaps = []
  const define = (name, value) =>
    Object.defineProperty(globalThis, name, { value, configurable: true, writable: true })

  define('createImageBitmap', async file => {
    const bitmap = await decode(file)
    bitmaps.push(bitmap)
    return bitmap
  })
  define('document', {
    createElement(tag) {
      assert.equal(tag, 'canvas')
      return {
        width: 0,
        height: 0,
        getContext: () => ({
          clearRect() {},
          drawImage: (...args) => drawn.push(args)
        }),
        toBlob: callback => callback(new Blob(['avatar'], { type: 'image/webp' }))
      }
    }
  })
  define('FileReader', class {
    readAsDataURL(blob) {
      blob.arrayBuffer().then(buffer => {
        this.result = `data:${blob.type};base64,${Buffer.from(buffer).toString('base64')}`
        this.onload()
      })
    }
  })
  // The production CSP allows only 'self' and data: images, so a blob: URL must never be used.
  define('URL', class extends URL {
    static createObjectURL() {
      throw new Error('blob: URLs are blocked by img-src')
    }
  })
  return { drawn, bitmaps }
}

test('contact avatars decode the picked file without a blob: URL', async t => {
  const { drawn, bitmaps } = installBrowser(t, {
    decode: async () => ({ width: 800, height: 600, closed: false, close() { this.closed = true } })
  })
  const file = new File(['image bytes'], 'avatar.jpg', { type: 'image/jpeg' })

  const avatar = await createContactAvatar(file)

  assert.match(avatar, /^data:image\/webp;base64,/)
  // The centred square crop of the decoded bitmap is drawn at the first output size.
  assert.deepEqual(drawn[0].slice(1), [100, 0, 600, 600, 0, 0, 384, 384])
  assert.equal(bitmaps[0].closed, true)
})

test('an undecodable avatar file reports that the image could not be read', async t => {
  installBrowser(t, { decode: async () => { throw new DOMException('bad image', 'InvalidStateError') } })
  const file = new File(['not an image'], 'avatar.png', { type: 'image/png' })

  await assert.rejects(createContactAvatar(file), { message: translate('runtime.imageReadFailed') })
})

test('the production CSP still allows the data: avatars the client stores', async () => {
  const nginx = await readFile(new URL('../nginx.conf', import.meta.url), 'utf8')
  const policies = [...nginx.matchAll(/img-src ([^;]+);/g)].map(match => match[1].split(/\s+/))
  assert.ok(policies.length > 0)
  for (const sources of policies) assert.ok(sources.includes('data:'))
})
