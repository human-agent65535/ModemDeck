import { ref } from 'vue'
import { useDebouncedCallback } from './useDebouncedCallback'

/** Copies a text, and tells for a moment which one it has, or else which one it could not. */
export function useCopy() {
  const copied = ref('')
  const failed = ref('')
  const forget = useDebouncedCallback(() => { copied.value = '' }, 2_000)

  async function copy(text: string): Promise<void> {
    failed.value = ''
    try {
      await navigator.clipboard.writeText(text)
      copied.value = text
      forget.schedule()
    } catch {
      failed.value = text
    }
  }

  return { copied, failed, copy }
}
