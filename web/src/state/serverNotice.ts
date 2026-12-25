import { computed, nextTick, ref, watch } from 'vue'
import { setUnansweredHandler } from '../api/client'
import { translate } from '../i18n'
import { runtimeEventState } from './runtimeEvents'
import { isAuthenticated, refreshSession } from './session'
import { bootstrapResource, devicesResource, refreshBootstrap, refreshDevices } from './workspace'

const ASK_AGAIN_MS = 3_000

/** Asks for what the open page keeps up to date by itself. */
export const refreshes = new Set<() => unknown>()
/** Asks for what the open page says could not be loaded. */
const failures = new Set<() => unknown>()
/** How many of them got no answer. */
const missing = ref(0)

const problem = computed(() => {
  if (!bootstrapResource.data) return bootstrapResource.error
  // One thing alone says so in its place, unless the stream of events broke as well.
  const { connected, disconnected, streamRevision } = runtimeEventState
  const several = missing.value > (streamRevision && !connected ? 0 : 1)
  return disconnected || several ? translate('shell.disconnected') : ''
})
/** What the shell says above the page when the whole server is the problem, until the page has caught up. */
export const serverNotice = ref('')

let unanswered = false
let round: Promise<void> | undefined
let timer: ReturnType<typeof setTimeout> | undefined

export function markFailure(ask: () => unknown, failed: boolean): void {
  if (failed) failures.add(ask)
  else failures.delete(ask)
  if (unanswered) missing.value = failures.size
}

function noAnswer(): void {
  if (!isAuthenticated.value) return
  unanswered = true
  clearTimeout(timer)
  if (!round) timer = setTimeout(askAgain, ASK_AGAIN_MS)
}

/** One round at a time. If something gets no answer, another one follows. */
export function askAgain(): Promise<void> {
  round ??= catchUp().finally(() => {
    round = undefined
    serverNotice.value = problem.value
    if (unanswered) noAnswer()
  })
  return round
}

async function catchUp(): Promise<void> {
  clearTimeout(timer)
  unanswered = false
  // One small request tells whether the server is back, and whether somebody is still signed in.
  if (!(await refreshSession().catch(noAnswer))) return
  missing.value = 0
  if (!bootstrapResource.data) await refreshBootstrap()
  if (!bootstrapResource.data) return noAnswer()
  if (devicesResource.status === 'error') await refreshDevices()
  await Promise.all(Array.from(refreshes, refresh => refresh()))
  await nextTick()
  const asked = failures.size
  await Promise.all(Array.from(failures, ask => ask()))
  if (unanswered) missing.value = asked
}

setUnansweredHandler(noAnswer)
// Nothing works without it, whatever the reason.
watch(() => bootstrapResource.status, status => { if (status === 'error') noAnswer() })
watch(problem, text => { if (text || (!unanswered && !round)) serverNotice.value = text })
watch(isAuthenticated, () => {
  clearTimeout(timer)
  round = undefined
  unanswered = false
  missing.value = 0
  serverNotice.value = ''
})
