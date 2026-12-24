import assert from 'node:assert/strict'
import test from 'node:test'
import { nextTick } from 'vue'
import { ApiError } from '../src/api/types.ts'
import { translate } from '../src/i18n/index.ts'
import { messageComposeRoute, messageThreadRoute } from '../src/router/messageRoute.ts'
import { gateway } from '../src/api/client.ts'
import { feedbackState, resetFeedback } from '../src/state/feedback.ts'
import { login, logout } from '../src/state/session.ts'
import { bootstrapResource, messagesFor, refreshContactIndex, refreshMessageWorkspace, refreshThreads, refreshMessages } from '../src/state/workspace.ts'
import { flushView, mountMessagesView } from './helpers/messages-view.mjs'

for (const preferred of ['original SIM', 'second SIM']) {
  test(`an unedited retry replays the entire SMS after the contact index selects the ${preferred}`, async t => {
    const c = await mountMessagesView(t, { embeddedCompose: true })
    const [original, second] = bootstrapResource.data.lines
    original.home_country_iso = 'US'
    const preferredLine = preferred === 'original SIM' ? original : second
    c.state.editRecipient('2025550189')
    c.state.draft = 'keep this SMS'
    const first = c.state.submit()
    const input = c.sends[0].input
    assert.equal(input.to, '2025550189')
    assert.equal(input.line_id, original.id)
    assert.ok(input.request_id)
    c.sends[0].reject(new ApiError('unavailable', 503))
    await first

    gateway.listContactIndex = async () => [{
      id: 'contact', display_name: 'Recipient', revision: 1, preferred_line_id: preferredLine.id,
      phones: [{ number: '2025550189', normalized_number: '+12025550189' }]
    }]
    await refreshContactIndex()
    await flushView()
    const replay = c.state.submit()
    assert.deepEqual(c.sends[1].input, input)
    c.sends[1].reject(new ApiError('unavailable', 503))
    await replay

    c.state.draft = 'edited SMS'
    const edited = c.state.submit()
    assert.equal(c.sends[2].input.line_id, preferredLine.id)
    assert.equal(c.sends[2].input.to, '+12025550189')
    assert.notEqual(c.sends[2].input.request_id, input.request_id)
    c.sends[2].complete()
    await edited
  })
}

test('a normal send clears and positions its message even if refreshing threads fails', async t => {
  const c = await mountMessagesView(t)
  c.readOlder()
  c.network.failThreads = true
  c.state.draft = 'accepted SMS'
  const pending = c.state.submit()
  c.sends[0].complete()
  await pending; await flushView()
  assert.equal(c.state.draft, '')
  assert.equal(c.state.sending, false)
  assert.equal(c.state.sendError, '')
  assert.equal(messagesFor('A').data.at(-1).content, 'accepted SMS')
  assert.equal(c.viewport.scrollTop, c.viewport.scrollHeight)
})

test('a replay confirmed as not sent automatically resends the same draft once under a new ID', async t => {
  const c = await mountMessagesView(t)
  c.state.draft = 'resend this SMS'
  const first = c.state.submit()
  c.sends[0].reject(new ApiError('agent unavailable', 503, 'communications_unavailable'))
  await first

  const replay = c.state.submit()
  assert.equal(c.sends[1].input.request_id, c.sends[0].input.request_id)
  c.sends[1].reject(new ApiError('not sent', 409, 'request_failed'))
  await flushView()
  assert.equal(c.sends.length, 3)
  assert.notEqual(c.sends[2].input.request_id, c.sends[1].input.request_id)
  assert.deepEqual(c.sends[2].input, { ...c.sends[1].input, request_id: c.sends[2].input.request_id })
  c.sends[2].complete()
  await replay
  assert.equal(c.state.draft, '')
})

test('an automatic resend stops after one attempt and releases a second confirmed failure', async t => {
  const c = await mountMessagesView(t)
  c.state.draft = 'one automatic resend'
  const first = c.state.submit()
  const failure = new ApiError('not sent', 409, 'request_failed')
  c.sends[0].reject(failure)
  await flushView()
  assert.equal(c.sends.length, 2)
  c.sends[1].reject(failure)
  await first
  assert.equal(c.sends.length, 2)
  assert.equal(c.state.draft, 'one automatic resend')
  assert.equal(c.state.sendError, translate('messages.sendFailed'))

  const manual = c.state.submit()
  assert.notEqual(c.sends[2].input.request_id, c.sends[1].input.request_id)
  c.sends[2].complete()
  await manual
})

test('repeating a send that had arrived does not show the old text over a newer reply', async t => {
  const c = await mountMessagesView(t)
  c.state.draft = 'my question'
  const first = c.state.submit()
  c.sends[0].reject(new ApiError('unavailable', 503))
  await first

  // The server had sent and stored it, and the reply came in before the person tried again.
  const { line_id, peer } = c.threads[0]
  const question = {
    id: '10', line_id, peer, direction: 'outgoing', content: 'my question', timestamp: '2026-10-18T00:00:00Z'
  }
  const reply = { ...question, id: '12', direction: 'incoming', content: 'the reply', timestamp: '2026-10-18T00:05:00Z' }
  c.messages.set(peer, [question, reply])
  Object.assign(c.threads[0], {
    last_message_id: reply.id, last_content: reply.content, last_timestamp: reply.timestamp
  })
  await refreshMessageWorkspace('A')
  gateway.sendMessage = async () => question
  await c.state.submit(); await flushView()

  assert.equal(c.state.draft, '')
  const [row] = c.state.filteredThreads
  assert.deepEqual([row.last_content, row.last_timestamp], [reply.content, reply.timestamp])
  assert.deepEqual(messagesFor('A').data.map(message => message.content), ['my question', 'the reply'])
})

test('only pending or indeterminate SMS conflicts show that the message was already submitted', async t => {
  const c = await mountMessagesView(t)
  c.state.draft = 'keep this draft'
  const alreadySubmitted = translate('messages.sendAlreadySubmitted')
  for (const [index, code] of ['request_pending', 'request_indeterminate', 'conflict'].entries()) {
    const pending = c.state.submit()
    assert.equal(c.sends[index].input.request_id, c.sends[0].input.request_id)
    c.sends[index].reject(new ApiError('conflict', 409, code))
    await pending
    assert.equal(c.sends.length, index + 1)
    assert.equal(c.state.sendError, code === 'conflict' ? translate('errors.operation_conflict') : alreadySubmitted)
  }
})

test('a line missing after an uncertain send shows the error and preserves the request ID', async t => {
  const c = await mountMessagesView(t)
  c.state.draft = 'still awaiting confirmation'
  const first = c.state.submit()
  const requestID = c.sends[0].input.request_id
  c.sends[0].reject(new ApiError('agent unavailable', 503, 'communications_unavailable'))
  await first

  const replay = c.state.submit()
  assert.equal(c.sends[1].input.request_id, requestID)
  c.sends[1].reject(new ApiError('line missing', 404, 'not_found'))
  await replay
  assert.equal(c.sends.length, 2)
  assert.equal(c.state.sendError, translate('errors.not_found'))

  const restored = c.state.submit()
  assert.equal(c.sends[2].input.request_id, requestID)
  c.sends[2].reject(new ApiError('outcome unknown', 409, 'request_indeterminate'))
  await restored
  assert.equal(c.sends.length, 3)
  assert.equal(c.state.sendError, translate('messages.sendAlreadySubmitted'))
})

test('a first send refused because the line is missing releases its request ID', async t => {
  const c = await mountMessagesView(t)
  c.state.draft = 'line will return'
  const first = c.state.submit()
  c.sends[0].reject(new ApiError('line missing', 404, 'not_found'))
  await first
  assert.equal(c.sends.length, 1)
  assert.equal(c.state.sendError, translate('errors.not_found'))

  const retry = c.state.submit()
  assert.notEqual(c.sends[1].input.request_id, c.sends[0].input.request_id)
  c.sends[1].complete()
  await retry
  assert.equal(c.state.draft, '')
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

test('A sends, navigates to B and back before success: no old draft and no forced scroll', async t => {
  const c = await mountMessagesView(t)
  c.state.draft = 'first'
  const pending = c.state.submit()
  await c.open('B')
  c.state.draft = 'B draft'
  await c.open('A')
  assert.equal(c.state.draft, 'first')
  c.readOlder()
  c.sends[0].complete()
  await pending; await flushView()
  assert.equal(c.state.draft, '')
  assert.equal(c.viewport.scrollTop, 100)
  await c.open('B'); assert.equal(c.state.draft, 'B draft')
  await c.open('A'); assert.equal(c.state.draft, '')
  c.state.startMessage(); await flushView()
  c.state.backToList(); await flushView()
  assert.equal(c.state.selectedKey, 'A')
  assert.equal(c.state.draft, '')
})

test('a newer draft survives send completion after a round trip, including edit then undo', async t => {
  const c = await mountMessagesView(t)
  for (const replacement of ['newer', 'first']) {
    c.state.draft = 'first'
    const pending = c.state.submit()
    await c.open('B'); await c.open('A')
    c.state.draft = 'temporary edit'; c.state.draft = replacement
    c.readOlder()
    c.sends.at(-1).complete()
    await pending; await flushView()
    assert.equal(c.state.draft, replacement)
    assert.equal(c.viewport.scrollTop, 100)
  }
})

test('a failed A send cannot surface in B, and its unedited A draft remains retryable', async t => {
  const c = await mountMessagesView(t)
  c.state.draft = 'first'
  const pending = c.state.submit()
  await c.open('B'); c.state.draft = 'B draft'
  c.sends[0].reject(new Error('synthetic send failure'))
  await pending; await flushView()
  assert.equal(c.state.sendError, '')
  assert.equal(c.state.draft, 'B draft')
  await c.open('A')
  assert.equal(c.state.draft, 'first')
  assert.ok(c.state.sendError)
  c.state.draft = 'edited'
  assert.equal(c.state.sendError, '')
})

test('an unfinished new message stays until it is sent or cancelled', async t => {
  resetFeedback(); t.after(resetFeedback)
  const c = await mountMessagesView(t)
  const [, second] = bootstrapResource.data.lines
  const shown = () => [c.state.composingNew, c.state.newRecipient, c.state.selectedLineKey, c.state.draft]
  c.state.startMessage(); await flushView()
  c.state.editRecipient('+12025550189')
  c.state.selectedLineKey = second.id
  c.state.changeSendingLine()
  c.state.draft = 'nice to meet you'; await flushView()
  const unfinished = [true, '+12025550189', second.id, 'nice to meet you']

  c.unmount(); await c.mount()
  assert.deepEqual(shown(), unfinished, 'after another page')
  await c.open('B')
  assert.equal(c.state.draft, '')
  c.state.startMessage(); await flushView()
  assert.deepEqual(shown(), unfinished, 'after another conversation')

  const failing = c.state.submit()
  c.unmount()
  c.sends[0].reject(new ApiError('line missing', 404, 'not_found'))
  await failing
  await c.mount()
  assert.deepEqual(shown(), unfinished, 'after a failure on another page')
  assert.ok(c.state.sendError)

  const sending = c.state.submit()
  c.unmount()
  c.sends[1].complete()
  await sending
  await c.mount()
  assert.deepEqual([c.state.newRecipient, c.state.draft], ['', ''], 'once it was sent')

  c.state.editRecipient('+12025550189')
  c.state.draft = 'never mind'; await flushView()
  c.state.backToList(); await flushView()
  c.state.startMessage(); await flushView()
  assert.deepEqual([c.state.newRecipient, c.state.draft], ['', ''], 'once it was cancelled')
})

test('New message is empty while the one before is being sent', async t => {
  resetFeedback(); t.after(resetFeedback)
  const c = await mountMessagesView(t)
  const shown = () => [c.state.composingNew, c.state.newRecipient, c.state.draft, c.state.sendError]
  const ways = {
    'at once': async () => {},
    'after another conversation': () => c.open('B'),
    'after another page': async () => { c.unmount(); await c.mount() }
  }
  for (const [index, [when, leave]] of Object.entries(ways).entries()) {
    c.state.startMessage(); await flushView()
    c.state.editRecipient('+12025550189')
    c.state.draft = 'to the first person'; await flushView()
    const sending = c.state.submit()
    await leave()
    c.state.startMessage(); await flushView()
    assert.deepEqual(shown(), [true, '', '', ''], when)

    c.state.editRecipient('+12025550177')
    c.state.draft = 'to the second person'; await flushView()
    if (when === 'at once') c.sends[index].reject(new ApiError('line missing', 404, 'not_found'))
    else c.sends[index].complete()
    await sending; await flushView()
    assert.deepEqual(shown(), [true, '+12025550177', 'to the second person', ''], when)
    c.state.backToList(); await flushView()
  }
  assert.equal(feedbackState.items.length, 1)
  assert.match(feedbackState.items[0].message, /to the first person/)
})

test('a message is sent at once while another one is still being sent', async t => {
  const c = await mountMessagesView(t)
  c.state.draft = 'to A'
  const first = c.state.submit()
  await c.open('B')
  assert.equal(c.state.sending, false)
  c.state.draft = 'to B'
  const second = c.state.submit()
  c.state.startMessage(); await flushView()
  c.state.editRecipient('+12025550189')
  c.state.draft = 'to somebody new'; await flushView()
  const third = c.state.submit()
  assert.deepEqual(c.sends.map(send => [send.input.to, send.input.content]), [
    ['+12025550101', 'to A'], ['+12025550102', 'to B'], ['+12025550189', 'to somebody new']
  ])

  c.sends[1].complete(); await second
  await c.open('B')
  assert.deepEqual([c.state.draft, c.state.sending], ['', false])
  await c.open('A')
  assert.deepEqual([c.state.draft, c.state.sending], ['to A', true])
  await c.state.submit()
  assert.equal(c.sends.length, 3, 'the same message is not sent twice')
  c.sends[0].reject(new Error('synthetic send failure')); await first
  assert.deepEqual([c.state.draft, c.state.sending], ['to A', false])
  assert.ok(c.state.sendError)
  c.sends[2].complete(); await third
})

test('text written over a new message on its way is kept', async t => {
  const c = await mountMessagesView(t)
  c.state.startMessage(); await flushView()
  c.state.editRecipient('+12025550189')
  c.state.draft = 'on my way'; await flushView()
  const sending = c.state.submit()
  c.state.draft = 'please open the door'
  c.unmount(); await c.mount()
  c.state.startMessage(); await flushView()
  assert.deepEqual([c.state.newRecipient, c.state.draft], ['+12025550189', 'please open the door'])
  c.sends[0].complete(); await sending; await flushView()
  assert.deepEqual([c.state.newRecipient, c.state.draft], ['+12025550189', 'please open the door'])
})

test('new-compose cancellation and browser history never copy text between drafts', async t => {
  const c = await mountMessagesView(t)
  c.state.draft = 'A draft'
  c.state.startMessage(); await flushView()
  assert.equal(c.state.composingNew, true)
  c.state.draft = 'new draft'
  c.router.back(); await flushView()
  assert.equal(c.state.selectedKey, 'A')
  assert.equal(c.state.draft, 'A draft')
  c.router.forward(); await flushView()
  assert.equal(c.state.composingNew, true)
  assert.equal(c.state.draft, 'new draft')
  c.state.backToList(); await flushView()
  assert.equal(c.state.draft, 'A draft')
})

test('a successful new send navigates to its conversation without reusing the composer draft', async t => {
  const c = await mountMessagesView(t)
  c.state.startMessage(); await flushView()
  c.state.editRecipient(c.threads[0].peer)
  c.state.draft = 'new SMS'
  await flushView()
  const pending = c.state.submit()
  c.sends[0].complete()
  await pending; await flushView()
  assert.equal(c.state.selectedKey, 'A')
  assert.equal(c.state.composingNew, false)
  assert.equal(c.state.draft, '')
  assert.equal(c.viewport.scrollTop, 1000)
})

test('a message to a new number opens its conversation while an older list is still loading', async t => {
  const c = await mountMessagesView(t)
  c.state.startMessage(); await flushView()
  c.state.editRecipient('+12025550177')
  c.state.draft = 'first SMS'; await flushView()
  const sending = c.state.submit()

  // The server read this list before it stored the message.
  const olderList = { items: c.threads.map(thread => ({ ...thread })), meta: c.meta }
  const { listThreads } = gateway
  let answerOlderList
  gateway.listThreads = () => new Promise(resolve => { answerOlderList = () => resolve(olderList) })
  void refreshThreads()
  gateway.listThreads = listThreads
  c.threads.unshift({ ...c.threads[0], key: 'N', peer: '+12025550177', last_message_id: '101' })
  c.sends[0].complete(); await flushView()
  answerOlderList(); await sending; await flushView()

  assert.equal(c.state.composingNew, false)
  assert.equal(c.state.selectedKey, 'N')
  assert.deepEqual(messagesFor('N').data.map(message => message.content), ['first SMS'])
})

test('editing a new-message destination prevents the old completion from clearing or navigating', async t => {
  const c = await mountMessagesView(t)
  await c.router.push(messageComposeRoute({ recipient: c.threads[0].peer, name: '', lineKey: '' }))
  await flushView()
  c.state.draft = 'body'
  const pending = c.state.submit()
  c.state.editRecipient(c.threads[1].peer)
  c.sends[0].complete()
  await pending; await flushView()
  assert.equal(c.state.composingNew, true)
  assert.equal(c.state.newRecipient, c.threads[1].peer)
  assert.equal(c.state.draft, 'body')
})

test('input typed while post-send navigation waits belongs to the destination draft', async t => {
  const c = await mountMessagesView(t)
  c.state.startMessage(); await flushView()
  c.state.editRecipient(c.threads[0].peer)
  c.state.draft = 'first'
  await flushView()
  let releaseNavigation
  const stop = c.router.beforeResolve(to => to.params.threadRef
    ? new Promise(resolve => { releaseNavigation = resolve }) : undefined)
  const pending = c.state.submit()
  c.sends[0].complete(); await flushView()
  assert.ok(releaseNavigation)
  assert.equal(c.state.selectedKey, 'A')
  c.state.draft = 'next, while navigating'
  releaseNavigation(); await pending; await flushView()
  assert.equal(c.state.draft, 'next, while navigating')
  stop()
})

test('cancelling a pending compose cannot close or clear its replacement', async t => {
  const c = await mountMessagesView(t)
  c.state.startMessage(); await flushView()
  c.state.editRecipient(c.threads[0].peer)
  c.state.draft = 'first'; await flushView()
  const pending = c.state.submit()
  c.state.backToList(); await flushView()
  c.state.startMessage(); await flushView()
  c.state.editRecipient(c.threads[1].peer)
  c.state.draft = 'replacement'
  c.sends[0].complete(); await pending; await flushView()
  assert.equal(c.state.composingNew, true)
  assert.equal(c.state.newRecipient, c.threads[1].peer)
  assert.equal(c.state.draft, 'replacement')
})

test('Dashboard embedded conversations preserve drafts and scope delayed errors to their owner', async t => {
  const c = await mountMessagesView(t, { embeddedThreadKey: 'A' })
  c.state.draft = 'A draft'
  const pending = c.state.submit()
  c.props.embeddedThreadKey = 'B'; await flushView()
  c.state.draft = 'B draft'
  c.sends[0].reject(new Error('failure'))
  await pending; await flushView()
  assert.equal(c.state.draft, 'B draft')
  assert.equal(c.state.sendError, '')
  c.props.embeddedThreadKey = 'A'; await flushView()
  assert.equal(c.state.draft, 'A draft')
  assert.ok(c.state.sendError)
})

test('an embedded compose emits completion only for its still-current input', async t => {
  const c = await mountMessagesView(t, { embeddedCompose: true, initialRecipient: '+12025550101' })
  c.state.draft = 'first'
  const pending = c.state.submit()
  c.state.draft = 'next'
  c.sends[0].complete()
  await pending; await flushView()
  assert.equal(c.state.draft, 'next')
  assert.deepEqual(c.events, [])
  const second = c.state.submit()
  c.sends[1].complete()
  await second; await flushView()
  assert.deepEqual(c.events, [['sent', 'A']])
})

test('a send that fails after its page was left keeps the text and tells the user', async t => {
  resetFeedback(); t.after(resetFeedback)
  const c = await mountMessagesView(t)
  c.state.draft = 'see you at seven'
  const pending = c.state.submit()
  c.unmount()
  await c.mount()
  assert.equal(c.state.draft, 'see you at seven')
  assert.equal(c.state.sending, true)
  c.unmount()
  c.sends[0].reject(new ApiError('agent unavailable', 503, 'communications_unavailable'))
  await pending

  const [notice] = feedbackState.items
  assert.equal(notice?.tone, 'error')
  assert.match(notice.message, /555.?0101.*see you at seven/)
  await c.mount()
  assert.equal(c.state.draft, 'see you at seven')
  assert.equal(c.state.sending, false)
  assert.ok(c.state.sendError)

  const retry = c.state.submit()
  assert.equal(c.sends[1].input.request_id, c.sends[0].input.request_id)
  c.sends[1].complete()
  await retry
  assert.equal(c.state.draft, '')
})

test('a new message that fails after its composer closed is quoted in the notice', async t => {
  resetFeedback(); t.after(resetFeedback)
  const c = await mountMessagesView(t)
  c.state.startMessage(); await flushView()
  c.state.editRecipient('+12025550189')
  c.state.draft = 'nice to meet you'; await flushView()
  const pending = c.state.submit()
  c.state.backToList(); await flushView()
  c.sends[0].reject(new Error('synthetic send failure'))
  await pending
  assert.match(feedbackState.items[0]?.message || '', /555.?0189.*nice to meet you/)
})

test('a notice does not ask to send a message again that may have gone out', async t => {
  resetFeedback(); t.after(resetFeedback)
  const c = await mountMessagesView(t)
  const failAfterClosing = async (index, error) => {
    c.state.startMessage(); await flushView()
    c.state.editRecipient('+12025550189')
    c.state.draft = 'nice to meet you'; await flushView()
    const pending = c.state.submit()
    c.state.backToList(); await flushView()
    c.sends[index].reject(error)
    await pending
    return feedbackState.items.at(-1)?.message || ''
  }
  const unknown = await failAfterClosing(0, new ApiError('outcome unknown', 503, 'communications_unavailable'))
  assert.match(unknown, /nice to meet you.*may have been sent/)
  assert.doesNotMatch(unknown, /Try again shortly/)

  const refused = await failAfterClosing(1, new ApiError('line missing', 404, 'not_found'))
  assert.match(refused, /nice to meet you/)
  assert.doesNotMatch(refused, /may have been sent/)
})

test('signing out leaves neither the text nor a notice behind', async t => {
  resetFeedback(); t.after(resetFeedback)
  const c = await mountMessagesView(t)
  gateway.login = async () => ({
    authenticated: true, user_id: 'user', role: 'member', allowed_line_ids: [], language: 'en-US'
  })
  gateway.logout = async () => {}
  await login('user', 'password')
  c.state.draft = 'first'
  const failed = c.state.submit()
  await c.open('B')
  c.sends[0].reject(new Error('synthetic send failure'))
  await failed
  assert.equal(feedbackState.items.length, 1)
  c.state.startMessage(); await flushView()
  c.state.editRecipient('+12025550189')
  c.state.draft = 'not yet sent'; await flushView()
  await c.open('A')
  const pending = c.state.submit()
  c.unmount()
  await logout()
  c.sends[1].reject(new Error('aborted'))
  await pending
  assert.deepEqual(feedbackState.items, [])
  await c.mount()
  assert.equal(c.state.draft, '')
  assert.equal(c.state.sending, false)
  c.state.startMessage(); await flushView()
  assert.deepEqual([c.state.newRecipient, c.state.draft], ['', ''])
})

test('a failure next to its text is not announced a second time', async t => {
  resetFeedback(); t.after(resetFeedback)
  const c = await mountMessagesView(t)
  c.state.draft = 'first'
  for (const [index, leaveAndReturn] of [async () => {}, async () => { c.unmount(); await c.mount() }].entries()) {
    const pending = c.state.submit()
    await leaveAndReturn()
    c.sends[index].reject(new Error('synthetic send failure'))
    await pending
    assert.equal(c.state.draft, 'first')
    assert.ok(c.state.sendError)
    assert.deepEqual(feedbackState.items, [])
  }
})

test('an embedded recipient display-name refresh does not replace an edited draft', async t => {
  const c = await mountMessagesView(t, {
    embeddedCompose: true, initialRecipient: '+12025550101', initialRecipientName: 'Before'
  })
  c.state.draft = 'keep this'
  c.props.initialRecipientName = 'After'; await flushView()
  assert.equal(c.state.draft, 'keep this')
})

test('an unmounted composer and a late conversation load cannot move the replacement view', async t => {
  const c = await mountMessagesView(t)
  let release
  c.network.loadMessages = () => new Promise(resolve => { release = resolve })
  await c.router.push(messageThreadRoute('B')); await nextTick()
  c.network.loadMessages = null
  await c.open('A'); c.readOlder()
  release({ items: [], meta: c.meta }); await flushView()
  assert.equal(c.state.selectedKey, 'A')
  assert.equal(c.viewport.scrollTop, 100)
  c.state.draft = 'last'
  const pending = c.state.submit()
  c.unmount()
  c.sends[0].complete()
  await pending; await flushView()
  assert.equal(c.viewport.scrollTop, 100)
  assert.deepEqual(c.events, [])
})
