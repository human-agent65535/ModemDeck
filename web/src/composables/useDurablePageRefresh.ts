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
  let missed = false
  let current: Promise<void> | undefined
  let next: Promise<void> | undefined
  const documentTarget =
    options.documentTarget ||
    (typeof document === 'undefined' ? undefined : document)

  const active = (): boolean =>
    options.enabled?.() !== false &&
    (options.whileHidden || !documentTarget || documentTarget.visibilityState === 'visible')

  const run = async (): Promise<void> => {
    try {
      await refresh()
    } catch {
      // Resource owners expose their own error state. A later watermark,
      // foreground resume or answer of the server is the retry signal.
    }
    current = undefined
  }

  /** Is over with the first refresh that began after it was asked for. */
  const request = (): Promise<void> => {
    if (stopped) return Promise.resolve()
    missed = !active()
    if (missed) return Promise.resolve()
    if (!current) return (current = run())
    next ??= current.then(() => {
      next = undefined
      return request()
    })
    return next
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
    if (documentTarget?.visibilityState === 'visible' && (missed || options.refreshOnForeground)) {
      void request()
    }
  }
  documentTarget?.addEventListener('visibilitychange', resumeVisiblePage)
  refreshes.add(request)

  const dispose = () => {
    refreshes.delete(request)
    stopped = true
    stop()
    documentTarget?.removeEventListener('visibilitychange', resumeVisiblePage)
  }
  if (getCurrentScope()) onScopeDispose(dispose)

  return { request }
}
