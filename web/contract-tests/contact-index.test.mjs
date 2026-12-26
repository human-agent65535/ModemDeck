import assert from 'node:assert/strict'
import test from 'node:test'
import { effectScope, h, nextTick } from 'vue'
import { createMemoryHistory, createRouter } from 'vue-router'
import TinyPinyin from 'tiny-pinyin'
import { gateway } from '../src/api/client.ts'
import { parseContactIndex } from '../src/api/contract.ts'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { ApiError } from '../src/api/types.ts'
import { useContactDetails } from '../src/composables/useContactDetails.ts'
import { useContactIndexRefresh } from '../src/composables/useContactIndexRefresh.ts'
import { useDurablePageRefresh } from '../src/composables/useDurablePageRefresh.ts'
import { i18n } from '../src/i18n/index.ts'
import { messageComposeRoute } from '../src/router/messageRoute.ts'
import { callState, shutdownCallRuntime } from '../src/state/call.ts'
import { resetFeedback } from '../src/state/feedback.ts'
import { resetMessageDrafts } from '../src/state/messageDrafts.ts'
import { acceptRuntimeState, initializeRuntimeEvents, shutdownRuntimeEvents } from '../src/state/runtimeEvents.ts'
import { openDialer, openDialerAndCall, resetUIState } from '../src/state/ui.ts'
import * as workspace from '../src/state/workspace.ts'
import { contactNumberIdentity } from '../src/utils/communicationAddress.ts'
import { dialSuggestions } from '../src/utils/dialSearch.ts'
import { findNodes, hasClass, loadComponent, mountComponent, textOf } from './helpers/component-harness.mjs'

const target = {
  id: 'contact-51',
  display_name: '张伟',
  revision: 1,
  preferred_line_id: '',
  phones: [{ number: '090-1234-5678', normalized_number: '+819012345678' }]
}
const firstPage = Array.from({ length: 50 }, (_, index) => ({
  id: `contact-${index + 1}`, display_name: `Person ${index + 1}`, revision: 1, preferred_line_id: '', phones: []
}))
const component = (name, options) => loadComponent(
  new URL(`../src/components/${name}.vue`, import.meta.url), options
)
const loadActions = async () => component('ContactNumberActions', { components: {
  './SearchField.vue': await component('SearchField'),
  './ContactEditor.vue': {
    props: ['open', 'initialPhone', 'initialPhoneRegion'],
    emits: ['save', 'close'],
    inheritAttrs: false,
    setup: (props, { emit }) => () => props.open ? h('button', {
      'data-create-submit': true,
      onClick: () => emit('save', {
        display_name: 'New contact',
        phones: [{ number: props.initialPhone, region: props.initialPhoneRegion, label: 'mobile', primary: true }]
      })
    }) : null
  },
  './OverlayDialog.vue': {
    props: ['open'],
    inheritAttrs: false,
    setup: (props, { slots }) => () => props.open ? slots.default?.() : null
  }
} })
const action = (view, key) => findNodes(view.container, node => node.props['aria-label'] === i18n.global.t(key))
const flush = async () => { await new Promise(resolve => setImmediate(resolve)); await nextTick() }
const renderSlot = name => ({
  inheritAttrs: false, setup: (_props, { slots }) => () => h('div', slots[name]?.())
})
const visibleNodes = (view, predicate) => findNodes(view.container, predicate)
const options = view => visibleNodes(view, node => node.props.role === 'option')
const browser = {
  window: {
    addEventListener() {}, removeEventListener() {},
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} })
  },
  document: {
    visibilityState: 'visible', hasFocus: () => true, querySelectorAll: () => [],
    addEventListener() {}, removeEventListener() {}
  },
  HTMLInputElement: class {}
}

test.afterEach(shutdownRuntimeEvents)

async function contactRouter(initialPath = '/contacts') {
  const router = createRouter({ history: createMemoryHistory(), routes: [
    { name: 'contacts', path: '/contacts/:contactId?', component: {} }
  ] })
  await router.push(initialPath)
  return router
}

function substituteGateway(t, overrides) {
  workspace.resetWorkspaceState()
  const original = { ...gateway }
  Object.assign(gateway, overrides)
  t.after(() => { Object.assign(gateway, original); workspace.resetWorkspaceState() })
}

test('the index parses both number forms and requires the compact fields', () => {
  const entry = { ...target, phones: [
    { original_number: '090-1234-5678', canonical_e164: '+819012345678' }
  ] }
  assert.deepEqual(parseContactIndex({ contacts: [entry] }), [target])
  assert.throws(() => parseContactIndex({ contacts: [{ ...entry, phones: undefined }] }), /phones/)
  assert.throws(() => parseContactIndex({ contacts: [{ ...entry, revision: undefined }] }), /revision/)
  assert.throws(() => parseContactIndex({ contacts: [{ ...entry, revision: 0 }] }), /revision/)
  assert.throws(() => parseContactIndex({ contacts: [{ ...entry, preferred_line_id: undefined }] }), /preferred_line_id/)
  assert.throws(() => parseContactIndex({ contacts: [
    { ...entry, phones: [{ original_number: '090-1234-5678' }] }
  ] }), /canonical_e164/)
})

test('the fixture index carries contact revision and preferred line after an edit', async () => {
  const fixture = createFixtureGateway()
  const created = await fixture.createContact({
    display_name: 'Fixture revision', favorite: false,
    phones: [{ label: 'mobile', number: '+819011112222', primary: true }]
  })
  try {
    const getEntry = async () => (await fixture.listContactIndex()).find(entry => entry.id === created.id)
    const initial = await getEntry()
    assert.equal(initial.revision, 1)
    assert.equal(initial.preferred_line_id, '')
    await fixture.updateContact(created.id, {
      display_name: created.display_name,
      revision: 1,
      favorite: false,
      preferred_line_id: 'line-fixture-main',
      phones: created.phones
    })
    const edited = await getEntry()
    assert.equal(edited.revision, 2)
    assert.equal(edited.preferred_line_id, 'line-fixture-main')
    assert.deepEqual(edited.phones, initial.phones)
  } finally {
    await fixture.deleteContact(created.id)
  }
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
  for (const [modelValue, spellsNames] of [
    ['942649', true], ['zhangwei', false], ['12345678', false],
    // The contact was saved with the national form of this number.
    ['+819012345678', true], ['+81 90 1234 5678', false]
  ]) {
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

})

test('global search finds and opens a contact beyond the first page, by name or either number form', async t => {
  const empty = { items: [], meta: { limit: 50, has_more: false, next_cursor: '' } }
  substituteGateway(t, {
    listContacts: async () => ({ items: firstPage, meta: { limit: 50, has_more: true, next_cursor: 'next' } }),
    listContactIndex: async () => [...firstPage, target],
    listThreads: async () => empty,
    listCalls: async () => empty
  })
  const router = await contactRouter()
  const view = mountComponent(await component('GlobalSearch', {
    globals: browser,
    components: { './SearchField.vue': await component('SearchField') }
  }), { plugins: [i18n, router] })
  t.after(view.unmount)
  const [field] = visibleNodes(view, node => node.tag === 'input')
  const results = () => visibleNodes(view, node => hasClass(node, 'global-search__result'))
  for (const value of [target.display_name, '90-1234', '+81 90 1234 5678']) {
    field.props.onInput({ target: { value } })
    await flush()
    assert.equal(results().length, 1, value)
    assert.deepEqual(
      visibleNodes({ container: results()[0] }, node => node.text).map(node => node.text),
      [target.display_name, target.phones[0].number]
    )
  }
  await results()[0].props.onClick()
  await flush()
  assert.equal(router.currentRoute.value.params.contactId, target.id)
})

test('unknown number actions and suggestions recover by HTTP retry with no runtime stream', async t => {
  let failInitial
  substituteGateway(t, { listContactIndex: () => new Promise((_, reject) => { failInitial = reject }) })
  const view = mountComponent(await loadActions(), {
    props: { number: '+819011111111' },
    plugins: [i18n, await contactRouter()]
  })
  t.after(view.unmount)
  const selections = []
  const suggest = mountComponent(await component('ContactSuggestInput'), {
    props: { modelValue: 'zhangwei', onSelect: suggestion => selections.push(suggestion) },
    plugins: [i18n]
  })
  t.after(suggest.unmount)
  visibleNodes(suggest, node => node.tag === 'input')[0].props.onFocus({})
  const create = () => action(view, 'contacts.new')
  const add = () => action(view, 'contacts.addExisting')
  await flush()
  assert.equal(create().length, 0, 'initial load does not enable creation')
  assert.equal(add().length, 0, 'initial load does not enable attaching')
  assert.equal(options(suggest).length, 0)
  failInitial(new Error('index offline'))
  await flush()
  assert.ok(findNodes(view.container, node => node.props.role === 'alert').length)
  assert.ok(findNodes(suggest.container, node => node.props.role === 'alert').length)
  assert.equal(create().length, 0, 'a failed index must not enable creation')
  assert.equal(add().length, 0)
  assert.equal(options(suggest).length, 0)
  gateway.listContactIndex = async () => [target]
  const retry = page => visibleNodes(page, node => node.tag === 'button' && node.text === i18n.global.t('common.retry'))[0]
  assert.ok(retry(view))
  retry(suggest).props.onClick()
  await flush()
  assert.equal(create().length, 1)
  assert.equal(add().length, 1)
  options(suggest)[0].props.onMousedown({ preventDefault() {} })
  assert.equal(selections[0]?.contact.id, target.id)
})

test('shared canonical numbers and saved national forms do not offer duplicate actions', async t => {
  const { number, normalized_number } = target.phones[0]
  substituteGateway(t, {
    listContactIndex: async () => [target, {
      ...target, id: 'shared', phones: [{ number: normalized_number, normalized_number }]
    }]
  })
  await workspace.loadContactIndex()
  const actions = await loadActions()
  const router = await contactRouter()
  for (const input of [normalized_number, number, number.replaceAll('-', '')]) {
    assert.equal(workspace.contactForNumber(input), undefined)
    const view = mountComponent(actions, { props: { number: input }, plugins: [i18n, router] })
    try {
      assert.equal(action(view, 'contacts.new').length, 0, input)
      assert.equal(action(view, 'contacts.addExisting').length, 0, input)
      assert.equal(action(view, 'contacts.view').length, 0, input)
    } finally {
      view.unmount()
    }
  }
})

test('national contact actions use the record line or default country and discard an old record owner', async t => {
  const canonical = target.phones[0].normalized_number
  const national = '090-1234-5678'
  const entry = { ...target, phones: [{ number: canonical, normalized_number: canonical }] }
  let index = [entry]
  substituteGateway(t, { listContactIndex: async () => index })
  workspace.bootstrapResource.data = {
    lines: [{ id: 'jp', home_country_iso: 'JP' }, { id: 'us', home_country_iso: 'US' }],
    line_catalog: [{ id: 'jp-detached', home_country_iso: 'JP' }],
    line_settings: { default_line_id: 'jp' }
  }
  await workspace.loadContactIndex()
  const actions = await loadActions()
  const plugins = [i18n, await contactRouter()]
  const view = mountComponent(actions, { props: { number: national, contactId: entry.id }, plugins })
  const us = mountComponent(actions, { props: { number: national, lineId: 'us' }, plugins })
  t.after(() => { view.unmount(); us.unmount() })
  assert.equal(action(view, 'contacts.view')[0]?.props.href, '/contacts/contact-51')
  assert.equal(action(view, 'contacts.new').length, 0)
  assert.equal(action(us, 'contacts.new').length, 1)
  assert.equal(workspace.contactIDForRecord(national, 'jp-detached'), entry.id)
  assert.equal(contactNumberIdentity('010 81 90 1234 5678', 'JP'), canonical)
  assert.equal(contactNumberIdentity('00 81 90 1234 5678', 'JP'), '')
  assert.equal(contactNumberIdentity('81 90 1234 5678', 'JP'), '')

  index = [entry, { ...entry, id: 'shared' }]
  await workspace.refreshContactIndex()
  await nextTick()
  assert.equal(action(view, 'contacts.view').length, 0, 'shared number has no unique owner')
  assert.equal(action(view, 'contacts.new').length, 0, 'shared number is already saved')

  index = []
  await workspace.refreshContactIndex()
  await nextTick()
  assert.equal(action(view, 'contacts.view').length, 0, 'removed owner cannot survive in the call record')
  assert.equal(action(view, 'contacts.new').length, 1)
  assert.equal(action(view, 'contacts.addExisting').length, 1)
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
  const crowdedIndex = [
    ...Array.from({ length: 999 }, (_, index) => ({
      id: `listed-${index}`, display_name: `Contact ${index}`, revision: 1, preferred_line_id: '', phones: []
    })),
    { ...target, revision: fullContact.revision }
  ]
  gateway.listContactIndex = async () => crowdedIndex
  const requestedIDs = []
  gateway.getContact = async id => {
    requestedIDs.push(id)
    if (requestedIDs.length === 1) throw new ApiError('Detail offline', 503)
    return fullContact
  }
  const updates = []
  gateway.updateContact = async (id, input) => {
    updates.push({ id, input })
    const saved = { ...fullContact, revision: 8 }
    crowdedIndex[crowdedIndex.length - 1] = saved
    gateway.getContact = async () => saved
    return saved
  }
  await workspace.loadContactIndex()
  const view = mountComponent(await loadActions(), {
    props: { number }, plugins: [i18n, await contactRouter()]
  })
  t.after(view.unmount)
  action(view, 'contacts.addExisting')[0].props.onClick()
  await nextTick()
  const first = options(view)[0]
  assert.equal(options(view).length, 50, 'the first page renders only 50 of 1000 candidates')
  const pageButton = key => visibleNodes(view, node => node.tag === 'button' && node.text === i18n.global.t(key))[0]
  pageButton('contacts.nextResults').props.onClick()
  await nextTick()
  assert.equal(options(view).length, 50)
  assert.notEqual(options(view)[0], first)
  pageButton('contacts.previousResults').props.onClick()
  await nextTick()
  assert.equal(visibleNodes(view, node => node.props.role === 'status')[0].text, '1 / 20')
  const [search] = visibleNodes(view, node => node.tag === 'input' && node.props.type === 'search')
  search.props.onInput({ target: { value: '张伟' } })
  await nextTick()
  const [candidate] = options(view)
  assert.ok(candidate)
  assert.ok(findNodes(candidate, node => node.text === target.display_name).length)
  candidate.props.onClick()
  await flush()
  assert.deepEqual(requestedIDs, [target.id])
  const submit = () => visibleNodes(view, node => node.props.type === 'submit')[0]
  assert.equal(submit().props.disabled, true)
  assert.ok(visibleNodes(view, node => node.props.role === 'alert').length)
  pageButton('common.retry').props.onClick()
  await flush()
  assert.deepEqual(requestedIDs, [target.id, target.id])
  assert.equal(submit().props.disabled, false)
  const [form] = findNodes(view.container, node => node.tag === 'form')
  form.props.onSubmit({ preventDefault() {} })
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(updates[0]?.id, target.id)
  assert.equal(updates[0]?.input.revision, 7)
  assert.equal(updates[0]?.input.notes, fullContact.notes)
  assert.deepEqual(Array.from(updates[0].input.phones, phone => phone.number), ['090-1234-5678', number])
})

test('visible avatars fetch details by ID while preferred lines come from the index', async t => {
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
  gateway.listContactIndex = async () => [{ ...target, preferred_line_id: 'line-preferred' }]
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
  for (const number of ['', '+819099998888']) {
    const unknown = mountComponent(BaseAvatar, {
      props: { contactId: workspace.contactForNumber(number)?.id, name: number }
    })
    await nextTick()
    assert.equal(visibleNodes(unknown, node => node.tag === 'img').length, 0)
    unknown.unmount()
  }
  assert.deepEqual(requests, [])
  const view = mountComponent(BaseAvatar, { props: { contactId: target.id, name: target.display_name } })
  t.after(view.unmount)
  await nextTick()
  assert.deepEqual(requests, [])
  markVisible()
  await new Promise(resolve => setImmediate(resolve))
  assert.deepEqual(requests, [target.id])
  assert.equal(findNodes(view.container, node => node.tag === 'img')[0]?.props.src, avatar)
  assert.equal(workspace.resolveCommunicationTarget('dial', { number: phone }).line?.id, 'line-preferred')
  await workspace.loadContactDetails(target.id)
  assert.deepEqual(requests, [target.id])
})

test('avatars that left the screen are let go in time, and one that stays is kept', async t => {
  const ids = Array.from({ length: 400 }, (_, index) => `seen-${index}`)
  const requests = []
  substituteGateway(t, {
    listContactIndex: async () => ids.map(id => ({ ...target, id, phones: [] })),
    getContact: async id => {
      requests.push(id)
      return { ...target, id, phones: [], avatar: `data:image/png,${id}` }
    }
  })
  await workspace.loadContactIndex()
  const show = id => {
    const scope = effectScope()
    const details = scope.run(() => useContactDetails(() => id))
    return { avatar: () => details.value?.data?.avatar, hide: () => scope.stop() }
  }
  const held = () => ids.filter(id => workspace.contactDetailResource(id)?.data?.avatar).length
  const scrollPast = async passing => {
    for (const id of passing) {
      const row = show(id)
      await flush()
      row.hide()
    }
  }

  const header = show(ids[0])
  t.after(header.hide)
  await scrollPast(ids.slice(1, 200))
  const heldBefore = held()
  await scrollPast(ids.slice(200))
  assert.equal(held(), heldBefore, 'seeing twice as many contacts takes no more memory')
  assert.equal(header.avatar(), 'data:image/png,seen-0')

  const justSeen = show(ids.at(-1))
  t.after(justSeen.hide)
  assert.equal(justSeen.avatar(), 'data:image/png,seen-399')
  assert.equal(requests.length, ids.length, 'no contact on screen or just seen is read again')

  const longAgo = show(ids[1])
  t.after(longAgo.hide)
  await flush()
  assert.equal(longAgo.avatar(), 'data:image/png,seen-1')
})

test('the first runtime watermark revalidates an index read before SSE connects', async t => {
  shutdownRuntimeEvents()
  let current = []
  let reads = 0
  substituteGateway(t, { listContactIndex: async () => { reads += 1; return current } })
  const scope = effectScope()
  t.after(() => { scope.stop(); shutdownRuntimeEvents() })
  scope.run(() => useContactIndexRefresh())
  await workspace.loadContactIndex()
  assert.equal(reads, 1)
  assert.equal(workspace.contactIndexResource.status, 'ready')
  current = [target]
  acceptRuntimeState({ epoch: 'first-frame', revision: 1, data_revision: 1 })
  await flush()
  assert.equal(reads, 2)
  assert.equal(workspace.contactForNumber(target.phones[0].normalized_number)?.id, target.id)
})

test('suggestions and opened forms stay usable while the index catches up with durable writes', async t => {
  const unusedNumber = '+819011112222'
  const other = {
    ...target, id: 'other-contact', display_name: 'Other',
    phones: [{ number: unusedNumber, normalized_number: unusedNumber }]
  }
  const responses = []
  const writes = []
  substituteGateway(t, {
    listContactIndex: async () => [target],
    getContact: async () => target,
    createContact: async input => { writes.push(input.phones[0].number); return other },
    updateContact: async (_id, input) => { writes.push(input.phones.at(-1).number); return target }
  })
  const scope = effectScope()
  t.after(() => scope.stop())
  acceptRuntimeState({ epoch: 'busy', revision: 1, data_revision: 1 })
  await workspace.loadContactIndex()
  scope.run(() => useDurablePageRefresh(workspace.refreshContactIndex))

  const selections = []
  const suggest = mountComponent(await component('ContactSuggestInput'), {
    props: { modelValue: 'zhangwei', onSelect: suggestion => selections.push(suggestion) },
    plugins: [i18n]
  })
  const actions = await loadActions()
  const optionsForActions = { props: { number: unusedNumber }, plugins: [i18n, await contactRouter()] }
  const create = mountComponent(actions, optionsForActions)
  const attach = mountComponent(actions, optionsForActions)
  t.after(() => { suggest.unmount(); create.unmount(); attach.unmount() })
  const [input] = visibleNodes(suggest, node => node.tag === 'input')
  input.props.onFocus({})
  action(create, 'contacts.new')[0].props.onClick()
  action(attach, 'contacts.addExisting')[0].props.onClick()
  await nextTick()
  options(attach)[0].props.onClick()
  await flush()

  gateway.listContactIndex = () => new Promise(resolve => responses.push(resolve))
  acceptRuntimeState({ epoch: 'busy', revision: 2, data_revision: 2 })
  await flush()
  assert.equal(responses.length, 1)
  for (let revision = 3; revision < 10; revision += 1) {
    acceptRuntimeState({ epoch: 'busy', revision, data_revision: revision })
    await nextTick()
  }
  options(suggest)[0].props.onMousedown({ preventDefault() {} })
  assert.equal(selections[0]?.contact.id, target.id)
  assert.equal(action(create, 'contacts.new').length, 1)

  responses[0]([target, other])
  await flush()
  assert.equal(responses.length, 2, 'there is one follow-up after the burst')
  assert.equal(action(create, 'contacts.new').length, 0, 'the first response was accepted during the burst')
  assert.equal(action(attach, 'contacts.addExisting').length, 0)
  const [createSubmit] = visibleNodes(create, node => node.props['data-create-submit'])
  assert.ok(createSubmit, 'discovering a shared number does not close a draft')
  createSubmit.props.onClick()
  const [addSubmit] = visibleNodes(attach, node => node.props.type === 'submit')
  assert.equal(addSubmit.props.disabled, false)
  visibleNodes(attach, node => node.tag === 'form')[0].props.onSubmit({ preventDefault() {} })
  assert.deepEqual(writes, [unusedNumber, unusedNumber], 'the forms keep the existing shared-number policy')

  gateway.listContactIndex = async () => [target, other]
  responses[1]([target, other])
  await flush()
})

test('the first index clears a cached old detail and a removed contact', async t => {
  const newer = { ...target, revision: 2, avatar: 'new' }
  const removed = firstPage[0]
  const reads = []
  substituteGateway(t, {
    listContactIndex: async () => [newer],
    getContact: async id => {
      reads.push(id)
      if (id === target.id) return reads.filter(read => read === id).length === 1 ? target : newer
      if (reads.filter(read => read === id).length === 1) return removed
      throw new Error('contact removed')
    }
  })
  const scope = effectScope()
  t.after(() => scope.stop())
  scope.run(() => {
    useContactDetails(() => target.id)
    useContactDetails(() => removed.id)
  })
  await flush()
  assert.equal(workspace.contactDetailResource(target.id)?.data?.revision, 1)
  assert.equal(workspace.contactDetailResource(removed.id)?.data?.id, removed.id)
  await workspace.loadContactIndex()
  await flush()
  assert.equal(workspace.contactDetailResource(target.id)?.data?.avatar, 'new')
  assert.equal(workspace.contactDetailResource(removed.id)?.data, null)
  assert.equal(workspace.contactDetailResource(removed.id)?.status, 'error')
  assert.deepEqual(reads, [target.id, removed.id, target.id, removed.id])
})

test('late GET and PUT details are re-read against the accepted revision and preferred line', async t => {
  const rebound = { ...target, preferred_line_id: 'stable' }
  const newest = { ...rebound, revision: 3, avatar: 'newest' }
  const latePut = { ...rebound, revision: 2, avatar: 'late' }
  let index = [rebound]
  let publishedDetail = rebound
  let finishGet
  let finishPut
  let reads = 0
  substituteGateway(t, {
    listContactIndex: async () => index,
    getContact: () => ++reads === 1
      ? new Promise(resolve => { finishGet = resolve })
      : Promise.resolve(publishedDetail),
    updateContact: () => new Promise(resolve => { finishPut = resolve })
  })
  const pending = workspace.loadContactDetails(target.id)
  await workspace.loadContactIndex()
  finishGet(target)
  assert.equal((await pending)?.preferred_line_id, 'stable')
  assert.equal(reads, 2)

  const saving = workspace.saveContact({ display_name: target.display_name }, target.id)
  index = [newest]
  publishedDetail = newest
  await workspace.refreshContactIndex()
  finishPut(latePut)
  await saving
  assert.notEqual(workspace.contactDetailResource(target.id)?.data?.avatar, 'late')
  await flush()
  assert.equal(workspace.contactDetailResource(target.id)?.data?.avatar, 'newest')
  assert.equal(workspace.contactsResource.data.find(contact => contact.id === target.id)?.revision, 3)
  assert.equal(reads, 3)
})

test('pinyin keys survive repeated searches of a large index and are rebuilt for changed entries', async t => {
  const parse = t.mock.method(TinyPinyin, 'parse')
  let index = Array.from({ length: 6000 }, (_, i) => ({
    ...target, id: `large-${i}`, display_name: `张三${i}`
  }))
  substituteGateway(t, { listContactIndex: async () => structuredClone(index) })
  await workspace.loadContactIndex()
  const search = text => dialSuggestions(workspace.searchableContactIndex.value, text, {
    spellsNames: true, minimumNumberDigits: 3, limit: 5
  })
  assert.deepEqual(search('nonesuch'), [])
  assert.equal(parse.mock.callCount(), index.length)
  assert.deepEqual(search('nonexistent'), [])
  await workspace.refreshContactIndex()
  assert.deepEqual(search('nonesuch'), [])
  assert.equal(parse.mock.callCount(), index.length)
  index = index.map((contact, i) => i === index.length - 1
    ? { ...contact, display_name: '李明', revision: 2 }
    : contact)
  await workspace.refreshContactIndex()
  assert.equal(search('liming')[0]?.contact.id, index.at(-1).id)
  assert.equal(parse.mock.callCount(), index.length + 1)
})

test('unrelated durable writes preserve ready suggestions and in-flight or cached details', async t => {
  let finishIndex
  let finishDetail
  let finishOtherDetail
  const detailRequests = []
  const other = firstPage[0]
  substituteGateway(t, {
    listContactIndex: async () => [other, target],
    getContact: id => new Promise(resolve => {
      detailRequests.push(id)
      if (id === target.id) finishDetail = resolve
      else finishOtherDetail = resolve
    })
  })
  const scope = effectScope()
  t.after(() => { scope.stop(); shutdownRuntimeEvents() })
  acceptRuntimeState({ epoch: 'unchanged', revision: 1, data_revision: 1 })
  scope.run(() => {
    useDurablePageRefresh(workspace.refreshContactIndex)
    useContactDetails(() => target.id)
    useContactDetails(() => other.id)
  })
  await workspace.loadContactIndex()
  finishOtherDetail(other)
  await flush()
  const cached = workspace.contactDetailResource(other.id)
  const pending = workspace.loadContactDetails(target.id)
  const view = mountComponent(await component('ContactSuggestInput'), {
    props: { modelValue: 'zhangwei' }, plugins: [i18n]
  })
  t.after(view.unmount)
  visibleNodes(view, node => node.tag === 'input')[0].props.onFocus({})
  await nextTick()
  assert.equal(options(view).length, 1)

  gateway.listContactIndex = () => new Promise(resolve => { finishIndex = resolve })
  acceptRuntimeState({ epoch: 'unchanged', revision: 2, data_revision: 2 })
  await flush()
  assert.equal(workspace.contactIndexResource.status, 'ready')
  assert.equal(options(view).length, 1)
  assert.equal(workspace.contactDetailResource(other.id), cached)
  assert.equal(workspace.loadContactDetails(target.id), pending)
  finishIndex(structuredClone([other, target]))
  finishDetail(target)
  await flush()
  assert.deepEqual(detailRequests.sort(), [other.id, target.id].sort())
  assert.equal(workspace.contactDetailResource(other.id), cached)
  assert.equal(options(view).length, 1)

  const replacement = { ...target, revision: 2, phones: [{ number: '090-1111-2222', normalized_number: '+819011112222' }] }
  gateway.listContactIndex = async () => [other, replacement]
  acceptRuntimeState({ epoch: 'unchanged', revision: 3, data_revision: 3 })
  await flush()
  assert.equal(workspace.contactDetailResource(other.id), cached, 'a different contact changed')
  assert.equal(detailRequests.filter(id => id === target.id).length, 2, 'only the changed detail is requested')
  const [updated] = options(view)
  assert.ok(visibleNodes({ container: updated }, node => node.text?.includes('090-1111-2222')).length)
  finishDetail(replacement)
  await flush()
})

test('a changed line ID refreshes the index and affected details without a durable write', async t => {
  const other = firstPage[0]
  const defaults = { id: 'line-default', capabilities: { dial: true }, line_label: 'Default' }
  const provisional = { ...defaults, id: 'line-provisional', line_label: 'Provisional' }
  const stable = { ...defaults, id: 'line-stable', line_label: 'Stable' }
  let indexContact = { ...target, preferred_line_id: provisional.id }
  let detailContact = { ...indexContact, avatar: 'data:image/png;base64,AA==' }
  const detailRequests = []
  let indexReads = 0
  substituteGateway(t, {
    listContactIndex: async () => { indexReads += 1; return [other, indexContact] },
    getContact: async id => {
      detailRequests.push(id)
      return id === indexContact.id ? detailContact : other
    }
  })
  workspace.bootstrapResource.data = {
    lines: [defaults, provisional], line_catalog: [defaults, provisional],
    line_settings: { default_line_id: defaults.id }
  }
  const scope = effectScope()
  t.after(() => scope.stop())
  const frame = (revision, data_revision, lines) => acceptRuntimeState({
    epoch: 'contact-detail', revision, data_revision,
    communication: { capabilities: {}, lines, line_catalog: lines }
  })
  frame(1, 1, [defaults, provisional])
  scope.run(() => {
    useContactIndexRefresh()
    useContactDetails(() => target.id)
    useContactDetails(() => other.id)
  })
  await workspace.loadContactIndex()
  await flush()
  const cached = workspace.contactDetailResource(other.id)
  assert.equal(workspace.contactDetailResource(target.id)?.data?.avatar, detailContact.avatar)

  indexContact = { ...indexContact, revision: 2 }
  detailContact = { ...indexContact, avatar: 'data:image/png;base64,AQ==' }
  frame(2, 2, [defaults, provisional])
  await flush()
  assert.equal(workspace.contactDetailResource(target.id)?.data?.avatar, detailContact.avatar)
  assert.equal(workspace.contactDetailResource(other.id), cached)

  for (let revision = 3; revision <= 6; revision += 1) {
    frame(revision, 2, [{ ...provisional, signal_percent: revision }, defaults])
    await flush()
  }
  assert.equal(indexReads, 2, 'telemetry and line ordering do not re-read the index')
  indexContact = { ...indexContact, preferred_line_id: stable.id }
  detailContact = { ...detailContact, preferred_line_id: stable.id }
  frame(7, 2, [defaults, stable])
  await flush()
  assert.equal(indexReads, 3)
  assert.equal(workspace.contactDetailResource(target.id)?.data?.preferred_line_id, stable.id)
  assert.equal(workspace.contactDetailResource(target.id)?.data?.revision, 2)
  assert.equal(workspace.contactDetailResource(other.id), cached)
  assert.deepEqual(detailRequests, [target.id, other.id, target.id, target.id])
  assert.equal(workspace.resolveCommunicationTarget('dial', {
    number: target.phones[0].normalized_number
  }).line?.id, stable.id)
})

test('failed background reads preserve suggestions and retry on same-watermark reconnect and foreground', async t => {
  let stream
  let onVisibilityChange
  let reads = 0
  let offline = false
  let contact = target
  const documentTarget = {
    visibilityState: 'visible',
    addEventListener: (_type, listener) => { onVisibilityChange = listener },
    removeEventListener() {}
  }
  substituteGateway(t, {
    subscribeRuntimeEvents: handlers => { stream = handlers; return () => {} },
    listContactIndex: async () => {
      reads += 1
      if (offline) throw new Error('index offline')
      return [contact]
    }
  })
  const scope = effectScope()
  t.after(() => scope.stop())
  scope.run(() => useContactIndexRefresh(documentTarget))
  initializeRuntimeEvents()
  stream.onOpen()
  stream.onState({ epoch: 'connect', revision: 1, data_revision: 1 })
  await flush()
  const view = mountComponent(await component('ContactSuggestInput'), {
    props: { modelValue: 'zhangwei' }, plugins: [i18n]
  })
  const actions = mountComponent(await loadActions(), {
    props: { number: '+819011112222' },
    plugins: [i18n, await contactRouter()]
  })
  t.after(view.unmount)
  t.after(actions.unmount)
  visibleNodes(view, node => node.tag === 'input')[0].props.onFocus({})
  await nextTick()
  assert.equal(reads, 1)

  offline = true
  stream.onState({ epoch: 'connect', revision: 2, data_revision: 2 })
  await flush()
  assert.equal(reads, 2)
  assert.equal(options(view).length, 1)
  assert.equal(visibleNodes(view, node => node.props.role === 'alert').length, 0)
  assert.equal(action(actions, 'contacts.new').length, 1)
  assert.equal(action(actions, 'contacts.addExisting').length, 1)

  offline = false
  contact = { ...target, revision: 2, preferred_line_id: 'after-reconnect' }
  stream.onError()
  stream.onOpen()
  stream.onState({ epoch: 'connect', revision: 2, data_revision: 2 })
  await flush()
  assert.equal(reads, 3)
  assert.equal(workspace.contactIndexEntry(target.id)?.preferred_line_id, 'after-reconnect')

  documentTarget.visibilityState = 'hidden'
  onVisibilityChange()
  contact = { ...contact, revision: 3, preferred_line_id: 'after-foreground' }
  documentTarget.visibilityState = 'visible'
  onVisibilityChange()
  await flush()
  assert.equal(reads, 4)
  assert.equal(workspace.contactIndexEntry(target.id)?.preferred_line_id, 'after-foreground')
})

test('saving from a call leaves the initial Contacts page loadable', async t => {
  let reads = 0
  substituteGateway(t, {
    createContact: async () => target,
    listContactIndex: async () => [...firstPage, target],
    listContacts: async () => {
      reads += 1
      return { items: firstPage, meta: { limit: 50, has_more: false, next_cursor: '' } }
    }
  })
  await workspace.saveContact({ display_name: target.display_name })
  await workspace.loadContacts()
  assert.equal(reads, 1)
  assert.equal(workspace.contactsResource.data.length, 50)
})

test('a late contact detail error offers Retry in the selected mobile detail pane', async t => {
  const fixture = createFixtureGateway()
  let reads = 0
  substituteGateway(t, {
    getBootstrap: fixture.getBootstrap,
    listContactIndex: async () => [target],
    listContacts: async () => ({ items: firstPage, meta: { limit: 50, has_more: true, next_cursor: 'next' } }),
    getContact: async id => {
      reads += 1
      assert.equal(id, target.id)
      if (reads === 1) throw new Error('detail offline')
      return { ...target, favorite: false }
    }
  })
  const view = mountComponent(await loadComponent(new URL('../src/views/ContactsView.vue', import.meta.url), {
    components: {
      '../components/workspace/WorkspaceMasterDetail.vue': await component('workspace/WorkspaceMasterDetail'),
      '../components/workspace/WorkspaceDetailPane.vue': await component('workspace/WorkspaceDetailPane'),
      '../components/workspace/WorkspaceDetailHeader.vue': renderSlot('identity'),
      '../components/StatePanel.vue': await component('StatePanel')
    }
  }), { plugins: [i18n, await contactRouter(`/contacts/${target.id}`)] })
  t.after(view.unmount)
  await flush()
  assert.equal(reads, 1)
  assert.ok(visibleNodes(view, node => hasClass(node, 'workspace') && hasClass(node, 'has-selection')).length)
  const [retry] = visibleNodes(view, node => node.tag === 'button' && node.text === i18n.global.t('common.retry'))
  assert.ok(retry)
  retry.props.onClick()
  await flush()
  assert.equal(reads, 2)
  assert.ok(visibleNodes(view, node => node.tag === 'h2' && node.text === target.display_name).length)
})

test('an open contact edit still submits its original revision after a remote edit', async t => {
  const fixture = createFixtureGateway()
  let current = { ...target, favorite: false }
  const updates = []
  substituteGateway(t, {
    getBootstrap: fixture.getBootstrap,
    listContactIndex: async () => [current],
    listContacts: async () => ({ items: [current], meta: { limit: 50, has_more: false, next_cursor: '' } }),
    getContact: async () => current,
    updateContact: async (id, input) => {
      updates.push({ id, revision: input.revision })
      throw new ApiError('Contact was modified', 409, 'revision_conflict')
    }
  })
  const view = mountComponent(await loadComponent(new URL('../src/views/ContactsView.vue', import.meta.url), {
    components: {
      '../components/workspace/WorkspaceMasterDetail.vue': renderSlot('detail'),
      '../components/workspace/WorkspaceDetailHeader.vue': renderSlot('actions'),
      '../components/workspace/WorkspaceDetailActions.vue': renderSlot('secondary'),
      '../components/ContactEditor.vue': {
        props: ['open', 'contact', 'error'],
        emits: ['save', 'close'],
        setup: (props, { emit }) => () => props.open ? h('div', [
          h('button', {
            type: 'submit', onClick: () => emit('save', {
              display_name: 'Local draft', revision: props.contact.revision
            })
          }, 'Save draft'),
          h('p', { role: 'alert' }, props.error)
        ]) : null
      }
    }
  }), { plugins: [i18n, await contactRouter(`/contacts/${target.id}`)] })
  t.after(view.unmount)
  await flush()
  visibleNodes(view, node => node.props.title === i18n.global.t('contacts.edit'))[0].props.onClick()
  current = { ...current, revision: 2, display_name: 'Remote edit' }
  await workspace.refreshContactIndex()
  await flush()
  const [save] = visibleNodes(view, node => node.text === 'Save draft')
  assert.ok(save)
  assert.ok(!save.props.disabled)
  save.props.onClick()
  await flush()
  assert.deepEqual(updates, [{ id: target.id, revision: 1 }])
  assert.ok(visibleNodes(view, node => node.props.role === 'alert' && node.text).length)
})

async function mountDialer(t, overrides = {}, extraLineID) {
  resetUIState()
  shutdownCallRuntime()
  const fixture = createFixtureGateway()
  const bootstrap = await (overrides.getBootstrap ?? fixture.getBootstrap)()
  if (extraLineID) {
    const main = bootstrap.lines.find(line => line.id === bootstrap.line_settings.default_line_id)
    bootstrap.lines.push({ ...main, id: extraLineID })
  }
  substituteGateway(t, {
    ...fixture, listContactIndex: async () => [...firstPage, target],
    getContact: async () => target, ...overrides
  })
  workspace.bootstrapResource.data = bootstrap
  workspace.bootstrapResource.status = 'ready'
  await workspace.loadContactIndex()
  const view = mountComponent(await component('DialerPanel', {
    globals: browser,
    components: {
      './ContactSuggestInput.vue': await component('ContactSuggestInput'),
      './LineSelector.vue': await component('LineSelector', {
        components: { './LineIdentity.vue': await component('LineIdentity') }
      }),
      './NumberCountry.vue': await component('NumberCountry')
    }
  }), { props: { permanent: true }, plugins: [i18n] })
  t.after(() => { view.unmount(); resetUIState(); shutdownCallRuntime() })
  await flush()
  return { view, lines: bootstrap.lines }
}

const frenchNationalNumber = '0612345678'
const frenchCanonicalNumber = '+33612345678'
const swissLineID = 'line-swiss'
const frenchContact = {
  ...target, preferred_line_id: swissLineID,
  phones: [{ number: frenchCanonicalNumber, normalized_number: frenchCanonicalNumber }]
}

async function frenchAndSwissBootstrap() {
  const bootstrap = await createFixtureGateway().getBootstrap()
  const defaultLine = bootstrap.lines.find(line => line.id === bootstrap.line_settings.default_line_id)
  defaultLine.home_country_iso = 'FR'
  defaultLine.line_label = 'France'
  bootstrap.lines.push({ ...defaultLine, id: swissLineID, home_country_iso: 'CH', line_label: 'Switzerland' })
  return bootstrap
}

test('immediate callbacks submit on the requested line without waiting for the contact', async t => {
  const prepared = []
  const requested = 'callback-line'
  let finishContact
  await mountDialer(t, {
    listContactIndex: async () => [{ ...target, preferred_line_id: 'line-fixture-main' }],
    getContact: () => new Promise(resolve => { finishContact = resolve }),
    prepareCall: async (line, number) => {
      prepared.push({ line, number })
      throw new Error('synthetic preparation failure before dialing')
    }
  }, requested)
  const number = target.phones[0].normalized_number
  const detail = workspace.loadContactDetails(target.id)
  openDialerAndCall(number, target.display_name, requested)
  await flush()
  assert.deepEqual(prepared, [{ line: requested, number }])
  finishContact({ ...target, preferred_line_id: 'line-fixture-main' })
  await detail
  await flush()
  assert.equal(prepared.length, 1)
})

// Two lines, "Main" (the default) and "Second", and the ways in which "Second" can be out of use for a while.
async function mainAndSecondBootstrap() {
  const bootstrap = await createFixtureGateway().getBootstrap()
  const main = bootstrap.lines.find(line => line.id === bootstrap.line_settings.default_line_id)
  main.line_label = 'Main'
  const second = { ...main, id: 'second-line', line_label: 'Second' }
  bootstrap.lines = [main, second]
  bootstrap.line_catalog = [main, second]
  return bootstrap
}
const unable = line => ({ ...line, capabilities: { ...line.capabilities, dial: false, media: false } })
function reportLines(lines, capabilities) {
  const current = workspace.bootstrapResource.data
  workspace.acceptRuntimeCommunicationState({
    capabilities: { ...current.capabilities, ...capabilities }, lines, line_catalog: current.line_catalog
  })
}
const outOfUse = {
  'does not answer': ([main, second]) => reportLines([main, unable(second)]),
  'is unplugged': ([main]) => reportLines([main]),
  'is in use': () => {
    callState.reservations = [{ request_id: 'other', line_id: 'second-line', control_state: 'occupied', created_at: '' }]
  },
  'cannot be read, like the other one': lines =>
    reportLines(lines.map(unable), { agent_connected: false, dial: false, wss_audio: false })
}
async function pickLine(view, label) {
  const [trigger] = visibleNodes(view, node => node.props['aria-label']?.startsWith(`${i18n.global.t('dialer.line')}: `))
  trigger.props.onClick()
  await nextTick()
  options(view).find(option => findNodes(option, node => node.text === label).length).props.onClick()
  await flush()
}
async function mountTwoLineDialer(t, overrides = {}) {
  const prepared = []
  const { view, lines } = await mountDialer(t, {
    getBootstrap: mainAndSecondBootstrap,
    ...overrides,
    prepareCall: async (line, number) => {
      prepared.push([line, number])
      throw new Error('synthetic preparation failure before dialing')
    }
  })
  const capabilities = { ...workspace.bootstrapResource.data.capabilities }
  return {
    view, lines, prepared,
    callButton: () => action(view, 'calls.dial')[0],
    async recover() {
      callState.reservations = []
      reportLines(lines, capabilities)
      await flush()
    },
    showsSecondOutOfUse: () => visibleNodes(view, node =>
      node.props['aria-label'] === `${i18n.global.t('dialer.line')}: Second`
    ).some(trigger => findNodes(trigger, node =>
      ['dialer.voiceUnavailable', 'calls.lineInUse'].some(key => node.text?.includes(i18n.global.t(key)))
    ).length > 0)
  }
}

for (const [trouble, begin] of Object.entries(outOfUse)) {
  test(`the line picked for a call stays while it ${trouble}`, async t => {
    const { view, lines, prepared, callButton, recover, showsSecondOutOfUse } = await mountTwoLineDialer(t)
    const [input] = visibleNodes(view, node => node.props.role === 'combobox')
    input.props.onInput({ target: { value: '0312345678' } })
    await pickLine(view, 'Second')
    assert.equal(showsSecondOutOfUse(), false)
    begin(lines)
    await flush()
    input.props.onKeydown({ key: 'Enter', preventDefault() {} })
    await flush()
    assert.deepEqual(prepared, [], 'nothing goes out from another SIM')
    assert.equal(callButton().props.disabled, true)
    assert.equal(showsSecondOutOfUse(), true)

    await recover()
    callButton().props.onClick()
    await flush()
    assert.deepEqual(prepared, [['second-line', '0312345678']])
  })

  test(`a call is not returned from another SIM while its own line ${trouble}`, async t => {
    const { view, lines, prepared, callButton, recover, showsSecondOutOfUse } = await mountTwoLineDialer(t)
    begin(lines)
    openDialerAndCall('0312345678', 'Caller', 'second-line')
    await flush()
    assert.deepEqual(prepared, [])
    assert.equal(callButton().props.disabled, true)
    assert.equal(showsSecondOutOfUse(), true)

    await recover()
    assert.deepEqual(prepared, [], 'nor by itself later')
    await pickLine(view, 'Main')
    callButton().props.onClick()
    await flush()
    assert.deepEqual(prepared, [[lines[0].id, '0312345678']], 'the user decides')
  })
}

test('choosing a contact keeps the line that was picked before', async t => {
  const { view, prepared, callButton } = await mountTwoLineDialer(t, {
    listContactIndex: async () => [{ ...target, preferred_line_id: 'line-fixture-main' }]
  })
  await pickLine(view, 'Second')
  const [input] = visibleNodes(view, node => node.props.role === 'combobox')
  input.props.onFocus({})
  input.props.onInput({ target: { value: 'zhangwei' } })
  await nextTick()
  options(view)[0].props.onMousedown({ preventDefault() {} })
  await flush()
  callButton().props.onClick()
  await flush()
  assert.deepEqual(prepared, [['second-line', target.phones[0].normalized_number]])
})

test('a selected contact dials with the indexed preferred line after detail fails', async t => {
  const preferred = 'other-dial-line'
  const prepared = []
  const { view } = await mountDialer(t, {
    listContactIndex: async () => [{ ...target, preferred_line_id: preferred }],
    getContact: async () => { throw new Error('detail offline') },
    prepareCall: async (line, number) => {
      prepared.push({ line, number })
      throw new Error('synthetic preparation failure before dialing')
    }
  }, preferred)
  await workspace.loadContactDetails(target.id)
  assert.equal(workspace.contactDetailResource(target.id)?.status, 'error')
  const [input] = visibleNodes(view, node => node.props.role === 'combobox')
  input.props.onFocus({})
  input.props.onInput({ target: { value: 'zhangwei' } })
  await nextTick()
  options(view)[0].props.onMousedown({ preventDefault() {} })
  await flush()
  input.props.onKeydown({ key: 'Enter', preventDefault() {} })
  await flush()
  assert.deepEqual(prepared, [{ line: preferred, number: target.phones[0].normalized_number }])
})

test('Enter dials the number that was typed, not a contact whose number contains it', async t => {
  const prepared = []
  const { view } = await mountDialer(t, {
    listContactIndex: async () => [{
      ...target, phones: [{ number: '138 1101 2345', normalized_number: '+8613811012345' }]
    }],
    prepareCall: async (line, number) => {
      prepared.push(number)
      throw new Error('synthetic preparation failure before dialing')
    }
  })
  const [input] = visibleNodes(view, node => node.props.role === 'combobox')
  const press = async key => {
    input.props.onKeydown({ key, preventDefault() {} })
    await flush()
  }
  input.props.onFocus({})
  input.props.onInput({ target: { value: '110' } })
  await nextTick()
  assert.equal(options(view).length, 1, 'the contact is offered')
  await press('Enter')
  assert.deepEqual(prepared, ['110'])

  // Choosing the contact takes an arrow key first.
  await press('ArrowDown')
  await press('Enter')
  assert.equal(input.props.value.replace(/\s/g, ''), '+8613811012345')

  // A name cannot be dialled, so Enter takes its first match, unless it ends the writing of the name.
  input.props.onFocus({})
  input.props.onInput({ target: { value: 'zhangwei' } })
  await nextTick()
  for (const ending of [{ isComposing: true }, { isComposing: false, keyCode: 229 }]) {
    input.props.onKeydown({ key: 'Enter', preventDefault() {}, ...ending })
    await flush()
    assert.equal(input.props.value, 'zhangwei')
  }
  await press('Enter')
  assert.equal(input.props.value.replace(/\s/g, ''), '+8613811012345')
  assert.deepEqual(prepared, ['110'])
})

test('dialing a French national number on an automatically selected Swiss line sends the matched E.164', async t => {
  const prepared = []
  const { view } = await mountDialer(t, {
    getBootstrap: frenchAndSwissBootstrap,
    listContactIndex: async () => [frenchContact],
    prepareCall: async (line, number) => {
      prepared.push({ line, number })
      throw new Error('synthetic preparation failure before dialing')
    }
  })
  assert.ok(visibleNodes(view, node => node.props['aria-label'] === `${i18n.global.t('dialer.line')}: France`).length)
  const [input] = visibleNodes(view, node => node.props.role === 'combobox')
  input.props.onInput({ target: { value: frenchNationalNumber } })
  await flush()
  const [call] = action(view, 'calls.dial')
  assert.equal(call.props.disabled, false)
  call.props.onClick()
  await flush()
  assert.deepEqual(prepared, [{ line: swissLineID, number: frenchCanonicalNumber }])
})

test('the dialer names the country of the number that it calls, not of the digits that were typed', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const asked = []
  const { view } = await mountDialer(t, {
    getBootstrap: frenchAndSwissBootstrap,
    listContactIndex: async () => [frenchContact],
    numberDestination: async (line, number) => {
      asked.push({ line, number })
      const [country_iso, calling_code] = number.startsWith('+33') ? ['FR', '33'] : number.startsWith('+41') ? ['CH', '41'] : ['', '']
      return { country_iso, calling_code, local: number.startsWith('+') ? null : { country_iso: 'CH', calling_code: '41', number: '+41446681800' } }
    }
  })
  const note = () => visibleNodes(view, node => hasClass(node, 'number-country')).flatMap(node => node.children.map(textOf)).filter(Boolean)
  const [input] = visibleNodes(view, node => node.props.role === 'combobox')
  const type = async value => {
    input.props.onInput({ target: { value } })
    await flush()
    t.mock.timers.tick(300)
    await flush()
  }
  // A contact in France, who is called over the Swiss line.
  await type(frenchNationalNumber)
  assert.deepEqual(asked, [{ line: swissLineID, number: frenchCanonicalNumber }])
  assert.deepEqual(note(), ['France +33'])

  // Nothing but the way out is said of a number that the line cannot read.
  await type('044 668 18 00')
  assert.deepEqual(note(), ['Use Switzerland +41'])
  visibleNodes(view, node => hasClass(node, 'number-country__local'))[0].props.onClick()
  await flush()
  assert.equal(input.props.value, '+41 44 668 18 00')
  assert.deepEqual(note(), [])

  // Somebody who may be meant is offered above it. As long as nobody is chosen, the digits are what is called.
  await type('3361234567')
  visibleNodes(view, node => node.props['aria-label'] === '8')[0].props.onClick({ preventDefault() {} })
  await flush()
  t.mock.timers.tick(300)
  await flush()
  assert.ok(visibleNodes(view, node => hasClass(node, 'dialer-keypad-match__best')).length)
  assert.equal(asked.at(-1).number, '33612345678')
  assert.deepEqual(note(), ['Use Switzerland +41'])
  const { length } = asked
  await type('*100#')
  assert.equal(asked.length, length, 'nothing is asked of what is not a number')
})

test('with the French default lacking browser voice, the selected Swiss line interprets national input', async t => {
  const prepared = []
  const { view, lines } = await mountDialer(t, {
    getBootstrap: async () => {
      const bootstrap = await frenchAndSwissBootstrap()
      const france = bootstrap.lines.find(line => line.id === bootstrap.line_settings.default_line_id)
      france.capabilities = { ...france.capabilities, media: false }
      bootstrap.lines = [france, bootstrap.lines.find(line => line.id === swissLineID)]
      return bootstrap
    },
    listContactIndex: async () => [frenchContact],
    prepareCall: async (line, number) => {
      prepared.push({ line, number })
      throw new Error('synthetic preparation failure before dialing')
    }
  })
  const lineLabel = `${i18n.global.t('dialer.line')}: Switzerland`
  assert.ok(visibleNodes(view, node => node.props['aria-label'] === lineLabel).length)
  const [input] = visibleNodes(view, node => node.props.role === 'combobox')
  input.props.onInput({ target: { value: frenchNationalNumber } })
  await flush()
  assert.ok(visibleNodes(view, node => node.props['aria-label'] === lineLabel).length)
  const [call] = action(view, 'calls.dial')
  assert.equal(call.props.disabled, false)
  call.props.onClick()
  await flush()
  assert.deepEqual(prepared, [{ line: swissLineID, number: frenchNationalNumber }])
  const sendingLine = lines.find(line => line.id === prepared[0].line)
  assert.equal(contactNumberIdentity(prepared[0].number, sendingLine.home_country_iso), '+41612345678')
})

test('dialer keypad matches and selects a T9 result from beyond the first page', async t => {
  const { view } = await mountDialer(t)
  const keypadMatch = () => visibleNodes(view, node => hasClass(node, 'dialer-keypad-match__best'))[0]
  for (const digit of '942649') {
    const [key] = visibleNodes(view, node => node.props['aria-label'] === digit)
    key.props.onClick({ detail: 1 })
    await nextTick()
  }
  assert.ok(findNodes(keypadMatch(), node => node.text === target.display_name).length)
  gateway.listContactIndex = async () => { throw new Error('index offline') }
  await workspace.refreshContactIndex()
  await flush()
  const [input] = visibleNodes(view, node => node.props.role === 'combobox')
  keypadMatch().props.onClick()
  await flush()
  assert.match(input.props.value.replace(/\s|-/g, ''), /^\+819012345678$/)
  assert.ok(visibleNodes(view, node => node.text === target.display_name).length)
})

test('a list of contacts lies over the keys only while somebody types into the number field', async t => {
  const { view } = await mountDialer(t)
  const [field] = visibleNodes(view, node => node.props.role === 'combobox')
  const called = () => visibleNodes(view, node => hasClass(node, 'dialer-contact-match')).map(textOf)
  const [{ number, normalized_number }] = target.phones
  field.props.onFocus({})

  // Called from a contact, and from a conversation with a number that belongs to one.
  for (const [name, says] of [[target.display_name, target.display_name], ['', `${target.display_name}${number}`]]) {
    openDialer(normalized_number, name)
    await flush()
    assert.equal(options(view).length, 0)
    assert.ok(called()[0].endsWith(says), called()[0])
  }

  field.props.onInput({ target: { value: '12345678' } })
  await flush()
  assert.equal(options(view).length, 1)
  options(view)[0].props.onMousedown({ preventDefault() {} })
  await flush()
  field.props.onFocus({})
  await flush()
  assert.equal(options(view).length, 0)
  assert.ok(called()[0].endsWith(target.display_name))
})

async function mountMessageCompose(t, lineKey = '') {
  const router = createRouter({ history: createMemoryHistory(), routes: [
    { name: 'messages', path: '/messages/:threadRef?', component: {} }
  ] })
  await router.push(messageComposeRoute({ recipient: '', name: '', lineKey }))
  const view = mountComponent(await loadComponent(new URL('../src/views/MessagesView.vue', import.meta.url), {
    globals: browser,
    components: {
      '../components/workspace/WorkspaceMasterDetail.vue': renderSlot('detail'),
      '../components/workspace/WorkspaceDetailHeader.vue': renderSlot('identity'),
      '../components/ContactSuggestInput.vue': await component('ContactSuggestInput'),
      '../components/LineSelector.vue': {
        props: ['modelValue'],
        emits: ['update:modelValue', 'change'],
        setup: (props, { emit }) => () => h('output', {
          'data-line-selector': true,
          onPick: id => { emit('update:modelValue', id); emit('change', id) }
        }, props.modelValue)
      }
    }
  }), { plugins: [i18n, router] })
  t.after(() => { view.unmount(); resetMessageDrafts() })
  await flush()
  return view
}

test('the line picked for a message stays while it is unplugged', async t => {
  const sent = []
  substituteGateway(t, {
    ...createFixtureGateway(),
    getBootstrap: mainAndSecondBootstrap,
    listContactIndex: async () => [],
    sendMessage: async input => {
      sent.push([input.line_id, input.to])
      throw new Error('synthetic send failure')
    }
  })
  const view = await mountMessageCompose(t)
  const { lines } = workspace.bootstrapResource.data
  visibleNodes(view, node => node.props['data-line-selector'])[0].props.onPick('second-line')
  const [recipient] = visibleNodes(view, node => node.props.role === 'combobox')
  recipient.props.onInput({ target: { value: '0312345678' } })
  const [draft] = visibleNodes(view, node => node.tag === 'textarea')
  draft.value = 'Test message'
  draft.dispatchEvent({ type: 'input', target: draft })
  await flush()
  const send = async () => { action(view, 'messages.send')[0].props.onClick?.(); await flush() }

  reportLines([lines[0]])
  await flush()
  assert.equal(action(view, 'messages.send')[0].props.disabled, true)
  await send()
  assert.deepEqual(sent, [], 'nothing goes out from another SIM')

  reportLines(lines)
  await flush()
  assert.equal(action(view, 'messages.send')[0].props.disabled, false)
  await send()
  assert.deepEqual(sent, [['second-line', '0312345678']])
})

test('pinyin selection fills the message recipient and chooses the indexed line after detail fails', async t => {
  substituteGateway(t, {
    ...createFixtureGateway(),
    getBootstrap: frenchAndSwissBootstrap,
    listContactIndex: async () => [...firstPage, frenchContact],
    getContact: async () => { throw new Error('detail offline') }
  })
  const view = await mountMessageCompose(t)
  await workspace.loadContactDetails(target.id)
  assert.equal(workspace.contactDetailResource(target.id)?.status, 'error')
  const [input] = visibleNodes(view, node => node.props.role === 'combobox')
  input.props.onFocus({})
  input.props.onInput({ target: { value: 'zhangwei' } })
  await nextTick()
  const [option] = options(view)
  assert.ok(findNodes(option, node => node.text === target.display_name).length)
  option.props.onMousedown({ preventDefault() {} })
  await flush()
  assert.equal(input.props.value, frenchCanonicalNumber)
  assert.ok(visibleNodes(view, node => node.text === target.display_name).length)
  assert.equal(visibleNodes(view, node => node.props['data-line-selector'])[0]?.text, swissLineID)
})

test('sending a French national number on an automatically selected Swiss line sends the matched E.164', async t => {
  const sent = []
  substituteGateway(t, {
    ...createFixtureGateway(),
    getBootstrap: frenchAndSwissBootstrap,
    listContactIndex: async () => [frenchContact],
    sendMessage: async ({ line_id, to }) => {
      sent.push({ line_id, to })
      throw new Error('synthetic send failure')
    }
  })
  const view = await mountMessageCompose(t)
  const [recipient] = visibleNodes(view, node => node.props.role === 'combobox')
  recipient.props.onInput({ target: { value: frenchNationalNumber } })
  const [draft] = visibleNodes(view, node => node.tag === 'textarea')
  draft.value = 'Test message'
  draft.dispatchEvent({ type: 'input', target: draft })
  await nextTick()
  const [send] = action(view, 'messages.send')
  assert.equal(send.props.disabled, false)
  send.props.onClick()
  await flush()
  assert.deepEqual(sent, [{ line_id: swissLineID, to: frenchCanonicalNumber }])
})

test('editing the SMS recipient uses the current Swiss line after a suggestion changes the original French line', async t => {
  const sent = []
  substituteGateway(t, {
    ...createFixtureGateway(),
    getBootstrap: frenchAndSwissBootstrap,
    listContactIndex: async () => [frenchContact],
    sendMessage: async ({ line_id, to }) => {
      sent.push({ line_id, to })
      throw new Error('synthetic send failure')
    }
  })
  const view = await mountMessageCompose(t, 'line-fixture-main')
  const [recipient] = visibleNodes(view, node => node.props.role === 'combobox')
  recipient.props.onFocus({})
  recipient.props.onInput({ target: { value: 'zhangwei' } })
  await nextTick()
  options(view)[0].props.onMousedown({ preventDefault() {} })
  await nextTick()
  assert.equal(visibleNodes(view, node => node.props['data-line-selector'])[0]?.text, swissLineID)
  recipient.props.onInput({ target: { value: frenchNationalNumber } })
  const [draft] = visibleNodes(view, node => node.tag === 'textarea')
  draft.value = 'Test message'
  draft.dispatchEvent({ type: 'input', target: draft })
  await nextTick()
  action(view, 'messages.send')[0].props.onClick()
  await flush()
  assert.deepEqual(sent, [{ line_id: swissLineID, to: frenchNationalNumber }])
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
  await flush()
  assert.equal(reads, 2)
  assert.equal(workspace.contactForNumber(target.phones[0].normalized_number)?.id, target.id)
  await workspace.deleteContacts([saved])
  await flush()
  assert.equal(workspace.contactForNumber(target.phones[0].normalized_number), undefined)
})

test('an index response from the previous workspace cannot replace a newer snapshot', async t => {
  let finishOldRead
  substituteGateway(t, {
    listContactIndex: () => new Promise(resolve => { finishOldRead = resolve })
  })
  const oldRead = workspace.loadContactIndex()
  await Promise.resolve()
  workspace.resetWorkspaceState()
  gateway.listContactIndex = async () => [target]
  await workspace.loadContactIndex()
  finishOldRead([firstPage[0]])
  await oldRead
  assert.equal(workspace.contactIndexResource.status, 'ready')
  assert.deepEqual(workspace.contactIndexResource.data.map(entry => entry.id), [target.id])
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
    const updated = { ...target, ...input, id, revision: contacts[0].revision + 1 }
    contacts = [updated]
    return updated
  }
  acceptRuntimeState({ epoch: 'fixture', revision: 1, data_revision: 1 })
  const { request } = scope.run(() => useDurablePageRefresh(workspace.refreshContactIndex))
  await workspace.loadContactIndex()
  contacts = [{ ...target, display_name: 'Remote edit', revision: 2 }]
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
