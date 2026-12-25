import assert from 'node:assert/strict'
import test from 'node:test'
import { gateway } from '../src/api/client.ts'
import {
  markThreadRead, markThreadsRead, messagesFor, refreshMessageWorkspace, refreshThreads, threadsResource
} from '../src/state/workspace.ts'
import { flushView, mountMessagesView } from './helpers/messages-view.mjs'

function receive(view, index, id) {
  const thread = view.threads[index]
  Object.assign(thread, {
    last_message_id: id, last_content: `text ${id}`, unread_count: thread.unread_count + 1,
    first_unread_message_id: thread.first_unread_message_id || id
  })
  view.messages.get(thread.peer).push({
    id, line_id: thread.line_id, peer: thread.peer, direction: 'incoming',
    content: `text ${id}`, timestamp: '2026-10-18T00:00:00Z'
  })
}

const unreadCount = key => threadsResource.data.find(thread => thread.key === key).unread_count

test('an open conversation acknowledges a new message only once it shows it', async t => {
  const view = await mountMessagesView(t)
  const reads = []
  gateway.markThreadRead = async input => { reads.push(input) }
  view.viewport.scrollTop = 800
  view.state.onMessagesScroll()

  let finishLoading
  view.network.loadMessages = () => new Promise(resolve => { finishLoading = resolve })
  receive(view, 0, '11')
  const refresh = refreshMessageWorkspace('A')
  await flushView()
  view.state.onMessagesScroll()
  await flushView()
  assert.deepEqual(messagesFor('A').data.map(message => message.id), ['1'])
  assert.deepEqual(reads, [])
  assert.equal(unreadCount('A'), 1)

  finishLoading({ items: view.messages.get(view.threads[0].peer), meta: view.meta })
  await refresh
  await flushView()
  const { line_id, peer } = view.threads[0]
  assert.deepEqual(reads, [{ line_id, peer, through_message_id: '11' }])
  assert.equal(unreadCount('A'), 0)
})

test('an opened conversation shows its end before it counts as read', async t => {
  const view = await mountMessagesView(t)
  const reads = []
  gateway.markThreadRead = async input => {
    reads.push([input.through_message_id, view.viewport.scrollTop, view.bubbles().at(-1)])
  }
  receive(view, 1, '10')
  await refreshThreads()
  await view.open('B')
  assert.deepEqual(reads, [['10', view.viewport.scrollHeight, 'text 10']])

  await view.open('A')
  Object.assign(view.threads[1], { unread_count: 0, first_unread_message_id: undefined })
  receive(view, 1, '11')
  await refreshThreads()
  let finishLoading
  view.network.loadMessages = () => new Promise(resolve => { finishLoading = resolve })
  await view.open('B')
  assert.deepEqual(
    [view.bubbles().at(-1), view.viewport.scrollTop], ['text 10', view.viewport.scrollHeight],
    'what is known shows at once'
  )
  assert.equal(reads.length, 1)
  finishLoading({ items: view.messages.get(view.threads[1].peer), meta: view.meta }); await flushView()
  assert.deepEqual(reads[1], ['11', view.viewport.scrollHeight, 'text 11'])
})

test('looking for unread conversations reads none of them', async t => {
  const view = await mountMessagesView(t)
  const reads = []
  gateway.markThreadRead = async input => { reads.push(input) }
  await view.router.push('/messages')
  receive(view, 1, '10')
  await refreshThreads()
  await view.press('Unread')
  assert.deepEqual(Array.from(view.state.filteredThreads, thread => thread.key), ['B'])
  assert.deepEqual(reads, [])
})

test('a conversation read under the unread filter stays listed until the filter changes', async t => {
  const view = await mountMessagesView(t)
  const listed = () => Array.from(view.state.filteredThreads, thread => thread.key)
  receive(view, 1, '10')
  receive(view, 0, '11')
  await refreshThreads()
  view.state.setMessageFilter('unread')
  await flushView()
  assert.deepEqual(listed(), ['A', 'B'])

  view.state.chooseThread('B')
  await flushView()
  assert.equal(view.router.currentRoute.value.query.filter, 'unread')
  assert.equal(unreadCount('B'), 0)
  await view.state.toggleThreadRead(threadsResource.data[0])
  assert.equal(unreadCount('A'), 0)
  assert.deepEqual(listed(), ['A', 'B'])

  view.state.setMessageFilter('all')
  await flushView()
  view.state.setMessageFilter('unread')
  await flushView()
  assert.deepEqual(listed(), [])
})

for (const [name, markRead] of [
  ['one conversation', () => markThreadRead(threadsResource.data[1])],
  ['selected conversations', () => markThreadsRead([threadsResource.data[1]])]
]) {
  test(`marking ${name} read keeps a message that arrived in the meantime unread`, async t => {
    const view = await mountMessagesView(t)
    let finishRequest
    gateway.markThreadRead = gateway.updateMessageThreads =
      () => new Promise(resolve => { finishRequest = resolve })
    receive(view, 1, '10')
    await refreshThreads()

    const marking = markRead()
    await flushView()
    Object.assign(view.threads[1], { unread_count: 0, first_unread_message_id: undefined })
    receive(view, 1, '11')
    await refreshThreads()
    finishRequest()
    await marking

    assert.equal(unreadCount('B'), 1)
  })
}
