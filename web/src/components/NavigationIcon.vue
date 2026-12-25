<script setup lang="ts">
import type { Component } from 'vue'

defineProps<{
  icon: Component
  size: number
  /** How much waits there. The link's own label says it to a screen reader. */
  badge: string
  missed: boolean
}>()
</script>

<template>
  <span class="navigation-icon">
    <component :is="icon" :size="size" />
    <span v-if="badge" class="navigation-badge" :class="{ 'is-missed': missed }">{{ badge }}</span>
  </span>
</template>

<style scoped>
.navigation-icon {
  position: relative;
  display: grid;
}

.navigation-badge {
  position: absolute;
  top: -7px;
  left: calc(100% - 9px);
  min-width: 18px;
  padding: 0 5px;
  color: var(--on-accent);
  font-size: var(--text-2xs);
  font-weight: var(--weight-strong);
  font-variant-numeric: tabular-nums;
  line-height: 18px;
  text-align: center;
  background: var(--accent);
  border-radius: var(--radius-pill);
}

.navigation-badge.is-missed {
  background: var(--danger);
}
</style>
