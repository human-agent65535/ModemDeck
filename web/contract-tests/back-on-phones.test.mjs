import assert from 'node:assert/strict'
import test from 'node:test'
import { h, nextTick, ref } from 'vue'
import { useUnsavedChangesGuard } from '../src/composables/useUnsavedChangesGuard.ts'
import { createPageHistory } from '../src/router/pageHistory.ts'
import { callState } from '../src/state/call.ts'
import { answerConfirmation, confirmationState, requestConfirmation } from '../src/state/confirmation.ts'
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

const component = (name, components) => loadComponent(new URL(`../src/components/${name}.vue`, import.meta.url), {
  components, globals: { document: { activeElement: null } }
})
const OverlayDialog = await component('OverlayDialog')
const ConfirmationDialog = await component('ConfirmationDialog', { './OverlayDialog.vue': OverlayDialog })

async function openApp(t, { wide = false, pages } = {}) {
  const tab = openTab(t)
  const { matchMedia } = window
  window.matchMedia = () => ({ matches: wide, addEventListener() {}, removeEventListener() {} })
  t.after(() => { window.matchMedia = matchMedia; callState.session = null; resetUIState() })
  resetUIState()
  const shell = await mountShell(t, '/', { history: createPageHistory() }, pages)
  // Questions stand beside the shell.
  const questions = mountComponent(ConfirmationDialog)
  t.after(() => { answerConfirmation(false); questions.unmount() })
  return {
    ...shell,
    async open(path) { await shell.router.push(path); await settle() },
    async back(steps = 1) { tab.history.go(-steps); for (let i = 0; i < 4; i += 1) await settle() },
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
  await app.back()
  assert.equal(app.at, 'elsewhere')
})

test('several steps back at once close one thing as well, and the page stays', async t => {
  const app = await openApp(t)
  for (const path of ['/messages', '/calls', '/contacts']) await app.open(path)
  openDialer()
  await settle()
  await app.back(2)
  assert.equal(uiState.dialerOpen, false)
  assert.equal(app.at, '/contacts')
  await app.back(2)
  assert.equal(app.at, '/messages')
})

/** A page whose text is not saved, which asks before that is lost. */
const text = ref('')
const Draft = { setup: () => { useUnsavedChangesGuard(() => Boolean(text.value), () => { text.value = '' }); return () => h('section') } }

test('Back from a page with something unsaved asks, and then leaves it for the page before', async t => {
  const app = await openApp(t, { pages: { settings: Draft } })
  for (const path of ['/messages', '/settings/users']) await app.open(path)
  text.value = 'half a name'
  // Once more, while it asks, is no as well.
  for (const no of [async () => { answerConfirmation(false); await settle() }, () => app.back()]) {
    await app.back()
    assert.ok(confirmationState.request)
    await no()
    assert.equal(confirmationState.request, null)
    assert.equal(app.at, '/settings/users')
    assert.equal(text.value, 'half a name')
  }

  await app.back()
  answerConfirmation(true)
  await settle()
  assert.equal(text.value, '')
  assert.equal(app.at, '/messages')
  await app.back()
  assert.equal(app.at, '/')
})

test('Back never returns to a conversation that was deleted', async t => {
  const app = await openApp(t)
  for (const path of ['/messages', '/messages/deleted']) await app.open(path)
  const confirmed = requestConfirmation({ title: 'Delete this conversation?' })
  await settle()
  answerConfirmation(true)
  assert.equal(await confirmed, true)
  await app.router.replace('/messages')
  await settle()
  openDialer()
  await settle()
  await app.back()
  assert.equal(uiState.dialerOpen, false)
  assert.equal(app.at, '/messages')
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
  const closes = []
  const view = mountComponent(OverlayDialog, { props: { open: true, guardClose: true, onClose: () => closes.push(true) } })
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
