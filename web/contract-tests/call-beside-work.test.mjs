import assert from 'node:assert/strict'
import test from 'node:test'
import { h, nextTick, toRaw } from 'vue'
import { gateway } from '../src/api/client.ts'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { i18n } from '../src/i18n/index.ts'
import { callState } from '../src/state/call.ts'
import { callMediaState } from '../src/state/callMedia.ts'
import { callRecordingState } from '../src/state/recording.ts'
import { minimizeCallSurface, resetUIState, showCallSurface, uiState } from '../src/state/ui.ts'
import { loadBootstrap, loadContactIndex, resetWorkspaceState } from '../src/state/workspace.ts'
import { createTestRenderer, findNodes, hasClass, loadComponent, textOf } from './helpers/component-harness.mjs'

// What somebody does beside a call, or with it while they do something else: the real panel, pill and editor.
class HTMLElement {}
class HTMLInputElement extends HTMLElement {}
const keyListeners = new Set()
let phone = false
const window = {
  location: { search: '' },
  matchMedia: query => ({ matches: query.includes('min-width') && !phone, addEventListener() {}, removeEventListener() {} }),
  setInterval: () => 0, clearInterval() {}, setTimeout, clearTimeout,
  addEventListener(type, listener) { if (type === 'keydown') keyListeners.add(listener) },
  removeEventListener(_type, listener) { keyListeners.delete(listener) }
}
const document = { activeElement: null, body: {}, querySelector: () => null, querySelectorAll: () => [] }
Object.assign(globalThis, { window, document })
const globals = { window, document, HTMLElement, HTMLInputElement }
const load = (name, components) =>
  loadComponent(new URL(`../src/components/${name}.vue`, import.meta.url), { globals, components })
const editor = await load('ContactEditor', { './OverlayDialog.vue': await load('OverlayDialog') })
const Panel = await load('DialerPanel', {
  './CallSurface.vue': await load('CallSurface'),
  './CallerContactEditor.vue': await load('CallerContactEditor', { './ContactEditor.vue': editor })
})
const Pill = await load('ActiveCallPill')

const settle = async () => {
  for (let i = 0; i < 4; i += 1) await new Promise(resolve => setImmediate(resolve))
  await nextTick()
}
let calls = 0
const inCall = {
  line_id: 'line-fixture-main', direction: 'incoming', remote_number: '+12025550177',
  phase: 'active', control_state: 'owned', media_available: false,
  created_at: new Date().toISOString(), active_at: new Date().toISOString()
}

async function mount(t, session = {}, { onPhone = false } = {}) {
  phone = onPhone
  const original = { ...gateway }
  const done = []
  const demo = createFixtureGateway()
  Object.assign(gateway, demo, {
    callAction: async (_id, action) => { done.push(action) },
    sendDTMF: async (_id, digit) => { done.push(digit) },
    async createContact(input) {
      const saved = await demo.createContact(JSON.parse(JSON.stringify(input)))
      // The demo server would keep them for the tests that follow.
      t.after(() => demo.deleteContact(saved.id))
      return saved
    },
    renewCallLease: async id => ({ call_id: id, expires_at: '' })
  })
  await Promise.all([loadBootstrap(true), loadContactIndex()])
  calls += 1
  callState.session = { id: `call-${calls}`, ...inCall, ...session }
  callState.owned = callState.session.control_state === 'owned'
  callMediaState.status = 'active'
  showCallSurface()
  const container = Object.assign({ children: [], props: {} }, { tag: 'main' })
  const { createApp, body } = createTestRenderer()
  const app = createApp({ render: () => [
    h(Panel, { permanent: false, nonModal: !onPhone }),
    callState.session && uiState.callMinimized ? h(Pill, { ringing: callState.session.phase === 'ringing' }) : null
  ] })
  app.use(i18n)
  app.mount(container)
  t.after(() => {
    app.unmount()
    Object.assign(gateway, original)
    Object.assign(callState, { session: null, owned: false, busy: false, pendingAction: '', dtmfDigits: '' })
    Object.assign(callMediaState, { status: 'idle', muted: false })
    Object.assign(callRecordingState, { callID: '', recordingStatus: 'off' })
    resetUIState()
    resetWorkspaceState()
  })
  await settle()
  const nodes = predicate => [container, body].flatMap(root => findNodes(root, predicate))
  const buttons = (root = '') => (root ? nodes(node => hasClass(node, root)) : [container, body])
    .flatMap(node => findNodes(node, ({ tag }) => tag === 'button'))
  const label = button => button.props['aria-label'] || textOf(button).trim()
  return {
    done, nodes, labels: root => buttons(root).map(label),
    offers: name => buttons().some(button => label(button) === name && !button.props.disabled),
    async press(name) {
      const button = buttons().find(candidate => label(candidate) === name)
      assert.ok(button && !button.props.disabled, `“${name}” can be pressed`)
      button.props.onClick({})
      await settle()
    },
    async type(key, { target = {}, ...event } = {}) {
      let taken = false
      for (const listener of keyListeners) listener({ key, target, preventDefault() { taken = true }, ...event })
      await settle()
      return taken
    },
    /** The name over the call, as large as it gets. */
    caller: () => textOf(nodes(node => hasClass(node, 'call-surface__name'))[0]),
    fields: () => nodes(node => hasClass(node, 'overlay-dialog'))
      .flatMap(dialog => findNodes(dialog, ({ tag }) => tag === 'input')),
    async write(field, text) {
      const input = toRaw(field)
      input.value = text
      input.dispatchEvent({ type: 'input', target: input })
      await settle()
    },
    async save() {
      nodes(node => node.tag === 'form')[0].props.onSubmit({ preventDefault() {} })
      await settle()
    }
  }
}

test('a call that was put away can be muted and ended from its pill, which says when it is recorded', async t => {
  const shell = await mount(t, { display_name: 'Mom' })
  minimizeCallSurface()
  await settle()
  assert.deepEqual(shell.labels('active-call-pill'), ['Return to call · Mom · 00:00', 'Mute microphone', 'End call'])
  Object.assign(callRecordingState, { callID: callState.session.id, recordingStatus: 'recording' })
  await settle()
  assert.equal(shell.labels('active-call-pill')[0], 'Return to call · Mom · 00:00 · Recording')

  await shell.press('End call')
  assert.deepEqual(shell.done, ['hangup'])
  assert.equal(uiState.callMinimized, true)
  await shell.press('Return to call · Mom · 00:00 · Recording')
  assert.equal(uiState.callMinimized, false)
})

for (const [what, session] of [
  ['that still rings', { phase: 'ringing', control_state: 'available', active_at: undefined }],
  ['that was answered on another device', { control_state: 'occupied' }]
]) {
  test(`the pill of a call ${what} only opens it`, async t => {
    const shell = await mount(t, session)
    minimizeCallSurface()
    await settle()
    assert.equal(shell.labels('active-call-pill').length, 1)
  })
}

test('while the keypad is open, the keys of the computer are sent, unless somebody writes elsewhere', async t => {
  const shell = await mount(t)
  assert.equal(await shell.type('5'), false)
  await shell.press('In-call keypad')
  const field = { closest: selector => selector.includes('input') ? field : null }
  assert.deepEqual([
    await shell.type('7'), await shell.type('*', { shiftKey: true }), await shell.type('#', { altKey: true }),
    await shell.type('8', { target: field }), await shell.type('0', { metaKey: true }),
    await shell.type('1', { altKey: true }), await shell.type('2', { repeat: true }), await shell.type('a')
  ], [true, true, true, false, false, false, false, false])
  assert.deepEqual(shell.done, ['7', '*', '#'])
  assert.equal(callState.dtmfDigits, '7*#')
})

test('digits typed in a dialog over the page stay out of the call, those typed at the call are sent', async t => {
  const shell = await mount(t)
  await shell.press('In-call keypad')
  const inDialog = holdsTheCall => {
    const dialog = { querySelector: selector => holdsTheCall && selector === '.call-surface' ? {} : null }
    return { closest: selector => selector.includes('dialog') ? dialog : null }
  }
  assert.deepEqual([
    await shell.type('5', { target: inDialog(false) }), await shell.type('6', { target: inDialog(true) })
  ], [false, true])
  assert.deepEqual(shell.done, ['6'])
})

for (const [what, session] of [
  ['another call that is on another device', { id: 'elsewhere', control_state: 'occupied' }],
  ['another call that is here', { id: 'here' }]
]) {
  test(`the keypad of a call closes when ${what} takes its place`, async t => {
    const shell = await mount(t)
    await shell.press('In-call keypad')
    callState.session = { ...callState.session, ...session }
    callState.owned = callState.session.control_state === 'owned'
    await settle()
    assert.equal(await shell.type('5'), false)
    assert.deepEqual(shell.nodes(node => hasClass(node, 'call-surface__dtmf')), [])
    assert.deepEqual(shell.done, [])
  })
}

for (const onPhone of [false, true]) {
  test(`whoever calls and is not saved can be saved during the call, ${onPhone ? 'on a phone' : 'on a computer'}`, async t => {
    const shell = await mount(t, {}, { onPhone })
    assert.notEqual(shell.caller(), 'Courier')
    await shell.press('Save as contact')
    // On a phone the call would cover what is written.
    assert.equal(uiState.callMinimized, onPhone)
    const [name] = shell.fields().filter(field => field.props.autocomplete === 'name')
    assert.deepEqual(shell.fields().filter(field => field.props.type === 'tel').map(field => toRaw(field).value), [inCall.remote_number])
    await shell.write(name, 'Courier')
    await shell.save()
    assert.deepEqual([shell.fields().length, uiState.callMinimized, shell.caller()], [0, false, 'Courier'])
    assert.equal(shell.offers('Save as contact'), false)
    assert.deepEqual([shell.done, callState.session.phase], [[], 'active'])
  })
}

test('what is written about a caller stays when the call ends meanwhile', async t => {
  const shell = await mount(t)
  await shell.press('Save as contact')
  const name = () => shell.fields().find(field => field.props.autocomplete === 'name')
  await shell.write(name(), 'Courier')
  callState.session = null
  await settle()
  assert.equal(toRaw(name()).value, 'Courier')
})

for (const [what, session] of [
  ['has a contact already', { remote_number: '+12025550103' }],
  ['does not show a number', { remote_number: '' }],
  ['still waits for an answer', { phase: 'ringing', control_state: 'available', active_at: undefined }]
]) {
  test(`a caller who ${what} is not offered to be saved`, async t => {
    const shell = await mount(t, session)
    assert.equal(shell.offers('Save as contact'), false)
  })
}
