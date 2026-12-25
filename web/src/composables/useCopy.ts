import { ref } from 'vue'
import { translate } from '../i18n'
import { showError, withdrawFeedback } from '../state/feedback'
import { useDebouncedCallback } from './useDebouncedCallback'

/** Copies a text, and says so for a moment, or that it could not be done. */
export function useCopy() {
  const copied = ref(false)
  const forget = useDebouncedCallback(() => { copied.value = false }, 2_000)

  async function copy(text: string): Promise<void> {
    try {
      await navigator.clipboard.writeText(text)
    } catch {
      showError(translate('messages.copyFailed'), 'copy')
      return
    }
    withdrawFeedback('copy')
    copied.value = true
    forget.schedule()
  }

  return { copied, copy }
}
