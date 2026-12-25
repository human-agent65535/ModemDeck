import { computed } from 'vue'
import type { CallRecord, MessageThread, Resource } from '../api/types'
import { messageThreadReference } from '../router/messageRoute'
import { callRows, type CallRow } from '../utils/callRows'
import { useListArrivals } from './useListArrivals'

export type CommunicationActivity =
  | {
      key: string
      kind: 'call'
      timestamp: string
      calls: CallRow
    }
  | {
      key: string
      kind: 'message'
      timestamp: string
      thread: MessageThread
    }

type CommunicationActivitySources = {
  calls: Pick<Resource<CallRecord[]>, 'data' | 'status'>
  threads: Pick<Resource<MessageThread[]>, 'data' | 'status'>
  recentIncomingThreadKeys: Readonly<Record<string, boolean>>
  limit?: number
}

export function communicationActivities(
  calls: readonly CallRecord[],
  threads: readonly MessageThread[],
  limit = 30
): CommunicationActivity[] {
  type Entry =
    | { kind: 'call'; timestamp: string; calls: CallRow }
    | { kind: 'message'; timestamp: string; thread: MessageThread }
  const entries: Entry[] = [
    ...callRows(calls).map(row => ({
      kind: 'call' as const,
      timestamp: row[0].started_at,
      calls: row
    })),
    ...threads.map(thread => ({
      kind: 'message' as const,
      timestamp: thread.last_timestamp,
      thread
    }))
  ]

  // Message references are a bounded store, so only the activities that are
  // actually returned may create or refresh one.
  return entries
    .sort((left, right) => Date.parse(right.timestamp) - Date.parse(left.timestamp))
    .slice(0, Math.max(0, Math.floor(limit)))
    .map(entry =>
      entry.kind === 'call'
        ? { key: `call:${entry.calls[0].id}`, ...entry }
        : { key: `message:${messageThreadReference(entry.thread.key)}`, ...entry }
    )
}

export function useCommunicationActivity(sources: CommunicationActivitySources) {
  const activities = computed(() =>
    communicationActivities(sources.calls.data, sources.threads.data, sources.limit)
  )
  const ready = computed(
    () => sources.calls.status === 'ready' && sources.threads.status === 'ready'
  )
  const arrivals = useListArrivals(
    () => ({ items: activities.value, ready: ready.value }),
    activity => activity.key
  )

  return {
    activities,
    ready,
    isArriving(activity: CommunicationActivity): boolean {
      return (
        arrivals.isArriving(activity.key) ||
        (activity.kind === 'message' &&
          Boolean(sources.recentIncomingThreadKeys[activity.thread.key]))
      )
    }
  }
}
