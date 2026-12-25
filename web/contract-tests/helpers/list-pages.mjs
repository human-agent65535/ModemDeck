import assert from 'node:assert/strict'
import { h, toRaw } from 'vue'
import { createMemoryHistory, createRouter } from 'vue-router'
import { gateway } from '../../src/api/client.ts'
import { createFixtureGateway } from '../../src/api/fixture.ts'
import { i18n } from '../../src/i18n/index.ts'
import { resetRecordingState } from '../../src/state/recording.ts'
import { resetWorkspaceState } from '../../src/state/workspace.ts'
import { flushView, MessagesView } from './messages-view.mjs'
import {
  createTestNode, createTestRenderer, findNodes, hasClass, loadComponent, renderAllSlots, textOf
} from './component-harness.mjs'

// The lists of messages, calls, contacts, recordings and the home page with their real rows, over
// the demo server. Beside them only the conversation that the home page opens is real.
const source = path => new URL(`../../src/${path}`, import.meta.url)
const component = async (name, components) => loadComponent(source(`components/${name}.vue`), { components })
const listeners = { addEventListener() {}, removeEventListener() {} }
const globals = { window: listeners, document: { ...listeners, visibilityState: 'visible', hasFocus: () => true } }
const LineTag = await component('LineTag')
const components = {
  './MessagesView.vue': MessagesView,
  '../components/LineTag.vue': LineTag,
  '../components/MessageThreadListItem.vue': await component('MessageThreadListItem', { './LineTag.vue': LineTag }),
  '../components/CallHistoryListItem.vue': await component('CallHistoryListItem', { './LineTag.vue': LineTag }),
  '../components/SelectableListRow.vue': await component('SelectableListRow'),
  '../components/SearchField.vue': await component('SearchField'),
  '../components/BatchActionBar.vue': await component('BatchActionBar'),
  '../components/ListSelectionToggle.vue': await component('ListSelectionToggle'),
  // Instead of the end of a list coming into sight, which nothing does here.
  '../components/InfiniteScrollTrigger.vue': {
    props: ['hasMore', 'loading', 'error', 'loadingLabel', 'retryLabel', 'onLoad'],
    setup: props => () => props.hasMore && h('button', { onClick: () => props.onLoad() }, 'more')
  },
  '../components/skeletons/LoadingSkeletonBoundary.vue': {
    props: { loading: Boolean },
    setup: (props, { slots }) => () => props.loading ? slots.skeleton?.() : slots.default?.()
  },
  '../components/workspace/CommunicationListToolbar.vue': renderAllSlots,
  '../components/workspace/WorkspaceListHeader.vue': await component('workspace/WorkspaceListHeader'),
  '../components/workspace/WorkspaceMasterDetail.vue': {
    inheritAttrs: false, setup: (_props, { slots }) => () => [slots.list?.(), slots.detail?.()]
  }
}
const views = Object.fromEntries(await Promise.all(Object.entries({
  dashboard: 'DashboardView', messages: 'MessagesView', calls: 'CallsView', contacts: 'ContactsView',
  recordings: 'RecordingsView'
}).map(async ([name, view]) => [name, await loadComponent(source(`views/${view}.vue`), { components, globals })])))
export const listPages = Object.keys(views)

const original = { ...gateway }
const reset = () => { resetWorkspaceState(); resetRecordingState() }

export async function mountListPage(t, name, server = {}) {
  reset()
  Object.assign(gateway, createFixtureGateway(), server)
  const router = createRouter({ history: createMemoryHistory(), routes: [
    ['dashboard', '/'], ['contacts', '/contacts/:contactId?'], ['messages', '/messages/:threadRef?'], ['calls', '/calls'],
    ['recordings', '/recordings'], ['traffic', '/traffic'], ['settings', '/settings/:section?']
  ].map(([route, path]) => ({ name: route, path, component: {} })) })
  await router.push({ name })
  const container = createTestNode()
  let focused
  const app = createTestRenderer({ focus() { focused = toRaw(this) } }).createApp(views[name])
  app.use(router)
  app.use(i18n)
  app.mount(container)
  await flushView()
  t.after(() => { app.unmount(); Object.assign(gateway, original); reset() })
  const nodes = predicate => findNodes(container, predicate)
  const rows = () => nodes(node => hasClass(node, 'selectable-list-row'))
  return {
    router, nodes,
    get focused() { return focused },
    /** The number beside the title of the list. */
    count: () => textOf(findNodes(nodes(node => hasClass(node, 'workspace-list-header__title'))[0], node => node.tag === 'span')[0]),
    /** What each row says. */
    rows: () => rows().map(textOf),
    /** Whom each row is about. */
    names: () => rows().map(row => textOf(findNodes(row, node => node.tag === 'strong')[0])),
    /** The places of the rows that are selected. */
    selected: () => rows().flatMap((row, index) => hasClass(row, 'is-checked') ? [index] : []),
    async search(text) {
      nodes(node => node.props?.type === 'search')[0].props.onInput({ target: { value: text } })
      await flushView()
    },
    async press(label) {
      const [button] = nodes(node => node.tag === 'button' && [node.props['aria-label'], textOf(node).trim()].includes(label))
      assert.ok(button, `there is a button “${label}”`)
      button.props.onClick({})
      await flushView()
    },
    async click(index, event = {}) {
      rows()[index].props.onClickCapture({ preventDefault() {}, stopPropagation() {}, ...event })
      await flushView()
    },
    async key(index, key, event = {}) {
      rows()[index].props.onKeydownCapture({ key, preventDefault() {}, stopPropagation() {}, ...event })
      await flushView()
    }
  }
}
