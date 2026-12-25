<script setup lang="ts">
withDefaults(
  defineProps<{
    title: string
    count?: number | string
    /** The list has more than those that were counted. */
    more?: boolean
    compactMode?: 'default' | 'hidden' | 'floating-action'
  }>(),
  {
    compactMode: 'default'
  }
)
</script>

<template>
  <header
    class="workspace-list-header"
    :class="`workspace-list-header--compact-${compactMode}`"
  >
    <div class="workspace-list-header__title">
      <h1>{{ title }}</h1>
      <span v-if="count !== undefined">{{ count }}{{ more ? '+' : '' }}</span>
    </div>
    <slot name="actions" />
  </header>
</template>

<style scoped>
.workspace-list-header {
  display: flex;
  min-height: 60px;
  flex: 0 0 60px;
  align-items: center;
  gap: var(--detail-action-gap);
  padding: 0 20px;
  container-type: inline-size;
}

.workspace-list-header h1 {
  font-size: var(--text-title);
  line-height: 1.2;
}

.workspace-list-header__title {
  display: flex;
  align-items: baseline;
  gap: 9px;
  margin-right: auto;
}

.workspace-list-header__title span {
  color: var(--faint);
  font-size: var(--text-xs);
}

@media (max-width: 640px) {
  .workspace-list-header.workspace-list-header--compact-hidden {
    display: none;
  }

  .workspace-list-header.workspace-list-header--compact-floating-action {
    min-height: 0;
    flex-basis: 0;
    padding: 0;
    border: 0;
  }

  .workspace-list-header--compact-floating-action .workspace-list-header__title {
    display: none;
  }
}
</style>
