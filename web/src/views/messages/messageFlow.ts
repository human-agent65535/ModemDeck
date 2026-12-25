import type { LineSummary, MessageThread } from '../../api/types'
import {
  messageThreadRoute,
  type MessageRouteLocation
} from '../../router/messageRoute'

export function messageThreadUsesLine(
  thread: MessageThread,
  line: LineSummary
): boolean {
  const stableLineID = line.id.trim()
  return Boolean(stableLineID && thread.line_id.trim() === stableLineID)
}

export function messageReturnRoute(threadKey: string): MessageRouteLocation {
  return messageThreadRoute(threadKey)
}
