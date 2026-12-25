import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import test from 'node:test'
import { h, nextTick, reactive, toRaw } from 'vue'
import { i18n } from '../src/i18n/index.ts'
import { callState } from '../src/state/call.ts'
import { minimizeCallSurface, resetUIState, showCallSurface, uiState } from '../src/state/ui.ts'
import { createTestRenderer, findNodes, hasClass, loadComponent, textOf } from './helpers/component-harness.mjs'
import { declaration, rulesFor, splitTopLevel, styleBlocks } from './helpers/css-rules.mjs'

const source = path => new URL(`../src/${path}`, import.meta.url)
const text = path => readFile(source(path), 'utf8')

class HTMLElement {}
class HTMLInputElement extends HTMLElement {}
const page = { activeElement: null, body: {}, querySelector: () => null, querySelectorAll: () => [] }
const query = { matches: false, addEventListener() {}, removeEventListener() {} }
const globals = {
  document: page, HTMLElement, HTMLInputElement,
  window: {
    matchMedia: () => query, setInterval: () => 0, clearInterval() {}, setTimeout, clearTimeout,
    addEventListener() {}, removeEventListener() {}
  }
}
globalThis.window = globals.window
const options = { globals, components: { './CallSurface.vue': { render: () => h('button', { class: 'answer' }) } } }
const [Dialog, Dialer, Pill] = await Promise.all(
  ['OverlayDialog', 'DialerPanel', 'ActiveCallPill'].map(name => loadComponent(source(`components/${name}.vue`), options))
)

const call = {
  id: 'call-1', line_id: 'line-1', direction: 'incoming', remote_number: '+12025550101', display_name: 'Mom',
  phase: 'ringing', control_state: 'available', media_available: false, created_at: '2026-10-17T00:00:00Z'
}

/** The application with its dialer, and two dialogs, the second on top of the first. */
async function mountShell(t, layout) {
  callState.session = { ...call }
  showCallSurface()
  const dialogs = reactive({ editor: false, question: false, row: true, saving: false })
  const container = Object.assign({ children: [], props: {} }, { tag: 'main' })
  page.querySelector = selector => selector === '#app' ? container : null
  globalThis.document = page
  // Like in a browser, what is inert does not take the focus, and the focus is announced upwards.
  const renderer = createTestRenderer({ focus() {
    if (this.props.disabled) return
    for (let node = toRaw(this); node; node = toRaw(node.parent)) if (node.inert || node.props?.inert) return
    page.activeElement = this
    for (let node = toRaw(this); node; node = toRaw(node.parent)) node.props?.onFocusin?.({ target: this })
  } })
  const app = renderer.createApp({ render: () => [
    h('input', { class: 'page' }),
    h(Dialog, { open: dialogs.editor }, () => dialogs.row ? [h('input', { class: 'editor', disabled: dialogs.saving })] : []),
    h(Dialog, { open: dialogs.question }, () => h('button', { class: 'question' })),
    h(Dialer, layout),
    callState.session && uiState.callMinimized ? h(Pill, { ringing: true }) : null
  ] })
  app.use(i18n)
  app.mount(container)
  t.after(() => {
    app.unmount()
    callState.session = null
    resetUIState()
    delete globalThis.document
  })
  const nodes = name => [container, renderer.body].flatMap(root => findNodes(root, node => hasClass(node, name)))
  return {
    dialogs, nodes,
    /** Whether somebody can get at it by pointer, keyboard and screen reader. */
    reachable(name) {
      const [found] = nodes(name)
      assert.ok(found, `${name} is on the page`)
      for (let node = toRaw(found); node; node = toRaw(node.parent)) if (node.inert || node.props?.inert) return false
      return true
    }
  }
}

const layouts = {
  'docked beside the page': { permanent: true, nonModal: true },
  'floating over the page': { permanent: false, nonModal: true },
  'on a phone': { permanent: false, nonModal: false }
}

for (const [where, layout] of Object.entries(layouts)) {
  test(`a call can be answered and ended while dialogs are open, ${where}`, async t => {
    const shell = await mountShell(t, layout)
    shell.dialogs.editor = true
    await nextTick()
    assert.equal(shell.reachable('page'), false)
    assert.equal(shell.reachable('editor'), true)
    assert.equal(shell.reachable('answer'), true)
    assert.ok(hasClass(shell.nodes('dialer-panel')[0].parent, 'is-above-dialogs'))

    shell.dialogs.question = true
    await nextTick()
    assert.deepEqual(['editor', 'question', 'answer'].map(shell.reachable), [false, true, true])

    minimizeCallSurface()
    await nextTick()
    assert.equal(shell.nodes('answer').length, 0)
    assert.equal(shell.reachable('active-call-pill'), true)
    assert.match(textOf(shell.nodes('active-call-pill')[0]), /Incoming call.*Mom/)

    shell.dialogs.question = false
    shell.dialogs.editor = false
    await nextTick()
    assert.equal(shell.reachable('page'), true)
  })
}

test('a call lies beside the page in every window but that of a phone, and page and dialogs leave it all of its width', async t => {
  const beside = {}
  for (const [where, layout] of Object.entries(layouts)) {
    const shell = await mountShell(t, layout)
    beside[where] = hasClass(shell.nodes('dialer-panel--call')[0].parent, 'dialer-host')
  }
  assert.deepEqual(beside, { 'docked beside the page': true, 'floating over the page': true, 'on a phone': false })

  const [styles, dialer, dialog] = await Promise.all([
    text('style.css'), text('components/DialerPanel.vue'), text('components/OverlayDialog.vue')
  ])
  const only = (source, selector, name) => rulesFor(source, selector).find(rule => declaration(rule, name))
  const width = declaration(only(styleBlocks(dialer).join(), '.dialer-host', 'width'), 'width')
  const withCall = only(styles, ':root:has(.dialer-panel--call)', '--call-panel-room')
  assert.deepEqual(withCall.conditions, ['@media (min-width: 641px)'])
  assert.equal(declaration(withCall, '--call-panel-room'), width)
  assert.equal(declaration(only(styles, ':root', '--page-side-room'), '--page-side-room'), 'var(--call-panel-room)')
  assert.equal(declaration(only(styles, '.route-stage', 'margin-right'), 'margin-right'), 'var(--page-side-room)')
  const [, right] = splitTopLevel(declaration(only(styleBlocks(dialog).join(), '.overlay-backdrop', 'padding'), 'padding'), ' ')
  assert.equal(right, 'calc(var(--space-5) + var(--call-panel-room))')
})

for (const where of ['docked beside the page', 'floating over the page']) {
  test(`without a call the dialer is as far away as the page while a dialog is open, ${where}`, async t => {
    const shell = await mountShell(t, layouts[where])
    callState.session = null
    uiState.dialerOpen = true
    await nextTick()
    assert.equal(shell.reachable('dialer-panel'), true)
    shell.dialogs.editor = true
    await nextTick()
    assert.equal(shell.reachable('dialer-panel'), false)
  })
}

test('a call lies above every dialog, as a panel and as a pill, and dialogs open below the pill', async () => {
  const [styles, dialer, pill, dialog] = await Promise.all([
    text('style.css'), text('components/DialerPanel.vue'), text('components/ActiveCallPill.vue'),
    text('components/OverlayDialog.vue')
  ])
  const layer = Object.fromEntries([...styles.matchAll(/--layer-([a-z-]+): (\d+);/g)].map(([, name, value]) => [name, Number(value)]))
  assert.ok(layer.call > layer.dialog && layer.call > layer.critical, JSON.stringify(layer))
  assert.match(dialer, /z-index: var\(--layer-dialer-nonmodal\);[\s\S]*\.is-above-dialogs \{\s*z-index: var\(--layer-call\);/)
  assert.match(pill, /\.active-call-pill \{[^}]*z-index: var\(--layer-call\);/)
  assert.match(dialog, /--overlay-top: max\(var\(--space-5\), var\(--call-pill-room\)\);/)
  assert.match(dialog, /padding:\s*var\(--overlay-top\)/)
})

// A dialog takes the focus once it is on the page.
const opened = () => new Promise(resolve => setImmediate(resolve))
const partings = {
  'puts it away': minimizeCallSurface,
  // That it has ended stays on the screen for a second.
  'hangs up': () => { callState.session = { ...callState.session, phase: 'ended' } },
  'loses it': () => { callState.session = null }
}
for (const [where, layout] of Object.entries(layouts)) {
  for (const [parting, leave] of Object.entries(partings)) {
    test(`whoever is in a call and ${parting} is back where they were in the dialog they opened, ${where}`, async t => {
      const shell = await mountShell(t, layout)
      const focus = name => shell.nodes(name)[0].focus()
      const focused = () => String(toRaw(page.activeElement).props?.class)
      t.after(() => { page.activeElement = null })
      focus('page')
      shell.dialogs.editor = true
      await opened()
      focus('editor')
      assert.equal(focused(), 'editor')
      focus('answer')
      leave()
      await nextTick()
      assert.equal(focused(), 'editor')

      callState.session = { ...call, id: 'call-2' }
      showCallSurface()
      await nextTick()
      shell.dialogs.question = true
      await opened()
      focus('answer')
      leave()
      await nextTick()
      const [, question] = shell.nodes('overlay-dialog')
      assert.equal(question.contains(page.activeElement), true, 'the topmost dialog, where Escape closes it')
    })
  }
}

for (const [what, change] of [['is gone', { row: false }], ['cannot be used', { saving: true }]]) {
  test(`the dialog itself takes the focus if the field somebody was in ${what} meanwhile`, async t => {
    const shell = await mountShell(t, layouts['floating over the page'])
    t.after(() => { page.activeElement = null })
    shell.dialogs.editor = true
    await opened()
    shell.nodes('editor')[0].focus()
    shell.nodes('answer')[0].focus()
    Object.assign(shell.dialogs, change)
    await nextTick()
    minimizeCallSurface()
    await nextTick()
    assert.equal(toRaw(page.activeElement), toRaw(shell.nodes('overlay-dialog')[0]))
  })
}

test('a call that comes and goes leaves the focus with somebody who is typing', async t => {
  const field = name => Object.assign(new HTMLInputElement(), { name, isConnected: true, focus() { page.activeElement = this } })
  const [name, notes] = [field('name'), field('notes')]
  callState.session = null
  const shell = await mountShell(t, layouts['floating over the page'])
  callState.session = null
  await nextTick()
  page.activeElement = name
  callState.session = { ...call }
  await nextTick()
  page.activeElement = notes
  callState.session = null
  await nextTick()
  assert.equal(page.activeElement.name, 'notes')

  // Whoever used the call's own buttons gets back to where they were.
  callState.session = { ...call }
  await nextTick()
  page.activeElement = shell.nodes('answer')[0]
  callState.session = null
  await nextTick()
  assert.equal(page.activeElement.name, 'notes')
})
