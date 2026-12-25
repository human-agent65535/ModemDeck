import assert from 'node:assert/strict'
import test from 'node:test'
import { createMemoryHistory, createRouter } from 'vue-router'
import { gateway } from '../src/api/client.ts'
import { parseThreads } from '../src/api/normalize.ts'
import { i18n } from '../src/i18n/index.ts'
import { resetWorkspaceState } from '../src/state/workspace.ts'
import { findNodes, hasClass, loadComponent, mountComponent, textOf } from './helpers/component-harness.mjs'

test('recent activity says who sent the last message, and does not call an undelivered one sent', async t => {
  const peer = '+12025550101'
  const threads = [
    ['received', 1, ''], ['sent', 2, 'submitted'], ['undelivered', 2, 'failed'], ['of old', 0, '']
  ].map(([content, type, status], index) => ({
    key: `thread-${index}`, line_id: `line-${index}`, peer, last_message_id: String(index + 1),
    last_timestamp: `2026-10-17T00:0${9 - index}:00Z`, last_content: content, last_type: type,
    last_delivery_status: status, unread_count: 0, marked_unread: false, favorite: false
  }))
  const meta = { limit: 100, has_more: false, next_cursor: '' }
  t.mock.method(gateway, 'listThreads', async () => parseThreads({ threads, meta }))
  t.mock.method(gateway, 'listCalls', async () => ({ items: [], meta }))
  t.mock.method(gateway, 'listContacts', async () => ({ items: [], meta }))
  resetWorkspaceState()
  const router = createRouter({ history: createMemoryHistory(), routes: [
    { name: 'messages', path: '/messages/:threadRef?', component: {} }
  ] })
  const view = mountComponent(
    await loadComponent(new URL('../src/components/RecentActivitySection.vue', import.meta.url)),
    { props: { numbers: [peer] }, plugins: [router, i18n] }
  )
  t.after(() => { view.unmount(); resetWorkspaceState() })
  await new Promise(resolve => setImmediate(resolve))
  await new Promise(resolve => setImmediate(resolve))
  const rows = findNodes(view.container, node => hasClass(node, 'recent-activity__copy'))
  assert.deepEqual(rows.map(row => row.children.map(textOf).filter(Boolean)), [
    ['Message received', 'received'],
    ['Message sent', 'sent'],
    ['Message sent · Not delivered', 'undelivered'],
    ['Messages', 'of old']
  ])
})
