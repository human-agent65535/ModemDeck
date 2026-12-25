import { onBeforeUnmount, onMounted } from 'vue'

/** The browser asks before it closes a tab in which something is not saved. */
export function useUnloadGuard(unsaved: () => boolean): void {
  function onBeforeUnload(event: BeforeUnloadEvent): void {
    if (unsaved()) event.preventDefault()
  }

  onMounted(() => window.addEventListener('beforeunload', onBeforeUnload))
  onBeforeUnmount(() => window.removeEventListener('beforeunload', onBeforeUnload))
}
