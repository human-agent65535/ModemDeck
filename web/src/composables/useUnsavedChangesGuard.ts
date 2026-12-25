import { onBeforeUnmount, onMounted, toValue, type MaybeRefOrGetter } from 'vue'
import { onBeforeRouteLeave, onBeforeRouteUpdate } from 'vue-router'
import { requestDiscardConfirmation } from '../state/confirmation'
import { sessionState } from '../state/session'

/**
 * Asks before navigation or a tab close throws away an edited, unsaved form, as GitHub and
 * Stripe settings do. Route updates count too, since choosing another resource is a query change.
 * A form that is still there after the navigation passes `discard`, which undoes its edits.
 * Nothing can be saved any more once the session has ended, so that leaves without a question.
 */
export function useUnsavedChangesGuard(
  dirty: MaybeRefOrGetter<boolean>,
  discard?: () => void
): () => Promise<boolean> {
  const unsaved = () => toValue(dirty) && sessionState.status !== 'anonymous'

  async function confirmDiscard(): Promise<boolean> {
    if (!unsaved()) return true
    if (!(await requestDiscardConfirmation())) return false
    discard?.()
    return true
  }

  onBeforeRouteLeave(confirmDiscard)
  // Where two steps back are undone at once, the router hears of one to the page that is open.
  onBeforeRouteUpdate((to, from) => to.fullPath === from.fullPath || confirmDiscard())

  function onBeforeUnload(event: BeforeUnloadEvent): void {
    if (unsaved()) event.preventDefault()
  }

  onMounted(() => window.addEventListener('beforeunload', onBeforeUnload))
  onBeforeUnmount(() => window.removeEventListener('beforeunload', onBeforeUnload))

  // Callers that change the form before navigating (choosing another entry) ask first,
  // since by the time the route guard runs the edit has already been replaced.
  return confirmDiscard
}
