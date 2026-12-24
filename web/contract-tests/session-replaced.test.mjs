import assert from 'node:assert/strict'
import test from 'node:test'
import { gateway } from '../src/api/client.ts'
import { clearSession, login, logout, sessionState } from '../src/state/session.ts'

const json = (status, body) => new Response(JSON.stringify(body), {
  status, headers: { 'Content-Type': 'application/json' }
})

// The browser shares one session cookie between its tabs; each sign-in replaces it.
function signedInServer(t) {
  const original = { fetch: globalThis.fetch, window: globalThis.window, EventSource: globalThis.EventSource }
  const server = { session: undefined, accepted: [], requests: [], reloads: 0 }
  let sessions = 0
  server.signIn = username => {
    sessions += 1
    server.session = {
      authenticated: true, setup_required: false, setup_code_required: false,
      user_id: `user_${username}`, username, role: 'member', csrf_token: `token-${sessions}`,
      ios_pairing_enabled: false, allowed_line_ids: ['line-1'], language: 'en-US'
    }
    return json(200, server.session)
  }
  globalThis.fetch = async (path, init = {}) => {
    const method = init.method || 'GET'
    server.requests.push(`${method} ${path}`)
    if (path === '/api/v1/session' && method === 'POST') return server.signIn(JSON.parse(init.body).username)
    if (path === '/api/v1/session' && method === 'GET') {
      return json(200, server.session || {
        authenticated: false, setup_required: false, setup_code_required: false,
        ios_pairing_enabled: false, language: 'auto'
      })
    }
    if (!server.session) return json(401, { code: 'authentication_required' })
    if (init.headers.get('X-ModemDeck-CSRF') !== server.session.csrf_token) return json(403, { code: 'csrf_failed' })
    server.accepted.push(`${method} ${path} as ${server.session.username}`)
    if (method !== 'DELETE') return json(202, {})
    server.session = undefined
    return new Response(null, { status: 204 })
  }
  globalThis.window = { location: { reload: () => { server.reloads += 1 } } }
  t.after(() => {
    clearSession()
    Object.assign(globalThis, original)
  })
  return server
}

test('a tab keeps working after another tab signed in again', async t => {
  const server = signedInServer(t)
  await login('alice', 'password')
  server.signIn('alice')

  await gateway.callAction('call-1', 'answer')
  assert.deepEqual(server.accepted, ['POST /api/v1/calls/call-1/answer as alice'])

  server.signIn('alice')
  await logout()
  assert.equal(sessionState.status, 'anonymous')
  assert.equal(server.session, undefined)
})

test('a tab never acts as somebody else who signed in in another tab', async t => {
  const server = signedInServer(t)
  await login('alice', 'password')
  server.signIn('bob')

  await assert.rejects(gateway.callAction('call-1', 'answer'), { code: 'csrf_failed' })
  assert.deepEqual(server.accepted, [])
  assert.equal(server.reloads, 1, 'the page starts again as the person who is signed in')
})

test('a request that stays refused is reported', async t => {
  const server = signedInServer(t)
  await login('alice', 'password')
  const { fetch } = globalThis
  globalThis.fetch = async (path, init) =>
    path === '/api/v1/session' ? fetch(path, init) : json(403, { code: 'csrf_failed' })

  await assert.rejects(gateway.callAction('call-1', 'answer'), { code: 'csrf_failed' })
  assert.equal(sessionState.status, 'authenticated')
})

test('a page whose session ended goes to the sign-in page by itself', async t => {
  const server = signedInServer(t)
  const streams = []
  globalThis.EventSource = class {
    static CONNECTING = 0
    static CLOSED = 2
    readyState = 0
    constructor() { streams.push(this) }
    addEventListener() {}
    close() { this.readyState = 2 }
    fail(readyState) {
      this.readyState = readyState
      this.onerror()
    }
  }
  const settle = () => new Promise(resolve => setImmediate(resolve))
  await login('alice', 'password')
  const stop = gateway.subscribeRuntimeEvents({
    onOpen() {}, onHeartbeat() {}, onState() {}, onUpdateOperation() {}, onError() {}
  })
  t.after(stop)

  // A dropped connection is the browser's to restore.
  server.requests.length = 0
  streams[0].fail(EventSource.CONNECTING)
  await settle()
  assert.deepEqual(server.requests, [])

  // A refused stream does not say why, for example when too many tabs are open.
  streams[0].fail(EventSource.CLOSED)
  await settle()
  assert.equal(sessionState.status, 'authenticated')

  server.session = undefined
  streams[0].fail(EventSource.CLOSED)
  await settle()
  assert.equal(sessionState.status, 'anonymous')
  assert.notEqual(sessionState.error, '')
})
