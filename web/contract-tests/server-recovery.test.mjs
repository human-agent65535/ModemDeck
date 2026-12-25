import assert from 'node:assert/strict'
import { readdir, readFile } from 'node:fs/promises'
import test from 'node:test'
import { h } from 'vue'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { ApiError } from '../src/api/types.ts'
import { mountShell, noAnswer, settle } from './helpers/app-shell.mjs'
import { findNodes, hasClass, loadComponent, textOf } from './helpers/component-harness.mjs'
import { pages } from './helpers/pages.mjs'

const unreachable = "Can't reach ModemDeck. Check your connection and try again."
const disconnected = 'Disconnected from the server. What you see may be out of date.'
const all = [
  'getBootstrap', 'getUnreadSummary', 'listCalls', 'listThreads', 'listContacts', 'listContactIndex',
  'listDevices', 'listRecordings', 'getNetworkStatus', 'listProxies', 'getRecordingSettings', 'getAbout',
  'checkForUpdates', 'getDiagnostics'
]
const openHome = (t, options) => open(t, '/', { dashboard: pages['/'] }, options)

/** A page in the shell, over a server that leaves some requests without an answer for a while. */
async function open(t, path, pages, { missing, streamOpen = true, fail = noAnswer }) {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const demo = createFixtureGateway()
  const [device, ...others] = await demo.listDevices()
  // Only the list of devices knows a module that has no card.
  demo.listDevices = async () => [device, ...others, { ...device, imei: '860000000000017', sim_inserted: false }]
  demo.checkForUpdates = async () => ({
    status: 'up_to_date', current_version: 'v1.9.3', latest_version: 'v1.9.3', checked_at: '2026-12-25T00:00:00Z',
    apply_available: false, hardware_confirmation_required: false
  })
  const state = { missing: new Set(missing), asked: [], slow: undefined, fail }
  const server = Object.fromEntries(all.map(name => [name, async (...args) => {
    state.asked.push(name)
    await state.slow?.(name)
    return state.missing.has(name) ? state.fail() : demo[name](...args)
  }]))
  const shell = await mountShell(t, path, { streamOpen, ...server }, pages)
  await settle()
  // Long enough for a whole round of requests, one after the other.
  const seconds = async count => {
    t.mock.timers.tick(count * 1_000)
    for (let i = 0; i < 12; i += 1) await settle()
  }
  return {
    shell, state, seconds,
    back: () => state.missing.clear(),
    cards: () => shell.byClass('dashboard-summary-card').map(card => textOf(card).match(/^(—|[\d/]+)/)?.[0]),
    failures: () => shell.nodes(node => node.props?.role === 'alert' && !hasClass(node, 'server-notice')).map(textOf),
    rows: () => findNodes(shell.byClass('dashboard-activity-list')[0] || {}, node => hasClass(node, 'item-list')).length
  }
}

const orders = {
  'while the stream of events never broke': [true, async page => { page.back(); await page.seconds(3) }],
  'after the stream of events': [false, async page => {
    page.shell.stream().onOpen()
    await settle()
    await page.seconds(3)
    page.back()
    await page.seconds(3)
  }],
  'before the stream of events': [false, async page => {
    page.back()
    await page.seconds(3)
    await page.seconds(5)
    page.shell.stream().onOpen()
    await settle()
  }]
}
for (const [when, [streamOpen, recover]] of Object.entries(orders)) {
  test(`what got no answer loads by itself once the server is back, ${when}`, async t => {
    const page = await openHome(t, { missing: all, streamOpen })
    assert.equal(page.shell.notice, `${unreachable} Retry`)
    assert.deepEqual(page.cards(), ['—', '—', '—', '—'])
    assert.deepEqual(page.failures(), [])

    await recover(page)
    assert.equal(page.shell.notice, undefined)
    assert.ok(page.cards().every(card => /^\d/.test(card)), page.cards().join())
    assert.match(page.shell.title, /^\(\d+\) /)
    assert.equal(page.rows(), 1)
    assert.deepEqual(page.failures(), [])
  })
}

test('the shell says so until the page has caught up: no failure shows in between', async t => {
  const page = await openHome(t, { missing: all })
  page.back()
  let answer
  const slowly = new Promise(resolve => { answer = resolve })
  page.state.slow = name => ['getBootstrap', 'listContactIndex'].includes(name) ? undefined : slowly
  page.state.asked.length = 0
  await page.seconds(3)
  assert.equal(page.shell.notice, `${unreachable} Retry`)
  assert.deepEqual(page.failures(), [])
  for (const name of ['getUnreadSummary', 'listCalls', 'listThreads', 'listContacts', 'listDevices']) {
    assert.ok(page.state.asked.includes(name), `${name} does not wait for the others`)
  }
  answer()
  await page.seconds(0)
  assert.equal(page.shell.notice, undefined)
  assert.deepEqual(page.failures(), [])
  assert.equal(page.rows(), 1)
})

test('the shell stops saying so also while things keep changing on the server', async t => {
  const page = await openHome(t, { missing: all })
  page.back()
  let revision = 100
  page.state.slow = async () => {
    await new Promise(resolve => setImmediate(resolve))
    revision += 1
    page.shell.stream().onState({ epoch: 'busy', revision, data_revision: revision, observed_at: '2026-12-25T00:00:00Z' })
  }
  await page.seconds(3)
  assert.equal(page.shell.notice, undefined)
  assert.equal(page.rows(), 1)
})

test('one thing that stays without an answer does not keep the others away', async t => {
  const page = await openHome(t, { missing: all })
  page.state.missing = new Set(['listContactIndex'])
  await page.seconds(3)
  await page.seconds(3)
  assert.equal(page.shell.notice, undefined)
  assert.ok(page.cards().every(card => /^\d/.test(card)), page.cards().join())
  assert.equal(page.rows(), 1)
})

test('several parts without an answer are one failure of the server, said at the top', async t => {
  const page = await openHome(t, { missing: ['listCalls', 'listThreads', 'listContacts', 'getNetworkStatus'] })
  assert.equal(page.shell.notice, `${disconnected} Retry`)
  assert.deepEqual(page.failures(), [])
  await page.seconds(3)
  assert.equal(page.shell.notice, `${disconnected} Retry`)
  page.back()
  await page.seconds(3)
  assert.equal(page.shell.notice, undefined)
  assert.deepEqual(page.failures(), [])
  assert.equal(page.rows(), 1)
})

test('parts that the server answers with a failure of its own say so in their place', async t => {
  const page = await openHome(t, { missing: ['listCalls', 'listThreads', 'listContacts', 'getNetworkStatus'] })
  assert.equal(page.shell.notice, `${disconnected} Retry`)
  page.state.fail = async () => { throw new ApiError('database is locked', 500, 'internal_error') }
  await page.seconds(3)
  assert.equal(page.shell.notice, undefined)
  assert.equal(page.failures().length, 3, 'activity, contacts and traffic')
  assert.ok(page.failures().every(text => /ran into a problem/.test(text)), page.failures().join())
  page.state.asked.length = 0
  await page.seconds(10)
  assert.deepEqual(page.state.asked, [], 'and are not asked for again and again')
})

test('several parts that stay without an answer are asked for every few seconds, and the shell says so steadily', async t => {
  const missing = ['listCalls', 'listThreads', 'listContacts', 'getNetworkStatus']
  const page = await openHome(t, { missing })
  // Every answer takes a while.
  page.state.slow = () => new Promise(resolve => setImmediate(() => setImmediate(resolve)))
  page.state.asked.length = 0
  const said = new Set()
  for (let round = 0; round < 4; round += 1) {
    t.mock.timers.tick(3_000)
    for (let turn = 0; turn < 60; turn += 1) {
      await new Promise(resolve => setImmediate(resolve))
      said.add(page.shell.notice)
    }
  }
  assert.deepEqual([...said], [`${disconnected} Retry`])
  for (const name of missing) {
    const times = page.state.asked.filter(item => item === name).length
    assert.ok(times >= 4 && times <= 8, `${name}: ${times} times in four rounds`)
  }
})

test('a server that is gone is asked for one thing at a time', async t => {
  const page = await openHome(t, { missing: all, streamOpen: false })
  for (let round = 0; round < 3; round += 1) {
    page.state.asked.length = 0
    await page.seconds(3)
    assert.deepEqual(page.state.asked, ['getBootstrap'])
  }
})

test('a server that went after its first answer is asked for one thing at a time, in turn', async t => {
  const page = await openHome(t, { missing: all.slice(1), streamOpen: false })
  const rounds = []
  for (let round = 0; round < 3; round += 1) {
    page.state.asked.length = 0
    await page.seconds(3)
    rounds.push([...page.state.asked])
  }
  assert.deepEqual(rounds, [
    ['listContactIndex'], ['getUnreadSummary'], ['listCalls', 'listThreads', 'listContacts', 'listRecordings']
  ])
})

test('a single number without an answer comes by itself', async t => {
  const page = await openHome(t, { missing: ['getUnreadSummary'] })
  assert.equal(page.shell.notice, undefined)
  assert.deepEqual(page.cards().map(card => card === '—'), [true, true, false, false])
  await page.seconds(3)
  page.back()
  await page.seconds(3)
  assert.ok(page.cards().every(card => /^\d/.test(card)), page.cards().join())
  assert.match(page.shell.title, /^\(\d+\) /)
})

test('modules that only the list of devices knows come by themselves', async t => {
  const page = await openHome(t, { missing: ['listDevices'] })
  const [, , known] = page.cards()
  assert.equal(known, '2/2')
  page.back()
  await page.seconds(3)
  assert.equal(page.cards()[2], '2/3')
})

test('a part that took too long comes by itself', async t => {
  const page = await openHome(t, { missing: ['getNetworkStatus'], fail: async () => {
    const { timeout } = AbortSignal
    AbortSignal.timeout = () => AbortSignal.abort()
    try { return await noAnswer() } finally { AbortSignal.timeout = timeout }
  } })
  assert.equal(page.failures().length, 1)
  page.back()
  await page.seconds(3)
  assert.deepEqual(page.failures(), [])
})

test('a single part without an answer says so in its place, and comes by itself', async t => {
  const page = await openHome(t, { missing: ['getNetworkStatus'], streamOpen: false })
  assert.equal(page.shell.notice, undefined)
  assert.deepEqual(page.failures(), [`${unreachable}Retry`])
  page.shell.stream().onOpen()
  await settle()
  assert.equal(page.shell.notice, undefined)
  assert.deepEqual(page.failures(), [`${unreachable}Retry`])
  page.back()
  await page.seconds(3)
  assert.deepEqual(page.failures(), [])
})

class HTMLElement {}
const component = (name, components = {}) => loadComponent(new URL(`../src/components/${name}.vue`, import.meta.url), {
  components, globals: { document, window, HTMLElement, HTMLInputElement: HTMLElement, navigator: {} }
})
const parts = {
  './LoadFailure.vue': await component('LoadFailure'),
  './LineSelector.vue': await component('LineSelector', { './LineIdentity.vue': await component('LineIdentity') })
}
const [About, Diagnostics, Dialer] = await Promise.all(
  ['AboutSettingsPanel', 'DiagnosticsPanel', 'DialerPanel'].map(name => component(name, parts))
)
for (const [what, route, page] of [
  ['the version and the check for updates come', 'settings', About],
  ['the state of the system comes', 'settings', Diagnostics],
  ['the dialer beside the page comes', 'calls', { render: () => h(Dialer, { permanent: true, nonModal: true }) }]
]) {
  test(`${what} by itself, as if nothing had happened`, async t => {
    const view = { render: () => h('section', { class: 'page' }, h(page)) }
    const show = async (t, missing) => {
      const shell = await open(t, `/${route}`, { [route]: view }, { missing })
      return { ...shell, text: () => textOf(shell.shell.byClass('page')[0]).replace(/\d+:\d+(:\d+)?/g, 'T') }
    }
    let usual
    await t.test('usually', async t => { usual = (await show(t, [])).text() })
    await t.test('after the server was gone', async t => {
      const page = await show(t, all)
      assert.equal(page.shell.notice, `${unreachable} Retry`)
      assert.doesNotMatch(page.text(), /Can't reach|Retry|failed|Could not|No available|voice calls/i)
      page.back()
      await page.seconds(3)
      assert.equal(page.shell.notice, undefined)
      assert.equal(page.text(), usual)
    })
  })
}

test('the state of the system says in its place that it alone failed, and leaves the rest usable', async t => {
  const page = await open(t, '/settings', { settings: Diagnostics }, {
    missing: ['getDiagnostics'], fail: async () => { throw new ApiError('no data', 500, 'internal_error') }
  })
  const text = () => textOf(page.shell.byClass('route-stage')[0])
  assert.equal(page.shell.notice, undefined)
  assert.match(text(), /Unable to read diagnostics status.*Retry.*Fault recovery.*Runtime logs/s)
  page.back()
  await page.shell.press('Retry')
  assert.doesNotMatch(text(), /Unable to read diagnostics status/)
})

test('a server that fails altogether is asked again too, until it does not', async t => {
  const page = await openHome(t, {
    missing: all, fail: async () => { throw new ApiError('database is locked', 503, 'internal_error') }
  })
  assert.match(page.shell.notice, /ran into a problem/)
  await page.seconds(3)
  assert.match(page.shell.notice, /ran into a problem/)
  page.back()
  await page.seconds(3)
  assert.equal(page.shell.notice, undefined)
  assert.ok(page.cards().every(card => /^\d/.test(card)), page.cards().join())
  assert.deepEqual(page.failures(), [])
})

test('what somebody may not see is no failure of the server', async t => {
  const page = await openHome(t, {
    missing: ['listCalls', 'listContacts', 'getNetworkStatus'],
    fail: async () => { throw new ApiError('administrators only', 403, 'forbidden') }
  })
  const said = page.failures()
  assert.equal(said.length, 3)
  assert.ok(said.every(text => /access|permission/.test(text) && !/Retry/.test(text)), said.join())

  page.shell.stream().onError()
  await noAnswer().catch(() => {})
  await settle()
  assert.equal(page.shell.notice, undefined)
  await page.seconds(5.1)
  assert.equal(page.shell.notice, `${disconnected} Retry`)
  assert.deepEqual(page.failures(), said)

  page.state.asked.length = 0
  page.shell.stream().onOpen()
  await settle()
  await page.seconds(3)
  assert.equal(page.shell.notice, undefined)
  assert.deepEqual(page.failures(), said)
  assert.equal(page.state.asked.includes('getNetworkStatus'), false)
})

test('every place that can say that somebody has no access tells it apart from a failure', async () => {
  const folder = new URL('../src/', import.meta.url)
  const files = (await readdir(folder, { recursive: true })).filter(name => name.endsWith('.vue'))
  const uses = (await Promise.all(files.map(async name => {
    const text = await readFile(new URL(name, folder), 'utf8')
    return [...text.matchAll(/<LoadFailure\b[^>]*>/g)].map(([tag]) => `${name}: ${tag}`)
  }))).flat()
  assert.ok(uses.length > 10)
  assert.deepEqual(uses.filter(use => /'forbidden'/.test(use) && !/:forbidden=/.test(use)), [])
})
