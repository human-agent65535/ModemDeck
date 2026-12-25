import assert from 'node:assert/strict'
import test from 'node:test'
import { h, reactive } from 'vue'
import { gateway } from '../src/api/client.ts'
import { ApiError } from '../src/api/types.ts'
import { userErrorMessage } from '../src/utils/errorMessage.ts'
import { mountShell, request, settle } from './helpers/app-shell.mjs'
import { loadComponent, textOf } from './helpers/component-harness.mjs'

const unreachable = "Can't reach ModemDeck. Check your connection and try again."
const broken = 'ModemDeck ran into a problem. Try again in a moment.'
const disconnected = 'Disconnected from the server. What you see may be out of date.'
const gone = () => new Response('<html>502 Bad Gateway</html>', { status: 502, headers: { 'Content-Type': 'text/html' } })
const brokenOff = () => new Response(new ReadableStream({ start: body => body.error(new TypeError('terminated')) }))
const failure = () => Response.json({ code: 'internal_error', message: 'database is locked' }, { status: 500 })

const StatePanel = await loadComponent(new URL('../src/components/StatePanel.vue', import.meta.url))
/** A page with one thing on it that could not be loaded. */
function failingPage() {
  const state = reactive({ failed: true, retries: 0 })
  return { state, page: { render: () => h('section', { class: 'page' }, state.failed
    ? [h(StatePanel, { state: 'error', title: 'Could not load calls', retryable: true, onRetry: () => { state.retries += 1 } })]
    : 'calls') } }
}

test('an answer that is not from ModemDeck means that it cannot be reached', async t => {
  const { fetch } = globalThis
  t.after(() => { globalThis.fetch = fetch })
  for (const [answer, text] of [
    [() => { throw new TypeError('Failed to fetch') }, unreachable], [gone, unreachable], [brokenOff, unreachable],
    [failure, broken]
  ]) {
    globalThis.fetch = async () => answer()
    await assert.rejects(gateway.getAbout(), error => {
      assert.equal(userErrorMessage(error, 'fallback'), text)
      return true
    })
  }
})

test('an open page says after five seconds without the server that it may be out of date', async t => {
  const shell = await mountShell(t, '/calls')
  await shell.dataChanged()
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const pass = async milliseconds => { t.mock.timers.tick(milliseconds); await settle() }

  // The stream of events breaks now and then and is back at once.
  shell.stream().onError()
  await pass(4_000)
  shell.stream().onOpen()
  await pass(10_000)
  assert.equal(shell.notice, undefined)

  shell.stream().onError()
  await pass(3_000)
  shell.stream().onError()
  await pass(1_900)
  assert.equal(shell.notice, undefined)
  await pass(200)
  assert.equal(shell.notice, `${disconnected} Retry`)
  shell.stream().onOpen()
  await settle()
  assert.equal(shell.notice, undefined)

  // Trying again does not wait for the next turn of the stream.
  shell.stream().onError()
  await pass(5_100)
  await shell.press('Retry')
  assert.equal(shell.notice, undefined)
})

test('a request that fails in the background is no news by itself', async t => {
  const shell = await mountShell(t, '/calls', {}, { calls: failingPage().page })
  await shell.router.push('/messages')
  await request()
  assert.equal(shell.notice, undefined)
})

test('what cannot be loaded while the server is gone is said once, at the top and at once', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const { state, page } = failingPage()
  state.failed = false
  const shell = await mountShell(t, '/calls', {}, { calls: page })
  shell.stream().onError()
  await request(gone())
  state.failed = true
  await settle()
  assert.equal(shell.notice, `${disconnected} Retry`)
  assert.equal(textOf(shell.byClass('page')[0]), '')
  assert.equal(state.retries, 0)

  shell.stream().onOpen()
  t.mock.timers.tick(3_000)
  await settle(); await settle()
  assert.equal(shell.notice, undefined)
  assert.equal(state.retries, 1)
})

test('what shows only after the server is back that it could not be loaded, still loads by itself', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const { state, page } = failingPage()
  state.failed = false
  const shell = await mountShell(t, '/calls', {}, { calls: page })
  shell.stream().onError()
  t.mock.timers.tick(5_100)
  await settle()
  assert.equal(shell.notice, `${disconnected} Retry`)
  await request(gone())
  shell.stream().onOpen()
  await settle()
  // A skeleton keeps its place for a moment.
  state.failed = true
  await settle()
  t.mock.timers.tick(3_000)
  await settle(); await settle()
  assert.equal(shell.notice, undefined)
  assert.equal(state.retries, 1)
})

test('a failure of one thing is said where it happened', async t => {
  const { state, page } = failingPage()
  const shell = await mountShell(t, '/calls', {}, { calls: page })
  await request(failure())
  assert.equal(shell.notice, undefined)
  assert.match(textOf(shell.byClass('page')[0]), /Could not load calls.*Retry/)
  await shell.press('Retry')
  assert.equal(state.retries, 1)
})

test('a server that fails altogether is said once, at the top, until trying again has worked', async t => {
  const { state, page } = failingPage()
  let answer = () => { throw new ApiError('database is locked', 500, 'internal_error') }
  const shell = await mountShell(t, '/calls', { getBootstrap: async () => answer() }, { calls: page })
  assert.equal(shell.notice, `${broken} Retry`)
  assert.equal(textOf(shell.byClass('page')[0]), '')

  let finish
  answer = () => new Promise(resolve => { finish = resolve })
  await shell.press('Retry')
  assert.match(shell.notice, new RegExp(broken))
  assert.equal(textOf(shell.byClass('page')[0]), '')
  finish(await shell.demo.getBootstrap())
  await settle()
  assert.equal(shell.notice, undefined)
  assert.equal(state.retries, 1)
})
