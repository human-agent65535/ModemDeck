import assert from 'node:assert/strict'
import test from 'node:test'
import { gateway } from '../src/api/client.ts'
import { ApiError } from '../src/api/types.ts'
import { mountShell, settle } from './helpers/app-shell.mjs'
import { findNodes, hasClass, loadComponent, renderAllSlots, textOf } from './helpers/component-harness.mjs'

const realTest = gateway.testTelegramUnit
const Settings = await loadComponent(new URL('../src/components/TelegramSettingsForm.vue', import.meta.url), {
  components: { './settings/SettingsLoadBoundary.vue': renderAllSlots, './settings/SettingsMasterDetail.vue': renderAllSlots },
  globals: { window: globalThis.window, document: globalThis.document }
})

async function open(t, server = {}, path = '/settings/telegram?bot=telegram-main') {
  const shell = await mountShell(t, path, server, { settings: Settings })
  await settle(); await settle()
  const field = name => shell.nodes(node => node.tag === 'label' && hasClass(node, 'field') && textOf(node).trim().startsWith(name))[0]
  const [row] = shell.byClass('telegram-test')
  return {
    shell, field,
    async fill(name, value) {
      findNodes(field(name), node => node.tag === 'input')[0].props['onUpdate:modelValue'](value)
      await settle()
    },
    /** Whether the button can be pressed, and what is written beside it. */
    state() {
      const [button] = findNodes(row, node => node.tag === 'button')
      return [!button.props.disabled, textOf(row).replace(textOf(button), '').trim()]
    }
  }
}

test('every field of a bot says where its value is to be found', async t => {
  const { field } = await open(t)
  assert.match(textOf(field('Bot token')), /@BotFather/)
  assert.match(textOf(field('Allowed Telegram user ID')), /Saved Messages.*web\.telegram\.org\/a/)
  assert.match(textOf(field('Chat ID')), /yourself.*user ID.*group.*web\.telegram\.org\/a/s)
})

test('a saved bot can send a test message, and what came of it stands beside the button', async t => {
  const tested = []
  let answer
  const { shell, state } = await open(t, {
    testTelegramUnit: id => { tested.push(id); return new Promise((resolve, reject) => { answer = { resolve, reject } }) }
  })
  assert.deepEqual(state(), [true, ''])
  await shell.press('Send test message')
  assert.deepEqual([tested, state()[0]], [['telegram-main'], false])
  answer.resolve()
  await settle()
  assert.match(state()[1], /^Sent/)

  for (const [status, code, says] of [
    [422, 'telegram_token_invalid', /token.*@BotFather/],
    [422, 'telegram_chat_not_started', /open the bot.*Start/i],
    [422, 'telegram_chat_not_found', /press Start once.*Chat ID/],
    [503, 'telegram_unreachable', /reach Telegram/]
  ]) {
    await shell.press('Send test message')
    answer.reject(new ApiError('developer text', status, code))
    await settle()
    assert.deepEqual([state()[0], says.test(state()[1])], [true, true], `${code}: ${state()[1]}`)
  }
})

test('what is not saved yet cannot be tested, and the answer goes with what was tested', async t => {
  const { shell, state, fill } = await open(t, { testTelegramUnit: async () => {} })
  await shell.press('Send test message')
  await fill('Chat ID', '4242')
  assert.deepEqual(state(), [false, 'Save first'])
  await fill('Chat ID', '-1001234567890')
  assert.match(state()[1], /^Sent/)
  await fill('Chat ID', '4242')
  await shell.nodes(node => node.tag === 'form')[0].props.onSubmit({ preventDefault() {} })
  await settle()
  assert.deepEqual(state(), [true, ''])
  await shell.press('Send test message')
  await shell.router.push('/settings/telegram?bot=telegram-travel')
  await settle()
  assert.deepEqual(state(), [true, ''])
  await shell.press('New Telegram bot')
  assert.deepEqual(state(), [false, 'Save first'])
})

test('while one bot is tested, another one can be tested too, and each gets its own answer', async t => {
  const answers = {}
  const { shell, state } = await open(t, { testTelegramUnit: id => new Promise(resolve => { answers[id] = resolve }) })
  await shell.press('Send test message')
  assert.deepEqual(state(), [false, ''])
  await shell.router.push('/settings/telegram?bot=telegram-travel')
  await settle()
  assert.deepEqual(state(), [true, ''])
  await shell.press('Send test message')
  await shell.router.push('/settings/telegram?bot=telegram-main')
  await settle()
  assert.deepEqual(state(), [false, ''])
  await shell.router.push('/settings/telegram?bot=telegram-travel')
  await settle()
  answers['telegram-travel']()
  await settle()
  assert.match(state()[1], /^Sent/)
  answers['telegram-main']()
  await settle()
  assert.match(state()[1], /^Sent/)
})

test('a new bot does not complain before anything has been entered', async t => {
  const { shell, fill } = await open(t, {}, '/settings/telegram?newBot=1')
  const errors = () => shell.byClass('settings-form-feedback').flatMap(node => findNodes(node, item => hasClass(item, 'field-error'))).map(textOf)
  assert.deepEqual(errors(), [])
  await fill('Chat ID', '4242')
  assert.deepEqual(errors(), ['Enter a name'])
})

test('the test goes to the bot that is meant, without a body', async t => {
  const { fetch } = globalThis
  const sent = []
  t.after(() => { globalThis.fetch = fetch })
  globalThis.fetch = async (path, { method, body }) => { sent.push([method, String(path), body]); return new Response(null, { status: 204 }) }
  await realTest('bot/1')
  assert.deepEqual(sent, [['POST', '/api/v1/settings/telegram/bot%2F1/test', undefined]])
})
