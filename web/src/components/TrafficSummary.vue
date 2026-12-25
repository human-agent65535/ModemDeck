<script setup lang="ts">
import { CalendarDays, ChartNoAxesCombined, RadioTower, Waypoints } from '@lucide/vue'
import { useI18n } from 'vue-i18n'
import { formatBytes } from '../utils/format'
import PendingNumber from './skeletons/PendingNumber.vue'

const { t } = useI18n()
withDefaults(
  defineProps<{
    loading?: boolean
    todayBytes?: number
    monthBytes?: number
    connectedLines?: number
    totalLines?: number
    runningProxies?: number
    totalProxies?: number
  }>(),
  {
    todayBytes: 0,
    monthBytes: 0,
    connectedLines: 0,
    totalLines: 0,
    runningProxies: 0,
    totalProxies: 0
  }
)
</script>

<template>
  <section class="traffic-summary" :aria-label="t('traffic.overview')">
    <div class="traffic-summary__grid">
      <div>
        <span class="traffic-summary__icon"><ChartNoAxesCombined :size="19" /></span>
        <span>
          <small>{{ t('traffic.todayTraffic') }}</small>
          <strong><PendingNumber :loading="loading">{{ formatBytes(todayBytes) }}</PendingNumber></strong>
        </span>
      </div>
      <div>
        <span class="traffic-summary__icon is-blue"><CalendarDays :size="19" /></span>
        <span>
          <small>{{ t('traffic.monthTraffic') }}</small>
          <strong><PendingNumber :loading="loading">{{ formatBytes(monthBytes) }}</PendingNumber></strong>
        </span>
      </div>
      <div>
        <span class="traffic-summary__icon is-green"><RadioTower :size="19" /></span>
        <span>
          <small>{{ t('traffic.connectedLines') }}</small>
          <strong><PendingNumber :loading="loading">{{ connectedLines }} / {{ totalLines }}</PendingNumber></strong>
        </span>
      </div>
      <div>
        <span class="traffic-summary__icon is-rose"><Waypoints :size="19" /></span>
        <span>
          <small>{{ t('traffic.runningProxies') }}</small>
          <strong><PendingNumber :loading="loading">{{ runningProxies }} / {{ totalProxies }}</PendingNumber></strong>
        </span>
      </div>
    </div>
  </section>
</template>

<style scoped>
.traffic-summary {
  overflow: hidden;
  background: var(--border);
  border: 1px solid var(--border);
  border-radius: var(--radius-sm);
  container-type: inline-size;
}

/* The lines between the cells are the background showing through. */
.traffic-summary__grid {
  display: grid;
  grid-template-columns: repeat(4, minmax(0, 1fr));
  gap: 1px;
}

.traffic-summary__grid > div {
  display: flex;
  min-width: 0;
  min-height: 82px;
  align-items: center;
  gap: var(--space-3);
  padding: 14px 18px;
  background: var(--surface);
}

.traffic-summary__icon {
  display: inline-grid;
  width: var(--icon-tile-size);
  height: var(--icon-tile-size);
  flex: 0 0 var(--icon-tile-size);
  place-items: center;
  color: var(--warning-strong);
  background: var(--warning-soft);
  border-radius: var(--radius-sm);
}

.traffic-summary__icon.is-blue {
  color: var(--blue);
  background: var(--blue-soft);
}

.traffic-summary__icon.is-green {
  color: var(--accent-strong);
  background: var(--accent-soft);
}

.traffic-summary__icon.is-rose {
  color: var(--danger-strong);
  background: var(--danger-soft);
}

.traffic-summary small,
.traffic-summary strong {
  display: block;
}

.traffic-summary small {
  margin-bottom: 3px;
  color: var(--muted);
  font-size: var(--text-2xs);
}

.traffic-summary strong {
  font-size: var(--text-lg);
  font-variant-numeric: tabular-nums;
  white-space: nowrap;
}

@container (max-width: 720px) {
  .traffic-summary__grid {
    grid-template-columns: repeat(2, minmax(0, 1fr));
  }
}

@container (max-width: 440px) {
  .traffic-summary__grid > div {
    min-height: 72px;
    gap: 9px;
    padding: 11px;
  }

  .traffic-summary__icon {
    width: 32px;
    height: 32px;
    flex-basis: 32px;
  }
}

@container (max-width: 280px) {
  .traffic-summary__grid {
    grid-template-columns: minmax(0, 1fr);
  }
}
</style>
