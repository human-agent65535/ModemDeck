<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import { Globe2, LoaderCircle } from '@lucide/vue'
import { useI18n } from 'vue-i18n'
import type { SystemLanguage, SystemSettings } from '../api/types'
import { gateway } from '../api/client'
import { useSettingsMutation } from '../composables/useSettingsMutation'
import { setSystemLanguage, systemLanguage } from '../i18n'
import { bootstrapResource, loadBootstrap } from '../state/workspace'
import LoadFailure from './LoadFailure.vue'
import SelectControl from './SelectControl.vue'
import SettingsPreferenceRow from './settings/SettingsPreferenceRow.vue'
import { userErrorMessage } from '../utils/errorMessage'

const { t } = useI18n()
const initialSettings = bootstrapResource.data?.system_settings
const settings = ref<SystemSettings | undefined>(
  initialSettings ? { ...initialSettings } : undefined
)
const selected = ref<SystemLanguage>(initialSettings?.language || systemLanguage())
const loading = ref(!initialSettings)
const loadError = ref('')
const saveMutation = useSettingsMutation({
  about: 'language',
  errorMessage: cause =>
    userErrorMessage(cause, t('settings.languageSaveFailed'))
})
const saving = saveMutation.saving

const options = computed<Array<{
  value: SystemLanguage
  label: string
  description: string
}>>(() => [
  {
    value: 'auto',
    label: t('language.auto'),
    description: t('language.autoDescription')
  },
  {
    value: 'zh-CN',
    label: t('language.zhCN'),
    description: t('language.zhCNDescription')
  },
  {
    value: 'zh-TW',
    label: t('language.zhTW'),
    description: t('language.zhTWDescription')
  },
  {
    value: 'en-US',
    label: t('language.enUS'),
    description: t('language.enUSDescription')
  },
  {
    value: 'ja-JP',
    label: t('language.jaJP'),
    description: t('language.jaJPDescription')
  },
  {
    value: 'vi-VN',
    label: t('language.viVN'),
    description: t('language.viVNDescription')
  },
  {
    value: 'es-ES',
    label: t('language.esES'),
    description: t('language.esESDescription')
  },
  {
    value: 'de-DE',
    label: t('language.deDE'),
    description: t('language.deDEDescription')
  },
  {
    value: 'fr-FR',
    label: t('language.frFR'),
    description: t('language.frFRDescription')
  },
  {
    value: 'pt-BR',
    label: t('language.ptBR'),
    description: t('language.ptBRDescription')
  }
])
const selectedOption = computed(
  () => options.value.find(option => option.value === selected.value) || options.value[0]
)

async function load(): Promise<void> {
  loading.value = true
  loadError.value = ''
  try {
    const bootstrap = await loadBootstrap()
    const loaded = bootstrap?.system_settings || bootstrapResource.data?.system_settings
    if (!loaded) {
      throw new Error(bootstrapResource.error || t('settings.systemLoadFailed'))
    }
    settings.value = { ...loaded }
    selected.value = loaded.language
    await setSystemLanguage(loaded.language)
  } catch (cause) {
    loadError.value =
      userErrorMessage(cause, t('settings.systemLoadFailed'))
  } finally {
    loading.value = false
  }
}

async function selectLanguage(language: SystemLanguage): Promise<void> {
  if (saving.value || language === selected.value || !settings.value) return

  const previous = selected.value
  selected.value = language
  await setSystemLanguage(language)
  const payload = {
    language,
    expected_revision: settings.value.revision
  }
  const result = await saveMutation.run(() =>
    gateway.updateSystemSettings(payload)
  )
  if (result.ok) {
    const updated = result.value
    settings.value = updated
    if (bootstrapResource.data) {
      bootstrapResource.data.system_settings = updated
    }
    selected.value = updated.language
    await setSystemLanguage(updated.language)
  } else {
    selected.value = previous
    await setSystemLanguage(previous)
  }
}

onMounted(() => {
  if (!settings.value) void load()
})
</script>

<template>
  <SettingsPreferenceRow
    class="system-settings"
    :title="t('settings.systemLanguage')"
    title-id="system-language-title"
    :description="selectedOption?.description"
    control-size="wide"
  >
    <template #icon>
      <Globe2 :size="20" />
    </template>
    <template #control>
      <div v-if="loading" class="system-settings__state" role="status">
        <LoaderCircle class="spin" :size="18" />
        {{ t('settings.loadingSystem') }}
      </div>
      <SelectControl
        v-else
        :model-value="selected"
        :options="options"
        :label="t('settings.systemLanguage')"
        :disabled="saving || !settings"
        @change="selectLanguage($event as SystemLanguage)"
      />
    </template>
    <template v-if="loadError || saveMutation.error.value" #feedback>
      <LoadFailure v-if="loadError" @retry="load">
        <p class="system-settings__feedback is-error" role="alert">
          {{ loadError }}
          <button type="button" @click="load">{{ t('common.retry') }}</button>
        </p>
      </LoadFailure>
      <p v-else class="system-settings__feedback is-error" role="alert">{{ saveMutation.error.value }}</p>
    </template>
  </SettingsPreferenceRow>
</template>

<style scoped>
.system-settings__state {
  display: flex;
  width: 100%;
  align-items: center;
  gap: var(--space-2);
  color: var(--muted);
  font-size: var(--text-xs);
}

.system-settings__feedback {
  display: flex;
  align-items: center;
  gap: 5px;
  margin: 0;
  color: var(--accent-strong);
  font-size: var(--text-xs);
}

.system-settings__feedback.is-error {
  color: var(--danger);
}

.system-settings__feedback button {
  margin-left: 6px;
  color: inherit;
  font-weight: var(--weight-strong);
  background: transparent;
}

</style>
