import assert from 'node:assert/strict'
import test from 'node:test'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { ApiError } from '../src/api/types.ts'
import { settle } from './helpers/app-shell.mjs'
import { mountPage } from './helpers/pages.mjs'

const down = async () => { throw new ApiError('database is locked', 503, 'internal_error') }
const everything = Object.fromEntries([
  'getBootstrap', 'getUnreadSummary', 'listCalls', 'listThreads', 'listContacts', 'listDevices', 'listRecordings',
  'getNetworkStatus', 'listProxies'
].map(name => [name, down]))
const broken = 'ModemDeck ran into a problem. Try again in a moment.'

test('the numbers of the home page have their places while they load, and come one by one', async t => {
  let answer
  const page = await mountPage(t, '/', { getUnreadSummary: () => new Promise(resolve => { answer = resolve }) })
  assert.deepEqual(page.cards(), ['Unread messages', 'New missed calls', '2/2Online modems', '0Calls today'])
  answer({ messages: 4, missed_calls: 1 })
  await settle()
  assert.deepEqual(page.cards().slice(0, 2), ['4Unread messages', '1New missed calls'])
})

test('numbers that could not be loaded are not shown as none', async t => {
  const known = await mountPage(t, '/', {})
  assert.ok(known.cards().every(card => /^\d/.test(card)), known.cards().join())
  const page = await mountPage(t, '/', everything)
  assert.deepEqual(page.cards(), ['—Unread messages', '—New missed calls', '—Online modems', '—Calls today'])
  assert.doesNotMatch(page.text(), /0/)
})

test('while the whole server fails the home page leaves it to the shell to say so', async t => {
  const page = await mountPage(t, '/', everything)
  assert.deepEqual(page.failures(), [])
  assert.doesNotMatch(page.text(), new RegExp(`${broken}|Retry|No recent activity|No favorite`))
})

test('one thing that fails is said in its place, a common reason once', async t => {
  const page = await mountPage(t, '/', { listContacts: down })
  assert.equal(page.failures().length, 1)
  assert.match(page.failures()[0], new RegExp(`^${broken}.*Retry$`))

  const list = await mountPage(t, '/', { listCalls: down, listThreads: down })
  assert.equal(list.failures().length, 1)
  assert.equal(list.failures()[0].split(broken).length, 2)
  assert.deepEqual(list.cards().slice(0, 2).map(card => /^\d/.test(card)), [true, true])
  assert.match(list.cards()[3], /^—/)
})

test('recordings that could not be loaded are not called none, and come after trying again', async t => {
  let failing = true
  const demo = createFixtureGateway()
  const page = await mountPage(t, '/recordings', {
    listRecordings: async query => failing ? down() : demo.listRecordings(query)
  })
  assert.match(page.text(), /Unable to load recordings/)
  assert.doesNotMatch(page.text(), /No call recordings yet/)
  failing = false
  await page.press('Retry')
  assert.doesNotMatch(page.text(), /Unable to load recordings|No call recordings yet/)
})
