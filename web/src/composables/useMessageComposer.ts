import { computed, reactive, shallowRef } from 'vue'
import { ApiError, type SendMessageInput } from '../api/types'
import { randomRequestID } from '../utils/id'

type Draft = {
  id: number
  threadKey: string
  composeKey: string | null
  text: string
  recipient: string
  lineID: string
  revision: number
  error: string
  // One idempotency key per outgoing message: a retry of the same message
  // reuses it so the server replays an accepted send instead of sending twice.
  requestID: string
  requestPayload: string
}

/**
 * Whether a failed send may still have been accepted. Only a client error that
 * rejects the request itself (validation, permission, missing resource) is a
 * final answer. No response, a timeout, a 409 for a reused request ID, and every
 * 5xx (the server answers an Agent transport failure whose SMS may already have
 * gone out with 503) leave the outcome unknown.
 */
export function sendOutcomeUnknown(error: unknown): boolean {
  if (!(error instanceof ApiError) || error.status < 400 || error.status >= 500) return true
  return error.status === 408 || error.status === 409
}

/**
 * The server refused a retry whose request ID it already holds: the earlier send
 * is still in progress, its outcome is unknown, or it already failed. Retrying
 * the unchanged draft repeats the refusal; changing the text makes a new message.
 * A 409 for a first send (fresh request ID) is a line or SIM conflict instead,
 * and that message was not sent.
 */
export function sendRequestAlreadyUsed(send: MessageSend, error: unknown): boolean {
  return send.requestIDReused && error instanceof ApiError && error.status === 409
}

export type MessageComposerPresentation = Readonly<{
  draftID: number
  revision: number
  visit: number
}>

export type MessageSend = MessageComposerPresentation & Readonly<{
  input: Readonly<SendMessageInput>
  // The request ID was already sent at least once: this is a retry of the same message.
  requestIDReused: boolean
}>

/**
 * One owner for each draft throughout this page's lifetime. Navigation changes
 * the active reference; only editing changes a draft's revision. A send owns a
 * snapshot, so settling it never depends on where its draft is displayed.
 */
export function useMessageComposer() {
  const drafts = new Map<number, Draft>()
  const threads = new Map<string, Draft>()
  const active = shallowRef<Draft | null>(null)
  // Preserve the page's single-send policy, even when another draft is opened.
  const pending = shallowRef<MessageSend | null>(null)
  let nextID = 0
  let visit = 0
  let disposed = false

  function create(threadKey: string, composeKey: string | null, recipient = ''): Draft {
    const draft = reactive<Draft>({
      id: ++nextID, threadKey, composeKey, recipient,
      text: '', lineID: '', revision: 0, error: '', requestID: '', requestPayload: ''
    })
    drafts.set(draft.id, draft)
    return draft
  }

  function activate(draft: Draft | null): void {
    if (active.value === draft) return
    const previous = active.value
    if (previous && previous.composeKey !== null) drafts.delete(previous.id)
    visit += 1
    active.value = draft
  }

  function openThread(key: string): void {
    if (disposed) return
    if (!key) { activate(null); return }
    let draft = threads.get(key)
    if (!draft) {
      draft = create(key, null)
      threads.set(key, draft)
    }
    activate(draft)
  }

  function openCompose(key: string, recipient = '', restart = false): boolean {
    if (disposed || (!restart && active.value?.composeKey === key)) return false
    activate(create('', key, recipient))
    return true
  }

  function close(): void { activate(null) }

  function forgetThread(key: string): void {
    const draft = threads.get(key)
    if (!draft) return
    if (active.value === draft) close()
    drafts.delete(draft.id)
    threads.delete(key)
  }

  function edit(field: 'text' | 'recipient' | 'lineID', value: string): void {
    const draft = active.value
    if (!draft || draft[field] === value) return
    draft[field] = value
    draft.revision += 1
    draft.error = ''
  }

  function field(name: 'text' | 'recipient' | 'lineID') {
    return computed({
      get: () => active.value?.[name] || '',
      set: (value: string) => edit(name, value)
    })
  }

  function presentation(): MessageComposerPresentation | null {
    const draft = active.value
    return draft ? { draftID: draft.id, revision: draft.revision, visit } : null
  }

  function isCurrent(snapshot: MessageComposerPresentation | null): boolean {
    return Boolean(snapshot && !disposed && active.value?.id === snapshot.draftID &&
      active.value.revision === snapshot.revision && visit === snapshot.visit)
  }

  function beginSend(target: Omit<SendMessageInput, 'content'>): MessageSend | null {
    const draft = active.value
    const snapshot = presentation()
    const content = draft?.text.trim()
    if (disposed || pending.value || !draft || !snapshot || !content) return null
    // The server identifies a send by its line, recipient and text.
    const payload = JSON.stringify([target.line_id.trim(), target.to.trim(), content])
    // A request ID is only ever assigned here, right before it is sent, so a
    // kept one has already been sent at least once.
    const requestIDReused = Boolean(draft.requestID) && draft.requestPayload === payload
    if (!requestIDReused) {
      draft.requestID = randomRequestID()
      draft.requestPayload = payload
    }
    const send = Object.freeze({
      ...snapshot,
      input: Object.freeze({ ...target, content, request_id: draft.requestID }),
      requestIDReused
    })
    draft.error = ''
    pending.value = send
    return send
  }

  /** Clear the accepted version once; return whether its UI effects still belong here. */
  function succeed(send: MessageSend): boolean {
    if (pending.value !== send) return false
    const present = isCurrent(send)
    const draft = drafts.get(send.draftID)
    pending.value = null
    if (draft) releaseRequestID(draft, send)
    if (draft?.revision === send.revision) {
      draft.text = ''
      draft.error = ''
    }
    return present
  }

  /** `outcomeUnknown` keeps the request ID so retrying the same message cannot send it twice. */
  function fail(send: MessageSend, message: string, outcomeUnknown: boolean): void {
    if (pending.value !== send) return
    pending.value = null
    const draft = drafts.get(send.draftID)
    if (draft && !outcomeUnknown) releaseRequestID(draft, send)
    if (draft?.revision === send.revision) draft.error = message
  }

  function releaseRequestID(draft: Draft, send: MessageSend): void {
    if (draft.requestID !== send.input.request_id) return
    draft.requestID = ''
    draft.requestPayload = ''
  }

  function dispose(): void {
    close()
    disposed = true
    pending.value = null
    drafts.clear()
    threads.clear()
  }

  return {
    text: field('text'),
    recipient: field('recipient'),
    lineID: field('lineID'),
    threadKey: computed(() => active.value?.threadKey || ''),
    composingNew: computed(() => Boolean(active.value && active.value.composeKey !== null)),
    sending: computed(() => pending.value !== null),
    error: computed(() => active.value?.error || ''),
    openThread, openCompose, close, forgetThread,
    presentation, isCurrent, beginSend, succeed, fail, dispose
  }
}
