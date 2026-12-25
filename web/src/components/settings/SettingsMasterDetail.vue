<script setup lang="ts">
import { Search } from '@lucide/vue'

withDefaults(
  defineProps<{
    label: string
    sidebarTitle?: string
    sidebarDescription?: string
    searchQuery: string
    searchPlaceholder: string
    detailOpen?: boolean
    detailKey?: string | number | null
  }>(),
  {
    sidebarTitle: '',
    sidebarDescription: '',
    detailOpen: false,
    detailKey: null
  }
)

const emit = defineEmits<{
  'update:searchQuery': [value: string]
}>()
</script>

<template>
  <section
    class="settings-master-detail mobile-drilldown"
    :class="{ 'is-detail-open': detailOpen }"
    :aria-label="label"
  >
    <aside
      class="settings-master-detail__sidebar mobile-drilldown__list"
      :aria-label="sidebarTitle || label"
    >
      <header class="settings-master-detail__sidebar-header">
        <span class="settings-master-detail__sidebar-copy">
          <strong>{{ sidebarTitle || label }}</strong>
          <small v-if="sidebarDescription">{{ sidebarDescription }}</small>
        </span>
        <slot name="sidebar-action" />
      </header>
      <div class="settings-master-detail__sidebar-toolbar">
        <label class="settings-master-detail__search">
          <Search :size="16" aria-hidden="true" />
          <span class="sr-only">{{ searchPlaceholder }}</span>
          <input
            :value="searchQuery"
            type="search"
            :placeholder="searchPlaceholder"
            @input="emit('update:searchQuery', ($event.target as HTMLInputElement).value)"
          />
        </label>
      </div>
      <div class="settings-master-detail__list">
        <slot name="sidebar" />
      </div>
    </aside>
    <div class="settings-master-detail__detail mobile-drilldown__detail">
      <div
        :key="detailKey == null ? 'settings-detail' : String(detailKey)"
        class="settings-master-detail__detail-content"
      >
        <slot />
      </div>
    </div>
  </section>
</template>

<style scoped>
.settings-master-detail {
  --settings-master-sidebar: clamp(240px, 25%, 280px);

  display: grid;
  width: 100%;
  height: 100%;
  min-width: 0;
  min-height: 0;
  overflow: hidden;
  grid-template-columns: var(--settings-master-sidebar) minmax(0, 1fr);
  background: var(--surface);
  container-type: inline-size;
}

.settings-master-detail__sidebar,
.settings-master-detail__detail {
  min-width: 0;
}

.settings-master-detail__sidebar {
  display: flex;
  min-height: 0;
  overflow: hidden;
  flex-direction: column;
  background: var(--surface-subtle);
  border-right: 1px solid var(--border);
}

.settings-master-detail__sidebar-header {
  display: flex;
  min-height: 64px;
  flex: 0 0 auto;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
  padding: 8px 12px;
  background: var(--surface);
  border-bottom: 1px solid var(--border);
}

.settings-master-detail__sidebar-copy {
  display: flex;
  min-width: 0;
  flex: 1;
  flex-direction: column;
  gap: 2px;
}

.settings-master-detail__sidebar-copy strong {
  overflow: hidden;
  color: var(--text);
  font-size: var(--text-base);
  font-weight: var(--weight-strong);
  text-overflow: ellipsis;
  white-space: nowrap;
}

.settings-master-detail__sidebar-copy small {
  overflow: hidden;
  color: var(--muted);
  font-size: var(--text-2xs);
  font-weight: var(--weight-medium);
  text-overflow: ellipsis;
  white-space: nowrap;
}

.settings-master-detail__sidebar-toolbar {
  flex: 0 0 auto;
}

.settings-master-detail__search {
  display: flex;
  height: 44px;
  align-items: center;
  gap: 7px;
  padding: 6px 10px;
  color: var(--muted);
  background: var(--surface);
  border-bottom: 1px solid var(--border);
}

.settings-master-detail__search input {
  width: 100%;
  min-width: 0;
  height: 32px;
  padding: 0;
  color: var(--text);
  font-size: var(--text-xs);
  background: transparent;
  border: 0;
  outline: 0;
}

.settings-master-detail__search:focus-within {
  color: var(--text);
}

.settings-master-detail__list {
  min-height: 0;
  flex: 1;
  overflow-y: auto;
  background: var(--surface-subtle);
}

.settings-master-detail__list :deep(.settings-resource-row) {
  width: 100%;
  min-height: 64px;
  text-align: left;
  background: var(--surface);
  border-bottom: 1px solid var(--border);
}

.settings-master-detail__list :deep(.settings-resource-row:hover) {
  background: var(--surface-hover);
}

.settings-master-detail__list :deep(.settings-resource-row.is-selected) {
  background: var(--surface-selected);
  box-shadow: inset 3px 0 0 var(--accent);
}

.settings-master-detail__detail {
  display: flex;
  min-height: 0;
  overflow: hidden;
  background: var(--surface);
}

.settings-master-detail__detail-content {
  min-width: 0;
  min-height: 0;
  flex: 1;
  padding: 0 24px var(--settings-page-end-gutter);
  overflow-y: auto;
  overscroll-behavior: contain;
}

/* The bar to save with stays at the very end, and nothing shows below it. */
.settings-master-detail__detail-content:has(.settings-form-actions) {
  padding-bottom: 0;
}

/* Beside a call there may be room for one of them only, as on a phone. */
@container (max-width: 420px) {
  .settings-master-detail {
    grid-template-columns: minmax(0, 1fr);
  }

  .settings-master-detail:not(.is-detail-open) > .settings-master-detail__detail,
  .settings-master-detail.is-detail-open > .settings-master-detail__sidebar {
    display: none;
  }
}

@media (max-width: 640px) {
  .settings-master-detail {
    min-height: 0;
    grid-template-columns: minmax(0, 1fr);
  }

  .settings-master-detail__sidebar {
    border-right: 0;
  }

  .settings-master-detail__detail-content {
    padding: 12px 16px
      max(var(--settings-page-end-gutter), env(safe-area-inset-bottom));
  }
}
</style>
