import assert from 'node:assert/strict'
import test from 'node:test'
import { gateway } from '../src/api/client.ts'
import { refreshMessages } from '../src/state/workspace.ts'
import { findNodes, textOf } from './helpers/component-harness.mjs'
import { flushView, mountMessagesView } from './helpers/messages-view.mjs'

const parcel = { text: 't.cn/A6x', url: 'http://t.cn/A6x', host: 't.cn' }
const bank = { text: 'https://95588.cn@evil.example/login?a=1', url: 'https://95588.cn@evil.example/login?a=1', host: 'evil.example' }
const content = `t.cn is not one.\nTrack: ${parcel.text}, sign in:  ${bank.text}。Again ${parcel.text}`

async function mountWithLinks(t) {
  const page = await mountMessagesView(t)
  const [thread] = page.threads
  page.messages.get(thread.peer).push({
    id: '5', line_id: thread.line_id, peer: thread.peer, direction: 'incoming', content, links: [parcel, bank, parcel],
    timestamp: '2026-10-18T00:00:00Z', delivery_status: ''
  })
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
  return {
    page, clipboard,
    text: () => findNodes(page.viewport, node => node.tag === 'p').at(-1),
    links: () => findNodes(page.viewport, node => node.props?.role === 'link'),
    dialog: () => findNodes(page.root, node => node.props?.role === 'dialog')[0]
  }
}

test('addresses in a message look like links, and its text stays as it is', async t => {
  const { text, links } = await mountWithLinks(t)
  assert.equal(textOf(text()), content)
  assert.deepEqual(links().map(textOf), [parcel.text, bank.text, parcel.text])
})

test('a link first shows where it really leads, and opens without telling where it was', async t => {
  const { page, links, dialog } = await mountWithLinks(t)
  assert.equal(dialog(), undefined)
  await page.click(links()[1])
  const [host] = findNodes(dialog(), node => node.tag === 'h2')
  assert.equal(textOf(host), 'evil.example')
  assert.ok(textOf(dialog()).includes(bank.url))
  const [open] = findNodes(dialog(), node => node.tag === 'a')
  assert.deepEqual([textOf(open), open.props.href, open.props.target], ['Open', bank.url, '_blank'])
  assert.match(open.props.rel, /noreferrer/)
  await page.click(open)
  assert.equal(dialog(), undefined)

  for (const key of ['Enter', 'Escape']) await page.key(links()[0], key)
  assert.equal(textOf(findNodes(dialog(), node => node.tag === 'h2')[0]), 't.cn')
  await page.press('Cancel')
  assert.equal(dialog(), undefined)
})

test('a link can be copied instead, and says so if that did not work', async t => {
  const { page, links, dialog, clipboard } = await mountWithLinks(t)
  await page.click(links()[0])
  clipboard.refuses = true
  await page.press('Copy link')
  assert.match(textOf(dialog()), /Unable to copy/)
  clipboard.refuses = false
  await page.press('Copy link')
  assert.equal(clipboard.text, parcel.url)
  assert.match(textOf(dialog()), /Copied/)
  assert.doesNotMatch(textOf(dialog()), /Unable to copy/)

  await page.press('Cancel')
  await page.click(links()[1])
  assert.doesNotMatch(textOf(dialog()), /Copied/, 'that was another one')
})

test('the addresses are taken as the server gives them', async t => {
  t.mock.method(globalThis, 'fetch', async () => Response.json({
    messages: [{
      id: 813, line_id: 'line-1', peer: '95588', type: 1, status: 3, content, timestamp: '2026-10-18T00:00:00Z', links: [parcel, bank]
    }, { id: 814, line_id: 'line-1', peer: '95588', type: 2, status: 3, content: 'none', timestamp: '2026-10-18T00:00:00Z' }],
    meta: { limit: 50, next_cursor: '', has_more: false }
  }))
  const { items } = await gateway.listMessages({ line_id: 'line-1', peer: '95588' })
  assert.deepEqual(items.map(item => item.links), [[parcel, bank], undefined])
})
