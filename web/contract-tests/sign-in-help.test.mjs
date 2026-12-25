import assert from 'node:assert/strict'
import test from 'node:test'
import { createMemoryHistory, createRouter } from 'vue-router'
import { gateway } from '../src/api/client.ts'
import { i18n } from '../src/i18n/index.ts'
import { inspectSession } from '../src/state/session.ts'
import { findNodes, loadComponent, mountComponent, textOf } from './helpers/component-harness.mjs'

const Login = await loadComponent(new URL('../src/views/LoginView.vue', import.meta.url))

async function open(t, setup) {
  t.mock.method(gateway, 'getSession', async () => ({
    authenticated: false, setup_required: setup, setup_code_required: setup, ios_pairing_enabled: false, language: 'en-US'
  }))
  await inspectSession()
  const router = createRouter({ history: createMemoryHistory(), routes: [{ name: 'login', path: '/', component: {} }] })
  await router.push('/')
  const page = mountComponent(Login, { plugins: [router, i18n] })
  t.after(page.unmount)
  const all = tag => findNodes(page.container, node => node.tag === tag)
  return {
    text: textOf(page.container).replace(/\s+/g, ' '),
    commands: all('code').map(textOf),
    startsAt: all('input').filter(input => input.props.autofocus !== undefined && input.props.autofocus !== false).map(input => input.props.name)
  }
}

test('the first setup starts at the setup code and says how to read it', async t => {
  const page = await open(t, true)
  assert.deepEqual([page.startsAt, page.commands], [['setup-code'], ['sudo cat secrets/setup-code']])
  assert.match(page.text, /installation directory/)
  assert.doesNotMatch(page.text, /Forgot/)
})

test('whoever forgot the password reads what to do, as a member and as the administrator', async t => {
  const page = await open(t, false)
  assert.deepEqual(
    [page.startsAt, page.commands], [['username'], ['sudo docker exec modemdeck-api modemdeck reset-admin-password']]
  )
  assert.match(page.text, /Forgot password\?.*Ask your administrator.*on the server.*sign in again.*paired again/)
})
