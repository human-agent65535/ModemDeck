<script setup lang="ts">
import { computed } from 'vue'
import type { MessageThread } from '../api/types'
import { openedByKey, threadDrafts } from '../state/messageDrafts'
import { lastOutgoing } from '../state/outgoingMessages'
import type { LineTagLine } from '../utils/lineIdentity'
import { formatRelativeDate } from '../utils/format'
import CommunicationAvatar from './CommunicationAvatar.vue'
import LineTag from './LineTag.vue'
import ListItemAvatarStatus from './ListItemAvatarStatus.vue'
import ListItemStatusRail from './ListItemStatusRail.vue'
import { useI18n } from 'vue-i18n'
import { Star } from '@lucide/vue'

const props = withDefaults(
  defineProps<{
    thread: MessageThread
    name: string
    peer: string
    contactId?: string
    contactBound?: boolean
    line: LineTagLine
    lineFallback?: string
    selected?: boolean
    showFavorite?: boolean
    favoriteInteractive?: boolean
  }>(),
  {
    contactBound: false,
    lineFallback: '',
    selected: false,
    showFavorite: true,
    favoriteInteractive: false
  }
)

const emit = defineEmits<{
  select: [threadKey: string]
  favorite: [thread: MessageThread]
}>()
const { t } = useI18n()
// The last message, which may still be on its way from this browser or could not be sent.
const outgoing = computed(() => lastOutgoing(props.thread))
const state = computed(() => {
  if (outgoing.value) return outgoing.value.state === 'sent' ? '' : outgoing.value.state
  return props.thread.last_delivery_status === 'failed' ? 'failed' : ''
})
// What is being written in the open conversation stands beside the list already.
const draft = computed(() =>
  props.selected || state.value ? '' : threadDrafts.get(props.thread.key)?.text.trim() || ''
)
const content = computed(() => draft.value || (outgoing.value?.input.content ?? props.thread.last_content))
const timestamp = computed(() => outgoing.value?.triedAt ?? props.thread.last_timestamp)

function open(byKey: boolean): void {
  openedByKey.value = byKey ? props.thread.key : ''
  emit('select', props.thread.key)
}
</script>

<template>
  <div
    class="list-item list-item--thread"
    :class="{
      'is-selected': selected,
      'is-unread': thread.unread_count > 0 || thread.marked_unread
    }"
    role="button"
    tabindex="0"
    :aria-current="selected ? 'true' : undefined"
    @click="open(false)"
    @keydown.enter.prevent="open(true)"
    @keydown.space.prevent="open(true)"
  >
    <ListItemAvatarStatus
      :unread-label="
        thread.unread_count > 0
          ? t('messages.unreadCount', { count: thread.unread_count })
          : thread.marked_unread
            ? t('messages.unread')
            : undefined
      "
    >
      <CommunicationAvatar
        channel="message"
        :name="name"
        :address="peer"
        :contact-id="contactId"
        :contact-bound="contactBound"
      />
    </ListItemAvatarStatus>
    <span class="list-item__content">
      <strong>{{ name }}</strong>
      <span class="message-thread-meta">
        <LineTag :line="line" :fallback="lineFallback" variant="dot" />
        <span v-if="state" class="message-thread-state" :class="`is-${state}`">
          {{ t(`messages.${state}`) }}
        </span>
        <small>
          <template v-if="draft"><span class="message-thread-draft">{{ t('messages.draft') }}</span>{{ ' ' }}</template
          >{{ content || t('messages.noText') }}
        </small>
      </span>
    </span>
    <ListItemStatusRail
      :date="formatRelativeDate(timestamp)"
      :date-time="timestamp"
    >
      <template #favorite>
        <button
          v-if="showFavorite && favoriteInteractive"
          class="message-thread-favorite"
          type="button"
          :class="{ 'is-active': thread.favorite }"
          :title="
            thread.favorite
              ? t('messages.unfavorite')
              : t('messages.favorite')
          "
          :aria-label="
            thread.favorite
              ? t('messages.unfavorite')
              : t('messages.favorite')
          "
          :aria-pressed="thread.favorite"
          @click.stop="emit('favorite', thread)"
        >
          <Star
            :size="15"
            :fill="thread.favorite ? 'currentColor' : 'none'"
            aria-hidden="true"
          />
        </button>
        <Star
          v-else-if="showFavorite && thread.favorite"
          class="message-thread-favorite-mark"
          :size="15"
          fill="currentColor"
          :aria-label="t('messages.favorite')"
        />
      </template>
    </ListItemStatusRail>
  </div>
</template>

<style scoped>
.message-thread-meta {
  display: flex;
  width: 100%;
  min-width: 0;
  align-items: center;
  gap: 6px;
  overflow: hidden;
}

.message-thread-state {
  flex: 0 0 auto;
  color: var(--warning-strong);
  font-size: var(--text-sm);
}

.message-thread-state.is-sending {
  color: var(--muted);
}

.message-thread-state.is-failed {
  color: var(--danger);
  font-weight: var(--weight-medium);
}

.message-thread-draft {
  color: var(--accent-strong);
  font-weight: var(--weight-medium);
}

.message-thread-meta small {
  min-width: 0;
  flex: 1 1 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.message-thread-favorite {
  display: inline-grid;
  width: 24px;
  height: 24px;
  place-items: center;
  color: var(--faint);
  background: transparent;
}

.message-thread-favorite:hover,
.message-thread-favorite.is-active,
.message-thread-favorite-mark {
  color: var(--favorite);
  background: transparent;
}

.message-thread-favorite-mark {
  flex: 0 0 auto;
}
</style>
