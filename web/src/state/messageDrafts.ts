import { reactive, ref, shallowReactive, watch } from 'vue'
import type { MessageComposeContext } from '../router/messageRoute'
import { isAuthenticated } from './session'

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
  // Where a new message went. Its page keeps to this line and number until another is chosen.
  sentTo: { lineID: string; number: string } | null
}

/**
 * Drafts belong to the session, not to the page showing them: leaving it must not lose the text.
 */
export const threadDrafts = shallowReactive(new Map<string, Draft>())
export const composeDrafts = new Map<string, Draft>()
/** The conversation opened last, if that was with the keyboard: its field takes the focus once it is there. */
export const openedByKey = ref('')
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
    contextLineKey: context.lineKey, lineChosen: false, sentTo: null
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
}

// The session does not reset this store itself: that would load it at startup.
watch(isAuthenticated, authenticated => {
  if (!authenticated) resetMessageDrafts()
}, { flush: 'sync' })
