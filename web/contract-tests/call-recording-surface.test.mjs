import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'
import vm from 'node:vm'
import ts from 'typescript'
import { nextTick } from 'vue'
import { gateway } from '../src/api/client.ts'
import { i18n, translate } from '../src/i18n/index.ts'
import {
  callState,
  initializeCallRuntime,
  requestActiveCallRefresh,
  shutdownCallRuntime
} from '../src/state/call.ts'
import { refreshRecordingWorkspace, resetRecordingState } from '../src/state/recording.ts'
import { serverCodeMessage } from '../src/utils/errorMessage.ts'
import { findNodes, loadComponent, mountComponent } from './helpers/component-harness.mjs'

const source = readFileSync(new URL('../src/components/CallSurface.vue', import.meta.url), 'utf8').split('<script setup lang="ts">')[1].split('</script>')[0]
const ast = ts.createSourceFile('surface.ts', source, ts.ScriptTarget.Latest, true)
const names = new Set(['isTestCall', 'owned', 'busy', 'active', 'outgoingBeforeAnswer', 'recordingAdjustable', 'recordingControlReady', 'recordingLabel'])
const selected = ast.statements.filter(statement =>
  (ts.isVariableStatement(statement) && statement.declarationList.declarations.some(declaration => names.has(declaration.name.getText(ast)))) ||
  (ts.isFunctionDeclaration(statement) && statement.name?.text === 'toggleRecording')
)
const code = ts.transpileModule(selected.map(statement => statement.getText(ast)).join('\n'), { compilerOptions: { target: ts.ScriptTarget.ES2022 } }).outputText
function harness() {
  const changes = []
  const ctx = vm.createContext({
    computed: get => ({ get value() { return get() } }),
    callTestSession: { value: null },
    session: { value: { id: 'call-1', phase: 'dialing', direction: 'outgoing' } },
    terminal: { value: false }, occupied: { value: false },
    callState: { owned: true, busy: false, pendingAction: '', outgoingRecordingEnabled: undefined },
    callRecordingState: { callID: 'call-1', status: 'ready', segmentsStatus: 'ready', enabled: false, recordingStatus: 'off', busy: false },
    t: key => key,
    serverCodeMessage,
    setCallRecordingEnabled: enabled => changes.push(enabled)
  })
  vm.runInContext(code, ctx)
  return { ctx, changes, value: name => vm.runInContext(`${name}.value`, ctx), toggle: () => vm.runInContext('toggleRecording()', ctx) }
}
for (const enabled of [true, false]) {
  test(`recording (${enabled}) is read-only while preparing and adjustable once the outgoing call dials`, () => {
    const h = harness()
    h.ctx.callState.pendingAction = 'dial'
    h.ctx.callState.outgoingRecordingEnabled = enabled
    h.ctx.callRecordingState.enabled = !enabled
    assert.equal(h.value('recordingLabel'), enabled ? 'dialer.recordingEnabled' : 'dialer.recordingDisabled')
    assert.equal(h.value('recordingAdjustable'), false)
    h.toggle()
    assert.deepEqual(h.changes, [])
    h.ctx.callState.pendingAction = ''
    h.ctx.callRecordingState.enabled = enabled
    // Matches iOS: the server accepts the change before answer and applies it when the call connects.
    for (const phase of ['connecting', 'dialing', 'ringing-out']) {
      h.ctx.session.value.phase = phase
      assert.equal(h.value('recordingLabel'), enabled ? 'dialer.recordingEnabled' : 'dialer.recordingDisabled')
      assert.equal(h.value('recordingAdjustable'), true)
      h.toggle()
    }
    assert.deepEqual(h.changes, [!enabled, !enabled, !enabled])
  })
}
test('incoming calls stay read-only until answered', () => {
  const h = harness()
  h.ctx.session.value.direction = 'incoming'
  for (const phase of ['ringing', 'connecting']) {
    h.ctx.session.value.phase = phase
    assert.equal(h.value('recordingAdjustable'), false)
    h.toggle()
  }
  assert.deepEqual(h.changes, [])
})
test('pre-answer toggle reports that it is applying', () => {
  const h = harness()
  h.ctx.callRecordingState.busy = true
  assert.equal(h.value('recordingLabel'), 'calls.applyingRecording')
})
test('active toggle uses server state and waits for authority, busy operations and ownership', () => {
  const h = harness()
  h.ctx.session.value.phase = 'active'
  assert.equal(h.value('recordingAdjustable'), true)
  h.toggle()
  assert.deepEqual(h.changes, [true])
  h.ctx.callRecordingState.enabled = true
  h.toggle()
  assert.deepEqual(h.changes, [true, false])
  for (const mutate of [
    () => { h.ctx.callRecordingState.busy = true },
    () => { h.ctx.callRecordingState.busy = false; h.ctx.callState.busy = true },
    () => { h.ctx.callState.busy = false; h.ctx.callRecordingState.callID = 'another-call' },
    () => { h.ctx.callRecordingState.callID = 'call-1'; h.ctx.callState.owned = false }
  ]) { mutate(); h.toggle() }
  assert.deepEqual(h.changes, [true, false])
})
test('preparing has no false default before server response and post-commit ignores its old snapshot', () => {
  const h = harness()
  h.ctx.callState.pendingAction = 'dial'
  assert.equal(h.value('recordingLabel'), '')
  h.ctx.callState.outgoingRecordingEnabled = true
  h.ctx.callState.pendingAction = ''
  assert.equal(h.value('recordingLabel'), 'dialer.recordingDisabled')
  h.ctx.callRecordingState.callID = 'previous-call'
  assert.equal(h.value('recordingLabel'), '')
})
test('active recording status preserves applying and failure feedback', () => {
  const h = harness()
  h.ctx.session.value.phase = 'active'
  h.ctx.callRecordingState.busy = true
  assert.equal(h.value('recordingLabel'), 'calls.applyingRecording')
  h.ctx.callRecordingState.busy = false
  h.ctx.callRecordingState.recordingStatus = 'failed'
  assert.equal(h.value('recordingLabel'), 'calls.recordingFailed')
  h.ctx.callRecordingState.recordingStatus = 'recording'
  assert.equal(h.value('recordingLabel'), 'calls.recordingActive')
})


test('diagnostics use the shared call surface without exposing real recording controls', () => {
  const h = harness()
  h.ctx.callTestSession.value = { id: 'call-1' }
  h.ctx.session.value.phase = 'active'
  h.ctx.session.value.control_state = 'owned'
  h.ctx.callRecordingState.enabled = true
  h.ctx.callRecordingState.recordingStatus = 'recording'
  assert.equal(h.value('recordingAdjustable'), false)
  assert.equal(h.value('recordingLabel'), '')
  h.toggle()
  assert.deepEqual(h.changes, [])
})

test('a recording that does not start says why', async t => {
  const original = { fetch: globalThis.fetch, gateway: { ...gateway } }
  const json = (status, body) => new Response(JSON.stringify(body), {
    status, headers: { 'Content-Type': 'application/json' }
  })
  const server = { call_id: 'call-1', enabled: false, status: 'off' }
  globalThis.fetch = async (path, init) => init.method === 'PUT'
    ? json(503, { code: 'media_unavailable', message: 'The modem media endpoint is unavailable', state: server })
    : json(200, path.startsWith('/api/v1/recordings')
      ? { recordings: [], meta: { limit: 50, next_cursor: '', has_more: false } }
      : { state: server, segments: [] })
  gateway.getActiveCallSnapshot = async () => ({
    calls: [{
      id: 'call-1', line_id: 'line-main', direction: 'outgoing', remote_number: '+12025550101', phase: 'active',
      control_state: 'owned', media_available: false, created_at: '2026-12-24T00:00:00Z', active_at: '2026-12-24T00:00:02Z'
    }],
    reservations: []
  })
  gateway.renewCallLease = async id => ({ call_id: id, expires_at: '' })
  const window = { setInterval, clearInterval, addEventListener() {}, removeEventListener() {} }
  const CallSurface = await loadComponent(
    new URL('../src/components/CallSurface.vue', import.meta.url), { globals: { window } }
  )
  const settle = async () => { await new Promise(resolve => setTimeout(resolve, 5)); await nextTick() }
  initializeCallRuntime()
  await requestActiveCallRefresh()
  await settle()
  const view = mountComponent(CallSurface, { props: { session: callState.session }, plugins: [i18n] })
  t.after(() => {
    view.unmount()
    shutdownCallRuntime()
    resetRecordingState()
    globalThis.fetch = original.fetch
    Object.assign(gateway, original.gateway)
  })
  const shown = role => findNodes(view.container, node => node.tag === 'p' && node.props.role === role)
    .map(node => node.text)

  const [record] = findNodes(view.container, node => node.props['aria-label'] === translate('calls.record'))
  assert.equal(record.props.disabled, false)
  record.props.onClick()
  await settle()
  assert.deepEqual(shown('alert'), ['Call audio from the modem isn\'t available right now.'])

  // The server starts most recordings after its answer, and reports a failure with the state.
  Object.assign(server, { enabled: true, status: 'failed', last_error_code: 'storage_io' })
  await refreshRecordingWorkspace()
  await settle()
  assert.deepEqual(shown('status'), [
    'Recording failed · The server can\'t write to its storage. Check its free space.'
  ])
})
