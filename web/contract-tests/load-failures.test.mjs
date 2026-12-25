import assert from 'node:assert/strict'
import test from 'node:test'
import { h } from 'vue'
import { createMemoryHistory, createRouter } from 'vue-router'
import { gateway } from '../src/api/client.ts'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { ApiError } from '../src/api/types.ts'
import { i18n } from '../src/i18n/index.ts'
import { resetNetworkState } from '../src/state/network.ts'
import { resetRecordingState } from '../src/state/recording.ts'
import { resetWorkspaceState } from '../src/state/workspace.ts'
import { settle } from './helpers/app-shell.mjs'
import {
  createTestNode, createTestRenderer, findNodes, hasClass, loadComponent, renderAllSlots, textOf
} from './helpers/component-harness.mjs'

const component = async name => loadComponent(new URL(`../src/components/${name}.vue`, import.meta.url))
const components = {
  '../components/LoadFailure.vue': await component('LoadFailure'),
  '../components/StatePanel.vue': await component('StatePanel'),
  '../components/skeletons/LoadingSkeletonBoundary.vue': await component('skeletons/LoadingSkeletonBoundary'),
  '../components/TrafficSummary.vue': { render: () => h('p', 'traffic') },
  '../components/workspace/WorkspaceListHeader.vue': await component('workspace/WorkspaceListHeader'),
  '../components/workspace/WorkspaceMasterDetail.vue': renderAllSlots
}
const view = async name => loadComponent(new URL(`../src/views/${name}.vue`, import.meta.url), { components })
const pages = { '/': await view('DashboardView'), '/recordings': await view('RecordingsView') }
const original = { ...gateway }
const down = async () => { throw new ApiError('database is locked', 503, 'internal_error') }
const everything = Object.fromEntries([
  'getBootstrap', 'getUnreadSummary', 'listCalls', 'listThreads', 'listContacts', 'listDevices', 'listRecordings',
  'getNetworkStatus', 'listProxies'
].map(name => [name, down]))
const broken = 'ModemDeck ran into a problem. Try again in a moment.'

async function mountPage(t, path, server) {
  const reset = () => { resetWorkspaceState(); resetNetworkState(); resetRecordingState() }
  reset()
  Object.assign(gateway, createFixtureGateway(), server)
  const router = createRouter({ history: createMemoryHistory(), routes: [
    ['dashboard', '/'], ['contacts', '/contacts/:contactId?'], ['messages', '/messages'], ['calls', '/calls'],
    ['recordings', '/recordings'], ['traffic', '/traffic'], ['settings', '/settings/:section?']
  ].map(([name, path]) => ({ name, path, component: {} })) })
  await router.push(path)
  const container = createTestNode()
  const app = createTestRenderer().createApp({ render: () => h(pages[path]) })
  app.use(router)
  app.use(i18n)
  app.mount(container)
  await settle(); await settle()
  t.after(() => { app.unmount(); Object.assign(gateway, original); reset() })
  return {
    cards: () => findNodes(container, node => hasClass(node, 'dashboard-summary-card')).map(card => textOf(card).trim()),
    failures: () => findNodes(container, node => node.props?.role === 'alert').map(node => textOf(node).trim()),
    text: () => textOf(container),
    async press(label) {
      findNodes(container, node => node.tag === 'button' && textOf(node).trim() === label)[0].props.onClick({})
      await settle()
    }
  }
}

test('numbers that could not be loaded are not shown as none', async t => {
  const known = await mountPage(t, '/', {})
  assert.ok(known.cards().every(card => /^\d/.test(card)), known.cards().join())
  const page = await mountPage(t, '/', everything)
  assert.deepEqual(page.cards(), ['—Unread messages', '—New missed calls', '—Online modems', '—Calls today'])
  assert.doesNotMatch(page.text(), /0/)
})

test('while the whole server fails the home page leaves it to the shell to say so', async t => {
  const page = await mountPage(t, '/', everything)
  assert.deepEqual(page.failures(), [])
  assert.doesNotMatch(page.text(), new RegExp(`${broken}|Retry|No recent activity|No favorite`))
})

test('one thing that fails is said in its place, a common reason once', async t => {
  const page = await mountPage(t, '/', { listContacts: down })
  assert.equal(page.failures().length, 1)
  assert.match(page.failures()[0], new RegExp(`^${broken}.*Retry$`))

  const list = await mountPage(t, '/', { listCalls: down, listThreads: down })
  assert.equal(list.failures().length, 1)
  assert.equal(list.failures()[0].split(broken).length, 2)
  assert.deepEqual(list.cards().slice(0, 2).map(card => /^\d/.test(card)), [true, true])
  assert.match(list.cards()[3], /^—/)
})

test('recordings that could not be loaded are not called none, and come after trying again', async t => {
  let failing = true
  const demo = createFixtureGateway()
  const page = await mountPage(t, '/recordings', {
    listRecordings: async query => failing ? down() : demo.listRecordings(query)
  })
  assert.match(page.text(), /Unable to load recordings/)
  assert.doesNotMatch(page.text(), /No call recordings yet/)
  failing = false
  await page.press('Retry')
  assert.doesNotMatch(page.text(), /Unable to load recordings|No call recordings yet/)
})
