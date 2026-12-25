import assert from 'node:assert/strict'
import test from 'node:test'
import { nextTick } from 'vue'
import { createMemoryHistory, createRouter } from 'vue-router'
import { gateway } from '../src/api/client.ts'
import { i18n } from '../src/i18n/index.ts'
import { inspectSession, login, refreshSession } from '../src/state/session.ts'
import { loadComponent, mountComponent, textOf } from './helpers/component-harness.mjs'

const signedOut = {
  authenticated: false, setup_required: false, setup_code_required: false, ios_pairing_enabled: false, language: 'auto'
}
const signedIn = language => ({
  authenticated: true, setup_required: false, setup_code_required: false, user_id: 'user-1', username: 'sam',
  role: 'admin', ios_pairing_enabled: true, allowed_line_ids: [], csrf_token: 'token', language
})

test('nobody signed in: the page speaks the language of the browser', async t => {
  const own = Object.getOwnPropertyDescriptor(globalThis, 'navigator')
  Object.defineProperty(globalThis, 'navigator', {
    configurable: true, value: { languages: ['zh-CN', 'en'], language: 'zh-CN' }
  })
  t.after(() => Object.defineProperty(globalThis, 'navigator', own))
  let session = signedOut
  t.mock.method(gateway, 'getSession', async () => session)
  t.mock.method(gateway, 'login', async () => session)

  await inspectSession()
  // Known before the first page is painted.
  assert.equal(i18n.global.locale.value, 'zh-CN')

  const router = createRouter({ history: createMemoryHistory(), routes: [{ name: 'login', path: '/', component: {} }] })
  await router.push('/')
  const page = mountComponent(
    await loadComponent(new URL('../src/views/LoginView.vue', import.meta.url)), { plugins: [router, i18n] }
  )
  t.after(page.unmount)
  assert.match(textOf(page.container), /用户名.*密码.*登录/)

  session = signedIn('ja-JP')
  await login('sam', 'password')
  assert.equal(i18n.global.locale.value, 'ja-JP')
  session = signedOut
  await refreshSession()
  await nextTick()
  assert.match(textOf(page.container), /用户名.*登录状态已失效，请重新登录/)
})
