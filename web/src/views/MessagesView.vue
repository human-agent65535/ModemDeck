<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, onMounted, ref, watch } from 'vue'
import { useI18n } from 'vue-i18n'
import { useRoute, useRouter } from 'vue-router'
import {
  CircleAlert,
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
import type { Contact, ContactIndexEntry, MessageLink, MessageMatch, MessageThread } from '../api/types'
import ContactHeaderIdentity from '../components/ContactHeaderIdentity.vue'
import ContactNumberActions from '../components/ContactNumberActions.vue'
import InfiniteScrollTrigger from '../components/InfiniteScrollTrigger.vue'
import FavoriteFilterButton from '../components/FavoriteFilterButton.vue'
import ContactSuggestInput from '../components/ContactSuggestInput.vue'
import CopyCodeButton from '../components/CopyCodeButton.vue'
import LineSelector from '../components/LineSelector.vue'
import LineTag from '../components/LineTag.vue'
import ListSkeleton from '../components/ListSkeleton.vue'
import LoadFailure from '../components/LoadFailure.vue'
import ListSelectionToggle from '../components/ListSelectionToggle.vue'
import NumberCountry from '../components/NumberCountry.vue'
import MessageLinkDialog from '../components/MessageLinkDialog.vue'
import MessageMatchListItem from '../components/MessageMatchListItem.vue'
import MessageText from '../components/MessageText.vue'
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
import { useDebouncedCallback } from '../composables/useDebouncedCallback'
import { useInitialLoadBarrier } from '../composables/useInitialLoadBarrier'
import { useDurablePageRefresh } from '../composables/useDurablePageRefresh'
import { useListArrivals } from '../composables/useListArrivals'
import { useListSelection } from '../composables/useListSelection'
import { useMessageComposer } from '../composables/useMessageComposer'
import { useMessageSearch } from '../composables/useMessageSearch'
import {
  messageComposeContextFromReference,
  messageComposeRoute,
  messageThreadKeyFromReference,
  messageThreadRoute,
  type MessageComposeContext
} from '../router/messageRoute'
import { attempt } from '../state/attempt'
import { requestConfirmation } from '../state/confirmation'
import { openedByKey } from '../state/messageDrafts'
import {
  conversationOf,
  deleteConversations,
  forgetListedOutgoing,
  isUnlisted,
  outgoingIn,
  resendOutgoing,
  sendOutgoing,
  showOutgoing,
  takeBackOutgoing,
  unlistedThreads,
  type OutgoingMessage
} from '../state/outgoingMessages'
import { openDialer } from '../state/ui'
import { isDialEntry, phoneDestination } from '../utils/format'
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
  refreshThreads,
  recentIncomingThreadKeys,
  refreshMessages,
  refreshMessageWorkspace,
  resetMissingLineFilter,
  resolveCommunicationTarget,
  setThreadsFavorite,
  threadReadErrors,
  threadIsUnread,
  threadsPagination,
  threadsResource
} from '../state/workspace'
import { formatMessageDay, formatMessageTime } from '../utils/format'
import { lineTagLine } from '../utils/lineIdentity'
import { communicationQuery, matchesCommunicationQuery } from '../utils/communicationSearch'
import { conversationEntries, type ConversationEntry } from './messages/conversation'
import { messageReturnRoute, messageThreadUsesLine } from './messages/messageFlow'
import {
  canAcknowledgeMessageThread,
  messageViewportIsAtBottom
} from './messages/messageReadVisibility'
import { LocalizedError } from '../utils/errorMessage'
import { isComposing } from '../utils/inputMethod'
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
  sent: [threadKey: string]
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
const newRecipientName = composer.recipientName
const selectedLineKey = composer.lineID
const selectedRecipientContactID = composer.recipientContactID
const selectedRecipientPreferredLineID = computed(() =>
  contactIndexEntry(selectedRecipientContactID.value)?.preferred_line_id
)
const composeContextLineKey = composer.contextLineKey
const recipientSourceLineID = composer.recipientSourceLineID
const lineSelectionOverridden = composer.lineChosen
const closeComposeLabel = computed(() => composer.sentTo.value ? t('common.close') : t('messages.cancelNew'))
const resolvedComposeTarget = computed(() => {
  if (composer.sentTo.value) return composer.sentTo.value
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
const deletingThreadKey = ref('')
const messagesViewport = ref<HTMLElement | null>(null)
const messagesEnd = ref<HTMLElement | null>(null)
const messageStack = ref<HTMLElement | null>(null)
const threadList = ref<HTMLElement | null>(null)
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
const conversations = computed(() => [...unlistedThreads.value, ...threadsResource.data])
const selectedKey = composer.threadKey
const selectedThread = computed(() =>
  conversations.value.find(thread => thread.key === selectedKey.value)
)
const currentMessages = computed(() =>
  selectedKey.value ? messagesFor(selectedKey.value) : null
)
const currentMessagePagination = computed(() =>
  selectedThread.value ? messagePaginationFor(selectedThread.value.key) : null
)
// A new message and the conversation it opens share their page, and so the field being typed in.
const pageKey = computed(() =>
  !initialLoading.value && (composingNew.value || selectedThread.value) ? composer.draftID.value : null
)
const selectedReadError = computed(() =>
  selectedThread.value ? threadReadErrors[selectedThread.value.key] || '' : ''
)
const selectedRefreshError = computed(() =>
  currentMessages.value?.status === 'ready' ? currentMessages.value.error : ''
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
  return conversations.value.filter(thread => {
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
      names: [displayNameForThread(thread), thread.contact_name],
      numbers: [thread.peer]
    })
  })
})
const searching = computed(() => Boolean(search.value.trim()))
// Read and favorite are properties of conversations: with such a filter only those are searched.
const messageQuery = computed(() =>
  messageFilter.value === 'all' && !favoriteOnly.value ? search.value.trim() : ''
)
const messageSearch = useMessageSearch(() => ({
  q: messageQuery.value,
  line_id: lineFilterKey.value === 'all' ? undefined : lineFilterKey.value
}))
const matches = messageSearch.found
// Only conversations can be selected.
const showsMatches = computed(() => Boolean(messageQuery.value) && !selecting.value)
const nothingListed = computed(
  () =>
    !filteredThreads.value.length &&
    !threadsPagination.hasMore &&
    !threadsPagination.loadingMore &&
    (!showsMatches.value || (matches.status === 'ready' && !matches.data.length))
)
/** The message that a result of the search leads to in the conversation on the screen. */
const messageToShow = computed(() => {
  const at = embedded.value ? '' : String(route.query.at ?? '')
  const opened = messageThreadKeyFromReference(route.params.threadRef) === selectedKey.value
  return opened && /^\d+$/.test(at) ? at : ''
})
const batchThreads = computed(() => selection.selected(filteredThreads.value))
const batchListed = computed(() => batchThreads.value.filter(thread => !isUnlisted(thread)))
const batchHasUnread = computed(() => batchListed.value.some(threadIsUnread))
const batchAllFavorite = computed(
  () =>
    batchListed.value.length > 0 &&
    batchListed.value.every(thread => thread.favorite)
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
const conversation = computed(() => {
  if (composingNew.value) {
    const { lineID, number } = composer.sentTo.value ?? { lineID: activeLineID.value, number: activeRecipient.value }
    return conversationOf(lineID, number)
  }
  const thread = selectedThread.value
  return thread ? conversationOf(thread.line_id, thread.peer) : ''
})
const existingRecipientThread = computed(() =>
  composingNew.value
    ? threadsResource.data.find(
        thread => conversationOf(thread.line_id, thread.peer) === conversation.value
      )
    : undefined
)
const entries = computed(() =>
  conversationEntries(
    composingNew.value ? [] : currentMessages.value?.data || [],
    outgoingIn(conversation.value)
  )
)
// A day separator precedes the first message of each calendar day.
const messageDayBreaks = computed(() => {
  const breaks: Record<string, string> = {}
  let previousDay = ''
  for (const entry of entries.value) {
    const day = new Date(entry.timestamp).toDateString()
    if (day !== previousDay) breaks[entry.key] = formatMessageDay(entry.timestamp)
    previousDay = day
  }
  return breaks
})
const sendUnavailable = computed(() => {
  if (messageWriteUnavailable.value) return messageWriteUnavailable.value
  if (selectedThreadIsOneWay.value) return t('messages.senderDoesNotAcceptReplies')
  if (!activeRecipient.value) return t('messages.selectRecipient')
  if (!activeLineID.value) return t('messages.selectLine')
  if (lineSupports(activeLine.value, 'message') === false) {
    return t('messages.lineUnsupported')
  }
  return ''
})
const sendDisabledReason = computed(
  () => sendUnavailable.value || (draft.value.trim() ? '' : t('messages.enterMessage'))
)

let composeReturnThreadKey = ''
// The address of the new message on the page, until something was sent from there.
let composeReference = route.query.compose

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

const peerName = computed(() => selectedThread.value ? displayNameForThread(selectedThread.value) : '')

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
  // A picked line stays, also while it is unplugged: the message would go out from another SIM.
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

function openCompose(context: MessageComposeContext): void {
  if (composer.openCompose(context)) syncComposeLine(true)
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
      openCompose({
        recipient: props.initialRecipient,
        name: props.initialRecipientName,
        lineKey: props.contextLineKey
      })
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
      composeReference = route.query.compose
      openCompose(context)
      return
    }
    const key = messageThreadKeyFromReference(route.params.threadRef)
    if (composingNew.value && composer.sentTo.value && key === conversation.value) return
    composer.openThread(key)
  },
  { immediate: true }
)

// When nothing is left of what was sent from the page of a new message, it is that of a new message again.
watch(
  () => Boolean(composingNew.value && composer.sentTo.value) && !entries.value.length && !existingRecipientThread.value,
  gone => { if (gone) composer.sentTo.value = null }
)

// Loading the page again leads to the conversation that something was sent to, or else to the new message.
watch([composer.draftID, composer.sentTo], ([draftID, sentTo], [previousID]) => {
  if (draftID !== previousID || !composingNew.value || embedded.value) return
  void router.replace(
    sentTo
      ? messageThreadRoute(conversation.value, messageFilterQuery())
      : { name: 'messages', query: { ...messageFilterQuery(), compose: composeReference } }
  )
})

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

watch([search, lineFilterKey], () => {
  selection.clear()
  if (threadList.value) threadList.value.scrollTop = 0
})

watch(filteredThreads, threads => selection.reconcile(threads))

// Where the conversation on the screen has yet to go: to the message it was opened for, or with '' to its end.
let destination: string | undefined
const foundMessage = ref('')
const unmarkFound = useDebouncedCallback(() => { foundMessage.value = '' }, 2_000)

watch(
  [selectedKey, () => selectedThread.value?.key || '', composingNew, messageToShow],
  () => {
    const thread = selectedThread.value
    if (!composingNew.value && thread) void openThread(thread)
  },
  { immediate: true }
)

// The list starts with the latest conversations. One to be opened, or whoever is searched for, may be further on.
const moreThreads = computed(() => threadsPagination.hasMore && !threadsPagination.error)
const seekingThread = computed(() =>
  moreThreads.value && !composingNew.value && Boolean(selectedKey.value) && !selectedThread.value
)
watch(
  () => (seekingThread.value || (searching.value && moreThreads.value)) &&
    !threadsPagination.loadingMore && threadsPagination.nextCursor,
  cursor => { if (cursor) void loadMoreThreads() },
  { immediate: true }
)

watch(
  () => currentMessages.value?.data,
  messages => {
    if (messages) forgetListedOutgoing(messages)
  }
)

watch(entries, () => {
  if (destination !== undefined) return
  const followLatest =
    viewportAtBottom.value && messageDocumentIsReadable()
  void reconcileRenderedMessages(followLatest)
})

/** Goes there as soon as that is drawn, which a skeleton can hold up for a moment after it came. */
function arrive(): void {
  if (destination === undefined || !messageStack.value) return
  if (destination) {
    const row = messageStack.value.querySelector(`[data-message="${destination}"]`)
    if (!row) return
    row.scrollIntoView({ block: 'center' })
    foundMessage.value = destination
    unmarkFound.schedule()
  } else {
    scrollMessageViewportToEnd()
  }
  destination = undefined
  updateMessageViewportPosition()
  void acknowledgeSelectedThreadRead(true)
}
watch(messageStack, arrive, { flush: 'post' })

function scrollToEnd(): void {
  const presentation = composer.presentation()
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
  // state of their own. What is cached stays on the screen meanwhile. Opened as
  // usual, it begins with its latest page again, however much was loaded before.
  const presentation = composer.presentation()
  const at = messageToShow.value
  const isCurrent = () => composer.isCurrent(presentation) && at === messageToShow.value
  const resource = messagesFor(thread.key)
  destination = at
  const cached = resource.status === 'ready' && (!at || resource.data.some(message => message.id === at))
  if (cached) void nextTick(() => { if (isCurrent()) arrive() })
  const messages = await (cached ? refreshMessages(thread, !at) : loadMessages(thread, true, at))
  if (!messages || !isCurrent()) return

  await nextTick()
  if (!isCurrent()) return
  // The end may be further down by now.
  if (cached && !at) destination = ''
  arrive()
}

async function acknowledgeSelectedThreadRead(retry = false): Promise<void> {
  const current = selectedThread.value
  if (
    !current ||
    (!retry && Boolean(threadReadErrors[current.key])) ||
    !canAcknowledgeMessageThread({
      selected: selectedKey.value === current.key,
      messagesReady: currentMessages.value?.status === 'ready' && destination === undefined,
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
  // Moved by a new size, not by somebody: the observer of the size deals with it.
  if (messagesViewport.value && sizeOf(messagesViewport.value) !== viewportSize) return
  followMessageViewport()
}

function followMessageViewport(): void {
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

function toggleThreadRead(thread: MessageThread): Promise<boolean> {
  const about = `thread-read:${thread.key}`
  if (!threadIsUnread(thread)) {
    return attempt(about, t('common.markUnread'), () => markThreadUnreadInView(thread))
  }
  keepInUnreadFilter(thread)
  return attempt(about, t('common.markRead'), async () => {
    if (!(await markThreadRead(thread))) throw new LocalizedError(threadReadErrors[thread.key])
  })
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

function chooseMatch(message: MessageMatch): void {
  manuallyUnreadThreadKeys.value.delete(message.thread_key)
  composeReturnThreadKey = ''
  // Somebody may have moved away from it since.
  if (message.id === messageToShow.value && selectedThread.value) void openThread(selectedThread.value)
  else void router.push(messageThreadRoute(message.thread_key, { ...messageFilterQuery(), at: message.id }))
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
  await attempt(`thread-delete:${thread.key}`, t('messages.deleteFailed'), async () => {
    await deleteConversations([thread])
    if (selectedKey.value === thread.key) {
      if (embedded.value) emit('close')
      else await router.replace({ name: 'messages', query: messageFilterQuery() })
    }
  })
  deletingThreadKey.value = ''
}

async function toggleFavorite(thread: MessageThread): Promise<void> {
  if (favoritePendingKey.value) return
  favoritePendingKey.value = thread.key
  await attempt(`thread-favorite:${thread.key}`, t('common.favoriteFailed'), () =>
    setThreadsFavorite([thread], !thread.favorite)
  )
  favoritePendingKey.value = ''
}

async function batchSetRead(read: boolean): Promise<void> {
  if (batchBusy.value || batchListed.value.length === 0) return
  batchBusy.value = true
  await attempt('threads-read', read ? t('common.markRead') : t('common.markUnread'), async () => {
    if (read) {
      await markThreadsRead(batchListed.value)
      return
    }
    const insertedManualKeys: string[] = []
    for (const thread of batchListed.value) {
      if (!manuallyUnreadThreadKeys.value.has(thread.key)) {
        insertedManualKeys.push(thread.key)
      }
      manuallyUnreadThreadKeys.value.add(thread.key)
    }
    try {
      await markThreadsUnread(batchListed.value)
    } catch (error) {
      for (const key of insertedManualKeys) {
        manuallyUnreadThreadKeys.value.delete(key)
      }
      throw error
    }
  })
  batchBusy.value = false
}

async function batchSetFavorite(favorite: boolean): Promise<void> {
  if (batchBusy.value || batchListed.value.length === 0) return
  batchBusy.value = true
  await attempt('threads-favorite', t('common.favoriteFailed'), () =>
    setThreadsFavorite(batchListed.value, favorite)
  )
  batchBusy.value = false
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
  await attempt('threads-delete', t('messages.deleteFailed'), async () => {
    const deletedKeys = new Set(threads.map(thread => thread.key))
    await deleteConversations(threads)
    if (deletedKeys.has(selectedKey.value)) {
      await router.replace({ name: 'messages', query: messageFilterQuery() })
    }
    selection.exit()
  })
  batchBusy.value = false
}

function toggleSelectionMode(): void {
  selection.toggleMode()
}

function startMessage(): void {
  if (messageWriteUnavailable.value) return
  composeReturnThreadKey = selectedThread.value?.key || ''
  const blank = { recipient: '', name: '', lineKey: '' }
  openCompose(blank)
  void router.push(messageComposeRoute(blank, messageFilterQuery()))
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
  composer.close()
  if (embedded.value) {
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

function submit(): void {
  syncComposeLine()
  if (sendDisabledReason.value) return
  const content = draft.value.trim()
  draft.value = ''
  if (composingNew.value) {
    composer.sentTo.value = { lineID: activeLineID.value, number: activeRecipient.value }
  }
  send(content)
}

function send(content: string): void {
  sendOutgoing({ line_id: activeLineID.value, to: activeRecipient.value, content })
  scrollToEnd()
}

async function sendAgain(entry: ConversationEntry): Promise<void> {
  const message = entry.outgoing
  if (!message) {
    send(entry.content)
    return
  }
  if (message.state === 'possiblySent') {
    const confirmed = await requestConfirmation({
      title: t('messages.sendAnotherTitle'),
      message: t('messages.sendAnotherMessage'),
      confirmLabel: t('messages.sendAnother')
    })
    if (!confirmed) return
  }
  resendOutgoing(message)
  scrollToEnd()
}

/** A conversation that only this browser knew goes with the last message that was not sent. */
function conversationIsGone(): boolean {
  return !composingNew.value && !selectedThread.value
}

function writeAgain(message: OutgoingMessage): void {
  const texts = [takeBackOutgoing(message), draft.value]
  if (conversationIsGone()) {
    // It is a new message again, which can go to another number as well.
    draft.value = ''
    const context = { recipient: message.input.to, name: '', lineKey: message.input.line_id }
    openCompose(context)
    texts.push(draft.value)
    void router.replace(messageComposeRoute(context, messageFilterQuery()))
  }
  draft.value = texts.filter(text => text.trim()).join('\n')
  composerInput.value?.focus()
}

async function removeUnsent(message: OutgoingMessage): Promise<void> {
  const confirmed = await requestConfirmation({
    title: t('messages.deleteUnsentTitle'),
    confirmLabel: t('common.delete'),
    tone: 'danger'
  })
  if (!confirmed) return
  takeBackOutgoing(message)
  if (conversationIsGone()) await router.replace({ name: 'messages', query: messageFilterQuery() })
}

const linkOpen = ref(false)
const shownLink = ref<MessageLink>()

function showLink(link: MessageLink): void {
  shownLink.value = link
  linkOpen.value = true
}

const stopShowing = showOutgoing({
  // A page that is being left shows nothing any more.
  conversation: () =>
    route.name === (embedded.value ? 'dashboard' : 'messages') ? conversation.value : '',
  sent: thread => {
    // One that was only begun stays, also to the same person.
    if (composingNew.value ? !composer.sentTo.value : thread.key === selectedKey.value) return
    composer.enterThread(thread.key)
    if (embedded.value) emit('sent', thread.key)
    else void router.replace(messageThreadRoute(thread.key, messageFilterQuery()))
  }
})

function resizeComposer(): void {
  const input = composerInput.value
  if (!input) return

  input.style.height = 'auto'
  const maxHeight = 120
  const nextHeight = Math.min(Math.max(input.scrollHeight, 42), maxHeight)
  input.style.height = `${nextHeight}px`
  input.style.overflowY = input.scrollHeight > maxHeight ? 'auto' : 'hidden'
  // While the field was measured, the messages had its room as well and may have moved into it.
  if (viewportAtBottom.value) scrollMessageViewportToEnd()
}

watch([openedByKey, composerInput], ([key, input]) => {
  if (!key || key !== selectedKey.value || !input) return
  openedByKey.value = ''
  input.focus()
}, { flush: 'post' })

function handleComposerKeydown(event: KeyboardEvent): void {
  if (isComposing(event)) return
  if (event.key === 'Escape') {
    document.querySelector<HTMLElement>('.list-item--thread.is-selected')?.focus()
    return
  }
  if (event.key !== 'Enter' || event.shiftKey || event.altKey) return

  event.preventDefault()
  submit()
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

// What is not known to have been sent says so below the bubble, with what can be done about it.
function isUnsent({ state }: ConversationEntry): boolean {
  return state === 'failed' || state === 'unconfirmed' || state === 'possiblySent'
}

function sendAgainLabel({ state }: ConversationEntry): string {
  if (state === 'unconfirmed') return t('common.retry')
  return state === 'possiblySent' ? t('messages.sendAnother') : t('messages.sendAgain')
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
      // The conversation itself is loaded by opening it.
      : [() => loadBootstrap(), () => loadContactIndex(), () => refreshMessageWorkspace()]
  )
  void reconcileRenderedMessages(false)
  void nextTick(resizeComposer)
})

watch(draft, () => {
  void nextTick(resizeComposer)
})

// When the messages get more or less room, or wrap otherwise, below a reply or beside a call,
// whoever is at the last one stays there, and whoever sees it only now is there from now on.
let viewportSize = ''
const sizeOf = ({ clientWidth, clientHeight }: HTMLElement): string => `${clientWidth}x${clientHeight}`
const viewportResizing = new ResizeObserver(() => {
  if (!messagesViewport.value) return
  viewportSize = sizeOf(messagesViewport.value)
  if (viewportAtBottom.value) scrollMessageViewportToEnd()
  else followMessageViewport()
})
watch(messagesViewport, viewport => {
  viewportResizing.disconnect()
  if (viewport) viewportResizing.observe(viewport)
})

onBeforeUnmount(() => {
  viewportResizing.disconnect()
  stopShowing()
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
        :more="threadsPagination.hasMore"
        compact-mode="floating-action"
        :count="
          !initialLoading && threadsResource.status === 'ready' && !messageQuery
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
            :disabled="threadsResource.status !== 'ready' || conversations.length === 0"
            @toggle="toggleSelectionMode"
          />
          <SearchField
            v-model="search"
            maxlength="200"
            :placeholder="t('common.search')"
            v-on="messageSearch.fieldListeners"
          />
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
      <LoadFailure
        v-if="threadsResource.status === 'ready' && threadsResource.error"
        @retry="refreshThreads"
      >
        <p class="field-error pane-error" role="alert">{{ threadsResource.error }}</p>
      </LoadFailure>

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
        <div v-else ref="threadList" class="item-list">
        <div v-if="nothingListed" class="message-list-empty">
          <StatePanel
            state="empty"
            :title="
              showsMatches
                ? t('shell.noSearchResults')
                : search || messageFilter !== 'all' || favoriteOnly || lineFilterKey !== 'all'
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
          <h2 v-if="showsMatches && filteredThreads.length > 0" class="message-list-group">
            {{ t('messages.conversations') }}
          </h2>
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
              :can-read="!isUnlisted(thread)"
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
          v-if="!searching || threadsPagination.error"
          :has-more="threadsPagination.hasMore"
          :loading="threadsPagination.loadingMore"
          :error="threadsPagination.error"
          :loading-label="t('messages.loading')"
          :retry-label="t('common.retry')"
          @load="loadMoreThreads"
        />
        <template v-if="showsMatches && !nothingListed">
          <h2 class="message-list-group">{{ t('shell.messages') }}</h2>
          <LoadFailure v-if="matches.error" @retry="messageSearch.retry">
            <p class="message-list-status is-error" role="alert">
              {{ matches.error }}
              <button type="button" @click="messageSearch.retry">{{ t('common.retry') }}</button>
            </p>
          </LoadFailure>
          <p v-else-if="matches.data.length === 0" class="message-list-status" role="status">
            {{ matches.status === 'ready' ? t('shell.noSearchResults') : t('shell.searching') }}
          </p>
          <div class="message-list-matches">
            <MessageMatchListItem
              v-for="message in matches.data"
              :key="message.id"
              :message="message"
              :name="communicationPeerName(
                { number: message.peer, lineID: message.line_id, recordName: message.contact_name },
                CONTACT_NAME_FIRST
              )"
              :peer="displayPhoneNumber(message.peer, message.line_id)"
              :contact-id="contactIDForRecord(message.peer, message.line_id)"
              :line="lineTagLine(lineForKey(message.line_id), message.line_id)"
              :line-fallback="lineFallbackFor(message.line_id)"
              :selected="message.id === messageToShow"
              @select="chooseMatch(message)"
            />
          </div>
          <InfiniteScrollTrigger
            :has-more="messageSearch.pagination.hasMore"
            :loading="messageSearch.pagination.loadingMore"
            :error="messageSearch.pagination.error"
            :loading-label="t('messages.loading')"
            :retry-label="t('common.retry')"
            @load="messageSearch.loadMore"
          />
        </template>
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
          v-if="batchListed.length > 0"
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
          v-if="batchListed.length > 0"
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
        :content-key="pageKey"
      >
        <WorkspaceDetailHeader>
          <template v-if="composingNew" #leading>
            <button
              class="icon-button mobile-compose-cancel"
              type="button"
              :title="closeComposeLabel"
              :aria-label="closeComposeLabel"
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
                <NumberCountry
                  v-else-if="isDialEntry(composeRecipient)"
                  :number="composeRecipient"
                  :line-id="selectedLineKey"
                  @use="editRecipient"
                />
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
              <template v-if="!isUnlisted(selectedThread)" #trailing>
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
          <LoadFailure v-if="selectedReadError" @retry="retryThreadRead">
            <p class="message-read-error" role="alert">
              <span>{{ selectedReadError }}</span>
              <button type="button" @click="retryThreadRead">
                {{ t('common.retry') }}
              </button>
            </p>
          </LoadFailure>
          <LoadFailure
            v-else-if="selectedRefreshError"
            @retry="selectedThread && openThread(selectedThread)"
          >
            <p class="message-read-error" role="alert">
              <span>{{ selectedRefreshError }}</span>
              <button type="button" @click="selectedThread && openThread(selectedThread)">
                {{ t('common.retry') }}
              </button>
            </p>
          </LoadFailure>
          <InfiniteScrollTrigger
            v-if="
              !composingNew &&
              currentMessages?.status === 'ready' &&
              currentMessagePagination
            "
            :has-more="currentMessagePagination.hasMore && Boolean(messageStack)"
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
            <div v-else-if="entries.length > 0" ref="messageStack" class="message-stack">
              <template v-for="entry in entries" :key="entry.key">
                <div v-if="messageDayBreaks[entry.key]" class="message-day" role="separator">
                  <span>{{ messageDayBreaks[entry.key] }}</span>
                </div>
                <div
                  class="message-row"
                  :class="[
                    `message-row--${entry.direction}`,
                    {
                      'is-arriving': entry.message && recentIncomingMessageIDs[entry.message.id],
                      'is-found': entry.message && entry.message.id === foundMessage
                    }
                  ]"
                  :data-message="entry.message?.id"
                >
                  <div class="message-bubble">
                    <!-- The side of a bubble says this to those who see it. -->
                    <span class="sr-only">{{ entry.direction === 'outgoing' ? t('messages.you') : peerName }}: </span>
                    <p v-if="entry.content">
                      <MessageText :content="entry.content" :links="entry.message?.links" @link="showLink" />
                    </p>
                    <p v-else class="is-empty">{{ t('messages.noText') }}</p>
                    <span class="num">
                      {{ formatMessageTime(entry.timestamp) }}
                      <template v-if="entry.state && !isUnsent(entry)">
                        · {{ t(`messages.${entry.state}`) }}
                      </template>
                    </span>
                  </div>
                  <CopyCodeButton v-if="entry.message?.code" :code="entry.message.code" />
                  <div v-if="isUnsent(entry)" class="message-unsent" :class="`is-${entry.state}`">
                    <!-- What has just stopped is read out; what the history holds is not. -->
                    <span class="message-unsent__state" :role="entry.outgoing ? 'alert' : undefined">
                      <CircleAlert :size="14" aria-hidden="true" />
                      {{ t(`messages.${entry.state}`) }}
                    </span>
                    <template v-if="!entry.repeated && !sendUnavailable">
                      <span aria-hidden="true">·</span>
                      <button type="button" @click="sendAgain(entry)">{{ sendAgainLabel(entry) }}</button>
                      <template v-if="entry.outgoing?.state === 'failed'">
                        <span aria-hidden="true">·</span>
                        <button type="button" @click="writeAgain(entry.outgoing)">
                          {{ t('messages.writeAgain') }}
                        </button>
                      </template>
                    </template>
                    <template v-if="entry.outgoing">
                      <span aria-hidden="true">·</span>
                      <button type="button" @click="removeUnsent(entry.outgoing)">{{ t('common.delete') }}</button>
                    </template>
                  </div>
                  <small v-if="entry.outgoing?.reason" class="message-unsent__reason" role="alert">
                    {{ entry.outgoing.reason }}
                  </small>
                </div>
              </template>
            </div>
            <StatePanel
              v-else-if="!composingNew && currentMessages?.status === 'ready'"
              state="empty"
              :title="t('messages.conversationEmpty')"
            />
            <div v-else-if="composingNew" class="new-message-empty">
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
            <!-- Without taking the focus: the next message can be written at once. -->
            <button
              class="send-button"
              type="button"
              :disabled="Boolean(sendDisabledReason)"
              :title="sendDisabledReason || t('messages.send')"
              :aria-label="t('messages.send')"
              @mousedown.prevent
              @click="submit"
            >
              <Send :size="19" />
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
        </footer>
        <footer v-else class="message-composer message-composer--readonly">
          <p class="unavailable-note">{{ t('messages.senderDoesNotAcceptReplies') }}</p>
        </footer>

        <template #empty>
          <LoadingSkeletonBoundary :loading="Boolean(selectedKey) && (initialLoading || seekingThread)">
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
  <MessageLinkDialog :open="linkOpen" :link="shownLink" @close="linkOpen = false" />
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

/* Stays in sight, so that a long group still says what it lists. */
.message-list-group {
  position: sticky;
  z-index: 6;
  top: 0;
  padding: 11px 16px 9px;
  color: var(--muted);
  font-size: var(--text-xs);
  background: var(--surface-subtle);
  border-bottom: 1px solid var(--border);
}

.message-list-matches {
  background: var(--surface);
}

.message-list-status {
  padding: 24px 16px;
  color: var(--muted);
  font-size: var(--text-sm);
  text-align: center;
}

.message-list-status.is-error {
  color: var(--danger);
}

.message-list-status button {
  color: inherit;
  font-weight: var(--weight-strong);
}

.message-composer--readonly .unavailable-note {
  margin: 0;
  text-align: center;
}

.messages-scroll {
  display: flex;
  min-height: 0;
  flex: 1;
  flex-direction: column;
  padding: 20px clamp(18px, 4vw, 56px);
  overflow-y: auto;
  background: var(--surface-canvas);
}

.message-stack {
  display: flex;
  width: 100%;
  max-width: var(--content-editor-max);
  margin-top: auto;
  margin-inline: auto;
  flex-direction: column;
  gap: 2px;
}

.message-day {
  display: flex;
  justify-content: center;
  margin: var(--space-4) 0 var(--space-2);
}

.message-day span {
  padding: 3px 10px;
  color: var(--muted);
  font-size: var(--text-2xs);
  font-weight: var(--weight-medium);
  background: var(--control-muted);
  border-radius: var(--radius-pill);
}

/* Bubbles from the same side group tightly; a side change opens a gap. */
.message-row--incoming + .message-row--outgoing,
.message-row--outgoing + .message-row--incoming {
  margin-top: var(--space-2);
}

.message-row {
  display: flex;
  flex-direction: column;
}

.message-row--incoming {
  align-items: flex-start;
}

.message-row--outgoing {
  align-items: flex-end;
}

.message-bubble {
  position: relative;
  max-width: min(75%, 560px);
  padding: 8px 12px 6px;
  background: var(--surface);
  border-radius: var(--radius-lg);
  box-shadow: var(--elev-1);
  transition: box-shadow var(--motion-slow) var(--ease-standard);
}

.message-row--incoming .message-bubble {
  --message-link: var(--accent-strong);
}

.message-row--outgoing .message-bubble {
  color: var(--on-accent);
  background: var(--accent);
  box-shadow: none;
}

.message-row--incoming + .message-row--incoming .message-bubble {
  border-top-left-radius: 6px;
}

.message-row--incoming:has(+ .message-row--incoming) .message-bubble {
  border-bottom-left-radius: 6px;
}

.message-row--outgoing + .message-row--outgoing .message-bubble {
  border-top-right-radius: 6px;
}

.message-row--outgoing:has(+ .message-row--outgoing) .message-bubble {
  border-bottom-right-radius: 6px;
}

.message-bubble p {
  overflow-wrap: anywhere;
  font-size: var(--text-base);
  line-height: var(--leading-base);
  white-space: pre-wrap;
}

.message-bubble p.is-empty {
  color: var(--muted);
}

/* Copied text is what is seen. */
.message-bubble .sr-only {
  -webkit-user-select: none;
  user-select: none;
}

.message-bubble .num {
  display: block;
  margin-top: 2px;
  color: var(--muted);
  font-size: var(--text-2xs);
  text-align: right;
}

.message-row--outgoing .message-bubble .num {
  color: color-mix(in srgb, var(--on-accent) 90%, transparent);
}

.new-message-empty {
  display: flex;
  min-height: 100%;
  flex-direction: column;
  align-items: center;
  justify-content: center;
  gap: 10px;
  color: var(--faint);
  font-size: var(--text-sm);
}

/* What was not sent is said outside the bubble, which looks like any other. */
.message-unsent {
  display: flex;
  max-width: 100%;
  flex-wrap: wrap;
  align-items: center;
  justify-content: flex-end;
  gap: 0 var(--space-1);
  padding-inline: var(--space-1);
  color: var(--danger);
  font-size: var(--text-xs);
  line-height: var(--leading-xs);
}

.message-unsent.is-unconfirmed,
.message-unsent.is-possiblySent {
  color: var(--warning-strong);
}

.message-unsent__state {
  display: inline-flex;
  min-height: 28px;
  align-items: center;
  gap: var(--space-1);
}

.message-unsent button {
  min-height: 28px;
  padding: 0 2px;
  color: inherit;
  font-weight: var(--weight-strong);
  background: transparent;
  border-radius: var(--radius-xs);
}

.message-unsent button:hover {
  text-decoration: underline;
}

.message-unsent__reason {
  max-width: min(75%, 560px);
  padding-inline: var(--space-1);
  margin-bottom: var(--space-2);
  color: var(--muted);
  font-size: var(--text-xs);
  text-align: right;
}

.message-row.is-found .message-bubble {
  box-shadow: 0 0 0 2px var(--surface-canvas), 0 0 0 4px var(--accent);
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
  .message-bubble {
    transition: none;
  }

  .message-row.is-arriving {
    animation: none;
  }
}

@media (max-width: 560px) {
  .messages-scroll {
    padding: 14px 12px;
  }

  .message-bubble,
  .message-unsent__reason {
    max-width: 86%;
  }
}

@media (max-width: 640px) {
  .message-unsent button {
    min-width: var(--touch-target);
    min-height: var(--touch-target);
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

.conversation-recipient > small,
.conversation-recipient > .number-country {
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
