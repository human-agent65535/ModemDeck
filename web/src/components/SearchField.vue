<script setup lang="ts">
import { computed, ref } from 'vue'
import { useI18n } from 'vue-i18n'
import { Search, X } from '@lucide/vue'

// What a caller adds, such as listeners and roles, belongs to the field itself.
defineOptions({ inheritAttrs: false })

const { t } = useI18n()
const props = withDefaults(
  defineProps<{
    modelValue: string
    placeholder?: string
    label?: string
    /** Keyboard shortcut shown while empty. */
    shortcut?: string
  }>(),
  {
    placeholder: '',
    label: '',
    shortcut: ''
  }
)
const resolvedPlaceholder = computed(() => props.placeholder || t('common.search'))
const resolvedLabel = computed(() => props.label || t('common.search'))

const emit = defineEmits<{
  'update:modelValue': [value: string]
}>()
const field = ref<HTMLInputElement | null>(null)

// The button goes with the text, and would take the focus along.
function clear(): void {
  emit('update:modelValue', '')
  field.value?.focus()
}
</script>

<template>
  <label class="search-field">
    <Search :size="18" aria-hidden="true" />
    <input
      ref="field"
      :value="modelValue"
      type="search"
      :placeholder="resolvedPlaceholder"
      :aria-label="resolvedLabel"
      v-bind="$attrs"
      @input="emit('update:modelValue', ($event.target as HTMLInputElement).value)"
    />
    <kbd v-if="shortcut && !modelValue" class="search-field__shortcut" aria-hidden="true">
      {{ shortcut }}
    </kbd>
    <button
      v-if="modelValue"
      class="icon-button icon-button--quiet"
      type="button"
      :title="t('common.clear')"
      :aria-label="t('common.clearSearch')"
      @click="clear"
    >
      <X :size="16" />
    </button>
  </label>
</template>
