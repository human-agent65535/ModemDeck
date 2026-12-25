import assert from 'node:assert/strict'
import test from 'node:test'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { mountShell, settle } from './helpers/app-shell.mjs'
import { findNodes, hasClass, loadComponent, renderAllSlots, textOf } from './helpers/component-harness.mjs'

const load = (path, components) => loadComponent(new URL(`../src/${path}.vue`, import.meta.url), {
  components, globals: { window: globalThis.window, document: globalThis.document }
})
const StatePanel = await load('components/StatePanel')
const NoModem = await load('components/NoModem', { './StatePanel.vue': StatePanel })
const parts = { '../components/NoModem.vue': NoModem, '../components/StatePanel.vue': StatePanel }
const views = {
  dashboard: await load('views/DashboardView', { ...parts, '../components/workspace/WorkspaceMasterDetail.vue': renderAllSlots }),
  traffic: await load('views/TrafficView', parts),
  settings: await load('components/DeviceConfigurationPanel', {
    './NoModem.vue': NoModem, './StatePanel.vue': StatePanel, './settings/DeviceWorkspace.vue': renderAllSlots
  })
}
const { getBootstrap, listDevices, getNetworkStatus, listProxies } = createFixtureGateway({ noDevices: true })
const [plugged] = await createFixtureGateway().listDevices()
const nothing = async () => ({ items: [], meta: { limit: 50, has_more: false, next_cursor: '' } })

async function open(t, path, role, server) {
  const shell = await mountShell(t, path, {
    role, getBootstrap, listDevices, getNetworkStatus, listProxies, listCalls: nothing, listThreads: nothing, ...server
  }, views)
  await settle(); await settle()
  const [page] = shell.byClass('route-view')
  return {
    shell, text: textOf(page),
    links: () => findNodes(page, node => node.tag === 'a' && node.props.href === '/settings/diagnostics'),
    panels: () => findNodes(page, node => hasClass(node, 'state-panel')).filter(node => /modem/i.test(textOf(node)))
  }
}

for (const [page, path] of [['home', '/'], ['traffic', '/traffic'], ['devices', '/settings/devices']]) {
  test(`without a modem the page says once what to do and where to look if that does not help: ${page}`, async t => {
    const { panels, links } = await open(t, path)
    assert.deepEqual(panels().map(textOf).map(text => /Plug in a modem.*within a minute/.test(text)), [true])
    assert.equal(links().length, 1)
  })

  test(`whoever cannot plug one in is told to ask the administrator: ${page}`, async t => {
    const { text, links } = await open(t, path, 'member')
    assert.match(text, /Ask your administrator/)
    assert.doesNotMatch(text, /Plug in/)
    assert.equal(links().length, 0)
  })
}

test('home says it in the list of what happened, which is all of it on a phone, or else beside it', async t => {
  const fresh = await open(t, '/')
  const list = page => page.shell.byClass('dashboard-activity-list')
  assert.equal(fresh.shell.byClass('dashboard-section-state').some(node => /Plug in/.test(textOf(node))), false)
  const { listCalls } = createFixtureGateway()
  const used = await open(t, '/', 'admin', { listCalls })
  assert.equal(list(used).some(node => /Plug in/.test(textOf(node))), false)
  assert.equal(used.panels().length, 1)
})

test('a modem without a SIM is not one to plug in', async t => {
  const { text } = await open(t, '/traffic', 'admin', { listDevices: async () => [{ ...plugged, sim_inserted: false }] })
  assert.match(text, /No lines/)
  assert.doesNotMatch(text, /Plug in/)
})

test('traffic without proxies speaks of a filter only while there is one', async t => {
  const { text } = await open(t, '/traffic')
  assert.doesNotMatch(text, /filter/)
})
