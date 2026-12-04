import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import test from 'node:test'
import { ApiError } from '../src/api/types.ts'
import {
  sendOutcomeUnknown,
  sendRequestAlreadyUsed,
  useMessageComposer
} from '../src/composables/useMessageComposer.ts'

const target = { thread_key: 'A', line_id: 'line-a', to: '+12025550101' }
function sendingComposer() {
  const composer = useMessageComposer()
  composer.openThread('A')
  composer.text.value = 'first'
  return { composer, send: composer.beginSend(target) }
}

test('a draft has one owner across thread changes, composing new and cancellation', () => {
  const c = useMessageComposer()
  c.openThread('A'); c.text.value = 'old'
  c.openThread('B'); c.text.value = 'B draft'
  c.openThread('A'); c.text.value = 'edited'
  c.openCompose('new'); c.text.value = 'discard this'
  c.openThread('A')
  assert.equal(c.text.value, 'edited')
  c.openThread('B')
  assert.equal(c.text.value, 'B draft')
  c.openCompose('new')
  assert.equal(c.text.value, '')
})

test('success clears only its draft, wherever it is displayed, without reclaiming a later visit', () => {
  for (const returnBeforeSuccess of [false, true]) {
    const { composer: c, send } = sendingComposer()
    c.openThread('B'); c.text.value = 'B draft'
    if (returnBeforeSuccess) c.openThread('A')
    assert.equal(c.succeed(send), false, 'navigation ends the send’s presentation ownership')
    c.openThread('A')
    assert.equal(c.text.value, '')
    c.openThread('B')
    assert.equal(c.text.value, 'B draft')
    c.openThread('A'); c.openCompose('new'); c.openThread('A')
    assert.equal(c.text.value, '', 'accepted text cannot reappear after composing new')
  }
})

test('normal success can still present after clearing, and settles only once', () => {
  const { composer: c, send } = sendingComposer()
  assert.equal(c.succeed(send), true)
  assert.equal(c.text.value, '')
  assert.equal(c.isCurrent(send), true, 'clearing is not a user edit')
  assert.equal(c.sending.value, false)
  c.text.value = 'next'
  assert.equal(c.isCurrent(send), false)
  assert.equal(c.succeed(send), false)
  c.fail(send, 'late error', false)
  assert.equal(c.text.value, 'next')
  assert.equal(c.error.value, '')
})

test('later edits are preserved even when their final text equals the sent text', () => {
  for (const replacement of ['next', 'first']) {
    const { composer: c, send } = sendingComposer()
    c.openThread('B'); c.openThread('A')
    c.text.value = 'intermediate'
    c.text.value = replacement
    c.openThread('B')
    assert.equal(c.succeed(send), false)
    c.openThread('A')
    assert.equal(c.text.value, replacement)
  }
})

test('new-message destination edits invalidate both clearing and completion effects', () => {
  for (const field of ['recipient', 'lineID']) {
    const c = useMessageComposer()
    c.openCompose('new', target.to)
    c.lineID.value = target.line_id
    c.text.value = 'body'
    const send = c.beginSend({ to: c.recipient.value, line_id: c.lineID.value })
    c[field].value = field === 'recipient' ? '+12025550102' : 'line-b'
    assert.equal(c.succeed(send), false)
    assert.equal(c.text.value, 'body')
    assert.equal(send.input.to, target.to)
    assert.equal(send.input.line_id, target.line_id)
  }
})

test('failure belongs to the original unedited draft, not the currently open conversation', () => {
  const { composer: c, send } = sendingComposer()
  c.openThread('B')
  assert.equal(c.beginSend(target), null, 'another view cannot duplicate the pending send')
  c.fail(send, 'send failed', false)
  assert.equal(c.error.value, '')
  assert.equal(c.sending.value, false)
  c.openThread('A')
  assert.equal(c.text.value, 'first')
  assert.equal(c.error.value, 'send failed')
  c.text.value = 'edited'
  assert.equal(c.error.value, '')
  const retry = c.beginSend(target)
  c.text.value = 'newer'
  c.fail(retry, 'old error', false)
  assert.equal(c.text.value, 'newer')
  assert.equal(c.error.value, '')
})

test('cancelled compose, deleted threads and disposed pages cannot be revived by late results', () => {
  const c = useMessageComposer()
  c.openCompose('same-route', target.to); c.text.value = 'old compose'
  const send = c.beginSend(target)
  c.close(); c.openCompose('same-route', target.to); c.text.value = 'new compose'
  assert.equal(c.succeed(send), false)
  assert.equal(c.text.value, 'new compose')
  c.openThread('A'); c.text.value = 'deleted'
  const deleted = c.beginSend(target)
  c.forgetThread('A'); c.openThread('A')
  c.fail(deleted, 'old error', false)
  assert.equal(c.text.value, '')
  assert.equal(c.error.value, '')
  c.text.value = 'last'
  const disposed = c.beginSend(target)
  c.dispose()
  assert.equal(c.succeed(disposed), false)
  assert.equal(c.isCurrent(disposed), false)
})

test('retrying a message whose send outcome is unknown reuses its request ID', () => {
  const { composer: c, send } = sendingComposer()
  assert.match(send.input.request_id, /^[0-9a-f-]{36}$/)

  // A timeout may hide an accepted send, so the retry must be replayable.
  c.fail(send, 'timed out', sendOutcomeUnknown(new ApiError('timeout', 0, 'request_timeout')))
  const retry = c.beginSend(target)
  assert.equal(retry.input.request_id, send.input.request_id)

  // Editing and restoring the text is still the same message.
  c.fail(retry, 'gateway timeout', sendOutcomeUnknown(new ApiError('bad gateway', 504)))
  c.text.value = 'firs'
  c.text.value = 'first'
  const restored = c.beginSend(target)
  assert.equal(restored.input.request_id, send.input.request_id)
  c.fail(restored, 'dropped', sendOutcomeUnknown(new TypeError('network')))

  // A different text or recipient is a different message.
  c.text.value = 'second'
  const edited = c.beginSend(target)
  assert.notEqual(edited.input.request_id, send.input.request_id)
  c.fail(edited, 'dropped', true)
  const redirected = c.beginSend({ ...target, to: '+12025550102' })
  assert.notEqual(redirected.input.request_id, edited.input.request_id)

  // After the send is confirmed the same text is a new message.
  assert.equal(c.succeed(redirected), true)
  c.text.value = 'second'
  const again = c.beginSend({ ...target, to: '+12025550102' })
  assert.notEqual(again.input.request_id, redirected.input.request_id)
})

test('a send the server finally rejected retries under a new request ID', () => {
  for (const error of [
    new ApiError('invalid recipient', 400, 'invalid_argument'),
    new ApiError('forbidden', 403, 'forbidden'),
    new ApiError('line missing', 404, 'line_not_found'),
    new ApiError('precondition', 412, 'failed_precondition'),
    new ApiError('network rejected', 422, 'network_rejected')
  ]) {
    const { composer: c, send } = sendingComposer()
    assert.equal(sendOutcomeUnknown(error), false)
    c.fail(send, 'failed', sendOutcomeUnknown(error))
    const retry = c.beginSend(target)
    assert.notEqual(retry.input.request_id, send.input.request_id)
  }
})

test('a server or transport failure keeps the request ID because the SMS may have gone out', () => {
  for (const error of [
    new TypeError('network'),
    new ApiError('timeout', 0, 'request_timeout'),
    new ApiError('request timeout', 408),
    new ApiError('in progress', 409, 'conflict'),
    new ApiError('internal', 500, 'internal'),
    new ApiError('bad gateway', 502),
    // An Agent transport failure is recorded as indeterminate and answered with 503.
    new ApiError('host agent is unavailable', 503, 'unavailable'),
    new ApiError('gateway timeout', 504)
  ]) {
    const { composer: c, send } = sendingComposer()
    assert.equal(sendOutcomeUnknown(error), true)
    c.fail(send, 'failed', sendOutcomeUnknown(error))
    const retry = c.beginSend(target)
    assert.equal(retry.input.request_id, send.input.request_id)
  }
})

test('a reused request ID refusal tells the person to check the conversation or change the text', async () => {
  assert.equal(sendRequestAlreadyUsed(new ApiError('already used', 409, 'conflict')), true)
  for (const error of [
    new ApiError('unavailable', 503, 'unavailable'),
    new ApiError('invalid', 400, 'invalid_argument'),
    new TypeError('network')
  ]) assert.equal(sendRequestAlreadyUsed(error), false)

  // The unchanged draft keeps its ID after a 409, and changing the text gets a new one.
  const { composer: c, send } = sendingComposer()
  c.fail(send, 'already used', sendOutcomeUnknown(new ApiError('already used', 409, 'conflict')))
  const retry = c.beginSend(target)
  assert.equal(retry.input.request_id, send.input.request_id)
  c.fail(retry, 'already used', true)
  c.text.value = 'first, again'
  assert.notEqual(c.beginSend(target).input.request_id, send.input.request_id)

  const view = await readFile(new URL('../src/views/MessagesView.vue', import.meta.url), 'utf8')
  assert.match(
    view,
    /sendRequestAlreadyUsed\(error\)\s*\?\s*t\('messages\.sendAlreadySubmitted'\)/
  )
})
