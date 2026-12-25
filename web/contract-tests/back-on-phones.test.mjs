import assert from 'node:assert/strict'
import test from 'node:test'
import { nextTick } from 'vue'
import { createWebHistory } from 'vue-router'
import { callState } from '../src/state/call.ts'
import { answerConfirmation, confirmationState } from '../src/state/confirmation.ts'
import { registerOverlay, unregisterOverlay } from '../src/state/overlay.ts'
import { closeDialer, openDialer, resetUIState, showCallSurface, uiState } from '../src/state/ui.ts'
import { mountShell, settle } from './helpers/app-shell.mjs'
import { loadComponent, mountComponent } from './helpers/component-harness.mjs'

// The history of a browser tab in which something else was open before. As in a browser, going
// back takes effect a moment later, and what one listener starts goes on before the next is told.
function openTab(t) {
  const listeners = new Set()
  const { addEventListener, removeEventListener } = window
  t.after(() => Object.assign(window, { addEventListener, removeEventListener }))
  window.addEventListener = (type, listener) => type === 'popstate' ? listeners.add(listener) : addEventListener(type, listener)
  window.removeEventListener = (type, listener) => type === 'popstate' ? listeners.delete(listener) : removeEventListener(type, listener)
  const entries = [{ url: 'elsewhere', state: null }, { url: '/', state: null }]
  let at = 1
  const place = () => new URL(entries[at].url, 'http://localhost')
  const entry = (state, url) => ({ state: structuredClone(state), url: new URL(url, 'http://localhost').href.slice(16) })
  const history = {
    get state() { return entries[at].state },
    get length() { return entries.length },
    pushState(state, _, url) { entries.splice(at += 1, Infinity, entry(state, url)) },
    replaceState(state, _, url) { entries[at] = entry(state, url) },
    go(delta) {
      setImmediate(async () => {
        if (!entries[at + delta]) return
        at += delta
        if (!at) return
        for (const listener of listeners) {
          listener({ state: history.state })
          await new Promise(resolve => setImmediate(resolve))
        }
      })
    }
  }
  const location = {
    host: 'localhost', protocol: 'http:',
    get pathname() { return place().pathname }, get search() { return place().search }, get hash() { return place().hash }
  }
  Object.assign(window, { history, location, scrollX: 0, scrollY: 0 })
  Object.assign(globalThis, { history, location })
  return { history, url: () => entries[at].url }
}

async function openApp(t, { wide = false } = {}) {
  const tab = openTab(t)
  const { matchMedia } = window
  window.matchMedia = () => ({ matches: wide, addEventListener() {}, removeEventListener() {} })
  t.after(() => { window.matchMedia = matchMedia; callState.session = null; resetUIState() })
  resetUIState()
  const shell = await mountShell(t, '/', { history: createWebHistory() })
  return {
    ...shell,
    async open(path) { await shell.router.push(path); await settle() },
    async back() { tab.history.go(-1); for (let i = 0; i < 4; i += 1) await settle() },
    /** What the address bar says; the application shows the page for it. */
    get at() {
      const url = tab.url()
      if (url !== 'elsewhere') assert.equal(shell.router.currentRoute.value.fullPath, url)
      return url
    }
  }
}

test('Back closes the dialer and leaves the page; the next one goes back', async t => {
  const app = await openApp(t)
  await app.open('/messages')
  openDialer()
  await settle()
  await app.back()
  assert.equal(uiState.dialerOpen, false)
  assert.equal(app.at, '/messages')

  await app.back()
  assert.equal(app.at, '/')
  // Also on the first page, before which something else was open in this tab.
  openDialer()
  await settle()
  await app.back()
  assert.equal(uiState.dialerOpen, false)
  assert.equal(app.at, '/')
  await app.back()
  assert.equal(app.at, 'elsewhere')
})

test('after something was closed by its own button, one Back leaves the page', async t => {
  const app = await openApp(t)
  await app.open('/messages')
  for (let time = 0; time < 2; time += 1) {
    openDialer()
    await settle()
    closeDialer()
    await settle()
  }
  await app.back()
  assert.equal(app.at, '/')
})

test('what is opened from the More sheet leads back to the page it was opened on', async t => {
  const app = await openApp(t)
  await app.open('/messages')
  await app.press('More')
  // The link closes the sheet and opens its page.
  const [link] = app.nodes(node => node.tag === 'a' && node.props.href === '/traffic' && node.props.onClick)
  link.props.onClick({ preventDefault() {}, button: 0 })
  await settle()
  await app.open('/traffic')
  assert.equal(app.at, '/traffic')
  await app.back()
  assert.equal(app.at, '/messages')
  await app.back()
  assert.equal(app.at, '/')
})

test('Back puts a call away without ending it', async t => {
  const app = await openApp(t)
  await app.open('/messages')
  callState.session = {
    id: 'call-1', line_id: 'line-fixture-main', direction: 'incoming', remote_number: '+12025550101', display_name: 'Mom',
    phase: 'active', control_state: 'owned', media_available: false, created_at: '2026-10-17T00:00:00Z'
  }
  showCallSurface()
  await settle()
  await app.back()
  assert.equal(uiState.callMinimized, true)
  assert.equal(callState.session.id, 'call-1')
  assert.equal(app.at, '/messages')
})

test('Back closes the topmost dialog, and as often as there is one', async t => {
  const app = await openApp(t)
  await app.open('/contacts')
  const closed = []
  const dialog = id => registerOverlay(id, { focus() {}, close() { closed.push(id); unregisterOverlay(id) } })
  t.after(() => { unregisterOverlay('editor'); unregisterOverlay('question') })
  dialog('editor')
  await settle()
  dialog('question')
  await settle()
  for (const expected of [['question'], ['question', 'editor']]) {
    await app.back()
    assert.deepEqual(closed, expected)
    assert.equal(app.at, '/contacts')
  }
  await app.back()
  assert.equal(app.at, '/')
})

test('in a wide window Back goes back at once, whatever is open beside the page', async t => {
  const app = await openApp(t, { wide: true })
  await app.open('/messages')
  openDialer()
  await settle()
  await app.back()
  assert.equal(app.at, '/')
})

test('a dialog with something unsaved asks before Back closes it', async t => {
  const { closeTopmostOverlay } = await import('../src/state/overlay.ts')
  globalThis.document.activeElement = null
  const Dialog = await loadComponent(new URL('../src/components/OverlayDialog.vue', import.meta.url), {
    globals: { document: { activeElement: null } }
  })
  const closes = []
  const view = mountComponent(Dialog, { props: { open: true, guardClose: true, onClose: () => closes.push(true) } })
  t.after(view.unmount)
  for (const answer of [false, true]) {
    closeTopmostOverlay()
    await nextTick()
    assert.ok(confirmationState.request)
    answerConfirmation(answer)
    await settle()
    assert.equal(closes.length, answer ? 1 : 0)
  }
})
