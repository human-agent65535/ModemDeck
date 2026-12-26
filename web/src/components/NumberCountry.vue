<script setup lang="ts">
import { computed, shallowRef, watch } from 'vue'
import { useI18n } from 'vue-i18n'
import { gateway } from '../api/client'
import type { NumberDestination } from '../api/types'
import { useDebouncedCallback } from '../composables/useDebouncedCallback'

const PAUSE_MS = 300

/**
 * Says which country a number goes to from this line, once whoever types it pauses. While the line is abroad,
 * a number without a country code can be made one of the country where it is.
 */
const props = defineProps<{ number: string; lineId: string }>()
const emit = defineEmits<{ use: [number: string] }>()

const { t, locale } = useI18n()
const destination = shallowRef<NumberDestination>()
const names = computed(() => new Intl.DisplayNames([locale.value], { type: 'region', style: 'short' }))

function country(of: { country_iso: string; calling_code: string }): string {
  return `${names.value.of(of.country_iso)} +${of.calling_code}`
}

let question = 0
const ask = useDebouncedCallback(async () => {
  const asked = question
  // Without an answer nothing is said here: the call or the message tells what is wrong.
  const answer = await gateway.numberDestination(props.lineId, props.number).catch(() => undefined)
  if (asked === question) destination.value = answer
}, PAUSE_MS)

watch([() => props.number, () => props.lineId], ([number, lineId]) => {
  question += 1
  destination.value = undefined
  ask.cancel()
  if (number && lineId) ask.schedule()
}, { immediate: true })
</script>

<template>
  <p class="number-country" aria-live="polite">
    <span v-if="destination?.country_iso">{{ country(destination) }}</span>
    <button
      v-if="destination?.local"
      class="text-button number-country__local"
      type="button"
      @mousedown.prevent
      @click="emit('use', destination.local.number)"
    >
      {{ t('common.useNumberOf', { country: country(destination.local) }) }}
    </button>
  </p>
</template>

<style scoped>
.number-country {
  display: flex;
  min-height: 28px;
  flex-wrap: wrap;
  align-items: center;
  gap: 0 var(--space-2);
  color: var(--muted);
  font-size: var(--text-sm);
}

/* It stays for screen readers, which say what appears in it, but takes no room. */
.number-country:empty {
  position: absolute;
}

.number-country__local {
  min-height: inherit;
  padding: 0;
}
</style>
