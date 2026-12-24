import assert from 'node:assert/strict'
import test from 'node:test'

import {
  gateway,
  rotateAuthenticationRequestScope
} from '../src/api/client.ts'

const emptyContacts = {
  contacts: [],
  meta: { limit: 50, next_cursor: '', has_more: false }
}

test('conditional collection GET reuses only the current authentication memory cache', async () => {
  const originalFetch = globalThis.fetch
  const requests = []

  try {
    globalThis.fetch = async (input, init) => {
      const headers = new Headers(init?.headers)
      requests.push({ input: String(input), headers })
      if (requests.length === 2) {
        assert.equal(headers.get('If-None-Match'), 'W/"contacts-1"')
        return new Response(null, {
          status: 304,
          headers: { ETag: 'W/"contacts-1"' }
        })
      }
      assert.equal(headers.get('If-None-Match'), null)
      return new Response(JSON.stringify(emptyContacts), {
        status: 200,
        headers: {
          'Content-Type': 'application/json',
          ETag: requests.length === 1 ? 'W/"contacts-1"' : 'W/"contacts-2"'
        }
      })
    }

    assert.deepEqual((await gateway.listContacts()).items, [])
    assert.deepEqual((await gateway.listContacts()).items, [])

    rotateAuthenticationRequestScope()
    assert.deepEqual((await gateway.listContacts()).items, [])
    assert.equal(requests.length, 3)
  } finally {
    globalThis.fetch = originalFetch
    rotateAuthenticationRequestScope()
  }
})

test('a tab holds one response per list, however many pages and searches it has seen', async t => {
  const revalidated = []
  t.mock.method(globalThis, 'fetch', async (input, init) => {
    const path = String(input)
    const known = new Headers(init?.headers).get('If-None-Match')
    if (known) revalidated.push(path)
    if (known) return new Response(null, { status: 304 })
    const { meta } = emptyContacts
    return Response.json({ contacts: [], threads: [], meta }, { headers: { ETag: `"${path}"` } })
  })
  t.after(rotateAuthenticationRequestScope)
  await gateway.listThreads()
  for (const q of ['a', 'al', 'ale']) await gateway.listContacts({ q })
  assert.deepEqual(revalidated, [])

  await gateway.listContacts({ q: 'ale' })
  await gateway.listThreads()
  assert.deepEqual(revalidated, ['/api/v1/contacts?q=ale', '/api/v1/messages/threads'])
  await gateway.listContacts({ q: 'a' })
  assert.equal(revalidated.length, 2, 'the response to an earlier search was let go')
})

test('the contact index reuses parsed entries for a 304 and drops them at authentication rotation', async t => {
  const contact = {
    id: 'contact-1', display_name: 'Test contact', revision: 1, preferred_line_id: '', phones: []
  }
  const fetch = t.mock.method(globalThis, 'fetch', async (input, init) => {
    assert.match(String(input), /\/contacts\/index$/)
    if (new Headers(init?.headers).get('If-None-Match') === '"index"') {
      return new Response(null, { status: 304 })
    }
    return Response.json({ contacts: [contact] }, { headers: { ETag: '"index"' } })
  })
  t.after(rotateAuthenticationRequestScope)
  const first = await gateway.listContactIndex()
  assert.deepEqual(first, [contact])
  assert.equal(await gateway.listContactIndex(), first)
  rotateAuthenticationRequestScope()
  const next = await gateway.listContactIndex()
  assert.deepEqual(next, [contact])
  assert.notEqual(next, first)
  assert.equal(fetch.mock.callCount(), 3)
})
