import assert from 'node:assert/strict'
import test from 'node:test'
import { nextTick } from 'vue'
import { ApiError } from '../src/api/types.ts'
import { gateway } from '../src/api/client.ts'
import { messageThreadRoute } from '../src/router/messageRoute.ts'
import {
  bootstrapResource, loadThreads, refreshMessageWorkspace, refreshThreads, resetWorkspaceState, showSentMessage
} from '../src/state/workspace.ts'
import { findNodes, textOf } from './helpers/component-harness.mjs'
import { flushView, mountMessagesView } from './helpers/messages-view.mjs'

const down = () => new ApiError('database is locked', 503, 'internal_error')

test('the server is asked for what was typed, and its answer is shown as it is', async t => {
  const paths = []
  const meta = { limit: 50, next_cursor: 'later', has_more: true }
  const message = {
    id: 812, line_id: 'line_ab12', peer: '+8613000000110', direction: 'incoming', content: 'the code is 482913 now',
    type: 1, status: 3, timestamp: '2026-12-20T01:02:03Z'
  }
  const match = { before: '…code is ', text: '482913', after: ' now' }
  t.mock.method(globalThis, 'fetch', async path => {
    paths.push(String(path))
    return Response.json({
      messages: [{ ...message, thread_key: 'line_ab12|+8613000000110', contact_id: 'contact_1', contact_name: 'Ann', match }], meta
    })
  })
  const { items: [found], meta: { next_cursor: cursor } } = await gateway.searchMessages({ q: '100% & 482913', line_id: 'line_ab12' })
  assert.deepEqual(found.match, match)
  assert.deepEqual([found.id, found.thread_key, found.contact_name], ['812', 'line_ab12|+8613000000110', 'Ann'])
  await gateway.searchMessages({ q: 'x', cursor, limit: 4 })
  await gateway.listMessages({ line_id: found.line_id, peer: found.peer, through: found.id })
  assert.deepEqual(paths, [
    '/api/v1/messages/search?q=100%25+%26+482913&line_id=line_ab12',
    '/api/v1/messages/search?q=x&cursor=later&limit=4',
    '/api/v1/messages?line_id=line_ab12&peer=%2B8613000000110&through=812'
  ])
})

/** The page over a server with 120 messages of A, every tenth about water, and one of B. */
async function mountSearch(t) {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const page = await mountMessagesView(t)
  const [a, b] = page.threads
  const message = (thread, id, content) => ({
    id: String(id), line_id: thread.line_id, peer: thread.peer, direction: 'incoming', content,
    timestamp: new Date(Date.parse('2026-10-01T00:00:00Z') + id * 3_600_000).toISOString(), delivery_status: ''
  })
  const history = {
    [a.peer]: Array.from({ length: 120 }, (_, index) =>
      message(a, 200 + index, index % 10 ? `text ${index}` : `The water is off on day ${index}`)),
    [b.peer]: [message(b, 400, 'There is no Water here')]
  }
  for (const thread of [a, b]) {
    const last = history[thread.peer].at(-1)
    Object.assign(thread, { last_message_id: last.id, last_content: last.content, last_type: 1, last_timestamp: last.timestamp })
  }
  Object.assign(a, { contact_name: 'Ann', unread_count: 1, first_unread_message_id: a.last_message_id })
  const asked = []
  const opened = []
  const reads = []
  const server = { fails: false, answer: undefined }
  gateway.markThreadRead = async input => { reads.push(input.through_message_id) }
  gateway.listMessages = async ({ peer, cursor, limit = 50, through }) => {
    opened.push({ peer, ...(cursor && { cursor }), ...(through && { through }) })
    const all = history[peer]
    const end = cursor ? Number(cursor) : all.length
    const place = through ? all.findIndex(({ id }) => id === through) : end
    if (place < 0) throw new ApiError('Message is no longer in this conversation', 404, 'message_not_found')
    const start = Math.max(0, place - limit)
    return { items: all.slice(start, end), meta: { limit, has_more: start > 0, next_cursor: start ? String(start) : '' } }
  }
  gateway.searchMessages = async ({ q, line_id, cursor = '0' }) => {
    asked.push({ q, ...(line_id && { line_id }), ...(cursor !== '0' && { cursor }) })
    if (server.fails) throw down()
    if (server.answer) await server.answer
    const found = Object.values(history).flat()
      .filter(({ content }) => content.toLowerCase().includes(q.toLowerCase()))
      .sort((left, right) => Date.parse(right.timestamp) - Date.parse(left.timestamp))
    const start = Number(cursor)
    const next = start + 8
    return {
      items: found.slice(start, next).map(item => {
        const at = item.content.toLowerCase().indexOf(q.toLowerCase())
        const thread = page.threads.find(({ peer }) => peer === item.peer)
        return {
          ...item, thread_key: thread.key, contact_name: thread.contact_name,
          match: { before: item.content.slice(0, at), text: item.content.slice(at, at + q.length), after: item.content.slice(at + q.length) }
        }
      }),
      meta: { limit: 8, has_more: next < found.length, next_cursor: next < found.length ? String(next) : '' }
    }
  }
  await page.router.push('/messages')
  page.unmount()
  await page.mount()
  opened.length = 0
  return Object.assign(page, {
    asked, opened, reads, server, history,
    /** So many later ones come in with somebody, whether or not the page hears of it. */
    receive(key, count) {
      const thread = page.threads.find(item => item.key === key)
      const all = history[thread.peer]
      const from = Number(all.at(-1).id) + 1
      for (let id = from; id < from + count; id += 1) all.push(message(thread, id, `later ${id}`))
      const last = all.at(-1)
      Object.assign(thread, { last_message_id: last.id, last_content: last.content, last_timestamp: last.timestamp })
    },
    /** The messages of the open conversation, the first and the last. */
    shown() {
      const ids = findNodes(page.viewport, node => node.props?.['data-message']).map(node => node.props['data-message'])
      return [ids[0], ids.at(-1), ids.length]
    }
  })
}

/** From now on no conversation is answered for before it is let go, and then in the order that is wanted. */
function holdBack() {
  const { listMessages } = gateway
  const held = []
  gateway.listMessages = query => new Promise((resolve, reject) => {
    held.push({ query, answer: () => listMessages(query).then(resolve, reject) })
  })
  return {
    held,
    async letGo(latestFirst) {
      while (held.length) {
        const wanted = held.findIndex(({ query }) => Boolean(query.through) !== latestFirst)
        held.splice(Math.max(0, wanted), 1)[0].answer()
        await flushView()
      }
    }
  }
}
const texts = page => page.matches().map(row => textOf(row))

test('a word is found in every message, however old, with who sent it and where it stands', async t => {
  const page = await mountSearch(t)
  await page.search('water')
  assert.deepEqual(page.asked, [{ q: 'water' }])
  assert.deepEqual(page.groups(), ['Messages'], 'no conversation goes by that name')
  assert.equal(page.matches().length, 8)
  assert.match(texts(page)[0], /There is no Water here/)
  assert.match(texts(page)[1], /^Ann.*The water is off on day 110/)
  assert.deepEqual(page.matches().slice(0, 2).map(row => textOf(findNodes(row, node => node.tag === 'mark')[0])), ['Water', 'water'])

  await page.press('more')
  assert.equal(page.matches().length, 13)
  assert.match(texts(page).at(-1), /on day 0/)
  assert.deepEqual(page.asked.at(-1), { q: 'water', cursor: '8' })
})

test('conversations are found by name or number, not by what the last message says', async t => {
  const page = await mountSearch(t)
  const names = () => page.rows().map(row => textOf(findNodes(row, node => node.tag === 'strong')[0]))
  await page.search('ann')
  assert.deepEqual([names(), page.groups()], [['Ann'], ['Conversations', 'Messages']])
  assert.equal(page.matches().length, 0)
  assert.deepEqual(page.status(), ['No matching results'])
  await page.search('0102')
  assert.equal(page.rows().length, 1)
  await page.search('')
  assert.deepEqual([page.rows().length, page.groups()], [2, []])
})

test('looking, finding nothing and failing are told apart, and a failure can be tried again', async t => {
  const page = await mountSearch(t)
  let answer
  page.server.answer = new Promise(resolve => { answer = resolve })
  await page.search('fire')
  assert.deepEqual(page.status(), ['Searching…'])
  answer()
  await flushView()
  assert.match(page.status().join(), /^No matching results/)
  assert.deepEqual(page.groups(), [])

  page.server.fails = true
  await page.search('water')
  assert.deepEqual(page.status(), [])
  assert.match(page.alerts()[0], /^ModemDeck ran into a problem/)
  page.server.fails = false
  await page.press('Retry')
  assert.equal(page.matches().length, 8)
  assert.deepEqual(page.alerts(), [])
})

test('an answer that comes late does not take the place of the newer one', async t => {
  const page = await mountSearch(t)
  let answer
  page.server.answer = new Promise(resolve => { answer = resolve })
  await page.search('water')
  page.server.answer = undefined
  await page.search('text 12')
  assert.match(texts(page)[0], /text 12$/)
  answer()
  await flushView()
  assert.equal(page.matches().length, 1)
  assert.match(texts(page)[0], /text 12$/)
})

test('nothing is asked between two letters or while a word is composed, and what was found stays', async t => {
  const page = await mountSearch(t)
  const type = async text => {
    page.field.props.onInput({ target: { value: text } })
    await flushView()
    t.mock.timers.tick(100)
    await flushView()
  }
  for (const text of ['w', 'wa', 'wat']) await type(text)
  assert.deepEqual(page.asked, [])
  assert.deepEqual(page.status(), ['Searching…'])
  await page.search('water')
  assert.deepEqual(page.asked, [{ q: 'water' }])

  await type('water is')
  assert.equal(page.matches().length, 8)
  assert.deepEqual(page.status(), [])
  t.mock.timers.tick(300)
  await flushView()
  assert.deepEqual(page.asked.at(-1), { q: 'water is' })
  assert.equal(page.matches().length, 8)

  page.field.props.onCompositionstart()
  await page.search('water is o')
  assert.equal(page.asked.length, 2)
  page.field.props.onInput({ target: { value: 'water is off' } })
  page.field.props.onCompositionend()
  await flushView()
  t.mock.timers.tick(300)
  await flushView()
  assert.deepEqual(page.asked.at(-1), { q: 'water is off' })
})

test('what was found before gives way when the next answer takes its time', async t => {
  const page = await mountSearch(t)
  const wait = async ms => {
    t.mock.timers.tick(ms)
    await flushView()
  }
  await page.search('water')
  await page.search('water is')
  await wait(1000)
  assert.equal(page.matches().length, 8, 'a quick answer stays')

  let answer
  page.server.answer = new Promise(resolve => { answer = resolve })
  await page.search('fire')
  assert.equal(page.matches().length, 8, 'nothing flickers while a quick answer may still come')
  await wait(400)
  assert.deepEqual([page.matches().length, page.status()], [0, ['Searching…']])
  answer()
  await flushView()
  assert.match(page.status().join(), /^No matching results/)

  // The same goes for having found nothing.
  page.server.answer = new Promise(resolve => { answer = resolve })
  await page.search('text 12')
  assert.match(page.status().join(), /^No matching results/)
  await wait(400)
  assert.deepEqual(page.status(), ['Searching…'])
  answer()
  await flushView()
  assert.match(texts(page)[0], /text 12$/)
})

test('other words show what they find from the top', async t => {
  const page = await mountSearch(t)
  await page.search('water')
  page.list.scrollTop = 500
  await page.search('water is off')
  assert.equal(page.list.scrollTop, 0)
})

test('a result opens its conversation at that message, marks it for a moment and reads nothing below it', async t => {
  const page = await mountSearch(t)
  await page.search('water')
  await page.press('more')
  await page.click(page.matches().find(row => /on day 30/.test(textOf(row))))
  assert.equal(page.state.selectedKey, 'A')
  assert.deepEqual(page.opened, [{ peer: page.threads[0].peer, through: '230' }], 'one request brings all')
  assert.equal(page.inSight, 'The water is off on day 30')
  assert.deepEqual(page.marked(), ['The water is off on day 30'])
  assert.equal(page.viewport.scrollTop, 300)
  assert.deepEqual(page.reads, [])
  t.mock.timers.tick(2500)
  await flushView()
  assert.deepEqual(page.marked(), [])

  page.viewport.scrollTop = 800
  page.state.onMessagesScroll()
  await flushView()
  assert.deepEqual(page.reads, ['319'], 'whoever goes down to the last one has read them')
})

for (const [from, prepare] of [
  // The search at the top has asked for the list, but nobody has opened the conversation.
  ['another page', () => loadThreads()],
  ['its address', () => {}],
]) {
  for (const latestFirst of [true, false]) {
    test(`an old message is opened from ${from}, and nothing below it is read, with the ${latestFirst ? 'latest' : 'wanted'} messages first`, async t => {
      const page = await mountSearch(t)
      page.unmount()
      resetWorkspaceState()
      await prepare()
      const server = holdBack()
      await page.mount(messageThreadRoute('A', { at: '230' }))
      // Something changes on the server meanwhile, as when what was open before is read.
      void refreshMessageWorkspace('A')
      await flushView()
      const asked = server.held.map(({ query }) => query.through)
      await server.letGo(latestFirst)
      assert.deepEqual(page.reads, [])
      assert.equal(page.inSight, 'The water is off on day 30')
      assert.equal(page.viewport.scrollTop, 300)
      assert.deepEqual(page.marked(), ['The water is off on day 30'])
      assert.deepEqual(page.shown(), ['200', '319', 120])
      assert.deepEqual(asked, ['230'], 'one request, and no other until that is answered')
    })
  }
}

for (const latestFirst of [true, false]) {
  test(`a message is gone to although its conversation was just being opened, with the ${latestFirst ? 'latest' : 'wanted'} messages first`, async t => {
    const page = await mountSearch(t)
    page.unmount()
    resetWorkspaceState()
    await page.mount('/messages')
    await page.search('water')
    await page.press('more')
    const server = holdBack()
    await page.router.push(messageThreadRoute('A'))
    await page.click(page.matches().find(row => /on day 30/.test(textOf(row))))
    await server.letGo(latestFirst)
    assert.deepEqual(page.reads, [])
    assert.equal(page.inSight, 'The water is off on day 30')
    assert.equal(page.viewport.scrollTop, 300)
    assert.deepEqual(page.shown(), ['200', '319', 120])
  })
}

test('one that comes in while its conversation is being loaded is there as well', async t => {
  const page = await mountSearch(t)
  const { listMessages } = gateway
  let answer
  gateway.listMessages = async query => {
    const known = await listMessages(query)
    gateway.listMessages = listMessages
    await new Promise(resolve => { answer = resolve })
    return known
  }
  await page.router.push(messageThreadRoute('A', { at: '230' }))
  await flushView()
  page.receive('A', 1)
  const refresh = refreshMessageWorkspace('A')
  await flushView()
  answer()
  await refresh
  await flushView()
  assert.deepEqual(page.shown(), ['200', '320', 121])
  assert.equal(page.inSight, 'The water is off on day 30')
  assert.deepEqual(page.reads, [])
})

test('until the wanted message is there, nothing else takes its place', async t => {
  const page = await mountSearch(t)
  page.unmount()
  resetWorkspaceState()
  await loadThreads()
  const server = holdBack()
  await page.mount(messageThreadRoute('A', { at: '230' }))
  // One that was just sent is shown while the others are still on their way.
  showSentMessage({ ...page.history[page.threads[0].peer].at(-1), id: '400', direction: 'outgoing', content: 'on my way' })
  await flushView()
  assert.deepEqual([page.viewport.scrollTop, page.reads], [0, []])
  await server.letGo(false)
  assert.equal(page.inSight, 'The water is off on day 30')
  assert.equal(page.viewport.scrollTop, 300)
  assert.deepEqual(page.reads, [])
})

for (const [place, at] of [['an old message', '230'], ['its end', '']]) {
  test(`a conversation that could not be opened at ${place} is there with the next change`, async t => {
    const page = await mountSearch(t)
    page.unmount()
    resetWorkspaceState()
    await loadThreads()
    const { listMessages } = gateway
    gateway.listMessages = async () => { throw down() }
    await page.mount(messageThreadRoute('A', { ...(at && { at }) }))
    // As long as it cannot, it goes on saying so, whatever changes.
    for (let change = 0; change < 3; change += 1) {
      assert.match(page.alerts().join(), /ModemDeck ran into a problem/)
      const refresh = refreshMessageWorkspace('A')
      await nextTick()
      assert.match(page.alerts().join(), /ModemDeck ran into a problem/)
      await refresh
      await flushView()
    }
    gateway.listMessages = listMessages
    page.receive('A', 1)
    await refreshMessageWorkspace('A')
    await flushView()
    assert.deepEqual(page.alerts(), [])
    if (at) {
      assert.deepEqual(page.marked(), ['The water is off on day 30'])
      assert.deepEqual([page.viewport.scrollTop, page.reads], [300, []])
      assert.deepEqual(page.shown(), ['200', '320', 121])
    } else {
      assert.deepEqual([page.viewport.scrollTop, page.reads], [page.viewport.scrollHeight, ['320']])
      assert.deepEqual(page.shown(), ['271', '320', 50])
    }
  })
}

test('a conversation that is opened as usual begins with its latest page again', async t => {
  const page = await mountSearch(t)
  await page.router.push(messageThreadRoute('A', { at: '230' }))
  await flushView()
  assert.deepEqual(page.shown(), ['200', '319', 120])
  await page.open('B')
  page.receive('A', 2)
  await refreshThreads()

  const server = holdBack()
  await page.open('A')
  assert.deepEqual(page.shown(), ['200', '319', 120], 'what is known shows at once')
  assert.equal(page.viewport.scrollTop, page.viewport.scrollHeight)
  await server.letGo(true)
  assert.deepEqual(page.shown(), ['272', '321', 50])
  assert.equal(page.viewport.scrollTop, page.viewport.scrollHeight)
  assert.deepEqual(page.reads.at(-1), '321')
  const older = page.state.loadOlderMessages()
  await flushView()
  await server.letGo(true)
  await older
  assert.deepEqual(page.shown(), ['222', '321', 100], 'and those before it are still to be had')

  // Without a connection all that is known stays.
  await page.open('B')
  gateway.listMessages = async () => { throw new TypeError('Failed to fetch') }
  await page.open('A')
  assert.deepEqual(page.shown(), ['222', '321', 100])
})

test('a result that was open before is gone to again after many others came in', async t => {
  const page = await mountSearch(t)
  await page.search('water')
  const open = () => page.click(page.matches().find(row => /on day 10(?!\d)/.test(textOf(row))))
  await page.press('more')
  await open()
  assert.deepEqual(page.shown(), ['200', '319', 120])
  page.router.back(); await flushView()
  t.mock.timers.tick(2500)
  page.receive('A', 25)
  await refreshThreads()

  await open()
  assert.equal(page.inSight, 'The water is off on day 10')
  assert.deepEqual(page.marked(), ['The water is off on day 10'])
  assert.equal(page.viewport.scrollTop, 300)
  assert.deepEqual(page.shown(), ['200', '344', 145])
  assert.deepEqual(page.reads, [])
})

test('what is being read stays while others come in, and nothing older is added to it', async t => {
  const page = await mountSearch(t)
  await page.search('water')
  await page.press('more')
  await page.click(page.matches().find(row => /on day 60/.test(textOf(row))))
  assert.deepEqual(page.shown(), ['210', '319', 110])
  for (const [count, last, all] of [[1, '320', 111], [0, '320', 111], [3, '323', 114], [60, '383', 174]]) {
    page.receive('A', count)
    await refreshMessageWorkspace('A')
    await flushView()
    assert.deepEqual(page.shown(), ['210', last, all])
  }
  assert.equal(page.viewport.scrollTop, 300)
  assert.deepEqual(page.reads, [])
  await page.state.loadOlderMessages()
  await flushView()
  assert.deepEqual(page.shown(), ['200', '383', 184], 'and those before it are still to be had')
})

test('the very first message stays as well, and a conversation that began again shows only that', async t => {
  const page = await mountSearch(t)
  const all = page.history[page.threads[0].peer]
  all.splice(60)
  await page.router.push(messageThreadRoute('A', { at: '200' }))
  await flushView()
  page.receive('A', 1)
  await refreshMessageWorkspace('A')
  await flushView()
  assert.deepEqual(page.shown(), ['200', '260', 61])

  // Deleted on the phone, and then somebody writes again.
  page.receive('A', 1)
  all.splice(0, 61)
  await refreshMessageWorkspace('A')
  await flushView()
  assert.deepEqual(page.shown(), ['261', '261', 1])
  assert.deepEqual(page.alerts(), [])
})

test('a message that is gone by now says so', async t => {
  const page = await mountSearch(t)
  await page.router.push(messageThreadRoute('A', { at: '999' }))
  await flushView()
  assert.match(page.alerts().join(), /This item no longer exists\./)
  assert.deepEqual(page.reads, [])

  const asked = page.opened.length
  page.receive('A', 1)
  await refreshMessageWorkspace('A')
  await flushView()
  assert.match(page.alerts().join(), /This item no longer exists\./)
  assert.equal(page.opened.length, asked, 'it does not come back by asking again')
})

for (const latency of [50, 150, 600]) {
  test(`a result is gone to also when the conversation takes ${latency} ms to come`, async t => {
    const page = await mountSearch(t)
    let answer
    const { listMessages } = gateway
    gateway.listMessages = async query => {
      await new Promise(resolve => { answer = resolve })
      return listMessages(query)
    }
    const pass = async ms => {
      t.mock.timers.tick(ms)
      await flushView()
    }
    t.mock.timers.reset()
    t.mock.timers.enable({ apis: ['setTimeout', 'Date'] })
    await page.search('water')
    await page.click(page.matches()[3])
    await pass(latency)
    answer()
    await flushView()
    await pass(400)
    assert.equal(page.inSight, 'The water is off on day 90')
    assert.equal(page.viewport.scrollTop, 300)
    assert.deepEqual(page.reads, [])
  })
}

test('another result of the same conversation is gone to at once, and Back finds the results as they were', async t => {
  const page = await mountSearch(t)
  await page.search('water')
  const open = async day => {
    await page.click(page.matches().find(row => new RegExp(`on day ${day}$|on day ${day}\\D`).test(textOf(row))))
    return page.inSight
  }
  assert.equal(await open(60), 'The water is off on day 60')
  assert.equal(await open(110), 'The water is off on day 110')
  assert.ok(!page.opened.some(({ through }) => through === '310'), 'that one was there already')
  page.viewport.scrollTop = 0
  assert.equal(await open(110), 'The water is off on day 110')
  assert.equal(page.viewport.scrollTop, 300, 'also when somebody has moved away since')

  page.router.back(); await flushView()
  assert.equal(page.inSight, 'The water is off on day 60')
  page.router.back(); await flushView()
  assert.equal(page.state.selectedKey, '')
  assert.equal(page.field.props.value, 'water')
  assert.equal(page.matches().length, 8)
  assert.equal(page.asked.length, 1)
})

test('an older conversation is found, and opened from elsewhere, although the list has not come to it yet', async t => {
  const page = await mountSearch(t)
  const { listThreads } = gateway
  gateway.listThreads = async ({ cursor } = {}) => {
    const { items: [a, b] } = await listThreads()
    return cursor
      ? { items: [a], meta: { limit: 1, has_more: false, next_cursor: '' } }
      : { items: [b], meta: { limit: 1, has_more: true, next_cursor: 'older' } }
  }
  const reload = async () => {
    page.unmount()
    resetWorkspaceState()
    await page.mount()
    assert.equal(page.rows().length, 1)
  }
  await reload()
  await page.search('ann')
  assert.match(textOf(page.rows()[0]), /^Ann/)

  await reload()
  await page.router.push(messageThreadRoute('A', { at: '230' }))
  await flushView()
  assert.equal(page.inSight, 'The water is off on day 30')
})

test('a line filter goes for messages too; read and favorite go for conversations only', async t => {
  const page = await mountSearch(t)
  const [line] = bootstrapResource.data.lines
  page.state.lineFilterKey = line.id
  await page.search('water')
  assert.deepEqual(page.asked, [{ q: 'water', line_id: line.id }])

  await page.press('Unread')
  assert.deepEqual([page.groups(), page.matches().length], [[], 0])
  await page.press('All')
  t.mock.timers.tick(300)
  await flushView()
  assert.equal(page.matches().length, 8)
  await page.press('Show favorite conversations only')
  assert.deepEqual([page.groups(), page.matches().length], [[], 0])
})

test('while conversations are being selected, only those are listed', async t => {
  const page = await mountSearch(t)
  await page.search('water')
  assert.ok(page.matches().length)
  await page.press('Select')
  assert.equal(page.matches().length, 0)
  await page.press('Done')
  assert.ok(page.matches().length)
})
