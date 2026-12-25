<script setup lang="ts">
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue'
import { useI18n } from 'vue-i18n'
import { RouterLink, useRoute, useRouter } from 'vue-router'
import { AudioLines, ChevronRight, Download, Star, Trash2 } from '@lucide/vue'
import type { RecordingEntry } from '../api/types'
import BatchActionBar from '../components/BatchActionBar.vue'
import CommunicationAvatar from '../components/CommunicationAvatar.vue'
import ContactHeaderIdentity from '../components/ContactHeaderIdentity.vue'
import ContactNumberActions from '../components/ContactNumberActions.vue'
import FavoriteFilterButton from '../components/FavoriteFilterButton.vue'
import InfiniteScrollTrigger from '../components/InfiniteScrollTrigger.vue'
import LineSelector from '../components/LineSelector.vue'
import LineTag from '../components/LineTag.vue'
import ListItemAvatarStatus from '../components/ListItemAvatarStatus.vue'
import ListItemStatusRail from '../components/ListItemStatusRail.vue'
import ListSkeleton from '../components/ListSkeleton.vue'
import ListSelectionToggle from '../components/ListSelectionToggle.vue'
import RecordingEarlyEndLabel from '../components/RecordingEarlyEndLabel.vue'
import RecordingPlayer from '../components/RecordingPlayer.vue'
import SearchField from '../components/SearchField.vue'
import SelectableListRow from '../components/SelectableListRow.vue'
import StatePanel from '../components/StatePanel.vue'
import SwipeActionRow from '../components/SwipeActionRow.vue'
import LoadingSkeletonBoundary from '../components/skeletons/LoadingSkeletonBoundary.vue'
import WorkspaceDetailSkeleton from '../components/skeletons/WorkspaceDetailSkeleton.vue'
import CallbackActions from '../components/workspace/CallbackActions.vue'
import CommunicationListToolbar from '../components/workspace/CommunicationListToolbar.vue'
import FavoriteActionButton from '../components/workspace/FavoriteActionButton.vue'
import WorkspaceDetailActions from '../components/workspace/WorkspaceDetailActions.vue'
import WorkspaceDetailHeader from '../components/workspace/WorkspaceDetailHeader.vue'
import WorkspaceDetailPane from '../components/workspace/WorkspaceDetailPane.vue'
import WorkspaceListHeader from '../components/workspace/WorkspaceListHeader.vue'
import WorkspaceMasterDetail from '../components/workspace/WorkspaceMasterDetail.vue'
import { useDebouncedCallback } from '../composables/useDebouncedCallback'
import { useInitialLoadBarrier } from '../composables/useInitialLoadBarrier'
import { useDurablePageRefresh } from '../composables/useDurablePageRefresh'
import { useListArrivals } from '../composables/useListArrivals'
import { useListSelection } from '../composables/useListSelection'
import { skeletonPreviewEnabled } from '../composables/useSkeletonPreview'
import { messageComposeRoute } from '../router/messageRoute'
import { attempt } from '../state/attempt'
import { requestConfirmation } from '../state/confirmation'
import {
  deleteRecording,
  deleteRecordings,
  loadRecordingEntries,
  loadMoreRecordingEntries,
  recordingCatalogPagination,
  recordingCatalogState,
  refreshRecordingEntries,
  setRecordingsFavorite
} from '../state/recording'
import {
  bootstrapResource,
  communicationPeerName,
  contactIDForRecord,
  defaultLineID,
  displayPhoneNumber,
  lineFallbackFor,
  lineForKey,
  lineKey,
  loadBootstrap,
  CONTACT_NAME_FIRST,
  loadContactIndex,
  resetMissingLineFilter
} from '../state/workspace'
import {
  callDirectionLabel,
  formatBytes,
  formatCompletedDuration,
  formatDateTime,
  formatRelativeDate,
  recordingStatusLabel
} from '../utils/format'
import { lineTagLine } from '../utils/lineIdentity'

const RECORDING_SEARCH_DEBOUNCE_MS = 250

const route = useRoute()
const router = useRouter()
const { t } = useI18n()
const search = ref('')
const recordingList = ref<HTMLElement | null>(null)
const lineFilterKey = ref('all')
const favoriteOnly = ref(route.query.favorite === '1')
const deletingRecordingID = ref('')
const favoritePendingCallID = ref('')
const batchBusy = ref(false)
const selection = useListSelection<RecordingEntry>(recording => recording.id)
const selecting = selection.active
const selectionCount = selection.count
const { loading: initialLoading, waitFor: waitForInitialLoad } = useInitialLoadBarrier()
useDurablePageRefresh(
  () => refreshRecordingEntries(search.value),
  { enabled: () => route.name === 'recordings' }
)
const recordingArrivals = useListArrivals(
  () => ({
    items: recordingCatalogState.data,
    ready: recordingCatalogState.status === 'ready',
    animate: !recordingCatalogPagination.loadingMore
  }),
  recording => recording.id
)

const selectedID = computed(() =>
  typeof route.query.selected === 'string' ? route.query.selected : ''
)
const selected = computed(() =>
  recordingCatalogState.data.find(recording => recording.id === selectedID.value)
)
const lines = computed(() => bootstrapResource.data?.lines || [])
const selectedContactID = computed(() => selected.value && recordingContactID(selected.value))

function recordingContactID({ call }: RecordingEntry): string | undefined {
  return contactIDForRecord(call.remote_number, call.line_id, call.contact_id)
}
const filteredRecordings = computed(() => {
  return recordingCatalogState.data.filter(recording => {
    if (favoriteOnly.value && !recording.favorite) return false
    if (lineFilterKey.value === 'all') return true
    const line = lineForKey(recording.call.line_id)
    return line ? lineKey(line) === lineFilterKey.value : false
  })
})
const batchRecordings = computed(() => selection.selected(filteredRecordings.value))
const batchAllFavorite = computed(
  () =>
    batchRecordings.value.length > 0 &&
    batchRecordings.value.every(recording => recording.favorite)
)

function displayName(recording: RecordingEntry): string {
  return communicationPeerName(
    {
      number: recording.call.remote_number,
      lineID: recording.call.line_id,
      recordName: recording.call.display_name
    },
    CONTACT_NAME_FIRST
  )
}

function recordingDisplayNumber(recording: RecordingEntry): string {
  return displayPhoneNumber(
    recording.call.remote_number,
    recording.call.line_id
  )
}

function unavailableDetail(recording: RecordingEntry): string {
  switch (recording.status) {
    case 'pending':
      return t('recordings.notStarted')
    case 'recording':
      return t('recordings.notEnded')
    case 'failed':
      return t('recordings.incomplete')
    default:
      return t('recordings.fileUnavailable')
  }
}

function selectRecording(recording: RecordingEntry): void {
  void router.push({
    name: 'recordings',
    query: {
      selected: recording.id,
      ...(favoriteOnly.value ? { favorite: '1' } : {})
    }
  })
}

// An empty result offers the way back instead of a dead end.
function clearFilters(): void {
  search.value = ''
  lineFilterKey.value = 'all'
  setFavoriteFilter(false)
}

function setFavoriteFilter(value: boolean): void {
  favoriteOnly.value = value
  void router.replace({
    name: 'recordings',
    query: {
      ...(selectedID.value ? { selected: selectedID.value } : {}),
      ...(value ? { favorite: '1' } : {})
    }
  })
}

async function toggleRecordingFavorite(recording: RecordingEntry): Promise<void> {
  if (favoritePendingCallID.value) return
  favoritePendingCallID.value = recording.call_id
  const favorite = !recording.favorite
  await attempt(`recording-favorite:${recording.id}`, t('common.favoriteFailed'), async () => {
    await setRecordingsFavorite([recording], favorite)
    if (!favorite && favoriteOnly.value && selectedID.value === recording.id) {
      await router.replace({
        name: 'recordings',
        query: { favorite: '1' }
      })
    }
  })
  favoritePendingCallID.value = ''
}

async function removeRecording(recording: RecordingEntry): Promise<void> {
  const confirmed = await requestConfirmation({
    title: t('recordings.deleteConfirmTitle'),
    message: t('recordings.deleteConfirmMessage', {
      name: displayName(recording)
    }),
    confirmLabel: t('common.delete'),
    tone: 'danger'
  })
  if (!confirmed) return
  deletingRecordingID.value = recording.id
  await attempt(`recording-delete:${recording.id}`, t('recordings.deleteFailed'), async () => {
    await deleteRecording(recording.call_id, recording.id)
    if (selectedID.value === recording.id) {
      await router.replace({ name: 'recordings' })
    }
  })
  deletingRecordingID.value = ''
}

async function batchDelete(): Promise<void> {
  const recordings = batchRecordings.value
  if (batchBusy.value || recordings.length === 0) return
  const confirmed = await requestConfirmation({
    title: t('recordings.deleteSelectedTitle'),
    message: t('recordings.deleteSelectedMessage', { count: recordings.length }),
    confirmLabel: t('common.delete'),
    tone: 'danger'
  })
  if (!confirmed) return
  batchBusy.value = true
  await attempt('recordings-delete', t('recordings.deleteFailed'), async () => {
    const deleted = new Set(recordings.map(recording => recording.id))
    await deleteRecordings(recordings)
    if (deleted.has(selectedID.value)) {
      await router.replace({ name: 'recordings' })
    }
    selection.exit()
  })
  batchBusy.value = false
}

async function batchSetFavorite(favorite: boolean): Promise<void> {
  const recordings = batchRecordings.value
  if (batchBusy.value || recordings.length === 0) return
  batchBusy.value = true
  await attempt('recordings-favorite', t('common.favoriteFailed'), async () => {
    await setRecordingsFavorite(recordings, favorite)
    if (!favorite && favoriteOnly.value) {
      if (recordings.some(recording => recording.id === selectedID.value)) {
        await router.replace({
          name: 'recordings',
          query: { favorite: '1' }
        })
      }
      selection.clear()
    }
  })
  batchBusy.value = false
}

const recordingSearch = useDebouncedCallback((value: string) => {
  void loadRecordingEntries(value)
}, RECORDING_SEARCH_DEBOUNCE_MS)

watch(search, value => {
  selection.clear()
  if (recordingList.value) recordingList.value.scrollTop = 0
  recordingSearch.schedule(value)
})

watch(
  () => route.query.favorite,
  value => {
    favoriteOnly.value = value === '1'
  }
)

watch(favoriteOnly, () => selection.clear())

watch(
  [
    selectedID,
    selected,
    () => recordingCatalogState.status,
    () => recordingCatalogPagination.hasMore,
    () => recordingCatalogPagination.loadingMore
  ],
  ([id, recording, status, hasMore, loadingMore]) => {
    if (
      id &&
      !recording &&
      status === 'ready' &&
      hasMore &&
      !loadingMore
    ) {
      void loadMoreRecordingEntries()
    }
  }
)

watch(filteredRecordings, recordings => selection.reconcile(recordings))

watch(lines, availableLines => {
  resetMissingLineFilter(lineFilterKey, availableLines)
  selection.clear()
})

onMounted(() => {
  void waitForInitialLoad([
    () => loadBootstrap(),
    () => refreshRecordingEntries(search.value),
    () => loadContactIndex()
  ])
})

onBeforeUnmount(() => {
  recordingSearch.cancel()
})
</script>

<template>
  <WorkspaceMasterDetail
    :has-selection="Boolean(selected)"
    :batch-selecting="selecting"
  >
    <template #list>
      <WorkspaceListHeader
        :title="t('shell.recordings')"
        :more="recordingCatalogPagination.hasMore"
        compact-mode="hidden"
        :count="
          !initialLoading && recordingCatalogState.status === 'ready'
            ? filteredRecordings.length
            : undefined
        "
      />

      <CommunicationListToolbar :has-line-filter="lines.length > 1">
        <template #primary>
          <ListSelectionToggle
            :active="selecting"
            :label="t('common.selectMultiple')"
            :done-label="t('common.done')"
            :disabled="
              recordingCatalogState.status !== 'ready' ||
              recordingCatalogState.data.length === 0
            "
            @toggle="selection.toggleMode"
          />
          <SearchField
            v-model="search"
            :placeholder="t('common.search')"
          />
          <LineSelector
            v-if="lines.length > 1"
            v-model="lineFilterKey"
            class="recording-line-filter"
            :lines="lines"
            :default-line-id="defaultLineID"
            :label="t('recordings.lineFilter')"
            include-all
            filter-mode
            :all-label="t('recordings.allLines')"
            :all-description="t('recordings.allLinesDescription')"
          />
        </template>
        <template #primaryTrailing>
          <FavoriteFilterButton
            :active="favoriteOnly"
            :label="t('common.favoriteOnly')"
            @toggle="setFavoriteFilter(!favoriteOnly)"
          />
        </template>
      </CommunicationListToolbar>

      <LoadingSkeletonBoundary
        :loading="initialLoading || recordingCatalogState.status === 'loading'"
      >
        <template #skeleton>
          <ListSkeleton :label="t('recordings.loading')" />
        </template>
        <StatePanel
          v-if="recordingCatalogState.status === 'forbidden'"
          state="forbidden"
          :title="t('recordings.forbidden')"
          :detail="recordingCatalogState.error"
        />
        <StatePanel
          v-else-if="recordingCatalogState.status === 'error'"
          state="error"
          :title="t('recordings.loadFailed')"
          :detail="recordingCatalogState.error"
          retryable
          @retry="loadRecordingEntries(search, true)"
        />
        <div v-else ref="recordingList" class="item-list">
        <StatePanel
          v-if="
            filteredRecordings.length === 0 &&
            !recordingCatalogPagination.hasMore &&
            !recordingCatalogPagination.loadingMore
          "
          state="empty"
          :title="
            search || favoriteOnly || lineFilterKey !== 'all'
              ? t('recordings.noMatches')
              : t('recordings.empty')
          "
        >
          <template v-if="search || favoriteOnly || lineFilterKey !== 'all'" #actions>
            <button class="secondary-button" type="button" @click="clearFilters">
              {{ t('common.clearFilters') }}
            </button>
          </template>
        </StatePanel>
        <template v-else>
          <SelectableListRow
            v-for="recording in filteredRecordings"
            :key="recording.id"
            :active="selecting"
            :selected="selection.has(recording)"
            :arriving="recordingArrivals.isArriving(recording.id)"
            :label="t('common.selectItem', { name: displayName(recording) })"
            @toggle="selection.toggle(recording)"
          >
            <SwipeActionRow
              :delete-label="t('common.delete')"
              :disabled="
                selecting ||
                Boolean(deletingRecordingID) ||
                favoritePendingCallID === recording.call_id
              "
              @delete="removeRecording(recording)"
            >
              <button
                class="list-item recording-list-item"
                :class="{ 'is-selected': recording.id === selectedID }"
                type="button"
                :aria-current="recording.id === selectedID ? 'true' : undefined"
                @click="selectRecording(recording)"
              >
                <ListItemAvatarStatus class="recording-list-item__avatar">
                  <CommunicationAvatar
                    channel="recording"
                    :name="displayName(recording)"
                    :address="recordingDisplayNumber(recording)"
                    :contact-id="recordingContactID(recording)"
                    :contact-bound="Boolean(recordingContactID(recording))"
                    :muted="!recording.playable"
                  />
                </ListItemAvatarStatus>
                <span class="list-item__content">
                  <strong>{{ displayName(recording) }}</strong>
                  <span class="recording-list-item__meta">
                    <LineTag
                      :line="lineTagLine(lineForKey(recording.call.line_id), recording.call.line_id)"
                      :fallback="lineFallbackFor(recording.call.line_id)"
                      variant="dot"
                    />
                    <small>
                      {{ callDirectionLabel(recording.call.direction) }} ·
                      {{
                        recording.playable
                          ? formatCompletedDuration(recording.duration_seconds)
                          : recordingStatusLabel(recording.status, recording.playable)
                      }}
                    </small>
                  </span>
                  <RecordingEarlyEndLabel
                    class="recording-list-item__status"
                    :segment="recording"
                  />
                </span>
                <ListItemStatusRail
                  :date="formatRelativeDate(recording.recorded_at)"
                  :date-time="recording.recorded_at"
                >
                  <template #favorite>
                    <Star
                      v-if="recording.favorite"
                      class="recording-list-item__favorite"
                      :size="15"
                      fill="currentColor"
                      :aria-label="t('common.favorite')"
                    />
                  </template>
                </ListItemStatusRail>
              </button>
            </SwipeActionRow>
          </SelectableListRow>
        </template>
        <InfiniteScrollTrigger
          :has-more="recordingCatalogPagination.hasMore"
          :loading="recordingCatalogPagination.loadingMore"
          :error="recordingCatalogPagination.error"
          :loading-label="t('recordings.loading')"
          :retry-label="t('common.retry')"
          @load="loadMoreRecordingEntries"
        />
        </div>
      </LoadingSkeletonBoundary>
      <BatchActionBar
        v-if="selecting"
        :selected="selectionCount"
        :total="filteredRecordings.length"
        :selected-label="t('common.selectedCount', { count: selectionCount })"
        :select-all-label="t('common.selectAll')"
        :clear-all-label="t('common.clearAll')"
        :done-label="t('common.done')"
        :busy="batchBusy"
        @select-all="selection.selectAll(filteredRecordings)"
        @done="selection.exit"
      >
        <button
          v-if="batchRecordings.length > 0"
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
          v-if="batchRecordings.length > 0"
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
        :content-key="initialLoading || skeletonPreviewEnabled ? null : selected?.id"
      >
        <template v-if="selected">
          <WorkspaceDetailHeader>
          <template #identity>
            <ContactHeaderIdentity
              channel="recording"
              :name="displayName(selected)"
              :number="recordingDisplayNumber(selected)"
              :contact-id="selectedContactID"
              :contact-bound="Boolean(selectedContactID)"
              :muted="!selected.playable"
              :line="lineTagLine(lineForKey(selected.call.line_id), selected.call.line_id)"
              :line-fallback="lineFallbackFor(selected.call.line_id)"
            />
          </template>
          <template #actions>
            <WorkspaceDetailActions>
              <template #primary>
                <CallbackActions
                  :call="selected.call"
                  @message="router.push(messageComposeRoute($event))"
                />
              </template>
              <template #secondary>
                <ContactNumberActions
                  :number="selected.call.remote_number"
                  :line-id="selected.call.line_id"
                  :contact-id="selected.call.contact_id"
                  compact
                />
                <button
                  class="icon-button icon-button--danger desktop-delete-action"
                  type="button"
                  :disabled="Boolean(deletingRecordingID)"
                  :title="t('recordings.delete')"
                  @click="removeRecording(selected)"
                >
                  <Trash2 :size="18" />
                  <span class="workspace-detail-action__label">{{ t('recordings.delete') }}</span>
                </button>
              </template>
              <template #trailing>
                <FavoriteActionButton
                  :active="selected.favorite"
                  :disabled="Boolean(favoritePendingCallID)"
                  :activate-label="t('common.favorite')"
                  :deactivate-label="t('common.unfavorite')"
                  @toggle="toggleRecordingFavorite(selected)"
                />
              </template>
            </WorkspaceDetailActions>
          </template>
        </WorkspaceDetailHeader>

        <div class="recording-detail">
          <section class="recording-player" :aria-label="t('recordings.playback')">
            <template v-if="selected.playable && selected.download_url">
              <RecordingPlayer
                class="recording-player__controls"
                :src="selected.download_url"
                :segment="selected"
                :label="t('recordings.playback')"
              />
              <a
                class="icon-button recording-download"
                :href="selected.download_url"
                :download="`modemdeck-${selected.id}.ogg`"
                :title="t('recordings.download')"
                :aria-label="t('recordings.download')"
              >
                <Download :size="19" />
              </a>
            </template>
            <StatePanel
              v-else
              state="empty"
              :title="t('recordings.noPlayableSegment')"
              :detail="unavailableDetail(selected)"
            />
          </section>

          <section class="detail-section detail-facts">
            <h3>{{ t('recordings.details') }}</h3>
            <dl>
              <div>
                <dt>{{ t('dashboard.time') }}</dt>
                <dd>{{ formatDateTime(selected.recorded_at) }}</dd>
              </div>
              <div>
                <dt>{{ t('dashboard.duration') }}</dt>
                <dd>{{ formatCompletedDuration(selected.duration_seconds) }}</dd>
              </div>
              <div>
                <dt>{{ t('dashboard.direction') }}</dt>
                <dd>{{ callDirectionLabel(selected.call.direction) }}</dd>
              </div>
              <div>
                <dt>{{ t('dashboard.line') }}</dt>
                <dd>
                  <LineTag
                    :line="lineTagLine(lineForKey(selected.call.line_id), selected.call.line_id)"
                    :fallback="lineFallbackFor(selected.call.line_id)"
                  />
                </dd>
              </div>
              <div>
                <dt>{{ t('recordings.size') }}</dt>
                <dd>{{ formatBytes(selected.size_bytes, 'recording') }}</dd>
              </div>
              <div>
                <dt>{{ t('recordings.relatedCall') }}</dt>
                <dd>
                  <RouterLink
                    class="recording-call-link"
                    :to="{ name: 'calls', query: { selected: selected.call.id } }"
                  >
                    {{ formatDateTime(selected.call.started_at) }}
                    <ChevronRight :size="15" aria-hidden="true" />
                  </RouterLink>
                </dd>
              </div>
            </dl>
          </section>
          </div>
        </template>
        <template #empty>
          <LoadingSkeletonBoundary :loading="initialLoading && Boolean(selectedID)">
            <template #skeleton>
              <WorkspaceDetailSkeleton
                :label="t('recordings.loading')"
                shape="recording"
              />
            </template>
            <StatePanel
              v-if="selectedID && recordingCatalogState.status === 'ready'"
              state="empty"
              :title="t('recordings.notInResults')"
            />
            <StatePanel
              v-else
              state="empty"
              :title="t('recordings.select')"
              :detail="t('recordings.detailPlaceholder')"
            >
              <template #icon><AudioLines :size="24" /></template>
            </StatePanel>
          </LoadingSkeletonBoundary>
        </template>
      </WorkspaceDetailPane>
    </template>
  </WorkspaceMasterDetail>
</template>

<style scoped>
.recording-list-item {
  cursor: pointer;
}

.recording-list-item__meta {
  display: flex;
  min-width: 0;
  align-items: center;
  gap: 6px;
}

.recording-list-item__meta small {
  min-width: 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.recording-list-item__favorite {
  flex: 0 0 auto;
  color: var(--favorite);
}

.recording-list-item__status {
  align-self: flex-start;
}

.recording-detail {
  min-height: 0;
  padding: 26px;
  overflow-y: auto;
}

.recording-player {
  display: flex;
  width: min(760px, 100%);
  min-height: 92px;
  align-items: center;
  gap: var(--space-3);
  margin-bottom: var(--space-6);
  padding: var(--space-4);
  background: var(--surface-sunken);
  border-radius: var(--radius-md);
}

.recording-player__controls {
  min-width: 0;
  flex: 1;
}

.recording-player .state-panel {
  min-height: 150px;
  padding: 18px;
}

.recording-download {
  background: var(--surface);
}

.recording-call-link {
  display: inline-flex;
  align-items: center;
  gap: var(--space-1);
  color: var(--accent-strong);
  font-weight: var(--weight-strong);
}

.recording-call-link:hover {
  text-decoration: underline;
}


@media (max-width: 560px) {
  .recording-detail {
    padding: 18px 14px;
  }
}
</style>
