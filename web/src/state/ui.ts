import { reactive } from 'vue'
import { NON_MODAL_DIALER_QUERY } from '../utils/breakpoints'

export const uiState = reactive({
  dialerOpen: false,
  callMinimized: false,
  dialTarget: '',
  dialLabel: '',
  dialLineKey: '',
  dialImmediately: false,
  dialRequestRevision: 0
})

function requestDialer(
  target: string,
  label: string,
  lineKey: string,
  dialImmediately: boolean
): void {
  uiState.callMinimized = true
  uiState.dialTarget = target
  uiState.dialLabel = label
  uiState.dialLineKey = lineKey
  uiState.dialImmediately = dialImmediately
  uiState.dialRequestRevision += 1
  uiState.dialerOpen = true
}

export function openDialer(target = '', label = '', lineKey = ''): void {
  requestDialer(target, label, lineKey, false)
}

export function openDialerAndCall(target: string, label = '', lineKey = ''): void {
  requestDialer(target, label, lineKey, true)
}

export function closeDialer(): void {
  uiState.dialerOpen = false
}

export function showCallSurface(): void {
  uiState.callMinimized = false
}

export function minimizeCallSurface(): void {
  uiState.callMinimized = true
  uiState.dialerOpen = false
}

/** On a phone the dialer and a call lie over the page, elsewhere beside it. */
export function panelsCoverPage(): boolean {
  return !window.matchMedia(NON_MODAL_DIALER_QUERY).matches
}

/** Makes way for a page that somebody goes to from outside of the application. */
export function uncoverPage(): void {
  if (panelsCoverPage()) minimizeCallSurface()
}

export function resetUIState(): void {
  uiState.dialerOpen = false
  uiState.callMinimized = false
  uiState.dialTarget = ''
  uiState.dialLabel = ''
  uiState.dialLineKey = ''
  uiState.dialImmediately = false
  uiState.dialRequestRevision += 1
}
