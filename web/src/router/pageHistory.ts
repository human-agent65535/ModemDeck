import { createWebHistory, type RouterHistory } from 'vue-router'
import { presentedCallSession } from '../state/callTestRuntime'
import { confirmationState } from '../state/confirmation'
import { closeTopmostOverlay, overlayOpen } from '../state/overlay'
import { closeDialer, minimizeCallSurface, panelsCoverPage, uiState } from '../state/ui'

/** Closes the topmost of what covers the page: a call covers the dialogs as well, and those the dialer. */
function closeTopmost(): boolean {
  if (!panelsCoverPage()) return false
  if (presentedCallSession.value && !uiState.callMinimized) minimizeCallSurface()
  else if (overlayOpen.value) closeTopmostOverlay()
  else if (uiState.dialerOpen) closeDialer()
  else return false
  return true
}

/**
 * On a phone, going back first closes what lies over the page, and the page stays. While a question is
 * open, Back and Forward leave the page alone in any window, as with the questions of a browser itself.
 *
 * A browser tells of a step back when it has taken it. The router does not hear of this one, and the
 * history returns, just as the router itself undoes a step that a page has refused. Before the first
 * page there is nothing to return from: going back from there leaves the application, as ever.
 */
export function createPageHistory(): RouterHistory {
  const history = createWebHistory()
  const { listen } = history
  history.listen = callback => listen((to, from, info) => {
    const { direction, delta } = info
    if ((direction === 'back' && closeTopmost()) || (direction && confirmationState.request)) history.go(-delta, false)
    else callback(to, from, info)
  })
  return history
}
