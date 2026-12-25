<script setup lang="ts">
import { nextTick, onBeforeUnmount, ref, useId, watch } from 'vue'
import { useUnloadGuard } from '../composables/useUnloadGuard'
import { requestDiscardConfirmation } from '../state/confirmation'
import {
  overlayIsTopmost,
  registerOverlay,
  unregisterOverlay
} from '../state/overlay'

const props = withDefaults(
  defineProps<{
    open: boolean
    label?: string
    labelledby?: string
    describedby?: string
    size?: 'small' | 'medium' | 'large'
    placement?: 'center' | 'responsive-sheet'
    layer?: 'dialog' | 'critical'
    initialFocus?: string
    closeOnBackdrop?: boolean
    closeOnEscape?: boolean
    /** Something in it is not saved: whatever would close it asks first. */
    guardClose?: boolean
    surfaceClass?: string
    /** alertdialog for confirmations that interrupt the user's task. */
    role?: 'dialog' | 'alertdialog'
  }>(),
  {
    label: '',
    labelledby: '',
    describedby: '',
    size: 'medium',
    placement: 'responsive-sheet',
    layer: 'dialog',
    initialFocus: '',
    closeOnBackdrop: true,
    closeOnEscape: true,
    guardClose: false,
    surfaceClass: '',
    role: 'dialog'
  }
)

const emit = defineEmits<{
  close: []
}>()

const overlayID = `overlay-${useId()}`
const surface = ref<HTMLElement | null>(null)
let previousFocus: HTMLElement | null = null
let ownFocus: HTMLElement | null = null
let registered = false

function firstFocusable(parent: HTMLElement): HTMLElement | undefined {
  return Array.from(
    parent.querySelectorAll<HTMLElement>(
      [
        'a[href]',
        'button:not([disabled])',
        'input:not([disabled])',
        'select:not([disabled])',
        'textarea:not([disabled])',
        '[tabindex]:not([tabindex="-1"])'
      ].join(', ')
    )
  ).find(element => !element.hidden && element.getClientRects().length > 0)
}

function focusInitialControl(): void {
  if (!surface.value) return
  const requested = props.initialFocus
    ? surface.value.querySelector<HTMLElement>(props.initialFocus)
    : null
  const target =
    requested ||
    surface.value.querySelector<HTMLElement>('[data-overlay-initial]') ||
    firstFocusable(surface.value) ||
    surface.value
  target.focus()
}

function rememberFocus(event: FocusEvent): void {
  ownFocus = event.target as HTMLElement
}

function returnFocus(): void {
  ownFocus?.focus()
  // It may be gone, hidden or disabled by now.
  if (!surface.value?.contains(document.activeElement)) surface.value?.focus()
}

function requestClose(): void {
  if (!overlayIsTopmost(overlayID)) return
  void close()
}

/** For Escape, a click beside the dialog, going back and a change of page alike. */
async function close(): Promise<boolean> {
  if (props.guardClose && !(await requestDiscardConfirmation())) return false
  emit('close')
  return true
}

useUnloadGuard(() => props.open && props.guardClose)

function onEscape(event: KeyboardEvent): void {
  if (!props.closeOnEscape || event.defaultPrevented || !overlayIsTopmost(overlayID)) return
  event.preventDefault()
  event.stopPropagation()
  void close()
}

watch(
  () => props.open,
  async (open, wasOpen) => {
    if (open) {
      previousFocus =
        typeof document === 'undefined'
          ? null
          : (document.activeElement as HTMLElement | null)
      registerOverlay(overlayID, { focus: returnFocus, close })
      registered = true
      await nextTick()
      focusInitialControl()
      return
    }
    if (!wasOpen) return
    if (registered) {
      unregisterOverlay(overlayID)
      registered = false
    }
    await nextTick()
    if (previousFocus?.isConnected) previousFocus.focus()
    previousFocus = null
  },
  { immediate: true }
)

onBeforeUnmount(() => {
  if (registered) unregisterOverlay(overlayID)
})
</script>

<template>
  <Teleport to="body">
    <Transition name="overlay">
      <div
        v-if="open"
        class="overlay-backdrop"
        :class="[
          `overlay-backdrop--${placement}`,
          `overlay-backdrop--${layer}`
        ]"
        role="presentation"
        :inert="!overlayIsTopmost(overlayID)"
        @mousedown.self="closeOnBackdrop && requestClose()"
      >
        <section
          ref="surface"
          class="overlay-dialog"
          :class="[
            `overlay-dialog--${size}`,
            `overlay-dialog--${placement}`,
            surfaceClass
          ]"
          :role="role"
          :aria-label="label || undefined"
          :aria-labelledby="labelledby || undefined"
          :aria-describedby="describedby || undefined"
          tabindex="-1"
          @focusin="rememberFocus"
          @keydown.esc="onEscape"
        >
          <slot />
        </section>
      </div>
    </Transition>
  </Teleport>
</template>

<style scoped>
.overlay-backdrop {
  --overlay-top: max(var(--space-5), var(--call-pill-room));

  position: fixed;
  z-index: var(--layer-dialog);
  inset: 0;
  display: grid;
  padding:
    var(--overlay-top)
    calc(var(--space-5) + var(--call-panel-room))
    var(--space-5)
    var(--space-5);
  overflow: hidden;
  place-items: center;
  /* What is in a dialog goes by the room that is left for it, which a call beside it narrows. */
  container-type: inline-size;
  background: var(--scrim);
  backdrop-filter: blur(1.5px);
  transition: padding var(--motion-slow) var(--ease-emphasized);
}

.overlay-backdrop--critical {
  z-index: var(--layer-critical);
}

.overlay-dialog {
  display: flex;
  width: min(100%, var(--overlay-width));
  max-height: calc(100dvh - var(--overlay-top) - var(--space-5));
  flex-direction: column;
  overflow: hidden;
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius-dialog);
  box-shadow: var(--shadow-lg);
}

.overlay-dialog--small {
  --overlay-width: 420px;
}

.overlay-dialog--medium {
  --overlay-width: 560px;
}

.overlay-dialog--large {
  --overlay-width: 620px;
}

.overlay-enter-active,
.overlay-leave-active {
  transition: opacity var(--motion-base) var(--ease-standard);
}

.overlay-enter-active .overlay-dialog,
.overlay-leave-active .overlay-dialog {
  transition:
    opacity var(--motion-base) var(--ease-standard),
    transform var(--motion-slow) var(--ease-emphasized);
}

.overlay-enter-from,
.overlay-leave-to,
.overlay-enter-from .overlay-dialog,
.overlay-leave-to .overlay-dialog {
  opacity: 0;
}

.overlay-enter-from .overlay-dialog,
.overlay-leave-to .overlay-dialog {
  transform: translateY(var(--space-3)) scale(0.985);
}

.overlay-leave-active {
  pointer-events: none;
}

@media (max-width: 560px) {
  .overlay-backdrop--responsive-sheet {
    align-items: end;
    padding: 0 0 var(--mobile-nav-height);
  }

  .overlay-dialog--responsive-sheet {
    width: 100%;
    max-height: calc(100dvh - var(--mobile-nav-height) - var(--call-pill-room));
    border-right: 0;
    border-bottom: 0;
    border-left: 0;
    border-radius: var(--radius-dialog) var(--radius-dialog) 0 0;
  }

  .overlay-enter-from .overlay-dialog--responsive-sheet,
  .overlay-leave-to .overlay-dialog--responsive-sheet {
    transform: translateY(var(--space-5));
  }
}

@media (prefers-reduced-motion: reduce) {
  .overlay-backdrop,
  .overlay-enter-active,
  .overlay-leave-active,
  .overlay-enter-active .overlay-dialog,
  .overlay-leave-active .overlay-dialog {
    transition: none;
  }
}
</style>
