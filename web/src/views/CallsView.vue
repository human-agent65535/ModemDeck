<script setup lang="ts">
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue'
import { useI18n } from 'vue-i18n'
import { useRoute, useRouter } from 'vue-router'
import {
  LoaderCircle,
  Mail,
  MailOpen,
  MessageSquareText,
  Phone,
  Star,
  Trash2
} from '@lucide/vue'
import BatchActionBar from '../components/BatchActionBar.vue'
import type { CallFilter, CallRecord } from '../api/types'
import CallHistoryListItem from '../components/CallHistoryListItem.vue'
import ContactHeaderIdentity from '../components/ContactHeaderIdentity.vue'
import ContactNumberActions from '../components/ContactNumberActions.vue'
import FavoriteFilterButton from '../components/FavoriteFilterButton.vue'
import InfiniteScrollTrigger from '../components/InfiniteScrollTrigger.vue'
import LineSelector from '../components/LineSelector.vue'
import LineTag from '../components/LineTag.vue'
import ListSkeleton from '../components/ListSkeleton.vue'
import LoadFailure from '../components/LoadFailure.vue'
import ListSelectionToggle from '../components/ListSelectionToggle.vue'
import RecentActivitySection from '../components/RecentActivitySection.vue'
import RecordingList from '../components/RecordingList.vue'
import SearchField from '../components/SearchField.vue'
import SelectableListRow from '../components/SelectableListRow.vue'
import StatePanel from '../components/StatePanel.vue'
import SwipeActionRow from '../components/SwipeActionRow.vue'
import LoadingSkeletonBoundary from '../components/skeletons/LoadingSkeletonBoundary.vue'
import WorkspaceDetailSkeleton from '../components/skeletons/WorkspaceDetailSkeleton.vue'
import CommunicationListToolbar from '../components/workspace/CommunicationListToolbar.vue'
import FavoriteActionButton from '../components/workspace/FavoriteActionButton.vue'
import WorkspaceDetailActions from '../components/workspace/WorkspaceDetailActions.vue'
import WorkspaceDetailHeader from '../components/workspace/WorkspaceDetailHeader.vue'
import WorkspaceDetailPane from '../components/workspace/WorkspaceDetailPane.vue'
import WorkspaceListHeader from '../components/workspace/WorkspaceListHeader.vue'
import WorkspaceMasterDetail from '../components/workspace/WorkspaceMasterDetail.vue'
import { useInitialLoadBarrier } from '../composables/useInitialLoadBarrier'
import { useDurablePageRefresh } from '../composables/useDurablePageRefresh'
import { useListArrivals } from '../composables/useListArrivals'
import { useListSelection } from '../composables/useListSelection'
import { skeletonPreviewEnabled } from '../composables/useSkeletonPreview'
import { messageComposeRoute } from '../router/messageRoute'
import { attempt } from '../state/attempt'
import { requestConfirmation } from '../state/confirmation'
import { callState, requestActiveCallRefresh } from '../state/call'
import {
  loadRecordingEntries,
  forgetCallRecordings,
  refreshRecordingWorkspace
} from '../state/recording'
import { openDialerAndCall } from '../state/ui'
import {
  bootstrapResource,
  callsResource,
  callsPagination,
  capabilityReason,
  communicationPeerName,
  contactIDForRecord,
  defaultLineID,
  deleteCalls,
  displayPhoneNumber,
  lineFallbackFor,
  lineForKey,
  lineKey,
  loadBootstrap,
  loadCalls,
  loadMoreCalls,
  loadContactIndex,
  CONTACT_NAME_FIRST,
  refreshCalls,
  resetMissingLineFilter,
  setCallsFavorite,
  updateMissedCallsReadState
} from '../state/workspace'
import {
  callRowDeletionMessage,
  callRows,
  hasUnreadCall,
  isFavoriteRow,
  type CallRow
} from '../utils/callRows'
import { callOutcomeLabel, formatCompletedDuration, formatDateTime } from '../utils/format'
import { isContactPhoneCandidate } from '../utils/communicationAddress'
import { lineTagLine } from '../utils/lineIdentity'
import { communicationQuery, matchesCommunicationQuery } from '../utils/communicationSearch'
import { serverCodeMessage } from '../utils/errorMessage'

const props = withDefaults(
  defineProps<{
    embeddedCallId?: string
  }>(),
  {
    embeddedCallId: ''
  }
)
const emit = defineEmits<{
  close: []
  message: [request: { number: string; name: string; contextLineKey: string }]
}>()

const route = useRoute()
const router = useRouter()
const { t } = useI18n()
const search = ref('')
const filter = ref<CallFilter>(
  props.embeddedCallId ? 'all' : callFilterFromRoute(route.query.filter)
)
const lineFilterKey = ref('all')
const favoriteOnly = ref(
  !props.embeddedCallId && route.query.favorite === '1'
)
const deletingCallID = ref('')
const favoritePendingCallID = ref('')
const batchBusy = ref(false)
const manuallyUnreadCallIDs = ref(new Set<string>())
const selection = useListSelection<CallRow>(([latest]) => latest.id)
const selecting = selection.active
const selectionCount = selection.count
const { loading: initialLoading, waitFor: waitForInitialLoad } = useInitialLoadBarrier()
useDurablePageRefresh(
  () => Promise.all([
    refreshCalls(),
    refreshRecordingWorkspace(false)
  ]),
  { enabled: () => route.name === 'calls' }
)
const callArrivals = useListArrivals(
  () => ({
    items: callsResource.data,
    ready: callsResource.status === 'ready',
    animate: !callsPagination.loadingMore
  }),
  call => call.id
)
const lines = computed(() => bootstrapResource.data?.lines || [])

const filters = computed<Array<{ value: CallFilter; label: string }>>(() => [
  { value: 'all', label: t('common.all') },
  { value: 'missed', label: t('calls.missed') },
  { value: 'incoming', label: t('dashboard.incoming') },
  { value: 'outgoing', label: t('dashboard.outgoing') }
])

const filteredCalls = computed(() => {
  const query = communicationQuery(search.value)
  const filteredLine =
    lineFilterKey.value === 'all'
      ? undefined
      : lines.value.find(line => lineKey(line) === lineFilterKey.value)
  return callsResource.data.filter(call => {
    const callLine = lineForKey(call.line_id)
    const matchesFilter =
      filter.value === 'all' ||
      (filter.value === 'missed' && call.missed) ||
      (filter.value === 'incoming' && call.direction === 'incoming') ||
      (filter.value === 'outgoing' && call.direction === 'outgoing')
    const matchesLine =
      !filteredLine || (callLine ? lineKey(callLine) === lineFilterKey.value : false)
    const matchesSearch =
      !query.text ||
      matchesCommunicationQuery(query, {
        // The shown name may be the saved contact's, so both are searchable.
        names: [displayName(call), call.display_name],
        numbers: [call.remote_number]
      })
    return (
      matchesFilter &&
      matchesLine &&
      matchesSearch &&
      (!favoriteOnly.value || call.favorite)
    )
  })
})
const rows = computed(() => callRows(filteredCalls.value))
const embedded = computed(() => Boolean(props.embeddedCallId))
const selectedId = computed(() =>
  props.embeddedCallId ||
  (typeof route.query.selected === 'string' ? route.query.selected : '')
)
// Named by any of its calls. While a filter hides the row, it is what the whole list would show.
const selectedRow = computed(() => {
  const named = (row: CallRow) => row.some(call => call.id === selectedId.value)
  return rows.value.find(named) ?? callRows(callsResource.data).find(named)
})
const selected = computed(() => selectedRow.value?.[0])
const selectedIsContactable = computed(() =>
  Boolean(selected.value && isContactPhoneCandidate(selected.value.remote_number))
)
const selectedContactID = computed(() => selected.value && callContactID(selected.value))

function callContactID(call: CallRecord): string | undefined {
  return contactIDForRecord(call.remote_number, call.line_id, call.contact_id)
}
const dialUnavailable = computed(() => capabilityReason('dial'))
const messageUnavailable = computed(() => capabilityReason('message'))
const batchCalls = computed(() => selection.selected(rows.value).flat())
const batchMissedCalls = computed(() => batchCalls.value.filter(call => call.missed))
const batchHasUnread = computed(() => hasUnreadCall(batchCalls.value))
const batchAllFavorite = computed(
  () =>
    batchCalls.value.length > 0 &&
    batchCalls.value.every(call => call.favorite)
)

function callFilterFromRoute(value: unknown): CallFilter {
  return value === 'missed' || value === 'incoming' || value === 'outgoing'
    ? value
    : 'all'
}

function callFilterQuery(
  value = filter.value,
  favorite = favoriteOnly.value
): { filter?: CallFilter; favorite?: '1' } {
  return {
    ...(value === 'all' ? {} : { filter: value }),
    ...(favorite ? { favorite: '1' as const } : {})
  }
}

function setFilter(value: CallFilter): void {
  filter.value = value
  if (embedded.value) return
  void router.replace({
    name: 'calls',
    query: {
      ...(selectedId.value ? { selected: selectedId.value } : {}),
      ...callFilterQuery(value)
    }
  })
}

// An empty result offers the way back instead of a dead end.
function clearFilters(): void {
  search.value = ''
  lineFilterKey.value = 'all'
  setFilter('all')
  setFavoriteFilter(false)
}

function setFavoriteFilter(value: boolean): void {
  favoriteOnly.value = value
  if (embedded.value) return
  void router.replace({
    name: 'calls',
    query: {
      ...(selectedId.value ? { selected: selectedId.value } : {}),
      ...callFilterQuery(filter.value, value)
    }
  })
}

function displayName(call: CallRecord): string {
  return communicationPeerName(
    { number: call.remote_number, lineID: call.line_id, recordName: call.display_name },
    CONTACT_NAME_FIRST
  )
}

function callDisplayNumber(call: CallRecord): string {
  return displayPhoneNumber(call.remote_number, call.line_id)
}

function actionLineKey(call: CallRecord): string {
  const line = lines.value.find(candidate => lineKey(candidate) === call.line_id)
  return line ? call.line_id : ''
}

function selectCall(row: CallRow): void {
  if (row === selectedRow.value) seeSelectedCalls()
  else void router.push({ name: 'calls', query: { selected: row[0].id, ...callFilterQuery() } })
}

async function setCallsRead(calls: CallRecord[], read: boolean, about: string): Promise<void> {
  const insertedManualIDs: string[] = []
  if (!read) {
    for (const call of calls) {
      if (!manuallyUnreadCallIDs.value.has(call.id)) insertedManualIDs.push(call.id)
      manuallyUnreadCallIDs.value.add(call.id)
    }
  }
  const marked = await attempt(about, read ? t('common.markRead') : t('common.markUnread'), () =>
    updateMissedCallsReadState(calls, read)
  )
  const outdated = marked ? (read ? calls.map(call => call.id) : []) : insertedManualIDs
  for (const id of outdated) manuallyUnreadCallIDs.value.delete(id)
}

function toggleMissedCallRead(row: CallRow): Promise<void> {
  return setCallsRead(row, hasUnreadCall(row), `call-read:${row[0].id}`)
}

async function toggleCallFavorite(row: CallRow): Promise<void> {
  const [latest] = row
  if (favoritePendingCallID.value) return
  favoritePendingCallID.value = latest.id
  const favorite = !isFavoriteRow(row)
  await attempt(`call-favorite:${latest.id}`, t('common.favoriteFailed'), async () => {
    await setCallsFavorite(row, favorite)
    if (!favorite && favoriteOnly.value && row.some(call => call.id === selectedId.value)) {
      await router.replace({ name: 'calls', query: callFilterQuery() })
    }
  })
  favoritePendingCallID.value = ''
}

async function removeCall(row: CallRow): Promise<void> {
  const [latest] = row
  const confirmed = await requestConfirmation({
    title: t('calls.deleteConfirmTitle'),
    message: callRowDeletionMessage(row, displayName(latest)),
    confirmLabel: t('common.delete'),
    tone: 'danger'
  })
  if (!confirmed) return
  deletingCallID.value = latest.id
  await attempt(`call-delete:${latest.id}`, t('calls.deleteFailed'), async () => {
    await deleteCalls(row)
    for (const call of row) forgetCallRecordings(call.id)
    if (row.some(call => call.id === selectedId.value)) {
      if (embedded.value) emit('close')
      else await router.replace({ name: 'calls', query: callFilterQuery() })
    }
  })
  deletingCallID.value = ''
}

async function batchSetRead(read: boolean): Promise<void> {
  const calls = batchMissedCalls.value
  if (batchBusy.value || calls.length === 0) return
  batchBusy.value = true
  await setCallsRead(calls, read, 'calls-read')
  batchBusy.value = false
}

async function batchSetFavorite(favorite: boolean): Promise<void> {
  const calls = batchCalls.value
  if (batchBusy.value || calls.length === 0) return
  batchBusy.value = true
  await attempt('calls-favorite', t('common.favoriteFailed'), async () => {
    await setCallsFavorite(calls, favorite)
    if (!favorite && favoriteOnly.value) {
      if (calls.some(call => call.id === selectedId.value)) {
        await router.replace({ name: 'calls', query: callFilterQuery() })
      }
      selection.clear()
    }
  })
  batchBusy.value = false
}

async function batchDelete(): Promise<void> {
  const calls = batchCalls.value
  if (batchBusy.value || calls.length === 0) return
  const confirmed = await requestConfirmation({
    title: t('calls.deleteSelectedTitle'),
    message: calls.some(call => call.has_recordings)
      ? t('calls.deleteSelectedWithRecordings', { count: calls.length })
      : t('calls.deleteSelectedMessage', { count: calls.length }),
    confirmLabel: t('common.delete'),
    tone: 'danger'
  })
  if (!confirmed) return
  batchBusy.value = true
  await attempt('calls-delete', t('calls.deleteFailed'), async () => {
    const deleted = new Set(calls.map(call => call.id))
    await deleteCalls(calls)
    for (const call of calls) forgetCallRecordings(call.id)
    if (deleted.has(selectedId.value)) {
      await router.replace({ name: 'calls', query: callFilterQuery() })
    }
    selection.exit()
  })
  batchBusy.value = false
}

function callBack(call: CallRecord): void {
  if (dialUnavailable.value || !isContactPhoneCandidate(call.remote_number)) return
  openDialerAndCall(call.remote_number, displayName(call), call.line_id)
}

function callActionLabel(call: CallRecord): string {
  return call.direction === 'outgoing'
    ? t('calls.callAgain')
    : t('dashboard.callBack')
}

function callActionAriaLabel(call: CallRecord): string {
  return call.direction === 'outgoing'
    ? t('calls.callAgainName', { name: displayName(call) })
    : t('calls.callBackName', { name: displayName(call) })
}

function sendMessage(call: CallRecord): void {
  if (messageUnavailable.value || !isContactPhoneCandidate(call.remote_number)) return
  const selectedLineKey = actionLineKey(call)
  if (embedded.value) {
    emit('message', {
      number: call.remote_number,
      name: displayName(call),
      contextLineKey: selectedLineKey
    })
    return
  }
  void router.push(
    messageComposeRoute({
      recipient: call.remote_number,
      name: displayName(call),
      lineKey: selectedLineKey
    })
  )
}

// Selection is cleared by the filter watch below when this resets the filter.
watch(lines, availableLines => resetMissingLineFilter(lineFilterKey, availableLines))

watch([search, lineFilterKey, favoriteOnly], () => selection.clear())

watch(rows, shown => selection.reconcile(shown))

watch(
  () => route.query.filter,
  value => {
    if (!embedded.value) {
      filter.value = callFilterFromRoute(value)
      selection.clear()
    }
  }
)

watch(
  () => route.query.favorite,
  value => {
    if (!embedded.value) favoriteOnly.value = value === '1'
  }
)

watch(
  [
    selectedId,
    selected,
    () => callsResource.status,
    () => callsPagination.hasMore,
    () => callsPagination.loadingMore
  ],
  ([id, call, status, hasMore, loadingMore]) => {
    if (
      !embedded.value &&
      id &&
      !call &&
      status === 'ready' &&
      hasMore &&
      !loadingMore
    ) {
      void loadMoreCalls()
    }
  }
)

function acknowledgeSelectedMissedCall(): void {
  const row = selectedRow.value
  if (
    !row ||
    !hasUnreadCall(row.filter(call => !manuallyUnreadCallIDs.value.has(call.id))) ||
    document.visibilityState !== 'visible' ||
    !document.hasFocus()
  ) return
  void setCallsRead(row, true, `call-read:${row[0].id}`)
}

/** Whoever opens calls sees them, also after marking them as unread. */
function seeSelectedCalls(): void {
  for (const { id } of selectedRow.value ?? []) manuallyUnreadCallIDs.value.delete(id)
  acknowledgeSelectedMissedCall()
}

function onCallDocumentVisibilityChange(): void {
  if (document.visibilityState === 'visible') acknowledgeSelectedMissedCall()
}

function onCallWindowFocus(): void {
  acknowledgeSelectedMissedCall()
}

watch(
  [selectedId, selectedRow],
  ([id], [previousID]) => {
    if (id !== previousID) seeSelectedCalls()
    else acknowledgeSelectedMissedCall()
  },
  { immediate: true }
)

onMounted(() => {
  window.addEventListener('focus', onCallWindowFocus)
  document.addEventListener('visibilitychange', onCallDocumentVisibilityChange)
  void waitForInitialLoad(
    embedded.value
      ? [
          () => loadBootstrap(),
          () => loadCalls(),
          () => loadContactIndex(),
          () => loadRecordingEntries()
        ]
      : [
          () => loadBootstrap(),
          () => refreshCalls(),
          () => loadContactIndex(),
          () => refreshRecordingWorkspace(false)
        ]
  )
})

onBeforeUnmount(() => {
  window.removeEventListener('focus', onCallWindowFocus)
  document.removeEventListener('visibilitychange', onCallDocumentVisibilityChange)
})
</script>

<template>
  <WorkspaceMasterDetail
    class="calls-workspace"
    :has-selection="Boolean(selected)"
    :embedded="embedded"
    :batch-selecting="selecting"
  >
    <template #list>
      <WorkspaceListHeader
        :title="t('shell.calls')"
        :more="callsPagination.hasMore"
        compact-mode="hidden"
        :count="
          !initialLoading && callsResource.status === 'ready'
            ? filteredCalls.length
            : undefined
        "
      />
      <CommunicationListToolbar
        class="pane-search--calls"
        :has-line-filter="lines.length > 1"
      >
        <template #primary>
          <ListSelectionToggle
            :active="selecting"
            :label="t('common.selectMultiple')"
            :done-label="t('common.done')"
            :disabled="callsResource.status !== 'ready' || callsResource.data.length === 0"
            @toggle="selection.toggleMode"
          />
          <SearchField
            v-model="search"
            :placeholder="t('common.search')"
          />
          <LineSelector
            v-if="lines.length > 1"
            v-model="lineFilterKey"
            class="call-line-filter"
            :lines="lines"
            :default-line-id="defaultLineID"
            :label="t('calls.lineFilter')"
            include-all
            filter-mode
            :all-label="t('calls.allLines')"
            :all-description="t('calls.allLinesDescription')"
          />
        </template>
        <template #filters>
          <div class="segmented-control" role="group" :aria-label="t('calls.filter')">
            <button
              v-for="item in filters"
              :key="item.value"
              type="button"
              :class="{ 'is-active': filter === item.value }"
              :aria-pressed="filter === item.value"
              @click="setFilter(item.value)"
            >
              {{ item.label }}
            </button>
          </div>
          <FavoriteFilterButton
            :active="favoriteOnly"
            :label="t('common.favoriteOnly')"
            @toggle="setFavoriteFilter(!favoriteOnly)"
          />
        </template>
      </CommunicationListToolbar>
      <div
        v-if="callState.syncStatus === 'loading' && !initialLoading"
        class="call-sync-status"
        role="status"
      >
        <LoaderCircle class="spin" :size="14" />
        {{ t('calls.connecting') }}
      </div>
      <LoadFailure
        v-else-if="callState.syncStatus === 'error' || callState.syncStatus === 'forbidden'"
        :forbidden="callState.syncStatus === 'forbidden'"
        @retry="requestActiveCallRefresh"
      >
        <div class="call-sync-status call-sync-status--error" role="alert">
          {{ callState.syncError }}
        </div>
      </LoadFailure>

      <LoadingSkeletonBoundary
        :loading="initialLoading || callsResource.status === 'loading'"
      >
        <template #skeleton>
          <ListSkeleton :label="t('calls.loading')" />
        </template>
        <StatePanel
          v-if="callsResource.status === 'forbidden'"
          state="forbidden"
          :title="t('calls.forbidden')"
          :detail="callsResource.error"
        />
        <StatePanel
          v-else-if="callsResource.status === 'error'"
          state="error"
          :title="t('calls.loadFailed')"
          :detail="callsResource.error"
          retryable
          @retry="loadCalls(true)"
        />
        <div v-else class="item-list">
        <StatePanel
          v-if="
            filteredCalls.length === 0 &&
            !callsPagination.hasMore &&
            !callsPagination.loadingMore
          "
          state="empty"
          :title="
            search || filter !== 'all' || favoriteOnly || lineFilterKey !== 'all'
              ? t('calls.noMatches')
              : t('calls.empty')
          "
        >
          <template
            v-if="search || filter !== 'all' || favoriteOnly || lineFilterKey !== 'all'"
            #actions
          >
            <button class="secondary-button" type="button" @click="clearFilters">
              {{ t('common.clearFilters') }}
            </button>
          </template>
        </StatePanel>
        <template v-else>
          <SelectableListRow
            v-for="row in rows"
            :key="row[0].id"
            :active="selecting"
            :selected="selection.has(row)"
            :arriving="callArrivals.isArriving(row[0].id)"
            :label="t('common.selectItem', { name: displayName(row[0]) })"
            @toggle="selection.toggle(row)"
          >
            <SwipeActionRow
              :can-read="row[0].missed"
              :read-mode="hasUnreadCall(row) ? 'read' : 'unread'"
              :read-label="
                hasUnreadCall(row)
                  ? t('common.markRead')
                  : t('common.markUnread')
              "
              :delete-label="t('common.delete')"
              :disabled="
                selecting ||
                Boolean(deletingCallID) ||
                favoritePendingCallID === row[0].id
              "
              @read="toggleMissedCallRead(row)"
              @delete="removeCall(row)"
            >
              <CallHistoryListItem
                :calls="row"
                :name="displayName(row[0])"
                :number="callDisplayNumber(row[0])"
                :contact-id="callContactID(row[0])"
                :contact-bound="Boolean(callContactID(row[0]))"
                :line="lineTagLine(lineForKey(row[0].line_id), row[0].line_id)"
                :line-fallback="lineFallbackFor(row[0].line_id)"
                :selected="row === selectedRow"
                @select="selectCall(row)"
              />
            </SwipeActionRow>
          </SelectableListRow>
        </template>
        <InfiniteScrollTrigger
          :has-more="callsPagination.hasMore"
          :loading="callsPagination.loadingMore"
          :error="callsPagination.error"
          :loading-label="t('calls.loading')"
          :retry-label="t('common.retry')"
          @load="loadMoreCalls"
        />
        </div>
      </LoadingSkeletonBoundary>
      <BatchActionBar
        v-if="selecting"
        :selected="selectionCount"
        :total="rows.length"
        :selected-label="t('common.selectedCount', { count: selectionCount })"
        :select-all-label="t('common.selectAll')"
        :clear-all-label="t('common.clearAll')"
        :done-label="t('common.done')"
        :busy="batchBusy"
        @select-all="selection.selectAll(rows)"
        @done="selection.exit"
      >
        <button
          v-if="batchMissedCalls.length > 0"
          type="button"
          :disabled="batchBusy"
          :title="batchHasUnread ? t('common.markRead') : t('common.markUnread')"
          @click="batchSetRead(batchHasUnread)"
        >
          <MailOpen v-if="batchHasUnread" :size="17" />
          <Mail v-else :size="17" />
          <span>
            {{ batchHasUnread ? t('common.markRead') : t('common.markUnread') }}
          </span>
        </button>
        <button
          v-if="batchCalls.length > 0"
          type="button"
          :disabled="batchBusy"
          :title="
            batchAllFavorite
              ? t('common.unfavorite')
              : t('common.favorite')
          "
          @click="batchSetFavorite(!batchAllFavorite)"
        >
          <Star
            :size="17"
            :fill="batchAllFavorite ? 'currentColor' : 'none'"
          />
          <span>
            {{
              batchAllFavorite
                ? t('common.unfavorite')
                : t('common.favorite')
            }}
          </span>
        </button>
        <button
          v-if="batchCalls.length > 0"
          class="is-danger"
          type="button"
          :disabled="batchBusy"
          :title="t('common.delete')"
          @click="batchDelete"
        >
          <Trash2 :size="17" />
          <span>{{ t('common.delete') }}</span>
        </button>
      </BatchActionBar>
    </template>

    <template #detail>
      <WorkspaceDetailPane
        :content-key="initialLoading || skeletonPreviewEnabled ? null : selected && selectedId"
      >
        <template v-if="selectedRow && selected">
          <WorkspaceDetailHeader>
          <template #identity>
            <ContactHeaderIdentity
              :name="displayName(selected)"
              :number="callDisplayNumber(selected)"
              :contact-id="selectedContactID"
              :contact-bound="Boolean(selectedContactID)"
              :line="lineTagLine(lineForKey(selected.line_id), selected.line_id)"
              :line-fallback="lineFallbackFor(selected.line_id)"
            />
          </template>
          <template #actions>
            <WorkspaceDetailActions>
              <template #primary>
                <button
                  v-if="selectedIsContactable"
                  class="workspace-detail-command workspace-detail-command--primary"
                  type="button"
                  :disabled="Boolean(dialUnavailable)"
                  :title="dialUnavailable || callActionLabel(selected)"
                  :aria-label="callActionAriaLabel(selected)"
                  @click="callBack(selected)"
                >
                  <Phone :size="17" />
                  <span>{{ callActionLabel(selected) }}</span>
                </button>
                <button
                  v-if="selectedIsContactable"
                  class="workspace-detail-command"
                  type="button"
                  :disabled="Boolean(messageUnavailable)"
                  :title="messageUnavailable || t('messages.sendMessage')"
                  :aria-label="t('calls.messageName', { name: displayName(selected) })"
                  @click="sendMessage(selected)"
                >
                  <MessageSquareText :size="17" />
                  <span>{{ t('dashboard.message') }}</span>
                </button>
              </template>
              <template #secondary>
                <ContactNumberActions
                  :number="selected.remote_number"
                  :line-id="selected.line_id"
                  :contact-id="selected.contact_id"
                  compact
                />
                <button
                  class="icon-button icon-button--danger desktop-delete-action"
                  type="button"
                  :disabled="Boolean(deletingCallID)"
                  :title="t('calls.delete')"
                  @click="removeCall(selectedRow)"
                >
                  <Trash2 :size="18" />
                  <span class="workspace-detail-action__label">{{ t('calls.delete') }}</span>
                </button>
              </template>
              <template #trailing>
                <FavoriteActionButton
                  :active="isFavoriteRow(selectedRow)"
                  :disabled="Boolean(favoritePendingCallID)"
                  :activate-label="t('common.favorite')"
                  :deactivate-label="t('common.unfavorite')"
                  @toggle="toggleCallFavorite(selectedRow)"
                />
              </template>
            </WorkspaceDetailActions>
          </template>
        </WorkspaceDetailHeader>

        <div class="call-detail">
          <section class="detail-section detail-facts">
            <h3>{{ t('dashboard.callDetails') }}</h3>
            <dl>
              <div>
                <dt>{{ t('dashboard.direction') }}</dt>
                <dd>{{ callOutcomeLabel(selected) }}</dd>
              </div>
              <div>
                <dt>{{ t('dashboard.time') }}</dt>
                <dd class="call-detail__times">
                  <time v-for="call in selectedRow" :key="call.id" :datetime="call.started_at">
                    {{ formatDateTime(call.started_at) }}
                  </time>
                </dd>
              </div>
              <div>
                <dt>{{ t('dashboard.duration') }}</dt>
                <dd>
                  {{
                    selected.missed
                      ? t('dashboard.notConnected')
                      : formatCompletedDuration(selected.duration_seconds)
                  }}
                </dd>
              </div>
              <div>
                <dt>{{ t('dashboard.line') }}</dt>
                <dd>
                  <LineTag
                    :line="lineTagLine(lineForKey(selected.line_id), selected.line_id)"
                    :fallback="lineFallbackFor(selected.line_id)"
                  />
                </dd>
              </div>
              <div v-if="selected.failure_reason">
                <dt>{{ t('dashboard.result') }}</dt>
                <dd :title="selected.failure_reason">
                  {{ serverCodeMessage(selected.failure_reason, t('calls.failed')) }}
                </dd>
              </div>
            </dl>
          </section>

          <RecordingList :call-id="selected.id" />

          <RecentActivitySection
            :numbers="[selected.remote_number]"
            :exclude-call-ids="selectedRow.map(call => call.id)"
          />

          <p v-if="dialUnavailable || messageUnavailable" class="unavailable-note">
            {{ dialUnavailable || messageUnavailable }}
          </p>
          </div>
        </template>
        <template #empty>
          <LoadingSkeletonBoundary :loading="initialLoading && Boolean(selectedId)">
            <template #skeleton>
              <WorkspaceDetailSkeleton
                :label="t('calls.loading')"
                shape="communication"
              />
            </template>
            <StatePanel
              state="empty"
              :title="t('calls.select')"
              :detail="t('calls.detailPlaceholder')"
            >
              <template #icon><Phone :size="24" /></template>
            </StatePanel>
          </LoadingSkeletonBoundary>
        </template>
      </WorkspaceDetailPane>
    </template>
  </WorkspaceMasterDetail>
</template>

<style scoped>
.calls-workspace.is-embedded {
  grid-template-columns: minmax(0, 1fr);
}

.call-sync-status span {
  flex: 1 1 auto;
}

.call-sync-status button {
  flex: 0 0 auto;
  color: inherit;
  font-weight: var(--weight-strong);
}

.call-detail__times {
  display: grid;
  gap: var(--space-1);
  padding-block: var(--space-3);
}
</style>
