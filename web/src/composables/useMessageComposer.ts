import { computed, shallowRef } from 'vue'
import { communicationContracts } from '../api/contract'
import { ApiError, type SendMessageInput } from '../api/types'
import type { MessageComposeContext } from '../router/messageRoute'
import {
  composeDrafts,
  createDraft,
  drafts,
  forgetDraft,
  pendingSend as pending,
  threadDrafts,
  type Draft,
  type DraftRequest,
  type MessageComposerPresentation,
  type MessageSend
} from '../state/messageDrafts'
import { randomRequestID } from '../utils/id'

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

/**
 * Shows one draft at a time. Navigation changes the active reference; only
 * editing changes a draft's revision. A send owns a snapshot, so settling it
 * never depends on where its draft is displayed.
 */
export function useMessageComposer() {
  const active = shallowRef<Draft | null>(null)
  let visit = 0
  let disposed = false

  function activate(draft: Draft | null): void {
    if (active.value === draft) return
    if (active.value) active.value.shown -= 1
    if (draft) draft.shown += 1
    visit += 1
    active.value = draft
  }

  function openThread(key: string): void {
    if (disposed) return
    activate(key ? threadDrafts.get(key) ?? createDraft(key, null) : null)
  }

  /** Continue the unfinished new message with this context, or start one and return true. */
  function openCompose(context: MessageComposeContext): boolean {
    if (disposed) return false
    const key = JSON.stringify([context.recipient, context.lineKey])
    const draft = composeDrafts.get(key)
    if (draft) {
      // It must not surprise with another recipient than the one asked for.
      const asked = !context.recipient || draft.recipient === context.recipient
      const unfinished = active.value === draft || (draft.text.trim() && asked)
      // One that is being sent is finished, and the next one starts empty.
      if (unfinished && pending.value?.draftID !== draft.id) {
        activate(draft)
        return false
      }
      forgetDraft(draft)
    }
    activate(createDraft('', key, context))
    return true
  }

  /** Leave the conversation, which keeps its reply, or give up the new message. */
  function close(): void {
    if (active.value && active.value.composeKey !== null) forgetDraft(active.value)
    activate(null)
  }

  function forgetThread(key: string): void {
    const draft = threadDrafts.get(key)
    if (!draft) return
    if (active.value === draft) activate(null)
    forgetDraft(draft)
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

  type ComposeDetail = 'recipientName' | 'recipientSourceLineID' | 'contextLineKey' | 'lineChosen'
  function detail<Name extends ComposeDetail>(name: Name, none: Draft[Name]) {
    return computed<Draft[Name]>({
      get: () => active.value ? active.value[name] : none,
      set: value => { if (active.value) active.value[name] = value }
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

  /** Keep the error with its draft; return false if the person has to be told elsewhere. */
  function fail(send: MessageSend, message: string, failure: MessageSendFailure): boolean {
    if (pending.value !== send) return true
    pending.value = null
    const draft = drafts.get(send.draftID)
    if (!draft) return false
    const request = draft.request
    if (request && request.input === send.input) {
      if (failure === 'submitted' || failure === 'uncertain') request.mayHaveBeenSubmitted = true
      // A rejection of this attempt can occur before the server reads the earlier outcome.
      if (failure === 'failed' || (failure === 'rejected' && !request.mayHaveBeenSubmitted)) {
        draft.request = null
      }
    }
    if (draft.revision !== send.revision) return false
    draft.error = message
    return draft.shown > 0
  }

  function dispose(): void {
    activate(null)
    disposed = true
  }

  return {
    text: field('text'),
    recipient: field('recipient'),
    recipientContactID: field('recipientContactID'),
    lineID: field('lineID'),
    recipientName: detail('recipientName', ''),
    recipientSourceLineID: detail('recipientSourceLineID', ''),
    contextLineKey: detail('contextLineKey', ''),
    lineChosen: detail('lineChosen', false),
    retainedInput: computed(() => active.value?.request?.input),
    threadKey: computed(() => active.value?.threadKey || ''),
    composingNew: computed(() => Boolean(active.value && active.value.composeKey !== null)),
    sending: computed(() => pending.value !== null),
    error: computed(() => active.value?.error || ''),
    openThread, openCompose, close, forgetThread,
    presentation, isCurrent, beginSend, retrySend, succeed, fail, dispose
  }
}
