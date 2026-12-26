import assert from 'node:assert/strict'
import test from 'node:test'
import { gateway } from '../src/api/client.ts'
import { parseNumberDestination } from '../src/api/normalize.ts'
import { bootstrapResource } from '../src/state/workspace.ts'
import { findNodes, hasClass, textOf } from './helpers/component-harness.mjs'
import { flushView, mountMessagesView } from './helpers/messages-view.mjs'

const japan = { country_iso: 'JP', calling_code: '81' }
const china = { country_iso: 'CN', calling_code: '86' }

/** The form for a new message, on a line from China that is in Japan. */
async function mountForm(t) {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const page = await mountMessagesView(t)
  const asked = []
  /** What the server knows. It answers when the test lets it. */
  const answers = {
    '09012345678': { ...china, local: { ...japan, number: '+819012345678' } },
    '+819012345678': { ...japan, local: null },
    '13800138000': { ...china, local: null },
    '10086': { country_iso: '', calling_code: '', local: null }
  }
  gateway.numberDestination = (line, number) => new Promise((resolve, reject) => {
    asked.push({ line, number, answer: () => answers[number] ? resolve(parseNumberDestination(answers[number])) : reject(new Error('gone')) })
  })
  await page.press('New message')
  /** The country, and what is offered beside it. */
  const note = () => findNodes(page.root, node => hasClass(node, 'number-country'))
    .flatMap(node => node.children.map(child => textOf(child).trim()).filter(Boolean))
  return Object.assign(page, {
    asked, note,
    /** Somebody types and then pauses. */
    async type(...numbers) {
      for (const number of numbers) { await page.address(number); t.mock.timers.tick(100) }
      t.mock.timers.tick(300)
      await flushView()
    },
    async answer(index = -1) { asked.at(index).answer(); await flushView() }
  })
}

test('a new message says which country its number is from, and makes it one of the country where the line is', async t => {
  const form = await mountForm(t)
  await form.type('0901', '09012345', '09012345678')
  assert.deepEqual(form.asked.map(({ number }) => number), ['09012345678'], 'asked once whoever types pauses')
  assert.deepEqual(form.note(), [])
  await form.answer()
  assert.deepEqual(form.note(), ['China +86', 'Use Japan +81'])

  await form.press('Use Japan +81')
  assert.equal(form.recipient, '+819012345678')
  assert.deepEqual(form.note(), [], 'what was said of the other number is gone')
  await form.type('+819012345678')
  await form.answer()
  assert.deepEqual(form.note(), ['Japan +81'])
})

test('nothing is said of a short code, of a name, or without an answer', async t => {
  const form = await mountForm(t)
  await form.type('10086')
  await form.answer()
  assert.deepEqual(form.note(), [])
  await form.type('+390612345678')
  await form.answer()
  assert.deepEqual(form.note(), [])
  const { length } = form.asked
  await form.type('Mom')
  await form.type('')
  assert.equal(form.asked.length, length)
})

test('an answer that comes late does not speak of the number that is there by then', async t => {
  const form = await mountForm(t)
  await form.type('09012345678')
  await form.type('13800138000')
  await form.answer(1)
  await form.answer(0)
  assert.deepEqual(form.note(), ['China +86'])

  // Another line reads the same number anew.
  const [, other] = bootstrapResource.data.lines
  form.state.selectedLineKey = other.id
  form.state.changeSendingLine()
  await flushView()
  assert.deepEqual(form.note(), [])
  t.mock.timers.tick(300)
  await flushView()
  assert.deepEqual([form.asked.at(-1).line, form.asked.at(-1).number], [other.id, '13800138000'])
})
