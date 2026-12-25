import assert from 'node:assert/strict'
import test from 'node:test'
import { feedbackState } from '../src/state/feedback.ts'
import { refreshUnreadSummary } from '../src/state/workspace.ts'
import { mountShell, settle } from './helpers/app-shell.mjs'

const server = summary => ({ summary, getUnreadSummary: async () => ({ ...summary }) })

test('the navigation and the tab title say how much is waiting', async t => {
  const shell = await mountShell(t, '/messages', server({ messages: 17, missed_calls: 3 }))
  await shell.dataChanged()
  assert.equal(shell.title, '(20) Messages · ModemDeck')
  for (const navigation of ['rail__primary', 'mobile-nav']) {
    const links = Object.fromEntries(shell.links(navigation).map(([shown, said]) => [said.split(',')[0], [shown, said]]))
    assert.deepEqual(links.Messages, ['17Messages', 'Messages, Unread messages: 17'], navigation)
    assert.deepEqual(links.Calls, ['3Calls', 'Calls, New missed calls: 3'], navigation)
    assert.deepEqual(links.Home, ['Home', 'Home'], navigation)
  }
})

test('the numbers follow the data of the server, also while the tab is in the background', async t => {
  const waiting = { messages: 1, missed_calls: 0 }
  const shell = await mountShell(t, '/settings', server(waiting))
  await shell.dataChanged()
  assert.equal(shell.title, '(1) Settings · ModemDeck')
  await shell.show('hidden')
  Object.assign(waiting, { messages: 2, missed_calls: 1 })
  await shell.dataChanged()
  assert.equal(shell.title, '(3) Settings · ModemDeck')
  await shell.show('visible')
  Object.assign(waiting, { messages: 0, missed_calls: 0 })
  await shell.dataChanged()
  assert.equal(shell.title, 'Settings · ModemDeck')
  assert.equal(shell.byClass('navigation-badge').length, 0)
})

test('coming back to the tab tells what arrived meanwhile', async t => {
  const waiting = { messages: 1, missed_calls: 0 }
  const shell = await mountShell(t, '/settings', server(waiting))
  await shell.dataChanged()
  await shell.show('hidden')
  Object.assign(waiting, { messages: 3, missed_calls: 1 })
  await shell.dataChanged()
  await shell.show('visible')
  assert.deepEqual(feedbackState.items.map(item => item.message), ['Unread messages: 2 · New missed calls: 1'])
})

test('a number above 99 is cut short to the eye, not to the ear', async t => {
  const shell = await mountShell(t, '/calls', server({ messages: 340, missed_calls: 99 }))
  await shell.dataChanged()
  assert.equal(shell.title, '(99+) Calls · ModemDeck')
  const links = shell.links('mobile-nav')
  assert.ok(links.some(([shown, said]) => shown === '99+Messages' && said === 'Messages, Unread messages: 340'))
  assert.ok(links.some(([shown]) => shown === '99Calls'))
})

test('a count that cannot be loaded shows nothing, until the server says its data has changed', async t => {
  const waiting = { messages: 5, missed_calls: 0 }
  let failing = true
  const shell = await mountShell(t, '/messages', {
    async getUnreadSummary() { if (failing) throw new Error('down'); return waiting }
  })
  await shell.dataChanged()
  assert.equal(shell.title, 'Messages · ModemDeck')
  assert.equal(shell.byClass('navigation-badge').length, 0)
  failing = false
  await shell.dataChanged()
  assert.equal(shell.title, '(5) Messages · ModemDeck')
  // What was known stays, a failure does not make it nothing.
  failing = true
  await shell.dataChanged()
  assert.equal(shell.title, '(5) Messages · ModemDeck')
})

test('of two counts under way the one asked for last is shown', async t => {
  const answers = []
  const shell = await mountShell(t, '/messages', {
    getUnreadSummary: () => new Promise(resolve => answers.push(resolve))
  })
  const [before, after] = [refreshUnreadSummary(), refreshUnreadSummary()]
  answers[1]({ messages: 4, missed_calls: 0 })
  await after
  answers[0]({ messages: 5, missed_calls: 0 })
  await before
  await settle()
  assert.equal(shell.title, '(4) Messages · ModemDeck')
})
