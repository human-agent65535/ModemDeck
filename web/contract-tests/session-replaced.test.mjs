import assert from 'node:assert/strict'
import test from 'node:test'
import { gateway } from '../src/api/client.ts'
import {
  messageComposeContextFromReference,
  messageComposeRoute,
  messageThreadKeyFromReference,
  messageThreadRoute
} from '../src/router/messageRoute.ts'
import { confirmationState, requestConfirmation } from '../src/state/confirmation.ts'
import { loadNetworkSelection, networkSelectionResource, scanMobileNetworks } from '../src/state/networkSelection.ts'
import { outgoingIn, sendOutgoing } from '../src/state/outgoingMessages.ts'
import { clearSession, login, logout, sessionState } from '../src/state/session.ts'

const json = (status, body) => new Response(JSON.stringify(body), {
  status, headers: { 'Content-Type': 'application/json' }
})

// The browser shares one session cookie between its tabs; each sign-in replaces it.
function signedInServer(t) {
  const original = { fetch: globalThis.fetch, window: globalThis.window, EventSource: globalThis.EventSource }
  const server = { session: undefined, accepted: [], requests: [], reloads: 0, stored: new Map() }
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
  globalThis.window = {
    location: { reload: () => { server.reloads += 1 } },
    sessionStorage: {
      getItem: key => server.stored.get(key) ?? null,
      setItem: (key, value) => server.stored.set(key, value),
      removeItem: key => server.stored.delete(key)
    }
  }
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

// Whom Alice writes to: the address holds only references to these.
function openConversations() {
  const { compose } = messageComposeRoute({
    recipient: '+12025550188', name: 'Dr. Example', lineKey: 'line-1'
  }).query
  const { threadRef } = messageThreadRoute('line-1|+12025550177').params
  return () => [messageComposeContextFromReference(compose), messageThreadKeyFromReference(threadRef)]
}

test('a tab never acts as somebody else who signed in in another tab', async t => {
  const server = signedInServer(t)
  await login('alice', 'password')
  const conversations = openConversations()
  server.signIn('bob')

  await assert.rejects(gateway.callAction('call-1', 'answer'), { code: 'csrf_failed' })
  assert.deepEqual(server.accepted, [])
  assert.equal(server.reloads, 1, 'the page starts again as the person who is signed in')
  assert.deepEqual(conversations(), [undefined, ''])
  assert.equal(server.stored.size, 0, 'the page finds nothing of Alice when it starts again')

  // A browser can keep the page from starting again.
  assert.equal(sessionState.userID, '')
  await assert.rejects(gateway.callAction('call-1', 'answer'))
  assert.deepEqual(server.accepted, [])
})

test('a tab that starts again belongs to the person who is signed in then', async t => {
  const server = signedInServer(t)
  await login('alice', 'password')
  const { compose } = messageComposeRoute({ recipient: '+12025550188', name: 'Dr. Example', lineKey: 'line-1' }).query
  const left = new Map(server.stored)
  assert.equal(left.size, 1)
  const startAgain = async username => {
    clearSession()
    server.stored = new Map(left)
    await login(username, 'password')
    const page = await import(`../src/router/messageRoute.ts?started=${username}`)
    return page.messageComposeContextFromReference(compose)
  }

  assert.deepEqual(await startAgain('alice'), { recipient: '+12025550188', name: 'Dr. Example', lineKey: 'line-1' })
  assert.equal(await startAgain('bob'), undefined)
  assert.equal(server.stored.size, 0)
})

test('the next person at a tab gets nothing of the one who signed out', async t => {
  const server = signedInServer(t)
  await login('alice', 'password')
  const conversations = openConversations()
  const deletion = requestConfirmation({ title: 'Delete 3 calls?' })
  assert.deepEqual(conversations(), [
    { recipient: '+12025550188', name: 'Dr. Example', lineKey: 'line-1' }, 'line-1|+12025550177'
  ])
  await logout()
  await login('bob', 'password')

  assert.deepEqual(conversations(), [undefined, ''])
  assert.equal(server.stored.size, 0)
  assert.equal(confirmationState.request, null)
  assert.equal(await deletion, false)
})

test('what somebody could not send stays in the tab, but for nobody else', async t => {
  const server = signedInServer(t)
  const settle = () => new Promise(resolve => setImmediate(resolve))
  const unsent = () => outgoingIn('line-1|+12025550188').map(message => [message.input.content, message.state])
  const loadAgainAs = async username => {
    const left = new Map(server.stored)
    clearSession()
    await settle()
    server.stored = left
    await login(username, 'password')
  }
  const ends = {
    'signing out': logout,
    'a session that has ended': async () => { server.session = undefined; await gateway.callAction('call-1', 'answer').catch(() => {}) },
    'somebody else in another tab': async () => { server.signIn('bob'); await gateway.callAction('call-1', 'answer').catch(() => {}) },
    'somebody else when the page is loaded again': () => loadAgainAs('bob')
  }
  for (const [end, leave] of Object.entries(ends)) {
    await login('alice', 'password')
    // This server does not know what a message is.
    sendOutgoing({ line_id: 'line-1', to: '+12025550188', content: 'meet me at noon' })
    await settle()
    await loadAgainAs('alice')
    assert.deepEqual(unsent(), [['meet me at noon', 'unconfirmed']], end)
    await leave()
    await settle()
    assert.deepEqual(unsent(), [], end)
    assert.equal(server.stored.size, 0, end)
  }
})

test('the next person at a tab does not see what the one before chose or searched for on a line', async t => {
  signedInServer(t)
  await login('alice', 'password')
  const original = { ...gateway }
  t.after(() => Object.assign(gateway, original))
  gateway.getNetworkSelection = async line_id => ({ line_id, mode: 'manual', operator_code: '44010', revision: 1, applied: true })
  gateway.scanMobileNetworks = async line_id => ({ line_id, networks: [{ operator_code: '44010', status: 'available' }] })
  await loadNetworkSelection('line-1')
  await scanMobileNetworks('line-1')
  let fail
  gateway.scanMobileNetworks = () => new Promise((_, reject) => { fail = reject })
  const search = scanMobileNetworks('line-2')
  assert.equal(networkSelectionResource('line-1').scan.networks.length, 1)

  await logout()
  fail(new Error('aborted'))
  await search
  await login('bob', 'password')
  for (const line of ['line-1', 'line-2']) {
    const { policyStatus, policy, scanStatus, scan, scanError } = networkSelectionResource(line)
    assert.deepEqual([policyStatus, policy, scanStatus, scan, scanError], ['idle', null, 'idle', null, ''], line)
  }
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
  assert.equal(sessionState.expired, true)
})
