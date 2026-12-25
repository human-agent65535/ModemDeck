<script setup lang="ts">
import { computed } from 'vue'
import { useI18n } from 'vue-i18n'
import { RefreshCw } from '@lucide/vue'
import { callState, isLiveCallSession } from '../state/call'
import {
  applicationUpdateState,
  refreshApplication
} from '../state/staleAssetRecovery'

const { t } = useI18n()
const activeCallPresent = computed(() =>
  callState.sessions.some(
    session => isLiveCallSession(session) && session.control_state === 'owned'
  )
)
const message = computed(() =>
  t(
    activeCallPresent.value
      ? 'shell.applicationUpdateReadyDuringCall'
      : 'shell.applicationUpdateReady',
    { version: applicationUpdateState.serverVersion }
  )
)
</script>

<template>
  <Transition name="application-update-bar">
    <aside
      v-if="applicationUpdateState.available"
      class="application-update-bar"
      role="status"
      aria-live="polite"
      aria-atomic="true"
    >
      <RefreshCw :size="19" aria-hidden="true" />
      <p>{{ message }}</p>
      <button type="button" @click="refreshApplication()">
        {{ t('shell.refreshApplication') }}
      </button>
    </aside>
  </Transition>
</template>

<style scoped>
.application-update-bar {
  display: grid;
  min-height: 54px;
  align-items: center;
  gap: var(--space-3);
  padding: var(--space-2) var(--space-2) var(--space-2) var(--space-4);
  color: var(--text);
  background: color-mix(in srgb, var(--surface) 98%, transparent);
  border: 1px solid var(--accent-border);
  border-radius: var(--radius-md);
  box-shadow: var(--shadow-lg);
  grid-template-columns: auto minmax(0, 1fr) auto;
  pointer-events: auto;
}

.application-update-bar > svg {
  color: var(--accent-strong);
}

.application-update-bar p {
  font-size: var(--text-sm);
  font-weight: var(--weight-strong);
  line-height: 1.45;
}

.application-update-bar button {
  min-height: 38px;
  padding: 0 14px;
  color: var(--on-accent);
  font-size: var(--text-sm);
  font-weight: var(--weight-strong);
  background: var(--accent);
  border-radius: var(--radius-control);
}

.application-update-bar button:hover {
  background: var(--accent-strong);
}

.application-update-bar-enter-active,
.application-update-bar-leave-active {
  transition: opacity var(--motion-base) var(--ease-standard);
}

.application-update-bar-enter-from,
.application-update-bar-leave-to {
  opacity: 0;
}
</style>
