<script setup lang="ts">
import { useId } from 'vue'
import { useI18n } from 'vue-i18n'
import type { MessageLink } from '../api/types'
import { useCopy } from '../composables/useCopy'
import OverlayDialog from './OverlayDialog.vue'

defineProps<{ open: boolean; link?: MessageLink }>()
const emit = defineEmits<{ close: [] }>()
const { t } = useI18n()
const { copied, failed, copy } = useCopy()
const id = useId()
</script>

<template>
  <OverlayDialog
    :open="open"
    size="small"
    placement="center"
    :labelledby="`${id}-host`"
    :describedby="`${id}-url`"
    @close="emit('close')"
  >
    <div v-if="link" class="message-link-dialog">
      <h2 :id="`${id}-host`">{{ link.host }}</h2>
      <p :id="`${id}-url`">{{ link.url }}</p>
      <span class="sr-only" role="status">{{ copied === link.url ? t('messages.copied') : '' }}</span>
      <small v-if="failed === link.url" class="field-error" role="alert">{{ t('messages.copyFailed') }}</small>
      <footer>
        <button class="secondary-button" type="button" data-overlay-initial @click="emit('close')">
          {{ t('common.cancel') }}
        </button>
        <button class="secondary-button" type="button" @click="copy(link.url)">
          {{ copied === link.url ? t('messages.copied') : t('messages.copyLink') }}
        </button>
        <a class="primary-button" :href="link.url" target="_blank" rel="noopener noreferrer" @click="emit('close')">
          {{ t('messages.openLink') }}
        </a>
      </footer>
    </div>
  </OverlayDialog>
</template>

<style scoped>
.message-link-dialog {
  position: relative;
  display: grid;
  gap: var(--space-2);
  padding: 22px;
  overflow-y: auto;
}

.message-link-dialog h2 {
  overflow-wrap: anywhere;
  font-size: var(--text-lg);
  line-height: 1.35;
}

.message-link-dialog p {
  max-height: 9.3em;
  overflow-y: auto;
  overflow-wrap: anywhere;
  color: var(--muted);
  font-size: var(--text-sm);
  line-height: 1.55;
}

.message-link-dialog footer {
  display: flex;
  flex-wrap: wrap;
  justify-content: flex-end;
  gap: var(--space-2);
  padding-top: var(--space-2);
}
</style>
