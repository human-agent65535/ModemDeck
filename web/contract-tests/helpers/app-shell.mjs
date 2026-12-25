import { h, nextTick } from 'vue'
import { createMemoryHistory, createRouter } from 'vue-router'
import { gateway } from '../../src/api/client.ts'
import { createFixtureGateway } from '../../src/api/fixture.ts'
import { i18n } from '../../src/i18n/index.ts'
import { resetFeedback } from '../../src/state/feedback.ts'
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
  document: { ...listeners(), title: '', visibilityState: 'visible', hasFocus: () => true, querySelector: () => null, body: {} },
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

export async function mountShell(t, path = '/', server = {}) {
  const reset = () => { resetWorkspaceState(); resetFeedback() }
  reset()
  const events = { handlers: undefined }
  const demo = createFixtureGateway()
  Object.assign(gateway, demo, {
    subscribeRuntimeEvents(handlers) { events.handlers = handlers; handlers.onOpen(); return () => {} },
    ...server
  })
  const router = createRouter({ history: createMemoryHistory(), routes: [
    ['dashboard', '/'], ['contacts', '/contacts/:contactId?'], ['messages', '/messages/:threadRef?'], ['calls', '/calls'],
    ['recordings', '/recordings'], ['traffic', '/traffic'], ['settings', '/settings/:section?'], ['login', '/login']
  ].map(([name, path]) => ({ name, path, component: { render: () => h('section', { class: `page-${name}` }) } })) })
  await router.push(path)
  const container = createTestNode()
  const renderer = createTestRenderer()
  const app = renderer.createApp({ render: () => h(Shell) })
  app.use(router)
  app.use(i18n)
  app.mount(container)
  await settle()
  t.after(() => { app.unmount(); Object.assign(gateway, original); reset() })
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
