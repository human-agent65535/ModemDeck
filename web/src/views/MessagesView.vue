<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, onMounted, ref, watch } from 'vue'
import { useI18n } from 'vue-i18n'
import { useRoute, useRouter } from 'vue-router'
import {
  LoaderCircle,
  Mail,
  MailOpen,
  MessageSquare,
  MessageSquarePlus,
  Phone,
  Send,
  Star,
  Trash2,
  X
} from '@lucide/vue'
import BatchActionBar from '../components/BatchActionBar.vue'
import type { Contact, ContactIndexEntry, MessageThread } from '../api/types'
import ContactHeaderIdentity from '../components/ContactHeaderIdentity.vue'
import ContactNumberActions from '../components/ContactNumberActions.vue'
import InfiniteScrollTrigger from '../components/InfiniteScrollTrigger.vue'
import FavoriteFilterButton from '../components/FavoriteFilterButton.vue'
import ContactSuggestInput from '../components/ContactSuggestInput.vue'
import LineSelector from '../components/LineSelector.vue'
import LineTag from '../components/LineTag.vue'
import ListSkeleton from '../components/ListSkeleton.vue'
import ListSelectionToggle from '../components/ListSelectionToggle.vue'
import MessageThreadListItem from '../components/MessageThreadListItem.vue'
import SearchField from '../components/SearchField.vue'
import SelectableListRow from '../components/SelectableListRow.vue'
import StatePanel from '../components/StatePanel.vue'
import SwipeActionRow from '../components/SwipeActionRow.vue'
import ConversationSkeleton from '../components/skeletons/ConversationSkeleton.vue'
import LoadingSkeletonBoundary from '../components/skeletons/LoadingSkeletonBoundary.vue'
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
import {
  messageSendFailure,
  useMessageComposer
} from '../composables/useMessageComposer'
import {
  messageComposeContextFromReference,
  messageComposeRoute,
  messageThreadKeyFromReference,
  messageThreadRoute,
  type MessageComposeContext
} from '../router/messageRoute'
import { requestConfirmation } from '../state/confirmation'
import { showError } from '../state/feedback'
import type { MessageComposerPresentation } from '../state/messageDrafts'
import { openDialer } from '../state/ui'
import { phoneDestination } from '../utils/format'
import {
  isContactPhoneCandidate,
  isOneWayMessageSender
} from '../utils/communicationAddress'
import {
  attachedLineForKey,
  bootstrapResource,
  capabilityReason,
  communicationPeerName,
  CONTACT_NAME_FIRST,
  contactIDForRecord,
  contactIndexEntry,
  defaultLineID,
  deleteMessageThread,
  deleteMessageThreads,
  displayPhoneNumber,
  lineFallbackFor,
  lineForKey,
  lineKey,
  lineSupports,
  loadBootstrap,
  loadContactIndex,
  loadMessages,
  loadMoreMessages,
  loadMoreThreads,
  loadThreads,
  markShownMessagesRead,
  markThreadRead,
  markThreadsRead,
  markThreadsUnread,
  messagesFor,
  messagePaginationFor,
  recentIncomingMessageIDs,
  recentIncomingThreadKeys,
  refreshMessageWorkspace,
  resetMissingLineFilter,
  resolveCommunicationTarget,
  setThreadsFavorite,
  sendMessage,
  threadReadErrors,
  threadIsUnread,
  threadsPagination,
  threadsResource
} from '../state/workspace'
import { formatMessageDay, formatMessageTime } from '../utils/format'
import { lineTagLine } from '../utils/lineIdentity'
import { communicationQuery, matchesCommunicationQuery } from '../utils/communicationSearch'
import {
  findRecipientThread,
  messageReturnRoute,
  messageThreadUsesLine
} from './messages/messageFlow'
import {
  canAcknowledgeMessageThread,
  messageViewportIsAtBottom
} from './messages/messageReadVisibility'
import { userErrorMessage } from '../utils/errorMessage'
import { smsLength } from '../utils/smsSegments'

type MessageReadFilter = 'all' | 'unread' | 'read'

const props = withDefaults(
  defineProps<{
    embeddedCompose?: boolean
    embeddedThreadKey?: string
    initialRecipient?: string
    initialRecipientName?: string
    contextLineKey?: string
  }>(),
  {
    embeddedCompose: false,
    embeddedThreadKey: '',
    initialRecipient: '',
    initialRecipientName: '',
    contextLineKey: ''
  }
)
const emit = defineEmits<{
  close: []
  sent: [threadKey?: string]
}>()

const route = useRoute()
const router = useRouter()
const { t } = useI18n()
const search = ref('')
const messageFilter = ref<MessageReadFilter>(
  props.embeddedThreadKey || props.embeddedCompose
    ? 'all'
    : messageFilterFromRoute(route.query.filter)
)
const favoriteOnly = ref(
  !props.embeddedThreadKey &&
  !props.embeddedCompose &&
  route.query.favorite === '1'
)
const composer = useMessageComposer()
const composingNew = composer.composingNew
const newRecipient = composer.recipient
const newRecipientName = ref(props.initialRecipientName)
const selectedLineKey = composer.lineID
const selectedRecipientContactID = composer.recipientContactID
const selectedRecipientPreferredLineID = computed(() =>
  contactIndexEntry(selectedRecipientContactID.value)?.preferred_line_id
)
const composeContextLineKey = ref(props.contextLineKey)
const recipientSourceLineID = ref('')
const lineSelectionOverridden = ref(false)
const resolvedComposeTarget = computed(() => {
  const retained = composer.retainedInput.value
  if (retained) return { lineID: retained.line_id, number: retained.to }
  const { line, number } = resolveCommunicationTarget('message', {
    contextKey: composeContextLineKey.value,
    preferredLineID: selectedRecipientPreferredLineID.value,
    sourceLineID: recipientSourceLineID.value,
    number: newRecipient.value
  })
  return { lineID: line ? lineKey(line) : '', number }
})
const composeRecipient = computed(() =>
  (lineSelectionOverridden.value ? newRecipient.value : resolvedComposeTarget.value.number).trim()
)
const lineFilterKey = ref('all')
const draft = composer.text
// Long or Unicode replies are billed per SMS part, so the count appears as the draft nears a split.
const draftLength = computed(() => smsLength(draft.value))
const draftLengthVisible = computed(
  () => draftLength.value.segments > 1 || draftLength.value.units >= draftLength.value.limit - 40
)
const sending = composer.sending
const sendError = composer.error
const threadDeleteError = ref('')
const deletingThreadKey = ref('')
const messagesViewport = ref<HTMLElement | null>(null)
const messagesEnd = ref<HTMLElement | null>(null)
const composerInput = ref<HTMLTextAreaElement | null>(null)
const viewportAtBottom = ref(false)
const retainedUnreadThreadKeys = ref(new Set<string>())
const manuallyUnreadThreadKeys = ref(new Set<string>())
const favoritePendingKey = ref('')
const batchBusy = ref(false)
const selection = useListSelection<MessageThread>(thread => thread.key)
const selecting = selection.active
const selectionCount = selection.count
const { loading: initialLoading, waitFor: waitForInitialLoad } = useInitialLoadBarrier()
useDurablePageRefresh(
  () => refreshMessageWorkspace(selectedKey.value),
  { enabled: () => route.name === 'messages' }
)
const threadArrivals = useListArrivals(
  () => ({
    items: threadsResource.data,
    ready: threadsResource.status === 'ready',
    animate: !threadsPagination.loadingMore
  }),
  thread => thread.key
)

const embedded = computed(
  () => props.embeddedCompose || Boolean(props.embeddedThreadKey)
)
const selectedKey = composer.threadKey
const selectedThread = computed(() =>
  threadsResource.data.find(thread => thread.key === selectedKey.value)
)
const currentMessages = computed(() =>
  selectedKey.value ? messagesFor(selectedKey.value) : null
)
// A day separator precedes the first message of each calendar day.
const messageDayBreaks = computed(() => {
  const breaks: Record<string, string> = {}
  let previousDay = ''
  for (const message of currentMessages.value?.data || []) {
    const day = new Date(message.timestamp).toDateString()
    if (day !== previousDay) breaks[message.id] = formatMessageDay(message.timestamp)
    previousDay = day
  }
  return breaks
})
const currentMessagePagination = computed(() =>
  selectedThread.value ? messagePaginationFor(selectedThread.value.key) : null
)
const selectedReadError = computed(() =>
  selectedThread.value ? threadReadErrors[selectedThread.value.key] || '' : ''
)
const lines = computed(() => bootstrapResource.data?.lines || [])
const selectedLine = computed(() => lines.value.find(line => lineKey(line) === selectedLineKey.value))
const activeLine = computed(() =>
  composingNew.value
    ? selectedLine.value
    : selectedThread.value
      ? attachedLineForKey(selectedThread.value.line_id)
      : undefined
)
const existingRecipientThread = computed(() =>
  composingNew.value
    ? findRecipientThread(threadsResource.data, composeRecipient.value, activeLine.value)
    : undefined
)
const replyThreadKey = computed(() => {
  if (composer.retainedInput.value) return composer.retainedInput.value.thread_key
  const line = activeLine.value
  const thread = composingNew.value ? existingRecipientThread.value : selectedThread.value
  if (!thread || !line) return undefined
  return messageThreadUsesLine(thread, line) ? thread.key : undefined
})
const messageUnavailable = computed(() => capabilityReason('message'))
const messageWriteUnavailable = computed(() =>
  threadsResource.status === 'forbidden'
    ? t('messages.sendForbidden')
    : messageUnavailable.value
)
const dialUnavailable = computed(() => capabilityReason('dial'))
const messageFilters = computed<Array<{ value: MessageReadFilter; label: string }>>(() => [
  { value: 'all', label: t('common.all') },
  { value: 'unread', label: t('messages.unread') },
  { value: 'read', label: t('messages.read') }
])
const filteredThreads = computed(() => {
  const query = communicationQuery(search.value)
  const filteredLine =
    lineFilterKey.value === 'all'
      ? undefined
      : lines.value.find(line => lineKey(line) === lineFilterKey.value)
  return threadsResource.data.filter(thread => {
    if (filteredLine && !messageThreadUsesLine(thread, filteredLine)) return false
    if (favoriteOnly.value && !thread.favorite) return false
    if (
      messageFilter.value === 'unread' &&
      !threadIsUnread(thread) &&
      !retainedUnreadThreadKeys.value.has(thread.key)
    ) return false
    if (messageFilter.value === 'read' && threadIsUnread(thread)) return false
    if (!query.text) return true
    return matchesCommunicationQuery(query, {
      // The shown name may be the saved contact's, so both are searchable.
      text: [displayNameForThread(thread), thread.contact_name, thread.last_content],
      numbers: [thread.peer]
    })
  })
})
const batchThreads = computed(() => selection.selected(filteredThreads.value))
const batchHasUnread = computed(() => batchThreads.value.some(threadIsUnread))
const batchAllFavorite = computed(
  () =>
    batchThreads.value.length > 0 &&
    batchThreads.value.every(thread => thread.favorite)
)
const activeRecipient = computed(() =>
  composingNew.value ? composeRecipient.value : selectedThread.value?.peer || ''
)
const activeRecipientIsContactable = computed(() =>
  isContactPhoneCandidate(activeRecipient.value)
)
const selectedThreadIsOneWay = computed(() =>
  Boolean(selectedThread.value && isOneWayMessageSender(selectedThread.value.peer))
)
const activeContactID = computed(() => selectedThread.value ? threadContactID(selectedThread.value) : undefined)
const activeLineID = computed(() => (activeLine.value ? lineKey(activeLine.value) : ''))
const sendDisabledReason = computed(() => {
  if (messageWriteUnavailable.value) return messageWriteUnavailable.value
  if (selectedThreadIsOneWay.value) return t('messages.senderDoesNotAcceptReplies')
  if (!activeRecipient.value) return t('messages.selectRecipient')
  if (!activeLineID.value) return t('messages.selectLine')
  if (lineSupports(activeLine.value, 'message') === false) {
    return t('messages.lineUnsupported')
  }
  if (!draft.value.trim()) return t('messages.enterMessage')
  return ''
})

let composeReturnThreadKey = ''

function messageFilterFromRoute(value: unknown): MessageReadFilter {
  return value === 'unread' || value === 'read' ? value : 'all'
}

function messageFilterQuery(
  value = messageFilter.value
): { filter?: MessageReadFilter; favorite?: '1' } {
  return {
    ...(value === 'all' ? {} : { filter: value }),
    ...(favoriteOnly.value ? { favorite: '1' as const } : {})
  }
}

function setMessageFilter(value: MessageReadFilter): void {
  messageFilter.value = value
  if (embedded.value) return
  const query = { ...route.query }
  if (value === 'all') delete query.filter
  else query.filter = value
  void router.replace({ name: 'messages', params: route.params, query })
}

// An empty result offers the way back instead of a dead end.
function clearFilters(): void {
  search.value = ''
  lineFilterKey.value = 'all'
  messageFilter.value = 'all'
  favoriteOnly.value = false
  if (embedded.value) return
  // One navigation for both, so the second cannot restore the first from a stale query.
  const query = { ...route.query }
  delete query.filter
  delete query.favorite
  void router.replace({ name: 'messages', params: route.params, query })
}

function setFavoriteFilter(value: boolean): void {
  favoriteOnly.value = value
  if (embedded.value) return
  const query = { ...route.query }
  if (value) query.favorite = '1'
  else delete query.favorite
  void router.replace({ name: 'messages', params: route.params, query })
}

function displayNameForThread(thread: MessageThread): string {
  return communicationPeerName(
    { number: thread.peer, lineID: thread.line_id, recordName: thread.contact_name },
    CONTACT_NAME_FIRST
  )
}

function threadDisplayNumber(thread: MessageThread): string {
  return displayPhoneNumber(thread.peer, thread.line_id)
}

function threadContactID(thread: MessageThread): string | undefined {
  return contactIDForRecord(thread.peer, thread.line_id, thread.contact_id)
}

async function contactSaved(contact: Contact): Promise<void> {
  if (composingNew.value) newRecipientName.value = contact.display_name
  await loadThreads(true)
}

function syncComposeLine(force = false): void {
  if (!composingNew.value) return
  const selectedStillExists = lines.value.some(line => lineKey(line) === selectedLineKey.value)
  if (!selectedStillExists) lineSelectionOverridden.value = false
  if (!force && lineSelectionOverridden.value) return
  selectedLineKey.value = resolvedComposeTarget.value.lineID
}

watch(
  lines,
  value => {
    resetMissingLineFilter(lineFilterKey, value)
    syncComposeLine()
  },
  { immediate: true }
)

watch(
  [lines, () => resolvedComposeTarget.value.lineID, composingNew],
  () => syncComposeLine()
)

function openCompose(contextKey: string, context: MessageComposeContext, restart = false): void {
  if (!composer.openCompose(contextKey, context.recipient, restart)) return
  newRecipientName.value = context.name
  composeContextLineKey.value = context.lineKey
  recipientSourceLineID.value = ''
  lineSelectionOverridden.value = false
  syncComposeLine(true)
}

watch(
  [
    () => route.params.threadRef, () => route.query.compose,
    () => props.embeddedCompose, () => props.embeddedThreadKey,
    () => props.initialRecipient, () => props.initialRecipientName,
    () => props.contextLineKey
  ],
  () => {
    if (props.embeddedCompose) {
      const context = {
        recipient: props.initialRecipient,
        name: props.initialRecipientName,
        lineKey: props.contextLineKey
      }
      openCompose(`embedded:${JSON.stringify([context.recipient, context.lineKey])}`, context)
      return
    }
    if (props.embeddedThreadKey) {
      composer.openThread(props.embeddedThreadKey)
      return
    }
    const hasCompose = Object.prototype.hasOwnProperty.call(
      route.query,
      'compose'
    )
    const context = hasCompose
      ? messageComposeContextFromReference(route.query.compose)
      : undefined
    if (context) {
      openCompose(`route:${String(route.query.compose || '')}`, context)
      return
    }
    composer.openThread(messageThreadKeyFromReference(route.params.threadRef))
  },
  { immediate: true, flush: 'sync' }
)

watch(
  () => route.query.filter,
  value => {
    if (!embedded.value) messageFilter.value = messageFilterFromRoute(value)
  }
)

watch(
  () => route.query.favorite,
  value => {
    if (!embedded.value) favoriteOnly.value = value === '1'
  }
)

watch([messageFilter, favoriteOnly], () => {
  retainedUnreadThreadKeys.value.clear()
  selection.clear()
})

watch([search, lineFilterKey], () => selection.clear())

watch(filteredThreads, threads => selection.reconcile(threads))

watch(
  [selectedKey, () => selectedThread.value?.key || '', composingNew],
  () => {
    if (composingNew.value || !selectedKey.value) return
    const thread = selectedThread.value
    if (thread) {
      void openThread(thread)
    } else if (threadsPagination.hasMore && !threadsPagination.loadingMore) {
      void loadMoreThreads()
    }
  },
  { immediate: true }
)

watch(
  () => [threadsPagination.hasMore, threadsPagination.loadingMore] as const,
  () => {
    if (
      composingNew.value ||
      !selectedKey.value ||
      selectedThread.value ||
      !threadsPagination.hasMore ||
      threadsPagination.loadingMore
    ) return
    void loadMoreThreads()
  },
  { immediate: true }
)

watch(
  () => currentMessages.value?.data,
  (messages, previousMessages) => {
    if (!messages || messages === previousMessages) return
    const followLatest =
      viewportAtBottom.value && messageDocumentIsReadable()
    void reconcileRenderedMessages(followLatest)
  }
)

function scrollToEnd(presentation: MessageComposerPresentation): void {
  void nextTick(() => {
    if (!composer.isCurrent(presentation)) return
    scrollMessageViewportToEnd()
    updateMessageViewportPosition()
  })
}

function scrollMessageViewportToEnd(): void {
  const viewport = messagesViewport.value
  if (viewport) {
    viewport.scrollTop = viewport.scrollHeight
    return
  }
  messagesEnd.value?.scrollIntoView({ block: 'end' })
}

function updateMessageViewportPosition(): void {
  const viewport = messagesViewport.value
  viewportAtBottom.value = Boolean(
    viewport && messageViewportIsAtBottom(viewport)
  )
}

function messageDocumentIsReadable(): boolean {
  return document.visibilityState === 'visible' && document.hasFocus()
}

async function reconcileRenderedMessages(followLatest: boolean): Promise<void> {
  const presentation = composer.presentation()
  await nextTick()
  if (!composer.isCurrent(presentation)) return
  if (followLatest && messageDocumentIsReadable()) {
    scrollMessageViewportToEnd()
  }
  updateMessageViewportPosition()
  await acknowledgeSelectedThreadRead()
}

async function openThread(thread: MessageThread): Promise<void> {
  // A cached conversation is only a rendering optimization. Reopening a
  // thread always reads the database so hidden caches never need invalidation
  // state of their own.
  const presentation = composer.presentation()
  const messages = await loadMessages(thread, true)
  if (!messages || composingNew.value || selectedKey.value !== thread.key ||
    !composer.isCurrent(presentation)) return

  await nextTick()
  if (!composer.isCurrent(presentation)) return
  scrollMessageViewportToEnd()
  updateMessageViewportPosition()
  await acknowledgeSelectedThreadRead(true)
}

async function acknowledgeSelectedThreadRead(retry = false): Promise<void> {
  const current = selectedThread.value
  if (
    !current ||
    (!retry && Boolean(threadReadErrors[current.key])) ||
    !canAcknowledgeMessageThread({
      selected: selectedKey.value === current.key,
      messagesReady: currentMessages.value?.status === 'ready',
      unread: threadIsUnread(current),
      composing: composingNew.value,
      manuallyUnread: manuallyUnreadThreadKeys.value.has(current.key),
      documentVisible: document.visibilityState === 'visible',
      windowFocused: document.hasFocus(),
      atBottom: viewportAtBottom.value
    })
  ) return
  keepInUnreadFilter(current)
  await markShownMessagesRead(current)
}

function onMessagesScroll(): void {
  updateMessageViewportPosition()
  if (viewportAtBottom.value) void acknowledgeSelectedThreadRead()
}

async function loadOlderMessages(): Promise<void> {
  const thread = selectedThread.value
  const viewport = messagesViewport.value
  if (!thread || !viewport) return
  const previousHeight = viewport.scrollHeight
  const previousTop = viewport.scrollTop
  const presentation = composer.presentation()
  await loadMoreMessages(thread)
  if (!composer.isCurrent(presentation)) return
  await nextTick()
  if (!composer.isCurrent(presentation)) return
  const currentViewport = messagesViewport.value
  if (!currentViewport) return
  currentViewport.scrollTop =
    previousTop + currentViewport.scrollHeight - previousHeight
  updateMessageViewportPosition()
}

function onMessageDocumentVisibilityChange(): void {
  if (document.visibilityState === 'visible') {
    void reconcileRenderedMessages(false)
  }
}

function onMessageWindowFocus(): void {
  void reconcileRenderedMessages(false)
}

function keepInUnreadFilter(thread: MessageThread): void {
  if (messageFilter.value === 'unread') {
    retainedUnreadThreadKeys.value.add(thread.key)
  }
}

async function markThreadUnreadInView(thread: MessageThread): Promise<void> {
  const alreadyManual = manuallyUnreadThreadKeys.value.has(thread.key)
  manuallyUnreadThreadKeys.value.add(thread.key)
  try {
    await markThreadsUnread([thread])
  } catch (error) {
    if (!alreadyManual) manuallyUnreadThreadKeys.value.delete(thread.key)
    throw error
  }
}

function toggleThreadRead(thread: MessageThread): Promise<boolean | void> {
  if (!threadIsUnread(thread)) return markThreadUnreadInView(thread)
  keepInUnreadFilter(thread)
  return markThreadRead(thread)
}

function retryThreadRead(): void {
  void acknowledgeSelectedThreadRead(true)
}

function chooseThread(key: string): void {
  manuallyUnreadThreadKeys.value.delete(key)
  composer.openThread(key)
  composeReturnThreadKey = ''
  void router.push(messageThreadRoute(key, messageFilterQuery()))
}

async function removeThread(thread: MessageThread): Promise<void> {
  const confirmed = await requestConfirmation({
    title: t('messages.deleteConfirmTitle'),
    message: t('messages.deleteConfirmMessage', {
      name: displayNameForThread(thread)
    }),
    confirmLabel: t('common.delete'),
    tone: 'danger'
  })
  if (!confirmed) return
  deletingThreadKey.value = thread.key
  threadDeleteError.value = ''
  try {
    await deleteMessageThread(thread)
    if (selectedKey.value === thread.key) {
      if (embedded.value) emit('close')
      else await router.replace({ name: 'messages', query: messageFilterQuery() })
    }
    composer.forgetThread(thread.key)
  } catch (error) {
    threadDeleteError.value =
      userErrorMessage(error, t('messages.deleteFailed'))
  } finally {
    deletingThreadKey.value = ''
  }
}

async function toggleFavorite(thread: MessageThread): Promise<void> {
  if (favoritePendingKey.value) return
  favoritePendingKey.value = thread.key
  threadDeleteError.value = ''
  try {
    await setThreadsFavorite([thread], !thread.favorite)
  } catch (error) {
    threadDeleteError.value =
      userErrorMessage(error, t('messages.favoriteFailed'))
  } finally {
    favoritePendingKey.value = ''
  }
}

async function batchSetRead(read: boolean): Promise<void> {
  if (batchBusy.value || batchThreads.value.length === 0) return
  batchBusy.value = true
  threadDeleteError.value = ''
  try {
    if (read) await markThreadsRead(batchThreads.value)
    else {
      const insertedManualKeys: string[] = []
      for (const thread of batchThreads.value) {
        if (!manuallyUnreadThreadKeys.value.has(thread.key)) {
          insertedManualKeys.push(thread.key)
        }
        manuallyUnreadThreadKeys.value.add(thread.key)
      }
      try {
        await markThreadsUnread(batchThreads.value)
      } catch (error) {
        for (const key of insertedManualKeys) {
          manuallyUnreadThreadKeys.value.delete(key)
        }
        throw error
      }
    }
  } catch (error) {
    threadDeleteError.value =
      userErrorMessage(error, t('runtime.requestFailed'))
  } finally {
    batchBusy.value = false
  }
}

async function batchSetFavorite(favorite: boolean): Promise<void> {
  if (batchBusy.value || batchThreads.value.length === 0) return
  batchBusy.value = true
  threadDeleteError.value = ''
  try {
    await setThreadsFavorite(batchThreads.value, favorite)
  } catch (error) {
    threadDeleteError.value =
      userErrorMessage(error, t('messages.favoriteFailed'))
  } finally {
    batchBusy.value = false
  }
}

async function batchDelete(): Promise<void> {
  const threads = batchThreads.value
  if (batchBusy.value || threads.length === 0) return
  const confirmed = await requestConfirmation({
    title: t('messages.deleteSelectedTitle'),
    message: t('messages.deleteSelectedMessage', { count: threads.length }),
    confirmLabel: t('common.delete'),
    tone: 'danger'
  })
  if (!confirmed) return
  batchBusy.value = true
  threadDeleteError.value = ''
  try {
    const deletedKeys = new Set(threads.map(thread => thread.key))
    await deleteMessageThreads(threads)
    if (deletedKeys.has(selectedKey.value)) {
      await router.replace({ name: 'messages', query: messageFilterQuery() })
    }
    for (const key of deletedKeys) composer.forgetThread(key)
    selection.exit()
  } catch (error) {
    threadDeleteError.value =
      userErrorMessage(error, t('messages.deleteFailed'))
  } finally {
    batchBusy.value = false
  }
}

function toggleSelectionMode(): void {
  selection.toggleMode()
}

function startMessage(): void {
  if (messageWriteUnavailable.value) return
  composeReturnThreadKey = selectedThread.value?.key || ''
  openCompose('route:', { recipient: '', name: '', lineKey: '' }, true)
  void router.push(
    messageComposeRoute(
      { recipient: '', name: '', lineKey: '' },
      messageFilterQuery()
    )
  )
}

function chooseRecipient(suggestion: {
  contact: ContactIndexEntry
  phone: { number: string; normalized_number?: string }
}): void {
  newRecipient.value = phoneDestination(suggestion.phone)
  newRecipientName.value = suggestion.contact.display_name
  selectedRecipientContactID.value = suggestion.contact.id
  syncComposeLine()
}

function editRecipient(value: string): void {
  if (value !== newRecipient.value) recipientSourceLineID.value = value.trim() ? selectedLineKey.value : ''
  newRecipient.value = value
  newRecipientName.value = ''
  selectedRecipientContactID.value = ''
}

function backToList(): void {
  if (embedded.value) {
    composer.close()
    emit('close')
    return
  }
  const destination = messageReturnRoute(composeReturnThreadKey)
  composer.openThread(composeReturnThreadKey)
  composeReturnThreadKey = ''
  void router.push({ ...destination, query: messageFilterQuery() })
}

function viewExistingRecipientThread(): void {
  const thread = existingRecipientThread.value
  if (thread) chooseThread(thread.key)
}

function changeSendingLine(): void {
  if (composingNew.value) lineSelectionOverridden.value = true
}

async function submit(): Promise<void> {
  syncComposeLine()
  if (sendDisabledReason.value || sending.value) return
  const replyKey = replyThreadKey.value
  let send = composer.beginSend({
    thread_key: replyKey,
    line_id: activeLineID.value,
    to: activeRecipient.value
  })
  if (!send) return
  let result: Awaited<ReturnType<typeof sendMessage>>
  for (let attempt = 0; ; attempt += 1) {
    try {
      result = await sendMessage(send.input)
      break
    } catch (error) {
      const failure = messageSendFailure(error)
      if (failure === 'failed' && attempt === 0) {
        const retry = composer.retrySend(send)
        if (retry) {
          send = retry
          continue
        }
      }
      const message = failure === 'submitted'
        ? t('messages.sendAlreadySubmitted')
        : userErrorMessage(error, t('messages.sendFailed'))
      if (composer.fail(send, message, failure)) return
      showError(t('messages.sendFailedElsewhere', {
        name: communicationPeerName(
          { number: send.input.to, lineID: send.input.line_id },
          CONTACT_NAME_FIRST
        ),
        text: send.input.content,
        error: failure === 'uncertain' ? t('messages.sendAlreadySubmitted') : message
      }))
      return
    }
  }
  if (!composer.succeed(send)) return
  const sentThread = result.thread
  if (props.embeddedCompose) {
    emit('sent', sentThread?.key)
    return
  }
  if (sentThread && (composingNew.value || sentThread.key !== replyKey)) {
    // Activate the destination before navigation can suspend: any next input
    // already belongs to that conversation. The route reuses this same draft.
    composer.openThread(sentThread.key)
    await router.replace(
      messageThreadRoute(sentThread.key, messageFilterQuery())
    )
    return
  }
  scrollToEnd(send)
}

function resizeComposer(): void {
  const input = composerInput.value
  if (!input) return

  input.style.height = 'auto'
  const maxHeight = 120
  const nextHeight = Math.min(Math.max(input.scrollHeight, 42), maxHeight)
  input.style.height = `${nextHeight}px`
  input.style.overflowY = input.scrollHeight > maxHeight ? 'auto' : 'hidden'
}

function handleComposerKeydown(event: KeyboardEvent): void {
  if (
    event.key !== 'Enter' ||
    event.shiftKey ||
    event.altKey ||
    event.isComposing ||
    event.keyCode === 229
  ) return

  event.preventDefault()
  void submit()
}

function callCurrent(): void {
  if (
    dialUnavailable.value ||
    !activeRecipient.value ||
    !activeRecipientIsContactable.value
  ) return
  openDialer(
    activeRecipient.value,
    composingNew.value ? newRecipientName.value : selectedThread.value?.contact_name || '',
    activeLineID.value
  )
}

function statusLabel(status: 'submitted' | 'delivered' | 'failed' | ''): string {
  if (status === 'submitted') return t('messages.submitted')
  if (status === 'delivered') return t('messages.delivered')
  if (status === 'failed') return t('messages.sendFailed')
  return ''
}

onMounted(() => {
  window.addEventListener('focus', onMessageWindowFocus)
  document.addEventListener(
    'visibilitychange',
    onMessageDocumentVisibilityChange
  )
  void waitForInitialLoad(
    embedded.value
      ? [() => loadBootstrap(), () => loadContactIndex(), () => loadThreads()]
      : [
          () => loadBootstrap(),
          () => loadContactIndex(),
          () => refreshMessageWorkspace(selectedKey.value)
        ]
  )
  void reconcileRenderedMessages(false)
  void nextTick(resizeComposer)
})

watch(draft, () => {
  void nextTick(resizeComposer)
})

onBeforeUnmount(() => {
  composer.dispose()
  window.removeEventListener('focus', onMessageWindowFocus)
  document.removeEventListener(
    'visibilitychange',
    onMessageDocumentVisibilityChange
  )
})
</script>

<template>
  <WorkspaceMasterDetail
    class="messages-workspace"
    :has-selection="Boolean(selectedThread || composingNew)"
    :embedded="embedded"
    :batch-selecting="selecting"
  >
    <template #list>
      <WorkspaceListHeader
        :title="t('shell.messages')"
        compact-mode="floating-action"
        :count="
          !initialLoading && threadsResource.status === 'ready'
            ? filteredThreads.length
            : undefined
        "
      >
        <template #actions>
          <button
            class="pane-create-button mobile-list-fab"
            type="button"
            :disabled="Boolean(messageWriteUnavailable)"
            :title="messageWriteUnavailable || t('dashboard.newMessage')"
            @click="startMessage"
          >
            <MessageSquarePlus :size="19" />
            <span>{{ t('dashboard.newMessage') }}</span>
          </button>
        </template>
      </WorkspaceListHeader>
      <CommunicationListToolbar
        :filter-columns="3"
        :has-line-filter="lines.length > 1"
      >
        <template #primary>
          <ListSelectionToggle
            :active="selecting"
            :label="t('common.selectMultiple')"
            :done-label="t('common.done')"
            :disabled="threadsResource.status !== 'ready' || threadsResource.data.length === 0"
            @toggle="toggleSelectionMode"
          />
          <SearchField v-model="search" :placeholder="t('common.search')" />
          <LineSelector
            v-if="lines.length > 1"
            v-model="lineFilterKey"
            class="message-line-filter"
            :lines="lines"
            :default-line-id="defaultLineID"
            :label="t('messages.lineFilter')"
            include-all
            filter-mode
            :all-label="t('messages.allLines')"
            :all-description="t('messages.allLinesDescription')"
          />
        </template>
        <template #filters>
          <div class="segmented-control" role="group" :aria-label="t('messages.filter')">
            <button
              v-for="item in messageFilters"
              :key="item.value"
              type="button"
              :class="{ 'is-active': messageFilter === item.value }"
              :aria-pressed="messageFilter === item.value"
              @click="setMessageFilter(item.value)"
            >
              {{ item.label }}
            </button>
          </div>
          <FavoriteFilterButton
            :active="favoriteOnly"
            :label="t('messages.favoriteOnly')"
            @toggle="setFavoriteFilter(!favoriteOnly)"
          />
        </template>
      </CommunicationListToolbar>
      <p
        v-if="
          threadsResource.status === 'ready' &&
          (threadsResource.error || threadDeleteError)
        "
        class="field-error pane-error"
        role="alert"
      >
        {{ threadDeleteError || threadsResource.error }}
      </p>

      <LoadingSkeletonBoundary
        :loading="initialLoading || threadsResource.status === 'loading'"
      >
        <template #skeleton>
          <ListSkeleton :label="t('messages.loading')" />
        </template>
        <StatePanel
          v-if="threadsResource.status === 'forbidden'"
          state="forbidden"
          :title="t('messages.forbidden')"
          :detail="threadsResource.error"
        />
        <StatePanel
          v-else-if="threadsResource.status === 'error'"
          state="error"
          :title="t('messages.loadFailed')"
          :detail="threadsResource.error"
          retryable
          @retry="loadThreads(true)"
        />
        <div v-else class="item-list">
        <div
          v-if="
            filteredThreads.length === 0 &&
            !threadsPagination.hasMore &&
            !threadsPagination.loadingMore
          "
          class="message-list-empty"
        >
          <StatePanel
            state="empty"
            :title="
              search || messageFilter !== 'all' || favoriteOnly || lineFilterKey !== 'all'
                ? t('messages.noMatches')
                : t('messages.empty')
            "
          >
            <template
              v-if="search || messageFilter !== 'all' || favoriteOnly || lineFilterKey !== 'all'"
              #actions
            >
              <button class="secondary-button" type="button" @click="clearFilters">
                {{ t('common.clearFilters') }}
              </button>
            </template>
          </StatePanel>
          <button
            v-if="!search && !messageWriteUnavailable"
            class="secondary-button"
            type="button"
            @click="startMessage"
          >
            <MessageSquarePlus :size="17" />
            {{ t('dashboard.newMessage') }}
          </button>
        </div>
        <template v-else>
          <SelectableListRow
            v-for="thread in filteredThreads"
            :key="thread.key"
            :active="selecting"
            :selected="selection.has(thread)"
            :arriving="
              threadArrivals.isArriving(thread.key) ||
              recentIncomingThreadKeys[thread.key]
            "
            :label="t('common.selectItem', { name: displayNameForThread(thread) })"
            @toggle="selection.toggle(thread)"
          >
            <SwipeActionRow
              can-read
              :read-mode="threadIsUnread(thread) ? 'read' : 'unread'"
              :read-label="
                threadIsUnread(thread)
                  ? t('common.markRead')
                  : t('common.markUnread')
              "
              :delete-label="t('common.delete')"
              :disabled="
                selecting ||
                Boolean(deletingThreadKey) ||
                favoritePendingKey === thread.key
              "
              @read="toggleThreadRead(thread)"
              @delete="removeThread(thread)"
            >
              <MessageThreadListItem
                :thread="thread"
                :name="displayNameForThread(thread)"
                :peer="threadDisplayNumber(thread)"
                :contact-id="threadContactID(thread)"
                :contact-bound="Boolean(threadContactID(thread))"
                :line="lineTagLine(lineForKey(thread.line_id), thread.line_id)"
                :line-fallback="lineFallbackFor(thread.line_id)"
                :selected="thread.key === selectedKey && !composingNew"
                :favorite-interactive="false"
                @select="chooseThread"
              />
            </SwipeActionRow>
          </SelectableListRow>
        </template>
        <InfiniteScrollTrigger
          :has-more="threadsPagination.hasMore"
          :loading="threadsPagination.loadingMore"
          :error="threadsPagination.error"
          :loading-label="t('messages.loading')"
          :retry-label="t('common.retry')"
          @load="loadMoreThreads"
        />
        </div>
      </LoadingSkeletonBoundary>
      <BatchActionBar
        v-if="selecting"
        :selected="selectionCount"
        :total="filteredThreads.length"
        :selected-label="t('common.selectedCount', { count: selectionCount })"
        :select-all-label="t('common.selectAll')"
        :clear-all-label="t('common.clearAll')"
        :done-label="t('common.done')"
        :busy="batchBusy"
        @select-all="selection.selectAll(filteredThreads)"
        @done="selection.exit"
      >
        <button
          v-if="batchThreads.length > 0"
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
          v-if="batchThreads.length > 0"
          type="button"
          :disabled="batchBusy"
          :title="
            batchAllFavorite
              ? t('messages.unfavorite')
              : t('messages.favorite')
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
                ? t('messages.unfavorite')
                : t('messages.favorite')
            }}
          </span>
        </button>
        <button
          v-if="batchThreads.length > 0"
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
        class="conversation-pane"
        :content-key="
          initialLoading
            ? null
            : composingNew
              ? 'compose'
              : selectedThread?.key
        "
      >
        <WorkspaceDetailHeader>
          <template v-if="composingNew" #leading>
            <button
              class="icon-button mobile-compose-cancel"
              type="button"
              :title="t('messages.cancelNew')"
              :aria-label="t('messages.cancelNew')"
              @click="backToList"
            >
              <X :size="20" />
            </button>
          </template>
          <template #identity>
            <template v-if="composingNew">
              <div class="conversation-recipient">
                <ContactSuggestInput
                  :model-value="newRecipient"
                  autofocus
                  @update:model-value="editRecipient"
                  @select="chooseRecipient"
                />
                <LineSelector
                  v-if="lines.length > 0"
                  v-model="selectedLineKey"
                  class="compose-line-select"
                  :lines="lines"
                  :default-line-id="defaultLineID"
                  :label="t('messages.sendingLine')"
                  capability="message"
                  compact
                  :unavailable-label="t('messages.unsupported')"
                  @change="changeSendingLine"
                />
                <p v-else class="unavailable-note">
                  {{ t('messages.noAvailableLines') }}
                </p>
                <small v-if="newRecipientName">{{ newRecipientName }}</small>
              </div>
            </template>
            <ContactHeaderIdentity
              v-else-if="selectedThread"
              channel="message"
              :name="displayNameForThread(selectedThread)"
              :number="threadDisplayNumber(selectedThread)"
              :contact-id="activeContactID"
              :contact-bound="Boolean(activeContactID)"
              :line="lineTagLine(lineForKey(selectedThread.line_id), selectedThread.line_id)"
              :line-fallback="lineFallbackFor(selectedThread.line_id)"
            />
          </template>
          <template v-if="selectedThread && !composingNew" #actions>
            <WorkspaceDetailActions>
              <template #primary>
                <button
                  v-if="activeRecipientIsContactable"
                  class="icon-button"
                  type="button"
                  :disabled="Boolean(dialUnavailable) || !activeRecipient"
                  :title="dialUnavailable || t('calls.dial')"
                  @click="callCurrent"
                >
                  <Phone :size="19" />
                </button>
              </template>
              <template #secondary>
                <ContactNumberActions
                  v-if="activeRecipientIsContactable"
                  :number="selectedThread.peer"
                  :line-id="selectedThread.line_id"
                  :contact-id="selectedThread.contact_id"
                  compact
                  @saved="contactSaved"
                />
                <button
                  class="icon-button icon-button--danger desktop-delete-action"
                  type="button"
                  :disabled="Boolean(deletingThreadKey)"
                  :title="t('messages.delete')"
                  @click="removeThread(selectedThread)"
                >
                  <Trash2 :size="18" />
                  <span class="workspace-detail-action__label">{{ t('messages.delete') }}</span>
                </button>
              </template>
              <template #trailing>
                <FavoriteActionButton
                  :active="selectedThread.favorite"
                  :disabled="Boolean(favoritePendingKey)"
                  :activate-label="t('messages.favorite')"
                  :deactivate-label="t('messages.unfavorite')"
                  @toggle="toggleFavorite(selectedThread)"
                />
              </template>
            </WorkspaceDetailActions>
          </template>
        </WorkspaceDetailHeader>

        <div
          ref="messagesViewport"
          class="messages-scroll"
          @scroll="onMessagesScroll"
        >
          <p v-if="selectedReadError" class="message-read-error" role="alert">
            <span>{{ selectedReadError }}</span>
            <button type="button" @click="retryThreadRead">
              {{ t('common.retry') }}
            </button>
          </p>
          <InfiniteScrollTrigger
            v-if="
              !composingNew &&
              currentMessages?.status === 'ready' &&
              currentMessagePagination
            "
            :has-more="currentMessagePagination.hasMore"
            :loading="currentMessagePagination.loadingMore"
            :error="currentMessagePagination.error"
            :loading-label="t('messages.loadingConversation')"
            :retry-label="t('common.retry')"
            @load="loadOlderMessages"
          />
          <LoadingSkeletonBoundary
            :loading="!composingNew && currentMessages?.status === 'loading'"
          >
            <template #skeleton>
              <ConversationSkeleton :label="t('messages.loadingConversation')" />
            </template>
            <StatePanel
              v-if="!composingNew && currentMessages?.status === 'forbidden'"
              state="forbidden"
              :title="t('messages.conversationForbidden')"
              :detail="currentMessages.error"
            />
            <StatePanel
              v-else-if="!composingNew && currentMessages?.status === 'error'"
              state="error"
              :title="t('messages.conversationLoadFailed')"
              :detail="currentMessages.error"
              retryable
              @retry="selectedThread && openThread(selectedThread)"
            />
            <StatePanel
              v-else-if="!composingNew && currentMessages?.status === 'ready' && currentMessages.data.length === 0"
              state="empty"
              :title="t('messages.conversationEmpty')"
            />
            <div v-else-if="!composingNew" class="message-stack">
            <template v-for="message in currentMessages?.data || []" :key="message.id">
            <div v-if="messageDayBreaks[message.id]" class="message-day" role="separator">
              <span>{{ messageDayBreaks[message.id] }}</span>
            </div>
            <div
              class="message-row"
              :class="[
                `message-row--${message.direction}`,
                { 'is-arriving': recentIncomingMessageIDs[message.id] }
              ]"
            >
              <div class="message-bubble">
                <p :class="{ 'is-empty': !message.content }">{{ message.content || t('messages.noText') }}</p>
                <span class="num">
                  {{ formatMessageTime(message.timestamp) }}
                  <template
                    v-if="
                      message.direction === 'outgoing' &&
                      statusLabel(message.delivery_status)
                    "
                  >
                    · {{ statusLabel(message.delivery_status) }}
                  </template>
                </span>
              </div>
            </div>
            </template>
            </div>
            <div v-else class="new-message-empty">
            <MessageSquarePlus :size="30" />
            <strong>{{ t('dashboard.newMessage') }}</strong>
            <button
              v-if="existingRecipientThread"
              class="existing-thread-button"
              type="button"
              @click="viewExistingRecipientThread"
            >
              {{ t('messages.viewExistingConversation') }}
            </button>
            </div>
          </LoadingSkeletonBoundary>
          <div ref="messagesEnd" />
        </div>

        <footer v-if="!selectedThreadIsOneWay" class="message-composer">
          <div class="composer-row">
            <textarea
              ref="composerInput"
              v-model="draft"
              rows="1"
              :placeholder="t('messages.enterMessage')"
              :aria-label="t('messages.enterMessage')"
              aria-describedby="message-composer-meta"
              :disabled="Boolean(messageWriteUnavailable)"
              @input="resizeComposer"
              @keydown="handleComposerKeydown"
            />
            <button
              class="send-button"
              type="button"
              :disabled="Boolean(sendDisabledReason) || sending"
              :title="sendDisabledReason || t('messages.send')"
              :aria-label="t('messages.send')"
              @click="submit"
            >
              <LoaderCircle v-if="sending" class="spin" :size="19" />
              <Send v-else :size="19" />
            </button>
          </div>
          <div
            v-if="(selectedThread && !composingNew && lines.length > 1) || draftLengthVisible"
            id="message-composer-meta"
            class="composer-meta"
          >
            <span v-if="selectedThread && !composingNew && lines.length > 1" class="composer-meta__line">
              {{ t('messages.sendingFrom') }}
              <LineTag
                :line="lineTagLine(lineForKey(selectedThread.line_id), selectedThread.line_id)"
                :fallback="lineFallbackFor(selectedThread.line_id)"
                variant="dot"
              />
            </span>
            <span
              v-if="draftLengthVisible"
              class="composer-meta__length"
              :class="{ 'is-split': draftLength.segments > 1 }"
              aria-live="polite"
            >
              {{
                t('messages.smsLength', {
                  used: draftLength.units,
                  limit: draftLength.limit,
                  count: draftLength.segments
                })
              }}
            </span>
          </div>
          <p v-if="messageWriteUnavailable" class="unavailable-note">
            {{ messageWriteUnavailable }}
          </p>
          <p v-else-if="sendError" class="field-error">{{ sendError }}</p>
        </footer>
        <footer v-else class="message-composer message-composer--readonly">
          <p class="unavailable-note">{{ t('messages.senderDoesNotAcceptReplies') }}</p>
        </footer>

        <template #empty>
          <LoadingSkeletonBoundary :loading="initialLoading">
            <template #skeleton>
              <ConversationSkeleton :label="t('messages.loading')" framed />
            </template>
            <StatePanel
              state="empty"
              :title="t('messages.selectConversation')"
              :detail="t('messages.detailPlaceholder')"
            >
              <template #icon><MessageSquare :size="24" /></template>
            </StatePanel>
          </LoadingSkeletonBoundary>
        </template>
      </WorkspaceDetailPane>
    </template>
  </WorkspaceMasterDetail>
</template>

<style scoped>
.messages-workspace.is-embedded {
  grid-template-columns: minmax(0, 1fr);
}

.existing-thread-button {
  display: inline-flex;
  min-height: 34px;
  align-items: center;
  justify-content: center;
  gap: 7px;
  padding: 0 12px;
  color: var(--accent-strong);
  font-weight: var(--weight-strong);
  background: var(--surface);
  border: 1px solid var(--accent);
  border-radius: var(--radius-sm);
}

.message-list-empty {
  display: flex;
  min-height: 220px;
  flex: 1;
  flex-direction: column;
  align-items: center;
  justify-content: center;
  gap: 10px;
}

.message-list-empty :deep(.state-panel) {
  min-height: auto;
  flex: 0 0 auto;
}

.message-composer--readonly .unavailable-note {
  margin: 0;
  text-align: center;
}

.message-row.is-arriving {
  animation: incoming-message calc(var(--motion-slow) * 2) var(--ease-standard);
}

@keyframes incoming-message {
  from {
    opacity: 0;
    transform: translateY(var(--space-2));
  }
}

@media (prefers-reduced-motion: reduce) {
  .message-row.is-arriving {
    animation: none;
  }
}

@media (max-width: 640px) {
  .mobile-compose-cancel {
    display: none;
  }
}

.conversation-recipient {
  display: grid;
  min-width: 0;
  grid-template-columns: minmax(0, 1fr) auto;
  align-items: center;
  gap: var(--space-2);
}

.conversation-recipient :deep(.suggest-input) {
  min-width: 0;
}

.conversation-recipient > small {
  grid-column: 1 / -1;
  margin-top: -2px;
}

.conversation-recipient > .unavailable-note {
  grid-column: 1 / -1;
}

.message-read-error {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-3);
  margin: 0 0 14px;
  padding: 10px 12px;
  color: var(--danger);
  font-size: var(--text-sm);
  background: var(--danger-soft);
  border: 1px solid var(--danger-border);
  border-radius: var(--radius-sm);
}

.message-read-error button {
  flex: 0 0 auto;
  color: var(--danger);
  font-weight: var(--weight-strong);
}

.pane-error {
  margin: 0 16px 8px;
}


</style>
