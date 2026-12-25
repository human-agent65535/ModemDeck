<script setup lang="ts">
import { computed } from 'vue'
import { useI18n } from 'vue-i18n'
import {
  AudioLines,
  PhoneIncoming,
  PhoneMissed,
  PhoneOutgoing,
  Star
} from '@lucide/vue'
import { hasUnreadCall, isFavoriteRow, type CallRow } from '../utils/callRows'
import type { LineTagLine } from '../utils/lineIdentity'
import { callOutcomeLabel, callScreenedByDoNotDisturb, formatRelativeDate } from '../utils/format'
import CommunicationAvatar from './CommunicationAvatar.vue'
import LineTag from './LineTag.vue'
import ListItemAvatarStatus from './ListItemAvatarStatus.vue'
import ListItemStatusRail from './ListItemStatusRail.vue'

const props = withDefaults(
  defineProps<{
    calls: CallRow
    name: string
    number: string
    contactId?: string
    contactBound?: boolean
    line: LineTagLine
    lineFallback?: string
    selected?: boolean
  }>(),
  {
    contactBound: false,
    lineFallback: '',
    selected: false
  }
)

const emit = defineEmits<{
  select: []
}>()
const { t } = useI18n()

const call = computed(() => props.calls[0])
const count = computed(() => (props.calls.length > 1 ? `(${props.calls.length})` : ''))
const unread = computed(() => hasUnreadCall(props.calls))
const directionLabel = computed(() => callOutcomeLabel(call.value))
const showNumber = computed(
  () =>
    Boolean(props.number.trim()) &&
    props.number.trim().toLocaleLowerCase() !== props.name.trim().toLocaleLowerCase()
)
</script>

<template>
  <button
    class="list-item call-list-item"
    :class="{
      'is-selected': selected,
      'is-missed': call.missed,
      'is-unread': unread
    }"
    type="button"
    :aria-current="selected ? 'true' : undefined"
    :aria-label="
      t(unread ? 'calls.viewUnreadDetails' : 'calls.viewDetails', {
        name: `${name} ${count}`.trim()
      })
    "
    @click="emit('select')"
  >
    <ListItemAvatarStatus
      class="call-list-item__avatar"
      :unread-label="unread ? t('calls.unreadMissed') : undefined"
    >
      <CommunicationAvatar
        channel="call"
        :name="name"
        :address="number"
        :contact-id="contactId"
        :contact-bound="contactBound"
      />
    </ListItemAvatarStatus>
    <span class="list-item__content">
      <span class="call-list-item__identity">
        <strong>{{ name }}</strong>
        <strong v-if="count" class="call-list-item__count">{{ count }}</strong>
      </span>
      <span class="call-list-item__meta">
        <LineTag :line="line" :fallback="lineFallback" variant="dot" />
        <!-- Direction reads at a glance, as the arrows in iOS and Android call logs. -->
        <PhoneMissed
          v-if="call.missed || callScreenedByDoNotDisturb(call)"
          class="call-list-item__direction"
          :size="13"
          aria-hidden="true"
        />
        <PhoneIncoming
          v-else-if="call.direction === 'incoming'"
          class="call-list-item__direction"
          :size="13"
          aria-hidden="true"
        />
        <PhoneOutgoing v-else class="call-list-item__direction" :size="13" aria-hidden="true" />
        <small>
          {{ directionLabel }}<template v-if="showNumber"> · {{ number }}</template>
        </small>
      </span>
    </span>
    <ListItemStatusRail
      :date="formatRelativeDate(call.started_at)"
      :date-time="call.started_at"
    >
      <span
        v-if="calls.some(({ has_recordings }) => has_recordings)"
        class="call-list-item__recording"
        role="img"
        :aria-label="t('calls.hasRecording')"
        :title="t('calls.hasRecording')"
      >
        <AudioLines :size="15" aria-hidden="true" />
      </span>
      <template #favorite>
        <Star
          v-if="isFavoriteRow(calls)"
          class="call-list-item__favorite"
          :size="15"
          fill="currentColor"
          :aria-label="t('common.favorite')"
        />
      </template>
    </ListItemStatusRail>
  </button>
</template>

<style scoped>
.call-list-item__meta {
  display: flex;
  width: 100%;
  min-width: 0;
  align-items: center;
  gap: 6px;
  overflow: hidden;
}

.call-list-item__direction {
  flex: 0 0 auto;
  color: var(--muted);
}

.call-list-item.is-missed .call-list-item__direction {
  color: var(--danger);
}

.call-list-item__meta small {
  min-width: 0;
  flex: 1 1 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.call-list-item__identity {
  display: flex;
  min-width: 0;
  align-items: center;
  gap: 6px;
}

.call-list-item__identity strong {
  min-width: 0;
}

.call-list-item .call-list-item__count {
  flex: 0 0 auto;
}

.call-list-item__favorite {
  flex: 0 0 auto;
  color: var(--favorite);
}

.call-list-item__recording {
  display: inline-grid;
  width: 18px;
  height: 18px;
  flex: 0 0 18px;
  place-items: center;
  color: var(--accent-strong);
  background: transparent;
}
</style>
