import assert from 'node:assert/strict'
import test from 'node:test'
import { createMemoryHistory, createRouter } from 'vue-router'
import { gateway } from '../src/api/client.ts'
import { i18n } from '../src/i18n/index.ts'
import { answerConfirmation } from '../src/state/confirmation.ts'
import { loadContactIndex, resetWorkspaceState } from '../src/state/workspace.ts'
import { findNodes, hasClass, loadComponent, mountComponent, textOf } from './helpers/component-harness.mjs'
import { flushView } from './helpers/messages-view.mjs'
import { mountListPage } from './helpers/list-pages.mjs'

// Whom somebody finds by what is typed, in the same way wherever people are searched.
const people = [
  ['林示例', '+1 202 555 0110'],
  ['Đặng Mẫu', '+1 202 555 0143'],
  ['示例2', '+1 202 555 0154'],
  ['98号 样本', '+1 202 555 0165'],
  ['测试20', '+1 202 555 0176']
]
const everybody = people.map(([name]) => name)
const finds = [
  ['示例', ['林示例', '示例2']],
  ['林示', ['林示例']],
  ['shili', ['林示例', '示例2']],
  ['Lin Shi', ['林示例']],
  ['lsl', ['林示例']],
  ['dang', ['Đặng Mẫu']],
  ['ĐẶNG', ['Đặng Mẫu']],
  ['đm', ['Đặng Mẫu']],
  // With a letter or a Chinese character in it, only names are compared, and digits with them.
  ['示例2', ['示例2']],
  ['林示2', []],
  ['林shi', ['林示例']],
  ['号 样', ['98号 样本']],
  // Digits by themselves go for numbers, and for names as they are written.
  ['20', everybody],
  ['4', ['Đặng Mẫu', '示例2']],
  ['98', ['98号 样本']],
  ['3', ['Đặng Mẫu']],
  ['555-0110', ['林示例']],
  ['(202) 555 0154', ['示例2']],
  ['+12025550165', ['98号 样本']],
  ['202 555', everybody],
  ['linshixyz', []],
  ['0199', []]
]

const line_id = 'line-fixture-main'
const at = index => new Date(Date.parse('2026-10-17T00:00:00Z') - index * 60_000).toISOString()
const page = items => async () => ({ items, meta: { limit: 50, has_more: false, next_cursor: '' } })
const contacts = people.map(([display_name, number], index) => ({
  id: `contact-${index}`, display_name, revision: 1, favorite: false,
  phones: [{ id: `phone-${index}`, label: '', number, normalized_number: number.replaceAll(' ', ''), primary: true }]
}))
const server = {
  listContacts: page(contacts),
  listContactIndex: async () => contacts.map(contact => ({ ...contact, preferred_line_id: '' })),
  listThreads: page(contacts.map(({ display_name, phones: [phone] }, index) => ({
    key: `${line_id}|${phone.normalized_number}`, line_id, peer: phone.normalized_number, contact_name: display_name,
    last_message_id: String(index + 1), last_timestamp: at(index), last_content: 'See you', unread_count: 0,
    marked_unread: false, favorite: false
  }))),
  listCalls: page(contacts.map(({ display_name, phones: [phone] }, index) => ({
    id: `call-${index}`, line_id, direction: 'incoming', remote_number: phone.normalized_number, display_name,
    started_at: at(index), duration_seconds: 5, missed: false, read: true, favorite: false, has_recordings: false
  })))
}

for (const list of ['messages', 'calls', 'contacts']) {
  test(`${list}: people are found by name, pinyin, initials or number`, async t => {
    const view = await mountListPage(t, list, server)
    assert.deepEqual(view.names().sort(), [...everybody].sort())
    for (const [typed, expected] of finds) {
      await view.search(typed)
      assert.deepEqual(view.names().sort(), [...expected].sort(), typed)
    }
  })
}

const component = (name, options) => loadComponent(new URL(`../src/components/${name}.vue`, import.meta.url), options)
const SearchField = await component('SearchField')
const document = { addEventListener() {}, removeEventListener() {} }
const boxes = {
  'the search at the top': [
    await component('GlobalSearch', { globals: { document, window: document }, components: { './SearchField.vue': SearchField } }),
    node => node.props.role === 'group' && node.props['aria-label'] === 'Contacts'
  ],
  'the choice of an existing contact': [
    await component('ContactNumberActions', { components: { './SearchField.vue': SearchField } }),
    node => hasClass(node, 'quick-contact-list')
  ]
}
for (const [box, [Box, isList]] of Object.entries(boxes)) {
  test(`${box}: people are found by name, pinyin, initials or number`, async t => {
    resetWorkspaceState()
    const original = { ...gateway }
    Object.assign(gateway, server)
    const router = createRouter({ history: createMemoryHistory(), routes: [{ name: 'contacts', path: '/:contactId?', component: {} }] })
    const view = mountComponent(Box, { props: { number: '+1 202 555 0199' }, plugins: [i18n, router] })
    t.after(() => { view.unmount(); Object.assign(gateway, original); resetWorkspaceState() })
    await loadContactIndex()
    const field = () => findNodes(view.container, node => node.tag === 'input' && node.props.onInput).at(-1)
    for (const [typed, expected] of finds) {
      field().props.onInput({ target: { value: typed } })
      await flushView()
      const names = findNodes(view.container, isList).flatMap(list => findNodes(list, node => node.props.role === 'option'))
        .map(option => people.find(([name]) => textOf(option).includes(name))[0])
      // The search at the top lists the first four.
      const listed = box.includes('top') ? expected.slice(0, 4) : expected
      assert.deepEqual(names.sort(), [...listed].sort(), typed)
    }
  })
}

test('contacts: a search goes through everybody, also those the list has not loaded yet', async t => {
  const view = await mountListPage(t, 'contacts', {
    ...server, listContacts: async () => ({ items: contacts.slice(0, 1), meta: { limit: 1, has_more: true, next_cursor: 'next' } })
  })
  assert.deepEqual(view.names(), ['林示例'])
  await view.search('0154')
  assert.deepEqual(view.rows(), ['示例2+1 202 555 0154'])
  await view.search('nobody')
  assert.deepEqual(view.rows(), [])
  await view.search(' ')
  assert.deepEqual(view.names(), ['林示例'])
})

for (const page of ['contacts', 'calls', 'recordings']) {
  test(`${page}: other words show what they find from the top`, async t => {
    const view = await mountListPage(t, page, page === 'contacts' ? server : {})
    const [list] = view.nodes(node => hasClass(node, 'item-list'))
    list.scrollTop = 500
    await view.search('5')
    assert.equal(list.scrollTop, 0)
  })
}

test('contacts: many who are found are drawn as somebody scrolls to them, and counted and deleted all together', async t => {
  const many = Array.from({ length: 130 }, (_, index) => ({
    id: `many-${index}`, display_name: `Person ${String(index).padStart(3, '0')}`, revision: 1, preferred_line_id: '',
    phones: [{ number: '+1 202 555 0100', normalized_number: '+12025550100' }]
  })).reverse()
  const deleted = []
  const view = await mountListPage(t, 'contacts', {
    ...server, listContactIndex: async () => many, deleteContacts: async contacts => { deleted.push(...contacts) }
  })
  const drawn = () => [view.names().length, view.names().at(-1), view.count()]
  await view.search('person')
  assert.deepEqual(drawn(), [50, 'Person 049', '130'])
  await view.press('more')
  assert.deepEqual(drawn(), [100, 'Person 099', '130'])
  await view.press('more')
  assert.deepEqual(drawn(), [130, 'Person 129', '130'])
  assert.equal(view.nodes(node => node.tag === 'button' && textOf(node) === 'more').length, 0)

  await view.search('person 0')
  assert.deepEqual(drawn(), [50, 'Person 049', '100'], 'other words begin with the first ones')
  await view.press('Select')
  await view.press('Select all')
  await view.press('Delete')
  answerConfirmation(true)
  await flushView()
  assert.equal(deleted.length, 100)
})

test('contacts: whoever was found can be deleted, and is gone at once', async t => {
  let answers = true
  const deleted = []
  const view = await mountListPage(t, 'contacts', {
    ...server,
    listContacts: async () => ({ items: [], meta: { limit: 1, has_more: true, next_cursor: 'next' } }),
    listContactIndex: () => answers ? server.listContactIndex() : new Promise(() => {}),
    deleteContacts: async contacts => { deleted.push(...contacts) }
  })
  await view.search('示例')
  await view.press('Select')
  await view.click(view.names().indexOf('示例2'))
  answers = false
  await view.press('Delete')
  answerConfirmation(true)
  await flushView()
  assert.deepEqual(deleted, [{ id: 'contact-2', revision: 1 }])
  assert.deepEqual(view.names(), ['林示例'])
})
