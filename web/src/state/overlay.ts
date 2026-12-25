import { computed, shallowReactive } from 'vue'

const overlayStack = shallowReactive<{ id: string; focus: () => void }[]>([])

export const overlayOpen = computed(() => overlayStack.length > 0)

// Whatever lies below the topmost dialog is inert. A call lies above them all, outside #app.
function syncApplicationInert(): void {
  if (typeof document === 'undefined') return
  const application = document.querySelector<HTMLElement>('#app')
  if (!application) return
  application.inert = overlayOpen.value
}

/** `focus` gives the dialog the focus back where it was. */
export function registerOverlay(id: string, focus: () => void): void {
  unregisterOverlay(id)
  overlayStack.push({ id, focus })
  syncApplicationInert()
}

export function unregisterOverlay(id: string): void {
  const existing = overlayStack.findIndex(overlay => overlay.id === id)
  if (existing >= 0) overlayStack.splice(existing, 1)
  syncApplicationInert()
}

export function overlayIsTopmost(id: string): boolean {
  return overlayStack.at(-1)?.id === id
}

export function focusTopmostOverlay(): void {
  overlayStack.at(-1)?.focus()
}
