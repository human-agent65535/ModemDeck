import assert from 'node:assert/strict'
import test from 'node:test'
import { h, nextTick } from 'vue'
import { createMemoryHistory, createRouter } from 'vue-router'
import { gateway } from '../src/api/client.ts'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { i18n } from '../src/i18n/index.ts'
import { messageThreadRoute } from '../src/router/messageRoute.ts'
import { shutdownRuntimeEvents } from '../src/state/runtimeEvents.ts'
import { loadThreads, resetWorkspaceState } from '../src/state/workspace.ts'
import { findNodes, loadComponent, mountComponent, textOf } from './helpers/component-harness.mjs'

const renderAllSlots = {
  inheritAttrs: false,
  setup: (_props, { slots }) => () => h('div', Object.values(slots).map(slot => slot()))
}
const globals = {
  window: { addEventListener() {}, removeEventListener() {} },
  document: {
    visibilityState: 'visible', hasFocus: () => true,
    addEventListener() {}, removeEventListener() {}
  }
}
const source = path => new URL(`../src/${path}`, import.meta.url)
const flush = async () => {
  await new Promise(resolve => setImmediate(resolve))
  await nextTick()
}

test('a message without text says so in the conversation and wherever it is previewed', async t => {
  resetWorkspaceState()
  const original = { ...gateway }
  const fixture = createFixtureGateway()
  const { lines } = await fixture.getBootstrap()
  const lineID = lines.find(line => line.capabilities?.message).id
  const peer = '+12025550101'
  const meta = { limit: 100, has_more: false, next_cursor: '' }
  Object.assign(gateway, fixture, {
    listThreads: async () => ({
      items: [{
        key: 'A', line_id: lineID, peer, last_timestamp: '2026-12-23T05:00:00Z',
        last_message_id: '7', unread_count: 0, marked_unread: false, favorite: false
      }],
      meta
    }),
    listMessages: async () => ({
      items: [{
        id: '7', line_id: lineID, peer, direction: 'incoming',
        content: '', timestamp: '2026-12-23T05:00:00Z'
      }],
      meta
    }),
    markThreadRead: async () => {}
  })
  const router = createRouter({ history: createMemoryHistory(), routes: [
    { name: 'messages', path: '/messages/:threadRef?', component: {} },
    { name: 'calls', path: '/calls', component: {} }
  ] })
  await router.push(messageThreadRoute('A'))
  t.after(() => {
    shutdownRuntimeEvents()
    Object.assign(gateway, original)
    resetWorkspaceState()
  })
  const notice = i18n.global.t('messages.noText')
  const shown = (view, tag) => findNodes(view.container, node => node.tag === tag)
    .filter(node => textOf(node) === notice).length

  await loadThreads(true)
  const messages = mountComponent(await loadComponent(source('views/MessagesView.vue'), {
    globals,
    components: {
      '../components/workspace/WorkspaceMasterDetail.vue': renderAllSlots,
      '../components/MessageThreadListItem.vue': await loadComponent(
        source('components/MessageThreadListItem.vue')
      )
    }
  }), { plugins: [i18n, router] })
  t.after(messages.unmount)
  await flush()
  assert.equal(shown(messages, 'small'), 1, 'conversation list')
  assert.equal(shown(messages, 'p'), 1, 'conversation')

  const recent = mountComponent(
    await loadComponent(source('components/RecentActivitySection.vue')),
    { props: { numbers: [peer] }, plugins: [i18n, router] }
  )
  t.after(recent.unmount)
  await flush()
  assert.equal(shown(recent, 'small'), 1, 'recent activity')
})
