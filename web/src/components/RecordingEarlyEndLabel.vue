<script setup lang="ts">
import { useI18n } from 'vue-i18n'
import type { CallRecordingSegment } from '../api/types'

defineProps<{
  segment: Pick<CallRecordingSegment, 'status' | 'failure_code'>
}>()

const { t } = useI18n()
</script>

<template>
  <span
    v-if="segment.status === 'ready' && segment.failure_code"
    class="status-label status-label--unknown"
  >{{ t('recordings.endedEarly') }}</span>
</template>
