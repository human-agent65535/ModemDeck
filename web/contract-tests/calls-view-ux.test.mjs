import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import test from 'node:test'

const callsView = new URL('../src/views/CallsView.vue', import.meta.url)
const callHistoryListItem = new URL(
  '../src/components/CallHistoryListItem.vue',
  import.meta.url
)
const workspaceDetailHeader = new URL(
  '../src/components/workspace/WorkspaceDetailHeader.vue',
  import.meta.url
)

async function source() {
  return readFile(callsView, 'utf8')
}

test('call history marks the calls the server reports as recorded', async () => {
  const [calls, row] = await Promise.all([
    source(),
    readFile(callHistoryListItem, 'utf8')
  ])

  assert.match(calls, /import CallHistoryListItem from/)
  assert.match(
    row,
    /<CommunicationAvatar[\s\S]*channel="call"[\s\S]*:address="number"[\s\S]*:contact-id="contactId"/
  )
  assert.match(row, /class="call-list-item__avatar"/)
  assert.match(row, /AudioLines/)
  assert.doesNotMatch(row, /CassetteTape/)
  // The server marks each call record; the paginated recording catalog does not.
  assert.match(
    row,
    /v-if="calls\.some\(\(\{ has_recordings \}\) => has_recordings\)"[\s\S]*?class="call-list-item__recording"[\s\S]*?:aria-label="t\('calls\.hasRecording'\)"[\s\S]*?<AudioLines/
  )
  assert.match(calls, /loadRecordingEntries\(\)/)
})

test('call detail keeps communication and contact actions in one shared compact header', async () => {
  const [calls, detailHeader, detailActions] = await Promise.all([
    source(),
    readFile(workspaceDetailHeader, 'utf8'),
    readFile(
      new URL('../src/components/workspace/WorkspaceDetailActions.vue', import.meta.url),
      'utf8'
    )
  ])

  assert.match(
    calls,
    /<WorkspaceDetailHeader>[\s\S]*?<template #actions>[\s\S]*?<template #primary>\s*<CallbackActions :call="selected" @message="sendMessage" \/>/
  )
  assert.match(
    calls,
    /<template #identity>[\s\S]*?<ContactHeaderIdentity[\s\S]*?:number="callDisplayNumber\(selected\)"[\s\S]*?\/>[\s\S]*?<template #actions>[\s\S]*?<ContactNumberActions[\s\S]*?:contact-id="selected\.contact_id"[\s\S]*?compact/
  )
  assert.match(calls, /<FavoriteActionButton/)
  assert.doesNotMatch(calls, /<div class="call-detail__actions">/)
  assert.doesNotMatch(calls, /class="call-detail__contact-actions"/)
  assert.doesNotMatch(calls, /\.call-detail__command/)
  assert.match(
    detailActions,
    /@container \(max-width: 760px\)[\s\S]*?\.workspace-detail-command span\s*\{[^}]*display: none;/s
  )
  assert.match(detailHeader, /container-type: inline-size;/)
  assert.match(
    detailHeader,
    /\.workspace-detail-header__actions \{[\s\S]*gap: var\(--detail-action-gap\);/
  )
})
