import { computed, shallowRef } from 'vue'
import type { MessageComposeContext } from '../router/messageRoute'
import {
  composeDrafts,
  createDraft,
  forgetDraft,
  threadDrafts,
  type Draft
} from '../state/messageDrafts'
import { conversationOf, outgoingIn, takeBackOutgoing } from '../state/outgoingMessages'

/** Where a new message went from its page, if one did. Nothing is kept of a session that has ended. */
function conversationOfNew(draft: Draft | null): string {
  if (!draft?.sentTo || draft.composeKey === null || composeDrafts.get(draft.composeKey) !== draft) return ''
  return conversationOf(draft.sentTo.lineID, draft.sentTo.number)
}

function together(...texts: string[]): string {
  return texts.filter(text => text.trim()).join('\n')
}

/** Shows one draft at a time. Navigation changes the active reference. */
export function useMessageComposer() {
  const active = shallowRef<Draft | null>(null)
  let visit = 0
  let disposed = false

  function activate(draft: Draft | null): void {
    const left = active.value
    if (left === draft) return
    visit += 1
    active.value = draft
    const conversation = conversationOfNew(left)
    if (!left || !conversation) return
    // What was sent from the page of a new message is in its conversation, and what was written after it as well.
    forgetDraft(left)
    const reply = threadDrafts.get(conversation) ?? createDraft(conversation, null)
    reply.text = together(reply.text, left.text)
  }

  function openThread(key: string): void {
    if (disposed) return
    if (key && conversationOfNew(active.value) === key) enterThread(key)
    else activate(key ? threadDrafts.get(key) ?? createDraft(key, null) : null)
  }

  /** Continue the unfinished new message with this context, or start one and return true. */
  function openCompose(context: MessageComposeContext): boolean {
    if (disposed) return false
    const key = JSON.stringify([context.recipient, context.lineKey])
    const draft = composeDrafts.get(key)
    // One that was sent is in its conversation: the next starts empty.
    if (draft && !draft.sentTo && (
      active.value === draft ||
      // It must not surprise with another recipient than the one asked for.
      (draft.text.trim() && (!context.recipient || draft.recipient === context.recipient))
    )) {
      activate(draft)
      return false
    }
    activate(null)
    activate(createDraft('', key, context))
    return true
  }

  /** The page of the new message is that of its conversation now, and keeps what is being written. */
  function enterThread(key: string): void {
    const draft = active.value
    if (!draft || draft.composeKey === null) return
    forgetDraft(draft)
    draft.text = together(threadDrafts.get(key)?.text ?? '', draft.text)
    draft.threadKey = key
    draft.composeKey = null
    threadDrafts.set(key, draft)
    visit += 1
  }

  /** Leave the conversation, which keeps its reply, or give up a new message that was only begun. */
  function close(): void {
    const draft = active.value
    if (draft && draft.composeKey !== null && !draft.sentTo) forgetDraft(draft)
    activate(null)
  }

  // For somebody else, the text of what was certainly not sent goes back into the field.
  function takeBackUnsent(draft: Draft): void {
    const unsent = outgoingIn(conversationOfNew(draft)).filter(message => message.state === 'failed')
    draft.sentTo = null
    draft.text = together(...unsent.map(takeBackOutgoing), draft.text)
  }

  type DraftField = 'recipient' | 'recipientContactID' | 'lineID'
  function field(name: DraftField) {
    return computed({
      get: () => active.value?.[name] || '',
      set: (value: string) => {
        const draft = active.value
        if (!draft || draft[name] === value) return
        draft[name] = value
        // For another person or line, the page leaves the conversation it wrote to.
        if (draft.sentTo) takeBackUnsent(draft)
      }
    })
  }

  type DraftDetail = 'text' | 'recipientName' | 'recipientSourceLineID' | 'contextLineKey' | 'lineChosen' | 'sentTo'
  function detail<Name extends DraftDetail>(name: Name, none: Draft[Name]) {
    return computed<Draft[Name]>({
      get: () => active.value ? active.value[name] : none,
      set: value => { if (active.value) active.value[name] = value }
    })
  }

  return {
    text: detail('text', ''),
    recipient: field('recipient'),
    recipientContactID: field('recipientContactID'),
    lineID: field('lineID'),
    recipientName: detail('recipientName', ''),
    recipientSourceLineID: detail('recipientSourceLineID', ''),
    contextLineKey: detail('contextLineKey', ''),
    lineChosen: detail('lineChosen', false),
    sentTo: detail('sentTo', null),
    draftID: computed(() => active.value?.id),
    threadKey: computed(() => active.value?.threadKey || ''),
    composingNew: computed(() => Boolean(active.value && active.value.composeKey !== null)),
    /** Identifies what is shown now, for work that must not touch what is shown later. */
    presentation: () => visit,
    isCurrent: (presentation: number) => !disposed && presentation === visit,
    dispose(): void {
      activate(null)
      disposed = true
    },
    openThread, openCompose, enterThread, close
  }
}
