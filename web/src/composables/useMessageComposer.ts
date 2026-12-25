import { computed, shallowRef } from 'vue'
import type { MessageComposeContext } from '../router/messageRoute'
import {
  composeDrafts,
  createDraft,
  forgetDraft,
  threadDrafts,
  type Draft
} from '../state/messageDrafts'
import {
  conversationOf,
  outgoingIn,
  takeBackOutgoing,
  type OutgoingMessage
} from '../state/outgoingMessages'

function sentFrom(draft: Draft): OutgoingMessage[] {
  return draft.sentTo ? outgoingIn(conversationOf(draft.sentTo.lineID, draft.sentTo.number)) : []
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
    if (active.value === draft) return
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
      const sent = sentFrom(draft)
      const unfinished = Boolean(draft.text.trim()) ||
        sent.some(message => message.state !== 'sending' && message.state !== 'sent')
      const keep = active.value === draft
        // One whose messages are all on their way is finished: the next starts empty.
        ? unfinished || !sent.length
        // It must not surprise with another recipient than the one asked for.
        : unfinished && (!context.recipient || draft.recipient === context.recipient)
      if (keep) {
        activate(draft)
        return false
      }
      forgetDraft(draft)
    }
    activate(createDraft('', key, context))
    return true
  }

  /** The new message arrived: its page is the conversation now and keeps what is being written. */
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

  /** Leave the conversation, which keeps its reply, or give up the new message. */
  function close(): void {
    const draft = active.value
    if (draft && draft.composeKey !== null) {
      takeBackUnsent(draft)
      forgetDraft(draft)
    }
    activate(null)
  }

  // The text of what was certainly not sent goes back into the field.
  function takeBackUnsent(draft: Draft): void {
    const unsent = sentFrom(draft).filter(message => message.state === 'failed')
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
