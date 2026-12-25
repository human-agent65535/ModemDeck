import { h, nextTick } from 'vue'
import { createMemoryHistory, createRouter, RouterView } from 'vue-router'
import { gateway } from '../../src/api/client.ts'
import { createFixtureGateway } from '../../src/api/fixture.ts'
import { i18n } from '../../src/i18n/index.ts'
import { resetFeedback } from '../../src/state/feedback.ts'
import { resetNetworkState } from '../../src/state/network.ts'
import { resetRecordingState } from '../../src/state/recording.ts'
import { clearSession, login } from '../../src/state/session.ts'
import { resetWorkspaceState } from '../../src/state/workspace.ts'
import {
  createTestNode, createTestRenderer, findNodes, hasClass, loadComponent, textOf
} from './component-harness.mjs'

// The real application shell with its navigation, header and runtimes over the demo server.
// Pages and the panels that open from the shell are substituted.
const source = path => new URL(`../../src/${path}`, import.meta.url)
const original = { ...gateway }
const listeners = () => {
  const registered = new Map()
  return {
    addEventListener(type, listener) { registered.set(type, [...(registered.get(type) || []), listener]) },
    removeEventListener(type, listener) { registered.set(type, (registered.get(type) || []).filter(item => item !== listener)) },
    dispatch(type, event = {}) { for (const listener of registered.get(type) || []) listener(event) }
  }
}
const page = Object.assign(globalThis, {
  document: {
    ...listeners(), title: '', visibilityState: 'visible', hasFocus: () => true, querySelector: () => null,
    body: {}, documentElement: {}
  },
  window: {
    ...listeners(), setInterval, clearInterval, setTimeout, clearTimeout, isSecureContext: false,
    location: { search: '', pathname: '/' },
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} })
  }
})
const Shell = await loadComponent(source('components/AppShell.vue'), {
  globals: { document: page.document, window: page.window },
  components: {
    './ActiveCallPill.vue': await loadComponent(source('components/ActiveCallPill.vue'), { globals: { window: page.window } }),
    './NavigationIcon.vue': await loadComponent(source('components/NavigationIcon.vue'))
  }
})

export async function settle() {
  for (let i = 0; i < 3; i += 1) await new Promise(resolve => setImmediate(resolve))
  await nextTick()
}

// Requests that no test answers end at a proxy that does not reach the server.
globalThis.fetch = async (_path, { signal } = {}) => {
  signal?.throwIfAborted()
  return new Response('<html>502 Bad Gateway</html>', { status: 502, headers: { 'Content-Type': 'text/html' } })
}

/** What becomes in the real client of a request that gets no answer. */
export const noAnswer = () => original.getAbout()

/** A request of the real client, to a server that gives this answer or none at all. */
export async function request(answer) {
  const { fetch } = globalThis
  globalThis.fetch = async () => {
    if (!answer) throw new TypeError('Failed to fetch')
    return answer
  }
  try { await original.getAbout().catch(() => {}) } finally { globalThis.fetch = fetch }
  await settle()
}

/** What the server says about somebody who is signed in. */
export const session = role => ({
  authenticated: true, setup_required: false, setup_code_required: false, user_id: `user-${role}`, username: role,
  role, ios_pairing_enabled: false, allowed_line_ids: ['line-fixture-main'], csrf_token: 'token', language: 'en-US'
})

export async function mountShell(
  t, path = '/', { streamOpen = true, role = 'admin', history = createMemoryHistory(), ...server } = {}, pages = {}
) {
  const reset = () => {
    for (const forget of [resetWorkspaceState, resetNetworkState, resetRecordingState, resetFeedback]) forget()
  }
  reset()
  const events = { handlers: undefined }
  const demo = createFixtureGateway()
  demo.login = demo.getSession = async () => session(role)
  Object.assign(gateway, demo)
  await login(role, 'password')
  Object.assign(gateway, {
    subscribeRuntimeEvents(handlers) {
      events.handlers = handlers
      if (streamOpen) handlers.onOpen()
      return () => {}
    },
    ...server
  })
  const show = ([name, path]) => ({ name, path, component: pages[name] || { render: () => h('section') } })
  const router = createRouter({ history, routes: [
    { path: '/', component: Shell, children: [
      ['dashboard', '/'], ['contacts', '/contacts/:contactId?'], ['messages', '/messages/:threadRef?'], ['calls', '/calls'],
      ['recordings', '/recordings'], ['traffic', '/traffic'], ['settings', '/settings/:section?']
    ].map(show) },
    show(['login', '/login'])
  ] })
  await router.push(path)
  const container = createTestNode()
  const renderer = createTestRenderer()
  const app = renderer.createApp({ render: () => h(RouterView) })
  app.use(router)
  app.use(i18n)
  app.mount(container)
  await settle()
  t.after(() => { app.unmount(); clearSession(); Object.assign(gateway, original); reset() })
  const nodes = predicate => [container, renderer.body].flatMap(root => findNodes(root, predicate))
  const byClass = name => nodes(node => hasClass(node, name))
  let revision = 0
  return {
    router, demo, nodes, byClass,
    /** The event stream of the server, as the client passes it on. */
    stream: () => events.handlers,
    /** The server tells open pages that its data has changed. */
    async dataChanged() {
      revision += 1
      events.handlers.onState({ epoch: 'server', revision, data_revision: revision, observed_at: new Date().toISOString() })
      await settle()
    },
    get title() { return page.document.title },
    /** What the shell says above the page, if anything. */
    get notice() {
      const [bar] = byClass('server-notice')
      return bar && bar.children.map(textOf).filter(Boolean).join(' ')
    },
    async press(label) {
      const [button] = nodes(node => node.tag === 'button' && [textOf(node).trim(), node.props['aria-label']].includes(label))
      button.props.onClick({})
      await settle()
    },
    async show(state) {
      page.document.visibilityState = state
      page.document.dispatch('visibilitychange')
      await settle()
    },
    /** What a link in the navigation shows beside its name, and what a screen reader says for it. */
    links: navigation => byClass(navigation).flatMap(bar => findNodes(bar, node => node.tag === 'a'))
      .map(link => [textOf(link).trim(), link.props['aria-label']])
  }
}
