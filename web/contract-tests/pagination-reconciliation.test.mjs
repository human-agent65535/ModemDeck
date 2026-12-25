import assert from 'node:assert/strict'
import test from 'node:test'

import { gateway } from '../src/api/client.ts'
import { ApiError } from '../src/api/types.ts'
import {
  loadMoreRecordingEntries,
  recordingCatalogState,
  refreshRecordingEntries,
  resetRecordingState
} from '../src/state/recording.ts'
import {
  loadMessages,
  loadMoreMessages,
  loadMoreThreads,
  loadThreads,
  messagesFor,
  refreshMessages,
  refreshThreads,
  resetWorkspaceState,
  showSentMessage,
  threadsResource
} from '../src/state/workspace.ts'

const thread = { key: 'thread-1', line_id: 'line-1', peer: '+12025550101' }

// Like the server: 50 rows unless asked for more, and never more than 200 at once.
function pageOf(rows, { cursor, limit = 50 } = {}) {
  const start = cursor ? rows.findIndex(row => row.id === cursor) + 1 : 0
  const items = rows.slice(start, start + Math.min(limit, 200))
  const has_more = start + items.length < rows.length
  return { items, meta: { limit, has_more, next_cursor: has_more ? items.at(-1).id : '' } }
}

const lists = {
  threads: {
    stub: rows => { gateway.listThreads = async query => pageOf(rows(), query) },
    load: () => loadThreads(), more: () => loadMoreThreads(), refresh: () => refreshThreads(),
    shown: () => threadsResource.data
  },
  recordings: {
    stub: rows => { gateway.listRecordings = async query => pageOf(rows(), query) },
    load: () => refreshRecordingEntries(''), more: () => loadMoreRecordingEntries(),
    refresh: () => refreshRecordingEntries(''), shown: () => recordingCatalogState.data
  }
}

for (const [name, list] of Object.entries(lists)) {
  test(`${name}: a change elsewhere keeps the pages that were loaded, shows them as they are now, and fills a list that shrank`, async t => {
    const original = { ...gateway }
    t.after(() => {
      Object.assign(gateway, original)
      resetWorkspaceState()
      resetRecordingState()
    })
    let rows = Array.from({ length: 400 }, (_, index) => {
      const id = String(400 - index)
      return { id, key: id, text: 'before' }
    })
    list.stub(() => rows)
    const ids = () => list.shown().map(row => row.id)

    await list.load()
    assert.equal(ids().length, 50)
    // New rows push old ones to the next page while only one is shown.
    rows = [{ id: '401', key: '401', text: 'new' }, ...rows]
    await list.refresh()
    assert.deepEqual(ids(), rows.slice(0, 50).map(row => row.id))

    for (let page = 1; page < 5; page += 1) await list.more()
    assert.equal(ids().length, 250)
    rows = rows.filter(row => row.id !== '300').map(row => ({ ...row, text: 'after' }))
    for (let change = 0; change < 2; change += 1) {
      await list.refresh()
      assert.deepEqual(ids(), rows.slice(0, 250).map(row => row.id))
      assert.ok(list.shown().every(row => row.text === 'after'))
    }

    await list.more()
    assert.deepEqual(ids(), rows.slice(0, 300).map(row => row.id))

    rows = rows.slice(0, 20)
    await list.refresh()
    assert.deepEqual(ids(), rows.map(row => row.id))

    rows = [...Array.from({ length: 100 }, (_, index) => {
      const id = String(600 - index)
      return { id, key: id, text: 'later' }
    }), ...rows]
    await list.refresh()
    assert.deepEqual(ids(), rows.slice(0, 50).map(row => row.id))
  })
}

// A conversation shows its newest page, oldest message first, and older pages above it.
const messagesFrom = (first, last, text) => Array.from({ length: last - first + 1 }, (_, index) => ({
  id: String(first + index), line_id: thread.line_id, peer: thread.peer, text
}))

/** A server with one conversation of these messages, which may change. */
function serveConversation(t, rows) {
  const original = { ...gateway }
  t.after(() => { Object.assign(gateway, original); resetWorkspaceState() })
  resetWorkspaceState()
  const server = { rows }
  gateway.listThreads = async () => ({ items: [thread], meta: { limit: 50, has_more: false, next_cursor: '' } })
  gateway.listMessages = async ({ cursor, limit = 50, through }) => {
    const place = server.rows.findIndex(row => row.id === (cursor || through))
    if (through && place < 0) throw new ApiError('gone', 404, 'message_not_found')
    const end = cursor ? place : server.rows.length
    const from = Math.max(0, (through ? place : end) - limit)
    return {
      items: server.rows.slice(from, end),
      meta: { limit, has_more: from > 0, next_cursor: from > 0 ? server.rows[from].id : '' }
    }
  }
  /** The first and the last one shown, with none missing between them. */
  server.shown = () => {
    const ids = messagesFor(thread.key).data.map(row => row.id)
    const all = server.rows.map(row => row.id)
    assert.deepEqual(ids, all.slice(all.indexOf(ids[0]), all.indexOf(ids.at(-1)) + 1))
    return [ids[0], ids.at(-1)]
  }
  return server
}

test('messages: a change elsewhere keeps all that was loaded, from the earliest on, shows it as it is now, and adds nothing older', async t => {
  const server = serveConversation(t, messagesFrom(1, 400, 'before'))
  await loadMessages(thread)
  assert.deepEqual(server.shown(), ['351', '400'])
  server.rows = [...server.rows, ...messagesFrom(401, 401, 'new')]
  await refreshMessages(thread)
  assert.deepEqual(server.shown(), ['351', '401'])

  for (let page = 1; page < 5; page += 1) await loadMoreMessages(thread)
  assert.deepEqual(server.shown(), ['151', '401'])
  server.rows = server.rows.map(row => ({ ...row, text: 'after' }))
  for (let change = 0; change < 3; change += 1) await refreshMessages(thread)
  assert.deepEqual(server.shown(), ['151', '401'])
  assert.ok(messagesFor(thread.key).data.every(row => row.text === 'after'))
  await loadMoreMessages(thread)
  assert.deepEqual(server.shown(), ['101', '401'])

  // Deleted elsewhere, and then somebody wrote again, more than once.
  server.rows = messagesFrom(402, 421, 'later')
  await refreshMessages(thread)
  assert.deepEqual(server.shown(), ['402', '421'])
  server.rows = [...server.rows, ...messagesFrom(422, 521, 'later')]
  await refreshMessages(thread)
  assert.deepEqual(server.shown(), ['402', '521'])
})

test('messages: an earlier page that comes during a refresh stays', async t => {
  const server = serveConversation(t, messagesFrom(1, 400, 'before'))
  await loadMessages(thread)
  server.rows = [...server.rows, ...messagesFrom(401, 401, 'new')]
  const { listMessages } = gateway
  let answer
  gateway.listMessages = async query => {
    if (query.through) await new Promise(resolve => { answer = resolve })
    return listMessages(query)
  }
  const refresh = refreshMessages(thread)
  await loadMoreMessages(thread)
  assert.deepEqual(server.shown(), ['301', '400'])
  answer()
  await refresh
  assert.deepEqual(server.shown(), ['301', '401'])
  await loadMoreMessages(thread)
  assert.deepEqual(server.shown(), ['251', '401'], 'and those before it follow')
})

test('messages: a conversation of which only what was just sent is known is read as a whole page', async t => {
  const server = serveConversation(t, messagesFrom(1, 80, 'before'))
  await loadThreads()
  for (const count of [1, 2]) {
    messagesFor(thread.key).data = []
    for (const sent of server.rows.slice(-count)) showSentMessage(sent)
    await refreshMessages(thread)
    assert.deepEqual(server.shown(), ['31', '80'])
  }
})
