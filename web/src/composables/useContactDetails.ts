import { computed, watch } from 'vue'
import { contactDetailResource, holdContactDetails, loadContactDetails } from '../state/workspace'

export function useContactDetails(id: () => string | undefined) {
  const details = computed(() => contactDetailResource(id()))
  watch(id, (contactID, _previous, onCleanup) => {
    if (contactID) onCleanup(holdContactDetails(contactID))
  }, { immediate: true })
  watch([id, () => details.value?.status], ([contactID, status]) => {
    if (contactID && (!status || status === 'idle')) void loadContactDetails(contactID)
  }, { immediate: true })
  return details
}
