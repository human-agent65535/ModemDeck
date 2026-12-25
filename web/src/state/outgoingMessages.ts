import { computed, ref, watch } from 'vue'
import { communicationContracts } from '../api/contract'
import { ApiError, type Message, type MessageThread, type SendMessageInput } from '../api/types'
import { translate } from '../i18n'
import { contactNumberIdentity } from '../utils/communicationAddress'
import { userErrorMessage } from '../utils/errorMessage'
import { randomRequestID } from '../utils/id'
import { normalizedPhoneIdentity } from '../utils/lineIdentity'
import { showError, withdrawFeedback } from './feedback'
import { threadDrafts } from './messageDrafts'
import { sessionState } from './session'
import { recall, remember } from './tabMemory'
import {
  communicationPeerName,
  CONTACT_NAME_FIRST,
  deleteMessageThreads,
  lineForKey,
  messageIDAtLeast,
  newestKnownMessageID,
  sendMessage,
  showSentMessage,
  threadsResource
} from './workspace'

/**
 * `failed` was certainly not sent. `unconfirmed` may have been: trying again repeats its request,
 * which the server never sends twice. `possiblySent` is one that the server cannot find out about
 * either, so only the person can decide to send another.
 */
export type OutgoingState = 'sending' | 'sent' | 'failed' | 'unconfirmed' | 'possiblySent'

/**
 * A message from this browser, until its conversation lists it. It belongs to the session and not to
 * the page showing it: neither leaving the page nor loading it again loses it or hides that it was not sent.
 */
export type OutgoingMessage = {
  conversation: string
  // One idempotency key per message: repeating the request makes the server answer with the
  // message it accepted instead of sending it twice.
  input: Readonly<SendMessageInput & { request_id: string }>
  // An earlier attempt with this key may have reached the modem.
  mayHaveBeenSent: boolean
  state: OutgoingState
  /** Why it was not sent, if there is more to say than that. */
  reason: string
  triedAt: string
  /** The newest message known when it was last tried. It stands right after that one. */
  after: string
  /** What the server made of it, until the list has its conversation. */
  sent?: Message
}

type ConversationView = {
  /** The conversation on the screen. */
  conversation: () => string
  /** One of its messages has arrived. */
  sent: (thread: MessageThread) => void
}

// In the order in which they were last tried.
const messages = ref<OutgoingMessage[]>([])
const views = new Set<ConversationView>()
// The conversations that are sending, one message at a time each.
const sending = new Set<string>()

/** A line and somebody's number on it, however the number is written: the server has one conversation for both. */
export function conversationOf(lineID: string, number: string): string {
  const peer =
    contactNumberIdentity(number, lineForKey(lineID)?.home_country_iso ?? '') ||
    normalizedPhoneIdentity(number)
  return peer && `${lineID}|${peer}`
}

export function outgoingIn(conversation: string): OutgoingMessage[] {
  return messages.value.filter(message => message.conversation === conversation)
}

/** The message at the end of a listed conversation, unless the server knows a newer one. */
export function lastOutgoing(thread: MessageThread): OutgoingMessage | undefined {
  if (!messages.value.length) return undefined
  const last = outgoingIn(conversationOf(thread.line_id, thread.peer)).at(-1)
  return last && messageIDAtLeast(last.after, thread.last_message_id) ? last : undefined
}

/**
 * The conversations of these messages that the list of the server does not have, as with a new number until
 * something has gone out to it. The latest first.
 */
export const unlistedThreads = computed<MessageThread[]>(() => {
  if (!messages.value.length || threadsResource.status === 'idle') return []
  const found = new Set(threadsResource.data.map(thread => conversationOf(thread.line_id, thread.peer)))
  const threads: MessageThread[] = []
  for (const { conversation, input, triedAt } of [...messages.value].reverse()) {
    if (found.has(conversation)) continue
    found.add(conversation)
    threads.push({
      key: conversation, line_id: input.line_id, peer: conversation.slice(input.line_id.length + 1),
      last_message_id: '0', last_timestamp: triedAt, last_content: input.content,
      unread_count: 0, marked_unread: false, favorite: false
    })
  }
  return threads
})

export function isUnlisted(thread: MessageThread): boolean {
  return unlistedThreads.value.some(({ key }) => key === thread.key)
}

/** Tells the outgoing messages which conversation somebody is looking at, until the returned call. */
export function showOutgoing(view: ConversationView): () => void {
  views.add(view)
  return () => views.delete(view)
}

export function sendOutgoing(input: SendMessageInput): void {
  start({
    conversation: conversationOf(input.line_id, input.to),
    input: { ...input, request_id: randomRequestID() },
    mayHaveBeenSent: false
  })
}

/** Try again or, if the server cannot tell what became of the message, send another one. */
export function resendOutgoing(message: OutgoingMessage): void {
  if (!messages.value.includes(message)) return
  forget(item => item === message)
  if (message.state === 'possiblySent') renewRequest(message)
  start(message)
}

/** Drops a message and returns its text, which may be written again. */
export function takeBackOutgoing(message: OutgoingMessage): string {
  forget(item => item === message)
  return message.input.content
}

/** What the server lists has been sent, whatever became of the answer to its request. */
export function forgetListedOutgoing(listed: readonly Message[]): void {
  const requests = new Set(listed.map(message => message.request_id))
  forget(message => requests.has(message.input.request_id))
}

/** Deletes conversations with their unfinished replies and what could not be sent in them. */
export async function deleteConversations(threads: MessageThread[]): Promise<void> {
  await deleteMessageThreads(threads.filter(thread => !isUnlisted(thread)))
  for (const thread of threads) threadDrafts.delete(thread.key)
  const deleted = new Set(threads.map(thread => conversationOf(thread.line_id, thread.peer)))
  forget(message => deleted.has(message.conversation) && message.state !== 'sending')
}

/** Drops messages, with the notices that they were not sent. */
function forget(finished: (message: OutgoingMessage) => boolean): void {
  const dropped = messages.value.filter(finished)
  if (!dropped.length) return
  messages.value = messages.value.filter(message => !dropped.includes(message))
  for (const message of dropped) withdrawFeedback(noticeOf(message))
}

function noticeOf({ input }: OutgoingMessage): string {
  return `message:${input.request_id}`
}

function renewRequest(message: OutgoingMessage): void {
  message.input = { ...message.input, request_id: randomRequestID() }
  message.mayHaveBeenSent = false
}

function start(message: Pick<OutgoingMessage, 'conversation' | 'input' | 'mayHaveBeenSent'>): void {
  messages.value.push({
    ...message,
    state: 'sending',
    reason: '',
    triedAt: new Date().toISOString(),
    after: newestKnownMessageID()
  })
  void sendInOrder(message.conversation)
}

async function sendInOrder(conversation: string): Promise<void> {
  if (sending.has(conversation)) return
  sending.add(conversation)
  const next = () => outgoingIn(conversation).find(message => message.state === 'sending')
  for (let message = next(); message; message = next()) await deliver(message)
  sending.delete(conversation)
}

async function deliver(message: OutgoingMessage): Promise<void> {
  message.after = newestKnownMessageID()
  for (let resent = false; ; resent = true) {
    try {
      const sent = await sendMessage(message.input)
      if (!messages.value.includes(message)) return
      message.state = 'sent'
      message.sent = sent
      handOver()
      return
    } catch (error) {
      if (!messages.value.includes(message)) return
      const failure = messageSendFailure(error)
      if (failure === 'failed' && !resent) {
        renewRequest(message)
        continue
      }
      stop(message, failure, error)
      return
    }
  }
}

/** What was sent belongs to its conversation, as soon as that is in the list. */
function handOver(): void {
  for (const message of [...messages.value]) {
    const thread = message.sent && showSentMessage(message.sent)
    if (!thread) continue
    forget(item => item === message)
    for (const view of views) if (view.conversation() === message.conversation) view.sent(thread)
  }
}
watch(() => threadsResource.data, handOver)

type MessageSendFailure = 'failed' | 'pending' | 'indeterminate' | 'uncertain' | 'conflict' | 'rejected'

/** `failed` is the server's word that an earlier attempt with the same request was never sent. */
export function messageSendFailure(error: unknown): MessageSendFailure {
  if (!(error instanceof ApiError)) return 'uncertain'
  const replay = communicationContracts.sendMessage.replayConflict
  if (error.status === replay.status) {
    if (error.code === replay.failed) return 'failed'
    if (error.code === replay.pending) return 'pending'
    if (error.code === replay.indeterminate) return 'indeterminate'
    return 'conflict'
  }
  if (error.outcome) return error.outcome === 'not_sent' ? 'rejected' : 'uncertain'
  const refused = error.status >= 400 && error.status < 500 && error.status !== 408
  return refused ? 'rejected' : 'uncertain'
}

function stop(message: OutgoingMessage, failure: MessageSendFailure, error: unknown): void {
  if (failure === 'indeterminate') {
    message.state = 'possiblySent'
  } else if (
    failure === 'uncertain' ||
    failure === 'pending' ||
    // Refusing this attempt says nothing about the one before it.
    (failure !== 'failed' && message.mayHaveBeenSent)
  ) {
    message.state = 'unconfirmed'
    message.mayHaveBeenSent = true
  } else {
    message.state = 'failed'
    message.reason = userErrorMessage(error, '')
    if (failure !== 'conflict') renewRequest(message)
  }

  if ([...views].some(view => view.conversation() === message.conversation)) return
  const { line_id, to, content } = message.input
  showError(translate('messages.sendFailedElsewhere', {
    name: communicationPeerName({ number: to, lineID: line_id }, CONTACT_NAME_FIRST),
    text: content,
    error: [translate(`messages.${message.state}`), message.reason].filter(Boolean).join(' · ')
  }), noticeOf(message))
}

export function resetOutgoingMessages(): void {
  messages.value = []
  sending.clear()
}

/** Takes up what was not known to be sent when the page was left. What was on its way may have arrived. */
export function restoreOutgoingMessages(): void {
  messages.value = (recall('unsentMessages') as OutgoingMessage[]).map(message =>
    message.state === 'sending' ? { ...message, state: 'unconfirmed', mayHaveBeenSent: true } : message
  )
}
watch(messages, () => {
  remember('unsentMessages', messages.value.filter(message => message.state !== 'sent'))
}, { deep: true })

// The session does not reset this store itself: that would load it at startup. What is still
// waiting must not go out in the name of the next person.
watch(() => sessionState.userID, userID => {
  resetOutgoingMessages()
  if (userID) restoreOutgoingMessages()
}, { flush: 'sync', immediate: true })
