<script setup lang="ts">
import { computed } from 'vue'
import type { MessageLink } from '../api/types'

const props = defineProps<{ content: string; links?: MessageLink[] }>()
const emit = defineEmits<{ link: [link: MessageLink] }>()

/** The text in pieces, those of the links apart: each stands in it after the one before. */
const parts = computed(() => {
  const found: { text: string; link?: MessageLink }[] = []
  let end = 0
  for (const link of props.links ?? []) {
    const start = props.content.indexOf(link.text, end)
    if (start < 0) continue
    found.push({ text: props.content.slice(end, start) }, { text: link.text, link })
    end = start + link.text.length
  }
  return [...found, { text: props.content.slice(end) }]
})

function choose(link: MessageLink): void {
  // The end of marking a part of it with the mouse is no click on it.
  if (document.getSelection()?.isCollapsed !== false) emit('link', link)
}
</script>

<template>
  <template v-for="(part, index) in parts" :key="index">
    <!-- No link of the browser, which would open or preview it before the address was seen. -->
    <span
      v-if="part.link"
      class="message-link"
      role="link"
      tabindex="0"
      @click="choose(part.link)"
      @keydown.enter="emit('link', part.link)"
    >{{ part.text }}</span>
    <template v-else>{{ part.text }}</template>
  </template>
</template>

<style scoped>
.message-link {
  color: var(--message-link, inherit);
  text-decoration: underline;
  text-underline-offset: 2px;
  cursor: pointer;
  border-radius: var(--radius-xs);
}

.message-link:focus-visible {
  outline: 2px solid currentColor;
  outline-offset: 1px;
}
</style>
