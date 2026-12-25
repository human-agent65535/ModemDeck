import { computed, nextTick, ref, watch } from 'vue'
import { setUnansweredHandler } from '../api/client'
import { translate } from '../i18n'
import { reconnectRuntimeEvents, runtimeEventState } from './runtimeEvents'
import { bootstrapResource, devicesResource, refreshBootstrap, refreshDevices } from './workspace'

const ASK_AGAIN_MS = 3_000

/** Asks for what the open page keeps up to date by itself. */
export const refreshes = new Set<() => unknown>()
/** Asks for what the open page says could not be loaded. */
const failures = new Set<() => unknown>()

/** How many of them there are for want of an answer. */
const missing = ref(0)
const problem = computed(() => {
  if (!bootstrapResource.data) return bootstrapResource.error
  // One alone says so in its place, unless the stream of events broke as well.
  const { connected, disconnected, streamRevision } = runtimeEventState
  return disconnected || missing.value > (streamRevision && !connected ? 0 : 1)
    ? translate('shell.disconnected')
    : ''
})
/** What the shell says above the page when the whole server is the problem, until the page has caught up. */
export const serverNotice = ref('')

let nextRound: ReturnType<typeof setTimeout> | undefined
let unanswered = false

export function addFailure(ask: () => unknown): void {
  failures.add(ask)
  // Others may just be asked for again. Only the end of a round tells that they are there.
  if (unanswered) missing.value = Math.max(missing.value, failures.size)
}

export function removeFailure(ask: () => unknown): void {
  failures.delete(ask)
}

function askSoon(): void {
  clearTimeout(nextRound)
  nextRound = setTimeout(askAgain, ASK_AGAIN_MS)
}

/** A round asks for all that the page shows. One that gets no answer is followed by another one. */
async function askAgain(): Promise<void> {
  clearTimeout(nextRound)
  nextRound = undefined
  unanswered = false
  if (bootstrapResource.status === 'error') {
    // Its arrival changes the problem, which starts the round for everything else.
    missing.value = 0
    if (!(await refreshBootstrap())) askSoon()
    return
  }
  // One request is enough to find out that the server is still gone.
  const [first, ...others] = refreshes
  await first?.()
  if (!unanswered) {
    // No part of a page says that the devices are missing.
    const devices = devicesResource.status === 'error' && refreshDevices()
    await Promise.all([devices, ...others.map(refresh => refresh())])
    await nextTick()
    failures.forEach(ask => ask())
  } else if (first && refreshes.delete(first)) {
    // Perhaps only this one fails: another one is the first next time.
    refreshes.add(first)
  }
  missing.value = unanswered ? failures.size : 0
  serverNotice.value = problem.value
}

export function retryServer(): Promise<void> {
  reconnectRuntimeEvents()
  return askAgain()
}

setUnansweredHandler(() => {
  unanswered = true
  askSoon()
})
watch(problem, text => {
  // What has only just failed may not be on the page yet to be asked for.
  const later = text || nextRound
  if (serverNotice.value && (bootstrapResource.data || !text)) void askAgain()
  if (text) serverNotice.value = text
  if (later) askSoon()
})
