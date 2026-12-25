<script setup lang="ts">
import { computed, onBeforeUnmount, onMounted, ref } from 'vue'
import { useI18n } from 'vue-i18n'
import { MicOff, PhoneIncoming } from '@lucide/vue'
import { callMediaState } from '../state/callMedia'
import { presentedCallSession } from '../state/callTestRuntime'
import { showCallSurface } from '../state/ui'
import { communicationPeerName, CONTACT_NAME_FIRST } from '../state/workspace'
import { formatCallElapsed } from '../utils/format'

// A minimized call stays in sight on every page, like Meet's or Slack's call pill.
const props = defineProps<{ ringing: boolean }>()
const { t } = useI18n()
const now = ref(Date.now())
let timer: number | undefined

const peer = computed(() => {
  const call = presentedCallSession.value
  if (!call) return ''
  return communicationPeerName(
    { number: call.remote_number, lineID: call.line_id, recordName: call.display_name },
    CONTACT_NAME_FIRST
  ) || t('calls.unknownNumber')
})
const status = computed(() => {
  if (props.ringing) return t('calls.incoming')
  const call = presentedCallSession.value
  if (call?.active_at) return formatCallElapsed(call.active_at, now.value)
  switch (call?.phase) {
    case 'dialing': return t('calls.dialing')
    case 'ringing-out': return t('calls.waitingAnswer')
    case 'ended': return t('calls.ended')
    case 'failed': return t('calls.failed')
    default: return t('calls.connectingCall')
  }
})
const label = computed(() =>
  [t(props.ringing ? 'shell.openIncomingCall' : 'shell.returnToCall'), peer.value, status.value].join(' · ')
)

onMounted(() => {
  timer = window.setInterval(() => {
    now.value = Date.now()
  }, 1000)
})
onBeforeUnmount(() => window.clearInterval(timer))
</script>

<template>
  <Teleport to="body">
    <button
      class="active-call-pill"
      :class="{ 'is-ringing': ringing }"
      type="button"
      :title="label"
      :aria-label="label"
      @mousedown.prevent
      @click="showCallSurface()"
    >
      <template v-if="ringing">
        <PhoneIncoming :size="16" aria-hidden="true" />
        <span class="active-call-pill__status">{{ status }}</span>
        <span aria-hidden="true">·</span>
        <span class="active-call-pill__peer">{{ peer }}</span>
      </template>
      <template v-else>
        <span class="active-call-pill__dot" aria-hidden="true" />
        <span class="active-call-pill__peer">{{ peer }}</span>
        <span class="active-call-pill__status">{{ status }}</span>
        <MicOff
          v-if="callMediaState.muted"
          class="active-call-pill__muted"
          :size="15"
          aria-hidden="true"
        />
      </template>
    </button>
  </Teleport>
</template>

<style scoped>
/* It lies over the header, which leaves its place free (see --call-pill-room). */
.active-call-pill {
  position: fixed;
  z-index: var(--layer-call);
  top: calc((var(--header-height) - var(--call-pill-height)) / 2);
  right: var(--shell-header-inset);
  display: flex;
  width: var(--call-pill-width);
  height: var(--call-pill-height);
  align-items: center;
  justify-content: center;
  gap: var(--space-2);
  padding: 0 var(--space-3);
  color: var(--success);
  font-size: var(--text-sm);
  font-weight: var(--weight-medium);
  background: var(--success-soft);
  border: 1px solid var(--success-border-strong);
  border-radius: var(--radius-pill);
  transition: background var(--motion-fast) var(--ease-standard);
}

.active-call-pill:hover {
  background: color-mix(in srgb, var(--success-soft) 70%, var(--success-border));
}

.active-call-pill.is-ringing {
  color: var(--accent-strong);
  background: var(--accent-soft);
  border-color: var(--accent-border-strong);
}

.active-call-pill > svg,
.active-call-pill__dot {
  flex: 0 0 auto;
}

.active-call-pill__dot {
  width: 8px;
  height: 8px;
  background: currentColor;
  border-radius: 50%;
  animation: active-call-pulse 1.6s var(--ease-standard) infinite;
}

.active-call-pill__peer,
.active-call-pill__status {
  min-width: 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.active-call-pill__peer {
  color: var(--text);
  font-weight: var(--weight-strong);
}

.active-call-pill__status {
  flex-shrink: 0;
  font-variant-numeric: tabular-nums;
}

/* Who is calling says more than the words before it. */
.is-ringing .active-call-pill__status {
  flex-shrink: 100;
}

.active-call-pill__muted {
  color: var(--muted);
}

@media (max-width: 640px) {
  .active-call-pill {
    top: calc(6px + env(safe-area-inset-top));
    left: var(--shell-header-inset);
    width: auto;
  }
}

@keyframes active-call-pulse {
  50% {
    opacity: 0.35;
  }
}

@media (prefers-reduced-motion: reduce) {
  .active-call-pill__dot {
    animation: none;
  }
}
</style>
