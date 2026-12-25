import assert from 'node:assert/strict'
import test from 'node:test'
import { nextTick, toRaw } from 'vue'
import { createMemoryHistory, createRouter } from 'vue-router'
import { gateway } from '../src/api/client.ts'
import { i18n } from '../src/i18n/index.ts'
import { callsResource, resetWorkspaceState } from '../src/state/workspace.ts'
import { createTestNode, findNodes, hasClass, loadComponent, mountComponent, textOf } from './helpers/component-harness.mjs'

const component = (name, options) => loadComponent(new URL(`../src/components/${name}.vue`, import.meta.url), options)
const document = { addEventListener() {}, removeEventListener() {} }
const GlobalSearch = await component('GlobalSearch', {
  globals: { document, window: document },
  components: { './SearchField.vue': await component('SearchField') }
})
const line_id = 'line-1'
const at = '2026-10-17T00:00:00Z'
const contact = (id, display_name, number) => ({
  id, display_name, revision: 1, preferred_line_id: '', phones: [{ number, normalized_number: number }]
})
const server = {
  listContactIndex: async () => [contact('ann', 'Ann Lee', '+12025550101'), contact('bea', 'Bea Lee', '+12025550102')],
  listThreads: async () => ({ items: [{
    key: 'thread-ann', line_id, peer: '+12025550101', contact_name: 'Ann Lee', last_content: 'See you', last_type: 1,
    last_message_id: '1', last_timestamp: at, unread_count: 0, marked_unread: false, favorite: false
  }], meta: { limit: 100, has_more: false, next_cursor: '' } }),
  listCalls: async () => ({ items: [{
    id: 'call-bea', line_id, direction: 'incoming', remote_number: '+12025550102', display_name: 'Bea Lee', started_at: at,
    duration_seconds: 5, missed: false, read: true, favorite: false, has_recordings: false
  }], meta: { limit: 100, has_more: false, next_cursor: '' } })
}

async function settle() {
  await new Promise(resolve => setImmediate(resolve))
  await nextTick()
}

/** As in a browser, what happens in a node reaches everything around it. */
function happens(node, name, event = {}) {
  for (let at = toRaw(node); at; at = toRaw(at.parent)) at.props?.[`on${name}`]?.({ target: node, ...event })
}

async function openSearch(t) {
  resetWorkspaceState()
  const original = { ...gateway }
  Object.assign(gateway, server)
  const router = createRouter({ history: createMemoryHistory(), routes: [
    ['home', '/'], ['contacts', '/contacts/:contactId?'], ['messages', '/messages/:threadRef?'], ['calls', '/calls']
  ].map(([name, path]) => ({ name, path, component: {} })) })
  await router.push('/')
  const opened = []
  const view = mountComponent(GlobalSearch, { props: { onOpened: () => opened.push(true) }, plugins: [i18n, router] })
  t.after(() => { view.unmount(); Object.assign(gateway, original); resetWorkspaceState() })
  const nodes = predicate => findNodes(view.container, predicate)
  const [field] = nodes(node => node.tag === 'input')
  const [root] = nodes(node => hasClass(node, 'global-search'))
  root.querySelector = selector => selector === 'input' ? field : null
  const options = () => nodes(node => node.props.role === 'option')
  let returned = 0
  field.focus = () => { returned += 1 }
  const focus = () => { happens(field, 'Focusin'); field.props.onFocus?.({ target: field }) }
  focus()
  await settle()
  return {
    router, field, options, opened,
    /** The button that clears the text, and the panel with the results. */
    clear: () => nodes(node => node.tag === 'button' && node.props['aria-label'] === i18n.global.t('common.clearSearch'))[0],
    results: () => nodes(node => hasClass(node, 'global-search__panel'))[0],
    /** How often the focus was put back into the field. */
    get returned() { return returned },
    /** What the panel below the field says, if it is open. */
    panel: () => nodes(node => hasClass(node, 'global-search__panel')).map(textOf)[0],
    async type(value) { field.props.onInput({ target: { value } }); await settle() },
    async press(key, event = {}, node = field) {
      let used = false
      happens(node, 'Keydown', { key, preventDefault() { used = true }, stopPropagation() {}, ...event })
      await settle()
      return used
    },
    async focusMovesTo(target) {
      happens(field, 'Focusout', { relatedTarget: target })
      if (target) happens(target, 'Focusin')
      await settle()
    },
    async comeBack() { focus(); await settle() },
    /** The result that is marked on the screen, and the one a screen reader reads out. */
    chosen: () => options().filter(node => hasClass(node, 'is-active')).map(textOf),
    readOut: () => options().filter(node => node.props.id === field.props['aria-activedescendant'])
      .map(node => `${textOf(node)}${node.props['aria-selected'] ? '' : ' (not selected)'}`)
  }
}

test('the search says nothing before something is typed', async t => {
  const search = await openSearch(t)
  assert.equal(search.panel(), undefined)
  assert.equal(search.field.props['aria-expanded'], false)

  await search.type('  ')
  assert.equal(search.panel(), undefined)

  await search.type('lee')
  assert.match(search.panel(), /Ann Lee.*Bea Lee.*Ann Lee.*Bea Lee/)
  assert.equal(search.field.props['aria-expanded'], true)

  await search.type('nobody')
  assert.equal(search.panel().trim(), i18n.global.t('shell.noSearchResults'))
})

test('the results go when the focus leaves the search, and come back with it', async t => {
  const search = await openSearch(t)
  await search.type('lee')
  // Its own button to clear the field belongs to the search.
  await search.focusMovesTo(search.field)
  assert.ok(search.panel())

  for (const elsewhere of [createTestNode({ tag: 'button' }), null]) {
    await search.focusMovesTo(elsewhere)
    assert.equal(search.panel(), undefined)
    await search.comeBack()
    assert.ok(search.panel())
  }

  assert.equal(await search.press('Escape'), true)
  assert.equal(search.panel(), undefined)
  assert.equal(await search.press('Escape'), false, 'without results Escape is left to others')
  await search.press('ArrowDown')
  assert.ok(search.panel())
  await search.press('Escape')
  await search.type('ann')
  assert.ok(search.panel())
})

test('Escape closes the results from the button that clears the text too, which leads back to the field', async t => {
  const search = await openSearch(t)
  await search.type('lee')
  assert.equal(await search.press('Escape', {}, search.clear()), true)
  assert.equal(search.panel(), undefined)
  assert.equal(search.field.props.value, 'lee')
  // Enter there clears, and does not open a result.
  await search.comeBack()
  assert.equal(await search.press('Enter', {}, search.clear()), false)
  assert.equal(search.router.currentRoute.value.path, '/')

  search.clear().props.onClick()
  await settle()
  assert.equal(search.field.props.value, '')
  assert.equal(search.returned, 1)
})

test('results that were closed stay closed on the way to the button that clears the text', async t => {
  const search = await openSearch(t)
  await search.type('lee')
  await search.press('Escape')
  await search.focusMovesTo(search.clear())
  assert.equal(search.panel(), undefined)
})

test('the results stay while somebody drags their scroll bar, and the field stays in use', async t => {
  const search = await openSearch(t)
  await search.type('lee')
  const results = search.results()
  // Some browsers do not scroll when the press is refused; the focus goes to the panel instead.
  happens(results, 'Mousedown', { preventDefault() { assert.fail('the press is refused') } })
  assert.equal(results.props.tabindex, '-1')
  await search.focusMovesTo(results)
  assert.ok(search.panel())
  assert.equal(search.returned, 1)
})

test('one result stays marked when there are fewer than before', async t => {
  const search = await openSearch(t)
  await search.type('lee')
  await search.press('ArrowUp')
  assert.match(search.chosen()[0], /^Bea Lee(?!\+)/)
  callsResource.data = []
  await settle()
  assert.match(search.chosen()[0], /See you/)
  assert.deepEqual(search.readOut(), search.chosen())
  await search.press('Enter')
  assert.equal(search.router.currentRoute.value.name, 'messages')
})

test('the arrow keys walk through all results and Enter opens the one that is marked', async t => {
  const search = await openSearch(t)
  await search.type('lee')
  const walk = async (key, texts) => {
    for (const text of texts) {
      assert.match(search.chosen().join(), text)
      assert.equal(search.chosen().length, 1)
      assert.deepEqual(search.readOut(), search.chosen())
      assert.equal(await search.press(key), true)
    }
  }
  await walk('ArrowDown', [/^Ann Lee\+1/, /^Bea Lee\+1/, /See you/, /Bea Lee/])
  await walk('ArrowUp', [/^Ann Lee\+1/, /^Bea Lee(?!\+)/])
  assert.match(search.chosen()[0], /See you/)

  // The key that ends typing with an input method opens nothing. In Safari it comes after the end.
  for (const ending of [{ isComposing: true }, { isComposing: false, keyCode: 229 }]) {
    await search.press('Enter', ending)
    assert.equal(search.router.currentRoute.value.path, '/')
  }

  await search.press('Enter')
  assert.equal(search.router.currentRoute.value.name, 'messages')
  assert.equal(search.panel(), undefined)
  assert.equal(search.field.props.value, '')
  assert.equal(search.opened.length, 1)
})

test('typing on starts again at the first result, and Enter without one does nothing', async t => {
  const search = await openSearch(t)
  await search.type('lee')
  await search.press('ArrowDown')
  await search.type('bea')
  assert.match(search.chosen()[0], /^Bea Lee\+1/)
  await search.type('nobody')
  await search.press('Enter')
  assert.equal(search.router.currentRoute.value.path, '/')

  await search.type('bea')
  const [, call] = search.options()
  call.props.onPointermove()
  await settle()
  assert.deepEqual(search.readOut(), search.chosen())
  await call.props.onClick()
  await settle()
  assert.equal(search.router.currentRoute.value.fullPath, '/calls?selected=call-bea')
})
