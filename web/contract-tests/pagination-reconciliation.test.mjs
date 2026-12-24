import assert from 'node:assert/strict'
import test from 'node:test'

import { gateway } from '../src/api/client.ts'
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
  },
  // A conversation shows its newest page, oldest message first, and older pages above it.
  messages: {
    stub: rows => {
      gateway.listMessages = async query => {
        const page = pageOf(rows(), query)
        return { ...page, items: page.items.toReversed() }
      }
    },
    load: () => loadMessages(thread), more: () => loadMoreMessages(thread),
    refresh: () => refreshMessages(thread), shown: () => messagesFor(thread.key).data.toReversed()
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
