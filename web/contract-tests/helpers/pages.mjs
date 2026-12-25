import { h } from 'vue'
import { createMemoryHistory, createRouter } from 'vue-router'
import { gateway } from '../../src/api/client.ts'
import { createFixtureGateway } from '../../src/api/fixture.ts'
import { i18n } from '../../src/i18n/index.ts'
import { resetDeviceConfigurationState } from '../../src/state/deviceConfiguration.ts'
import { resetFeedback } from '../../src/state/feedback.ts'
import { resetNetworkState } from '../../src/state/network.ts'
import { resetRecordingState } from '../../src/state/recording.ts'
import { clearSession, login } from '../../src/state/session.ts'
import { resetWorkspaceState } from '../../src/state/workspace.ts'
import { settle } from './app-shell.mjs'
import {
  createTestNode, createTestRenderer, findNodes, hasClass, loadComponent, renderAllSlots, textOf
} from './component-harness.mjs'

// Whole pages over the demo server, with the parts that say what is loaded, missing or failed.
const component = async (name, components) =>
  loadComponent(new URL(`../../src/components/${name}.vue`, import.meta.url), { components })
// Without the pauses that spare the eye: a slow machine would run into them.
const LoadingSkeletonBoundary = {
  props: { loading: Boolean },
  setup: (props, { slots }) => () => props.loading ? slots.skeleton?.() : slots.default?.()
}
const components = {
  '../components/DoNotDisturbNotice.vue': await component('DoNotDisturbNotice'),
  '../components/LoadFailure.vue': await component('LoadFailure'),
  '../components/StatePanel.vue': await component('StatePanel'),
  '../components/skeletons/LoadingSkeletonBoundary.vue': LoadingSkeletonBoundary,
  '../components/skeletons/PendingNumber.vue': await component('skeletons/PendingNumber', {
    './LoadingSkeletonBoundary.vue': LoadingSkeletonBoundary
  }),
  '../components/TrafficSummary.vue': { render: () => h('p', 'traffic') },
  '../components/workspace/WorkspaceListHeader.vue': await component('workspace/WorkspaceListHeader'),
  '../components/workspace/WorkspaceMasterDetail.vue': renderAllSlots
}
const view = async name => loadComponent(new URL(`../../src/views/${name}.vue`, import.meta.url), { components })
export const pages = { '/': await view('DashboardView'), '/recordings': await view('RecordingsView') }
const HeaderControl = await loadComponent(new URL('../../src/components/IncomingCallModeControl.vue', import.meta.url), {
  globals: { document: globalThis.document }
})
const original = { ...gateway }

export async function mountPage(t, path, server, role = 'admin') {
  const reset = () => {
    for (const forget of [
      resetWorkspaceState, resetNetworkState, resetRecordingState, resetDeviceConfigurationState, resetFeedback
    ]) forget()
  }
  reset()
  Object.assign(gateway, createFixtureGateway(), server, {
    login: async () => ({
      authenticated: true, setup_required: false, setup_code_required: false, user_id: `user-${role}`,
      username: role, role, ios_pairing_enabled: false, allowed_line_ids: ['line-fixture-main'],
      csrf_token: 'token', language: 'en-US'
    })
  })
  await login(role, 'password')
  const router = createRouter({ history: createMemoryHistory(), routes: [
    ['dashboard', '/'], ['contacts', '/contacts/:contactId?'], ['messages', '/messages'], ['calls', '/calls'],
    ['recordings', '/recordings'], ['traffic', '/traffic'], ['settings', '/settings/:section?']
  ].map(([name, path]) => ({ name, path, component: {} })) })
  await router.push(path)
  const container = createTestNode()
  // Administrators have the control for incoming calls in the header of every page.
  const app = createTestRenderer().createApp({ render: () => [role === 'admin' && h(HeaderControl), h(pages[path])] })
  app.use(router)
  app.use(i18n)
  app.mount(container)
  await settle(); await settle()
  t.after(() => { app.unmount(); Object.assign(gateway, original); clearSession(); reset() })
  return {
    cards: () => findNodes(container, node => hasClass(node, 'dashboard-summary-card')).map(card => textOf(card).trim()),
    failures: () => findNodes(container, node => node.props?.role === 'alert').map(node => textOf(node).trim()),
    text: () => textOf(container),
    byClass: name => findNodes(container, node => hasClass(node, name)),
    async press(label) {
      findNodes(container, node => node.tag === 'button' && textOf(node).trim() === label)[0].props.onClick({})
      await settle()
    }
  }
}
