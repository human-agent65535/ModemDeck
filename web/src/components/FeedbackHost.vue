<script setup lang="ts">
import { onBeforeUnmount, onMounted, ref } from 'vue'
import { CircleAlert, CircleCheck, Info, X } from '@lucide/vue'
import { useI18n } from 'vue-i18n'
import {
  dismissFeedback,
  feedbackState,
  pauseFeedback,
  resumeFeedback,
  type FeedbackTone
} from '../state/feedback'
import ApplicationUpdateBar from './ApplicationUpdateBar.vue'

const { t } = useI18n()
const host = ref<HTMLElement | null>(null)

// What stands in this corner of the page ends 12px above the notices, which stand 12px above its edge.
const resizing = new ResizeObserver(([entry]) => {
  const height = entry?.contentRect.height
  document.documentElement.style.setProperty('--notice-room', height ? `${height + 24}px` : '0px')
})
onMounted(() => { if (host.value) resizing.observe(host.value) })
onBeforeUnmount(() => resizing.disconnect())

function iconFor(tone: FeedbackTone): typeof CircleCheck {
  if (tone === 'error') return CircleAlert
  if (tone === 'info') return Info
  return CircleCheck
}
</script>

<template>
  <Teleport to="body">
    <!-- A pointer that only rests where a notice comes up does not hold it. -->
    <div
      ref="host"
      class="feedback-host"
      aria-live="polite"
      aria-relevant="additions"
      @pointermove="pauseFeedback"
      @pointerleave="resumeFeedback"
      @focusin="pauseFeedback"
      @focusout="resumeFeedback"
    >
      <TransitionGroup name="feedback">
        <article
          v-for="item in feedbackState.items"
          :key="item.id"
          class="feedback-toast"
          :class="`is-${item.tone}`"
          :role="item.tone === 'error' ? 'alert' : 'status'"
          aria-atomic="true"
        >
          <component :is="iconFor(item.tone)" :size="19" aria-hidden="true" />
          <p>{{ item.message }}</p>
          <button
            type="button"
            :title="t('common.close')"
            :aria-label="t('common.close')"
            @click="dismissFeedback(item.id)"
          >
            <X :size="17" />
          </button>
        </article>
      </TransitionGroup>
      <ApplicationUpdateBar />
    </div>
  </Teleport>
</template>

<style scoped>
.feedback-host {
  --page-width: calc(100vw - var(--rail-width) - var(--page-side-room));

  position: fixed;
  z-index: var(--layer-feedback);
  bottom: var(--space-3);
  left: calc(var(--rail-width) + var(--space-3));
  display: flex;
  /* Within the narrowest list that a page has here, or within a page that is narrower itself. */
  width: calc(min(clamp(300px, var(--page-width) * 0.42, 344px), var(--page-width)) - 2 * var(--space-3));
  flex-direction: column;
  gap: var(--space-2);
  pointer-events: none;
}

.feedback-toast {
  display: grid;
  min-height: 52px;
  align-items: center;
  gap: var(--space-3);
  padding: var(--space-2) var(--space-2) var(--space-2) var(--space-4);
  color: var(--text);
  background: color-mix(in srgb, var(--surface) 98%, transparent);
  border: 1px solid var(--border);
  border-radius: var(--radius-md);
  box-shadow: var(--shadow-lg);
  grid-template-columns: auto minmax(0, 1fr) auto;
  pointer-events: auto;
}

.feedback-toast > svg {
  color: var(--success);
}

.feedback-toast.is-error > svg {
  color: var(--danger);
}

.feedback-toast.is-info > svg {
  color: var(--blue);
}

.feedback-toast p {
  font-size: var(--text-base);
  font-weight: var(--weight-medium);
  line-height: 1.4;
}

.feedback-toast.is-error {
  border-color: var(--danger-border);
}

.feedback-toast button {
  display: grid;
  width: 32px;
  height: 32px;
  place-items: center;
  color: var(--muted);
  background: transparent;
  border-radius: 50%;
}

.feedback-toast button:hover {
  color: var(--text);
  background: var(--surface-hover);
}

.feedback-enter-active,
.feedback-leave-active {
  transition:
    opacity var(--motion-base) var(--ease-standard),
    transform var(--motion-base) var(--ease-standard);
}

.feedback-enter-from,
.feedback-leave-to {
  opacity: 0;
  transform: translateY(var(--space-2)) scale(0.98);
}

.feedback-move {
  transition: transform var(--motion-base) var(--ease-standard);
}

@media (max-width: 640px) {
  .feedback-host {
    bottom: calc(var(--mobile-nav-height) + var(--space-3));
    left: var(--space-3);
    width: calc(100vw - 2 * var(--space-3));
  }
}
</style>
