import assert from 'node:assert/strict'
import test from 'node:test'
import { h, nextTick } from 'vue'
import { createMemoryHistory, createRouter, RouterView } from 'vue-router'
import { gateway } from '../src/api/client.ts'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { i18n, translate } from '../src/i18n/index.ts'
import { answerConfirmation, confirmationState } from '../src/state/confirmation.ts'
import { clearSession, refreshSession } from '../src/state/session.ts'
import { resetWorkspaceState } from '../src/state/workspace.ts'
import { findNodes, hasClass, loadComponent, mountComponent } from './helpers/component-harness.mjs'

const panel = name => new URL(`../src/components/${name}.vue`, import.meta.url)
const masterDetail = await loadComponent(panel('settings/SettingsMasterDetail'))

async function settle() {
  for (let turn = 0; turn < 5; turn += 1) await new Promise(resolve => setImmediate(resolve))
  await nextTick()
}

async function openPanel(t, { component, section, entry, row, field, create }) {
  // Text fields ask the page which of them has focus.
  const page = {
    window: Object.assign(new EventTarget(), { location: { search: '' } }),
    document: { activeElement: null, documentElement: {} },
    Document: class {},
    ShadowRoot: class {}
  }
  const previous = Object.keys(page).map(name => [name, Object.getOwnPropertyDescriptor(globalThis, name)])
  Object.assign(globalThis, page)
  resetWorkspaceState()
  const original = { ...gateway }
  Object.assign(gateway, createFixtureGateway())
  gateway.getSession = async () => ({
    authenticated: true, setup_required: false, setup_code_required: false, user_id: 'user_admin',
    role: 'admin', ios_pairing_enabled: false, language: 'en-US'
  })
  await refreshSession()
  const router = createRouter({
    history: createMemoryHistory(),
    routes: [{
      name: 'settings',
      path: '/settings/:section?',
      component: await loadComponent(panel(component), {
        components: { './settings/SettingsMasterDetail.vue': masterDetail }
      })
    }]
  })
  await router.push(`/settings/${section}`)
  const view = mountComponent({ render: () => h(RouterView) }, { plugins: [router, i18n] })
  t.after(() => {
    while (confirmationState.request) answerConfirmation(false)
    view.unmount()
    clearSession()
    Object.assign(gateway, original)
    resetWorkspaceState()
    for (const [name, descriptor] of previous) {
      if (descriptor) Object.defineProperty(globalThis, name, descriptor)
      else delete globalThis[name]
    }
  })
  await settle()

  const rows = () => findNodes(view.container, node => node.tag === 'button' && hasClass(node, row))
  const input = () => findNodes(view.container, node =>
    node.tag === 'label' && node.children.some(child => child.text === translate(field))
  )[0].children.find(child => child.tag === 'input')
  return {
    // Phones show the entry that the address names, and the list when it names none.
    opened: () => router.currentRoute.value.query[entry],
    async tapSelected() {
      rows().find(node => hasClass(node, 'is-selected')).props.onClick()
      await settle()
    },
    async tapSaved() {
      rows().find(node => node.props.onClick).props.onClick()
      await settle()
    },
    async tapNew() {
      findNodes(view.container, node => node.props?.['aria-label'] === translate(create))[0].props.onClick()
      await settle()
    },
    unsavedEntries: () => rows().filter(node => !node.props.onClick).length,
    async back() {
      const leaving = router.push({ query: {} })
      await settle()
      return leaving
    },
    text: () => input().value,
    async type(value) {
      const node = input()
      node.value = value
      node.dispatchEvent({ type: 'input', target: node })
      await settle()
    }
  }
}

for (const panelUnderTest of [
  {
    component: 'TelegramSettingsForm', section: 'telegram', entry: 'bot',
    row: 'telegram-unit-row', field: 'telegram.name', create: 'telegram.newTelegramBot'
  },
  {
    component: 'UserSettingsPanel', section: 'users', entry: 'user',
    row: 'user-row', field: 'common.username', create: 'users.newMember'
  }
]) {
  const { section } = panelUnderTest

  test(`${section}: the entry selected from the start opens, and opens again after going back`, async t => {
    const view = await openPanel(t, panelUnderTest)
    assert.equal(view.opened(), undefined)
    await view.tapSelected()
    const first = view.opened()
    assert.ok(first)
    await view.back()
    assert.equal(view.opened(), undefined)
    await view.tapSelected()
    assert.equal(view.opened(), first)
  })

  test(`${section}: edits given up on the way back are gone when the entry opens again`, async t => {
    const view = await openPanel(t, panelUnderTest)
    await view.tapSelected()
    const saved = view.text()
    await view.type('Edited')
    const leaving = view.back()
    await settle()
    assert.ok(confirmationState.request, 'leaving an edited entry asks first')
    answerConfirmation(true)
    await leaving
    await view.tapSelected()
    assert.equal(confirmationState.request, null)
    assert.ok(view.opened())
    assert.equal(view.text(), saved)
  })

  test(`${section}: a session that has ended leaves an entry that was begun without a question`, async t => {
    const view = await openPanel(t, panelUnderTest)
    await view.tapNew()
    await view.type('Begun')
    const closing = () => {
      const event = new Event('beforeunload', { cancelable: true })
      window.dispatchEvent(event)
      return event.defaultPrevented
    }
    assert.equal(closing(), true, 'closing the tab asks while the input can be saved')
    clearSession('Your session has expired.')
    assert.equal(closing(), false)
    const leaving = view.back()
    await settle()
    assert.equal(confirmationState.request, null)
    await leaving
  })

  test(`${section}: a new entry that was begun is only given up after a question`, async t => {
    const view = await openPanel(t, panelUnderTest)
    await view.tapNew()
    await view.type('Begun')
    const ways = { 'another entry': view.tapSaved, 'another new entry': view.tapNew, 'the way back': view.back }
    for (const [way, leave] of Object.entries(ways)) {
      const leaving = leave()
      await settle()
      assert.ok(confirmationState.request, way)
      answerConfirmation(false)
      await leaving
      await settle()
      assert.equal(view.text(), 'Begun', way)
    }
    const leaving = view.back()
    await settle()
    answerConfirmation(true)
    await leaving
    await settle()
    assert.equal(view.unsavedEntries(), 0)
    assert.notEqual(view.text(), 'Begun')
  })

  test(`${section}: a new entry without any input goes without a question`, async t => {
    const view = await openPanel(t, panelUnderTest)
    await view.tapNew()
    assert.equal(view.unsavedEntries(), 1)
    void view.tapSaved()
    await settle()
    assert.equal(confirmationState.request, null)
    assert.equal(view.unsavedEntries(), 0)
    assert.ok(view.opened())
  })

  test(`${section}: selecting the entry being edited keeps the edits without a question`, async t => {
    const view = await openPanel(t, panelUnderTest)
    await view.type('Edited')
    await view.tapSelected()
    assert.equal(confirmationState.request, null)
    assert.equal(view.text(), 'Edited')
  })
}
