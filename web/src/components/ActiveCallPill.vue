<script setup lang="ts">
import { computed, onBeforeUnmount, onMounted, ref } from 'vue'
import { useI18n } from 'vue-i18n'
import { Mic, MicOff, PhoneIncoming, PhoneOff } from '@lucide/vue'
import { callState, isLiveCallSession } from '../state/call'
import { callMediaControllable, callMediaState, toggleCallMute } from '../state/callMedia'
import { hangUpPresentedCall, presentedCallSession } from '../state/callTestRuntime'
import { callRecordingState } from '../state/recording'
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
const controlled = computed(() => {
  const call = presentedCallSession.value
  return Boolean(call && isLiveCallSession(call) && call.control_state === 'owned')
})
const recording = computed(() =>
  callRecordingState.callID === presentedCallSession.value?.id &&
  callRecordingState.recordingStatus === 'recording'
)
const label = computed(() =>
  [
    t(props.ringing ? 'shell.openIncomingCall' : 'shell.returnToCall'),
    peer.value,
    status.value,
    recording.value && t('calls.recordingActive')
  ].filter(Boolean).join(' · ')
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
    <div class="active-call-pill" :class="{ 'is-ringing': ringing }" @mousedown.prevent>
      <button
        class="active-call-pill__open"
        type="button"
        :title="label"
        :aria-label="label"
        @click="showCallSurface()"
      >
        <template v-if="ringing">
          <PhoneIncoming :size="16" aria-hidden="true" />
          <span class="active-call-pill__status">{{ status }}</span>
          <span aria-hidden="true">·</span>
          <span class="active-call-pill__peer">{{ peer }}</span>
        </template>
        <template v-else>
          <span
            class="active-call-pill__dot"
            :class="{ 'is-recording': recording }"
            aria-hidden="true"
          />
          <span class="active-call-pill__peer">{{ peer }}</span>
          <span class="active-call-pill__status">{{ status }}</span>
        </template>
      </button>
      <template v-if="controlled">
        <button
          class="active-call-pill__control"
          :class="{ 'is-active': callMediaState.muted }"
          type="button"
          :title="callMediaState.muted ? t('calls.unmute') : t('calls.mute')"
          :aria-label="t('calls.muteMicrophone')"
          :aria-pressed="callMediaState.muted"
          :disabled="!callMediaControllable"
          @click="toggleCallMute"
        >
          <component :is="callMediaState.muted ? MicOff : Mic" :size="16" />
        </button>
        <button
          class="active-call-pill__control active-call-pill__control--end"
          type="button"
          :title="t('calls.hangup')"
          :aria-label="t('calls.hangup')"
          :disabled="callState.busy && callState.pendingAction !== 'dial'"
          @click="hangUpPresentedCall"
        >
          <PhoneOff :size="16" />
        </button>
      </template>
    </div>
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
  gap: var(--space-2);
  padding-right: 3px;
  color: var(--success);
  font-size: var(--text-sm);
  font-weight: var(--weight-medium);
  background: var(--success-soft);
  border: 1px solid var(--success-border-strong);
  border-radius: var(--radius-pill);
}

.active-call-pill.is-ringing {
  color: var(--accent-strong);
  background: var(--accent-soft);
  border-color: var(--accent-border-strong);
}

.active-call-pill__open {
  display: flex;
  min-width: 0;
  height: 100%;
  flex: 1;
  align-items: center;
  justify-content: center;
  gap: var(--space-2);
  padding: 0 var(--space-2) 0 var(--space-3);
  border-radius: inherit;
}

.active-call-pill__open:hover {
  background: color-mix(in srgb, transparent 70%, var(--success-border));
}

.active-call-pill__open > svg,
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

/* The sign for recording: a dot in a ring. */
.active-call-pill__dot.is-recording {
  margin: 4px;
  background: var(--danger);
  box-shadow: 0 0 0 2px var(--success-soft), 0 0 0 4px var(--danger);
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

.active-call-pill__control {
  position: relative;
  display: grid;
  width: calc(var(--call-pill-height) - 8px);
  height: calc(var(--call-pill-height) - 8px);
  flex: 0 0 auto;
  place-items: center;
  color: var(--text);
  border-radius: 50%;
}

/* A finger gets all of the height, and half of the space between the two. */
.active-call-pill__control::before {
  position: absolute;
  inset: -4px;
  content: "";
}

.active-call-pill__control:not(.is-active):hover:not(:disabled) {
  background: var(--control-muted);
}

.active-call-pill__control.is-active {
  color: var(--surface);
  background: var(--text);
}

.active-call-pill__control--end,
.active-call-pill__control--end:not(.is-active):hover:not(:disabled) {
  color: #fff;
  background: var(--call-end);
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
