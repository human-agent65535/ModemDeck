<script setup lang="ts">
import SkeletonBlock from '../SkeletonBlock.vue'
import TrafficSummary from '../TrafficSummary.vue'

defineProps<{ label: string }>()
</script>

<template>
  <div class="traffic-skeleton" role="status" aria-live="polite">
    <span class="sr-only">{{ label }}</span>
    <TrafficSummary loading aria-hidden="true" />
    <!-- Holds the place of the monthly share bar so the page does not shift when data arrives. -->
    <SkeletonBlock class="traffic-skeleton__share" aria-hidden="true" />
    <section v-for="section in 2" :key="section" class="traffic-skeleton__section" aria-hidden="true">
      <SkeletonBlock />
      <div class="traffic-skeleton__grid">
        <SkeletonBlock v-for="card in 2" :key="card" />
      </div>
    </section>
  </div>
</template>

<style scoped>
/* Its parts stand in the grid of the page, as those that come do. */
.traffic-skeleton {
  display: contents;
}

.traffic-skeleton__share {
  height: 124px;
  border-radius: var(--radius-md);
}

.traffic-skeleton__section {
  display: grid;
  gap: var(--space-3);
}

.traffic-skeleton__section > :first-child {
  width: 88px;
  height: 14px;
  margin-block: 8px;
}

.traffic-skeleton__grid {
  display: grid;
  gap: var(--space-3);
  grid-template-columns: repeat(auto-fill, minmax(min(320px, 100%), 420px));
}

.traffic-skeleton__grid > span {
  height: 319px;
}
</style>
