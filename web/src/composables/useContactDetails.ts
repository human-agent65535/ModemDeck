import { computed, watch } from 'vue'
import { contactDetailResource, loadContactDetails } from '../state/workspace'

export function useContactDetails(id: () => string | undefined) {
  const details = computed(() => contactDetailResource(id()))
  watch([id, details], ([contactID, current]) => {
    if (contactID && !current) void loadContactDetails(contactID)
  }, { immediate: true })
  return details
}
