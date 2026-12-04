import assert from 'node:assert/strict'
import test from 'node:test'
import { effectScope, h, nextTick } from 'vue'
import { createMemoryHistory, createRouter } from 'vue-router'
import TinyPinyin from 'tiny-pinyin'
import { gateway } from '../src/api/client.ts'
import { parseContactIndex } from '../src/api/contract.ts'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { useContactDetails } from '../src/composables/useContactDetails.ts'
import { useDurablePageRefresh } from '../src/composables/useDurablePageRefresh.ts'
import { i18n } from '../src/i18n/index.ts'
import { messageComposeRoute } from '../src/router/messageRoute.ts'
import { shutdownCallRuntime } from '../src/state/call.ts'
import { resetFeedback } from '../src/state/feedback.ts'
import { acceptRuntimeState, shutdownRuntimeEvents } from '../src/state/runtimeEvents.ts'
import { openDialerAndCall, resetUIState } from '../src/state/ui.ts'
import * as workspace from '../src/state/workspace.ts'
import { contactNumberIdentity } from '../src/utils/communicationAddress.ts'
import { dialSuggestions } from '../src/utils/dialSearch.ts'
import { findNodes, hasClass, loadComponent, mountComponent } from './helpers/component-harness.mjs'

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
    props: ['open', 'saveDisabled', 'initialPhone', 'initialPhoneRegion'],
    emits: ['save', 'close'],
    inheritAttrs: false,
    setup: (props, { emit }) => () => props.open ? h('button', {
      'data-create-submit': true,
      disabled: props.saveDisabled,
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

test.beforeEach(() => {
  acceptRuntimeState({ epoch: 'contact-test', revision: 1, data_revision: 1 })
})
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

})

test('an unknown number cannot create or attach a contact until the index is ready', async t => {
  let publishIndex
  substituteGateway(t, { listContactIndex: () => new Promise(resolve => { publishIndex = resolve }) })
  const view = mountComponent(await loadActions(), {
    props: { number: '+819011111111' },
    plugins: [i18n, await contactRouter()]
  })
  t.after(view.unmount)
  const create = () => action(view, 'contacts.new')
  const add = () => action(view, 'contacts.addExisting')
  await flush()
  assert.equal(create().length, 0, 'initial load does not enable creation')
  assert.equal(add().length, 0, 'initial load does not enable attaching')
  publishIndex([target])
  await flush()
  assert.equal(create().length, 1, 'a ready index identifies the number as unknown')
  assert.equal(add().length, 1)

  gateway.listContactIndex = async () => { throw new Error('index offline') }
  const failed = workspace.refreshContactIndex()
  await nextTick()
  assert.equal(create().length, 0, 'loading an index must not enable creation')
  assert.equal(add().length, 0)
  await failed
  await nextTick()
  assert.ok(findNodes(view.container, node => node.props.role === 'alert').length)
  assert.equal(create().length, 0, 'a failed index must not enable creation')
  assert.equal(add().length, 0)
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
  await workspace.refreshContactIdentity()
  await nextTick()
  assert.equal(action(view, 'contacts.view').length, 0, 'shared number has no unique owner')
  assert.equal(action(view, 'contacts.new').length, 0, 'shared number is already saved')

  index = []
  await workspace.refreshContactIdentity()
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
  gateway.getContact = async id => { requestedIDs.push(id); return fullContact }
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
  assert.equal(workspace.resolveLine('dial', { number: phone })?.id, 'line-preferred')
  await workspace.loadContactDetails(target.id)
  assert.deepEqual(requests, [target.id])
})

test('the first runtime watermark revalidates an index read before SSE connects', async t => {
  shutdownRuntimeEvents()
  let current = []
  let reads = 0
  substituteGateway(t, { listContactIndex: async () => { reads += 1; return current } })
  const scope = effectScope()
  t.after(() => { scope.stop(); shutdownRuntimeEvents() })
  scope.run(() => useDurablePageRefresh(workspace.refreshContactIdentity, { includeFirstWatermark: true }))
  await workspace.loadContactIndex()
  assert.equal(reads, 1)
  assert.equal(workspace.contactIndexCurrent.value, false)
  current = [target]
  acceptRuntimeState({ epoch: 'first-frame', revision: 1, data_revision: 1 })
  await flush()
  assert.equal(reads, 2)
  assert.equal(workspace.contactIndexCurrent.value, true)
  assert.equal(workspace.contactForNumber(target.phones[0].normalized_number)?.id, target.id)
})

test('a stale index response cannot reopen suggestions or submit an already opened contact form', async t => {
  const unusedNumber = '+819011112222'
  const replacement = {
    ...target, revision: 2, phones: [{ number: unusedNumber, normalized_number: unusedNumber }]
  }
  const responses = []
  const writes = []
  substituteGateway(t, {
    listContactIndex: async () => [target],
    getContact: async () => target,
    createContact: async input => { writes.push(input); return target },
    updateContact: async (_id, input) => { writes.push(input); return target }
  })
  const scope = effectScope()
  t.after(() => { scope.stop(); shutdownRuntimeEvents() })
  acceptRuntimeState({ epoch: 'stale-index', revision: 1, data_revision: 1 })
  await workspace.loadContactIndex()
  scope.run(() => useDurablePageRefresh(workspace.refreshContactIdentity))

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
  visibleNodes(suggest, node => node.tag === 'input')[0].props.onFocus({})
  action(create, 'contacts.new')[0].props.onClick()
  action(attach, 'contacts.addExisting')[0].props.onClick()
  await nextTick()
  options(attach)[0].props.onClick()
  await flush()
  assert.ok(visibleNodes(attach, node => node.props.type === 'submit').some(node => !node.props.disabled))

  gateway.listContactIndex = () => new Promise(resolve => responses.push(resolve))
  acceptRuntimeState({ epoch: 'stale-index', revision: 2, data_revision: 2 })
  await flush()
  assert.equal(responses.length, 1)
  acceptRuntimeState({ epoch: 'stale-index', revision: 3, data_revision: 3 })
  responses[0]([target])
  await flush()
  assert.equal(responses.length, 2)
  const [staleOption] = options(suggest)
  assert.equal(staleOption.props['aria-disabled'], true, 'the old result remains visible')
  staleOption.props.onMousedown({ preventDefault() {} })
  const [createSubmit] = visibleNodes(create, node => node.props['data-create-submit'])
  assert.equal(createSubmit.props.disabled, true)
  createSubmit.props.onClick()
  assert.ok(visibleNodes(attach, node => node.props.type === 'submit').every(node => node.props.disabled))
  visibleNodes(attach, node => node.tag === 'form')[0].props.onSubmit({ preventDefault() {} })
  assert.deepEqual(writes, [])
  assert.deepEqual(selections, [])

  responses[1]([replacement])
  await flush()
  assert.equal(workspace.contactIndexCurrent.value, true)
  assert.equal(action(create, 'contacts.new').length, 0)
  assert.equal(action(attach, 'contacts.addExisting').length, 0)
  options(suggest)[0].props.onMousedown({ preventDefault() {} })
  assert.equal(selections[0]?.phone.normalized_number, unusedNumber)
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
  await workspace.refreshContactIdentity()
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
  await workspace.refreshContactIdentity()
  assert.deepEqual(search('nonesuch'), [])
  assert.equal(parse.mock.callCount(), index.length)
  index = index.map((contact, i) => i === index.length - 1
    ? { ...contact, display_name: '李明', revision: 2 }
    : contact)
  await workspace.refreshContactIdentity()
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
    useDurablePageRefresh(workspace.refreshContactIdentity)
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

test('durable writes reconcile detail-only changes and line rebinds; telemetry alone does not re-read', async t => {
  const other = firstPage[0]
  let indexContact = { ...target, preferred_line_id: 'line-provisional' }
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
  const scope = effectScope()
  t.after(() => { scope.stop(); shutdownRuntimeEvents() })
  acceptRuntimeState({ epoch: 'contact-detail', revision: 1, data_revision: 1 })
  scope.run(() => {
    useDurablePageRefresh(workspace.refreshContactIdentity)
    useContactDetails(() => target.id)
    useContactDetails(() => other.id)
  })
  await workspace.loadContactIndex()
  await flush()
  const cached = workspace.contactDetailResource(other.id)
  assert.equal(workspace.contactDetailResource(target.id)?.data?.avatar, detailContact.avatar)

  indexContact = { ...indexContact, revision: 2 }
  detailContact = { ...indexContact, avatar: 'data:image/png;base64,AQ==' }
  acceptRuntimeState({ epoch: 'contact-detail', revision: 2, data_revision: 2 })
  await flush()
  assert.equal(workspace.contactDetailResource(target.id)?.data?.avatar, detailContact.avatar)
  assert.equal(workspace.contactDetailResource(other.id), cached)

  indexContact = { ...indexContact, preferred_line_id: 'line-stable' }
  detailContact = { ...detailContact, preferred_line_id: indexContact.preferred_line_id }
  for (let revision = 3; revision <= 6; revision += 1) {
    acceptRuntimeState({
      epoch: 'contact-detail', revision, data_revision: 2,
      communication: { capabilities: {}, lines: [], line_catalog: [] }
    })
    await flush()
  }
  assert.equal(indexReads, 2)
  assert.equal(workspace.contactDetailResource(target.id)?.data?.preferred_line_id, 'line-provisional')
  acceptRuntimeState({ epoch: 'contact-detail', revision: 7, data_revision: 3 })
  await flush()
  assert.equal(indexReads, 3)
  assert.equal(workspace.contactDetailResource(target.id)?.data?.preferred_line_id, 'line-stable')
  assert.equal(workspace.contactDetailResource(target.id)?.data?.revision, 2)
  assert.equal(workspace.contactDetailResource(other.id), cached)
  assert.deepEqual(detailRequests, [target.id, other.id, target.id, target.id])
})

test('invalidating the index disables stale suggestions through a failed reload', async t => {
  let failIndex
  const selections = []
  substituteGateway(t, { listContactIndex: async () => [target] })
  await workspace.loadContactIndex()
  const view = mountComponent(await component('ContactSuggestInput'), {
    props: { modelValue: 'zhangwei', onSelect: suggestion => selections.push(suggestion) },
    plugins: [i18n]
  })
  t.after(view.unmount)
  visibleNodes(view, node => node.tag === 'input')[0].props.onFocus({})
  await nextTick()
  const [oldOption] = options(view)
  assert.ok(oldOption)

  gateway.listContactIndex = () => new Promise((_, reject) => { failIndex = reject })
  const pending = workspace.refreshContactIndex()
  await flush()
  assert.equal(options(view).length, 0)
  oldOption.props.onMousedown({ preventDefault() {} })
  assert.deepEqual(selections, [], 'an exiting suggestion cannot populate a draft')
  failIndex(new Error('index offline'))
  await pending
  await nextTick()
  assert.equal(options(view).length, 0)
  assert.ok(visibleNodes(view, node => node.props.role === 'alert').length)
})

test('saving from a call leaves the initial Contacts page loadable by global search', async t => {
  let reads = 0
  const empty = { items: [], meta: { limit: 50, has_more: false, next_cursor: '' } }
  substituteGateway(t, {
    createContact: async () => target,
    listContactIndex: async () => [...firstPage, target],
    listContacts: async () => { reads += 1; return { ...empty, items: firstPage } },
    listCalls: async () => empty,
    listThreads: async () => empty
  })
  await workspace.saveContact({ display_name: target.display_name })
  await workspace.ensureSearchData()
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

async function mountDialer(t, overrides = {}, extraLineID) {
  resetUIState()
  shutdownCallRuntime()
  const fixture = createFixtureGateway()
  const bootstrap = await fixture.getBootstrap()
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
    components: { './ContactSuggestInput.vue': await component('ContactSuggestInput') }
  }), { props: { permanent: true }, plugins: [i18n] })
  t.after(() => { view.unmount(); resetUIState(); shutdownCallRuntime() })
  await flush()
  return { view, lines: bootstrap.lines }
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

test('dialer keypad matches and selects a T9 result from beyond the first page', async t => {
  const { view } = await mountDialer(t)
  const keypadMatch = () => visibleNodes(view, node => hasClass(node, 'dialer-keypad-match__best'))[0]
  for (const digit of '942649') {
    const [key] = visibleNodes(view, node => node.props['aria-label'] === digit)
    key.props.onClick({ detail: 1 })
    await nextTick()
  }
  const oldMatch = keypadMatch()
  assert.ok(findNodes(oldMatch, node => node.text === target.display_name).length)
  gateway.listContactIndex = async () => { throw new Error('index offline') }
  await workspace.refreshContactIdentity()
  await flush()
  assert.equal(keypadMatch(), undefined)
  oldMatch.props.onClick()
  const [input] = visibleNodes(view, node => node.props.role === 'combobox')
  assert.equal(input.props.value, '942649')

  gateway.listContactIndex = async () => [...firstPage, target]
  await workspace.refreshContactIdentity()
  await flush()
  keypadMatch().props.onClick()
  await flush()
  assert.match(input.props.value.replace(/\s|-/g, ''), /^\+819012345678$/)
  assert.ok(visibleNodes(view, node => node.text === target.display_name).length)
})

test('pinyin selection fills the message recipient and chooses the indexed line after detail fails', async t => {
  const fixture = createFixtureGateway()
  const preferred = 'other-message-line'
  substituteGateway(t, {
    ...fixture,
    getBootstrap: async () => {
      const bootstrap = await fixture.getBootstrap()
      const main = bootstrap.lines.find(line => line.id === bootstrap.line_settings.default_line_id)
      bootstrap.lines.push({ ...main, id: preferred })
      return bootstrap
    },
    listContactIndex: async () => [...firstPage, { ...target, preferred_line_id: preferred }],
    getContact: async () => { throw new Error('detail offline') }
  })
  const router = createRouter({ history: createMemoryHistory(), routes: [
    { name: 'messages', path: '/messages/:threadRef?', component: {} }
  ] })
  await router.push(messageComposeRoute({ recipient: '', name: '', lineKey: '' }))
  const view = mountComponent(await loadComponent(new URL('../src/views/MessagesView.vue', import.meta.url), {
    globals: browser,
    components: {
      '../components/workspace/WorkspaceMasterDetail.vue': renderSlot('detail'),
      '../components/workspace/WorkspaceDetailHeader.vue': renderSlot('identity'),
      '../components/ContactSuggestInput.vue': await component('ContactSuggestInput'),
      '../components/LineSelector.vue': {
        props: ['modelValue'],
        setup: props => () => h('output', { 'data-line-selector': true }, props.modelValue)
      }
    }
  }), { plugins: [i18n, router] })
  t.after(view.unmount)
  await flush()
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
  assert.equal(input.props.value, target.phones[0].normalized_number)
  assert.ok(visibleNodes(view, node => node.text === target.display_name).length)
  assert.equal(visibleNodes(view, node => node.props['data-line-selector'])[0]?.text, preferred)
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
    const updated = { ...target, ...input, id, revision: contacts[0].revision + 1 }
    contacts = [updated]
    return updated
  }
  acceptRuntimeState({ epoch: 'fixture', revision: 1, data_revision: 1 })
  const { request } = scope.run(() => useDurablePageRefresh(workspace.refreshContactIdentity))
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
