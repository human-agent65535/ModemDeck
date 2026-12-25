import assert from 'node:assert/strict'
import test from 'node:test'
import { h } from 'vue'
import { gateway } from '../src/api/client.ts'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { ApiError } from '../src/api/types.ts'
import { messageThreadRoute } from '../src/router/messageRoute.ts'
import { answerConfirmation } from '../src/state/confirmation.ts'
import { feedbackState } from '../src/state/feedback.ts'
import { mountShell, settle } from './helpers/app-shell.mjs'
import { loadComponent, renderAllSlots } from './helpers/component-harness.mjs'

// What somebody does with an entry, from the header of its page and from the list. On a phone only one of
// the two is on the screen, and the home page has the pages of messages and calls without their list.
const source = path => new URL(`../src/${path}.vue`, import.meta.url)
const swipes = {
  inheritAttrs: false,
  props: { canRead: Boolean, readLabel: String },
  setup: (props, { attrs, slots }) => () => h('div', [
    props.canRead && h('button', { onClick: attrs.onRead }, `Swipe: ${props.readLabel}`), slots.default?.()
  ])
}
const components = {
  '../components/SwipeActionRow.vue': swipes,
  '../components/workspace/FavoriteActionButton.vue': await loadComponent(source('components/workspace/FavoriteActionButton')),
  '../components/workspace/WorkspaceDetailActions.vue': renderAllSlots,
  '../components/workspace/WorkspaceDetailHeader.vue': renderAllSlots,
  '../components/workspace/WorkspaceMasterDetail.vue': renderAllSlots
}
const globals = { window: globalThis.window, document: globalThis.document }
const view = name => loadComponent(source(`views/${name}View`), { components, globals })
const views = {
  dashboard: await view('Dashboard'), messages: await view('Messages'), calls: await view('Calls'),
  contacts: await view('Contacts'), recordings: await view('Recordings')
}
const why = 'ModemDeck ran into a problem. Try again in a moment.'

// The demo server would keep a change for the tests that follow.
const taken = {
  updateContact: async (_id, input) => ({ ...contact, ...input })
}

async function open(t, path, request) {
  const shell = await mountShell(t, path, {}, views)
  await settle(); await settle()
  return {
    /** Does something twice, the first time while the server is out of order, and returns what was said each time. */
    async twice(label, confirmed) {
      const said = []
      for (const broken of [true, false]) {
        gateway[request] = broken
          ? async () => { throw new ApiError('bad gateway', 502) }
          : taken[request] || (async () => {})
        const pressing = shell.press(label)
        await settle()
        if (confirmed) answerConfirmation(true)
        await pressing; await settle()
        said.push(feedbackState.items.map(item => item.message))
      }
      return said
    }
  }
}

const demo = createFixtureGateway()
const [{ items: [thread] }, { items: [missed] }, { items: [contact] }, { items: [recording] }] = await Promise.all([
  demo.listThreads(), demo.listCalls('missed'), demo.listContacts(), demo.listRecordings()
])
// Paths are made when they are needed: signing out ends the references to conversations.
const entries = {
  messages: {
    path: () => messageThreadRoute(thread.key), request: 'updateMessageThreads', favorite: 'Remove favorite',
    remove: 'Delete conversation', failure: 'Unable to delete the message conversation'
  },
  calls: {
    path: () => `/calls?selected=${missed.id}`, request: 'updateCalls', favorite: 'Favorite',
    remove: 'Delete call', failure: 'Unable to delete call history'
  },
  recordings: {
    path: () => `/recordings?selected=${recording.id}`, request: 'updateRecordings', favorite: 'Remove favorite',
    remove: 'Delete recording', failure: 'Unable to delete the recording'
  },
  contacts: {
    path: () => `/contacts/${contact.id}`, request: 'deleteContacts', favorite: 'Remove from favorites',
    remove: 'Delete contact', failure: 'Unable to delete contact'
  }
}
for (const [page, { path, request, favorite, remove, failure }] of Object.entries(entries)) {
  test(`what cannot be deleted from its page is told in a notice, until it is: ${page}`, async t => {
    const { twice } = await open(t, path(), request)
    assert.deepEqual(await twice(remove, true), [[`${failure} · ${why}`], []])
  })

  test(`a favorite that cannot be saved from its page is told in a notice, until it is: ${page}`, async t => {
    const { twice } = await open(t, path(), page === 'contacts' ? 'updateContact' : request)
    assert.deepEqual(await twice(favorite), [[`Unable to save favorite status · ${why}`], []])
  })
}

for (const [page, request] of [['messages', 'updateMessageThreads'], ['calls', 'updateCalls'], ['dashboard', 'updateMessageThreads']]) {
  test(`what cannot be marked as unread in the list is told in a notice, until it is: ${page}`, async t => {
    const { twice } = await open(t, page === 'dashboard' ? '/' : `/${page}`, request)
    assert.deepEqual(await twice('Swipe: Mark unread'), [[`Mark unread · ${why}`], []])
  })
}

test('a proxy that cannot be switched off is told in a notice, until it is, and its switch shows how it is', async t => {
  const Traffic = await loadComponent(source('views/TrafficView'), {
    components: { '../components/ProxyCard.vue': await loadComponent(source('components/ProxyCard')) }
  })
  const shell = await mountShell(t, '/traffic', {}, { traffic: Traffic })
  await settle(); await settle()
  const { updateProxy } = gateway
  const [control] = shell.nodes(node => node.props?.role === 'switch' && node.props.checked)
  const switchOff = async () => {
    // As the browser leaves it.
    const target = { checked: false }
    control.props.onChange({ target })
    await settle(); await settle()
    return [target.checked, control.props.checked, feedbackState.items.map(item => item.message)]
  }
  gateway.updateProxy = async () => { throw new ApiError('bad gateway', 502) }
  assert.deepEqual(await switchOff(), [true, true, [`Unable to switch the proxy · ${why}`]])
  gateway.updateProxy = updateProxy
  assert.deepEqual((await switchOff()).slice(1), [false, []])
})
