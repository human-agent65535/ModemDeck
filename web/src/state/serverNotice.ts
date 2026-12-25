import { computed, nextTick, ref, shallowReactive, watch } from 'vue'
import { setUnansweredHandler } from '../api/client'
import { translate } from '../i18n'
import { reconnectRuntimeEvents, runtimeEventState } from './runtimeEvents'
import { bootstrapResource, devicesResource, refreshBootstrap, refreshDevices } from './workspace'

const ASK_AGAIN_MS = 3_000

/** Asks for what the open page keeps up to date by itself. */
export const refreshes = new Set<() => unknown>([
  // No part of a page says that these are missing.
  () => devicesResource.status === 'error' && refreshDevices()
])
/** Asks for what the open page says could not be loaded. */
export const failures = shallowReactive(new Set<() => unknown>())

const unanswered = ref(false)
const problem = computed(() => {
  if (!bootstrapResource.data) return bootstrapResource.error
  // One thing alone says so in its place, unless the stream of events broke as well.
  const { connected, disconnected, streamRevision } = runtimeEventState
  const alone = streamRevision && !connected ? 0 : 1
  return disconnected || (unanswered.value && failures.size > alone)
    ? translate('shell.disconnected')
    : ''
})
/** What the shell says above the page when the whole server is the problem, until the page has caught up. */
export const serverNotice = ref('')

let nextRound: ReturnType<typeof setTimeout> | undefined

function askSoon(): void {
  clearTimeout(nextRound)
  nextRound = setTimeout(askAgain, ASK_AGAIN_MS)
}

/** Whatever is missing comes with the server: a round that gets no answer is followed by another one. */
async function askAgain(): Promise<void> {
  clearTimeout(nextRound)
  nextRound = undefined
  unanswered.value = false
  if (bootstrapResource.status === 'error') {
    if (!(await refreshBootstrap())) askSoon()
    return
  }
  for (const refresh of [...refreshes]) {
    await refresh()
    if (unanswered.value) break
  }
  await nextTick()
  if (!unanswered.value) failures.forEach(ask => ask())
  serverNotice.value = problem.value
}

export function retryServer(): Promise<void> {
  reconnectRuntimeEvents()
  return askAgain()
}

setUnansweredHandler(() => {
  unanswered.value = true
  askSoon()
})
watch(problem, text => {
  if (text) serverNotice.value = text
  // What has only just failed may not be on the page yet to be asked for.
  const later = text || nextRound
  if (!text) void askAgain()
  if (later) askSoon()
})
