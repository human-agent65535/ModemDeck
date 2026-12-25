import { computed, shallowReactive } from 'vue'

type OverlayActions = {
  /** Gives the dialog the focus back where it was. */
  focus: () => void
  /** What Escape does. */
  close: () => void
}

const overlayStack = shallowReactive<({ id: string } & OverlayActions)[]>([])

export const overlayOpen = computed(() => overlayStack.length > 0)

// Whatever lies below the topmost dialog is inert. A call lies above them all, outside #app.
function syncApplicationInert(): void {
  if (typeof document === 'undefined') return
  const application = document.querySelector<HTMLElement>('#app')
  if (!application) return
  application.inert = overlayOpen.value
}

export function registerOverlay(id: string, actions: OverlayActions): void {
  unregisterOverlay(id)
  overlayStack.push({ id, ...actions })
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

export function closeTopmostOverlay(): void {
  overlayStack.at(-1)?.close()
}
