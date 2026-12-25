import assert from 'node:assert/strict'
import test from 'node:test'
import { answerConfirmation, confirmationState } from '../src/state/confirmation.ts'
import { loadMoreCalls } from '../src/state/workspace.ts'
import { formatDateTime, formatRelativeDate } from '../src/utils/format.ts'
import { mountShell, settle } from './helpers/app-shell.mjs'
import { findNodes, hasClass, loadComponent, renderAllSlots, textOf } from './helpers/component-harness.mjs'

// The real pages with their list rows and details, over a server that has exactly these calls.
const load = (path, components) => loadComponent(new URL(`../src/${path}.vue`, import.meta.url), {
  components, globals: { window: globalThis.window, document: globalThis.document }
})
const loadAll = async (names, components) => Object.fromEntries(await Promise.all(
  names.map(async name => [`../components/${name}.vue`, await load(`components/${name}`, components)])
))
const parts = {
  ...await loadAll(['CallHistoryListItem'], {
    './ListItemAvatarStatus.vue': renderAllSlots,
    './ListItemStatusRail.vue': await load('components/ListItemStatusRail')
  }),
  ...await loadAll([
    'BatchActionBar', 'ListSelectionToggle', 'RecentActivitySection', 'SelectableListRow', 'SwipeActionRow',
    'workspace/FavoriteActionButton', 'workspace/WorkspaceMasterDetail'
  ]),
  '../components/workspace/CommunicationListToolbar.vue': renderAllSlots,
  '../components/workspace/WorkspaceDetailActions.vue': renderAllSlots,
  '../components/workspace/WorkspaceDetailHeader.vue': renderAllSlots
}
const calls = await load('views/CallsView', parts)
const views = { calls, dashboard: await load('views/DashboardView', { ...parts, './CallsView.vue': calls }) }

// Far enough from midnight for all of them to be of one day.
const noon = new Date().setHours(12, 0, 0, 0)
const missed = (id, minutesBefore, fields = {}) => ({
  id, line_id: 'line-fixture-main', direction: 'incoming', remote_number: '+12025550177', display_name: 'Mom',
  started_at: new Date(noon - minutesBefore * 60_000).toISOString(), duration_seconds: 0, missed: true, read: false,
  do_not_disturb: false, favorite: false, has_recordings: false, ...fields
})
const lin = { remote_number: '+12025550178', display_name: 'Lin' }
const answered = (id, minutesBefore, fields) =>
  missed(id, minutesBefore, { missed: false, read: true, duration_seconds: 60, ...fields })
const calledBack = answered('out', 10, { direction: 'outgoing' })
const three = [missed('m3', 1), missed('m2', 4), missed('m1', 7)]
const allThree = ['m3', 'm2', 'm1']
const whenAllThree = three.map(call => formatDateTime(call.started_at))

async function open(t, path, onServer, pageSize = 100) {
  const history = onServer.map(call => ({ ...call }))
  const requests = []
  const shell = await mountShell(t, path, {
    async listCalls(_filter, { cursor = '0', limit = pageSize } = {}) {
      const end = Number(cursor) + limit
      const more = end < history.length
      return {
        items: history.slice(Number(cursor), end).map(call => ({ ...call })),
        meta: { limit, has_more: more, next_cursor: more ? String(end) : '' }
      }
    },
    async updateCalls(action, ids) {
      requests.push([action, ids])
      for (const call of history.filter(({ id }) => ids.includes(id))) {
        if (action === 'delete') history.splice(history.indexOf(call), 1)
        else if (action.endsWith('read')) call.read = action === 'read'
        else call.favorite = action === 'favorite'
      }
    },
    async listThreads() { return { items: [], meta: { limit: 100, has_more: false, next_cursor: '' } } }
  }, views)
  await settle(); await settle()
  const rows = () => shell.byClass('call-list-item')
  const press = async (root, label) => {
    const [button] = findNodes(root, node =>
      node.tag === 'button' && [textOf(node).trim(), node.props['aria-label']].includes(label))
    assert.ok(button, `there is “${label}”`)
    button.props.onClick({})
    await settle()
  }
  return {
    history, requests, press: shell.press, dataChanged: shell.dataChanged, show: shell.show,
    go: path => shell.router.push(path).then(settle),
    query: () => shell.router.currentRoute.value.query,
    /** Whom each row names, with the number of calls it stands for. */
    names: () => rows().map(row => findNodes(row, node => hasClass(node, 'call-list-item__identity'))[0]
      .children.map(textOf).map(text => text.trim()).filter(Boolean).join(' ')),
    times: () => rows().map(row => textOf(findNodes(row, node => node.tag === 'time')[0])),
    current: () => rows().map(row => row.props['aria-current'] === 'true'),
    unread: () => rows().map(row => hasClass(row, 'is-unread')),
    said: () => rows().map(row => row.props['aria-label']),
    recorded: () => rows().map(row => findNodes(row, node => node.props['aria-label'] === 'Call has a recording').length > 0),
    offers: label => shell.nodes(node => node.tag === 'button' && node.props['aria-label'] === label).length > 0,
    /** When the calls were whose details are open. */
    listed: () => shell.byClass('call-detail__times').flatMap(node => findNodes(node, ({ tag }) => tag === 'time'))
      .map(node => textOf(node).trim()),
    activity: () => shell.byClass('recent-activity__copy').map(row => textOf(row.children[0]).trim()),
    async openRow(index) { rows()[index].props.onClick({}); await settle(); await settle() },
    swipe: (index, label) => press(shell.byClass('swipe-action-row')[index], label),
    inBatch: label => press(shell.byClass('batch-action-bar')[0], label),
    async tick(index) {
      shell.byClass('selectable-list-row')[index].props.onClickCapture({ preventDefault() {}, stopPropagation() {} })
      await settle()
    },
    /** Asks for something, agrees to the question and returns it. */
    async agree(asking) {
      await asking
      const { message } = confirmationState.request
      answerConfirmation(true)
      await settle(); await settle()
      return message
    }
  }
}

test('missed calls in a row from one number, on one line and day, share a row that counts them and has the time of the latest', async t => {
  const page = await open(t, '/calls', [
    ...three,
    calledBack,
    missed('m0', 20),
    missed('other-line', 25, { line_id: 'line-fixture-travel' }),
    missed('no-number-2', 30, { remote_number: '', display_name: undefined }),
    missed('no-number-1', 31, { remote_number: '', display_name: undefined }),
    answered('talk-2', 40, lin),
    answered('talk-1', 41, lin),
    missed('morning', 60),
    missed('last-night', 13 * 60),
    missed('last-evening', 14 * 60)
  ])
  assert.deepEqual(page.names(), [
    'Mom (3)', 'Mom', 'Mom', 'Mom', 'Unknown number', 'Unknown number', 'Lin', 'Lin', 'Mom', 'Mom (2)'
  ])
  assert.equal(page.times()[0], formatRelativeDate(three[0].started_at))
})

test('what a filter leaves next to each other shares a row', async t => {
  const page = await open(t, '/calls?filter=missed', [...three, calledBack, missed('m0', 20)])
  assert.deepEqual(page.names(), ['Mom (4)'])
})

test('a row is unread as long as one of its calls is, and a favorite once all of them are', async t => {
  const page = await open(t, '/calls', [
    missed('m3', 1, { read: true, favorite: true }), missed('m2', 4), calledBack,
    missed('n2', 20, { read: true, favorite: true }), missed('n1', 21, { read: true, favorite: true })
  ])
  assert.deepEqual([page.names(), page.unread()], [['Mom (2)', 'Mom', 'Mom (2)'], [true, false, false]])
  assert.deepEqual(page.said(), [
    'View unread missed call details for Mom (2)', 'View call details for Mom', 'View call details for Mom (2)'
  ])
  await page.openRow(0)
  assert.deepEqual(['Favorite', 'Remove favorite'].map(page.offers), [true, false])
  await page.openRow(2)
  assert.deepEqual(['Favorite', 'Remove favorite'].map(page.offers), [false, true])
})

test('calls that come with the next page join the row they belong to', async t => {
  const page = await open(t, '/calls', [...three, calledBack], 2)
  assert.deepEqual(page.names(), ['Mom (2)'])
  await loadMoreCalls(); await settle()
  assert.deepEqual(page.names(), ['Mom (3)', 'Mom'])
})

for (const id of allThree) {
  test(`a link to any of the calls opens their row, which says when each of them was: ${id}`, async t => {
    const page = await open(t, `/calls?selected=${id}`, [answered('later', 0, lin), ...three])
    assert.deepEqual(page.names(), ['Lin', 'Mom (3)'])
    assert.deepEqual(page.current(), [false, true])
    assert.deepEqual(page.listed(), whenAllThree)
  })
}

test('opening the row leads to its latest call and marks what was not seen of it as read', async t => {
  const page = await open(t, '/calls', [missed('m3', 1), missed('m2', 4, { read: true }), missed('m1', 7)])
  await page.openRow(0)
  assert.equal(page.query().selected, 'm3')
  assert.deepEqual(page.requests, [['read', ['m3', 'm1']]])
})

test('missed calls stay unread until their row is open in front of somebody', async t => {
  const page = await open(t, '/calls?filter=missed', three)
  t.after(() => page.show('visible'))
  await page.show('hidden')
  await page.go('/calls?filter=missed&selected=m3')
  assert.deepEqual([page.unread(), page.requests], [[true], []])
  await page.show('visible')
  assert.deepEqual([page.unread(), page.requests], [[false], [['read', allThree]]])
})

test('a filter that hides the row leaves its details open as they are', async t => {
  const page = await open(t, '/calls?selected=m2', [...three, answered('talk', 9, lin)])
  await page.go('/calls?selected=m2&filter=outgoing')
  assert.deepEqual(page.names(), [])
  assert.deepEqual(page.listed(), whenAllThree)
})

test('what is done to the row is done to each of its calls, and deleting it says how many they are', async t => {
  const page = await open(t, '/calls?selected=m1', three)
  page.requests.length = 0
  await page.swipe(0, 'Mark unread')
  await page.press('Favorite')
  assert.deepEqual(page.requests, [['unread', allThree], ['favorite', allThree]])
  const question = await page.agree(page.swipe(0, 'Delete'))
  assert.match(question, /\b3 missed calls\b.*Mom/)
  assert.deepEqual(page.requests.at(-1), ['delete', allThree])
  assert.deepEqual([page.names(), page.query().selected], [[], undefined])
})

test('of several rows ticked at once every call is deleted, and the question counts the calls', async t => {
  const page = await open(t, '/calls', [...three, calledBack, answered('talk', 40, lin)])
  await page.press('Select')
  await page.tick(0); await page.tick(2)
  assert.match(await page.agree(page.inBatch('Delete')), /\b4\b/)
  assert.deepEqual(page.requests.at(-1), ['delete', [...allThree, 'talk']])
})

for (const path of ['/calls', '/']) {
  test(`a recorded call is marked as such, and deleting it says that its recordings go too: ${path}`, async t => {
    const page = await open(t, path, [{ ...calledBack, has_recordings: true }, missed('m0', 20)])
    assert.deepEqual(page.recorded(), [true, false])
    assert.match(await page.agree(page.swipe(0, 'Delete')), /call with “Mom” and its recordings/)
    assert.match(await page.agree(page.swipe(0, 'Delete')), /This call with “Mom” will be/)
  })
}

test('home closes a row that is marked as unread there', async t => {
  const page = await open(t, '/?item=call:m2', three)
  await page.swipe(0, 'Mark unread')
  assert.deepEqual([page.unread(), page.query().item, page.requests.at(-1)], [[true], undefined, ['unread', allThree]])
})

test('home shows the same rows, opens them from any of their calls and deletes all of them', async t => {
  const page = await open(t, '/?item=call:m1', [...three, calledBack])
  assert.deepEqual(page.names(), ['Mom (3)', 'Mom'])
  assert.deepEqual(page.current(), [true, false])
  assert.deepEqual(page.listed(), whenAllThree)
  assert.match(await page.agree(page.swipe(0, 'Delete')), /\b3 missed calls\b.*Mom/)
  assert.deepEqual(page.requests.at(-1), ['delete', allThree])
  assert.equal(page.query().item, undefined)
})

test('the latest activity with somebody counts missed calls in a row, and leaves out those that are open', async t => {
  const page = await open(t, '/calls?selected=out', [...three, calledBack, missed('m0', 20)])
  assert.deepEqual(page.activity(), ['Missed call (4)'])
  await page.openRow(0)
  assert.deepEqual(page.activity(), ['Outgoing', 'Missed call'])
})

test('a call that comes in while the row is open joins it there', async t => {
  const page = await open(t, '/calls?selected=m3', three)
  await page.dataChanged()
  page.history.unshift(missed('m4', 0))
  await page.dataChanged()
  assert.deepEqual([page.names(), page.current(), page.listed().length], [['Mom (4)'], [true], 4])
})

test('a row that is open can be marked as unread and stays so, until it is opened again', async t => {
  const page = await open(t, '/calls?selected=m3', three)
  await page.swipe(0, 'Mark unread')
  assert.deepEqual(page.unread(), [true])
  await page.openRow(0)
  assert.deepEqual(page.unread(), [false])
  assert.deepEqual(page.requests.map(([action]) => action), ['read', 'unread', 'read'])
})
