import type { CallDirection, Message } from '../../api/types'
import type { OutgoingMessage, OutgoingState } from '../../state/outgoingMessages'
import { messageIDAtLeast } from '../../state/workspace'

export type ConversationEntry = {
  key: string
  direction: CallDirection
  content: string
  timestamp: string
  state: OutgoingState | 'delivered' | ''
  /** The same text was sent again later, so nothing is left to do about this one. */
  repeated: boolean
  message?: Message
  outgoing?: OutgoingMessage
}

const listedStates = { submitted: 'sent', delivered: 'delivered', failed: 'failed', '': '' } as const

/** A conversation as it reads: what the server lists, and what this browser is still sending. */
export function conversationEntries(
  messages: readonly Message[],
  outgoing: readonly OutgoingMessage[]
): ConversationEntry[] {
  const entries: Omit<ConversationEntry, 'repeated'>[] = messages.map(message => ({
    key: message.request_id || message.id,
    direction: message.direction,
    content: message.content,
    timestamp: message.timestamp,
    state: listedStates[message.delivery_status],
    message
  }))
  for (const message of outgoing) {
    entries.splice(placeOf(message, entries), 0, {
      key: message.input.request_id,
      direction: 'outgoing',
      content: message.input.content,
      timestamp: message.triedAt,
      state: message.state,
      outgoing: message
    })
  }
  const texts = new Set<string>()
  return entries.reverse().map(entry => {
    const repeated = texts.has(entry.content)
    if (entry.direction === 'outgoing') texts.add(entry.content)
    return { ...entry, repeated }
  }).reverse()
}

// A message on its way stands last. One that stopped stays where it was tried: newer ones follow it.
function placeOf(
  message: OutgoingMessage,
  entries: readonly Pick<ConversationEntry, 'message'>[]
): number {
  let place = entries.length
  if (message.state === 'sending') return place
  for (; place > 0; place -= 1) {
    const listed = entries[place - 1]?.message
    if (!listed || messageIDAtLeast(message.after, listed.id)) break
  }
  return place
}
