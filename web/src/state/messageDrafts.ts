import { reactive, shallowRef, watch } from 'vue'
import type { SendMessageInput } from '../api/types'
import type { MessageComposeContext } from '../router/messageRoute'
import { isAuthenticated } from './session'

export type DraftRequest = {
  input: Readonly<SendMessageInput & { request_id: string }>
  mayHaveBeenSubmitted: boolean
}

export type Draft = {
  id: number
  threadKey: string
  composeKey: string | null
  text: string
  recipient: string
  recipientContactID: string
  lineID: string
  // How a new message came to its recipient and line.
  recipientName: string
  recipientSourceLineID: string
  contextLineKey: string
  lineChosen: boolean
  revision: number
  // How many composers show it. A page can open before the one it replaces is gone.
  shown: number
  error: string
  // One idempotency key per outgoing message: a retry of the same message
  // reuses it so the server replays an accepted send instead of sending twice.
  request: DraftRequest | null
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
 * Drafts and the send in flight belong to the session, not to the page showing
 * them: leaving that page must neither lose the text nor hide a failed send.
 */
export const drafts = new Map<number, Draft>()
export const threadDrafts = new Map<string, Draft>()
export const composeDrafts = new Map<string, Draft>()
// Only one send runs at a time, even when another draft is opened.
export const pendingSend = shallowRef<MessageSend | null>(null)
let nextID = 0

export function createDraft(
  threadKey: string,
  composeKey: string | null,
  context: MessageComposeContext = { recipient: '', name: '', lineKey: '' }
): Draft {
  const draft = reactive<Draft>({
    id: ++nextID, threadKey, composeKey, text: '',
    recipient: context.recipient, recipientContactID: '', lineID: '',
    recipientName: context.name, recipientSourceLineID: '',
    contextLineKey: context.lineKey, lineChosen: false,
    revision: 0, shown: 0, error: '', request: null
  })
  drafts.set(draft.id, draft)
  if (composeKey === null) threadDrafts.set(threadKey, draft)
  else composeDrafts.set(composeKey, draft)
  return draft
}

export function forgetDraft(draft: Draft): void {
  drafts.delete(draft.id)
  if (draft.composeKey === null) threadDrafts.delete(draft.threadKey)
  else composeDrafts.delete(draft.composeKey)
}

export function resetMessageDrafts(): void {
  drafts.clear()
  threadDrafts.clear()
  composeDrafts.clear()
  pendingSend.value = null
}

// The session does not reset this store itself: that would load it at startup.
watch(isAuthenticated, authenticated => {
  if (!authenticated) resetMessageDrafts()
}, { flush: 'sync' })
