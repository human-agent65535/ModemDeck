import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import test from 'node:test'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { parseCallRecord, parseCalls, parseThread } from '../src/api/normalize.ts'
import {
  messageThreadKeyFromReference,
  messageThreadReference,
  visibleMessageThreadKey
} from '../src/router/messageRoute.ts'

test('the visible message thread is derived from the router', () => {
  const threadKey = 'line-main|+12025550103'
  const reference = messageThreadReference(threadKey)

  assert.equal(
    visibleMessageThreadKey({
      name: 'messages',
      params: { threadRef: reference },
      query: {}
    }),
    threadKey
  )
  assert.equal(
    visibleMessageThreadKey({
      name: 'dashboard',
      params: {},
      query: { item: `message:${reference}` }
    }),
    threadKey
  )
  assert.equal(
    visibleMessageThreadKey({ name: 'calls', params: {}, query: {} }),
    ''
  )
  assert.equal(
    visibleMessageThreadKey({
      name: 'dashboard',
      params: {},
      query: { item: 'message:invalid' }
    }),
    ''
  )
})

test('a reused message reference is the last one evicted', () => {
  // Fill the 128-entry store so earlier tests' references do not shift the window.
  for (let index = 0; index < 128; index += 1) messageThreadReference(`eviction|prefill-${index}`)
  const recent = 'eviction|recent'
  const recentReference = messageThreadReference(recent)
  const firstFiller = messageThreadReference('eviction|filler-0')
  for (let index = 1; index < 127; index += 1) messageThreadReference(`eviction|filler-${index}`)

  // Asking again for the oldest reference makes it the newest without changing it.
  assert.equal(messageThreadReference(recent), recentReference)
  messageThreadReference('eviction|newest')

  assert.equal(messageThreadKeyFromReference(recentReference), recent)
  assert.equal(messageThreadKeyFromReference(firstFiller), '')
  assert.notEqual(messageThreadReference('eviction|filler-0'), firstFiller)
})

test('thread parsing preserves stable identity and the latest message cursor', () => {
  const thread = parseThread({
    key: 'backend-thread-key',
    line_id: 'line-main',
    local_phone: '+1 202 555 0101',
    imsi: '001010000000001',
    iccid: '8986012345678900001',
    peer: '+1 202 555 0103',
    contact_id: 'contact-alex',
    last_message_id: 42,
    last_timestamp: '2026-07-24T12:00:00Z',
    unread_count: 1,
    marked_unread: false,
    favorite: true
  })

  assert.equal(thread.key, 'backend-thread-key')
  assert.equal(thread.line_id, 'line-main')
  assert.equal(thread.peer, '+1 202 555 0103')
  assert.equal(thread.contact_id, 'contact-alex')
  assert.equal(thread.last_message_id, '42')
  assert.equal(thread.marked_unread, false)
  assert.equal(thread.favorite, true)
  assert.equal('local_phone' in thread, false)
  assert.equal('imsi' in thread, false)
  assert.equal('iccid' in thread, false)
})

test('a call from a withheld number parses without breaking its call list', () => {
  const withheld = {
    id: 'call-withheld',
    line_id: 'line-main',
    direction: 'incoming',
    remote_number: '',
    started_at: '2026-07-24T12:00:00Z',
    duration_seconds: 0,
    missed: true,
    has_recordings: false
  }
  const page = parseCalls({
    calls: [withheld, { ...withheld, id: 'call-known', remote_number: '+12025550199' }],
    meta: { limit: 50, next_cursor: '', has_more: false }
  })

  assert.deepEqual(page.items.map(call => call.remote_number), ['', '+12025550199'])
  assert.throws(() => parseCallRecord({ ...withheld, remote_number: undefined }), /remote_number/)
})

test('call parsing preserves stable historical line identities', () => {
  const call = parseCallRecord({
    id: 'call-history',
    line_id: 'line-history',
    endpoint_line_id: 'retired-modem',
    local_phone: '+12025550198',
    line_iccid: '8986012345678900001',
    line_imsi: '001010000000001',
    direction: 'outgoing',
    remote_number: '+12025550199',
    started_at: '2026-07-24T12:00:00Z',
    duration_seconds: 4,
    missed: false,
    do_not_disturb: true,
    read: true,
    favorite: true,
    has_recordings: true
  })

  assert.equal(call.line_id, 'line-history')
  assert.equal(call.has_recordings, true)
  assert.equal(call.do_not_disturb, true)
  assert.equal(call.read, true)
  assert.equal(call.favorite, true)
  assert.equal('local_phone' in call, false)
  assert.equal('line_iccid' in call, false)
  assert.equal('line_imsi' in call, false)
  assert.equal('endpoint_line_id' in call, false)
})

test('message queries and reads use only stable line id and peer', async () => {
  const client = await readFile(new URL('../src/api/client.ts', import.meta.url), 'utf8')
  assert.match(
    client,
    /line_id: query\.line_id,[\s\S]*?peer: query\.peer/
  )
  assert.doesNotMatch(client, /local_phone: query\.local_phone|iccid: query\.iccid/)

  const gateway = createFixtureGateway()
  const thread = (await gateway.listThreads()).items.find(
    item => item.contact_name === 'Alex Rowan'
  )
  assert.ok(thread)
  const messages = await gateway.listMessages({
    line_id: thread.line_id,
    peer: thread.peer
  })
  assert.ok(messages.items.length > 0)

  await gateway.markThreadRead({
    line_id: thread.line_id,
    peer: thread.peer
  })
  const updated = (await gateway.listThreads()).items.find(item => item.key === thread.key)
  assert.equal(updated?.unread_count, 0)
})

test('sent messages reconcile against refreshed backend threads without making a key', async () => {
  const workspace = await readFile(
    new URL('../src/state/workspace.ts', import.meta.url),
    'utf8'
  )

  assert.match(workspace, /const threads = await refreshThreads\(\)/)
  assert.match(workspace, /findThreadForSentMessage\(threads \|\| threadsResource\.data/)
  assert.doesNotMatch(workspace, /`\$\{sent\.iccid\}\|\$\{sent\.peer\}`/)
})
