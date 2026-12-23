import { reactive, watch } from 'vue'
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
  sending: MessageSend | null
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
 * Drafts and the messages on their way belong to the session, not to the page
 * showing them: leaving it must neither lose the text nor hide a failed send.
 */
export const threadDrafts = new Map<string, Draft>()
export const composeDrafts = new Map<string, Draft>()
export const sends = new Map<MessageSend, Draft>()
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
    revision: 0, shown: 0, error: '', request: null, sending: null
  })
  if (composeKey === null) threadDrafts.set(threadKey, draft)
  else composeDrafts.set(composeKey, draft)
  return draft
}

export function forgetDraft(draft: Draft): void {
  if (draft.composeKey === null) threadDrafts.delete(draft.threadKey)
  else composeDrafts.delete(draft.composeKey)
}

export function resetMessageDrafts(): void {
  threadDrafts.clear()
  composeDrafts.clear()
  sends.clear()
}

// The session does not reset this store itself: that would load it at startup.
watch(isAuthenticated, authenticated => {
  if (!authenticated) resetMessageDrafts()
}, { flush: 'sync' })
