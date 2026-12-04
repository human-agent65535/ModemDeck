import { computed, watch } from 'vue'
import { contactDetailResource, loadContactDetails } from '../state/workspace'

export function useContactDetails(id: () => string | undefined) {
  const details = computed(() => contactDetailResource(id()))
  watch([id, () => details.value?.status], ([contactID, status]) => {
    if (contactID && (!status || status === 'idle')) void loadContactDetails(contactID)
  }, { immediate: true })
  return details
}
