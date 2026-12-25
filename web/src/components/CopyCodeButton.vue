<script setup lang="ts">
import { useI18n } from 'vue-i18n'
import { Check, Clipboard } from '@lucide/vue'
import { useCopy } from '../composables/useCopy'

defineProps<{ code: string }>()
const { t } = useI18n()
const { copied, failed, copy } = useCopy()
</script>

<template>
  <div class="copy-code">
    <button type="button" :aria-label="t('messages.copyCodeLabel', { code })" @click="copy(code)">
      <Check v-if="copied" :size="15" aria-hidden="true" />
      <Clipboard v-else :size="15" aria-hidden="true" />
      <span class="num">{{ copied ? t('messages.copied') : t('messages.copyCode', { code }) }}</span>
    </button>
    <span class="sr-only" role="status">{{ copied ? t('messages.copied') : '' }}</span>
    <small v-if="failed" class="field-error" role="alert">{{ t('messages.copyFailed') }}</small>
  </div>
</template>

<style scoped>
.copy-code {
  position: relative;
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 4px 10px;
  margin-block: 5px 9px;
}

.copy-code .field-error {
  margin: 0;
}

.copy-code button {
  position: relative;
  display: inline-flex;
  min-height: 30px;
  align-items: center;
  gap: 6px;
  padding: 0 12px;
  color: var(--accent-strong);
  font-size: var(--text-sm);
  font-weight: var(--weight-strong);
  background: var(--accent-soft);
  border-radius: var(--radius-pill);
}

@media (hover: hover) {
  .copy-code button:hover {
    background: color-mix(in srgb, var(--accent) 22%, var(--accent-soft));
  }
}

/* Phones: what a finger may touch is higher than what is seen. */
@media (max-width: 640px) {
  .copy-code button::after {
    position: absolute;
    inset: -7px -4px;
    content: "";
  }
}
</style>
