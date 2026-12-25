import assert from 'node:assert/strict'
import test from 'node:test'
import { ApiError } from '../src/api/types.ts'
import { gateway } from '../src/api/client.ts'
import { answerConfirmation, confirmationState } from '../src/state/confirmation.ts'
import { feedbackState, resetFeedback } from '../src/state/feedback.ts'
import { login, logout } from '../src/state/session.ts'
import { bootstrapResource, refreshContactIndex, refreshMessageWorkspace, refreshThreads } from '../src/state/workspace.ts'
import { textOf } from './helpers/component-harness.mjs'
import { flushView, mountMessagesView } from './helpers/messages-view.mjs'

const unavailable = () => new ApiError('host agent is unavailable', 503, 'communications_unavailable')
const refused = () => new ApiError('network rejected', 422, 'network_rejected')
const reject = async (send, error) => { send.reject(error); await flushView() }
const complete = async send => { send.complete(); await flushView() }
const requestIDs = page => page.sends.map(send => send.input.request_id)
/** The conversation without the older message it starts with. */
const sent = page => page.bubbles().slice(1)
/** An SMS from the other side reaches the server. */
function store(page, index, id, content) {
  const thread = page.threads[index]
  page.messages.get(thread.peer).push({
    id, line_id: thread.line_id, peer: thread.peer, direction: 'incoming', content,
    timestamp: '2026-10-18T00:05:00Z', delivery_status: ''
  })
  Object.assign(thread, {
    last_message_id: id, last_content: content, last_type: 1, last_delivery_status: '',
    last_timestamp: '2026-10-18T00:05:00Z'
  })
}
async function receive(page, ...message) {
  store(page, ...message)
  await refreshMessageWorkspace(page.state.selectedKey)
  await flushView()
}

test('pressing send empties the field at once and shows the message on its way', async t => {
  const page = await mountMessagesView(t)
  await page.send('see you on Thursday')
  assert.equal(page.input.value, '')
  assert.deepEqual(page.bubbles(), ['older | Delivered', 'see you on Thursday | Sending…'])

  await page.write('one more thing')
  await complete(page.sends[0])
  assert.equal(page.input.value, 'one more thing', 'what is written meanwhile stays, without the sent text')
  assert.deepEqual(page.bubbles(), ['older | Delivered', 'see you on Thursday | Sent'])
})

test('a screen reader hears who sent each message, and at once that one was not delivered', async t => {
  const page = await mountMessagesView(t)
  await receive(page, 0, '7', 'are you home?')
  const [mine, theirs] = page.readOut()
  assert.match(mine, /^You: older/)
  assert.match(theirs, /^\+1 202-?.555.?0101: are you home\?/)

  await page.send('on my way')
  assert.deepEqual(page.alerts(), [])
  await reject(page.sends[0], refused())
  assert.deepEqual(page.alerts(), ['Not delivered', 'The mobile network rejected this request.'])
})

test('messages written in a row go out one after the other, in order', async t => {
  const page = await mountMessagesView(t)
  await page.send('first')
  await page.send('second')
  assert.deepEqual(sent(page), ['first | Sending…', 'second | Sending…'])
  assert.deepEqual(page.sends.map(send => send.input.content), ['first'])

  await complete(page.sends[0])
  assert.deepEqual(page.sends.map(send => send.input.content), ['first', 'second'])
  assert.deepEqual(sent(page), ['first | Sent', 'second | Sending…'])
  await reject(page.sends[1], refused())
  await page.send('third')
  assert.equal(page.sends.length, 3, 'one that was not sent does not hold up the next')
})

test('a conversation does not wait for the messages of another one', async t => {
  const page = await mountMessagesView(t)
  await page.send('to A')
  await page.open('B')
  await page.send('to B')
  await page.press('New message')
  await page.address('+12025550189')
  await page.send('to somebody new')
  assert.deepEqual(page.sends.map(send => [send.input.to, send.input.content]), [
    ['+12025550101', 'to A'], ['+12025550102', 'to B'], ['+12025550189', 'to somebody new']
  ])
})

test('a new message shows on its own page, which becomes the conversation once it was sent', async t => {
  const page = await mountMessagesView(t)
  await page.press('New message')
  await page.address('+12025550189')
  await page.send('nice to meet you')
  assert.equal(page.input.value, '')
  assert.equal(page.recipient, '+12025550189')
  assert.deepEqual(page.bubbles(), ['nice to meet you | Sending…'])

  const { input } = page
  await page.write('are you around?')
  let showHistory
  page.network.loadMessages = () => new Promise(resolve => { showHistory = resolve })
  await complete(page.sends[0])
  assert.equal(page.recipient, undefined, 'the page is the conversation now')
  assert.equal(page.state.selectedThread.peer, '+12025550189')
  assert.deepEqual(page.bubbles(), ['nice to meet you | Sent'], 'the message stays while its conversation loads')
  assert.equal(page.input, input, 'the field somebody is typing in is not replaced')
  assert.equal(page.input.value, 'are you around?')
  showHistory({ items: page.messages.get('+12025550189'), meta: page.meta }); await flushView()
  assert.deepEqual(page.bubbles(), ['nice to meet you | Sent'])
})

test('a new message becomes the conversation also if the list of conversations has it only later', async t => {
  const page = await mountMessagesView(t)
  await page.press('New message')
  await page.address('+12025550189')
  await page.send('nice to meet you')
  const { listThreads } = gateway
  gateway.listThreads = async () => { throw new ApiError('gateway', 502, 'network') }
  await complete(page.sends[0])
  assert.equal(page.recipient, '+12025550189')
  assert.deepEqual(page.bubbles(), ['nice to meet you | Sent'])

  await page.write('are you around?')
  gateway.listThreads = listThreads
  let showHistory
  page.network.loadMessages = () => new Promise(resolve => { showHistory = resolve })
  await refreshThreads(); await flushView()
  assert.equal(page.recipient, undefined, 'the page is the conversation now')
  assert.equal(page.state.selectedThread.peer, '+12025550189')
  assert.deepEqual(page.bubbles(), ['nice to meet you | Sent'], 'the message stays while its conversation loads')
  assert.equal(page.input.value, 'are you around?')
  showHistory({ items: page.messages.get('+12025550189'), meta: page.meta }); await flushView()
  assert.deepEqual(page.bubbles(), ['nice to meet you | Sent'])
})

test('a page for a new message to somebody else stays when the conversation of the last one appears', async t => {
  const page = await mountMessagesView(t)
  await page.press('New message')
  await page.address('+12025550189')
  await page.send('nice to meet you')
  const { listThreads } = gateway
  gateway.listThreads = async () => { throw new ApiError('gateway', 502, 'network') }
  await complete(page.sends[0])
  await page.address('+12025550177')
  gateway.listThreads = listThreads
  await refreshThreads(); await flushView()
  assert.equal(page.recipient, '+12025550177')
})

test('writing to the same person anew is not cut short by a message that went out after its page was left', async t => {
  const page = await mountMessagesView(t)
  await page.press('New message')
  await page.address('+12025550189')
  await page.send('nice to meet you')
  page.unmount()
  await complete(page.sends[0])
  await page.mount()
  await page.press('New message')
  await page.address('+12025550189')
  await refreshThreads(); await flushView()
  assert.equal(page.recipient, '+12025550189')
})

test('a new message to the same person that was only begun stays when the list has the last one', async t => {
  const page = await mountMessagesView(t)
  await page.press('New message')
  await page.address('+12025550189')
  await page.send('nice to meet you')
  const { listThreads } = gateway
  gateway.listThreads = async () => { throw new ApiError('gateway', 502, 'network') }
  await complete(page.sends[0])
  page.unmount()
  await page.mount()
  await page.press('New message')
  await page.address('+12025550189')
  await page.write('one more')
  gateway.listThreads = listThreads
  await refreshThreads(); await flushView()
  assert.equal(page.recipient, '+12025550189')
  assert.equal(page.input.value, 'one more')
})

test('a new message from another line starts a conversation of its own', async t => {
  const page = await mountMessagesView(t)
  const [, second] = bootstrapResource.data.lines
  await page.press('New message')
  await page.address('+12025550101')
  page.state.selectedLineKey = second.id
  page.state.changeSendingLine()
  await flushView()
  await page.send('this is my other number')
  // Meanwhile somebody writes to the first line again, which puts its conversation on top.
  const { listThreads } = gateway
  gateway.listThreads = async () => {
    const list = await listThreads()
    return { ...list, items: list.items.sort((left, right) => left.key.localeCompare(right.key)) }
  }
  await complete(page.sends[0])
  assert.deepEqual(
    [page.state.selectedThread.peer, page.state.selectedThread.line_id], ['+12025550101', second.id]
  )
  assert.equal(page.requests.at(-1).line_id, second.id)
})

test('a new message to somebody with a conversation joins it, and an unfinished reply is kept', async t => {
  const page = await mountMessagesView(t)
  await page.write('unfinished reply')
  await page.press('New message')
  await page.address('+1 (202) 555-0101')
  await page.send('new SMS')
  await page.send('and one more')
  await page.write('still writing')
  await complete(page.sends[0])
  assert.equal(page.state.selectedKey, 'A')
  assert.deepEqual(page.bubbles(), ['older | Delivered', 'new SMS | Sent', 'and one more | Sending…'])
  assert.equal(page.input.value, 'unfinished reply\nstill writing')
})

test('a message that was certainly not sent says so and why, and goes again as a new request', async t => {
  for (const [error, reason] of [
    [new ApiError('invalid recipient', 400, 'invalid_argument'), ''],
    [new ApiError('forbidden', 403, 'forbidden'), " You don't have permission to do this."],
    [new ApiError('line missing', 404, 'not_found'), ' This item no longer exists.'],
    [new ApiError('precondition', 412, 'failed_precondition'), ''],
    [refused(), ' The mobile network rejected this request.']
  ]) {
    const page = await mountMessagesView(t)
    await page.send('on my way')
    await reject(page.sends[0], error)
    assert.deepEqual(sent(page), [`on my way | Not delivered Send again Edit Delete${reason}`])

    await page.press('Send again')
    assert.deepEqual(sent(page), ['on my way | Sending…'])
    const [first, second] = requestIDs(page)
    assert.match(first, /^[0-9a-f-]{36}$/)
    assert.notEqual(second, first)
    await complete(page.sends[1])
    assert.deepEqual(sent(page), ['on my way | Sent'])
    page.unmount()
  }
})

test('a message that may have been sent is not called undelivered, and trying again repeats its request', async t => {
  for (const error of [
    new TypeError('network'),
    new ApiError('timeout', 0, 'request_timeout'),
    new ApiError('request timeout', 408),
    new ApiError('internal', 500, 'internal'),
    new ApiError('bad gateway', 502),
    // An Agent transport failure is recorded as indeterminate and answered with 503.
    unavailable(),
    new ApiError('gateway timeout', 504),
    new ApiError('in progress', 409, 'request_pending')
  ]) {
    const page = await mountMessagesView(t)
    await page.send('on my way')
    await reject(page.sends[0], error)
    assert.deepEqual(sent(page), ['on my way | Not confirmed Retry Delete'])
    await page.press('Retry')
    assert.deepEqual(page.sends[1].input, page.sends[0].input)
    page.unmount()
  }
})

test('the server says of a failed attempt whether it may have been sent all the same', async t => {
  const unavailable = outcome => ({ code: 'communications_unavailable', message: 'agent is gone', outcome })
  const page = await mountMessagesView(t)
  await page.send('on my way')
  await page.sends[0].answer(503, unavailable('not_sent'))
  assert.deepEqual(sent(page), [
    'on my way | Not delivered Send again Edit Delete The modem service is unavailable right now. Try again shortly.'
  ])
  await page.press('Send again')
  await page.sends[1].answer(503, unavailable('unknown'))
  assert.deepEqual(sent(page), ['on my way | Not confirmed Retry Delete'])

  // The answer to the next attempt says nothing about the one that may have been sent.
  await page.press('Retry')
  await page.sends[2].answer(503, unavailable('not_sent'))
  assert.deepEqual(sent(page), ['on my way | Not confirmed Retry Delete'])
  const [first, second, repeated] = requestIDs(page)
  assert.notEqual(second, first)
  assert.equal(repeated, second)
})

test('refusing a repeated request says nothing about the first attempt', async t => {
  const page = await mountMessagesView(t)
  await page.send('on my way')
  await reject(page.sends[0], unavailable())
  for (const [attempt, error] of [
    new ApiError('line missing', 404, 'not_found'),
    new ApiError('conflict', 409, 'conflict'),
    new ApiError('invalid', 400, 'invalid_argument')
  ].entries()) {
    await page.press('Retry')
    await reject(page.sends[attempt + 1], error)
    assert.deepEqual(sent(page), ['on my way | Not confirmed Retry Delete'])
  }
  await page.press('Retry')
  assert.equal(new Set(requestIDs(page)).size, 1)
})

test('a conflict before anything was sent keeps the request ID', async t => {
  const page = await mountMessagesView(t)
  await page.send('on my way')
  await reject(page.sends[0], new ApiError('line conflict', 409, 'conflict'))
  assert.match(sent(page)[0], /^on my way \| Not delivered Send again/)
  await page.press('Send again')
  assert.equal(page.sends[1].input.request_id, page.sends[0].input.request_id)
})

test('a request that the server never sent goes out by itself once more, as a new one', async t => {
  const page = await mountMessagesView(t)
  const neverSent = new ApiError('not sent', 409, 'request_failed')
  await page.send('on my way')
  await reject(page.sends[0], unavailable())
  await page.press('Retry')
  await reject(page.sends[1], neverSent)
  assert.equal(page.sends.length, 3)
  assert.deepEqual(sent(page), ['on my way | Sending…'])
  const [first, repeated, renewed] = requestIDs(page)
  assert.equal(repeated, first)
  assert.notEqual(renewed, first)
  assert.deepEqual(page.sends[2].input, { ...page.sends[0].input, request_id: renewed })

  await reject(page.sends[2], neverSent)
  assert.equal(page.sends.length, 3, 'only once')
  assert.deepEqual(sent(page), ['on my way | Not delivered Send again Edit Delete'])
  await page.press('Send again')
  assert.notEqual(page.sends[3].input.request_id, renewed)
})

test('another copy of a message that may have arrived goes out only after a question', async t => {
  const page = await mountMessagesView(t)
  t.after(() => answerConfirmation(false))
  await page.send('on my way')
  await reject(page.sends[0], new ApiError('outcome unknown', 409, 'request_indeterminate'))
  assert.deepEqual(sent(page), ['on my way | May have been sent Send another Delete'])

  await page.press('Send another')
  assert.match(confirmationState.request.message, /may arrive twice/)
  answerConfirmation(false); await flushView()
  assert.equal(page.sends.length, 1)
  await page.press('Send another')
  answerConfirmation(true); await flushView()
  assert.notEqual(page.sends[1].input.request_id, page.sends[0].input.request_id)
  assert.equal(page.sends[1].input.content, 'on my way')
})

test('a message the conversation lists is not shown a second time as on its way or unconfirmed', async t => {
  const page = await mountMessagesView(t)
  await page.send('on my way')
  page.sends[0].store()
  await refreshMessageWorkspace('A'); await flushView()
  assert.deepEqual(sent(page), ['on my way | Sent'], 'the server announces it before it answers')
  await complete(page.sends[0])

  await page.send('nearly there')
  await reject(page.sends[1], new TypeError('the phone was locked'))
  assert.deepEqual(sent(page), ['on my way | Sent', 'nearly there | Not confirmed Retry Delete'])
  page.sends[1].store()
  await refreshMessageWorkspace('A'); await flushView()
  assert.deepEqual(sent(page), ['on my way | Sent', 'nearly there | Sent'])
})

test('a message that was not sent stays where it was tried', async t => {
  const page = await mountMessagesView(t)
  await page.send('are you home?')
  await reject(page.sends[0], refused())
  await receive(page, 0, '50', 'ring the bell')
  await page.send('at the door')
  await complete(page.sends[1])
  const undelivered = 'are you home? | Not delivered Send again Edit Delete The mobile network rejected this request.'
  assert.deepEqual(sent(page), [undelivered, 'ring the bell', 'at the door | Sent'])

  await page.press('Send again')
  assert.deepEqual(sent(page), ['ring the bell', 'at the door | Sent', 'are you home? | Sending…'])
})

test('a failed message in the history can be sent again, until its text goes out later', async t => {
  const page = await mountMessagesView(t)
  const [message] = page.messages.get(page.threads[0].peer)
  message.delivery_status = 'failed'
  await refreshMessageWorkspace('A'); await flushView()
  assert.deepEqual(page.bubbles(), ['older | Not delivered Send again'])

  await page.press('Send again')
  const [{ input }] = page.sends
  assert.deepEqual([input.line_id, input.to, input.content], [message.line_id, message.peer, 'older'])
  assert.deepEqual(page.bubbles(), ['older | Not delivered', 'older | Sending…'])
  await complete(page.sends[0])
  assert.deepEqual(page.bubbles(), ['older | Not delivered', 'older | Sent'])
})

const outcomes = {
  'was not delivered': [refused, 'on my way | Not delivered', 'Send again'],
  'is not confirmed': [unavailable, 'on my way | Not confirmed', 'Retry'],
  'may have been sent': [
    () => new ApiError('outcome unknown', 409, 'request_indeterminate'), 'on my way | May have been sent', 'Send another'
  ]
}
for (const [earlier, later, keeps] of [
  ['is not confirmed', 'was not delivered', true],
  ['may have been sent', 'was not delivered', true],
  ['was not delivered', 'was not delivered', false],
  ['was not delivered', 'is not confirmed', false],
  ['is not confirmed', 'is not confirmed', false],
  ['is not confirmed', 'may have been sent', false]
]) {
  test(`a message that ${earlier} ${keeps ? 'can still' : 'need not'} be repeated if a later one like it ${later}`, async t => {
    const page = await mountMessagesView(t)
    for (const [index, outcome] of [earlier, later].entries()) {
      await page.send('on my way')
      await reject(page.sends[index], outcomes[outcome][0]())
    }
    const [, state, button] = outcomes[earlier]
    const [first, second] = sent(page)
    assert.equal(first.replace(' The mobile network rejected this request.', ''), keeps ? `${state} ${button} Delete` : `${state} Delete`)
    assert.ok(second.startsWith(`${outcomes[later][1]} ${outcomes[later][2]}`), second)

    await page.send('on my way')
    await complete(page.sends[2])
    assert.ok(sent(page).every(text => !/Retry|Send/.test(text)), 'once it has gone out nothing is left to do')
  })
}

test('nothing can be sent again from a line that is not there', async t => {
  const page = await mountMessagesView(t)
  await page.send('on my way')
  await reject(page.sends[0], refused())
  const { lines } = bootstrapResource.data
  bootstrapResource.data.lines = []
  await flushView()
  assert.match(sent(page)[0], /^on my way \| Not delivered Delete The mobile/)
  bootstrapResource.data.lines = lines
  await flushView()
  assert.ok(page.offers('Send again'))
})

test('Edit takes a message that was not sent back into the field', async t => {
  const page = await mountMessagesView(t)
  await page.send('the adress is 12 High Street')
  await reject(page.sends[0], refused())
  await page.write('see you there')
  await page.press('Edit')
  assert.deepEqual(sent(page), [])
  assert.equal(page.input.value, 'the adress is 12 High Street\nsee you there')
})

test('what is not known to be sent can be deleted, after a question', async t => {
  const page = await mountMessagesView(t)
  t.after(() => answerConfirmation(false))
  for (const [index, [outcome]] of Object.values(outcomes).entries()) {
    await page.send('on my way')
    await reject(page.sends[index], outcome())
    const before = sent(page)
    await page.press('Delete')
    answerConfirmation(false); await flushView()
    assert.deepEqual(sent(page), before)
    await page.press('Delete')
    answerConfirmation(true); await flushView()
    assert.deepEqual(sent(page), [])
    assert.equal(page.preview('A'), 'older')
    assert.equal(page.input.value, '')
  }
})

test('the conversation list shows a last message that is on its way or was not sent', async t => {
  const page = await mountMessagesView(t)
  assert.equal(page.preview('A'), 'older')
  await page.send('on my way')
  assert.match(page.preview('A'), /Sending…\s*on my way/)
  await reject(page.sends[0], refused())
  assert.match(page.preview('A'), /Not delivered\s*on my way/)

  await receive(page, 0, '50', 'where are you?')
  assert.equal(page.preview('A'), 'where are you?', 'a newer message is the last one')
  Object.assign(page.threads[1], { last_delivery_status: 'failed' })
  await refreshMessageWorkspace(); await flushView()
  assert.match(page.preview('B'), /Not delivered\s*older/, 'the server knows that it was not delivered')
})

test('a message that was not sent follows its new-message page to another recipient or line', async t => {
  const page = await mountMessagesView(t)
  const [, second] = bootstrapResource.data.lines
  await page.press('New message')
  await page.address('+12025550188')
  await page.send('is the flat still free?')
  await reject(page.sends[0], new ApiError('invalid recipient', 400, 'invalid_argument'))
  assert.deepEqual(page.bubbles(), ['is the flat still free? | Not delivered Send again Edit Delete'])

  await page.address('+12025550189')
  assert.deepEqual(page.bubbles(), [])
  assert.equal(page.input.value, 'is the flat still free?')
  await page.press('Send')
  await reject(page.sends[1], refused())
  page.state.selectedLineKey = second.id
  page.state.changeSendingLine()
  await flushView()
  assert.equal(page.input.value, 'is the flat still free?')
  await page.press('Send')
  assert.deepEqual([page.sends[2].input.to, page.sends[2].input.line_id], ['+12025550189', second.id])
})

for (const preferred of ['original SIM', 'second SIM']) {
  test(`trying again repeats the whole SMS after the contact index selects the ${preferred}`, async t => {
    const page = await mountMessagesView(t, { embeddedCompose: true })
    const [original, second] = bootstrapResource.data.lines
    original.home_country_iso = 'US'
    const preferredLine = preferred === 'original SIM' ? original : second
    await page.address('2025550189')
    await page.send('keep this SMS')
    const [{ input }] = page.sends
    assert.deepEqual([input.to, input.line_id], ['2025550189', original.id])
    await reject(page.sends[0], unavailable())

    gateway.listContactIndex = async () => [{
      id: 'contact', display_name: 'Recipient', revision: 1, preferred_line_id: preferredLine.id,
      phones: [{ number: '2025550189', normalized_number: '+12025550189' }]
    }]
    await refreshContactIndex()
    await flushView()
    assert.deepEqual(page.bubbles(), ['keep this SMS | Not confirmed Retry Delete'])
    await page.press('Retry')
    assert.deepEqual(page.sends[1].input, input)
    await reject(page.sends[1], unavailable())

    await page.send('and this one')
    assert.deepEqual(
      [page.sends[2].input.to, page.sends[2].input.line_id], [input.to, input.line_id],
      'the page stays with the conversation it has written to'
    )
  })
}

test('repeating a send that had arrived does not show the old text over a newer reply', async t => {
  const page = await mountMessagesView(t)
  await page.send('my question')
  await reject(page.sends[0], unavailable())

  // The server had sent and stored it, and the reply came in. This page has heard of neither.
  const question = page.sends[0].store()
  store(page, 0, '150', 'the reply')
  gateway.sendMessage = async () => question
  await page.press('Retry')
  assert.equal(page.preview('A'), 'the reply')
  await refreshMessageWorkspace('A'); await flushView()
  assert.deepEqual(sent(page), ['my question | Sent', 'the reply'])
})

test('a message that fails on a page somebody left is told, and still there', async t => {
  resetFeedback(); t.after(resetFeedback)
  const page = await mountMessagesView(t)
  await page.send('see you at seven')
  page.unmount()
  await page.mount()
  assert.deepEqual(sent(page), ['see you at seven | Sending…'])
  page.unmount()
  await reject(page.sends[0], refused())

  const [notice] = feedbackState.items
  assert.equal(notice?.tone, 'error')
  assert.match(notice.message, /555.?0101.*see you at seven.*Not delivered.*network rejected/)
  await page.mount()
  assert.match(sent(page)[0], /^see you at seven \| Not delivered Send again/)
  assert.equal(feedbackState.items.length, 1)
})

test('what was told about a message goes once somebody deals with it', async t => {
  resetFeedback(); t.after(resetFeedback)
  const page = await mountMessagesView(t)
  const failElsewhere = async text => {
    await page.open('A')
    await page.send(text)
    await page.open('B')
    await reject(page.sends.at(-1), refused())
    assert.deepEqual(feedbackState.items.map(item => item.message.includes(text)), [true])
    await page.open('A')
  }
  await failElsewhere('see you at seven')
  await page.press('Send again')
  await complete(page.sends.at(-1))
  assert.match(sent(page).at(-1), /^see you at seven \| Sent/)
  assert.deepEqual(feedbackState.items, [])

  await failElsewhere('or at eight')
  await page.press('Edit')
  assert.equal(page.input.value, 'or at eight')
  assert.deepEqual(feedbackState.items, [])
})

test('a failure in another conversation is told and does not show in the open one', async t => {
  resetFeedback(); t.after(resetFeedback)
  const page = await mountMessagesView(t)
  await page.send('to A')
  await page.open('B')
  await page.write('B draft')
  await reject(page.sends[0], refused())
  assert.deepEqual(page.bubbles(), ['older | Delivered'])
  assert.equal(page.input.value, 'B draft')
  assert.match(feedbackState.items[0]?.message || '', /to A.*Not delivered/)
  await page.open('A')
  assert.match(sent(page)[0], /^to A \| Not delivered/)
})

test('a deleted conversation takes along its unfinished reply and what was not sent', async t => {
  const page = await mountMessagesView(t)
  t.after(() => answerConfirmation(false))
  gateway.updateMessageThreads = async () => {
    page.threads.shift()
    page.messages.set('+12025550101', [])
  }
  const [friend] = page.threads
  await page.send('are you home?')
  await reject(page.sends[0], refused())
  await page.write('half a reply')
  const deleting = page.state.removeThread(friend)
  await flushView()
  answerConfirmation(true)
  await deleting

  page.threads.unshift(friend)
  await receive(page, 0, '50', 'hello again')
  await page.open('A')
  assert.deepEqual(page.bubbles(), ['hello again'])
  assert.equal(page.input.value, '')
})

test('a failure on the screen is not told a second time', async t => {
  resetFeedback(); t.after(resetFeedback)
  const page = await mountMessagesView(t)
  await page.send('first')
  await reject(page.sends[0], refused())
  await page.press('Send again')
  page.unmount(); await page.mount()
  await reject(page.sends[1], refused())
  assert.match(sent(page)[0], /^first \| Not delivered/)
  assert.deepEqual(feedbackState.items, [])
})

test('a notice does not ask to send a message again that may have gone out', async t => {
  resetFeedback(); t.after(resetFeedback)
  const page = await mountMessagesView(t)
  const failAfterClosing = async error => {
    await page.press('New message')
    await page.address('+12025550189')
    await page.send('nice to meet you')
    await page.press('Close')
    await reject(page.sends.at(-1), error)
    return feedbackState.items.at(-1)?.message || ''
  }
  const unknown = await failAfterClosing(unavailable())
  assert.match(unknown, /555.?0189.*nice to meet you.*Not confirmed/)
  assert.doesNotMatch(unknown, /[Tt]ry again/)
  assert.match(await failAfterClosing(refused()), /nice to meet you.*Not delivered/)
})

test('signing out leaves no message behind, neither shown nor sent later', async t => {
  resetFeedback(); t.after(resetFeedback)
  const page = await mountMessagesView(t)
  gateway.login = async () => ({
    authenticated: true, user_id: 'user', role: 'member', allowed_line_ids: [], language: 'en-US'
  })
  gateway.logout = async () => {}
  await login('user', 'password')
  await page.send('first')
  await page.open('B')
  await reject(page.sends[0], refused())
  assert.equal(feedbackState.items.length, 1)
  await page.press('New message')
  await page.address('+12025550189')
  await page.write('not yet sent')
  await page.open('A')
  await page.send('on its way')
  await page.send('waiting')
  page.unmount()
  await logout()
  await reject(page.sends[1], new Error('aborted'))
  assert.equal(page.sends.length, 2, 'what was waiting never goes out')
  assert.deepEqual(feedbackState.items, [])
  await login('somebody else', 'password')
  await page.mount()
  await page.open('A')
  assert.deepEqual(page.bubbles(), ['older | Delivered'])
  assert.equal(page.input.value, '')
  await page.press('New message')
  assert.deepEqual([page.recipient, page.input.value], ['', ''])
  await page.open('A')
  await page.send('from somebody else')
  assert.equal(page.sends.at(-1).input.content, 'from somebody else')
})

test('signing out on the page of a new message leaves nothing of it for the next person', async t => {
  resetFeedback(); t.after(resetFeedback)
  const page = await mountMessagesView(t)
  gateway.login = async ({ username }) => ({
    authenticated: true, user_id: username, role: 'member', allowed_line_ids: [], language: 'en-US'
  })
  gateway.logout = async () => {}
  const write = async () => {
    await page.press('New message')
    await page.address('+12025550189')
    await page.send('nice to meet you')
  }
  await login('user', 'password')
  await write()
  await page.write('the key is under the mat')
  await logout()
  page.unmount()
  await login('somebody else', 'password')
  await page.mount()
  await write()
  await complete(page.sends.at(-1))
  assert.deepEqual(page.bubbles(), ['nice to meet you | Sent'])
  assert.equal(page.input.value, '')
})

test('what was not sent stands where it stood after the page is loaded again, and can be sent', async t => {
  const page = await mountMessagesView(t)
  await page.send('are you home?')
  await reject(page.sends[0], refused())
  await receive(page, 0, '50', 'ring the bell')
  await page.send('at the door')
  await reject(page.sends[1], unavailable())
  const shown = () => [...page.bubbles(), page.preview('A'), page.preview('B')]
  const before = shown()
  assert.match(before.join(), /are you home\? \| Not delivered.*ring the bell.*at the door \| Not confirmed.*Not confirmed\s*at the door/)
  await page.reload()
  assert.deepEqual(shown(), before)

  await page.press('Retry')
  assert.deepEqual(page.sends[2].input, page.sends[1].input)
  await complete(page.sends[2])
  await page.press('Send again')
  await complete(page.sends[3])
  await page.reload()
  assert.deepEqual(sent(page), ['ring the bell', 'at the door | Sent', 'are you home? | Sent'])
})

test('what was on its way while the page is loaded again is not confirmed, and repeating it is no other message', async t => {
  const page = await mountMessagesView(t)
  await page.send('first')
  await page.send('second')
  await page.reload()
  assert.deepEqual(sent(page), ['first | Not confirmed Retry Delete', 'second | Not confirmed Retry Delete'])
  await page.press('Retry')
  await complete(page.sends[1])
  await page.press('Retry')
  assert.deepEqual(page.sends[1].input, page.sends[0].input)
  assert.equal(page.sends[2].input.content, 'second')
})

test('what has gone out does not come back when the page is loaded again', async t => {
  const page = await mountMessagesView(t)
  await page.send('on my way')
  await complete(page.sends[0])
  await page.send('nearly there')
  // The server has it, but its answer does not reach the page any more.
  page.sends[1].store()
  await page.open('B')
  await page.reload()
  assert.doesNotMatch(page.preview('A'), /Not confirmed/)
  await page.open('A')
  assert.deepEqual(sent(page), ['on my way | Sent', 'nearly there | Sent'])
})

/** A message to somebody the server has no conversation with, which is not sent. */
async function failForNewNumber(t, error = refused()) {
  const page = await mountMessagesView(t)
  await page.press('New message')
  await page.address('+1 (202) 555-0189')
  await page.send('nice to meet you')
  await reject(page.sends[0], error)
  return Object.assign(page, { newKey: `${page.sends[0].input.line_id}|+12025550189` })
}
const undelivered = 'nice to meet you | Not delivered Send again Edit Delete The mobile network rejected this request.'

test('what was not sent to a new number has a conversation, also after the page is loaded again', async t => {
  const page = await failForNewNumber(t)
  assert.match(page.preview(page.newKey), /Not delivered\s*nice to meet you/)
  await page.reload()
  assert.equal(page.state.selectedThread?.peer, '+12025550189')
  assert.deepEqual(page.bubbles(), [undelivered])
  assert.match(page.preview(page.newKey), /Not delivered\s*nice to meet you/)

  await page.open('A')
  await page.reload()
  await page.choose(page.newKey)
  assert.deepEqual(page.bubbles(), [undelivered])
  await page.press('Send again')
  await complete(page.sends[1])
  assert.deepEqual(page.bubbles(), ['nice to meet you | Sent'])
  assert.equal(page.preview(page.newKey), 'nice to meet you')
  assert.equal(page.rows().length, 3)
})

test('a conversation far down in the list comes to its top with what was not sent', async t => {
  const page = await mountMessagesView(t)
  await page.open('B')
  await page.send('nice to meet you')
  await reject(page.sends[0], refused())
  // The list is loaded in parts, and the first one does not reach that far.
  const [{ line_id, peer }] = page.threads.splice(1, 1)
  await page.open('A')
  await page.reload()
  assert.match(textOf(page.rows()[0]), /Not delivered\s*nice to meet you/)
  await page.choose(`${line_id}|${peer}`)
  assert.deepEqual(page.bubbles(), ['older | Delivered', undelivered])
})

test('closing the page of a new message that was not sent leaves it in the list, with what was written after it', async t => {
  const page = await failForNewNumber(t)
  await page.write('see you soon')
  await page.press('Close')
  assert.match(page.preview(page.newKey), /Not delivered\s*nice to meet you/)
  await page.press('New message')
  assert.deepEqual([page.recipient, page.input.value, ...page.bubbles()], ['', ''])
  await page.choose(page.newKey)
  assert.deepEqual(page.bubbles(), [undelivered])
  assert.equal(page.input.value, 'see you soon')
})

test('a first message that arrived while the page was loaded again is in its conversation', async t => {
  const page = await mountMessagesView(t)
  await page.press('New message')
  await page.address('+12025550189')
  await page.send('nice to meet you')
  await page.reload()
  assert.deepEqual(page.bubbles(), ['nice to meet you | Not confirmed Retry Delete'])
  page.sends[0].store()
  await refreshMessageWorkspace(page.state.selectedKey); await flushView()
  assert.deepEqual(page.bubbles(), ['nice to meet you | Sent'])
  assert.equal(page.rows().length, 3)
})

test('Edit makes a message to a new number a new message again, which can go to another one', async t => {
  const page = await failForNewNumber(t)
  await page.reload()
  await page.write('see you soon')
  await page.press('Edit')
  const { line_id, to } = page.sends[0].input
  assert.deepEqual([page.recipient, page.state.selectedLineKey, page.input.value], [to, line_id, 'nice to meet you\nsee you soon'])
  assert.equal(page.rows().length, 2)
  await page.address('+12025550188')
  await page.press('Send')
  await complete(page.sends[1])
  assert.equal(page.state.selectedThread.peer, '+12025550188')
  assert.equal(page.input.value, '')
})

test('the page of a new message is that of a new message again once nothing is left of what was not sent', async t => {
  t.after(() => answerConfirmation(false))
  for (const [button, text] of [['Edit', 'nice to meet you'], ['Delete', '']]) {
    const page = await failForNewNumber(t)
    const address = () => page.router.currentRoute.value.fullPath
    assert.match(address(), /^\/messages\/m_/)
    await page.press(button)
    answerConfirmation(true); await flushView()
    assert.deepEqual([page.recipient, page.input.value, ...page.bubbles()], ['+1 (202) 555-0189', text], button)
    assert.equal(address(), '/messages?compose=', button)
    assert.ok(page.offers('Cancel new message'), button)
    page.unmount()
  }
})

test('with the last message that was not sent, a conversation that only this browser knows is gone', async t => {
  t.after(() => answerConfirmation(false))
  const requests = []
  const ways = {
    'the message is deleted': page => page.press('Delete'),
    'the conversation is deleted': async page => { void page.state.removeThread(page.state.selectedThread); await flushView() }
  }
  for (const [way, remove] of Object.entries(ways)) {
    const page = await failForNewNumber(t)
    gateway.updateMessageThreads = async (...request) => { requests.push(request) }
    await page.reload()
    await remove(page)
    answerConfirmation(true); await flushView()
    assert.equal(page.rows().length, 2, way)
    assert.equal(page.router.currentRoute.value.fullPath, '/messages', way)
    assert.equal(page.input, undefined, way)
    page.unmount()
  }
  assert.deepEqual(requests, [], 'the server is not asked about what it does not know')
})
