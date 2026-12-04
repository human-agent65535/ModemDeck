<script setup lang="ts">
import { computed, ref, watch } from 'vue'
import {
  AudioLines,
  CircleHelp,
  MessageSquareText,
  Phone,
  UserRound
} from '@lucide/vue'
import { initials } from '../utils/format'
import { useContactDetails } from '../composables/useContactDetails'

const props = withDefaults(
  defineProps<{
    name: string
    src?: string
    contactId?: string
    size?: 'small' | 'medium' | 'large'
    fallback?:
      | 'initials'
      | 'person'
      | 'service'
      | 'unknown'
      | 'call'
      | 'message'
      | 'recording'
    paletteKey?: string
  }>(),
  {
    src: '',
    size: 'medium',
    fallback: 'initials',
    paletteKey: ''
  }
)

const avatar = ref<HTMLElement>()
const visible = ref(false)
watch([avatar, () => Boolean(props.contactId) && !props.src], ([element, needsContact], _, cleanup) => {
  if (!element || !needsContact) return
  const observer = new IntersectionObserver(entries => {
    visible.value = entries.some(entry => entry.isIntersecting)
  })
  observer.observe(element)
  cleanup(() => observer.disconnect())
}, { flush: 'post' })
const details = useContactDetails(() => visible.value && !props.src ? props.contactId : undefined)
const imageSource = computed(() => props.src || details.value?.data?.avatar)

const palette = computed(() => {
  let hash = 0
  const source = props.paletteKey.trim() || props.name
  for (const char of source) hash = (hash * 31 + char.codePointAt(0)!) % 8
  return `avatar--palette-${hash}`
})
const fallbackIcon = computed(() => {
  if (props.fallback === 'person') return UserRound
  if (props.fallback === 'service') return MessageSquareText
  if (props.fallback === 'unknown') return CircleHelp
  if (props.fallback === 'call') return Phone
  if (props.fallback === 'message') return MessageSquareText
  if (props.fallback === 'recording') return AudioLines
  return undefined
})
const iconSize = computed(() => {
  if (props.size === 'large') return 30
  if (props.size === 'small') return 16
  return 20
})
const fallbackClass = computed(() =>
  imageSource.value ? '' : `avatar--fallback-${props.fallback}`
)
</script>

<template>
  <span
    ref="avatar"
    class="avatar"
    :class="[`avatar--${size}`, palette, fallbackClass]"
    aria-hidden="true"
  >
    <img v-if="imageSource" :src="imageSource" alt="" />
    <component
      :is="fallbackIcon"
      v-else-if="fallbackIcon"
      :size="iconSize"
      :stroke-width="1.8"
    />
    <template v-else>{{ initials(name) }}</template>
  </span>
</template>

<style scoped>
.avatar--fallback-unknown {
  color: var(--muted);
  background: var(--surface-hover);
  border-color: var(--border);
}
</style>
