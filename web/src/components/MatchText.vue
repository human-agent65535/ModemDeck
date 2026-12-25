<script setup lang="ts">
import type { MessageMatch } from '../api/types'

defineProps<{ match: MessageMatch['match'] }>()
</script>

<template>
  {{ match.before }}<mark class="match-text">{{ match.text }}</mark>{{ match.after }}
</template>

<style scoped>
.match-text {
  color: var(--accent-strong);
  font-weight: var(--weight-strong);
  background: none;
}
</style>
