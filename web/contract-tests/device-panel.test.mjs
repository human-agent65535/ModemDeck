import assert from 'node:assert/strict'
import test from 'node:test'
import { h, nextTick } from 'vue'
import { createMemoryHistory, createRouter, RouterView } from 'vue-router'
import { gateway } from '../src/api/client.ts'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { ApiError } from '../src/api/types.ts'
import { i18n, translate } from '../src/i18n/index.ts'
import { answerConfirmation, confirmationState } from '../src/state/confirmation.ts'
import { feedbackState, resetFeedback } from '../src/state/feedback.ts'
import { clearSession, refreshSession } from '../src/state/session.ts'
import { bootstrapResource, lineLabel, resetWorkspaceState } from '../src/state/workspace.ts'
import { findNodes, loadComponent, mountComponent } from './helpers/component-harness.mjs'

const source = path => new URL(`../src/components/${path}.vue`, import.meta.url)

async function settle() {
  for (let turn = 0; turn < 8; turn += 1) await new Promise(resolve => setImmediate(resolve))
  await nextTick()
}

const text = node => (node.text || '') + (node.children || []).map(text).join('')

async function openDevices(t) {
  // Text fields ask the page which of them has focus.
  const page = {
    window: Object.assign(new EventTarget(), { location: { search: '' } }),
    document: Object.assign(new EventTarget(), {
      activeElement: null, visibilityState: 'visible', documentElement: {}
    }),
    Document: class {},
    ShadowRoot: class {}
  }
  const previous = Object.keys(page).map(name => [name, Object.getOwnPropertyDescriptor(globalThis, name)])
  Object.assign(globalThis, page)
  resetWorkspaceState()
  resetFeedback()
  const original = { ...gateway }
  Object.assign(gateway, createFixtureGateway())
  gateway.getSession = async () => ({
    authenticated: true, setup_required: false, setup_code_required: false, user_id: 'user_admin',
    role: 'admin', ios_pairing_enabled: false, language: 'en-US'
  })
  await refreshSession()
  const Panel = await loadComponent(source('DeviceConfigurationPanel'), {
    components: {
      './ModuleCard.vue': await loadComponent(source('ModuleCard')),
      './settings/DeviceWorkspace.vue': await loadComponent(source('settings/DeviceWorkspace'))
    }
  })
  const router = createRouter({
    history: createMemoryHistory(),
    routes: [{ name: 'settings', path: '/settings/:section?', component: Panel }]
  })
  await router.push('/settings/devices')
  const view = mountComponent({ render: () => h(RouterView) }, { plugins: [router, i18n] })
  t.after(() => {
    answerConfirmation(false)
    view.unmount()
    clearSession()
    Object.assign(gateway, original)
    resetWorkspaceState()
    resetFeedback()
    for (const [name, descriptor] of previous) {
      if (descriptor) Object.defineProperty(globalThis, name, descriptor)
      else delete globalThis[name]
    }
  })
  await settle()
  const button = label => findNodes(view.container, node => node.tag === 'button' && text(node).trim() === label)[0]
  return {
    button,
    async open(lineID) {
      void router.push({ query: { device: lineID } })
      await settle()
      assert.equal(confirmationState.request, null, 'opening a line has nothing to ask')
    },
    async press(label) {
      assert.ok(button(label), `no button ${label}`)
      button(label).props.onClick()
      await settle()
    },
    // Goes back to the list of modems, and gives `answer` if that question comes up.
    async back(answer) {
      const leaving = router.push({ query: {} })
      await settle()
      const asked = confirmationState.request !== null
      answerConfirmation(answer)
      await leaving
      await settle()
      return asked
    },
    field: label => findNodes(view.container, node =>
      node.tag === 'label' && text(node).includes(label)
    )[0].children.find(child => child.tag === 'input'),
    async type(input, value) {
      input.value = value
      input.dispatchEvent({ type: 'input', target: input })
      await settle()
    },
    pin: () => findNodes(view.container, node => node.tag === 'input' && node.props.type === 'password')[0],
    facts: () => Object.fromEntries(findNodes(view.container, node => node.tag === 'dt')
      .map(term => [text(term).trim(), text(term.parent.children.at(-1)).trim()])),
    nodes: predicate => findNodes(view.container, predicate)
  }
}

test('a PIN typed for one SIM is not left in the form of another line', async t => {
  const view = await openDevices(t)
  const [first, second] = bootstrapResource.data.lines.filter(line => !line.module_only)
  await view.open(first.id)
  await view.press('SIM')
  await view.type(view.pin(), '1234')
  await view.open(second.id)
  assert.equal(view.pin().value, '')
})

test('a default line that could not be saved is reported where the line is open', async t => {
  const view = await openDevices(t)
  const line = bootstrapResource.data.lines.filter(item => !item.module_only)[1]
  gateway.updateLineSettings = async () => { throw new ApiError('unavailable', 503) }
  await view.open(line.id)
  await view.press(translate('lines.setDefaultLine'))
  assert.equal(feedbackState.items.length, 1)
  assert.equal(feedbackState.items[0].tone, 'error')
})

test('the SIM page says in words whether the SIM is locked and how many attempts are left', async t => {
  const view = await openDevices(t)
  const [first, second] = bootstrapResource.data.lines.filter(line => !line.module_only)
  const { getSIMStatus } = gateway
  await view.open(second.id)
  await view.press('SIM')
  for (const [unlock_required, shown] of [
    ['none', 'Not locked'],
    // The SIM works; only special functions would ask for its second PIN.
    ['sim-pin2', 'Not locked'],
    ['sim-pin', 'PIN required'],
    ['sim-puk', 'PUK required'],
    ['network-pin', 'Modem accepts only certain SIMs'],
    ['unknown', 'Unknown']
  ]) {
    gateway.getSIMStatus = async id => ({
      ...await getSIMStatus(id), unlock_required, unlock_retries: { 'sim-pin': 3, 'sim-puk': 10, 'sim-pin2': 2 }
    })
    await view.open(first.id)
    assert.equal(view.facts().Lock, shown)
    assert.equal(view.facts()['Attempts left'], 'PIN 3 · PUK 10')
    assert.deepEqual(view.nodes(node => /sim-p|network-pin|^none$/.test(node.text)), [])
    await view.open(second.id)
  }

  view.nodes(node => node.tag === 'form' && node.props.class === 'sim-form')[0].props.onSubmit({ preventDefault() {} })
  await settle()
  assert.equal(confirmationState.request.title, 'Submit PIN')
})

test('edits given up on the way back are gone when the same line opens again', async t => {
  const view = await openDevices(t)
  const [line] = bootstrapResource.data.lines.filter(item => !item.module_only)
  const profileName = () => view.field(translate('device.name'))
  const label = () => view.field(translate('device.lineLabel'))
  const edits = {
    'the line label': [label, line.line_label],
    'a new connection profile': [
      async () => { await view.press(translate('device.network')); return profileName() }, ''
    ]
  }
  for (const [what, [field, saved]] of Object.entries(edits)) {
    await view.open(line.id)
    await view.type(await field(), 'Changed')
    assert.equal(await view.back(true), true, what)
    await view.open(line.id)
    assert.equal((await field()).value, saved, what)
    assert.equal(await view.back(true), false, `${what} is not asked about again`)
  }
})

test('a renamed modem that was not saved has its old name when it opens again', async t => {
  const view = await openDevices(t)
  const [line] = bootstrapResource.data.lines.filter(item => !item.module_only)
  const nameField = () => view.nodes(node => node.props['aria-label'] === translate('device.moduleName'))[0]
  await view.open(line.id)
  view.nodes(node => node.props['aria-label'] === translate('device.editModuleName'))[0].props.onClick()
  await settle()
  await view.type(nameField(), 'Changed')
  assert.equal(await view.back(true), true)
  await view.open(line.id)
  assert.equal(nameField(), undefined)
  assert.equal(view.nodes(node => node.text === 'Changed').length, 0)
})

test('choosing another line asks once before the edits go, choosing the same one keeps them', async t => {
  const view = await openDevices(t)
  const [first, second] = bootstrapResource.data.lines.filter(line => !line.module_only)
  const label = () => view.field(translate('device.lineLabel')).value
  const choose = async line => {
    const name = translate('lines.configureModule', { label: lineLabel(line) })
    view.nodes(node => node.props['aria-label'] === name)[0].props.onClick()
    await settle()
    return confirmationState.request !== null
  }
  await view.open(first.id)
  await view.type(view.field(translate('device.lineLabel')), 'Changed')
  assert.equal(await choose(first), false)
  assert.equal(label(), 'Changed')

  assert.equal(await choose(second), true)
  answerConfirmation(false)
  await settle()
  assert.equal(label(), 'Changed')

  assert.equal(await choose(second), true)
  answerConfirmation(true)
  await settle()
  assert.equal(confirmationState.request, null)
  assert.equal(label(), second.line_label)
})

test('a connection profile that was begun is only given up after a question', async t => {
  const view = await openDevices(t)
  const [line] = bootstrapResource.data.lines.filter(item => !item.module_only)
  const [saved] = await gateway.listConnectionProfiles(line.id)
  const name = () => view.field(translate('device.name'))
  // Chooses an entry, gives `answer` if that question comes up, and tells whether it did.
  const choose = async (button, answer) => {
    button.props.onClick()
    await settle()
    const asked = confirmationState.request !== null
    answerConfirmation(answer)
    await settle()
    return asked
  }
  const entry = () => view.nodes(node => node.tag === 'button' && text(node).includes(saved.profile_name))[0]
  const add = () => view.button(translate('common.add'))
  await view.open(line.id)

  // An edit elsewhere on the page is not lost by choosing a profile.
  await view.type(view.field(translate('device.lineLabel')), 'Changed')
  await view.press(translate('device.network'))
  assert.equal(await choose(entry(), false), false)
  assert.equal(name().value, saved.profile_name)

  await view.type(name(), 'Begun')
  assert.equal(await choose(entry(), false), false, 'the profile being edited is already open')
  assert.equal(name().value, 'Begun')
  assert.equal(await choose(add(), false), true)
  assert.equal(name().value, 'Begun')
  assert.equal(await choose(add(), true), true)
  assert.equal(name().value, '')

  await view.type(name(), 'Begun')
  assert.equal(await choose(entry(), true), true)
  assert.equal(name().value, saved.profile_name)
  await view.press(translate('device.overview'))
  assert.equal(view.field(translate('device.lineLabel')).value, 'Changed')
})

test('mobile data that is lost and comes back shows on the open device page', async t => {
  const view = await openDevices(t)
  const line = bootstrapResource.data.lines.filter(item => !item.module_only)[0]
  line.state = 'connected'
  const { getDeviceConfiguration } = gateway
  let connected = true
  gateway.getDeviceConfiguration = async id => {
    const configuration = await getDeviceConfiguration(id)
    const { hardware } = configuration
    return {
      ...configuration,
      hardware: {
        ...hardware,
        network_enabled: true,
        data_connections: hardware.data_connections.map(connection => ({ ...connection, connected }))
      }
    }
  }
  const shown = () => text(view.nodes(node => node.props.class?.includes?.('data-connection-status') &&
    node.props.role === 'status')[0]).trim()
  await view.open(line.id)
  await view.press('Network')
  assert.equal(shown(), 'Connected')

  for (const [state, now, words] of [['registered', false, 'Connecting'], ['connected', true, 'Connected']]) {
    connected = now
    line.state = state
    await settle()
    assert.equal(shown(), words)
  }
})

test('the USSD page says in words what the session is waiting for', async t => {
  const view = await openDevices(t)
  const [line, other] = bootstrapResource.data.lines.filter(item => !item.module_only)
  const { getUSSDStatus } = gateway
  const shown = () => text(view.nodes(node => node.props.class === 'ussd-status')[0].children.find(node => node.tag === 'strong'))
  await view.open(line.id)
  for (const [state, words] of [
    ['idle', 'No session'],
    ['active', 'Waiting for the network'],
    ['user-response', 'Waiting for your reply'],
    ['unknown', 'Unknown']
  ]) {
    gateway.getUSSDStatus = async id => ({ ...await getUSSDStatus(id), state })
    // Another line and back: the page reads the state again.
    await view.open(other.id)
    await view.open(line.id)
    await view.press('USSD')
    assert.equal(shown(), words)
  }
})
