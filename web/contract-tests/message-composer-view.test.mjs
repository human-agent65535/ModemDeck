import assert from 'node:assert/strict'
import test from 'node:test'
import { nextTick } from 'vue'
import { ApiError } from '../src/api/types.ts'
import { messageComposeRoute, messageThreadRoute } from '../src/router/messageRoute.ts'
import { gateway } from '../src/api/client.ts'
import { feedbackState, resetFeedback } from '../src/state/feedback.ts'
import { bootstrapResource, refreshMessages, refreshMessageWorkspace, refreshThreads } from '../src/state/workspace.ts'
import { hasClass, textOf } from './helpers/component-harness.mjs'
import { mountListPage } from './helpers/list-pages.mjs'
import { flushView, mountMessagesView } from './helpers/messages-view.mjs'

const refused = () => new ApiError('network rejected', 422, 'network_rejected')

test('a sent message is shown and scrolled to even if refreshing threads fails', async t => {
  const c = await mountMessagesView(t)
  c.readOlder()
  c.network.failThreads = true
  await c.send('accepted SMS')
  assert.equal(c.viewport.scrollTop, c.viewport.scrollHeight)
  c.sends[0].complete(); await flushView()
  assert.equal(c.input.value, '')
  assert.deepEqual(c.bubbles(), ['older | Delivered', 'accepted SMS | Sent'])
})

test('a thread refresh preserves its reading position and does not reopen the conversation', async t => {
  const c = await mountMessagesView(t)
  c.readOlder()
  const count = c.requests.length
  await refreshThreads(); await flushView()
  assert.equal(c.requests.length, count, 'replacing list objects must not reopen the selected thread')
  assert.equal(c.viewport.scrollTop, 100)
  await refreshMessages(c.threads[0]); await flushView()
  assert.equal(c.viewport.scrollTop, 100, 'background messages preserve a reader’s position')
  c.viewport.scrollTop = 1000; c.state.onMessagesScroll()
  await refreshMessages(c.threads[0]); await flushView()
  assert.equal(c.viewport.scrollTop, 1000)
})

/** As in a browser, nothing scrolls past its end, also when there is less to scroll than before. */
function boundScrolling(viewport) {
  let position = 0
  Object.defineProperty(viewport, 'scrollTop', {
    get: () => position = Math.min(position, viewport.scrollHeight - viewport.clientHeight),
    set: value => { position = value }
  })
}

test('the last message stays in sight while the room for the messages shrinks, unless older ones are read', async t => {
  const c = await mountMessagesView(t)
  const { viewport } = c
  boundScrolling(viewport)
  viewport.scrollTop = viewport.scrollHeight
  c.state.onMessagesScroll()
  assert.equal(viewport.scrollTop, 800)
  await c.resize(120)
  assert.equal(viewport.scrollTop, 880)

  c.readOlder()
  await c.resize(200)
  assert.equal(viewport.scrollTop, 100)
})

test('a letter more in a reply of several lines moves nothing, though the field is measured anew', async t => {
  const c = await mountMessagesView(t)
  const { input, viewport } = c
  boundScrolling(viewport)
  // For as long as the field is measured, the messages have its room as well.
  let height = '120px'
  Object.defineProperty(input.style, 'height', {
    get: () => height,
    set(value) { height = value; viewport.clientHeight = value === 'auto' ? 278 : 200; void viewport.scrollTop }
  })
  viewport.scrollTop = viewport.scrollHeight
  c.state.onMessagesScroll()
  assert.equal(viewport.scrollTop, 800)
  await c.write('a fourth line, and a letter')
  assert.equal(viewport.scrollTop, 800)
  c.state.onMessagesScroll()
  viewport.scrollHeight = 1060
  c.messages.get(c.threads[0].peer).push({ ...c.messages.get(c.threads[0].peer)[0], id: '9', content: 'newer' })
  await refreshMessages(c.threads[0]); await flushView()
  assert.equal(viewport.scrollTop, 860)
})

test('whoever sees the last message because there is more room follows the next, and has read what is there', async t => {
  const c = await mountMessagesView(t)
  const { viewport, threads: [thread] } = c
  const reads = []
  gateway.markThreadRead = async input => { reads.push(input.through_message_id) }
  const receive = async id => {
    viewport.scrollHeight += 60
    Object.assign(thread, {
      last_message_id: id, unread_count: thread.unread_count + 1, first_unread_message_id: thread.first_unread_message_id || id
    })
    c.messages.get(thread.peer).push({ ...c.messages.get(thread.peer)[0], id, direction: 'incoming', content: `text ${id}` })
    await refreshMessageWorkspace('A'); await flushView()
  }
  boundScrolling(viewport)
  viewport.scrollTop = 740
  c.state.onMessagesScroll()
  await receive('11')
  assert.equal(viewport.scrollTop, 740)
  assert.deepEqual(reads, [])

  // A draft of several lines is gone.
  await c.resize(320)
  assert.deepEqual(reads, ['11'])
  await receive('12')
  assert.equal(viewport.scrollTop, 800)
  assert.deepEqual(reads, ['11', '12'])
})

test('a reply belongs to its conversation, and a message that arrives does not move a reader', async t => {
  const c = await mountMessagesView(t)
  await c.send('first')
  await c.write('A draft')
  await c.open('B')
  assert.equal(c.input.value, '')
  await c.write('B draft')
  await c.open('A')
  assert.equal(c.input.value, 'A draft')
  assert.deepEqual(c.bubbles(), ['older | Delivered', 'first | Sending…'])
  c.readOlder()
  c.sends[0].complete(); await flushView()
  assert.equal(c.input.value, 'A draft')
  assert.equal(c.viewport.scrollTop, 100)
  await c.open('B'); assert.equal(c.input.value, 'B draft')
  await c.press('New message')
  await c.press('Cancel new message')
  assert.equal(c.state.selectedKey, 'B')
  assert.equal(c.input.value, 'B draft')
})

test('a conversation opened with Enter takes the focus to its field, and Escape brings it back', async t => {
  const c = await mountMessagesView(t)
  await c.click(c.row('B'))
  assert.ok(c.focused === c.row('B'), 'a click leaves the focus where it is')

  for (const key of ['A', 'B', 'B']) {
    await c.key(c.row(key), 'Enter')
    assert.equal(c.state.selectedKey, key)
    assert.ok(c.focused === c.input, key)
    await c.key(c.input, 'Escape')
    assert.ok(c.focused === c.row(key), key)
  }
})

test('on the home page, too, Enter leads into the field of the conversation it opens', async t => {
  const page = await mountListPage(t, 'dashboard')
  for (const name of ['Alex Rowan', 'Sample Contact']) {
    const [row] = page.nodes(node => hasClass(node, 'list-item--thread') && textOf(node).includes(name))
    for (const listener of row.props.onKeydown) listener({ key: 'Enter', preventDefault() {} })
    await flushView()
    const [field] = page.nodes(node => node.tag === 'textarea')
    assert.ok(field && page.focused === field, name)
  }
})

test('a reply that was only begun shows in the list once its conversation is left', async t => {
  const c = await mountMessagesView(t)
  await c.write('half a sent')
  assert.equal(c.preview('A'), 'older', 'it is being written beside the list')
  await c.open('B')
  assert.match(c.preview('A'), /^Draft:\s*half a sent$/)
  c.unmount(); await c.mount()
  assert.match(c.preview('A'), /^Draft:\s*half a sent$/, 'after another page')

  await c.open('A')
  await c.write('  ')
  await c.open('B')
  assert.equal(c.preview('A'), 'older')
})

test('a message that was not delivered comes before a reply that was only begun', async t => {
  const c = await mountMessagesView(t)
  await c.send('on my way')
  c.sends[0].reject(refused())
  await c.write('half a sent')
  await c.open('B')
  assert.match(c.preview('A'), /^Not delivered\s*on my way$/)
})

test('an unfinished new message stays until it is sent or cancelled', async t => {
  resetFeedback(); t.after(resetFeedback)
  const c = await mountMessagesView(t)
  const [, second] = bootstrapResource.data.lines
  const shown = () => [c.recipient, c.state.selectedLineKey, c.input.value, ...c.bubbles()]
  await c.press('New message')
  await c.address('+12025550189')
  c.state.selectedLineKey = second.id
  c.state.changeSendingLine()
  await c.write('nice to meet you')
  const unfinished = ['+12025550189', second.id, 'nice to meet you']

  c.unmount(); await c.mount()
  assert.deepEqual(shown(), unfinished, 'after another page')
  await c.open('B')
  assert.equal(c.input.value, '')
  await c.press('New message')
  assert.deepEqual(shown(), unfinished, 'after another conversation')

  await c.press('Send')
  c.unmount()
  c.sends[0].reject(refused()); await flushView()
  await c.mount()
  const { peer, line_id } = c.state.selectedThread
  assert.deepEqual([peer, line_id, c.input.value], ['+12025550189', second.id, ''], 'from then on it is in its conversation')
  assert.match(c.bubbles()[0], /^nice to meet you \| Not delivered/)
  await c.press('New message')
  assert.deepEqual([c.recipient, c.input.value, ...c.bubbles()], ['', ''], 'once it was sent')

  await c.address('+12025550188')
  await c.write('never mind')
  await c.press('Cancel new message')
  await c.press('New message')
  assert.deepEqual([c.recipient, c.input.value, ...c.bubbles()], ['', ''], 'once it was cancelled')
})

test('New message is empty while the one before is being sent', async t => {
  resetFeedback(); t.after(resetFeedback)
  const c = await mountMessagesView(t)
  const ways = {
    'at once': async () => {},
    'after another conversation': () => c.open('B'),
    'after another page': async () => { c.unmount(); await c.mount() }
  }
  for (const [index, [when, leave]] of Object.entries(ways).entries()) {
    await c.press('New message')
    await c.address(`+1202555018${index}`)
    await c.send('to the first person')
    await leave()
    await c.press('New message')
    assert.deepEqual([c.recipient, c.input.value, ...c.bubbles()], ['', ''], when)

    await c.address('+12025550177')
    await c.write('to the second person')
    if (when === 'at once') c.sends[index].reject(refused())
    else c.sends[index].complete()
    await flushView()
    assert.deepEqual(
      [c.recipient, c.input.value, ...c.bubbles()], ['+12025550177', 'to the second person'], when
    )
    await c.press('Cancel new message')
  }
  assert.equal(feedbackState.items.length, 1)
  assert.match(feedbackState.items[0].message, /to the first person/)
})

test('what is written after a new message on its way is kept with it', async t => {
  const c = await mountMessagesView(t)
  await c.press('New message')
  await c.address('+12025550189')
  await c.send('on my way')
  await c.write('please open the door')
  c.unmount(); await c.mount()
  assert.deepEqual([c.state.selectedThread.peer, c.input.value], ['+12025550189', 'please open the door'])
  assert.deepEqual(c.bubbles(), ['on my way | Sending…'])
  c.sends[0].complete(); await flushView()
  assert.equal(c.state.selectedThread.peer, '+12025550189')
  assert.equal(c.input.value, 'please open the door')
})

test('new-compose cancellation and browser history never copy text between drafts', async t => {
  const c = await mountMessagesView(t)
  await c.write('A draft')
  await c.press('New message')
  assert.equal(c.state.composingNew, true)
  await c.write('new draft')
  c.router.back(); await flushView()
  assert.equal(c.state.selectedKey, 'A')
  assert.equal(c.input.value, 'A draft')
  c.router.forward(); await flushView()
  assert.equal(c.state.composingNew, true)
  assert.equal(c.input.value, 'new draft')
  await c.press('Cancel new message')
  assert.equal(c.input.value, 'A draft')
})

test('the conversation of a recipient is found however the number is written', async t => {
  const c = await mountMessagesView(t)
  bootstrapResource.data.lines[0].home_country_iso = 'US'
  await c.press('New message')
  const existing = 'View the existing conversation on this line'
  for (const number of ['+12025550101', '+1 (202) 555-0101', '(202) 555-0101']) {
    await c.address(number)
    assert.ok(c.offers(existing), number)
  }
  await c.address('+12025550199')
  assert.ok(!c.offers(existing))
  await c.address('(202) 555-0101')
  c.state.selectedLineKey = bootstrapResource.data.lines[1].id
  c.state.changeSendingLine(); await flushView()
  assert.ok(!c.offers(existing), 'another line has its own conversations')
})

test('a message to a new number opens its conversation while an older list is still loading', async t => {
  const c = await mountMessagesView(t)
  await c.press('New message')
  await c.address('+12025550177')
  await c.send('first SMS')

  // The server read this list before it stored the message.
  const olderList = { items: c.threads.map(thread => ({ ...thread })), meta: c.meta }
  const { listThreads } = gateway
  let answerOlderList
  gateway.listThreads = () => new Promise(resolve => { answerOlderList = () => resolve(olderList) })
  void refreshThreads()
  gateway.listThreads = listThreads
  c.sends[0].complete(); await flushView()
  answerOlderList(); await flushView()

  assert.equal(c.state.composingNew, false)
  assert.equal(c.state.selectedThread.peer, '+12025550177')
  assert.deepEqual(c.bubbles(), ['first SMS | Sent'])
})

test('a new message for another person stays open when the one before arrives', async t => {
  const c = await mountMessagesView(t)
  await c.router.push(messageComposeRoute({ recipient: c.threads[0].peer, name: '', lineKey: '' }))
  await flushView()
  await c.send('body')
  await c.address(c.threads[1].peer)
  await c.write('for somebody else')
  assert.deepEqual(c.bubbles(), [])
  c.sends[0].complete(); await flushView()
  assert.equal(c.recipient, c.threads[1].peer)
  assert.equal(c.input.value, 'for somebody else')
})

test('input typed while post-send navigation waits belongs to the destination draft', async t => {
  const c = await mountMessagesView(t)
  await c.press('New message')
  await c.address(c.threads[0].peer)
  await c.send('first')
  let releaseNavigation
  const stop = c.router.beforeResolve(to => to.params.threadRef
    ? new Promise(resolve => { releaseNavigation = resolve }) : undefined)
  c.sends[0].complete(); await flushView()
  assert.ok(releaseNavigation)
  assert.equal(c.state.selectedKey, 'A')
  await c.write('next, while navigating')
  releaseNavigation(); await flushView()
  assert.equal(c.input.value, 'next, while navigating')
  stop()
})

test('a message that arrives after its new-message page was closed leaves the next one alone', async t => {
  const c = await mountMessagesView(t)
  await c.press('New message')
  await c.address(c.threads[0].peer)
  await c.send('first')
  await c.press('Close')
  await c.press('New message')
  await c.address(c.threads[1].peer)
  await c.write('replacement')
  c.sends[0].complete(); await flushView()
  assert.equal(c.recipient, c.threads[1].peer)
  assert.equal(c.input.value, 'replacement')
})

test('Dashboard conversations keep their drafts and failures apart', async t => {
  const c = await mountMessagesView(t, { embeddedThreadKey: 'A' })
  await c.send('to A')
  await c.write('A draft')
  c.props.embeddedThreadKey = 'B'; await flushView()
  await c.write('B draft')
  c.sends[0].reject(refused()); await flushView()
  assert.equal(c.input.value, 'B draft')
  assert.deepEqual(c.bubbles(), ['older | Delivered'])
  c.props.embeddedThreadKey = 'A'; await flushView()
  assert.equal(c.input.value, 'A draft')
  assert.match(c.bubbles()[1], /^to A \| Not delivered/)
})

test('a new message on the Dashboard hands over its conversation and what is being written', async t => {
  const c = await mountMessagesView(t, { embeddedCompose: true, initialRecipient: '+12025550101' })
  await c.send('first')
  await c.write('next')
  const { input } = c
  assert.deepEqual(c.events, [])
  c.sends[0].complete(); await flushView()
  assert.deepEqual(c.events, [['sent', 'A']])
  Object.assign(c.props, { embeddedCompose: false, embeddedThreadKey: 'A' }); await flushView()
  assert.equal(c.input, input, 'the field somebody is typing in is not replaced')
  assert.equal(c.input.value, 'next')
  assert.deepEqual(c.bubbles(), ['older | Delivered', 'first | Sent'])
})

test('an embedded recipient display-name refresh does not replace an edited draft', async t => {
  const c = await mountMessagesView(t, {
    embeddedCompose: true, initialRecipient: '+12025550101', initialRecipientName: 'Before'
  })
  await c.write('keep this')
  c.props.initialRecipientName = 'After'; await flushView()
  assert.equal(c.input.value, 'keep this')
})

test('an unmounted composer and a late conversation load cannot move the replacement view', async t => {
  const c = await mountMessagesView(t)
  let release
  c.network.loadMessages = () => new Promise(resolve => { release = resolve })
  await c.router.push(messageThreadRoute('B')); await nextTick()
  c.network.loadMessages = null
  await c.open('A'); c.readOlder()
  const { viewport } = c
  release({ items: [], meta: c.meta }); await flushView()
  assert.equal(c.state.selectedKey, 'A')
  assert.equal(viewport.scrollTop, 100)
  await c.send('last')
  viewport.scrollTop = 100
  c.unmount()
  c.sends[0].complete(); await flushView()
  assert.equal(viewport.scrollTop, 100)
  assert.deepEqual(c.events, [])
})
