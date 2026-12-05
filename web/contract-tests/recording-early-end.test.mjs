import assert from 'node:assert/strict'
import test from 'node:test'
import { h, nextTick } from 'vue'
import { createMemoryHistory, createRouter } from 'vue-router'
import { gateway } from '../src/api/client.ts'
import { parseCallRecordingsResponse, parseRecordingEntriesResponse } from '../src/api/contract.ts'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { i18n } from '../src/i18n/index.ts'
import { recordingListState, resetRecordingState } from '../src/state/recording.ts'
import { resetWorkspaceState } from '../src/state/workspace.ts'
import { findNodes, hasClass, loadComponent, mountComponent } from './helpers/component-harness.mjs'

const load = (name, components) => loadComponent(
  new URL(`../src/components/${name}.vue`, import.meta.url), { components }
)
const segment = {
  call_id: 'call-early-end',
  created_at: '2026-12-04T09:00:00Z',
  duration_ms: 1000,
  size_bytes: 200,
  status: 'ready'
}
const segments = [
  { ...segment, id: 'partial', segment_index: 1, failure_code: 'endpoint_io' },
  { ...segment, id: 'complete', segment_index: 2 },
  { ...segment, id: 'empty-code', segment_index: 3, failure_code: '' },
  { ...segment, id: 'failed', segment_index: 4, status: 'failed', failure_code: 'no_audio', size_bytes: 0 }
]
const endedEarly = node => node.tag === 'span' && node.text === 'Ended early'

test('call detail and playback mark only the recording that ended early', async t => {
  const previous = { ...recordingListState }
  Object.assign(recordingListState, {
    callID: segment.call_id, status: 'ready', data: parseCallRecordingsResponse({ segments })
  })

  const label = await load('RecordingEarlyEndLabel')
  const player = await load('RecordingPlayer', { './RecordingEarlyEndLabel.vue': label })
  const list = await load('RecordingList', { './RecordingPlayer.vue': player })
  const view = mountComponent(list, { props: { callId: segment.call_id }, plugins: [i18n] })
  for (const audio of findNodes(view.container, node => node.tag === 'audio')) {
    audio.pause = () => {}
  }
  t.after(() => {
    view.unmount()
    Object.assign(recordingListState, previous)
  })
  const [partial, complete, emptyCode, failed] = findNodes(view.container, node => node.tag === 'li')
  const [playback] = findNodes(partial, node => node.props.role === 'group')
  const [badge] = findNodes(playback, endedEarly)
  assert.ok(badge, 'the playable partial segment has a status inside the playback group')
  assert.equal(badge.props['aria-hidden'], undefined)
  assert.equal(findNodes(partial, node => node.tag === 'audio').length, 1)
  assert.equal(
    findNodes(partial, node => node.tag === 'a' && node.props.download)[0].props.href,
    '/api/v1/calls/call-early-end/recordings/partial/download'
  )
  assert.equal(findNodes(partial, node => node.text?.includes('endpoint_io')).length, 0)
  for (const recording of [complete, emptyCode, failed]) {
    assert.equal(findNodes(recording, endedEarly).length, 0)
  }
  assert.equal(findNodes(failed, node => node.tag === 'audio' || node.tag === 'a').length, 0)
  assert.equal(findNodes(failed, node => node.text === i18n.global.t('recordings.failed')).length, 1)
})

test('the recordings catalog shows the early end status in the row and selected player', async t => {
  const call = {
    id: segment.call_id, line_id: 'line-fixture-main', direction: 'incoming',
    remote_number: '+819012345678', started_at: segment.created_at, missed: false
  }
  const page = parseRecordingEntriesResponse({
    recordings: segments.map(segment => ({
      segment, call, playable: segment.status === 'ready', favorite: false
    })),
    meta: { limit: 50, next_cursor: '', has_more: false }
  })
  const fixture = createFixtureGateway()
  t.mock.method(gateway, 'listRecordings', async () => page)
  t.mock.method(gateway, 'getBootstrap', fixture.getBootstrap)
  t.mock.method(gateway, 'listContactIndex', fixture.listContactIndex)
  t.after(() => {
    resetRecordingState()
    resetWorkspaceState()
  })

  const router = createRouter({ history: createMemoryHistory(), routes: [
    { name: 'recordings', path: '/recordings', component: {} },
    { name: 'calls', path: '/calls', component: {} }
  ] })
  await router.push('/recordings?selected=partial')
  const label = await load('RecordingEarlyEndLabel')
  const player = await load('RecordingPlayer', { './RecordingEarlyEndLabel.vue': label })
  const catalog = await loadComponent(new URL('../src/views/RecordingsView.vue', import.meta.url), {
    components: {
      '../components/RecordingEarlyEndLabel.vue': label,
      '../components/RecordingPlayer.vue': player,
      '../components/workspace/WorkspaceMasterDetail.vue': {
        setup: (_props, { slots }) => () => h('div', [slots.list?.(), slots.detail?.()])
      }
    }
  })
  const view = mountComponent(catalog, { plugins: [router, i18n] })
  try {
    await new Promise(resolve => setImmediate(resolve))
    await nextTick()
    const rows = findNodes(view.container, node => hasClass(node, 'recording-list-item'))
    assert.equal(rows.length, segments.length)
    const markedRows = rows.filter(row => findNodes(row, endedEarly).length > 0)
    assert.equal(markedRows.length, 1)
    assert.equal(markedRows[0].props['aria-current'], 'true')
    const [playback] = findNodes(view.container, node => node.props.role === 'group')
    assert.equal(findNodes(playback, endedEarly).length, 1)
  } finally {
    for (const audio of findNodes(view.container, node => node.tag === 'audio')) {
      audio.pause = () => {}
    }
    view.unmount()
  }
})
