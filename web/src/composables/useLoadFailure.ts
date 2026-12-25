import { computed, onScopeDispose, watch, type ComputedRef } from 'vue'
import { markFailure, serverNotice } from '../state/serverNotice'

/**
 * For whatever says on a page that something could not be loaded. It is asked for again with the
 * rest of the page, and stays quiet while the shell says that the server is the reason.
 */
export function useLoadFailure(failed: () => boolean, retry: () => unknown): ComputedRef<boolean> {
  const ask = () => retry()
  watch(failed, now => markFailure(ask, now), { immediate: true })
  onScopeDispose(() => markFailure(ask, false))
  return computed(() => failed() && Boolean(serverNotice.value))
}
