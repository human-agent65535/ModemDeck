import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import test from 'node:test'
import { COMPACT_WORKSPACE_QUERY } from '../src/utils/breakpoints.ts'

async function source(path) {
  return readFile(new URL(path, import.meta.url), 'utf8')
}

test('phone and tablet list rows expose native-style swipe actions', async () => {
  const swipeRow = await source('../src/components/SwipeActionRow.vue')

  assert.equal(COMPACT_WORKSPACE_QUERY, '(max-width: 1100px)')
  assert.match(swipeRow, /window\.matchMedia\(COMPACT_WORKSPACE_QUERY\)\.matches/)
  assert.match(swipeRow, /event\.pointerType !== 'touch' && event\.pointerType !== 'pen'/)
  assert.match(swipeRow, /side === 'read' \? ACTION_WIDTH : -ACTION_WIDTH/)
  assert.match(swipeRow, /const GESTURE_SLOP = 10/)
  assert.match(swipeRow, /const HORIZONTAL_DOMINANCE = 1\.25/)
  assert.match(swipeRow, /absoluteX >= absoluteY \* HORIZONTAL_DOMINANCE/)
  assert.match(swipeRow, /@pointercancel="onPointerCancel"/)
  assert.doesNotMatch(swipeRow, /@pointercancel="onPointerEnd"/)
  assert.match(swipeRow, /@media \(max-width: 1100px\)/)
  assert.match(
    swipeRow,
    /\.swipe-action-row__surface \{\s*touch-action: pan-y;/
  )
  assert.match(
    swipeRow,
    /\.swipe-action-row\.is-revealing-read \.swipe-action-row__action--read,[\s\S]*\.swipe-action-row\.is-revealing-delete \.swipe-action-row__action--delete \{\s*display: flex;/
  )
})

test('detail deletion is a labelled item in the More menu for pointer and touch alike', async () => {
  const views = await Promise.all([
    source('../src/views/MessagesView.vue'),
    source('../src/views/CallsView.vue'),
    source('../src/views/ContactsView.vue'),
    source('../src/views/RecordingsView.vue')
  ])

  for (const view of views) {
    assert.match(view, /<template[^>]*#secondary>[\s\S]*class="icon-button icon-button--danger[\s\S]*workspace-detail-action__label/)
    assert.doesNotMatch(view, /\.desktop-delete-action \{\s*display: none;/)
  }
})

test('dashboard activity exposes the same read and delete actions as communication lists', async () => {
  const [dashboard, messages, calls] = await Promise.all([
    source('../src/views/DashboardView.vue'),
    source('../src/views/MessagesView.vue'),
    source('../src/views/CallsView.vue')
  ])

  assert.match(dashboard, /import SwipeActionRow from/)
  assert.match(
    dashboard,
    /<SelectableListRow[\s\S]*v-for="activity in activities"[\s\S]*<SwipeActionRow[\s\S]*:can-read="activityHasReadState\(activity\)"[\s\S]*@read="toggleActivityRead\(activity\)"[\s\S]*@delete="removeActivity\(activity\)"/
  )
  assert.match(dashboard, /await deleteConversations\(\[activity\.thread\]\)/)
  assert.match(dashboard, /await deleteCall\(activity\.call\)/)
  assert.match(dashboard, /forgetCallRecordings\(activity\.call\.id\)/)
  assert.match(
    dashboard,
    /selectionKey\.value === activity\.key[\s\S]*router\.replace\(\{ name: 'dashboard' \}\)/
  )
  assert.doesNotMatch(messages, /selectedThread && !composingNew && !embedded/)
  assert.doesNotMatch(
    calls,
    /<button\s+v-if="!embedded"\s+class="icon-button icon-button--danger desktop-delete-action"/
  )
})
