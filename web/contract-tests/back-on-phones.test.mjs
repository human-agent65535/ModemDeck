import assert from 'node:assert/strict'
import test from 'node:test'
import { h, nextTick, ref } from 'vue'
import { useUnsavedChangesGuard } from '../src/composables/useUnsavedChangesGuard.ts'
import { createPageHistory } from '../src/router/pageHistory.ts'
import { callState, requestActiveCallRefresh } from '../src/state/call.ts'
import { answerConfirmation, confirmationState, requestConfirmation } from '../src/state/confirmation.ts'
import { registerOverlay, unregisterOverlay } from '../src/state/overlay.ts'
import { closeDialer, minimizeCallSurface, openDialer, resetUIState, showCallSurface, uiState } from '../src/state/ui.ts'
import { mountShell, settle } from './helpers/app-shell.mjs'
import { loadComponent, mountComponent, renderAllSlots, textOf } from './helpers/component-harness.mjs'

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
/** Writes into the first text field that `which` holds for. */
async function write(app, which, text) {
  const [field] = app.nodes(node => node.tag === 'input' && which(node))
  field.value = text
  field.dispatchEvent({ type: 'input', target: field })
  await settle()
}
const isName = node => node.props.autocomplete === 'name'
const OverlayDialog = await component('OverlayDialog')
const ConfirmationDialog = await component('ConfirmationDialog', { './OverlayDialog.vue': OverlayDialog })

async function openApp(t, { wide = false, pages, ...server } = {}) {
  const tab = openTab(t)
  const { matchMedia } = window
  window.matchMedia = () => ({ matches: wide, addEventListener() {}, removeEventListener() {} })
  t.after(() => { window.matchMedia = matchMedia; callState.session = null; resetUIState() })
  resetUIState()
  const shell = await mountShell(t, '/', { history: createPageHistory(), ...server }, pages)
  // Questions stand beside the shell.
  const questions = mountComponent(ConfirmationDialog)
  t.after(() => { answerConfirmation(false); questions.unmount() })
  return {
    ...shell,
    async open(path) { await shell.router.push(path); await settle() },
    async back(steps = 1) { tab.history.go(-steps); for (let i = 0; i < 4; i += 1) await settle() },
    forward() { return this.back(-1) },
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

test('in a wide window Back waits for the answer to an open question', async t => {
  const app = await openApp(t, { wide: true, pages: { settings: Draft } })
  t.after(() => { text.value = '' })
  for (const path of ['/messages', '/calls', '/settings/users']) await app.open(path)
  text.value = 'half a name'
  for (const [answer, path] of [[false, '/settings/users'], [true, '/calls']]) {
    // As with a double click.
    for (let click = 0; click < 2; click += 1) await app.back()
    answerConfirmation(answer)
    await settle()
    assert.equal(app.at, path)
  }
  assert.equal(text.value, '')
})

for (const wide of [false, true]) test(`Forward waits for the answer to an open question, ${wide ? 'in a wide window' : 'on a phone'}`, async t => {
  const app = await openApp(t, { wide, pages: { settings: Draft } })
  t.after(() => { text.value = '' })
  for (const path of ['/messages', '/calls', '/settings/users']) await app.open(path)
  text.value = 'half a name'
  await app.back()
  await app.forward()
  assert.ok(confirmationState.request)
  answerConfirmation(true)
  await settle()
  assert.equal(app.at, '/calls')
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

const ringing = {
  id: 'call-2', line_id: 'line-fixture-main', direction: 'incoming', remote_number: '+12025550102', display_name: 'Dad',
  phase: 'ringing', control_state: 'available', media_available: false, created_at: '2026-10-17T00:00:00Z'
}

/** Somebody who has allowed notifications, and what comes in. */
async function openNotified(t, options) {
  const shown = []
  const { isSecureContext, localStorage, focus } = window
  Object.assign(window, { isSecureContext: true, localStorage: { getItem: () => 'enabled' }, focus() {} })
  // The sound of a message.
  document.createElement = () => ({ addEventListener() {}, removeEventListener() {}, setAttribute() {}, load() {}, pause() {}, async play() {} })
  globalThis.Notification = class {
    static permission = 'granted'
    constructor(title) { shown.push(Object.assign(this, { title })) }
    close() {}
  }
  t.after(() => {
    delete globalThis.Notification
    delete document.createElement
    Object.assign(window, { isSecureContext, localStorage, focus })
  })
  let messages
  let calls = []
  const callsAre = async active => { calls = active; await requestActiveCallRefresh(); await settle() }
  const app = await openApp(t, {
    ...options, subscribeMessageEvents: handlers => { messages = handlers; return () => {} },
    getActiveCallSnapshot: async () => ({ calls, reservations: [] })
  })
  return Object.assign(app, {
    /** A message arrives, and somebody presses its notification. */
    async pressMessage(id) {
      messages.onMessage({
        message_id: id, thread_key: 'line-fixture-main|+12025550103', line_id: 'line-fixture-main', peer: '+12025550103',
        content: 'hello', timestamp: '2026-10-17T00:00:00Z', observed_at: new Date().toISOString()
      })
      shown.at(-1).onclick()
      await settle()
    },
    // Each call is announced once.
    ring: () => callsAre([{ ...ringing, id: t.name }]),
    hangUp: () => callsAre([]),
    async pressCall() { shown.at(-1).onclick(); await settle() }
  })
}
const covers = {
  'the dialer': () => openDialer('+12025550199'),
  'a call': () => { callState.session = { ...ringing, id: 'call-1', phase: 'active', control_state: 'owned' }; showCallSurface() }
}
const covered = () => uiState.dialerOpen || Boolean(callState.session) && !uiState.callMinimized

for (const [what, cover] of Object.entries(covers)) {
  test(`the notification of a message shows its conversation, which ${what} made way for`, async t => {
    const app = await openNotified(t)
    await app.open('/calls')
    cover()
    await settle()
    assert.equal(covered(), true)
    await app.pressMessage(`from ${what}`)
    assert.match(app.at, /^\/messages\/m_/)
    assert.equal(covered(), false)
    await app.back()
    assert.equal(app.at, '/calls')
  })
}

for (const wide of [false, true]) {
  test(`the notification of a call shows it over what somebody is writing, who goes on with that afterwards, ${wide ? 'in a wide window' : 'on a phone'}`, async t => {
    const app = await openNotified(t, { wide, pages: { settings: Draft } })
    t.after(() => { text.value = '' })
    await app.open('/settings/users')
    text.value = 'half a name'
    await app.ring()
    minimizeCallSurface()
    await app.pressCall()
    assert.equal(callState.session.phase, 'ringing')
    assert.equal(covered(), true)
    await app.hangUp()
    assert.equal(confirmationState.request, null)
    assert.equal(app.at, '/settings/users')
    assert.equal(text.value, 'half a name')
  })
}

test('the notification of a call that is over leads to the page of calls, which nothing covers', async t => {
  const app = await openNotified(t, { pages: { settings: Draft } })
  await app.open('/settings/users')
  text.value = 'half a name'
  await app.ring()
  await app.hangUp()
  await app.pressCall()
  assert.equal(covered(), false)
  assert.ok(confirmationState.request)
  answerConfirmation(true)
  await settle()
  assert.equal(app.at, '/calls')
})

test('in a wide window a notification leaves the dialer and a call beside the page', async t => {
  const app = await openNotified(t, { wide: true })
  covers['a call']()
  uiState.dialerOpen = true
  await app.pressMessage('wide')
  assert.match(app.at, /^\/messages\/m_/)
  assert.deepEqual([uiState.dialerOpen, uiState.callMinimized], [true, false])
})

test('the notification of a message takes an open question along, as a no', async t => {
  const app = await openNotified(t)
  await app.open('/calls')
  const answers = []
  void requestConfirmation({ title: 'Delete this call?' }).then(answer => answers.push(answer))
  await settle()
  await app.pressMessage('during a question')
  assert.match(app.at, /^\/messages\/m_/)
  assert.equal(confirmationState.request, null)
  assert.deepEqual(answers, [false])
})

test('whoever is asked about going back and presses a notification is asked about that instead', async t => {
  const app = await openNotified(t, { pages: { settings: Draft } })
  t.after(() => { text.value = '' })
  for (const path of ['/messages', '/settings/users']) await app.open(path)
  text.value = 'half a name'
  await app.back()
  await app.pressMessage('meanwhile')
  assert.ok(confirmationState.request)
  assert.equal(app.at, '/settings/users')
  answerConfirmation(true)
  await settle()
  assert.match(app.at, /^\/messages\/m_/)
  await app.back()
  assert.equal(app.at, '/settings/users')
})

/** The page of contacts with one of them being edited, in the real editor. */
async function editContact(t, path, { open = openApp, ...options } = {}) {
  const ContactEditor = await component('ContactEditor', { './OverlayDialog.vue': OverlayDialog })
  const editing = ref(false)
  const app = await open(t, { ...options, pages: { contacts: {
    setup: () => () => h(ContactEditor, { open: editing.value, defaultLineId: '', onClose() { editing.value = false } })
  } } })
  for (const step of [path].flat()) await app.open(step)
  editing.value = true
  await settle()
  return Object.assign(app, {
    write: text => write(app, isName, text),
    /** What is written in the editor, as long as it is there. */
    written: () => app.nodes(isName)[0]?.value,
    /** Whether the browser asks before it closes the tab. */
    closingAsks() {
      let asks = false
      window.dispatch('beforeunload', { preventDefault() { asks = true } })
      return asks
    }
  })
}

for (const [where, from, to] of [['to the list of contacts', '/contacts/c-1', '/contacts'], ['to another page', '/contacts', '/messages']]) {
  test(`in a wide window Back ${where} takes the contact that is being edited along`, async t => {
    const app = await editContact(t, [to, from], { wide: true })
    assert.equal(app.closingAsks(), false)
    await app.back()
    assert.equal(confirmationState.request, null)
    assert.equal(app.at, to)
    assert.equal(app.written(), undefined)
  })

  test(`in a wide window Back ${where} asks about a contact that is not saved, and then takes it along`, async t => {
    const app = await editContact(t, [to, from], { wide: true })
    await app.write('Dad')
    assert.equal(app.closingAsks(), true)
    await app.back()
    assert.ok(confirmationState.request)
    answerConfirmation(false)
    await settle()
    assert.equal(app.at, from)
    assert.equal(app.written(), 'Dad')

    await app.back()
    answerConfirmation(true)
    await settle()
    assert.equal(app.at, to)
    assert.equal(app.written(), undefined)
    assert.equal(app.closingAsks(), false)
  })
}

test('the notification of a message asks before it leads away from a contact that is not saved', async t => {
  const app = await editContact(t, '/contacts', { open: openNotified })
  await app.write('Dad')

  await app.pressMessage('stay')
  assert.ok(confirmationState.request)
  answerConfirmation(false)
  await settle()
  assert.equal(app.at, '/contacts')
  assert.equal(app.written(), 'Dad')

  await app.pressMessage('leave')
  answerConfirmation(true)
  await settle()
  assert.match(app.at, /^\/messages\/m_/)
})

const form = (name, components = {}) => component(name, { './OverlayDialog.vue': OverlayDialog, ...components })
const NumberActions = await form('ContactNumberActions', { './ContactEditor.vue': await form('ContactEditor') })
const Users = await form('UserSettingsPanel', { './settings/SettingsMasterDetail.vue': await component('settings/SettingsMasterDetail') })
const ProxyEditor = await form('ProxyEditorModal')
const calls = { name: 'calls', path: '/calls', page: { setup: () => () => h(NumberActions, { number: '+12025550177' }) } }
const saving = ref(false)
/** Every dialog that saves something, and how it is opened and filled in. */
const dialogsThatSave = {
  'a new contact': { ...calls, request: 'createContact', async fill(app) {
    await app.press('New contact')
    await write(app, isName, 'Dad')
  } },
  'the number of a contact': { ...calls, request: 'updateContact', async fill(app) {
    await app.press('Add to existing contact')
    app.nodes(node => node.props.role === 'option')[0].props.onClick()
  } },
  'a password': { name: 'settings', path: '/settings/users', page: Users, request: 'setMemberPassword', async fill(app) {
    app.byClass('user-row').at(-1).props.onClick()
    await settle()
    await app.press('Set password')
    await write(app, node => node.props.autocomplete === 'new-password', 'long enough for a member')
  } },
  'a proxy': {
    name: 'traffic', path: '/traffic',
    page: { setup: () => () => h(ProxyEditor, { open: true, lines: [], initialLineId: 'line-1', busy: saving.value, onSave() { saving.value = true } }) },
    fill: app => write(app, node => node.props.placeholder === '127.0.0.1', '10.0.0.8')
  }
}

for (const [what, { name, path, page, request, fill }] of Object.entries(dialogsThatSave)) {
  for (const wide of [false, true]) {
    test(`nothing closes the dialog or asks while ${what} is being saved, ${wide ? 'in a wide window' : 'on a phone'}`, async t => {
      const noAnswer = request && { [request]: () => new Promise(() => {}) }
      const app = await openApp(t, { wide, pages: { [name]: page }, ...noAnswer })
      t.after(() => { saving.value = false })
      for (const step of ['/messages', path]) await app.open(step)
      await fill(app)
      await settle()
      const { at } = app
      const dialog = () => app.nodes(node => node.props.role === 'dialog')[0]
      const inDialog = predicate => app.nodes(node => predicate(node) && dialog().contains(node))
      inDialog(node => node.tag === 'form')[0].props.onSubmit({ preventDefault() {} })
      await settle()

      const ways = {
        Escape: () => dialog().props.onKeydown({ key: 'Escape', preventDefault() {}, stopPropagation() {} }),
        'a click beside it': () => dialog().parent.props.onMousedown({ target: dialog().parent, currentTarget: dialog().parent }),
        Back: () => app.back()
      }
      for (const [way, leave] of Object.entries(ways)) {
        await leave()
        await settle()
        assert.equal(confirmationState.request, null, way)
        assert.ok(dialog(), way)
        assert.equal(app.at, at, way)
      }
      for (const label of ['Close', 'Cancel']) {
        const [button] = inDialog(node => node.tag === 'button' && [textOf(node).trim(), node.props['aria-label']].includes(label))
        assert.equal(button.props.disabled, true, label)
      }
    })
  }
}

test('a contact that has been saved is shown on its page', async t => {
  const Contacts = await loadComponent(new URL('../src/views/ContactsView.vue', import.meta.url), {
    components: {
      '../components/ContactEditor.vue': await form('ContactEditor'),
      '../components/workspace/WorkspaceListHeader.vue': renderAllSlots,
      '../components/workspace/WorkspaceMasterDetail.vue': renderAllSlots
    }
  })
  const app = await openApp(t, {
    pages: { contacts: Contacts },
    createContact: async input => ({ ...input, id: 'c-1', revision: 1, phones: input.phones.map(phone => ({ ...phone, id: 'p-1' })) })
  })
  await app.open('/contacts')
  await app.press('New contact')
  await write(app, isName, 'Dad')
  await write(app, node => node.props.type === 'tel', '+12025550177')
  app.nodes(node => node.tag === 'form')[0].props.onSubmit({ preventDefault() {} })
  await settle()
  assert.equal(app.at, '/contacts/c-1')
  assert.deepEqual(app.nodes(isName), [])
})
