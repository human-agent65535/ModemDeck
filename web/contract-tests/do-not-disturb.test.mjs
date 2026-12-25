import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import test from 'node:test'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { ApiError } from '../src/api/types.ts'
import { i18n } from '../src/i18n/index.ts'
import { feedbackState } from '../src/state/feedback.ts'
import { loadGlobalIncomingCallSettings, resetDeviceConfigurationState } from '../src/state/deviceConfiguration.ts'
import { settle } from './helpers/app-shell.mjs'
import { findNodes, hasClass, loadComponent, mountComponent, textOf } from './helpers/component-harness.mjs'
import { mountPage } from './helpers/pages.mjs'
import { gateway } from '../src/api/client.ts'

const line = 'Do not disturb is on. Calls are declined automatically.'
const notice = page => page.byClass('quiet-notice').map(node => node.children.map(textOf).filter(Boolean).join(' '))

/** A demo server that turns calls away, or not. */
async function server(receiving, overrides = {}) {
  const demo = createFixtureGateway()
  const { revision } = await demo.getGlobalCallSettings()
  await demo.updateGlobalCallSettings({ receive_calls: receiving, expected_revision: revision })
  const names = ['getGlobalCallSettings', 'updateGlobalCallSettings', 'getDeviceConfiguration']
  return { ...Object.fromEntries(names.map(name => [name, demo[name]])), ...overrides }
}

test('the home page says that do not disturb is on, and turns it off', async t => {
  const page = await mountPage(t, '/', await server(false))
  assert.deepEqual(notice(page), [`${line} Turn off`])
  await page.press('Turn off')
  assert.deepEqual(notice(page), [])
  assert.equal((await gateway.getGlobalCallSettings()).receive_calls, true)

  assert.deepEqual(notice(await mountPage(t, '/', await server(true))), [])
  // Not known is not the same as on.
  const unread = await mountPage(t, '/', await server(false, {
    getGlobalCallSettings: async () => { throw new ApiError('database is locked', 500, 'internal_error') }
  }))
  assert.deepEqual(notice(unread), [])
})

test('do not disturb that could not be turned off is still said to be on', async t => {
  const page = await mountPage(t, '/', await server(false, {
    updateGlobalCallSettings: async () => { throw new ApiError('database is locked', 500, 'internal_error') }
  }))
  await page.press('Turn off')
  assert.deepEqual(notice(page), [`${line} Turn off`])
  assert.deepEqual(feedbackState.items.map(item => item.message), ['ModemDeck ran into a problem. Try again in a moment.'])
})

test('a member sees that do not disturb is on, without a button that would be refused', async t => {
  const forbidden = async () => { throw new ApiError('administrators only', 403, 'forbidden') }
  const page = await mountPage(t, '/', await server(false, {
    getGlobalCallSettings: forbidden, updateGlobalCallSettings: forbidden
  }), 'member')
  assert.deepEqual(notice(page), [line])
  assert.ok(hasClass(page.byClass('quiet-notice')[0], 'is-only-sign'))
})

test('the button in the header stands out while do not disturb is on', async t => {
  const Control = await loadComponent(new URL('../src/components/IncomingCallModeControl.vue', import.meta.url), {
    globals: { document: globalThis.document }
  })
  const { getGlobalCallSettings } = gateway
  t.after(() => { gateway.getGlobalCallSettings = getGlobalCallSettings; resetDeviceConfigurationState() })
  for (const receiving of [true, false]) {
    resetDeviceConfigurationState()
    gateway.getGlobalCallSettings = (await server(receiving)).getGlobalCallSettings
    const view = mountComponent(Control, { plugins: [i18n] })
    await loadGlobalIncomingCallSettings()
    await settle()
    const [trigger] = findNodes(view.container, node => hasClass(node, 'incoming-call-mode__trigger'))
    assert.equal(hasClass(trigger, 'is-quiet'), !receiving)
    assert.equal(trigger.props['aria-label'], receiving ? 'Receive calls' : 'Do not disturb')
    view.unmount()
  }
  const styles = await readFile(new URL('../src/components/IncomingCallModeControl.vue', import.meta.url), 'utf8')
  assert.match(styles, /\.incoming-call-mode__trigger\.is-quiet \{[^}]*background: var\(--warning-soft\);/)
})
