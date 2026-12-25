import assert from 'node:assert/strict'
import test from 'node:test'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { loadMoreRecordingEntries } from '../src/state/recording.ts'
import { loadMoreCalls, loadMoreContacts, loadMoreThreads } from '../src/state/workspace.ts'
import { flushView } from './helpers/messages-view.mjs'
import { mountListPage } from './helpers/list-pages.mjs'

const demo = createFixtureGateway()
const lists = {
  messages: ['listThreads', loadMoreThreads],
  calls: ['listCalls', loadMoreCalls],
  contacts: ['listContacts', loadMoreContacts],
  recordings: ['listRecordings', loadMoreRecordingEntries]
}

for (const [name, [request, loadMore]] of Object.entries(lists)) {
  test(`${name}: the number beside the title says whether there are more`, async t => {
    const { items } = await demo[request]()
    const view = await mountListPage(t, name, {
      [request]: async (...query) => query.at(-1)?.cursor
        ? { items: items.slice(1), meta: { limit: 1, has_more: false, next_cursor: '' } }
        : { items: items.slice(0, 1), meta: { limit: 1, has_more: true, next_cursor: 'next' } }
    })
    assert.equal(view.count(), '1+')
    await loadMore()
    await flushView()
    assert.equal(view.count(), String(items.length))
  })
}
