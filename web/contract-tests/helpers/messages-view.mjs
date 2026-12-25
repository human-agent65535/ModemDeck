import assert from 'node:assert/strict'
import { h, nextTick, reactive, toRaw } from 'vue'
import { createMemoryHistory, createRouter } from 'vue-router'
import { gateway } from '../../src/api/client.ts'
import { createFixtureGateway } from '../../src/api/fixture.ts'
import { i18n } from '../../src/i18n/index.ts'
import { messageThreadRoute } from '../../src/router/messageRoute.ts'
import { resetMessageDrafts } from '../../src/state/messageDrafts.ts'
import { resetOutgoingMessages, restoreOutgoingMessages } from '../../src/state/outgoingMessages.ts'
import { resetWorkspaceState } from '../../src/state/workspace.ts'
import {
  createTestRenderer, findNodes, hasClass, loadComponent, renderAllSlots, textOf
} from './component-harness.mjs'

// The complete production page with its setup, template, watchers and lifecycle, and the parts
// of it that decide what a conversation and a list row show. Only the browser surface and the
// remaining child components are substituted; routing, composer state, workspace reconciliation
// and API errors are real.
const source = path => new URL(`../../src/${path}`, import.meta.url)
const observers = new Set()
class ResizeObserver {
  nodes = new Set()
  constructor(changed) { this.changed = changed; observers.add(this) }
  // The first size is told as well.
  observe(node) { this.nodes.add(toRaw(node)); queueMicrotask(() => this.changed([])) }
  disconnect() { this.nodes.clear() }
}
// What the browser remembers of the tab until it is closed.
const tab = new Map()
globalThis.window = {
  addEventListener() {}, removeEventListener() {}, location: { search: '' },
  sessionStorage: {
    getItem: key => tab.get(key) ?? null, setItem: (key, value) => tab.set(key, value), removeItem: key => tab.delete(key)
  }
}
const globals = {
  ResizeObserver,
  window: globalThis.window,
  document: { visibilityState: 'visible', hasFocus: () => true, addEventListener() {}, removeEventListener() {} }
}
const original = { ...gateway }
let focused
// More messages than fit the screen.
const scrolled = { scrollTop: 0, scrollHeight: 1000, clientHeight: 200, focus() { focused = toRaw(this) } }
export const MessagesView = await loadComponent(source('views/MessagesView.vue'), {
  exposeSetup: true,
  globals,
  components: {
    '../components/ContactSuggestInput.vue': {
      props: ['modelValue'],
      emits: ['update:modelValue'],
      setup: (props, { emit }) => () => h('input', {
        role: 'combobox', value: props.modelValue, onInput: value => emit('update:modelValue', value)
      })
    },
    '../components/MessageThreadListItem.vue': await loadComponent(source('components/MessageThreadListItem.vue')),
    '../components/skeletons/LoadingSkeletonBoundary.vue': await loadComponent(
      source('components/skeletons/LoadingSkeletonBoundary.vue')
    ),
    '../components/workspace/WorkspaceDetailHeader.vue': renderAllSlots,
    '../components/workspace/WorkspaceDetailPane.vue': await loadComponent(
      source('components/workspace/WorkspaceDetailPane.vue')
    ),
    '../components/workspace/WorkspaceListHeader.vue': renderAllSlots,
    '../components/workspace/WorkspaceMasterDetail.vue': renderAllSlots
  }
})

export async function flushView() {
  // Let the current chain of API/router microtasks drain, then render it. An
  // unresolved request stays pending; this does not advance wall-clock timers.
  await new Promise(resolve => setImmediate(resolve))
  await nextTick()
}

function resetMessages() {
  resetWorkspaceState()
  resetMessageDrafts()
  resetOutgoingMessages()
}

export async function mountMessagesView(t, initialProps = {}) {
  resetMessages()
  const fixture = createFixtureGateway()
  const bootstrap = await fixture.getBootstrap()
  const lineID = bootstrap.lines.find(line => line.capabilities?.message)?.id
  const meta = { limit: 100, has_more: false, next_cursor: '' }
  const threads = ['A', 'B'].map((key, i) => ({
    key, line_id: lineID, peer: `+1202555010${i + 1}`,
    last_timestamp: '2026-10-17T00:00:00Z', last_content: 'older', last_type: 2,
    last_message_id: String(i + 1), unread_count: 0, marked_unread: false, favorite: false
  }))
  const messages = new Map(threads.map(thread => [thread.peer, [{
    id: thread.last_message_id, line_id: lineID, peer: thread.peer,
    direction: 'outgoing', content: 'older', timestamp: thread.last_timestamp, delivery_status: 'delivered'
  }]]))
  const sends = []
  const requests = []
  const network = { failThreads: false, loadMessages: null }
  gateway.getBootstrap = async () => bootstrap
  gateway.listContacts = async () => ({ items: [], meta })
  gateway.listContactIndex = async () => []
  gateway.listThreads = async () => {
    if (network.failThreads) throw new Error('synthetic thread refresh failure')
    return { items: threads.map(thread => ({ ...thread })), meta }
  }
  gateway.listMessages = async query => {
    requests.push(query)
    if (network.loadMessages) return network.loadMessages(query)
    return { items: [...(messages.get(query.peer) || [])], meta }
  }
  gateway.markThreadRead = async () => {}
  focused = undefined
  // What the server does with an SMS that the modem has taken, once per request.
  function store(input) {
    const peer = input.to.replace(/[^+\d]/g, '')
    const stored = messages.get(peer)?.find(message => message.request_id === input.request_id)
    if (stored) return stored
    const message = {
      id: String(100 + sends.findIndex(send => send.input === input) + 1),
      request_id: input.request_id, line_id: input.line_id, peer,
      content: input.content, direction: 'outgoing', timestamp: '2026-10-18T00:00:00Z',
      delivery_status: 'submitted'
    }
    messages.set(peer, [...(messages.get(peer) || []), message])
    let thread = threads.find(item => item.peer === peer && item.line_id === input.line_id)
    if (!thread) {
      thread = {
        key: `${input.line_id}|${peer}`, line_id: input.line_id, peer,
        unread_count: 0, marked_unread: false, favorite: false
      }
      threads.unshift(thread)
    }
    Object.assign(thread, {
      last_message_id: message.id, last_content: message.content, last_type: 2,
      last_delivery_status: 'submitted', last_timestamp: message.timestamp
    })
    return message
  }
  gateway.sendMessage = input => new Promise((resolve, reject) => {
    sends.push({
      input, reject, store: () => store(input), complete: () => resolve(store(input)),
      /** An answer of the server, as the real client reads it. */
      async answer(status, body) {
        const { fetch } = globalThis
        globalThis.fetch = async () => Response.json(body, { status })
        await original.sendMessage(input).then(resolve, reject)
        globalThis.fetch = fetch
        await flushView()
      }
    })
  })
  const router = createRouter({ history: createMemoryHistory(), routes: [
    { name: 'messages', path: '/messages/:threadRef?', component: {} },
    { name: 'dashboard', path: '/', component: {} }
  ] })
  // The router forgets its place when the last app using it unmounts.
  let location = initialProps.embeddedCompose || initialProps.embeddedThreadKey
    ? { name: 'dashboard' }
    : messageThreadRoute('A')
  const events = []
  const props = reactive(initialProps)
  let container
  let app
  const nodes = predicate => findNodes(container, predicate)
  const button = label => nodes(node => node.tag === 'button' &&
    [node.props['aria-label'], node.props.title, textOf(node).trim()].includes(label))[0]
  globals.document.querySelector = selector => nodes(
    node => selector.split('.').filter(Boolean).every(name => hasClass(node, name))
  )[0]
  const view = {
    state: null, props, router, events, sends, requests, network, threads, messages, meta,
    async mount() {
      await router.push(location)
      container = { children: [], props: {} }
      app = createTestRenderer(scrolled).createApp({ render: () => h(MessagesView, {
        ...props, onSent: key => events.push(['sent', key]), onClose: () => events.push(['close'])
      }) })
      app.use(router)
      app.use(i18n)
      app.mount(container)
      view.state = app._instance.subTree.component.setupState
      await flushView()
    },
    unmount() {
      if (!app) return
      location = router.currentRoute.value.fullPath
      app.unmount()
      app = undefined
    },
    /** The page is loaded again: all that is left is its address and what the tab remembers. */
    async reload() {
      view.unmount()
      const remembered = [...tab]
      resetMessages()
      await flushView()
      for (const [key, value] of remembered) tab.set(key, value)
      restoreOutgoingMessages()
      await view.mount()
    },
    /** Whether anything in the tab still says this. */
    remembers: text => [...tab.values()].some(value => value.includes(text)),
    async open(key) { await router.push(messageThreadRoute(key)); await flushView() },
    get viewport() { return nodes(node => hasClass(node, 'messages-scroll'))[0] },
    readOlder() { view.viewport.scrollTop = 100; view.state.onMessagesScroll() },
    /** The room for the messages changes, as when the field below them grows. What was scrolled
        before is told only now, as in a browser, where a call that slides in resizes them often. */
    async resize(clientHeight) {
      view.viewport.clientHeight = clientHeight
      view.state.onMessagesScroll()
      for (const { nodes, changed } of observers) if (nodes.has(view.viewport)) changed([])
      await flushView()
    },
    /** The field a message is written in. */
    get input() { return nodes(node => node.tag === 'textarea')[0] },
    async write(text) {
      const { input } = view
      input.value = text
      input.dispatchEvent({ type: 'input', target: input })
      await flushView()
    },
    async address(number) {
      nodes(node => node.props.role === 'combobox')[0].props.onInput(number)
      await flushView()
    },
    get recipient() { return nodes(node => node.props.role === 'combobox')[0]?.props.value },
    offers: label => Boolean(button(label)),
    async press(label) {
      const target = button(label)
      assert.ok(target, `there is a button “${label}”`)
      assert.ok(!target.props.disabled, `“${label}” can be pressed`)
      target.props.onClick({})
      await flushView()
    },
    async send(text) {
      await view.write(text)
      await view.press(i18n.global.t('messages.send'))
    },
    /** What a screen reader says for each message, and what it says by itself. */
    readOut: () => nodes(node => hasClass(node, 'message-row')).map(row => textOf(row).replace(/\s+/g, ' ').trim()),
    alerts: () => nodes(node => node.props?.role === 'alert').map(node => textOf(node).trim()),
    /** Each bubble's text with all that is seen beside it, but for the time. */
    bubbles: () => nodes(node => hasClass(node, 'message-row')).map(row => {
      const [content] = findNodes(row, node => node.tag === 'p')
      const [sender] = findNodes(row, node => hasClass(node, 'sr-only'))
      const beside = row.children.map(textOf).join(' ').replace(textOf(content), '').replace(sender ? textOf(sender) : '', '')
        .replace(/\d{1,2}:\d{2}(?:\s?[AP]M)?/i, '').replace(/[\s·]+/g, ' ').trim()
      return [textOf(content), beside].filter(Boolean).join(' | ')
    }),
    /** The conversations in the list, or the row of one of them. */
    rows: () => nodes(node => hasClass(node, 'list-item--thread')),
    row: key => view.rows()[view.state.filteredThreads.findIndex(thread => thread.key === key)],
    async choose(key) { view.row(key).props.onClick({}); await flushView() },
    /** What a conversation's row says below the name. */
    preview: key => textOf(findNodes(view.row(key), node => hasClass(node, 'message-thread-meta'))[0]),
    /** What has the focus since the last click or key. */
    get focused() { return focused },
    async click(node) {
      focused = node
      node.props.onClick({})
      await flushView()
    },
    async key(node, key) {
      focused = node
      for (const listener of [node.props.onKeydown].flat()) listener({ key, preventDefault() {} })
      await flushView()
    }
  }
  t.after(() => { view.unmount(); Object.assign(gateway, original); resetMessages(); tab.clear() })
  await view.mount()
  return view
}
