import assert from 'node:assert/strict'
import test from 'node:test'
import { listPages, mountListPage } from './helpers/list-pages.mjs'

const shiftKey = true
const at = index => new Date(Date.parse('2026-10-17T00:00:00Z') - index * 60_000).toISOString()
const page = item => async () => ({
  items: Array.from({ length: 5 }, (_, index) => item(index)), meta: { limit: 50, has_more: false, next_cursor: '' }
})
const line_id = 'line-fixture-main'
const number = index => `+1202555010${index}`
const call = index => ({
  id: `call-${index}`, line_id, direction: 'incoming', remote_number: number(index), started_at: at(index),
  duration_seconds: 5, missed: false, read: true, favorite: false, has_recordings: false
})
const server = {
  listThreads: page(index => ({
    key: `${line_id}|${number(index)}`, line_id, peer: number(index), last_message_id: String(index + 1),
    last_timestamp: at(index), last_content: 'text', unread_count: 0, marked_unread: false, favorite: false
  })),
  listCalls: page(call),
  listContacts: page(index => ({
    id: `contact-${index}`, display_name: `Person ${index}`, revision: 1, favorite: false,
    phones: [{ id: '', label: '', number: number(index), primary: true }]
  })),
  listRecordings: page(index => ({
    id: `recording-${index}`, call_id: `call-${index}`, segment_index: 1, status: 'ready', recorded_at: at(index),
    started_at: at(index), duration_seconds: 5, size_bytes: 5, playable: true, favorite: false, call: call(index)
  }))
}

for (const list of listPages) {
  test(`${list}: Shift selects everything between two rows`, async t => {
    const view = await mountListPage(t, list, server)
    await view.press('Select')
    await view.click(1)
    await view.click(3, { shiftKey })
    assert.deepEqual(view.selected(), [1, 2, 3])
    // From the last one on, in either direction, and with the keyboard as well.
    await view.click(0, { shiftKey })
    assert.deepEqual(view.selected(), [0, 1, 2, 3])
    await view.key(4, ' ', { shiftKey })
    assert.deepEqual(view.selected(), [0, 1, 2, 3, 4])
  })
}

test('Shift begins nothing by itself, nor from a row that is not selected any more', async t => {
  const view = await mountListPage(t, 'messages', server)
  await view.press('Select')
  await view.click(2, { shiftKey })
  assert.deepEqual(view.selected(), [2])
  await view.click(2)
  await view.click(4, { shiftKey })
  assert.deepEqual(view.selected(), [4])

  await view.press('Done')
  await view.press('Select')
  await view.click(0, { shiftKey })
  assert.deepEqual(view.selected(), [0])
})
