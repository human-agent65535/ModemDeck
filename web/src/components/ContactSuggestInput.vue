<script setup lang="ts">
import { computed, nextTick, ref, useId, watch } from 'vue'
import { useI18n } from 'vue-i18n'
import { Search } from '@lucide/vue'
import type { ContactIndexEntry, ContactIndexPhone } from '../api/types'
import { contactDetailResource, contactIndexResource, loadContactIndex, searchableContactIndex } from '../state/workspace'
import { phoneDestination } from '../utils/format'
import { searchesByName } from '../utils/communicationSearch'
import { dialSuggestions, type DialSuggestion } from '../utils/dialSearch'
import { isComposing } from '../utils/inputMethod'
import BaseAvatar from './BaseAvatar.vue'
import LoadFailure from './LoadFailure.vue'
import PopoverTransition from './PopoverTransition.vue'

type Suggestion = DialSuggestion<ContactIndexEntry, ContactIndexPhone>

const { t } = useI18n()
const props = withDefaults(
  defineProps<{
    modelValue: string
    placeholder?: string
    autofocus?: boolean
    invalid?: boolean
    describedBy?: string
    /** A dial pad field: digits also spell names with the letters on the keys. */
    spellsNames?: boolean
    /** `none` keeps the on-screen keyboard away while an app keypad does the typing. */
    inputMode?: 'text' | 'none'
    /** Keeps the list closed, for a caller that shows the best match its own way. */
    menuHidden?: boolean
  }>(),
  {
    placeholder: '',
    autofocus: false,
    invalid: false,
    describedBy: '',
    spellsNames: false,
    inputMode: 'text',
    menuHidden: false
  }
)

const emit = defineEmits<{
  'update:modelValue': [value: string]
  select: [suggestion: Suggestion]
  submit: []
  focus: [event: FocusEvent]
  blur: [event: FocusEvent]
}>()

const input = ref<HTMLInputElement | null>(null)
const focused = ref(false)
// Enter takes a typed number as it is; only a name needs its first match.
const activeIndex = ref(-1)
const inputId = `contact-suggest-${useId()}`
const listboxId = `${inputId}-listbox`
const resolvedPlaceholder = computed(() => props.placeholder || t('dialer.numberOrContact'))

const suggestions = computed<Suggestion[]>(() =>
  dialSuggestions(searchableContactIndex.value, props.modelValue, {
    spellsNames: props.spellsNames,
    minimumNumberDigits: props.spellsNames ? 3 : 1,
    limit: 6
  })
)

function contactPhone(suggestion: Suggestion) {
  return contactDetailResource(suggestion.contact.id)?.data?.phones.find(phone =>
    phoneDestination(phone) === phoneDestination(suggestion.phone) &&
    phone.number === suggestion.phone.number
  )
}

const showSuggestions = computed(
  () => focused.value && !props.menuHidden && suggestions.value.length > 0
)
const activeDescendant = computed(() =>
  showSuggestions.value && activeIndex.value >= 0
    ? `${listboxId}-option-${activeIndex.value}`
    : undefined
)

watch(
  () => props.autofocus,
  value => {
    if (value) void nextTick(() => input.value?.focus())
  },
  { immediate: true }
)

watch(
  suggestions,
  () => {
    activeIndex.value = searchesByName(props.modelValue) ? 0 : -1
  },
  { immediate: true }
)

function choose(suggestion: Suggestion): void {
  if (!suggestions.value.includes(suggestion)) return
  emit('update:modelValue', phoneDestination(suggestion.phone))
  emit('select', suggestion)
  focused.value = false
}

function onKeydown(event: KeyboardEvent): void {
  if (isComposing(event)) return
  if (event.key === 'Enter') {
    event.preventDefault()
    const suggestion = showSuggestions.value
      ? suggestions.value[activeIndex.value]
      : undefined
    if (suggestion) {
      choose(suggestion)
      return
    }
    emit('submit')
    return
  }
  if (!showSuggestions.value) return
  if (event.key === 'ArrowDown') {
    event.preventDefault()
    activeIndex.value = (activeIndex.value + 1) % suggestions.value.length
  } else if (event.key === 'ArrowUp') {
    event.preventDefault()
    activeIndex.value = (activeIndex.value > 0 ? activeIndex.value : suggestions.value.length) - 1
  } else if (event.key === 'Escape') {
    focused.value = false
  }
}

/**
 * Applies a keyboard choice at once: phones read `inputmode` only when a field gains focus,
 * and the change must happen inside the tap that asked for it.
 */
function refocus(mode: 'text' | 'none'): void {
  const field = input.value
  if (!field) return
  field.inputMode = mode
  field.blur()
  field.focus()
}

defineExpose({ refocus })

function onFocus(event: FocusEvent): void {
  focused.value = true
  if (contactIndexResource.status === 'idle') void loadContactIndex()
  emit('focus', event)
}

function onBlur(event: FocusEvent): void {
  emit('blur', event)
  // Choosing a suggestion happens on mousedown, which is prevented and so never
  // blurs the field: a blur always means the person left it.
  focused.value = false
}
</script>

<template>
  <div class="suggest-input">
    <div class="suggest-input__field">
      <Search :size="18" aria-hidden="true" />
      <input
        :id="inputId"
        ref="input"
        :value="modelValue"
        type="text"
        :inputmode="inputMode"
        enterkeyhint="go"
        autocapitalize="off"
        autocorrect="off"
        spellcheck="false"
        autocomplete="off"
        role="combobox"
        aria-autocomplete="list"
        aria-haspopup="listbox"
        :aria-expanded="showSuggestions"
        :aria-controls="listboxId"
        :aria-activedescendant="activeDescendant"
        :aria-invalid="invalid || undefined"
        :aria-describedby="describedBy || undefined"
        :placeholder="resolvedPlaceholder"
        @input="emit('update:modelValue', ($event.target as HTMLInputElement).value)"
        @focus="onFocus"
        @blur="onBlur"
        @keydown="onKeydown"
      />
    </div>
    <LoadFailure
      v-if="contactIndexResource.status === 'error' || contactIndexResource.status === 'forbidden'"
      :forbidden="contactIndexResource.status === 'forbidden'"
      @retry="loadContactIndex"
    >
      <small class="field-error" role="alert">
        {{ contactIndexResource.error || t('contacts.loadFailed') }}
      </small>
      <button class="secondary-button" type="button" @click="loadContactIndex()">
        {{ t('common.retry') }}
      </button>
    </LoadFailure>
    <PopoverTransition>
      <div v-if="showSuggestions" :id="listboxId" class="suggest-menu" role="listbox">
        <button
          v-for="(suggestion, index) in suggestions"
          :id="`${listboxId}-option-${index}`"
          :key="`${suggestion.contact.id}:${index}`"
          class="suggest-menu__item"
          :class="{ 'is-active': index === activeIndex }"
          type="button"
          role="option"
          :aria-selected="index === activeIndex"
          @mousedown.prevent="choose(suggestion)"
        >
          <BaseAvatar
            :name="suggestion.contact.display_name"
            :contact-id="suggestion.contact.id"
            size="small"
          />
          <span>
            <strong>{{ suggestion.contact.display_name }}</strong>
            <small>{{ contactPhone(suggestion)?.label || t('contacts.phone') }} · {{ suggestion.phone.number }}</small>
          </span>
          <small v-if="contactPhone(suggestion)?.primary">
            {{ t('contacts.primary') }}
          </small>
        </button>
      </div>
    </PopoverTransition>
  </div>
</template>

<style scoped>
.suggest-input__field input::placeholder {
  font-size: var(--text-md);
  font-weight: var(--weight-medium);
}
</style>
