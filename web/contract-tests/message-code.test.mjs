import assert from 'node:assert/strict'
import test from 'node:test'
import { gateway } from '../src/api/client.ts'
import { feedbackState, resetFeedback } from '../src/state/feedback.ts'
import { refreshMessages } from '../src/state/workspace.ts'
import { findNodes, textOf } from './helpers/component-harness.mjs'
import { flushView, mountMessagesView } from './helpers/messages-view.mjs'

async function mountWithCodes(t) {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  resetFeedback(); t.after(resetFeedback)
  const page = await mountMessagesView(t)
  const [thread] = page.threads
  const message = (id, content, code) => ({
    id, line_id: thread.line_id, peer: thread.peer, direction: 'incoming', content, code,
    timestamp: '2026-10-18T00:00:00Z', delivery_status: ''
  })
  page.messages.get(thread.peer).push(
    message('5', 'Your code is 482 913.', '482913'), message('6', 'See you at 18:30'), message('7', 'Parcel: 8-2-1024', '8-2-1024')
  )
  await refreshMessages(thread)
  await flushView()
  const clipboard = { text: '', refuses: false }
  Object.defineProperty(globalThis.navigator, 'clipboard', { configurable: true, value: {
    async writeText(text) {
      if (clipboard.refuses) throw new DOMException('Write permission denied.', 'NotAllowedError')
      clipboard.text = text
    }
  } })
  t.after(() => { delete globalThis.navigator.clipboard })
  const buttons = () => findNodes(page.viewport, node => node.tag === 'button' && /Cop/.test(textOf(node)))
  return { page, clipboard, buttons, says: () => buttons().map(node => [textOf(node).trim(), node.props['aria-label']]) }
}

test('a code is copied with one click, by itself and as it is to be typed', async t => {
  const { page, clipboard, buttons, says } = await mountWithCodes(t)
  const offered = [
    ['Copy 482913', 'Copy verification code 482913'], ['Copy 8-2-1024', 'Copy verification code 8-2-1024']
  ]
  assert.deepEqual(says(), offered, 'only where there is one')

  await page.click(buttons()[0])
  assert.equal(clipboard.text, '482913')
  assert.deepEqual(says().map(([seen]) => seen), ['Copied', 'Copy 8-2-1024'])
  const heard = () => findNodes(page.viewport, node => node.props?.role === 'status').map(textOf).filter(Boolean)
  assert.deepEqual(heard(), ['Copied'])
  t.mock.timers.tick(2_100)
  await flushView()
  assert.deepEqual([says(), heard()], [offered, []])
  assert.deepEqual(feedbackState.items, [])
})

test('a code that could not be copied is not called copied', async t => {
  const { page, clipboard, buttons, says } = await mountWithCodes(t)
  clipboard.refuses = true
  await page.click(buttons()[0])
  assert.equal(says()[0][0], 'Copy 482913')
  assert.match(feedbackState.items[0].message, /^Unable to copy/)

  clipboard.refuses = false
  await page.click(buttons()[0])
  assert.equal(says()[0][0], 'Copied')
  assert.deepEqual(feedbackState.items, [])
})

test('the code is taken as the server gives it', async t => {
  t.mock.method(globalThis, 'fetch', async () => Response.json({
    messages: [{
      id: 813, line_id: 'line-1', peer: '95555', direction: 'incoming', type: 1, status: 3, content: 'Code 123-456',
      timestamp: '2026-10-18T00:00:00Z', code: '123456'
    }, { id: 814, line_id: 'line-1', peer: '95555', type: 1, status: 3, content: 'none', timestamp: '2026-10-18T00:00:00Z' }],
    meta: { limit: 50, next_cursor: '', has_more: false }
  }))
  const { items } = await gateway.listMessages({ line_id: 'line-1', peer: '95555' })
  assert.deepEqual(items.map(item => item.code), ['123456', undefined])
})
