import { reactive, shallowRef, watch } from 'vue'
import type { SendMessageInput } from '../api/types'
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
  revision: number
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
// Only one send runs at a time, even when another draft is opened.
export const pendingSend = shallowRef<MessageSend | null>(null)
let nextID = 0

export function createDraft(threadKey: string, composeKey: string | null, recipient = ''): Draft {
  const draft = reactive<Draft>({
    id: ++nextID, threadKey, composeKey, recipient,
    text: '', recipientContactID: '', lineID: '', revision: 0, error: '', request: null
  })
  drafts.set(draft.id, draft)
  return draft
}

export function resetMessageDrafts(): void {
  drafts.clear()
  threadDrafts.clear()
  pendingSend.value = null
}

// The session does not reset this store itself: that would load it at startup.
watch(isAuthenticated, authenticated => {
  if (!authenticated) resetMessageDrafts()
}, { flush: 'sync' })
