import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'
import { trafficLineState } from '../src/components/trafficLineState.ts'
import { i18n } from '../src/i18n/index.ts'
import { answerConfirmation, confirmationState } from '../src/state/confirmation.ts'
import { findNodes, hasClass, loadComponent, mountComponent, textOf } from './helpers/component-harness.mjs'

const appShell = readFileSync(new URL('../src/components/AppShell.vue', import.meta.url), 'utf8')
const router = readFileSync(new URL('../src/router/index.ts', import.meta.url), 'utf8')
const trafficView = readFileSync(new URL('../src/views/TrafficView.vue', import.meta.url), 'utf8')
const styles = readFileSync(new URL('../src/style.css', import.meta.url), 'utf8')
const trafficLineCard = readFileSync(
  new URL('../src/components/TrafficLineCard.vue', import.meta.url),
  'utf8'
)
const proxyEditor = readFileSync(
  new URL('../src/components/ProxyEditorModal.vue', import.meta.url),
  'utf8'
)
const proxyCard = readFileSync(new URL('../src/components/ProxyCard.vue', import.meta.url), 'utf8')
const runtimeEvents = readFileSync(
  new URL('../src/state/runtimeEvents.ts', import.meta.url),
  'utf8'
)
const networkState = readFileSync(
  new URL('../src/state/network.ts', import.meta.url),
  'utf8'
)

test('traffic is a primary route after recordings with exact active state', () => {
  const recordingIndex = appShell.indexOf("{ name: 'recordings'")
  const trafficIndex = appShell.indexOf("{ name: 'traffic'")
  assert.ok(recordingIndex >= 0 && trafficIndex > recordingIndex)
  assert.match(appShell, /label: t\('shell\.traffic'\), icon: ChartNoAxesCombined/)
  assert.match(appShell, /route\.name === item\.name/)
  assert.match(router, /path: 'traffic',\s*name: 'traffic'/)
  assert.match(router, /views\/TrafficView\.vue/)
})

test('traffic defaults to all lines and never selects the first module', () => {
  assert.match(trafficView, /const selectedLineID = ref\('all'\)/)
  assert.match(trafficView, /t\('traffic\.allLines'\)/)
  assert.doesNotMatch(trafficView, /selectedLineID\.value\s*=\s*lines\.value\[0\]/)
  assert.match(trafficView, /selectedLineID\.value === 'all' \? defaultLineID\.value : selectedLineID\.value/)
  assert.match(trafficView, /:initial-line-id="editorInitialLineID"/)
})

test('traffic identity uses the shared line label and module fallback', () => {
  assert.match(trafficView, /if \(line\) return lineLabel\(line\)/)
  assert.match(proxyEditor, /<LineSelector/)
  assert.doesNotMatch(proxyEditor, /<select/)
  assert.match(trafficLineCard, /return props\.line\.phone_number\.trim\(\) \|\| props\.fallback/)
  assert.match(trafficLineCard, /operator !== primaryIdentity\(\)/)
})

const disconnected = {
  line_id: 'line-main',
  connected: false,
  interface: '',
  dns: [],
  rx_bytes: 0,
  tx_bytes: 0,
  error: ''
}

test('traffic line state treats inactive data as neutral and preserves explicit errors', () => {

  assert.deepEqual(trafficLineState(undefined), {
    kind: 'idle',
    labelKey: 'traffic.lineDisabled'
  })
  assert.deepEqual(trafficLineState(disconnected), {
    kind: 'idle',
    labelKey: 'traffic.lineDisconnected'
  })
  assert.deepEqual(
    trafficLineState({
      ...disconnected,
      error: 'line has no connected data bearer'
    }),
    { kind: 'idle', labelKey: 'traffic.lineDisconnected' }
  )
  assert.deepEqual(
    trafficLineState({
      ...disconnected,
      connected: true
    }),
    { kind: 'connected', labelKey: 'traffic.lineConnected' }
  )
  assert.deepEqual(
    trafficLineState({
      ...disconnected,
      connected: true,
      error: 'connected bearer has no usable DNS servers'
    }),
    { kind: 'error', labelKey: 'traffic.lineError' }
  )
})

test('a line has each of its addresses written out, by itself', async t => {
  const LineCard = await loadComponent(new URL('../src/components/TrafficLineCard.vue', import.meta.url))
  const addresses = ['192.0.2.10', '2001:db8:85a3:12f4:a1b2:8a2e:1370:7334']
  const { container, unmount } = mountComponent(LineCard, {
    plugins: [i18n],
    props: { line: { phone_number: '', operator: '' }, fallback: 'Line', runtime: { ...disconnected, addresses } }
  })
  t.after(unmount)
  assert.deepEqual(findNodes(container, node => hasClass(node, 'traffic-line-card__address')).map(node => textOf(node).trim()), addresses)
})

test('traffic line cards use a balanced responsive information grid', () => {
  assert.doesNotMatch(trafficLineCard, /<Cable|t\('traffic\.interface'\)/)
  assert.doesNotMatch(trafficLineCard, /v-if="connection\.kind !== 'idle'"/)
  assert.match(trafficLineCard, /<Clock3 v-else/)
  assert.match(
    trafficLineCard,
    /\.traffic-line-card dl\s*\{[\s\S]*grid-template-columns:\s*repeat\(2,\s*minmax\(0,\s*1fr\)\)/
  )
  assert.match(
    trafficLineCard,
    /@container \(max-width:\s*280px\)[\s\S]*\.traffic-line-card dl\s*\{[\s\S]*grid-template-columns:\s*minmax\(0,\s*1fr\)/
  )
  assert.match(
    trafficView,
    /\.traffic-line-grid\s*\{[\s\S]*grid-template-columns:\s*repeat\(auto-fit,\s*minmax\(min\(320px,\s*100%\),\s*420px\)\)[\s\S]*justify-content:\s*start/
  )
  assert.match(
    trafficView,
    /\.traffic-line-grid\s*>\s*:deep\(\.traffic-line-card\)\s*\{[\s\S]*width:\s*100%[\s\S]*max-width:\s*var\(--card-max\)/
  )
  assert.match(styles, /--card-max: 420px;/)
  assert.match(trafficLineCard, /globalThis\.setTimeout\([\s\S]*10_000/)
  assert.match(trafficLineCard, /onBeforeUnmount\(clearRateIdleTimer\)/)
})

test('proxy facts reserve enough space for localized labels', () => {
  assert.match(
    proxyCard,
    /\.proxy-card dl > div\s*\{[\s\S]*grid-template-columns:\s*84px minmax\(0,\s*1fr\)/
  )
  assert.match(proxyCard, /\.proxy-card dt\s*\{[\s\S]*white-space:\s*nowrap/)
})

test('proxy editor exposes product fields but no interface input', () => {
  assert.match(proxyEditor, /:label="t\('proxy\.line'\)"/)
  assert.match(proxyEditor, /t\('common\.protocol'\)/)
  assert.match(proxyEditor, /t\('proxy\.listenAddress'\)/)
  assert.match(proxyEditor, /t\('common\.port'\)/)
  assert.match(proxyEditor, /t\('common\.username'\)/)
  assert.match(proxyEditor, /t\('common\.password'\)/)
  assert.doesNotMatch(proxyEditor, /v-model="form\.interface"/)
  assert.match(proxyEditor, /proxy\?\.has_password \? t\('proxy\.keepPassword'\) : ''/)
  assert.match(proxyEditor, /localError\.message \|\| props\.error/)
  assert.match(proxyEditor, /<OverlayDialog/)
  assert.match(proxyEditor, /initial-focus=/)
  assert.match(proxyEditor, /button\[aria-haspopup="listbox"\]:not\(\[disabled\]\)/)
  assert.match(proxyEditor, /isIPAddress\(form\.listen_address\)/)
  assert.match(proxyEditor, /proxyCredentialError\(/)
})

test('proxy cards keep runtime truth separate from desired apply state', () => {
  for (const key of [
    'proxy.running',
    'proxy.waitingForLine',
    'proxy.disabled',
    'proxy.configurationError',
    'proxy.runtimeUnknown'
  ]) {
    assert.ok(proxyCard.includes(`t('${key}')`), `missing ${key}`)
  }
  for (const key of ['proxy.pendingCreate', 'proxy.pendingUpdate', 'proxy.deleting']) {
    assert.ok(proxyCard.includes(`t('${key}')`), `missing ${key}`)
  }
  assert.match(proxyCard, /return props\.runtime\?\.state \|\| 'unknown'/)
  assert.doesNotMatch(proxyCard, /props\.proxy\.enabled \? 'waiting_for_bearer'/)
  assert.ok(
    [...proxyCard.matchAll(/:disabled="busy \|\| pendingDelete"/g)].length >= 3
  )
  assert.match(proxyCard, /role="switch"/)
  assert.match(trafficView, /class="proxy-add-card"/)
  assert.match(trafficView, /t\('traffic\.addProxy'\)/)
})

test('runtime SSE applies line, network, and proxy truth without invalidation requests', () => {
  assert.match(trafficView, /loadBootstrap\(true\)/)
  assert.doesNotMatch(trafficView, /setInterval/)
  assert.match(runtimeEvents, /gateway\.subscribeRuntimeEvents/)
  assert.match(
    runtimeEvents,
    /acceptRuntimeCommunicationState\(runtime\.communication\)/
  )
  assert.match(
    runtimeEvents,
    /acceptNetworkSnapshot\([\s\S]*?runtime\.network\.status,[\s\S]*?runtime\.network\.proxies,[\s\S]*?true/
  )
  assert.doesNotMatch(runtimeEvents, /loadNetwork|requestActiveCallRefresh|case 'lines'/)
  assert.match(networkState, /acceptNetworkSnapshot\(snapshot, proxies\)/)
  assert.match(
    networkState,
    /current\?\.boot_epoch === snapshot\.boot_epoch[\s\S]*?Date\.parse\(snapshot\.observed_at\) < Date\.parse\(current\.observed_at\)/
  )
  assert.match(trafficView, /:error="networkState\.error"/)
})

test('traffic reports stale and exhausted synchronization without verbose detail', () => {
  assert.match(trafficView, /t\('traffic\.runtimeStale'\)/)
  assert.match(trafficView, /t\('traffic\.syncExhausted'\)/)
  assert.match(trafficView, /current\.apply_pending/)
  assert.match(trafficView, /current\.apply_exhausted/)
})

test('Escape or a click beside the proxy editor asks before the input is lost', async t => {
  // Text fields ask the page which of them has focus.
  const page = {
    document: { activeElement: null, querySelector: () => null }, Document: class {}, ShadowRoot: class {},
    window: new EventTarget()
  }
  const previous = Object.keys(page).map(name => [name, Object.getOwnPropertyDescriptor(globalThis, name)])
  Object.assign(globalThis, page)
  const component = name => new URL(`../src/components/${name}.vue`, import.meta.url)
  const Editor = await loadComponent(component('ProxyEditorModal'), {
    components: { './OverlayDialog.vue': await loadComponent(component('OverlayDialog')) }
  })
  const closed = []
  const view = mountComponent(Editor, {
    props: { open: true, lines: [], initialLineId: 'line-1', onClose: () => closed.push(true) },
    plugins: [i18n]
  })
  t.after(() => {
    answerConfirmation(false)
    view.unmount()
    for (const [name, descriptor] of previous) {
      if (descriptor) Object.defineProperty(globalThis, name, descriptor)
      else delete globalThis[name]
    }
  })
  const settle = () => new Promise(resolve => setImmediate(resolve))
  await settle()
  const [dialog] = findNodes(view.body, node => node.props?.role === 'dialog')
  const [address] = findNodes(view.body, node => node.tag === 'input' && node.props.placeholder === '127.0.0.1')
  const enter = async value => {
    address.value = value
    address.dispatchEvent({ type: 'input', target: address })
    await settle()
  }
  const dismissals = {
    Escape: () => dialog.props.onKeydown({ key: 'Escape', preventDefault() {}, stopPropagation() {} }),
    'a click beside it': () => dialog.parent.props.onMousedown({ target: dialog.parent, currentTarget: dialog.parent })
  }

  for (const [how, dismiss] of Object.entries(dismissals)) {
    await enter('127.0.0.1')
    closed.length = 0
    dismiss()
    await settle()
    assert.equal(confirmationState.request, null, `${how}: nothing was entered`)
    assert.equal(closed.length, 1, how)

    await enter('10.0.0.8')
    dismiss()
    await settle()
    assert.ok(confirmationState.request, how)
    answerConfirmation(false)
    await settle()
    assert.equal(closed.length, 1, `${how}: the editor stays open`)
    dismiss()
    await settle()
    answerConfirmation(true)
    await settle()
    assert.equal(closed.length, 2, how)
  }
})
