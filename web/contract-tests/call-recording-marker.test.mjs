import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import test from 'node:test'
import { gateway } from '../src/api/client.ts'
import { parseCalls } from '../src/api/normalize.ts'
import { deleteRecordings, recordingCatalogState, resetRecordingState } from '../src/state/recording.ts'
import { callsResource, loadCalls, loadMoreCalls, refreshCalls, resetWorkspaceState } from '../src/state/workspace.ts'

const recordedCall = {
  id: 'call-old',
  line_id: 'line-main',
  direction: 'incoming',
  remote_number: '+12025550199',
  started_at: '2026-07-01T12:00:00Z',
  duration_seconds: 30,
  missed: false,
  read: true,
  favorite: false,
  has_recordings: true
}

function page(items, nextCursor = '') {
  return { items, meta: { limit: 50, next_cursor: nextCursor, has_more: Boolean(nextCursor) } }
}

function restoreGateway(t) {
  const originalListCalls = gateway.listCalls
  const originalUpdateRecordings = gateway.updateRecordings
  t.after(() => {
    gateway.listCalls = originalListCalls
    gateway.updateRecordings = originalUpdateRecordings
    resetRecordingState()
    resetWorkspaceState()
  })
}

test('every call record states whether it has recordings', () => {
  const { items: [call] } = parseCalls({
    calls: [recordedCall],
    meta: { limit: 50, next_cursor: '', has_more: false }
  })
  assert.equal(call.has_recordings, true)

  const { has_recordings: _omitted, ...withoutFlag } = recordedCall
  assert.throws(
    () => parseCalls({ calls: [withoutFlag], meta: { limit: 50, next_cursor: '', has_more: false } }),
    /has_recordings/
  )
})

test('a call outside the loaded recording catalog still carries its recording marker and warning', async () => {
  const [calls, dashboard] = await Promise.all([
    readFile(new URL('../src/views/CallsView.vue', import.meta.url), 'utf8'),
    readFile(new URL('../src/views/DashboardView.vue', import.meta.url), 'utf8')
  ])
  for (const view of [calls, dashboard]) {
    assert.doesNotMatch(view, /recordingCatalogState/)
    assert.match(view, /:has-recording="(?:activity\.)?call\.has_recordings"/)
    assert.match(view, /has_recordings\s*\?\s*t\('calls\.deleteConfirmWithRecordings'/)
  }
})

test('deleting a listed call recording refreshes that call record from the server', async t => {
  const originalListCalls = gateway.listCalls
  const originalUpdateRecordings = gateway.updateRecordings
  t.after(() => {
    gateway.listCalls = originalListCalls
    gateway.updateRecordings = originalUpdateRecordings
    resetRecordingState()
    resetWorkspaceState()
  })
  let stored = { ...recordedCall }
  let callListRequests = 0
  gateway.listCalls = async () => {
    callListRequests += 1
    return page([{ ...stored }])
  }
  gateway.updateRecordings = async (action, recordings) => {
    assert.equal(action, 'delete')
    assert.deepEqual(recordings.map(recording => recording.call_id), ['call-old'])
    stored = { ...stored, has_recordings: false }
  }

  await loadCalls(true)
  assert.equal(callsResource.data[0].has_recordings, true)
  // The Recordings catalog never loaded this call's page.
  assert.deepEqual(recordingCatalogState.data, [])

  await deleteRecordings([{ call_id: 'call-old', id: 'segment-1' }])
  await new Promise(resolve => setTimeout(resolve, 0))

  assert.equal(callListRequests, 2)
  assert.equal(callsResource.data[0].has_recordings, false)
})

test('a call list refresh already in flight when recordings are deleted does not keep the old marker', async t => {
  restoreGateway(t)
  let stored = { ...recordedCall }
  const requests = []
  gateway.listCalls = () => {
    // Each request answers with the server state it was started against.
    const snapshot = { ...stored }
    return new Promise(resolve => requests.push(() => resolve(page([snapshot]))))
  }
  gateway.updateRecordings = async () => {
    stored = { ...stored, has_recordings: false }
  }

  const loaded = loadCalls(true)
  requests.shift()()
  await loaded
  // An event or focus refresh starts before the delete reaches the server.
  const earlier = refreshCalls()
  await deleteRecordings([{ call_id: 'call-old', id: 'segment-1' }])
  requests.shift()()
  await earlier
  await new Promise(resolve => setTimeout(resolve, 0))
  assert.equal(requests.length, 1)
  requests.shift()()
  await new Promise(resolve => setTimeout(resolve, 0))

  assert.equal(callsResource.data[0].has_recordings, false)
})

test('deleting recordings of a call on a later loaded page leaves no stale marker in the list', async t => {
  restoreGateway(t)
  const newer = { ...recordedCall, id: 'call-new', has_recordings: false }
  let stored = { ...recordedCall }
  gateway.listCalls = async (_filter, options) =>
    options?.cursor ? page([{ ...stored }]) : page([{ ...newer }], 'page-2')
  gateway.updateRecordings = async () => {
    stored = { ...stored, has_recordings: false }
  }

  await loadCalls(true)
  await loadMoreCalls()
  assert.equal(callsResource.data.find(call => call.id === 'call-old').has_recordings, true)

  await deleteRecordings([{ call_id: 'call-old', id: 'segment-1' }])
  await new Promise(resolve => setTimeout(resolve, 0))
  assert.ok(callsResource.data.every(call => call.has_recordings === false))

  await loadMoreCalls()
  assert.equal(callsResource.data.find(call => call.id === 'call-old').has_recordings, false)
})
