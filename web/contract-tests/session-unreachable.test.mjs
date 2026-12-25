import assert from 'node:assert/strict'
import test from 'node:test'
import { gateway } from '../src/api/client.ts'
import { ApiError } from '../src/api/types.ts'
import { i18n } from '../src/i18n/index.ts'
import { ensureSession, inspectSession, sessionState } from '../src/state/session.ts'
import { findNodes, loadComponent, mountComponent, textOf } from './helpers/component-harness.mjs'

test('without an answer nobody is signed out: what somebody opened waits for the server', async t => {
  let answer = () => { throw new ApiError('bad gateway', 502, 'network') }
  let asked = 0
  t.mock.method(gateway, 'getSession', async () => { asked += 1; return answer() })
  const wait = () => new Promise(resolve => setImmediate(resolve))

  const opened = ensureSession()
  assert.equal(await Promise.race([opened, wait()]), undefined)
  assert.equal(sessionState.status, 'unavailable')
  assert.equal(asked, 1)

  answer = () => ({
    authenticated: true, setup_required: false, setup_code_required: false, user_id: 'user-1', username: 'sam',
    role: 'admin', ios_pairing_enabled: true, allowed_line_ids: [], csrf_token: 'token', language: 'en-US'
  })
  await inspectSession()
  assert.equal(await opened, true)
  assert.equal(sessionState.status, 'authenticated')
})

test('the page that says so asks again every few seconds, and at once when told to', async t => {
  let asked = 0
  t.mock.method(gateway, 'getSession', async () => { asked += 1; throw new ApiError('bad gateway', 502, 'network') })
  t.mock.timers.enable({ apis: ['setInterval'] })
  const page = mountComponent(
    await loadComponent(new URL('../src/components/ServerUnreachable.vue', import.meta.url), {
      globals: { setInterval, clearInterval }
    }),
    { plugins: [i18n] }
  )
  t.after(page.unmount)
  assert.match(textOf(page.container), /Can’t reach the server.*continues by itself.*Retry/)
  assert.equal(findNodes(page.container, node => node.tag === 'input').length, 0)

  const answered = () => new Promise(resolve => setImmediate(resolve))
  t.mock.timers.tick(3_000)
  await answered()
  assert.equal(asked, 1)
  await findNodes(page.container, node => node.tag === 'button')[0].props.onClick({})
  assert.equal(asked, 2)
  page.unmount()
  t.mock.timers.tick(30_000)
  assert.equal(asked, 2)
})
