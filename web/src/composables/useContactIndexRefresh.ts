import { runtimeEventState } from '../state/runtimeEvents'
import { refreshContactIndex } from '../state/workspace'
import { useDurablePageRefresh, type VisibilityTarget } from './useDurablePageRefresh'

export function useContactIndexRefresh(documentTarget?: VisibilityTarget): void {
  useDurablePageRefresh(refreshContactIndex, {
    documentTarget,
    includeFirstWatermark: true,
    refreshOnForeground: true,
    additionalSignals: [
      () => runtimeEventState.streamRevision,
      () => runtimeEventState.lineIDSignature
    ]
  })
}
