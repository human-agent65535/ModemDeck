import { computed, ref } from 'vue'
import { translate } from '../i18n'
import { reconnectRuntimeEvents, runtimeEventState } from './runtimeEvents'
import { bootstrapResource, refreshBootstrap } from './workspace'

/** How many things on the page could not be loaded. */
export const failuresShown = ref(0)

/**
 * What the shell says above the page when the whole server is the problem. A request that fails in
 * the background is no news: something has to be missing, or the server gone for a while.
 */
export const serverNotice = computed(() => {
  const missing = runtimeEventState.unanswered && failuresShown.value > 0
  if (!bootstrapResource.data) return bootstrapResource.error || (missing ? translate('errors.network') : '')
  return runtimeEventState.disconnected || missing ? translate('shell.disconnected') : ''
})

export async function retryServer(): Promise<void> {
  reconnectRuntimeEvents()
  await refreshBootstrap()
}
