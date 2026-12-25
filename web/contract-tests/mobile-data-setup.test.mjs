import assert from 'node:assert/strict'
import test from 'node:test'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { confirmationState, answerConfirmation } from '../src/state/confirmation.ts'
import { mountShell, settle } from './helpers/app-shell.mjs'
import { findNodes, loadComponent, renderAllSlots, textOf } from './helpers/component-harness.mjs'

const Devices = await loadComponent(new URL('../src/components/DeviceConfigurationPanel.vue', import.meta.url), {
  components: { './settings/DeviceWorkspace.vue': renderAllSlots },
  globals: { window: globalThis.window, document: globalThis.document }
})

test('the APN says why it cannot be changed, and the state that a connection is on its way', async t => {
  const server = createFixtureGateway()
  let answer = () => {}
  const shell = await mountShell(t, '/settings/devices', {
    ...server,
    async updateDeviceConfiguration(...input) {
      await new Promise(resolve => { answer = resolve })
      return server.updateDeviceConfiguration(...input)
    }
  }, { settings: Devices })
  await settle(); await settle()
  await shell.press('Network')
  const [settings] = shell.byClass('data-primary-settings')
  const [state] = shell.byClass('data-connection-status')
  const apn = () => findNodes(settings, node => node.tag === 'input')[0].props
  const [data] = shell.byClass('data-toggle').flatMap(node => findNodes(node, ({ tag }) => tag === 'input'))
  const says = () => [Boolean(apn().disabled), /Turn off mobile data to change/.test(textOf(settings)), textOf(state).trim()]
  const turn = async on => {
    data.props.onChange({ target: { checked: on } })
    await settle()
    if (confirmationState.request) { answerConfirmation(true); await settle() }
  }

  assert.deepEqual(says(), [true, true, 'Connected'])
  await turn(false)
  answer(); await settle()
  assert.deepEqual(says(), [false, false, 'Disconnected'])
  await turn(true)
  assert.deepEqual(says(), [true, false, 'Connecting…'])
  answer(); await settle()
  assert.deepEqual(says(), [true, true, 'Connected'])
})
