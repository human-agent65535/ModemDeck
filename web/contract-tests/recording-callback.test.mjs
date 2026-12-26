import assert from 'node:assert/strict'
import test from 'node:test'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { uiState } from '../src/state/ui.ts'
import { messageComposeContextFromReference } from '../src/router/messageRoute.ts'
import { mountShell, settle } from './helpers/app-shell.mjs'
import { loadComponent, renderAllSlots } from './helpers/component-harness.mjs'

const load = (path, components) => loadComponent(new URL(`../src/${path}.vue`, import.meta.url), {
  components, globals: { window: globalThis.window, document: globalThis.document }
})
const parts = {
  '../components/workspace/CallbackActions.vue': await load('components/workspace/CallbackActions'),
  '../components/workspace/WorkspaceDetailActions.vue': renderAllSlots,
  '../components/workspace/WorkspaceDetailHeader.vue': renderAllSlots,
  '../components/workspace/WorkspaceMasterDetail.vue': renderAllSlots
}
const views = { calls: await load('views/CallsView', parts), recordings: await load('views/RecordingsView', parts) }
const [recording] = (await createFixtureGateway().listRecordings()).items

async function open(t, call = {}, page = 'recordings') {
  const recorded = { ...recording.call, has_recordings: true, ...call }
  const list = items => async () => ({ items, meta: { limit: 50, has_more: false, next_cursor: '' } })
  const shell = await mountShell(t, `/${page}?selected=${page === 'calls' ? recorded.id : recording.id}`, {
    listRecordings: list([{ ...recording, call: recorded }]), listCalls: list([recorded])
  }, views)
  await settle(); await settle()
  return {
    shell,
    offers: labels => labels.map(label => shell.nodes(node => node.tag === 'button' && node.props['aria-label'] === label).length)
  }
}

for (const page of ['calls', 'recordings']) test(`calling back and writing start from the details on the page of ${page}`, async t => {
  const { shell } = await open(t, { direction: 'incoming', remote_number: '+12025550177', display_name: 'Courier' }, page)
  await shell.press('Call back Courier')
  assert.deepEqual(
    [uiState.dialTarget, uiState.dialLabel, uiState.dialLineKey, uiState.dialImmediately],
    ['+12025550177', 'Courier', recording.call.line_id, true]
  )
  await shell.press('Message Courier')
  const { name, query } = shell.router.currentRoute.value
  assert.equal(name, 'messages')
  assert.deepEqual(messageComposeContextFromReference(query.compose), {
    recipient: '+12025550177', name: 'Courier', lineKey: recording.call.line_id
  })
})

test('a number that nobody has saved is not passed on as a name', async t => {
  const { shell } = await open(t, { direction: 'incoming', remote_number: '+12025550177', display_name: undefined })
  await shell.press('Call back +1 202 555 0177')
  assert.deepEqual([uiState.dialTarget, uiState.dialLabel], ['+12025550177', ''])
  await shell.press('Message +1 202 555 0177')
  const context = messageComposeContextFromReference(shell.router.currentRoute.value.query.compose)
  assert.deepEqual([context.recipient, context.name], ['+12025550177', ''])
})

test('a message is not written on a line that is gone', async t => {
  const { shell } = await open(t, { line_id: 'line-of-old', remote_number: '+12025550177', display_name: 'Courier' })
  await shell.press('Message Courier')
  assert.equal(messageComposeContextFromReference(shell.router.currentRoute.value.query.compose).lineKey, '')
})

test('a call that somebody made is offered to be made again, and one without a number not at all', async t => {
  const made = await open(t, { direction: 'outgoing', remote_number: '+12025550177', display_name: 'Courier' })
  assert.deepEqual(made.offers(['Call Courier again', 'Call back Courier']), [1, 0])
})

test('a recorded caller without a number can neither be called back nor written to', async t => {
  const hidden = await open(t, { direction: 'incoming', remote_number: '', display_name: undefined })
  assert.deepEqual(hidden.offers(['Call back Unknown number', 'Message Unknown number']), [0, 0])
})
