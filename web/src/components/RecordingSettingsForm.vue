<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import { useI18n } from 'vue-i18n'
import { Circle, LoaderCircle } from '@lucide/vue'
import { useSettingsMutation } from '../composables/useSettingsMutation'
import {
  loadRecordingSettings,
  recordingSettingsState,
  updateDefaultRecording
} from '../state/recording'
import { LocalizedError, userErrorMessage } from '../utils/errorMessage'
import LoadFailure from './LoadFailure.vue'
import SettingsPreferenceRow from './settings/SettingsPreferenceRow.vue'

const { t } = useI18n()
const pendingEnabled = ref(false)
const saveMutation = useSettingsMutation({
  about: 'recording',
  errorMessage: cause =>
    userErrorMessage(
      cause,
      recordingSettingsState.error || t('runtime.recordingSettingsSaveFailed')
    )
})
const displayedEnabled = computed(() =>
  recordingSettingsState.saving
    ? pendingEnabled.value
    : Boolean(recordingSettingsState.data?.default_enabled)
)

async function changeDefault(event: Event): Promise<void> {
  pendingEnabled.value = (event.target as HTMLInputElement).checked
  const result = await saveMutation.run(async () => {
    const updated = await updateDefaultRecording(pendingEnabled.value)
    if (!updated) {
      // The state error is already the localized text for this failure.
      throw new LocalizedError(
        recordingSettingsState.error || t('runtime.recordingSettingsSaveFailed')
      )
    }
    return updated
  })
  if (!result.ok) {
    pendingEnabled.value = Boolean(recordingSettingsState.data?.default_enabled)
  }
}

onMounted(() => {
  void loadRecordingSettings()
})

</script>

<template>
  <SettingsPreferenceRow
    class="recording-settings"
    :title="t('recordingSettings.title')"
    title-id="recording-settings-title"
    :description="t('recordingSettings.description')"
    icon-tone="danger"
  >
    <template #icon>
      <Circle :size="19" fill="currentColor" />
    </template>
    <template #control>
      <div
        v-if="
          recordingSettingsState.status === 'loading' ||
          recordingSettingsState.status === 'idle'
        "
        class="recording-settings__state"
        role="status"
      >
        <LoaderCircle class="spin" :size="18" />
        {{ t('recordingSettings.loading') }}
      </div>

      <LoadFailure
        v-else-if="
          recordingSettingsState.status === 'error' ||
          recordingSettingsState.status === 'forbidden'
        "
        :forbidden="recordingSettingsState.status === 'forbidden'"
        @retry="loadRecordingSettings(true)"
      >
        <div class="recording-settings__state recording-settings__state--error" role="alert">
          <span>{{ recordingSettingsState.error }}</span>
          <button
            v-if="recordingSettingsState.status === 'error'"
            type="button"
            @click="loadRecordingSettings(true)"
          >
            {{ t('common.retry') }}
          </button>
        </div>
      </LoadFailure>

      <label v-else class="recording-settings__control">
        <input
          class="ui-switch ui-switch--danger"
          type="checkbox"
          role="switch"
          :checked="displayedEnabled"
          :disabled="recordingSettingsState.saving"
          :aria-label="t('recordingSettings.defaultForNewCalls')"
          @change="changeDefault"
        />
      </label>
    </template>
    <template v-if="saveMutation.error.value" #feedback>
      <p class="recording-settings__error" role="alert">
        {{ saveMutation.error.value }}
      </p>
    </template>
  </SettingsPreferenceRow>
</template>

<style scoped>
.recording-settings__state {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  color: var(--muted);
  font-size: var(--text-xs);
}

.recording-settings__state--error,
.recording-settings__error {
  color: var(--danger);
}

.recording-settings__state button {
  color: inherit;
  font-weight: var(--weight-strong);
  background: transparent;
}

.recording-settings__control {
  display: flex;
  flex: 0 0 auto;
  align-items: center;
  gap: 9px;
}

.recording-settings__error {
  margin: 0;
  font-size: var(--text-2xs);
}
</style>
