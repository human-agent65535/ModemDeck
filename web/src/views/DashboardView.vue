<script setup lang="ts">
import { computed, onMounted, ref, watch } from 'vue'
import { useI18n } from 'vue-i18n'
import { useRoute, useRouter } from 'vue-router'
import {
  AlertCircle,
  ArrowLeft,
  ChartNoAxesCombined,
  ChevronRight,
  House,
  Inbox,
  Mail,
  MailOpen,
  MessageSquareText,
  Phone,
  PhoneMissed,
  RadioTower,
  Star,
  Trash2,
  UserPlus
} from '@lucide/vue'
import BatchActionBar from '../components/BatchActionBar.vue'
import type {
  CallRecord,
  Contact,
  ContactInput,
  LineSummary,
  MessageThread
} from '../api/types'
import BaseAvatar from '../components/BaseAvatar.vue'
import CallHistoryListItem from '../components/CallHistoryListItem.vue'
import ContactEditor from '../components/ContactEditor.vue'
import MessageThreadListItem from '../components/MessageThreadListItem.vue'
import ModuleCard from '../components/ModuleCard.vue'
import DoNotDisturbNotice from '../components/DoNotDisturbNotice.vue'
import ListSkeleton from '../components/ListSkeleton.vue'
import LoadFailure from '../components/LoadFailure.vue'
import ListSelectionToggle from '../components/ListSelectionToggle.vue'
import SelectableListRow from '../components/SelectableListRow.vue'
import StatePanel from '../components/StatePanel.vue'
import SwipeActionRow from '../components/SwipeActionRow.vue'
import TrafficSummary from '../components/TrafficSummary.vue'
import LoadingSkeletonBoundary from '../components/skeletons/LoadingSkeletonBoundary.vue'
import SectionSkeleton from '../components/skeletons/SectionSkeleton.vue'
import WorkspaceDetailSkeleton from '../components/skeletons/WorkspaceDetailSkeleton.vue'
import WorkspaceListHeader from '../components/workspace/WorkspaceListHeader.vue'
import WorkspaceMasterDetail from '../components/workspace/WorkspaceMasterDetail.vue'
import {
  useCommunicationActivity,
  type CommunicationActivity
} from '../composables/useCommunicationActivity'
import { useDurablePageRefresh } from '../composables/useDurablePageRefresh'
import { useInitialLoadBarrier } from '../composables/useInitialLoadBarrier'
import { useListSelection } from '../composables/useListSelection'
import { skeletonPreviewEnabled } from '../composables/useSkeletonPreview'
import { messageThreadReference } from '../router/messageRoute'
import { requestConfirmation } from '../state/confirmation'
import { showSuccess } from '../state/feedback'
import { selectDeviceConfiguration } from '../state/deviceConfiguration'
import { loadNetwork, networkState } from '../state/network'
import { deleteConversations } from '../state/outgoingMessages'
import {
  forgetCallRecordings,
  refreshRecordingWorkspace
} from '../state/recording'
import { openDialer } from '../state/ui'
import CallsView from './CallsView.vue'
import MessagesView from './MessagesView.vue'
import {
  bootstrapResource,
  callsResource,
  capabilityReason,
  communicationPeerName,
  contactEditingAvailable,
  contactIDForRecord,
  contactsResource,
  defaultLineID,
  deleteCall,
  deleteCalls,
  devicesResource,
  displayPhoneNumber,
  displayModuleLines,
  lineCanPlaceVoiceCall,
  lineFallbackFor,
  lineForKey,
  lineKey,
  loadBootstrap,
  loadCalls,
  loadContacts,
  loadDevices,
  loadThreads,
  markMissedCallRead,
  markMissedCallUnread,
  markThreadRead,
  markThreadsRead,
  markThreadsUnread,
  presentModuleLines,
  CONTACT_NAME_FIRST,
  recentIncomingThreadKeys,
  refreshCalls,
  refreshContacts,
  refreshThreads,
  refreshUnreadSummary,
  saveContact,
  setCallsFavorite,
  setThreadsFavorite,
  threadReadErrors,
  threadIsUnread,
  threadsResource,
  unreadSummaryResource,
  updateMissedCallsReadState
} from '../state/workspace'
import {
  isMessagingServiceReady,
  isRegisteredNetwork,
  isVoiceServiceReady
} from '../utils/operatorNetwork'
import { primaryPhone, primaryPhoneDestination } from '../utils/format'
import { lineTagLine } from '../utils/lineIdentity'
import { userErrorMessage } from '../utils/errorMessage'

const route = useRoute()
const router = useRouter()
const { t } = useI18n()
const composingMessage = ref(false)
const messageComposeRecipient = ref('')
const messageComposeRecipientName = ref('')
const messageComposeLineKey = ref('')

const lines = computed(() => bootstrapResource.data?.lines || [])
const moduleLines = computed(() => displayModuleLines(lines.value, devicesResource.data))
const presentModules = computed(() =>
  presentModuleLines(lines.value, devicesResource.data)
)
const contactLines = computed(() => lines.value.filter(line => Boolean(lineKey(line))))
const selectionKey = computed(() =>
  typeof route.query.item === 'string' ? route.query.item : ''
)
const backLabel = computed(() => t('dashboard.backHome'))
const hasSelection = computed(() => Boolean(selectionKey.value) || composingMessage.value)
const overviewSelected = computed(
  () =>
    !composingMessage.value &&
    (!selectionKey.value || selectionKey.value === 'overview')
)
const dialUnavailable = computed(() => capabilityReason('dial'))
const messageUnavailable = computed(() => capabilityReason('message'))
const contactEditorOpen = ref(false)
const contactSaving = ref(false)
const contactEditorError = ref('')
const activityMutationError = ref('')
const deletingActivityKey = ref('')
const batchBusy = ref(false)
const selection = useListSelection<CommunicationActivity>(activity => activity.key)
const selecting = selection.active
const selectionCount = selection.count
const { loading: initialLoading, waitFor: waitForInitialLoad } = useInitialLoadBarrier()
useDurablePageRefresh(
  () => Promise.all([
    refreshCalls(),
    refreshThreads(),
    refreshContacts(),
    refreshRecordingWorkspace(false)
  ]),
  { enabled: () => route.name === 'dashboard' }
)
// Stands for a number that is not known, which is not the same as none.
const UNKNOWN = '—'
const unreadMessages = computed(() => unreadSummaryResource.data?.messages)
const missedCalls = computed(() => unreadSummaryResource.data?.missed_calls)
// Communication metrics only: monthly traffic already has its own section below.
const callsToday = computed(() => {
  if (callsResource.status !== 'ready') return UNKNOWN
  const today = new Date().toDateString()
  return callsResource.data.filter(call => new Date(call.started_at).toDateString() === today).length
})
const linesKnown = computed(() => Boolean(bootstrapResource.data))
const onlineModules = computed(
  () => presentModules.value.filter(line => isRegisteredNetwork(line)).length
)
const callReadyLines = computed(() => {
  if (bootstrapResource.data?.capabilities.wss_audio !== true) return 0
  return lines.value.filter(
    line =>
      isVoiceServiceReady(line) &&
      lineCanPlaceVoiceCall(line)
  ).length
})
const messageReadyLines = computed(
  () =>
    lines.value.filter(
      line =>
        isMessagingServiceReady(line) &&
        (line.capabilities?.message === true ||
          line.capabilities?.messaging === true)
    ).length
)
const trafficSnapshot = computed(() => networkState.snapshot)
const todayTraffic = computed(
  () =>
    (trafficSnapshot.value?.today_total.rx_bytes || 0) +
    (trafficSnapshot.value?.today_total.tx_bytes || 0)
)
const monthTraffic = computed(
  () =>
    (trafficSnapshot.value?.month_total.rx_bytes || 0) +
    (trafficSnapshot.value?.month_total.tx_bytes || 0)
)
const connectedNetworkLines = computed(
  () => trafficSnapshot.value?.lines.filter(line => line.connected).length || 0
)
const runningProxies = computed(
  () => trafficSnapshot.value?.proxies.filter(proxy => proxy.running).length || 0
)

function networkRuntime(line: LineSummary) {
  const id = lineKey(line)
  return trafficSnapshot.value?.lines.find(runtime => runtime.line_id === id)
}

const {
  activities,
  isArriving: activityIsArriving
} = useCommunicationActivity({
  calls: callsResource,
  threads: threadsResource,
  recentIncomingThreadKeys
})
const batchActivities = computed(() => selection.selected(activities.value))
const batchMessageActivities = computed(() =>
  batchActivities.value.filter(
    (activity): activity is Extract<CommunicationActivity, { kind: 'message' }> =>
      activity.kind === 'message'
  )
)
const batchCallActivities = computed(() =>
  batchActivities.value.filter(
    (activity): activity is Extract<CommunicationActivity, { kind: 'call' }> =>
      activity.kind === 'call'
  )
)
const batchMissedCallActivities = computed(() =>
  batchCallActivities.value.filter(activity => activity.call.missed)
)
const batchHasReadState = computed(
  () =>
    batchMessageActivities.value.length > 0 ||
    batchMissedCallActivities.value.length > 0
)
const batchHasUnread = computed(
  () =>
    batchMessageActivities.value.some(activity =>
      threadIsUnread(activity.thread)
    ) ||
    batchMissedCallActivities.value.some(activity => !activity.call.read)
)
const batchAllFavorite = computed(
  () =>
    batchActivities.value.length > 0 &&
    batchMessageActivities.value.every(activity => activity.thread.favorite) &&
    batchCallActivities.value.every(activity => activity.call.favorite)
)

const selectedActivity = computed(() =>
  activities.value.find(activity => activity.key === selectionKey.value)
)
const selectedCall = computed(() =>
  selectedActivity.value?.kind === 'call' ? selectedActivity.value.call : undefined
)
const selectedThread = computed(() =>
  selectedActivity.value?.kind === 'message' ? selectedActivity.value.thread : undefined
)
const activityLoading = computed(
  () =>
    initialLoading.value ||
    ((callsResource.status === 'idle' ||
      callsResource.status === 'loading' ||
      threadsResource.status === 'idle' ||
      threadsResource.status === 'loading') &&
      activities.value.length === 0)
)
const activityErrors = computed(() => {
  const errors = [
    callsResource.status === 'error' || callsResource.status === 'forbidden'
      ? callsResource.error || t('dashboard.loadCallsFailed')
      : '',
    threadsResource.status === 'error' || threadsResource.status === 'forbidden'
      ? threadsResource.error || t('dashboard.loadMessagesFailed')
      : ''
  ]
  return Array.from(new Set(errors.filter(Boolean)))
})
const activityRetryable = computed(
  () => callsResource.status === 'error' || threadsResource.status === 'error'
)
const favoriteContacts = computed(() =>
  contactsResource.data
    .filter(contact => contact.favorite)
    .slice(0, 6)
)

function callName(call: CallRecord): string {
  return communicationPeerName(
    { number: call.remote_number, lineID: call.line_id, recordName: call.display_name },
    CONTACT_NAME_FIRST
  )
}

function threadName(thread: MessageThread): string {
  return communicationPeerName(
    { number: thread.peer, lineID: thread.line_id, recordName: thread.contact_name },
    CONTACT_NAME_FIRST
  )
}

function activityHasReadState(activity: CommunicationActivity): boolean {
  return activity.kind === 'message' || activity.call.missed
}

function activityIsUnread(activity: CommunicationActivity): boolean {
  return activity.kind === 'message'
    ? threadIsUnread(activity.thread)
    : activity.call.missed && !activity.call.read
}

async function markActivityRead(activity: CommunicationActivity): Promise<void> {
  activityMutationError.value = ''
  if (activity.kind === 'message') {
    const marked = await markThreadRead(activity.thread)
    if (!marked) {
      activityMutationError.value =
        threadReadErrors[activity.thread.key] || t('runtime.requestFailed')
    }
    return
  }

  try {
    await markMissedCallRead(activity.call)
  } catch (error) {
    activityMutationError.value = t('calls.markReadFailed', {
      error: failureMessage(error)
    })
  }
}

async function markActivityUnread(activity: CommunicationActivity): Promise<void> {
  activityMutationError.value = ''
  try {
    if (selectionKey.value === activity.key) {
      await router.replace({ name: 'dashboard' })
    }
    if (activity.kind === 'message') {
      await markThreadsUnread([activity.thread])
    } else {
      await markMissedCallUnread(activity.call)
    }
  } catch (error) {
    activityMutationError.value =
      userErrorMessage(error, t('runtime.requestFailed'))
  }
}

function toggleActivityRead(activity: CommunicationActivity): Promise<void> {
  return activityIsUnread(activity)
    ? markActivityRead(activity)
    : markActivityUnread(activity)
}

async function removeActivity(activity: CommunicationActivity): Promise<void> {
  const confirmed = await requestConfirmation({
    title:
      activity.kind === 'message'
        ? t('messages.deleteConfirmTitle')
        : t('calls.deleteConfirmTitle'),
    message:
      activity.kind === 'message'
        ? t('messages.deleteConfirmMessage', {
            name: threadName(activity.thread)
          })
        : activity.call.has_recordings
          ? t('calls.deleteConfirmWithRecordings', {
              name: callName(activity.call)
            })
          : t('calls.deleteConfirmMessage', {
              name: callName(activity.call)
            }),
    confirmLabel: t('common.delete'),
    tone: 'danger'
  })
  if (!confirmed) return

  deletingActivityKey.value = activity.key
  activityMutationError.value = ''
  try {
    if (activity.kind === 'message') {
      await deleteConversations([activity.thread])
    } else {
      await deleteCall(activity.call)
      forgetCallRecordings(activity.call.id)
    }
    if (selectionKey.value === activity.key) {
      await router.replace({ name: 'dashboard' })
    }
  } catch (error) {
    activityMutationError.value = userErrorMessage(
      error,
      activity.kind === 'message' ? t('messages.deleteFailed') : t('calls.deleteFailed')
    )
  } finally {
    deletingActivityKey.value = ''
  }
}

async function batchSetRead(read: boolean): Promise<void> {
  const selected = batchActivities.value
  if (batchBusy.value || selected.length === 0) return
  const threads = batchMessageActivities.value.map(activity => activity.thread)
  const calls = batchMissedCallActivities.value.map(activity => activity.call)
  if (threads.length === 0 && calls.length === 0) return
  batchBusy.value = true
  activityMutationError.value = ''
  try {
    if (!read && selected.some(activity => activity.key === selectionKey.value)) {
      await router.replace({ name: 'dashboard' })
    }
    await Promise.all([
      read ? markThreadsRead(threads) : markThreadsUnread(threads),
      updateMissedCallsReadState(calls, read)
    ])
  } catch (error) {
    activityMutationError.value =
      userErrorMessage(error, t('runtime.requestFailed'))
  } finally {
    batchBusy.value = false
  }
}

async function batchSetFavorite(favorite: boolean): Promise<void> {
  if (batchBusy.value || batchActivities.value.length === 0) return
  batchBusy.value = true
  activityMutationError.value = ''
  try {
    await Promise.all([
      setThreadsFavorite(
        batchMessageActivities.value.map(activity => activity.thread),
        favorite
      ),
      setCallsFavorite(
        batchCallActivities.value.map(activity => activity.call),
        favorite
      )
    ])
  } catch (error) {
    activityMutationError.value =
      userErrorMessage(error, t('common.favoriteFailed'))
  } finally {
    batchBusy.value = false
  }
}

async function batchDelete(): Promise<void> {
  const selected = batchActivities.value
  if (batchBusy.value || selected.length === 0) return
  const calls = selected
    .filter(
      (activity): activity is Extract<CommunicationActivity, { kind: 'call' }> =>
        activity.kind === 'call'
    )
    .map(activity => activity.call)
  const threads = selected
    .filter(
      (activity): activity is Extract<CommunicationActivity, { kind: 'message' }> =>
        activity.kind === 'message'
    )
    .map(activity => activity.thread)
  const recordedCalls = calls.filter(call => call.has_recordings).length
  // Message activities are whole SMS threads, so state each kind and its scope.
  const summary = [
    threads.length
      ? t('dashboard.deleteSelectedThreads', { count: threads.length }, threads.length)
      : '',
    calls.length
      ? t('dashboard.deleteSelectedCalls', { count: calls.length }, calls.length)
      : '',
    recordedCalls
      ? t('dashboard.deleteSelectedRecordings', { count: recordedCalls }, recordedCalls)
      : ''
  ].filter(Boolean)
  const confirmed = await requestConfirmation({
    title: t('dashboard.deleteSelectedTitle'),
    message: summary.join('\n'),
    confirmLabel: t('common.delete'),
    tone: 'danger'
  })
  if (!confirmed) return
  batchBusy.value = true
  activityMutationError.value = ''
  try {
    const [threadResult, callResult] = await Promise.allSettled([
      deleteConversations(threads),
      deleteCalls(calls)
    ])
    if (callResult.status === 'fulfilled') {
      for (const call of calls) forgetCallRecordings(call.id)
    }
    const failures = [
      threadResult.status === 'rejected'
        ? t(
            'dashboard.deleteThreadsFailed',
            { count: threads.length, error: failureMessage(threadResult.reason) },
            threads.length
          )
        : '',
      callResult.status === 'rejected'
        ? t(
            'dashboard.deleteCallsFailed',
            { count: calls.length, error: failureMessage(callResult.reason) },
            calls.length
          )
        : ''
    ].filter(Boolean)
    // Successful kinds leave the list, and selection reconciliation keeps
    // only the failed items selected for a retry.
    const partial =
      failures.length === 1 && threads.length > 0 && calls.length > 0
    if (failures.length) {
      activityMutationError.value = [
        ...failures,
        ...(partial ? [t('dashboard.deleteOthersSucceeded')] : [])
      ].join(t('common.listSeparator'))
    }
    const deletedKeys = new Set(
      selected
        .filter(activity =>
          (activity.kind === 'message' ? threadResult : callResult).status === 'fulfilled'
        )
        .map(activity => activity.key)
    )
    if (deletedKeys.has(selectionKey.value)) {
      await router.replace({ name: 'dashboard' })
    }
    if (!failures.length) selection.exit()
  } finally {
    batchBusy.value = false
  }
}

function failureMessage(error: unknown): string {
  return userErrorMessage(error, t('runtime.requestFailed'))
}

function selectOverview(): void {
  composingMessage.value = false
  void router.push({ name: 'dashboard', query: { item: 'overview' } })
}

function selectActivity(activity: CommunicationActivity): void {
  composingMessage.value = false
  void router.push({ name: 'dashboard', query: { item: activity.key } })
}

function backToList(): void {
  void router.push({ name: 'dashboard' })
}

function callNumber(number: string, label = '', contextLineKey = ''): void {
  if (dialUnavailable.value) return
  openDialer(number, label, contextLineKey)
}

function startMessage(number: string, name = '', contextLineKey = ''): void {
  if (messageUnavailable.value) return
  messageComposeRecipient.value = number
  messageComposeRecipientName.value = name
  messageComposeLineKey.value = contextLineKey
  composingMessage.value = true
}

function deviceFor(line: LineSummary) {
  return devicesResource.data.find(device => device.imei === line.device_imei)
}

function openLineSettings(line: LineSummary): void {
  if (line.module_only) return
  if (line.id) selectDeviceConfiguration(line.id)
  void router.push({ name: 'settings', params: { section: 'devices' } })
}

function callContact(contact: Contact): void {
  const number = primaryPhoneDestination(contact.phones)
  if (number) callNumber(number, contact.display_name)
}

function messageContact(contact: Contact): void {
  const number = primaryPhoneDestination(contact.phones)
  if (number) startMessage(number, contact.display_name)
}

function composeMessage(): void {
  startMessage('')
}

function closeMessages(): void {
  if (composingMessage.value) composingMessage.value = false
  else backToList()
}

async function finishMessageComposer(threadKey: string): Promise<void> {
  await router.replace({
    name: 'dashboard',
    query: { item: `message:${messageThreadReference(threadKey)}` }
  })
  composingMessage.value = false
}

function messageFromCall(request: {
  number: string
  name: string
  contextLineKey: string
}): void {
  startMessage(request.number, request.name, request.contextLineKey)
}

function createContact(): void {
  if (!contactEditingAvailable) return
  contactEditorError.value = ''
  contactEditorOpen.value = true
}

async function saveNewContact(input: ContactInput): Promise<void> {
  contactSaving.value = true
  contactEditorError.value = ''
  try {
    await saveContact(input)
    contactEditorOpen.value = false
    showSuccess(t('common.saved'))
  } catch (error) {
    contactEditorError.value =
      userErrorMessage(error, t('contacts.saveFailed'))
  } finally {
    contactSaving.value = false
  }
}

function retryActivities(): Promise<unknown> {
  return Promise.all([
    callsResource.status === 'error' && loadCalls(true),
    threadsResource.status === 'error' && loadThreads(true)
  ])
}

function loadDashboard(): void {
  void waitForInitialLoad([
    () => loadBootstrap(),
    () => refreshUnreadSummary(),
    () => refreshCalls(),
    () => refreshThreads(),
    () => refreshContacts(),
    () => loadDevices(),
    () => refreshRecordingWorkspace(false),
    () => loadNetwork()
  ])
}

watch(activities, items => selection.reconcile(items))

onMounted(() => {
  loadDashboard()
})
</script>

<template>
  <WorkspaceMasterDetail
    class="dashboard-workspace"
    :has-selection="hasSelection"
    :batch-selecting="selecting"
  >
    <template #list>
      <WorkspaceListHeader
        :title="t('dashboard.activity')"
        :count="activityLoading || activityErrors.length ? undefined : activities.length"
        compact-mode="hidden"
      >
        <template #actions>
          <ListSelectionToggle
            :active="selecting"
            :label="t('common.selectMultiple')"
            :done-label="t('common.done')"
            :disabled="activities.length === 0"
            @toggle="selection.toggleMode"
          />
          <button
            class="icon-button dashboard-activity-action"
            type="button"
            :disabled="Boolean(messageUnavailable)"
            :title="messageUnavailable || t('dashboard.newMessage')"
            :aria-label="t('dashboard.newMessage')"
            @click="composeMessage"
          >
            <MessageSquareText :size="19" />
          </button>
          <button
            v-if="contactEditingAvailable"
            class="icon-button dashboard-activity-action"
            type="button"
            :title="t('contacts.new')"
            :aria-label="t('contacts.new')"
            @click="createContact"
          >
            <UserPlus :size="19" />
          </button>
        </template>
      </WorkspaceListHeader>

      <DoNotDisturbNotice />
      <button
        class="list-item dashboard-overview-row"
        :class="{ 'is-selected': overviewSelected }"
        type="button"
        @click="selectOverview"
      >
        <span class="dashboard-activity-icon"><House :size="18" /></span>
        <span class="list-item__content">
          <strong>{{ t('dashboard.overview') }}</strong>
          <small>
            {{
              linesKnown
                ? t('dashboard.modulesOnline', { online: onlineModules, total: presentModules.length })
                : UNKNOWN
            }}
          </small>
        </span>
        <ChevronRight :size="16" />
      </button>

      <div class="dashboard-list-label">{{ t('dashboard.recentActivity') }}</div>

      <LoadingSkeletonBoundary :loading="activityLoading">
        <template #skeleton>
          <ListSkeleton :label="t('dashboard.loadingActivities')" />
        </template>
        <StatePanel
          v-if="activities.length === 0 && activityErrors.length > 0"
          :state="activityRetryable ? 'error' : 'forbidden'"
          :title="t('dashboard.loadActivitiesFailed')"
          :detail="activityErrors.join('；')"
          :retryable="activityRetryable"
          @retry="retryActivities"
        />
        <StatePanel
          v-else-if="activities.length === 0"
          state="empty"
          :title="t('dashboard.noActivities')"
        />
        <div v-else class="item-list dashboard-activity-list">
        <div v-if="activityMutationError" class="dashboard-inline-error" role="alert">
          <AlertCircle :size="15" />
          <span>{{ activityMutationError }}</span>
        </div>
        <LoadFailure v-if="activityErrors.length > 0" :forbidden="!activityRetryable" @retry="retryActivities">
          <div class="dashboard-inline-error" role="alert">
            <AlertCircle :size="15" />
            <span>{{ activityErrors.join('；') }}</span>
            <button v-if="activityRetryable" type="button" @click="retryActivities">
              {{ t('common.retry') }}
            </button>
          </div>
        </LoadFailure>
        <SelectableListRow
          v-for="activity in activities"
          :key="activity.key"
          :active="selecting"
          :selected="selection.has(activity)"
          :arriving="activityIsArriving(activity)"
          :label="
            t('common.selectItem', {
              name:
                activity.kind === 'message'
                  ? threadName(activity.thread)
                  : callName(activity.call)
            })
          "
          @toggle="selection.toggle(activity)"
        >
          <SwipeActionRow
            :can-read="activityHasReadState(activity)"
            :read-mode="activityIsUnread(activity) ? 'read' : 'unread'"
            :read-label="
              activityIsUnread(activity)
                ? t('common.markRead')
                : t('common.markUnread')
            "
            :delete-label="t('common.delete')"
            :disabled="selecting || Boolean(deletingActivityKey)"
            @read="toggleActivityRead(activity)"
            @delete="removeActivity(activity)"
          >
            <MessageThreadListItem
              v-if="activity.kind === 'message'"
              :thread="activity.thread"
              :name="threadName(activity.thread)"
              :peer="displayPhoneNumber(activity.thread.peer, activity.thread.line_id)"
              :contact-id="contactIDForRecord(activity.thread.peer, activity.thread.line_id, activity.thread.contact_id)"
              :contact-bound="Boolean(
                contactIDForRecord(activity.thread.peer, activity.thread.line_id, activity.thread.contact_id)
              )"
              :line="lineTagLine(lineForKey(activity.thread.line_id), activity.thread.line_id)"
              :line-fallback="lineFallbackFor(activity.thread.line_id)"
              :selected="selectionKey === activity.key"
              :favorite-interactive="false"
              @select="selectActivity(activity)"
            />
            <CallHistoryListItem
              v-else
              :call="activity.call"
              :name="callName(activity.call)"
              :number="displayPhoneNumber(activity.call.remote_number, activity.call.line_id)"
              :contact-id="contactIDForRecord(activity.call.remote_number, activity.call.line_id, activity.call.contact_id)"
              :contact-bound="Boolean(
                contactIDForRecord(activity.call.remote_number, activity.call.line_id, activity.call.contact_id)
              )"
              :line="lineTagLine(lineForKey(activity.call.line_id), activity.call.line_id)"
              :line-fallback="lineFallbackFor(activity.call.line_id)"
              :selected="selectionKey === activity.key"
              :has-recording="activity.call.has_recordings"
              @select="selectActivity(activity)"
            />
          </SwipeActionRow>
        </SelectableListRow>
        </div>
      </LoadingSkeletonBoundary>
      <BatchActionBar
        v-if="selecting"
        :selected="selectionCount"
        :total="activities.length"
        :selected-label="t('common.selectedCount', { count: selectionCount })"
        :select-all-label="t('common.selectAll')"
        :clear-all-label="t('common.clearAll')"
        :done-label="t('common.done')"
        :busy="batchBusy"
        @select-all="selection.selectAll(activities)"
        @done="selection.exit"
      >
        <button
          v-if="batchHasReadState"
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
          v-if="batchActivities.length > 0"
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
          v-if="batchActivities.length > 0"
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
      <article
        v-if="initialLoading || skeletonPreviewEnabled"
        class="detail-pane dashboard-detail-pane"
      >
        <LoadingSkeletonBoundary :loading="initialLoading">
          <template #skeleton>
            <WorkspaceDetailSkeleton
              :label="t('dashboard.loadingActivityDetail')"
              shape="dashboard"
            />
          </template>
        </LoadingSkeletonBoundary>
      </article>

      <template v-else>
        <MessagesView
          v-if="composingMessage || selectedThread"
          :embedded-compose="composingMessage"
          :embedded-thread-key="composingMessage ? '' : selectedThread?.key"
          :initial-recipient="messageComposeRecipient"
          :initial-recipient-name="messageComposeRecipientName"
          :context-line-key="messageComposeLineKey"
          @close="closeMessages"
          @sent="finishMessageComposer"
        />

        <CallsView
          v-else-if="selectedCall"
          :embedded-call-id="selectedCall.id"
          @close="backToList"
          @message="messageFromCall"
        />

        <article v-else class="detail-pane dashboard-detail-pane">
          <template v-if="overviewSelected">
            <div class="dashboard-detail-scroll">
          <button
            class="icon-button mobile-back dashboard-overview-back"
            type="button"
            :title="backLabel"
            :aria-label="backLabel"
            @click="backToList"
          >
            <ArrowLeft :size="20" />
          </button>
          <section
            class="dashboard-summary-grid"
            :aria-label="t('dashboard.communicationSummary')"
          >
            <RouterLink
              class="dashboard-summary-card is-message"
              :class="{ 'needs-attention': unreadMessages }"
              :to="{ name: 'messages', query: { filter: 'unread' } }"
            >
              <span class="dashboard-summary-icon">
                <MessageSquareText :size="20" />
              </span>
              <span class="dashboard-summary-value">{{ unreadMessages ?? UNKNOWN }}</span>
              <span class="dashboard-summary-label">
                {{ t('dashboard.unreadMessages') }}
              </span>
              <ChevronRight :size="17" />
            </RouterLink>
            <RouterLink
              class="dashboard-summary-card is-missed"
              :class="{ 'needs-attention': missedCalls }"
              :to="{ name: 'calls', query: { filter: 'missed' } }"
            >
              <span class="dashboard-summary-icon">
                <PhoneMissed :size="20" />
              </span>
              <span class="dashboard-summary-value">{{ missedCalls ?? UNKNOWN }}</span>
              <span class="dashboard-summary-label">
                {{ t('dashboard.missedCalls') }}
              </span>
              <ChevronRight :size="17" />
            </RouterLink>
            <RouterLink
              class="dashboard-summary-card is-lines"
              :class="{ 'needs-attention': onlineModules < presentModules.length }"
              :to="{ name: 'settings', params: { section: 'devices' } }"
            >
              <span class="dashboard-summary-icon">
                <RadioTower :size="20" />
              </span>
              <span class="dashboard-summary-value">
                <template v-if="linesKnown">
                  {{ onlineModules }}<small>/{{ presentModules.length }}</small>
                </template>
                <template v-else>{{ UNKNOWN }}</template>
              </span>
              <span class="dashboard-summary-label">
                {{ t('dashboard.onlineModules') }}
              </span>
              <ChevronRight :size="17" />
            </RouterLink>
            <RouterLink class="dashboard-summary-card is-calls" :to="{ name: 'calls' }">
              <span class="dashboard-summary-icon">
                <Phone :size="20" />
              </span>
              <span class="dashboard-summary-value">{{ callsToday }}</span>
              <span class="dashboard-summary-label">
                {{ t('dashboard.callsToday') }}
              </span>
              <ChevronRight :size="17" />
            </RouterLink>
          </section>

          <section class="dashboard-detail-section" aria-labelledby="dashboard-contacts-title">
            <header>
              <div>
                <h3 id="dashboard-contacts-title">
                  {{ t('dashboard.favoriteContacts') }}
                </h3>
              </div>
              <RouterLink :to="{ name: 'contacts' }">
                {{ t('dashboard.allContacts') }}
                <ChevronRight :size="15" />
              </RouterLink>
            </header>
            <LoadingSkeletonBoundary
              :loading="contactsResource.status === 'loading' || contactsResource.status === 'idle'"
            >
              <template #skeleton>
                <SectionSkeleton
                  :label="t('contacts.loading')"
                  variant="rows"
                  :rows="3"
                />
              </template>
              <LoadFailure
                v-if="contactsResource.status === 'error' || contactsResource.status === 'forbidden'"
                :forbidden="contactsResource.status === 'forbidden'"
                @retry="loadContacts(true)"
              >
                <div class="dashboard-section-state dashboard-section-state--error" role="alert">
                  <AlertCircle :size="17" />
                  <span>{{ contactsResource.error || t('contacts.loadFailed') }}</span>
                  <button
                    v-if="contactsResource.status === 'error'"
                    type="button"
                    @click="loadContacts(true)"
                  >
                    {{ t('common.retry') }}
                  </button>
                </div>
              </LoadFailure>
              <div
                v-else-if="favoriteContacts.length === 0"
                class="dashboard-section-state dashboard-favorites-empty"
              >
              <Star :size="17" />
              {{ t('dashboard.noFavoriteContacts') }}
              </div>
              <div v-else class="dashboard-detail-list">
              <div
                v-for="contact in favoriteContacts"
                :key="contact.id"
                class="dashboard-contact-row"
              >
                <RouterLink :to="{ name: 'contacts', params: { contactId: contact.id } }">
                  <BaseAvatar
                    class="dashboard-favorite-avatar"
                    :name="contact.display_name"
                    :src="contact.avatar"
                  />
                  <span class="dashboard-contact-identity">
                    <strong>{{ contact.display_name }}</strong>
                    <small>
                      {{ primaryPhone(contact.phones) || t('contacts.noNumber') }}
                    </small>
                  </span>
                </RouterLink>
                <span class="dashboard-contact-actions">
                  <button
                    class="icon-button"
                    type="button"
                    :disabled="!primaryPhone(contact.phones) || Boolean(dialUnavailable)"
                    :title="dialUnavailable || t('dashboard.dial')"
                    :aria-label="t('dashboard.callContact', { name: contact.display_name })"
                    @click="callContact(contact)"
                  >
                    <Phone :size="17" />
                  </button>
                  <button
                    class="icon-button"
                    type="button"
                    :disabled="!primaryPhone(contact.phones) || Boolean(messageUnavailable)"
                    :title="messageUnavailable || t('dashboard.message')"
                    :aria-label="t('dashboard.messageContact', { name: contact.display_name })"
                    @click="messageContact(contact)"
                  >
                    <MessageSquareText :size="17" />
                  </button>
                </span>
              </div>
              </div>
            </LoadingSkeletonBoundary>
          </section>

          <section class="dashboard-detail-section" aria-labelledby="dashboard-traffic-title">
            <header>
              <div>
                <h3 id="dashboard-traffic-title">{{ t('shell.traffic') }}</h3>
              </div>
              <RouterLink :to="{ name: 'traffic' }">
                {{ t('dashboard.viewTraffic') }}
                <ChevronRight :size="15" />
              </RouterLink>
            </header>
            <LoadingSkeletonBoundary
              :loading="networkState.status === 'loading' || networkState.status === 'idle'"
            >
              <template #skeleton>
                <SectionSkeleton
                  :label="t('dashboard.loadingTraffic')"
                  variant="facts"
                  :rows="4"
                />
              </template>
              <LoadFailure
                v-if="networkState.status === 'error' || networkState.status === 'forbidden'"
                :forbidden="networkState.status === 'forbidden'"
                @retry="loadNetwork(true)"
              >
                <div class="dashboard-section-state dashboard-section-state--error" role="alert">
                  <AlertCircle :size="17" />
                  <span>{{ networkState.error || t('dashboard.loadTrafficFailed') }}</span>
                  <button
                    v-if="networkState.status === 'error'"
                    type="button"
                    @click="loadNetwork(true)"
                  >
                    {{ t('common.retry') }}
                  </button>
                </div>
              </LoadFailure>
              <div
                v-else-if="!trafficSnapshot?.available"
                class="dashboard-section-state"
              >
              <ChartNoAxesCombined :size="17" />
              {{ t('dashboard.trafficUnavailable') }}
              </div>
              <TrafficSummary
                v-else
                :today-bytes="todayTraffic"
                :month-bytes="monthTraffic"
                :connected-lines="connectedNetworkLines"
                :total-lines="trafficSnapshot.lines.length"
                :running-proxies="runningProxies"
                :total-proxies="trafficSnapshot.proxies.length"
              />
            </LoadingSkeletonBoundary>
          </section>

          <section class="dashboard-detail-section" aria-labelledby="dashboard-lines-title">
            <header>
              <div>
                <h3 id="dashboard-lines-title">{{ t('dashboard.moduleStatus') }}</h3>
                <span class="dashboard-section-metrics">
                  <span><b>{{ linesKnown ? presentModules.length : UNKNOWN }}</b> {{ t('device.modules') }}</span>
                  <span><b>{{ linesKnown ? onlineModules : UNKNOWN }}</b> {{ t('dashboard.online') }}</span>
                  <span><b>{{ linesKnown ? callReadyLines : UNKNOWN }}</b> {{ t('dashboard.callReady') }}</span>
                  <span><b>{{ linesKnown ? messageReadyLines : UNKNOWN }}</b> {{ t('dashboard.messageReady') }}</span>
                </span>
              </div>
              <RouterLink :to="{ name: 'settings', params: { section: 'devices' } }">
                {{ t('dashboard.manageDevices') }}
                <ChevronRight :size="15" />
              </RouterLink>
            </header>
            <LoadingSkeletonBoundary
              :loading="bootstrapResource.status === 'loading' || bootstrapResource.status === 'idle'"
            >
              <template #skeleton>
                <SectionSkeleton
                  :label="t('dashboard.loadingLines')"
                  variant="cards"
                  :rows="3"
                />
              </template>
              <!-- Without the lines the shell says that the server fails. -->
              <template v-if="linesKnown">
              <div v-if="moduleLines.length === 0" class="dashboard-section-state">
                <Inbox :size="17" />
                {{ t('dashboard.noLines') }}
              </div>
              <div v-else class="dashboard-module-grid">
              <ModuleCard
                v-for="line in moduleLines"
                :key="lineKey(line)"
                :line="line"
                :device="deviceFor(line)"
                :runtime="networkRuntime(line)"
                :selectable="!line.module_only"
                :default-line="lineKey(line) === defaultLineID"
                @select="openLineSettings(line)"
              />
              </div>
              </template>
            </LoadingSkeletonBoundary>
          </section>
            </div>
          </template>

          <WorkspaceDetailSkeleton
            v-else-if="activityLoading"
            :label="t('dashboard.loadingActivityDetail')"
            shape="communication"
          />
          <StatePanel
            v-else
            state="empty"
            :title="t('dashboard.activityMissing')"
            :detail="t('dashboard.activityMissingDetail')"
          />
        </article>
      </template>
    </template>
  </WorkspaceMasterDetail>

  <ContactEditor
    :open="contactEditorOpen"
    :lines="contactLines"
    :default-line-id="defaultLineID"
    :saving="contactSaving"
    :error="contactEditorError"
    @close="contactEditorOpen = false"
    @save="saveNewContact"
  />
</template>

<style scoped>
.dashboard-workspace {
  grid-template-columns: minmax(300px, min(42%, 344px)) minmax(0, 1fr);
}

.dashboard-overview-row {
  min-height: 70px;
  padding-inline: var(--space-4);
  border-top: 1px solid var(--border);
}

.dashboard-overview-row .list-item__content small {
  font-size: var(--text-xs);
}

.dashboard-activity-icon {
  display: inline-grid;
  width: 34px;
  height: 34px;
  flex: 0 0 34px;
  place-items: center;
  color: var(--accent-strong);
  background: var(--accent-soft);
  border-radius: 50%;
}

.dashboard-list-label {
  min-height: 40px;
  padding: 13px 16px 9px;
  color: var(--muted);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
  border-bottom: 1px solid var(--border);
}

.dashboard-inline-error {
  display: grid;
  min-height: 48px;
  align-items: center;
  grid-template-columns: auto minmax(0, 1fr) auto;
  gap: 7px;
  padding: 9px 14px;
  color: var(--danger);
  font-size: var(--text-xs);
  background: var(--danger-soft);
  border-bottom: 1px solid var(--danger-border);
}

.dashboard-inline-error button,
.dashboard-section-state button {
  color: inherit;
  font-weight: var(--weight-strong);
  background: transparent;
}

.dashboard-detail-scroll {
  min-height: 0;
  padding: 20px 24px 28px;
  overflow-y: auto;
  container-type: inline-size;
}

.dashboard-overview-back {
  margin-bottom: var(--space-3);
}

.dashboard-summary-grid {
  display: grid;
  grid-template-columns: repeat(4, minmax(0, 1fr));
  gap: var(--space-3);
}

.dashboard-summary-card {
  display: grid;
  min-width: 0;
  min-height: 106px;
  align-items: center;
  grid-template-columns: 40px minmax(0, 1fr) auto;
  grid-template-rows: auto auto;
  column-gap: var(--space-3);
  padding: var(--space-4);
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius-md);
  transition:
    border-color var(--motion-base) var(--ease-standard),
    background var(--motion-base) var(--ease-standard);
}

@media (hover: hover) {
  .dashboard-summary-card:hover {
    background: var(--surface-hover);
    border-color: var(--border-strong);
  }
}

/* Counters stay neutral until there is something to act on. */
.dashboard-summary-icon {
  display: inline-grid;
  width: 40px;
  height: 40px;
  grid-row: 1 / 3;
  place-items: center;
  color: var(--muted-strong);
  background: var(--surface-sunken);
  border-radius: var(--radius-sm);
}

.dashboard-summary-card.is-message.needs-attention .dashboard-summary-icon {
  color: var(--accent-strong);
  background: var(--accent-soft);
}

.dashboard-summary-card.is-missed.needs-attention .dashboard-summary-icon {
  color: var(--danger);
  background: var(--danger-soft);
}

.dashboard-summary-card.is-lines.needs-attention .dashboard-summary-icon {
  color: var(--warning-strong);
  background: var(--warning-soft);
}

.dashboard-summary-card.is-missed.needs-attention .dashboard-summary-value {
  color: var(--danger);
}

.dashboard-summary-value {
  align-self: end;
  overflow: hidden;
  font-size: var(--text-xl);
  font-variant-numeric: tabular-nums;
  font-weight: var(--weight-strong);
  line-height: 1.1;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.dashboard-summary-value small {
  color: var(--muted);
  font-size: var(--text-md);
  font-weight: var(--weight-medium);
}

.dashboard-summary-label {
  align-self: start;
  color: var(--muted);
  font-size: var(--text-sm);
}

.dashboard-summary-card > svg {
  grid-column: 3;
  grid-row: 1 / 3;
  color: var(--faint);
}

.dashboard-detail-section {
  margin-top: var(--space-6);
}

.dashboard-detail-section > header {
  display: flex;
  min-height: 52px;
  flex-wrap: wrap;
  align-items: center;
  gap: 0 14px;
  padding-bottom: 12px;
}

.dashboard-detail-section > header > div {
  display: flex;
  min-width: min-content;
  flex: 1;
  align-items: baseline;
  flex-wrap: wrap;
  gap: 8px 18px;
}

.dashboard-detail-section h3 {
  font-size: var(--text-md);
}

.dashboard-section-metrics {
  display: inline-flex;
  flex-wrap: wrap;
  gap: var(--space-3);
  color: var(--muted);
  font-size: var(--text-xs);
}

.dashboard-section-metrics b {
  color: var(--text);
  font-variant-numeric: tabular-nums;
}

.dashboard-detail-section > header a {
  display: inline-flex;
  min-height: 36px;
  align-items: center;
  gap: 2px;
  color: var(--muted);
  font-size: var(--text-sm);
  white-space: nowrap;
}

.dashboard-detail-section > header a:hover {
  color: var(--accent-strong);
}

.dashboard-module-grid,
.dashboard-detail-list {
  display: grid;
  min-width: 0;
  grid-template-columns: repeat(auto-fill, minmax(min(320px, 100%), 420px));
  justify-content: start;
  gap: var(--space-3);
}

.dashboard-module-grid > :deep(.module-card),
.dashboard-detail-list > .dashboard-contact-row {
  width: 100%;
  max-width: var(--card-max);
}

.dashboard-detail-list {
  gap: 10px;
}

.dashboard-contact-row {
  display: grid;
  min-width: 0;
  min-height: 72px;
  align-items: center;
  grid-template-columns: minmax(0, 1fr) auto;
  gap: 10px;
  padding: 10px 12px;
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius-sm);
}

.dashboard-contact-row > a {
  display: grid;
  min-width: 0;
  align-items: center;
  grid-template-columns: 42px minmax(0, 1fr);
  gap: 10px;
}

.dashboard-contact-row > a > span {
  display: flex;
  min-width: 0;
  flex-direction: column;
  gap: 3px;
}

.dashboard-contact-row > a > :deep(.dashboard-favorite-avatar) {
  display: inline-grid;
  min-width: 0;
  place-items: center;
  flex-direction: initial;
  gap: 0;
}

.dashboard-contact-row strong,
.dashboard-contact-row small {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.dashboard-contact-row strong {
  font-size: var(--text-base);
}

.dashboard-contact-row small {
  color: var(--muted);
  font-size: var(--text-xs);
}

.dashboard-contact-actions {
  display: flex;
  align-items: center;
  gap: var(--space-1);
}

.dashboard-section-state {
  display: flex;
  min-height: 92px;
  align-items: center;
  justify-content: center;
  gap: 7px;
  padding: 18px;
  color: var(--muted);
  font-size: var(--text-sm);
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius-sm);
}

.dashboard-section-state--error {
  color: var(--danger);
}

.dashboard-favorites-empty {
  min-height: 72px;
}

/* The width of the column decides, not that of the window: a list, a dialer or a call may
   stand beside it. */
@container (max-width: 920px) {
  .dashboard-summary-grid {
    grid-template-columns: repeat(2, minmax(0, 1fr));
  }
}

@container (max-width: 440px) {
  .dashboard-summary-grid {
    gap: var(--space-2);
  }

  .dashboard-summary-card {
    min-height: 92px;
    grid-template-columns: 34px minmax(0, 1fr);
    column-gap: 9px;
    padding: var(--space-3);
  }

  .dashboard-summary-icon {
    width: 34px;
    height: 34px;
  }

  .dashboard-summary-card > svg {
    display: none;
  }

  .dashboard-summary-label {
    font-size: var(--text-xs);
  }
}

@container (max-width: 280px) {
  .dashboard-summary-grid {
    grid-template-columns: minmax(0, 1fr);
  }

  .dashboard-summary-card {
    min-height: 64px;
  }

  .dashboard-contact-row > a {
    grid-template-columns: minmax(0, 1fr);
  }

  .dashboard-contact-row > a > :deep(.dashboard-favorite-avatar) {
    display: none;
  }
}

@media (max-width: 1100px) {
  .dashboard-detail-scroll {
    padding-inline: var(--space-4);
  }
}

@media (max-width: 640px) {
  .dashboard-workspace {
    grid-template-columns: minmax(0, 1fr);
  }

  .dashboard-list-label {
    display: none;
  }

  /* On phones the overview is a drill-in row, not the current selection. */
  .dashboard-overview-row.is-selected {
    background: transparent;
  }

  .dashboard-overview-row.is-selected::before {
    content: none;
  }

  .dashboard-workspace > :deep(.workspace) {
    grid-area: 1 / 1;
    min-width: 0;
    min-height: 0;
  }

  .dashboard-detail-scroll {
    padding-block: 16px 24px;
  }

  .dashboard-module-grid,
  .dashboard-detail-list {
    grid-template-columns: minmax(0, 1fr);
  }

  .dashboard-module-grid > :deep(.module-card),
  .dashboard-detail-list > .dashboard-contact-row {
    max-width: none;
  }
}

@media (max-width: 420px) {
  .dashboard-detail-scroll {
    padding-inline: var(--space-3);
  }
}
</style>
