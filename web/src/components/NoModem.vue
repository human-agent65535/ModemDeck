<script setup lang="ts">
import { RadioTower } from '@lucide/vue'
import { useI18n } from 'vue-i18n'
import { sessionState } from '../state/session'
import StatePanel from './StatePanel.vue'

const { t } = useI18n()
</script>

<template>
  <StatePanel
    v-if="sessionState.role === 'admin'"
    state="empty"
    :title="t('device.noModules')"
    :detail="t('device.plugIn')"
  >
    <template #icon><RadioTower :size="24" /></template>
    <template #actions>
      <RouterLink
        class="secondary-button"
        :to="{ name: 'settings', params: { section: 'diagnostics' } }"
      >
        {{ t('settings.diagnostics') }}
      </RouterLink>
    </template>
  </StatePanel>
  <StatePanel v-else state="empty" :title="t('traffic.noLines')" :detail="t('device.askAdministrator')">
    <template #icon><RadioTower :size="24" /></template>
  </StatePanel>
</template>
