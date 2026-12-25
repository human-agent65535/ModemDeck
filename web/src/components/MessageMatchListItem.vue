<script setup lang="ts">
import type { MessageMatch } from '../api/types'
import type { LineTagLine } from '../utils/lineIdentity'
import { formatRelativeDate } from '../utils/format'
import CommunicationAvatar from './CommunicationAvatar.vue'
import LineTag from './LineTag.vue'
import ListItemAvatarStatus from './ListItemAvatarStatus.vue'
import ListItemStatusRail from './ListItemStatusRail.vue'
import MatchText from './MatchText.vue'

defineProps<{
  message: MessageMatch
  name: string
  peer: string
  contactId?: string
  line: LineTagLine
  lineFallback: string
  selected: boolean
}>()
const emit = defineEmits<{ select: [] }>()
</script>

<template>
  <button
    class="list-item message-match"
    :class="{ 'is-selected': selected }"
    type="button"
    :aria-current="selected ? 'true' : undefined"
    @click="emit('select')"
  >
    <ListItemAvatarStatus>
      <CommunicationAvatar
        channel="message"
        :name="name"
        :address="peer"
        :contact-id="contactId"
        :contact-bound="Boolean(contactId)"
      />
    </ListItemAvatarStatus>
    <span class="list-item__content">
      <strong>{{ name }}</strong>
      <span class="message-match__meta">
        <LineTag :line="line" :fallback="lineFallback" variant="dot" />
        <small><MatchText :match="message.match" /></small>
      </span>
    </span>
    <ListItemStatusRail :date="formatRelativeDate(message.timestamp)" :date-time="message.timestamp" />
  </button>
</template>

<style scoped>
.message-match__meta {
  display: flex;
  min-width: 0;
  align-items: center;
  gap: 6px;
}

.message-match__meta small {
  min-width: 0;
  flex: 1 1 0;
}
</style>
