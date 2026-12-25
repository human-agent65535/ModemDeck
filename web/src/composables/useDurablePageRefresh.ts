import { getCurrentScope, onScopeDispose, watch, type WatchSource } from 'vue'
import { runtimeEventState } from '../state/runtimeEvents'
import { refreshes } from '../state/serverNotice'

export type VisibilityTarget = Pick<
  Document,
  'visibilityState' | 'addEventListener' | 'removeEventListener'
>

type DurablePageRefreshOptions = {
  enabled?: () => boolean
  documentTarget?: VisibilityTarget
  includeFirstWatermark?: boolean
  refreshOnForeground?: boolean
  /** For what still shows while the page does not, such as the title of the tab. */
  whileHidden?: boolean
  additionalSignals?: WatchSource<string | number>[]
}

export function useDurablePageRefresh(
  refresh: () => Promise<unknown> | unknown,
  options: DurablePageRefreshOptions = {}
): { request: () => Promise<void> } {
  let stopped = false
  let pending = false
  let operation: Promise<void> | undefined
  const documentTarget =
    options.documentTarget ||
    (typeof document === 'undefined' ? undefined : document)

  const active = (): boolean =>
    options.enabled?.() !== false &&
    (options.whileHidden || !documentTarget || documentTarget.visibilityState === 'visible')

  const request = (): Promise<void> => {
    if (stopped) return Promise.resolve()
    pending = true
    if (!active()) return Promise.resolve()
    if (!operation) {
      operation = (async () => {
        while (!stopped && pending) {
          pending = false
          try {
            await refresh()
          } catch {
            // Resource owners expose their own error state. A later watermark,
            // foreground resume or answer of the server is the retry signal.
          }
        }
      })().finally(() => {
        operation = undefined
      })
    }
    return operation
  }

  const stop = watch(
    [() => runtimeEventState.dataWatermark, ...(options.additionalSignals ?? [])],
    ([watermark, ...signals], [previous, ...previousSignals]) => {
      const durableChanged = watermark && watermark !== previous &&
        (previous || options.includeFirstWatermark)
      const signalChanged = signals.some((signal, i) => signal && signal !== previousSignals[i])
      if (durableChanged || signalChanged) void request()
    },
    { immediate: options.includeFirstWatermark }
  )

  const resumeVisiblePage = () => {
    if (documentTarget?.visibilityState === 'visible' && (pending || options.refreshOnForeground)) {
      void request()
    }
  }
  documentTarget?.addEventListener('visibilitychange', resumeVisiblePage)
  refreshes.add(request)

  const dispose = () => {
    refreshes.delete(request)
    stopped = true
    pending = false
    stop()
    documentTarget?.removeEventListener('visibilitychange', resumeVisiblePage)
  }
  if (getCurrentScope()) onScopeDispose(dispose)

  return { request }
}
