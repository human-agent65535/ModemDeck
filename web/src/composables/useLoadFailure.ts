import { computed, onScopeDispose, watch, type ComputedRef } from 'vue'
import { failuresShown, serverNotice } from '../state/serverNotice'

/**
 * For whatever says on a page that something could not be loaded. It stays quiet while the shell
 * says that the server is the reason, and tries again by itself once that is over.
 */
export function useLoadFailure(failed: () => boolean, retry: () => void): ComputedRef<boolean> {
  let counted = false
  const count = (now: boolean) => {
    if (now !== counted) failuresShown.value += now ? 1 : -1
    counted = now
  }
  watch(failed, count, { immediate: true })
  onScopeDispose(() => count(false))
  watch(serverNotice, (notice, before) => {
    if (before && !notice && failed()) retry()
  })
  return computed(() => failed() && Boolean(serverNotice.value))
}
