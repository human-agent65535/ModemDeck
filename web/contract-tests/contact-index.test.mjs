import assert from 'node:assert/strict'
import test from 'node:test'
import { effectScope, nextTick } from 'vue'
import { createMemoryHistory, createRouter } from 'vue-router'
import { gateway } from '../src/api/client.ts'
import { parseContactIndex } from '../src/api/contract.ts'
import { useDurablePageRefresh } from '../src/composables/useDurablePageRefresh.ts'
import { i18n } from '../src/i18n/index.ts'
import { resetFeedback } from '../src/state/feedback.ts'
import { acceptRuntimeState, shutdownRuntimeEvents } from '../src/state/runtimeEvents.ts'
import * as workspace from '../src/state/workspace.ts'
import { findNodes, loadComponent, mountComponent } from './helpers/component-harness.mjs'

const target = {
  id: 'contact-51',
  display_name: '张伟',
  phones: [{ number: '090-1234-5678', normalized_number: '+819012345678' }]
}
const firstPage = Array.from({ length: 50 }, (_, index) => ({
  id: `contact-${index + 1}`, display_name: `Person ${index + 1}`, phones: []
}))
const component = (name, options) => loadComponent(
  new URL(`../src/components/${name}.vue`, import.meta.url), options
)
const loadActions = () => component('ContactNumberActions', { components: {
  './OverlayDialog.vue': {
    props: ['open'],
    inheritAttrs: false,
    setup: (props, { slots }) => () => props.open ? slots.default?.() : null
  }
} })
const action = (view, key) => findNodes(view.container, node => node.props['aria-label'] === i18n.global.t(key))
async function contactRouter() {
  const router = createRouter({ history: createMemoryHistory(), routes: [
    { name: 'contacts', path: '/contacts/:contactId?', component: {} }
  ] })
  await router.push('/contacts')
  return router
}

test('the index parses both number forms and requires the compact fields', () => {
  const entry = { id: target.id, display_name: target.display_name, phones: [
    { original_number: '090-1234-5678', canonical_e164: '+819012345678' }
  ] }
  assert.deepEqual(parseContactIndex({ contacts: [entry] }), [target])
  assert.throws(() => parseContactIndex({ contacts: [{ ...entry, phones: undefined }] }), /phones/)
  assert.throws(() => parseContactIndex({ contacts: [
    { ...entry, phones: [{ original_number: '090-1234-5678' }] }
  ] }), /canonical_e164/)
})

test('a contact beyond the first page appears in dial and recipient suggestions and has a view action', async t => {
  workspace.resetWorkspaceState()
  const original = { ...gateway }
  t.after(() => { Object.assign(gateway, original); workspace.resetWorkspaceState() })
  gateway.listContacts = async () => ({
    items: firstPage, meta: { limit: 50, has_more: true, next_cursor: 'next' }
  })
  gateway.listContactIndex = async () => [...firstPage, target]
  await workspace.loadContacts()
  await workspace.loadContactIndex()
  assert.equal(workspace.contactsResource.data.length, 50)
  assert.equal(workspace.contactForNumber(target.phones[0].normalized_number)?.id, target.id)

  const input = await component('ContactSuggestInput')
  for (const [modelValue, spellsNames] of [['942649', true], ['zhangwei', false], ['12345678', false]]) {
    const view = mountComponent(input, { props: { modelValue, spellsNames }, plugins: [i18n] })
    try {
      const [field] = findNodes(view.container, node => node.tag === 'input')
      field.props.onFocus({})
      await nextTick()
      const [option] = findNodes(view.container, node => node.props.role === 'option')
      assert.ok(option, `missing suggestion for ${modelValue}`)
      assert.ok(findNodes(option, node => node.text === target.display_name).length)
    } finally {
      view.unmount()
    }
  }

  const actions = await loadActions()
  const view = mountComponent(actions, {
    props: { number: target.phones[0].normalized_number },
    plugins: [i18n, await contactRouter()]
  })
  t.after(view.unmount)
  const links = () => findNodes(view.container, node => node.tag === 'a')
  const create = () => action(view, 'contacts.new')
  assert.equal(links()[0]?.props.href, '/contacts/contact-51')
  assert.equal(create().length, 0)

  gateway.listContactIndex = async () => { throw new Error('index offline') }
  const failed = workspace.refreshContactIndex()
  await nextTick()
  assert.equal(create().length, 0, 'loading an index must not enable creation')
  await failed
  await nextTick()
  assert.ok(findNodes(view.container, node => node.props.role === 'alert').length)
  assert.equal(create().length, 0, 'a failed index must not enable creation')
})

test('the add-to-existing picker finds a later contact and edits its full record by ID', async t => {
  workspace.resetWorkspaceState()
  const original = { ...gateway }
  t.after(() => { Object.assign(gateway, original); workspace.resetWorkspaceState() })
  t.after(resetFeedback)
  const number = '+819011111111'
  const fullContact = {
    ...target,
    favorite: true,
    notes: 'Keep these notes',
    revision: 7,
    phones: [{ ...target.phones[0], id: 'existing-phone', label: 'mobile', primary: true }]
  }
  gateway.listContactIndex = async () => [...firstPage, target]
  const requestedIDs = []
  gateway.getContact = async id => { requestedIDs.push(id); return fullContact }
  const updates = []
  gateway.updateContact = async (id, input) => {
    updates.push({ id, input })
    return { ...fullContact, revision: 8 }
  }
  await workspace.loadContactIndex()
  const view = mountComponent(await loadActions(), {
    props: { number }, plugins: [i18n, await contactRouter()]
  })
  t.after(view.unmount)
  action(view, 'contacts.addExisting')[0].props.onClick()
  await nextTick()
  const options = findNodes(view.container, node => node.props.role === 'option')
  assert.equal(options.length, 51)
  const candidate = options.find(option => findNodes(option, node => node.text === target.display_name).length)
  assert.ok(candidate)
  candidate.props.onClick()
  await new Promise(resolve => setImmediate(resolve))
  assert.deepEqual(requestedIDs, [target.id])
  const [form] = findNodes(view.container, node => node.tag === 'form')
  form.props.onSubmit({ preventDefault() {} })
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(updates[0]?.id, target.id)
  assert.equal(updates[0]?.input.revision, 7)
  assert.equal(updates[0]?.input.notes, fullContact.notes)
  assert.deepEqual(Array.from(updates[0].input.phones, phone => phone.number), ['090-1234-5678', number])
})

test('visible avatars and preferred lines use cached contact details fetched by ID', async t => {
  workspace.resetWorkspaceState()
  const original = { ...gateway }
  t.after(() => { Object.assign(gateway, original); workspace.resetWorkspaceState() })
  const avatar = 'data:image/png;base64,iVBORw0KGgo='
  const phone = target.phones[0].normalized_number
  const requests = []
  gateway.getContact = async id => {
    requests.push(id)
    return { ...target, avatar, preferred_line_id: 'line-preferred' }
  }
  gateway.listContactIndex = async () => [target]
  await workspace.loadContactIndex()
  workspace.bootstrapResource.data = {
    lines: ['line-default', 'line-preferred'].map(id => ({ id, capabilities: { dial: true } })),
    line_settings: { default_line_id: 'line-default' }
  }
  let markVisible
  const BaseAvatar = await component('BaseAvatar', { globals: {
    IntersectionObserver: class {
      constructor(callback) { markVisible = () => callback([{ isIntersecting: true }]) }
      observe() {}
      disconnect() {}
    }
  } })
  const view = mountComponent(BaseAvatar, { props: { contactId: target.id, name: target.display_name } })
  t.after(view.unmount)
  await nextTick()
  assert.deepEqual(requests, [])
  markVisible()
  await new Promise(resolve => setImmediate(resolve))
  assert.deepEqual(requests, [target.id])
  assert.equal(findNodes(view.container, node => node.tag === 'img')[0]?.props.src, avatar)
  assert.equal(workspace.resolveLine('dial', { number: phone })?.id, 'line-preferred')
  await workspace.loadContactDetails(target.id)
  assert.deepEqual(requests, [target.id])
})

test('contact mutations refresh the index even if an older read is in flight', async t => {
  workspace.resetWorkspaceState()
  const original = { ...gateway }
  t.after(() => { Object.assign(gateway, original); workspace.resetWorkspaceState() })
  let finishOldRead
  let contacts = []
  let reads = 0
  gateway.listContactIndex = () => ++reads === 1
    ? new Promise(resolve => { finishOldRead = resolve })
    : Promise.resolve(contacts)
  gateway.createContact = async () => {
    contacts = [target]
    return { ...target, revision: 1 }
  }
  gateway.deleteContacts = async () => { contacts = [] }
  const oldRead = workspace.loadContactIndex()
  await Promise.resolve()
  const saved = await workspace.saveContact({ display_name: target.display_name })
  finishOldRead([])
  await oldRead
  await workspace.loadContactIndex()
  assert.equal(reads, 2)
  assert.equal(workspace.contactForNumber(target.phones[0].normalized_number)?.id, target.id)
  await workspace.deleteContacts([saved])
  await workspace.loadContactIndex()
  assert.equal(workspace.contactForNumber(target.phones[0].normalized_number), undefined)
})

test('durable events and batched imports refresh the same index', async t => {
  workspace.resetWorkspaceState()
  const original = { ...gateway }
  const scope = effectScope()
  t.after(() => {
    scope.stop()
    shutdownRuntimeEvents()
    Object.assign(gateway, original)
    workspace.resetWorkspaceState()
  })
  let contacts = [target]
  let reads = 0
  gateway.listContactIndex = async () => { reads += 1; return contacts }
  gateway.updateContact = async (id, input) => {
    const updated = { ...target, ...input, id }
    contacts = [updated]
    return updated
  }
  acceptRuntimeState({ epoch: 'fixture', revision: 1, data_revision: 1 })
  const { request } = scope.run(() => useDurablePageRefresh(workspace.refreshContactIdentity))
  await workspace.loadContactIndex()
  contacts = [{ ...target, display_name: 'Remote edit' }]
  acceptRuntimeState({ epoch: 'fixture', revision: 2, data_revision: 2 })
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(workspace.contactForNumber(target.phones[0].normalized_number)?.display_name, 'Remote edit')
  assert.equal(reads, 2)

  await workspace.deferContactIndexRefresh(async () => {
    await workspace.saveContact({ display_name: 'Updated once' }, target.id)
    await request()
    await workspace.saveContact({ display_name: 'Updated twice' }, target.id)
    assert.equal(reads, 2)
  })
  await workspace.loadContactIndex()
  assert.equal(reads, 3)
  assert.equal(workspace.contactForNumber(target.phones[0].normalized_number)?.display_name, 'Updated twice')
})
