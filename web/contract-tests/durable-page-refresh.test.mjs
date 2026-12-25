import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import test from 'node:test'
import { effectScope } from 'vue'

import { gateway } from '../src/api/client.ts'
import { useDurablePageRefresh } from '../src/composables/useDurablePageRefresh.ts'
import { useListArrivals } from '../src/composables/useListArrivals.ts'
import {
  contactsResource,
  loadContacts,
  refreshContacts,
  resetWorkspaceState
} from '../src/state/workspace.ts'

const contactPage = items => ({
  items,
  meta: { limit: 50, next_cursor: '', has_more: false }
})

function visibilityFixture(initial = 'visible') {
  let listener
  return {
    target: {
      visibilityState: initial,
      addEventListener(type, current) {
        if (type === 'visibilitychange') listener = current
      },
      removeEventListener(type, current) {
        if (type === 'visibilitychange' && listener === current) listener = undefined
      }
    },
    change(value) {
      this.target.visibilityState = value
      listener?.()
    },
    listener: () => listener
  }
}

test('background collection refresh preserves ready state and arrival baselines', async () => {
  const originalListContacts = gateway.listContacts
  const initial = { id: 'contact-1', display_name: 'One', phones: [] }
  const incoming = { id: 'contact-2', display_name: 'Two', phones: [] }
  let releaseRefresh

  try {
    resetWorkspaceState()
    gateway.listContacts = async () => contactPage([initial])
    await loadContacts()

    const scope = effectScope()
    const arrivals = scope.run(() =>
      useListArrivals(
        () => ({
          items: contactsResource.data,
          ready: contactsResource.status === 'ready'
        }),
        contact => contact.id
      )
    )

    gateway.listContacts = () => new Promise(resolve => {
      releaseRefresh = resolve
    })
    const refresh = refreshContacts()

    assert.equal(contactsResource.status, 'ready')
    assert.deepEqual(contactsResource.data.map(contact => contact.id), ['contact-1'])

    releaseRefresh(contactPage([incoming, initial]))
    await refresh

    assert.equal(contactsResource.status, 'ready')
    assert.equal(arrivals.isArriving('contact-2'), true)
    scope.stop()
  } finally {
    gateway.listContacts = originalListContacts
    resetWorkspaceState()
  }
})

test('hidden pages revalidate only missed durable work on foreground resume', async () => {
  const visibility = visibilityFixture()
  const scope = effectScope()
  let refreshes = 0
  const durable = scope.run(() =>
    useDurablePageRefresh(
      () => {
        refreshes += 1
      },
      { documentTarget: visibility.target }
    )
  )

  visibility.change('hidden')
  visibility.change('visible')
  await Promise.resolve()
  assert.equal(refreshes, 0)

  visibility.change('hidden')
  await durable.request()
  assert.equal(refreshes, 0)

  visibility.change('visible')
  await Promise.resolve()
  assert.equal(refreshes, 1)

  scope.stop()
  assert.equal(visibility.listener(), undefined)
})

test('whoever asks for a refresh waits for theirs, not for all that are asked for meanwhile', async () => {
  const passes = []
  const over = []
  const turn = () => new Promise(resolve => setImmediate(resolve))
  const scope = effectScope()
  const durable = scope.run(() => useDurablePageRefresh(
    () => new Promise(resolve => passes.push(resolve)), { documentTarget: visibilityFixture().target }
  ))
  const ask = name => { void durable.request().then(() => over.push(name)) }
  ask('first'); ask('second'); ask('third')
  await turn()
  assert.equal(passes.length, 1, 'one at a time')
  passes[0]()
  await turn()
  assert.deepEqual(over, ['first'])
  assert.equal(passes.length, 2, 'what was asked for meanwhile shares the next one')
  ask('fourth')
  passes[1]()
  await turn()
  assert.deepEqual(over, ['first', 'second', 'third'])
  passes[2]()
  await turn()
  assert.deepEqual(over, ['first', 'second', 'third', 'fourth'])
  assert.equal(passes.length, 3)
  scope.stop()
})

test('each durable page declares only its persisted list dependencies', async () => {
  const sources = Object.fromEntries(
    await Promise.all(
      ['Dashboard', 'Contacts', 'Messages', 'Calls', 'Recordings'].map(
        async name => [
          name,
          await readFile(
            new URL(`../src/views/${name}View.vue`, import.meta.url),
            'utf8'
          )
        ]
      )
    )
  )

  for (const source of Object.values(sources)) {
    assert.match(source, /useDurablePageRefresh/)
  }
  assert.match(
    sources.Dashboard,
    /useDurablePageRefresh\([\s\S]*?refreshCalls\(\)[\s\S]*?refreshThreads\(\)[\s\S]*?refreshContacts\(\)[\s\S]*?refreshRecordingWorkspace\(false\)/
  )
  assert.match(sources.Contacts, /useDurablePageRefresh\(\(\) => refreshContacts\(\)/)
  const shell = await readFile(new URL('../src/components/AppShell.vue', import.meta.url), 'utf8')
  assert.match(shell, /useContactIndexRefresh\(\)/)
  assert.match(
    sources.Messages,
    /useDurablePageRefresh\([\s\S]*?refreshMessageWorkspace\(selectedKey\.value\)/
  )
  assert.match(
    sources.Calls,
    /useDurablePageRefresh\([\s\S]*?refreshCalls\(\)[\s\S]*?refreshRecordingWorkspace\(false\)/
  )
  assert.match(
    sources.Recordings,
    /useDurablePageRefresh\([\s\S]*?refreshRecordingEntries\(search\.value\)/
  )
})
