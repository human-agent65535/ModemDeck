import assert from 'node:assert/strict'
import test from 'node:test'
import { nextTick } from 'vue'
import { createMemoryHistory, createRouter } from 'vue-router'
import { i18n } from '../src/i18n/index.ts'
import { refreshSession } from '../src/state/session.ts'
import { findNodes, loadComponent, mountComponent } from './helpers/component-harness.mjs'

const json = (status, body) => new Response(JSON.stringify(body), {
  status, headers: { 'Content-Type': 'application/json' }
})

// Fills in the sign-in page, or the first setup, and returns what it says after the server's refusal.
async function refusedSignIn(t, code, setupRequired = false) {
  // Text fields ask the page which of them has focus.
  const page = { document: { activeElement: null, documentElement: {} }, Document: class {}, ShadowRoot: class {} }
  const previous = { fetch: globalThis.fetch, document: undefined, Document: undefined, ShadowRoot: undefined }
  Object.assign(globalThis, page)
  t.after(() => Object.assign(globalThis, previous))
  globalThis.fetch = async (_path, init) => init.method === 'POST'
    ? json(429, { code, message: 'Text for developers' })
    : json(200, {
        authenticated: false, setup_required: setupRequired, setup_code_required: false,
        ios_pairing_enabled: false, language: 'en-US'
      })
  await refreshSession()

  const LoginView = await loadComponent(new URL('../src/views/LoginView.vue', import.meta.url))
  const router = createRouter({ history: createMemoryHistory(), routes: [{ path: '/', component: LoginView }] })
  const { container, unmount } = mountComponent(LoginView, { plugins: [i18n, router] })
  t.after(unmount)
  for (const input of findNodes(container, node => node.tag === 'input')) {
    input.value = 'long enough'
    input.dispatchEvent({ type: 'input', target: input })
  }
  findNodes(container, node => node.tag === 'form')[0].props.onSubmit({ preventDefault() {} })
  await new Promise(resolve => setTimeout(resolve, 5))
  await nextTick()
  return findNodes(container, node => node.props?.role === 'alert').map(node => node.text)
}

test('too many attempts say so, and that one minute is long enough to wait', async t => {
  const expected = ['Too many attempts. Wait a minute, then try again.']
  assert.deepEqual(await refusedSignIn(t, 'login_rate_limited'), expected)
  assert.deepEqual(await refusedSignIn(t, 'login_rate_limited', true), expected)
})

test('a sign-in or a setup that meets others being checked is asked to try again', async t => {
  const expected = ['ModemDeck is busy right now. Try again in a few seconds.']
  assert.deepEqual(await refusedSignIn(t, 'login_busy'), expected)
  assert.deepEqual(await refusedSignIn(t, 'setup_busy', true), expected)
})
