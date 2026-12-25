import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import test from 'node:test'
import { nextTick } from 'vue'

import { gateway } from '../src/api/client.ts'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { i18n } from '../src/i18n/index.ts'
import {
  callState,
  dial,
  initializeCallRuntime,
  lineIsOccupied,
  occupiedLineIDs,
  requestActiveCallRefresh,
  selectForegroundSession,
  shutdownCallRuntime
} from '../src/state/call.ts'
import { callMediaState } from '../src/state/callMedia.ts'
import { bootstrapResource } from '../src/state/workspace.ts'
import { findNodes, hasClass, loadComponent, mountComponent, textOf } from './helpers/component-harness.mjs'

function call(overrides) {
  return {
    id: 'call-default',
    line_id: 'line-default',
    direction: 'incoming',
    remote_number: '+818000000000',
    phase: 'ringing',
    control_state: 'available',
    media_available: false,
    created_at: '2026-07-29T00:00:00Z',
    ...overrides
  }
}

function reservation(overrides = {}) {
  return {
    request_id: 'request-default',
    line_id: 'line-reserved',
    control_state: 'occupied',
    created_at: '2026-07-29T00:00:00Z',
    ...overrides
  }
}

test('foreground selection prefers owned, then answerable, then occupied calls', () => {
  const occupied = call({
    id: 'call-occupied',
    line_id: 'line-occupied',
    phase: 'active',
    control_state: 'occupied'
  })
  const incoming = call({
    id: 'call-incoming',
    line_id: 'line-incoming'
  })
  const owned = call({
    id: 'call-owned',
    line_id: 'line-owned',
    direction: 'outgoing',
    phase: 'active',
    control_state: 'owned'
  })

  assert.equal(
    selectForegroundSession([occupied, incoming, owned], occupied.id)?.id,
    owned.id
  )
  assert.equal(
    selectForegroundSession([occupied, incoming], occupied.id)?.id,
    incoming.id
  )
  assert.equal(
    selectForegroundSession([occupied], occupied.id)?.id,
    occupied.id
  )
})

test('foreground remains stable among calls with the same priority', () => {
  const first = call({
    id: 'call-first',
    line_id: 'line-first',
    phase: 'active',
    control_state: 'occupied'
  })
  const second = call({
    id: 'call-second',
    line_id: 'line-second',
    phase: 'active',
    control_state: 'occupied'
  })

  assert.equal(
    selectForegroundSession([first, second], second.id)?.id,
    second.id
  )
})

test('line occupancy merges calls and reservations and deduplicates by line', () => {
  const calls = [
    call({ id: 'call-1', line_id: 'line-1' }),
    call({ id: 'call-2', line_id: 'line-2', control_state: 'occupied' }),
    call({ id: 'call-ended', line_id: 'line-ended', phase: 'ended' })
  ]
  const reservations = [
    reservation({ request_id: 'request-2', line_id: 'line-2' }),
    reservation({ request_id: 'request-3', line_id: 'line-3' })
  ]
  const lines = occupiedLineIDs(calls, reservations)

  assert.deepEqual([...lines].sort(), ['line-1', 'line-2', 'line-3'])
  assert.equal(lineIsOccupied('line-3', calls, reservations), true)
  assert.equal(lineIsOccupied('line-ended', calls, reservations), false)
})

test('SSE reconciliation stores reservations without turning them into calls', async () => {
  const originalGetActiveCallSnapshot = gateway.getActiveCallSnapshot
  const occupied = call({
    id: 'call-occupied',
    line_id: 'line-occupied',
    phase: 'active',
    control_state: 'occupied'
  })
  const incoming = call({
    id: 'call-incoming',
    line_id: 'line-incoming'
  })
  const owned = call({
    id: 'call-owned',
    line_id: 'line-owned',
    direction: 'outgoing',
    phase: 'active',
    control_state: 'owned'
  })
  const pending = reservation()
  let snapshot = { calls: [], reservations: [pending] }
  gateway.getActiveCallSnapshot = async () => snapshot

  try {
    initializeCallRuntime()
    await requestActiveCallRefresh()
    assert.deepEqual(callState.sessions, [])
    assert.deepEqual(callState.reservations, [pending])
    assert.equal(callState.session, null)
    assert.equal(callState.owned, false)

    snapshot = { calls: [occupied, incoming], reservations: [pending] }
    await requestActiveCallRefresh()
    assert.deepEqual(
      callState.sessions.map(session => session.id),
      [occupied.id, incoming.id]
    )
    assert.deepEqual(callState.reservations, [pending])
    assert.equal(callState.session?.id, incoming.id)
    assert.equal(callState.owned, false)

    snapshot = {
      calls: [occupied, incoming, owned],
      reservations: []
    }
    await requestActiveCallRefresh()
    assert.deepEqual(
      callState.sessions.map(session => session.id),
      [occupied.id, incoming.id, owned.id]
    )
    assert.equal(callState.session?.id, owned.id)
    assert.equal(callState.owned, true)
  } finally {
    shutdownCallRuntime()
    gateway.getActiveCallSnapshot = originalGetActiveCallSnapshot
  }
})

test('a second call can be declined from the list without touching the call in progress', async t => {
  const original = {
    snapshot: gateway.getActiveCallSnapshot, action: gateway.callAction, lease: gateway.renewCallLease
  }
  const talking = call({ id: 'call-talking', line_id: 'line-1', phase: 'active', control_state: 'owned' })
  const second = call({ id: 'call-second', line_id: 'line-2' })
  let snapshot = { calls: [talking, second], reservations: [] }
  const actions = []
  gateway.getActiveCallSnapshot = async () => snapshot
  gateway.renewCallLease = async id => ({ call_id: id, expires_at: '' })
  gateway.callAction = async (id, action) => {
    actions.push([id, action])
    snapshot = { calls: [talking], reservations: [] }
  }
  const window = { setInterval, clearInterval, addEventListener() {}, removeEventListener() {} }
  const CallSurface = await loadComponent(
    new URL('../src/components/CallSurface.vue', import.meta.url), { globals: { window } }
  )
  initializeCallRuntime()
  await requestActiveCallRefresh()
  const view = mountComponent(CallSurface, { props: { session: callState.session }, plugins: [i18n] })
  t.after(() => {
    view.unmount()
    shutdownCallRuntime()
    gateway.getActiveCallSnapshot = original.snapshot
    gateway.callAction = original.action
    gateway.renewCallLease = original.lease
  })
  const rows = () => findNodes(view.container, node => node.tag === 'li')
  const decline = row => findNodes(row, node => node.props['aria-label'] === i18n.global.t('calls.reject'))

  assert.equal(rows().length, 2)
  assert.equal(decline(rows()[0]).length, 0)
  assert.equal(decline(rows()[1]).length, 1)
  // Nobody has taken the second call yet.
  assert.equal(findNodes(rows()[1], node => node.text === i18n.global.t('calls.controlledElsewhere')).length, 0)

  await decline(rows()[1])[0].props.onClick()
  assert.deepEqual(actions, [['call-second', 'reject']])
  assert.deepEqual(callState.sessions.map(session => session.id), ['call-talking'])
  assert.equal(callState.session?.id, 'call-talking')
  assert.equal(callState.session?.phase, 'active')
  assert.equal(callState.busy, false)
})

test('a call can be answered, declined and ended while the server cannot read the modems', async t => {
  const original = {
    snapshot: gateway.getActiveCallSnapshot, action: gateway.callAction, lease: gateway.renewCallLease,
    bootstrap: bootstrapResource.data, status: bootstrapResource.status
  }
  // What the server reports then: every line as unable to do anything.
  const unable = { dial: false, answer: false, reject: false, hangup: false, dtmf: false, media: false, message: false }
  const bootstrap = await createFixtureGateway().getBootstrap()
  bootstrapResource.data = {
    ...bootstrap,
    capabilities: { ...bootstrap.capabilities, agent_connected: false, dial: false, message: false, wss_audio: false },
    lines: ['line-1', 'line-2'].map(id => ({ ...bootstrap.lines[0], id, capabilities: unable }))
  }
  bootstrapResource.status = 'ready'
  const talking = call({ id: 'call-talking', line_id: 'line-1', phase: 'active', control_state: 'owned' })
  const second = call({ id: 'call-second', line_id: 'line-2' })
  let snapshot = { calls: [talking, second], reservations: [] }
  const actions = []
  gateway.getActiveCallSnapshot = async () => snapshot
  gateway.renewCallLease = async id => ({ call_id: id, expires_at: '' })
  gateway.callAction = async (id, action) => { actions.push([id, action]) }
  const window = { setInterval, clearInterval, addEventListener() {}, removeEventListener() {} }
  const CallSurface = await loadComponent(
    new URL('../src/components/CallSurface.vue', import.meta.url), { globals: { window } }
  )
  initializeCallRuntime()
  await requestActiveCallRefresh()
  let view
  const show = () => { view = mountComponent(CallSurface, { props: { session: callState.session }, plugins: [i18n] }) }
  t.after(() => {
    view.unmount()
    shutdownCallRuntime()
    gateway.getActiveCallSnapshot = original.snapshot
    gateway.callAction = original.action
    gateway.renewCallLease = original.lease
    bootstrapResource.data = original.bootstrap
    bootstrapResource.status = original.status
  })
  const button = key => findNodes(view.container, node =>
    node.tag === 'button' && node.props['aria-label'] === i18n.global.t(key))
  const shown = text => findNodes(view.container, node => node.text === text).length

  show()
  assert.equal(button('calls.reject').length, 1, 'the second call can be declined')
  assert.equal(button('calls.keypad')[0].props.disabled, false)
  const [end] = button('calls.hangup')
  assert.equal(end.props.disabled, false)
  await end.props.onClick()
  assert.deepEqual(actions, [['call-talking', 'hangup']])
  view.unmount()

  snapshot = { calls: [second], reservations: [] }
  await requestActiveCallRefresh()
  show()
  assert.equal(callState.session?.id, 'call-second')
  assert.equal(button('calls.answer')[0].props.disabled, false)
  assert.equal(shown(i18n.global.t('calls.answerUnsupported')), 0)
  const [decline] = button('calls.reject')
  assert.equal(decline.props.disabled, false)
  await decline.props.onClick()
  assert.deepEqual(actions.at(-1), ['call-second', 'reject'])
})

test('another microphone can be chosen in a call whose audio could not start', async t => {
  const original = { snapshot: gateway.getActiveCallSnapshot, lease: gateway.renewCallLease }
  gateway.getActiveCallSnapshot = async () => ({
    calls: [call({ id: 'call-silent', phase: 'active', control_state: 'owned' })], reservations: []
  })
  gateway.renewCallLease = async id => ({ call_id: id, expires_at: '' })
  const window = { setInterval, clearInterval, addEventListener() {}, removeEventListener() {} }
  const CallSurface = await loadComponent(
    new URL('../src/components/CallSurface.vue', import.meta.url), { globals: { window } }
  )
  initializeCallRuntime()
  await requestActiveCallRefresh()
  // The headset that was chosen before is not connected.
  Object.assign(callMediaState, { callID: 'call-silent', status: 'error', error: 'The selected microphone is currently unavailable' })
  const view = mountComponent(CallSurface, { props: { session: callState.session }, plugins: [i18n] })
  t.after(() => {
    view.unmount()
    shutdownCallRuntime()
    Object.assign(callMediaState, { callID: '', status: 'idle', error: '' })
    gateway.getActiveCallSnapshot = original.snapshot
    gateway.renewCallLease = original.lease
  })
  const labelled = key => findNodes(view.container, node => node.props['aria-label'] === i18n.global.t(key))
  const [devices] = labelled('calls.audioDevices')

  assert.equal(devices.props.disabled, false)
  assert.equal(labelled('calls.muteMicrophone')[0].props.disabled, true)
  await devices.props.onClick()
  assert.deepEqual(labelled('calls.audioDevices').map(node => node.props.role), ['group'], 'the microphones are listed')
  assert.equal(findNodes(view.container, node => node.text === i18n.global.t('calls.retryAudio')).length, 1)
})

test('a call names its line like every other page, also a line that has no name', async t => {
  const original = {
    snapshot: gateway.getActiveCallSnapshot, bootstrap: bootstrapResource.data, status: bootstrapResource.status
  }
  const bootstrap = await createFixtureGateway().getBootstrap()
  bootstrapResource.data = {
    ...bootstrap,
    lines: [{ ...bootstrap.lines[0], id: 'line_2c53a9ca613c427f', line_label: '', device_name: '', model: 'EG25' }]
  }
  bootstrapResource.status = 'ready'
  const ringing = call({ id: 'call-first', line_id: 'line_2c53a9ca613c427f', display_name: 'Mom' })
  const unknown = call({ id: 'call-second', line_id: 'line_77b01e5f0a4d9c10', display_name: 'Lin' })
  gateway.getActiveCallSnapshot = async () => ({ calls: [ringing, unknown], reservations: [] })
  const window = { setInterval, clearInterval, addEventListener() {}, removeEventListener() {} }
  const CallSurface = await loadComponent(
    new URL('../src/components/CallSurface.vue', import.meta.url), { globals: { window } }
  )
  initializeCallRuntime()
  await requestActiveCallRefresh()
  const show = async session => {
    const view = mountComponent(CallSurface, { props: { session }, plugins: [i18n] })
    await nextTick(); await nextTick()
    const read = name => findNodes(view.container, node => hasClass(node, name)).map(node => textOf(node).trim())
    const shown = {
      line: read('call-surface__line'),
      calls: read('call-card__copy'),
      said: textOf(findNodes(view.container, node => node.props['aria-live'] === 'assertive')[0])
    }
    view.unmount()
    return shown
  }
  t.after(() => {
    shutdownCallRuntime()
    gateway.getActiveCallSnapshot = original.snapshot
    bootstrapResource.data = original.bootstrap
    bootstrapResource.status = original.status
  })

  const first = await show(ringing)
  assert.deepEqual(first.line, ['EG25'])
  assert.deepEqual(first.calls, ['Mom EG25 · Incoming call', 'Lin Line 9c10 · Incoming call'])
  assert.match(first.said, /^Incoming call from Mom.*EG25/)
  // Its line may not have reached this page yet.
  const second = await show(unknown)
  assert.deepEqual(second.line, ['Line 9c10'])
  assert.doesNotMatch(second.said, /line_/)
})

test('dial refuses a reserved line before invoking the gateway', async () => {
  const originalBootstrap = bootstrapResource.data
  const originalBootstrapStatus = bootstrapResource.status
  const originalPrepareCall = gateway.prepareCall
  let startRequests = 0

  bootstrapResource.data = {
    capabilities: {
      agent_connected: true,
      dial: true,
      message: true,
      wss_audio: true,
      device_control: false,
      volte_control: false,
      vowifi_control: false
    },
    lines: [
      {
        id: 'line-reserved',
        capabilities: {
          dial: true,
          media: true
        }
      }
    ]
  }
  bootstrapResource.status = 'ready'
  callState.reservations = [reservation()]
  gateway.prepareCall = async () => {
    startRequests += 1
    throw new Error('prepareCall must not run for a reserved line')
  }

  try {
    assert.equal(await dial('+818012345678', 'line-reserved'), false)
    assert.equal(startRequests, 0)
    assert.equal(callState.errorStatus, 409)
    assert.equal(callState.session, null)
  } finally {
    shutdownCallRuntime()
    gateway.prepareCall = originalPrepareCall
    bootstrapResource.data = originalBootstrap
    bootstrapResource.status = originalBootstrapStatus
  }
})

test('dialer keeps reservations as line status without making them call surfaces', async () => {
  const [dialer, selector, lineIdentity] = await Promise.all([
    readFile(new URL('../src/components/DialerPanel.vue', import.meta.url), 'utf8'),
    readFile(new URL('../src/components/LineSelector.vue', import.meta.url), 'utf8'),
    readFile(new URL('../src/components/LineIdentity.vue', import.meta.url), 'utf8')
  ])

  assert.match(dialer, /collectOccupiedLineIDs\(\)/)
  assert.match(dialer, /const occupiedLineCount = computed\(\(\) => occupiedLineIDs\.value\.size\)/)
  assert.match(dialer, /v-model="lineSwitcherID"/)
  assert.match(dialer, /:status-values="\[\.\.\.occupiedLineIDs\]"/)
  assert.match(dialer, /:disabled="callState\.owned"/)
  assert.match(dialer, /if \(callState\.owned\) return/)
  assert.match(
    dialer,
    /if \(lineHasActiveCall\(lineID\)\) \{[\s\S]*showActiveCallForLine\(lineID\)/
  )
  assert.match(dialer, /callState\.owned \|\| callTestInProgress\.value \? t\('dialer\.activeCall'\)/)
  assert.match(dialer, /v-else-if="occupiedLineCount > 0"/)
  assert.match(
    dialer,
    /<span class="dialer-toolbar__title">[\s\S]*<h2>[\s\S]*<span class="dialer-status-slot">[\s\S]*dialer-active-calls--busy/
  )
  assert.match(dialer, /\.dialer-toolbar__title \{[\s\S]*width: 104px;[\s\S]*grid-template-columns:/)
  assert.match(dialer, /class="dialer-header-actions">[\s\S]*v-if="!permanent"[\s\S]*class="icon-button"/)
  assert.match(dialer, /\.dialer-active-calls--busy \{[\s\S]*color: var\(--danger\);/)
  assert.match(selector, /:aria-disabled="option\.disabled"/)
  assert.match(selector, /if \(option\.disabled\) return/)
  assert.match(selector, /statusValueSet\.value\.has\(value\)/)
  assert.match(selector, /:status="displayStatus"/)
  assert.match(lineIdentity, /<em v-if="status">\{\{ status \}\}<\/em>/)
  assert.match(lineIdentity, /\.line-identity__copy small > em \{[\s\S]*color: var\(--danger\);/)
})
