<script lang="ts">
type Row = { selected: () => boolean; toggle: () => void }

// By their elements, because the rows between two others are those that stand between them on the page.
const rows = new WeakMap<Element, Row>()
let latest: Element | undefined
</script>

<script setup lang="ts">
import { onMounted, ref } from 'vue'
import SelectionCheckIndicator from './SelectionCheckIndicator.vue'

const props = defineProps<{
  active: boolean
  selected: boolean
  label: string
  arriving?: boolean
}>()

const emit = defineEmits<{
  toggle: []
}>()

const root = ref<HTMLElement>()
onMounted(() => {
  if (root.value) rows.set(root.value, { selected: () => props.selected, toggle: () => emit('toggle') })
})

function intercept(event: MouseEvent | KeyboardEvent): void {
  if (!props.active) return
  event.preventDefault()
  event.stopPropagation()
  if (!event.shiftKey || !selectRange()) emit('toggle')
  latest = root.value
}

function interceptKey(event: KeyboardEvent): void {
  if (event.key === 'Enter' || event.key === ' ') intercept(event)
}

/** Selects every row from the latest one up to this one, as long as that one is still selected. */
function selectRange(): boolean {
  const siblings = Array.from(root.value?.parentElement?.children ?? [])
  const from = siblings.findIndex(sibling => sibling === latest && rows.get(sibling)?.selected())
  if (from < 0) return false
  const to = siblings.findIndex(sibling => sibling === root.value)
  for (const sibling of siblings.slice(Math.min(from, to), Math.max(from, to) + 1)) {
    const row = rows.get(sibling)
    if (row && !row.selected()) row.toggle()
  }
  return true
}
</script>

<template>
  <div
    ref="root"
    class="selectable-list-row"
    :class="{
      'is-selecting': active,
      'is-checked': selected,
      'is-arriving': arriving
    }"
    @click.capture="intercept"
    @keydown.capture="interceptKey"
  >
    <SelectionCheckIndicator
      v-if="active"
      class="selectable-list-row__check"
      role="checkbox"
      :checked="selected"
      :aria-checked="selected"
      :aria-label="label"
    />
    <slot />
  </div>
</template>

<style scoped>
.selectable-list-row {
  position: relative;
  min-width: 0;
}

.selectable-list-row.is-arriving {
  animation: list-row-arrival var(--motion-slow) var(--ease-standard) both;
}

.selectable-list-row.is-arriving::after {
  position: absolute;
  z-index: 5;
  inset: 0;
  background: var(--accent-soft);
  box-shadow: inset 3px 0 var(--accent);
  content: '';
  pointer-events: none;
  animation: list-row-arrival-highlight var(--motion-slow) var(--ease-standard) both;
}

@keyframes list-row-arrival {
  from {
    opacity: 0;
    transform: translateY(var(--space-2));
  }
}

@keyframes list-row-arrival-highlight {
  from {
    opacity: 0.72;
  }

  to {
    opacity: 0;
  }
}

.selectable-list-row__check {
  position: absolute;
  z-index: 4;
  top: 50%;
  left: 14px;
  pointer-events: none;
  transform: translateY(-50%);
}

/* A click with Shift would mark the text in between as well. */
.selectable-list-row.is-selecting {
  -webkit-user-select: none;
  user-select: none;
}

.selectable-list-row.is-selecting :deep(.list-item) {
  padding-left: 50px;
  cursor: pointer;
}

.selectable-list-row.is-selecting :deep(.list-item.is-selected)::before {
  display: none;
}

@media (prefers-reduced-motion: reduce) {
  .selectable-list-row.is-arriving,
  .selectable-list-row.is-arriving::after {
    animation: none;
  }

  .selectable-list-row.is-arriving::after {
    display: none;
  }
}
</style>
