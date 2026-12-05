import { computed, reactive, shallowRef } from 'vue'
import { communicationContracts } from '../api/contract'
import { ApiError, type SendMessageInput } from '../api/types'
import { randomRequestID } from '../utils/id'

type DraftRequest = {
  input: Readonly<SendMessageInput & { request_id: string }>
  mayHaveBeenSubmitted: boolean
}

type Draft = {
  id: number
  threadKey: string
  composeKey: string | null
  text: string
  recipient: string
  recipientContactID: string
  lineID: string
  revision: number
  error: string
  // One idempotency key per outgoing message: a retry of the same message
  // reuses it so the server replays an accepted send instead of sending twice.
  request: DraftRequest | null
}

type MessageSendFailure = 'failed' | 'submitted' | 'uncertain' | 'conflict' | 'rejected'

export function messageSendFailure(error: unknown): MessageSendFailure {
  if (!(error instanceof ApiError) || error.status < 400 || error.status >= 500) return 'uncertain'
  const replay = communicationContracts.sendMessage.replayConflict
  if (error.status === replay.status) {
    if (error.code === replay.failed) return 'failed'
    if (error.code === replay.pending || error.code === replay.indeterminate) return 'submitted'
    return 'conflict'
  }
  return error.status === 408 ? 'uncertain' : 'rejected'
}

function newDraftRequest(input: SendMessageInput): DraftRequest {
  return { input: Object.freeze({ ...input, request_id: randomRequestID() }), mayHaveBeenSubmitted: false }
}

export type MessageComposerPresentation = Readonly<{
  draftID: number
  revision: number
  visit: number
}>

export type MessageSend = MessageComposerPresentation & Readonly<{
  input: Readonly<SendMessageInput>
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
      text: '', recipientContactID: '', lineID: '', revision: 0, error: '', request: null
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

  type DraftField = 'text' | 'recipient' | 'recipientContactID' | 'lineID'
  function edit(field: DraftField, value: string): void {
    const draft = active.value
    if (!draft || draft[field] === value) return
    draft[field] = value
    draft.request = null
    draft.revision += 1
    draft.error = ''
  }

  function field(name: DraftField) {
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
    draft.request ??= newDraftRequest({ ...target, content })
    const send = Object.freeze({ ...snapshot, input: draft.request.input })
    draft.error = ''
    pending.value = send
    return send
  }

  function retrySend(send: MessageSend): MessageSend | null {
    const draft = drafts.get(send.draftID)
    if (!draft || pending.value !== send) return null
    const request = newDraftRequest(send.input)
    if (draft.revision === send.revision) draft.request = request
    const retry = Object.freeze({ ...send, input: request.input })
    pending.value = retry
    return retry
  }

  /** Clear the accepted version once; return whether its UI effects still belong here. */
  function succeed(send: MessageSend): boolean {
    if (pending.value !== send) return false
    const present = isCurrent(send)
    const draft = drafts.get(send.draftID)
    pending.value = null
    if (!draft) return present
    if (draft.request?.input === send.input) draft.request = null
    if (draft.revision === send.revision) {
      draft.text = ''
      draft.error = ''
    }
    return present
  }

  function fail(send: MessageSend, message: string, failure: MessageSendFailure): void {
    if (pending.value !== send) return
    pending.value = null
    const draft = drafts.get(send.draftID)
    if (!draft) return
    const request = draft.request
    if (request && request.input === send.input) {
      if (failure === 'submitted' || failure === 'uncertain') request.mayHaveBeenSubmitted = true
      // A rejection of this attempt can occur before the server reads the earlier outcome.
      if (failure === 'failed' || (failure === 'rejected' && !request.mayHaveBeenSubmitted)) {
        draft.request = null
      }
    }
    if (draft.revision === send.revision) draft.error = message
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
    recipientContactID: field('recipientContactID'),
    lineID: field('lineID'),
    retainedInput: computed(() => active.value?.request?.input),
    threadKey: computed(() => active.value?.threadKey || ''),
    composingNew: computed(() => Boolean(active.value && active.value.composeKey !== null)),
    sending: computed(() => pending.value !== null),
    error: computed(() => active.value?.error || ''),
    openThread, openCompose, close, forgetThread,
    presentation, isCurrent, beginSend, retrySend, succeed, fail, dispose
  }
}
