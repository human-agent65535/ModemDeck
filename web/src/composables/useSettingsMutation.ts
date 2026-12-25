import { computed, onBeforeUnmount, ref } from 'vue'
import { showError, showSuccess, withdrawFeedback } from '../state/feedback'

export type SettingsMutationStatus = 'idle' | 'saving' | 'saved' | 'error'
export type SettingsMutationToast = 'none' | 'success' | 'error' | 'both'

type MessageSource = string | (() => string)

type SettingsMutationOptions = {
  /** What is saved. An error about it stays on the screen until this has worked. */
  about: string
  errorMessage: (cause: unknown) => string
  successMessage?: MessageSource
  toast?: SettingsMutationToast
  savedDuration?: number
}

export type SettingsMutationResult<T> =
  | { ok: true; value: T }
  | { ok: false; error: string }

function messageValue(source?: MessageSource): string {
  return typeof source === 'function' ? source() : source || ''
}

export function useSettingsMutation(options: SettingsMutationOptions) {
  const status = ref<SettingsMutationStatus>('idle')
  const error = ref('')
  const toast = options.toast || 'error'
  const savedDuration = options.savedDuration ?? 2200
  let generation = 0
  let resetTimer: ReturnType<typeof globalThis.setTimeout> | undefined

  function clearResetTimer(): void {
    if (!resetTimer) return
    globalThis.clearTimeout(resetTimer)
    resetTimer = undefined
  }

  function reset(): void {
    generation += 1
    clearResetTimer()
    status.value = 'idle'
    error.value = ''
  }

  function markSaving(): number {
    generation += 1
    clearResetTimer()
    status.value = 'saving'
    error.value = ''
    return generation
  }

  function markSaved(currentGeneration: number, about: string): void {
    if (currentGeneration !== generation) return
    status.value = 'saved'
    error.value = ''
    const successMessage = messageValue(options.successMessage)
    withdrawFeedback(about)
    if ((toast === 'success' || toast === 'both') && successMessage) {
      showSuccess(successMessage, about)
    }
    resetTimer = globalThis.setTimeout(() => {
      if (currentGeneration === generation) status.value = 'idle'
      resetTimer = undefined
    }, savedDuration)
  }

  function markError(cause: unknown, currentGeneration: number, about: string): string {
    if (currentGeneration !== generation) return error.value
    const message = options.errorMessage(cause)
    status.value = 'error'
    error.value = message
    if (toast === 'error' || toast === 'both') showError(message, about)
    return message
  }

  async function run<T>(
    operation: () => Promise<T>,
    about = options.about
  ): Promise<SettingsMutationResult<T>> {
    const currentGeneration = markSaving()
    try {
      const value = await operation()
      markSaved(currentGeneration, about)
      return { ok: true, value }
    } catch (cause) {
      return {
        ok: false,
        error: markError(cause, currentGeneration, about)
      }
    }
  }

  onBeforeUnmount(() => {
    generation += 1
    clearResetTimer()
  })

  return {
    status,
    error,
    saving: computed(() => status.value === 'saving'),
    saved: computed(() => status.value === 'saved'),
    run,
    reset
  }
}
