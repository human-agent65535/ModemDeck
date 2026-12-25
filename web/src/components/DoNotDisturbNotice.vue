<script setup lang="ts">
import { computed, watch } from 'vue'
import { useI18n } from 'vue-i18n'
import { Moon } from '@lucide/vue'
import { useDurablePageRefresh } from '../composables/useDurablePageRefresh'
import {
  deviceConfigurationState,
  globalIncomingCallState,
  loadDeviceConfiguration,
  updateGlobalIncomingCallSettings
} from '../state/deviceConfiguration'
import { showError, withdrawFeedback } from '../state/feedback'
import { isAdministrator } from '../state/session'
import { bootstrapResource, lineKey } from '../state/workspace'

// Calls that are turned away leave no other trace on the page. Members have no button for it in
// the header either, so for them this is the only sign.
const { t } = useI18n()

// Only administrators may read the setting itself, which the control in the header keeps up to
// date. For everybody else each line carries it.
const lineID = computed(() => {
  const [line] = bootstrapResource.data?.lines || []
  return line && !isAdministrator.value ? lineKey(line) : ''
})
const receiving = computed(() =>
  isAdministrator.value
    ? globalIncomingCallState.data?.receive_calls
    : deviceConfigurationState.resources[lineID.value]?.data?.incoming_calls?.global_receive_calls
)

watch(lineID, id => void loadDeviceConfiguration(id), { immediate: true })
useDurablePageRefresh(() => loadDeviceConfiguration(lineID.value, true), { refreshOnForeground: true })

async function turnOff(): Promise<void> {
  if (!(await updateGlobalIncomingCallSettings(true))) {
    showError(globalIncomingCallState.error, 'do-not-disturb')
  }
}

// By this button, by the control in the header or on another device.
watch(receiving, on => {
  if (on) withdrawFeedback('do-not-disturb')
})
</script>

<template>
  <div v-if="receiving === false" class="quiet-notice" :class="{ 'is-only-sign': !isAdministrator }" role="status">
    <Moon :size="17" aria-hidden="true" />
    <span>{{ t('incomingCallMode.doNotDisturbOn') }}</span>
    <button v-if="isAdministrator" type="button" :disabled="globalIncomingCallState.saving" @click="turnOff">
      {{ t('incomingCallMode.turnOff') }}
    </button>
  </div>
</template>

<style scoped>
.quiet-notice {
  display: none;
  min-height: 44px;
  flex: 0 0 auto;
  align-items: center;
  gap: var(--space-2);
  padding: 0 var(--space-4);
  color: var(--warning-strong);
  font-size: var(--text-sm);
  background: var(--warning-soft);
  border-bottom: 1px solid var(--warning-border);
}

.quiet-notice.is-only-sign {
  display: flex;
}

.quiet-notice > svg {
  flex: 0 0 auto;
}

.quiet-notice button {
  min-height: 44px;
  flex: 0 0 auto;
  margin: 0 calc(-1 * var(--space-2)) 0 auto;
  padding: 0 var(--space-2);
  color: inherit;
  font-weight: var(--weight-strong);
  text-decoration: underline;
  text-underline-offset: 3px;
  background: transparent;
}

@media (max-width: 640px) {
  .quiet-notice {
    display: flex;
  }
}
</style>
