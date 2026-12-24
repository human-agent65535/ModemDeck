import assert from 'node:assert/strict'
import test from 'node:test'
import { h, nextTick } from 'vue'
import { createMemoryHistory, createRouter, RouterView } from 'vue-router'
import { gateway } from '../src/api/client.ts'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { ApiError } from '../src/api/types.ts'
import { i18n, translate } from '../src/i18n/index.ts'
import { feedbackState, resetFeedback } from '../src/state/feedback.ts'
import { bootstrapResource, resetWorkspaceState } from '../src/state/workspace.ts'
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
    document: Object.assign(new EventTarget(), { activeElement: null, visibilityState: 'visible' }),
    Document: class {},
    ShadowRoot: class {}
  }
  const previous = Object.keys(page).map(name => [name, Object.getOwnPropertyDescriptor(globalThis, name)])
  Object.assign(globalThis, page)
  resetWorkspaceState()
  resetFeedback()
  const original = { ...gateway }
  Object.assign(gateway, createFixtureGateway())
  const Panel = await loadComponent(source('DeviceConfigurationPanel'), {
    components: {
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
    view.unmount()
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
      await router.push({ query: { device: lineID } })
      await settle()
    },
    async press(label) {
      assert.ok(button(label), `no button ${label}`)
      button(label).props.onClick()
      await settle()
    },
    pin: () => findNodes(view.container, node => node.tag === 'input' && node.props.type === 'password')[0],
    nodes: predicate => findNodes(view.container, predicate)
  }
}

test('a PIN typed for one SIM is not left in the form of another line', async t => {
  const view = await openDevices(t)
  const [first, second] = bootstrapResource.data.lines.filter(line => !line.module_only)
  await view.open(first.id)
  await view.press('SIM')
  view.pin().value = '1234'
  view.pin().dispatchEvent({ type: 'input', target: view.pin() })
  await settle()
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
