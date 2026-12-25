<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, onMounted, ref, watch } from 'vue'
import { useI18n } from 'vue-i18n'
import {
  AlertTriangle,
  Circle,
  CircleDot,
  Grip,
  Headphones,
  LoaderCircle,
  MicOff,
  PhoneCall,
  PhoneOff,
  UserPlus,
  X
} from '@lucide/vue'
import {
  answerCall as answerRealCall,
  callState,
  declineOtherCall,
  dismissCall as dismissRealCall,
  isLiveCallSession,
  rejectCall as rejectRealCall,
  retryActiveCallMedia,
  sendDTMF,
  showActiveCallForLine
} from '../state/call'
import {
  callMediaControllable,
  callMediaState,
  moveCallAudioHere,
  resumeCallAudio,
  toggleCallMute
} from '../state/callMedia'
import { callRecordingState, setCallRecordingEnabled } from '../state/recording'
import type { CallSession } from '../api/types'
import { playDTMFTone } from '../state/dtmfAudio'
import {
  bootstrapResource,
  communicationPeerName,
  contactEditingAvailable,
  contactForNumber,
  contactIndexResource,
  contactPhoneRegion,
  displayPhoneNumber,
  isSavedContactNumber,
  lineForKey,
  lineName,
  lineSupports,
  CONTACT_NAME_FIRST
} from '../state/workspace'
import { knownCallBearerLabel } from '../callBearer'
import { isContactPhoneCandidate } from '../utils/communicationAddress'
import { serverCodeMessage } from '../utils/errorMessage'
import { formatCallElapsed } from '../utils/format'
import { editableTarget } from '../utils/inputMethod'
import { lineTone } from '../utils/lineTone'
import { phoneKeypad } from '../utils/phoneKeypad'
import AudioDeviceControls from './AudioDeviceControls.vue'
import CommunicationAvatar from './CommunicationAvatar.vue'
import CallTestFeedback from './CallTestFeedback.vue'
import {
  answerCallTest,
  callTestSession,
  callTestState,
  callTestStatusLabel,
  dismissCallTest,
  hangUpPresentedCall,
  stopCallTest
} from '../state/callTestRuntime'

const props = defineProps<{ session: CallSession }>()
const emit = defineEmits<{ saveCaller: [] }>()
const { t } = useI18n()
const now = ref(Date.now())
const dtmfOpen = ref(false)
const devicesOpen = ref(false)
const dtmfDisplay = ref<HTMLOutputElement>()
const answerButton = ref<HTMLButtonElement>()
const incomingAnnouncement = ref('')
let timer: number | undefined

const session = computed(() => props.session)
const isTestCall = computed(() => callTestSession.value?.id === session.value.id)
const owned = computed(() => isTestCall.value ? session.value?.control_state === 'owned' : callState.owned)
const busy = computed(() => !isTestCall.value && callState.busy)
const answerCall = () => isTestCall.value ? answerCallTest() : answerRealCall()
const rejectCall = () => isTestCall.value ? stopCallTest() : rejectRealCall()
const dismissCall = () => isTestCall.value ? dismissCallTest() : dismissRealCall()
const dtmfDigits = computed(() => callState.dtmfDigits)
const line = computed(() => (session.value ? lineForKey(session.value.line_id) : undefined))
const contact = computed(() =>
  session.value
    ? contactForNumber(session.value.remote_number, contactPhoneRegion(session.value.line_id))
    : undefined
)
const presentedNumber = computed(() =>
  session.value
    ? displayPhoneNumber(session.value.remote_number, session.value.line_id)
    : ''
)
const contactName = computed(() =>
  (session.value ? callPeerName(session.value) : '') || t('calls.unknownNumber')
)
const contactNumber = computed(() => {
  const number = presentedNumber.value
  return number && number !== contactName.value ? number : ''
})
const canSaveCaller = computed(() => {
  const { remote_number: number, line_id: lineID } = session.value
  return (
    !isTestCall.value &&
    owned.value &&
    contactEditingAvailable &&
    contactIndexResource.status === 'ready' &&
    isContactPhoneCandidate(number) &&
    !isSavedContactNumber(number, contactPhoneRegion(lineID))
  )
})
const lineLabel = computed(() => (session.value.line_id ? lineName(session.value.line_id) : ''))
const lineDot = computed(() => (line.value ? lineTone(line.value).dot : ''))
const phaseLabel = computed(() => {
  if (isTestCall.value && session.value.phase === 'active') return callTestStatusLabel.value
  if (!isTestCall.value) {
    if (callState.pendingAction === 'dial') return t('runtime.dialPreparing')
    if (callState.pendingAction === 'hangup' || callState.pendingAction === 'reject') return t('calls.ending')
    if (callState.endReason) return t(`calls.${callState.endReason}`)
  }
  const labels = {
    unknown: t('calls.phaseUnknown'),
    dialing: t('calls.dialing'),
    'ringing-out': t('calls.waitingAnswer'),
    ringing:
      session.value?.direction === 'incoming'
        ? session.value.control_state === 'owned'
          ? t('calls.connectingCall')
          : t('calls.incoming')
        : t('calls.waitingAnswer'),
    connecting: t('calls.connectingCall'),
    active: t('calls.inCall'),
    ending: t('calls.ending'),
    ended: t('calls.ended'),
    failed: t('calls.failed')
  }
  return session.value ? labels[session.value.phase] : ''
})
function callClock(call: CallSession | undefined): string {
  const start = call?.active_at
  if (!start) return ''
  return formatCallElapsed(start, call?.ended_at ? Date.parse(call.ended_at) : now.value)
}
const duration = computed(() => callClock(session.value))
const incoming = computed(
  () =>
    session.value?.direction === 'incoming' &&
    (session.value.phase === 'ringing' || callState.pendingAction === 'reject') &&
    session.value.control_state === 'available'
)
const terminal = computed(
  () => session.value?.phase === 'ended' || session.value?.phase === 'failed'
)
const occupied = computed(
  () => Boolean(session.value?.control_state === 'occupied' && !terminal.value)
)
const occupiedLabel = computed(() =>
  session.value?.direction === 'incoming'
    ? t('calls.answeredElsewhere')
    : t('calls.lineInUse')
)
const occupiedDescription = computed(() =>
  session.value?.direction === 'incoming'
    ? t('calls.answeredElsewhereDescription')
    : t('calls.lineInUseDescription')
)
const active = computed(() => session.value?.phase === 'active')
// Outgoing calls can change recording while dialing or ringing, as on iOS; the server applies it on answer.
const outgoingBeforeAnswer = computed(() => {
  const phase = session.value?.phase
  return (
    session.value?.direction === 'outgoing' &&
    callState.pendingAction !== 'dial' &&
    (phase === 'dialing' || phase === 'ringing-out' || phase === 'ringing' || phase === 'connecting')
  )
})
const recordingAdjustable = computed(
  () => !isTestCall.value && (active.value || outgoingBeforeAnswer.value) && owned.value && !occupied.value
)
const recordingControlReady = computed(() =>
  callRecordingState.callID === session.value.id &&
  callRecordingState.status === 'ready' &&
  callRecordingState.segmentsStatus !== 'loading'
)
const recordingLabel = computed(() => {
  if (isTestCall.value || terminal.value || occupied.value || !owned.value) return ''
  if (callState.pendingAction === 'dial') {
    const enabled = callState.outgoingRecordingEnabled
    return enabled === undefined ? '' : t(enabled ? 'dialer.recordingEnabled' : 'dialer.recordingDisabled')
  }
  if (callRecordingState.callID !== session.value.id) return ''
  if (!active.value) {
    if (callRecordingState.busy) return t('calls.applyingRecording')
    return callRecordingState.status === 'ready'
      ? t(callRecordingState.enabled ? 'dialer.recordingEnabled' : 'dialer.recordingDisabled')
      : ''
  }
  if (callRecordingState.busy || callRecordingState.status === 'initializing') return t('calls.applyingRecording')
  if (callRecordingState.recordingStatus === 'failed') {
    const reason = serverCodeMessage(callRecordingState.failureCode, '')
    return [t('calls.recordingFailed'), reason].filter(Boolean).join(' · ')
  }
  if (callRecordingState.recordingStatus === 'recording') return t('calls.recordingActive')
  if (callRecordingState.enabled) return t('calls.recordingPending')
  return ''
})
const canHangup = computed(() => {
  const phase = session.value?.phase
  return (
    callState.pendingAction === 'hangup' ||
    phase === 'unknown' ||
    phase === 'dialing' ||
    phase === 'ringing-out' ||
    phase === 'ringing' ||
    phase === 'connecting' ||
    phase === 'active'
  )
})
const bearerLabel = computed(() => {
  const bearer = session.value?.bearer?.trim().toLocaleLowerCase()
  if (!bearer) return ''
  const knownLabel = knownCallBearerLabel(bearer)
  if (knownLabel) return knownLabel
  if (bearer === 'unknown') return t('calls.bearerUnknown')
  return t('calls.otherBearer')
})
// While the server cannot read the modems it reports every line as unable to do anything.
const modemsUnread = computed(() => bootstrapResource.data?.capabilities.agent_connected === false)
const answerUnavailable = computed(() => {
  if (isTestCall.value || modemsUnread.value) return ''
  if (lineSupports(line.value, 'answer') === false) return t('calls.answerUnsupported')
  if (
    bootstrapResource.data?.capabilities.wss_audio !== true ||
    lineSupports(line.value, 'media') !== true
  ) {
    return t('calls.answerAudioUnavailable')
  }
  return ''
})
const dtmfUnavailable = computed(() =>
  !modemsUnread.value && lineSupports(line.value, 'dtmf') === false ? t('calls.dtmfUnsupported') : ''
)
const mediaLabel = computed(() => {
  if (isTestCall.value || terminal.value || !owned.value) return ''
  if (callMediaState.status === 'requesting') return t('calls.requestingMicrophone')
  if (callMediaState.status === 'connecting') return t('calls.connectingBrowserAudio')
  if (callMediaState.status === 'recovering') return t('calls.reconnectingBrowserAudio')
  if (callMediaState.status === 'active') return t('calls.browserAudioConnected')
  return ''
})
const keypadAvailable = computed(() => active.value && !isTestCall.value)
// One fixed set of controls from dialing to connected: unavailable ones are disabled, not
// removed, so nothing moves under the pointer as the call progresses.
const showMediaControls = computed(
  () =>
    !terminal.value &&
    owned.value &&
    !incoming.value &&
    !occupied.value &&
    !dtmfOpen.value &&
    !devicesOpen.value
)
// Audio problems decide whether the call can be heard, so they are a banner with the fix.
const audioNotice = computed<{ message: string; action?: 'resume' | 'retry' | 'move' } | null>(() => {
  if (isTestCall.value || terminal.value || !owned.value) return null
  if (callMediaState.status === 'elsewhere') return { message: t('calls.audioInOtherTab'), action: 'move' }
  if (callMediaState.playbackBlocked) return { message: t('calls.audioBlockedNotice'), action: 'resume' }
  if (callMediaState.status === 'error') return { message: t('calls.audioFailedNotice'), action: 'retry' }
  if (callMediaState.status === 'unavailable') return { message: t('calls.serverAudioUnavailable') }
  return null
})
const statusTone = computed(() => {
  if (terminal.value || occupied.value) return 'is-idle'
  if (incoming.value) return 'is-incoming'
  return active.value ? 'is-live' : 'is-pending'
})
// Concurrent calls are listed instead of reusing the dialer line picker.
const concurrentCalls = computed(() =>
  isTestCall.value ? [] : callState.sessions.filter(isLiveCallSession)
)
function callPeerName(call: CallSession): string {
  return communicationPeerName(
    { number: call.remote_number, lineID: call.line_id, recordName: call.display_name },
    CONTACT_NAME_FIRST
  )
}
function callPeer(call: CallSession): string {
  return callPeerName(call) || t('calls.unknownNumber')
}
function callLineDot(call: CallSession): string {
  const callLine = lineForKey(call.line_id)
  return callLine ? lineTone(callLine).dot : 'var(--muted)'
}
function callPhaseLabel(call: CallSession): string {
  if (call.phase === 'active') return t('calls.inCall')
  if (call.phase === 'ringing') return call.direction === 'incoming' ? t('calls.incoming') : t('calls.waitingAnswer')
  if (call.phase === 'ringing-out') return t('calls.waitingAnswer')
  if (call.phase === 'dialing') return t('calls.dialing')
  return t('calls.connectingCall')
}
const decliningCallID = ref('')
function canDecline(call: CallSession): boolean {
  return call.id !== session.value.id && call.control_state === 'available'
}
async function declineCall(call: CallSession): Promise<void> {
  decliningCallID.value = call.id
  await declineOtherCall(call.id)
  decliningCallID.value = ''
}
function closeCallPanels(): void {
  dtmfOpen.value = false
  devicesOpen.value = false
}
const statusError = computed(
  () => isTestCall.value ? callTestState.error :
    callState.error ||
    callState.syncError ||
    (callRecordingState.callID === session.value.id ? callRecordingState.error : '') ||
    callMediaState.error ||
    session.value?.failure_reason ||
    ''
)
const capabilityNotice = computed(() =>
  incoming.value && !occupied.value ? answerUnavailable.value : ''
)

watch(
  () => [session.value?.id, session.value?.phase, owned.value] as const,
  ([id, phase, here], [previousID]) => {
    if (id !== previousID || phase !== 'active' || !here) dtmfOpen.value = false
    if (phase === 'ended' || phase === 'failed') devicesOpen.value = false
  }
)

// Desktop keeps the incoming panel non-modal, so announce it assertively and
// offer a shortcut to Answer instead of moving focus while someone types.
watch(
  incoming,
  value => {
    incomingAnnouncement.value = ''
    if (!value) return
    void nextTick(() => {
      incomingAnnouncement.value = [
        t('calls.incomingFrom', { name: contactName.value, line: lineLabel.value }),
        t('calls.answerShortcutHint')
      ].join(' ')
    })
  },
  { immediate: true }
)

/** Whether a key pressed there belongs to a dialog over the page. On a phone the call is in a dialog of its own. */
function inAnotherDialog(target: EventTarget | null): boolean {
  const dialog = (target as HTMLElement | null)?.closest?.('[role="dialog"], [role="alertdialog"]')
  return Boolean(dialog && !dialog.querySelector('.call-surface'))
}

function onKeydown(event: KeyboardEvent): void {
  if (incoming.value && event.altKey && event.shiftKey && event.code === 'KeyA') {
    event.preventDefault()
    answerButton.value?.focus()
    return
  }
  const { key } = event
  if (
    !dtmfOpen.value ||
    !phoneKeypad.some(({ digit }) => digit === key) ||
    event.repeat ||
    event.ctrlKey ||
    event.metaKey ||
    // Keyboards without a key of their own for "#" have it on Alt.
    (event.altKey && key !== '#') ||
    editableTarget(event.target) ||
    inAnotherDialog(event.target)
  ) return
  event.preventDefault()
  tone(key)
}

function tone(digit: string): void {
  void playDTMFTone(digit)
  void nextTick(() => {
    if (dtmfDisplay.value) dtmfDisplay.value.scrollLeft = dtmfDisplay.value.scrollWidth
  })
  void sendDTMF(digit)
}

function toggleRecording(): void {
  if (!recordingAdjustable.value || busy.value || callRecordingState.busy || !recordingControlReady.value) return
  void setCallRecordingEnabled(!callRecordingState.enabled)
}

onMounted(() => {
  timer = window.setInterval(() => {
    now.value = Date.now()
  }, 1000)
  window.addEventListener('keydown', onKeydown)
})
onBeforeUnmount(() => {
  if (timer !== undefined) window.clearInterval(timer)
  window.removeEventListener('keydown', onKeydown)
})
</script>


<template>
    <section class="call-surface" :class="{ 'is-incoming': incoming }">
      <p class="sr-only" aria-live="assertive" aria-atomic="true">{{ incomingAnnouncement }}</p>
      <div
        class="call-surface__content"
        :class="{ 'is-dtmf-open': dtmfOpen, 'is-devices-open': devicesOpen }"
      >
        <ul
          v-if="concurrentCalls.length > 1"
          class="call-surface__calls"
          :aria-label="t('calls.concurrentCalls')"
        >
          <li v-for="call in concurrentCalls" :key="call.id">
            <button
              class="call-card"
              :class="{ 'is-current': call.id === session.id }"
              type="button"
              :aria-current="call.id === session.id ? 'true' : undefined"
              @click="showActiveCallForLine(call.line_id)"
            >
              <span class="call-card__copy">
                <strong>{{ callPeer(call) }}</strong>
                <small>
                  <span class="call-line-dot" :style="{ backgroundColor: callLineDot(call) }" aria-hidden="true" />
                  {{ lineName(call.line_id) }} · {{ callPhaseLabel(call) }}
                </small>
              </span>
              <span class="call-card__meta">
                <strong v-if="callClock(call)">{{ callClock(call) }}</strong>
                <small
                  v-if="call.control_state !== 'available'"
                  :class="{ 'is-owned': call.control_state === 'owned' }"
                >
                  {{ call.control_state === 'owned' ? t('calls.controlledHere') : t('calls.controlledElsewhere') }}
                </small>
              </span>
            </button>
            <button
              v-if="canDecline(call)"
              class="icon-button icon-button--danger call-surface__decline"
              type="button"
              :title="t('calls.reject')"
              :aria-label="t('calls.reject')"
              :disabled="decliningCallID === call.id"
              @click="declineCall(call)"
            >
              <PhoneOff :size="20" />
            </button>
          </li>
        </ul>

        <div class="call-surface__identity">
          <span class="call-surface__avatar" :class="{ 'is-ringing': incoming }">
            <span v-if="incoming" class="call-surface__ring call-surface__ring--inner" aria-hidden="true" />
            <span v-if="incoming" class="call-surface__ring call-surface__ring--outer" aria-hidden="true" />
            <CommunicationAvatar
              channel="call"
              :name="contactName"
              :address="presentedNumber"
              :contact-id="contact?.id"
              :contact-bound="Boolean(contact)"
              size="large"
            />
          </span>
          <strong class="call-surface__name">{{ contactName }}</strong>
          <div class="call-surface__meta">
            <span v-if="contactNumber" class="call-surface__number">{{ contactNumber }}</span>
            <span v-if="contactNumber && (lineLabel || isTestCall)" aria-hidden="true">·</span>
            <span v-if="lineLabel" class="call-surface__line">
              <span v-if="line" class="call-line-dot" :style="{ backgroundColor: lineDot }" aria-hidden="true" />
              {{ lineLabel }}
            </span>
            <span v-else-if="isTestCall">{{ t('callTest.testOnly') }}</span>
            <small v-if="bearerLabel" class="call-surface__bearer">{{ bearerLabel }}</small>
          </div>
          <button
            v-if="canSaveCaller"
            class="text-button call-surface__save"
            type="button"
            @click="emit('saveCaller')"
          >
            <UserPlus :size="15" aria-hidden="true" />{{ t('calls.saveContact') }}
          </button>
        </div>

        <div class="call-surface__status">
          <span class="call-surface__phase" role="status" aria-live="polite" aria-atomic="true">
            <span class="call-surface__status-dot" :class="statusTone" aria-hidden="true" />
            {{ occupied ? occupiedLabel : phaseLabel }}
          </span>
          <strong v-if="duration" class="call-surface__timer" aria-live="off">{{ duration }}</strong>
        </div>

        <div v-if="audioNotice" class="call-surface__audio-notice" role="alert">
          <AlertTriangle :size="18" aria-hidden="true" />
          <span>{{ audioNotice.message }}</span>
          <button
            v-if="audioNotice.action === 'resume'"
            class="secondary-button"
            type="button"
            @click="resumeCallAudio"
          >
            {{ t('calls.enableCallAudio') }}
          </button>
          <button
            v-else-if="audioNotice.action === 'retry'"
            class="secondary-button"
            type="button"
            @click="retryActiveCallMedia(session)"
          >
            {{ t('calls.retryAudio') }}
          </button>
          <button
            v-else-if="audioNotice.action === 'move'"
            class="secondary-button"
            type="button"
            @click="moveCallAudioHere(session)"
          >
            {{ t('calls.moveAudioHere') }}
          </button>
        </div>

        <div
          v-if="
            occupied ||
            statusError ||
            capabilityNotice ||
            mediaLabel ||
            recordingLabel
          "
          class="call-surface__notices"
        >
          <p v-if="occupied" class="call-surface__media">
            {{ occupiedDescription }}
          </p>
          <p v-if="statusError" class="call-surface__error" role="alert">
            {{ statusError }}
          </p>
          <p
            v-if="capabilityNotice"
            id="call-capability-notice"
            class="call-surface__error"
          >
            {{ capabilityNotice }}
          </p>
          <p v-if="mediaLabel" class="call-surface__media">{{ mediaLabel }}</p>
          <p v-if="recordingLabel" class="call-surface__recording" role="status">{{ recordingLabel }}</p>
        </div>

        <CallTestFeedback v-if="isTestCall && active" />

        <div
          v-if="devicesOpen && owned && !terminal"
          class="call-surface__devices"
          role="group"
          :aria-label="t('calls.audioDevices')"
        >
          <AudioDeviceControls compact />
        </div>

        <Transition name="dtmf">
          <div
            v-if="active && !isTestCall && dtmfOpen"
            class="call-surface__dtmf"
            role="group"
            :aria-label="t('calls.keypad')"
          >
            <output
              ref="dtmfDisplay"
              class="call-surface__dtmf-display"
              :aria-label="t('calls.pressedKeys')"
              :title="dtmfDigits"
            >
              {{ dtmfDigits }}
            </output>
            <div class="keypad-stage call-surface__keys">
              <div class="keypad">
                <button
                  v-for="key in phoneKeypad"
                  :key="key.digit"
                  class="keypad__key"
                  :class="{ 'keypad__key--zero': key.digit === '0' }"
                  type="button"
                  :aria-label="t('calls.sendDigit', { digit: key.digit })"
                  @click="tone(key.digit)"
                >
                  <strong>{{ key.digit }}</strong>
                  <small v-if="key.letters">{{ key.letters }}</small>
                </button>
              </div>
            </div>
          </div>
        </Transition>
      </div>

      <div
        v-if="showMediaControls"
        class="call-surface__controls"
        role="group"
        :aria-label="t('calls.controls')"
      >
        <button
          class="call-control"
          :class="{ 'is-active': callMediaState.muted }"
          type="button"
          :title="callMediaState.muted ? t('calls.unmute') : t('calls.mute')"
          :aria-label="t('calls.muteMicrophone')"
          :aria-pressed="callMediaState.muted"
          :disabled="!callMediaControllable"
          @click="toggleCallMute"
        >
          <span class="call-control__icon"><MicOff :size="22" /></span>
          <span class="call-control__label">{{ t('calls.mute') }}</span>
        </button>
        <button
          v-if="!isTestCall"
          class="call-control"
          type="button"
          :title="dtmfUnavailable || t('calls.keypad')"
          :aria-label="t('calls.keypad')"
          :aria-expanded="dtmfOpen"
          :disabled="!keypadAvailable || Boolean(dtmfUnavailable)"
          @click="devicesOpen = false; dtmfOpen = true"
        >
          <span class="call-control__icon"><Grip :size="22" /></span>
          <span class="call-control__label">{{ t('calls.keypadShort') }}</span>
        </button>
        <button
          class="call-control"
          type="button"
          :title="t('calls.audioDevices')"
          :aria-label="t('calls.audioDevices')"
          :aria-expanded="devicesOpen"
          :disabled="!callMediaControllable && callMediaState.status !== 'error'"
          @click="dtmfOpen = false; devicesOpen = true"
        >
          <span class="call-control__icon"><Headphones :size="22" /></span>
          <span class="call-control__label">{{ t('calls.audioDevices') }}</span>
        </button>
        <button
          v-if="!isTestCall"
          class="call-control call-control--recording"
          :class="{ 'is-active': callRecordingState.enabled }"
          type="button"
          :title="
            callRecordingState.enabled
              ? t('calls.stopRecording')
              : t('calls.startRecording')
          "
          :aria-label="t('calls.record')"
          :aria-pressed="callRecordingState.enabled"
          :disabled="
            !recordingAdjustable ||
            busy ||
            callRecordingState.busy ||
            !recordingControlReady
          "
          @click="toggleRecording"
        >
          <span class="call-control__icon" aria-hidden="true">
            <CircleDot v-if="callRecordingState.enabled" :size="22" />
            <Circle v-else :size="20" fill="currentColor" />
          </span>
          <span class="call-control__label">{{ t('calls.record') }}</span>
        </button>
      </div>

      <div class="call-surface__primary-actions keypad-action-grid">
        <template v-if="incoming">
          <span class="call-primary-action call-primary-action--start keypad-action-item">
            <button
              class="call-button call-button--hangup"
              type="button"
              :title="t('calls.reject')"
              :aria-label="t('calls.reject')"
              :disabled="busy"
              @click="rejectCall"
            >
              <LoaderCircle v-if="callState.pendingAction === 'reject'" class="spin" :size="25" />
              <PhoneOff v-else :size="25" />
            </button>
            <small>{{ t('calls.reject') }}</small>
          </span>
          <span class="call-primary-action call-primary-action--end keypad-action-item">
            <button
              ref="answerButton"
              class="call-button call-button--answer"
              type="button"
              :title="answerUnavailable || t('calls.answer')"
              :aria-label="t('calls.answer')"
              aria-keyshortcuts="Alt+Shift+A"
              :aria-describedby="answerUnavailable ? 'call-capability-notice' : undefined"
              :disabled="busy || Boolean(answerUnavailable)"
              @click="answerCall"
            >
              <LoaderCircle v-if="callState.pendingAction === 'answer'" class="spin" :size="25" />
              <PhoneCall v-else :size="25" />
            </button>
            <small>{{ t('calls.answer') }}</small>
          </span>
        </template>
        <template v-else-if="canHangup && owned">
          <span class="call-primary-action call-primary-action--center keypad-action-item">
            <button
              class="call-button call-button--hangup"
              type="button"
              :title="t('calls.hangup')"
              :aria-label="t('calls.hangup')"
              :disabled="callState.busy && callState.pendingAction !== 'dial'"
              @click="hangUpPresentedCall"
            >
              <LoaderCircle v-if="callState.pendingAction === 'hangup'" class="spin" :size="25" />
              <PhoneOff v-else :size="25" />
            </button>
            <small>{{ t('calls.hangup') }}</small>
          </span>
          <button
            v-if="dtmfOpen || devicesOpen"
            class="call-footer-action call-footer-action--keypad keypad-action-item"
            type="button"
            :aria-label="dtmfOpen ? t('calls.hideKeypad') : t('calls.hideAudioDevices')"
            @click="closeCallPanels"
          >
            <span class="call-footer-action__text">{{ t('calls.hide') }}</span>
          </button>
        </template>
        <span
          v-else-if="terminal"
          class="call-primary-action call-primary-action--center keypad-action-item"
        >
          <button
            class="call-button call-button--dismiss"
            type="button"
            :title="t('common.close')"
            :aria-label="t('calls.closeStatus')"
            @click="dismissCall"
          >
            <X :size="25" />
          </button>
          <small>{{ t('common.close') }}</small>
        </span>
      </div>
    </section>
</template>

<style scoped>
.call-surface {
  display: flex;
  min-height: 0;
  flex: 1;
  flex-direction: column;
  overflow: hidden;
  background: transparent;
}

.call-surface__content {
  display: flex;
  min-height: 0;
  flex: 1;
  flex-direction: column;
  align-items: center;
  padding: var(--space-6) var(--space-5) var(--space-4);
  overflow-y: auto;
}

.call-surface__calls {
  display: grid;
  width: 100%;
  gap: var(--space-2);
  margin: 0 0 var(--space-5);
  padding: 0;
  list-style: none;
}

.call-surface__calls li {
  display: flex;
  min-width: 0;
  align-items: center;
  gap: var(--space-2);
}

.call-surface__decline {
  color: var(--danger);
}

.call-card {
  display: flex;
  min-width: 0;
  min-height: 52px;
  flex: 1;
  align-items: center;
  gap: var(--space-3);
  padding: var(--space-2) var(--space-3);
  color: var(--text);
  text-align: left;
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius-md);
  box-shadow: var(--elev-1);
}

.call-card:hover {
  background: var(--surface-hover);
}

.call-card.is-current {
  border-color: var(--accent);
  box-shadow: inset 3px 0 0 var(--accent), var(--elev-1);
}

.call-card__copy,
.call-card__meta {
  display: flex;
  min-width: 0;
  flex-direction: column;
  gap: 2px;
}

.call-card__copy {
  flex: 1;
}

.call-card__meta {
  align-items: flex-end;
}

.call-card strong {
  overflow: hidden;
  font-size: var(--text-sm);
  text-overflow: ellipsis;
  white-space: nowrap;
}

.call-card__meta strong {
  font-variant-numeric: tabular-nums;
}

.call-card small {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  overflow: hidden;
  color: var(--muted);
  font-size: var(--text-2xs);
  text-overflow: ellipsis;
  white-space: nowrap;
}

.call-card small.is-owned {
  color: var(--accent-strong);
  font-weight: var(--weight-strong);
}

.call-line-dot {
  display: inline-block;
  width: 8px;
  height: 8px;
  flex: 0 0 8px;
  border-radius: 50%;
}

.call-surface__identity {
  display: flex;
  width: 100%;
  min-width: 0;
  flex-direction: column;
  align-items: center;
  gap: var(--space-1);
  text-align: center;
}

/* The rings spread this far around the picture; what is above and below keeps clear of them. */
.call-surface__avatar {
  --ring-reach: 20px;

  position: relative;
  display: inline-grid;
  margin-bottom: var(--ring-reach);
  place-items: center;
}

.call-surface__avatar :deep(.avatar--large) {
  position: relative;
  width: 88px;
  height: 88px;
  font-size: var(--text-xl);
}

.call-surface__ring {
  position: absolute;
  /* mobile-call-wave enlarges them to 1.18 of this. */
  inset: calc(50% - (50% + var(--ring-reach)) / 1.18);
  border: 2px solid var(--call-answer);
  border-radius: 50%;
  opacity: 0;
  animation: mobile-call-wave 1.6s ease-out infinite;
  pointer-events: none;
}

.call-surface__ring--inner {
  --ring-reach: 10px;
}

.call-surface__ring--outer {
  animation-delay: 320ms;
}

.call-surface__name,
.call-surface__meta > span {
  max-width: 100%;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.call-surface__name {
  font-size: var(--text-lg);
  font-weight: var(--weight-strong);
  line-height: 1.25;
}

.call-surface__meta {
  display: flex;
  max-width: 100%;
  min-height: 22px;
  flex-wrap: wrap;
  align-items: center;
  justify-content: center;
  gap: var(--space-1) 6px;
  color: var(--muted);
  font-size: var(--text-sm);
}

.call-surface__number {
  font-variant-numeric: tabular-nums;
}

.call-surface__line {
  display: inline-flex;
  align-items: center;
  gap: 6px;
}

.call-surface__bearer {
  color: var(--accent-strong);
  font-size: var(--text-2xs);
  font-weight: var(--weight-strong);
}

.call-surface__save {
  margin-top: var(--space-1);
}

.call-surface__status {
  display: flex;
  min-height: 64px;
  flex: 0 0 auto;
  flex-direction: column;
  align-items: center;
  justify-content: center;
  gap: var(--space-1);
  margin-top: var(--space-3);
}

.call-surface__phase {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  color: var(--muted-strong);
  font-size: var(--text-sm);
  font-weight: var(--weight-medium);
}

.call-surface__status-dot {
  width: 8px;
  height: 8px;
  border-radius: 50%;
  background: var(--muted);
}

.call-surface__status-dot.is-live {
  background: var(--success);
}

.call-surface__status-dot.is-incoming {
  background: var(--call-answer);
}

.call-surface__status-dot.is-pending {
  background: var(--warning);
}

.call-surface__timer {
  color: var(--text);
  font-size: var(--text-2xl);
  font-variant-numeric: tabular-nums;
  font-weight: var(--weight-strong);
  line-height: 1.15;
}

.call-surface__audio-notice {
  display: flex;
  width: min(100%, 368px);
  flex-wrap: wrap;
  align-items: center;
  gap: var(--space-2) var(--space-3);
  margin-top: var(--space-3);
  padding: var(--space-3);
  color: var(--warning-strong);
  font-size: var(--text-sm);
  font-weight: var(--weight-medium);
  background: var(--warning-soft);
  border: 1px solid var(--warning-border);
  border-radius: var(--radius-md);
}

.call-surface__audio-notice > span {
  flex: 1 1 160px;
  min-width: 0;
}

.call-surface__notices {
  display: flex;
  min-height: 24px;
  flex-wrap: wrap;
  align-items: center;
  justify-content: center;
  gap: 5px 10px;
  margin-top: var(--space-1);
}

.call-surface__notices p {
  display: inline-flex;
  align-items: center;
  gap: 5px;
  margin: 0;
  color: var(--muted);
  font-size: var(--text-2xs);
  text-align: center;
}

.call-surface__notices .call-surface__error {
  width: 100%;
  justify-content: center;
  color: var(--danger);
}

/* A fixed grid: Mute, Keypad, Audio and Record keep their places for the whole call, and stay in
   sight whatever is said above them. */
.call-surface__controls {
  display: grid;
  width: min(100% - 2 * var(--space-5), 368px);
  flex: 0 0 auto;
  grid-template-columns: repeat(auto-fit, minmax(60px, 1fr));
  justify-items: center;
  gap: var(--space-4) var(--space-1);
  margin-inline: auto;
  padding: var(--space-2) 0 var(--space-4);
}

.call-control {
  display: flex;
  width: 100%;
  min-height: 80px;
  flex-direction: column;
  align-items: center;
  gap: var(--space-2);
  color: var(--text);
  font-size: var(--text-xs);
  background: transparent;
}

.call-control:disabled {
  color: var(--muted);
}

.call-control__icon {
  display: inline-grid;
  width: 56px;
  height: 56px;
  place-items: center;
  color: var(--text);
  background: var(--surface-hover);
  border: 1px solid var(--border);
  border-radius: 50%;
  transition:
    color var(--motion-base) var(--ease-standard),
    background var(--motion-base) var(--ease-standard),
    border-color var(--motion-base) var(--ease-standard);
}

.call-control__label {
  max-width: 100%;
  overflow: hidden;
  line-height: 1.25;
  text-align: center;
  text-overflow: ellipsis;
}

.call-control:not(.is-active):hover:not(:disabled) .call-control__icon {
  background: var(--control-muted);
}

.call-control:disabled .call-control__icon {
  color: var(--muted);
  background: transparent;
  border-style: dashed;
}

/* On is inverted, like the system phone app and the native client. */
.call-control.is-active .call-control__icon {
  color: var(--surface);
  background: var(--text);
  border-color: var(--text);
}

.call-control--recording.is-active .call-control__icon {
  color: var(--call-recording-on);
}

.call-surface__devices {
  width: min(100%, 320px);
  margin-top: auto;
  padding: var(--space-4);
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius-md);
}

/* The pressed keys, and below them the keys at their full size, unless there is less room. */
.call-surface__dtmf {
  display: flex;
  width: var(--keypad-grid-width);
  flex: 0 1 322px;
  flex-direction: column;
  margin-top: auto;
}

.call-surface__keys {
  flex: 1;
}

.call-surface__dtmf-display {
  display: block;
  width: 100%;
  min-height: 38px;
  margin-bottom: 9px;
  overflow-x: auto;
  color: var(--text);
  font-size: var(--text-xl);
  font-variant-numeric: tabular-nums;
  font-weight: var(--weight-strong);
  line-height: var(--leading-2xl);
  text-align: center;
  white-space: nowrap;
  scrollbar-width: none;
}

.call-surface__dtmf-display::-webkit-scrollbar {
  display: none;
}

.call-surface__content.is-dtmf-open,
.call-surface__content.is-devices-open {
  padding-top: 18px;
  padding-bottom: 26px;
}

.call-surface__content:is(.is-dtmf-open, .is-devices-open)
  :is(.call-surface__avatar, .call-surface__save) {
  display: none;
}

.call-surface__content.is-dtmf-open .call-surface__name {
  font-size: var(--text-md);
}

.call-surface__content.is-dtmf-open .call-surface__timer {
  font-size: var(--text-xl);
}

.call-surface__content.is-dtmf-open .call-surface__status {
  min-height: 42px;
  margin-top: 5px;
}

.call-surface__primary-actions {
  min-width: 0;
}

.call-primary-action {
  color: var(--muted);
}

.call-primary-action--start {
  grid-column: 1;
}

.call-primary-action--center {
  grid-column: 2;
}

.call-primary-action--end {
  grid-column: 3;
}

.call-button--hangup,
.call-button--answer {
  color: #fff;
  background: var(--call-end);
}

.call-button--hangup:hover:not(:disabled) {
  background: var(--call-end-strong);
}

.call-button--answer {
  background: var(--call-answer);
}

.call-button--answer:hover:not(:disabled) {
  background: var(--call-answer-strong);
}

.call-button--answer:disabled {
  color: var(--accent);
  background: var(--accent-soft);
  border: 1px solid color-mix(in srgb, var(--accent) 24%, transparent);
  opacity: 1;
}

.call-primary-action small {
  color: var(--muted);
  font-size: var(--text-2xs);
}

.call-footer-action {
  color: var(--text);
  font-size: var(--text-base);
  font-weight: var(--weight-medium);
  background: transparent;
}

.call-footer-action--keypad {
  grid-column: 3;
  grid-template-rows: var(--keypad-action-primary-size);
}

.call-footer-action:not(.is-active):hover:not(:disabled) {
  color: var(--accent-strong);
}

.call-button--dismiss {
  color: var(--text);
  background: var(--surface-hover);
}

.call-button--dismiss:hover:not(:disabled) {
  color: var(--text);
  background: var(--control-muted);
}

.dtmf-enter-active,
.dtmf-leave-active {
  transition:
    opacity var(--motion-base) var(--ease-standard),
    transform var(--motion-base) var(--ease-standard);
}

.dtmf-enter-from,
.dtmf-leave-to {
  opacity: 0;
  transform: translateY(calc(var(--space-2) * -1));
}

@media (max-width: 640px) {
  .call-surface__content {
    padding-top: max(32px, env(safe-area-inset-top));
  }

  .call-surface__avatar :deep(.avatar--large) {
    width: 96px;
    height: 96px;
    font-size: var(--text-xl);
  }

  .call-surface__primary-actions {
    padding-bottom: max(20px, env(safe-area-inset-bottom));
  }
}

@media (max-height: 760px) {
  .call-surface__content {
    padding-top: max(20px, env(safe-area-inset-top));
  }

  .call-surface__avatar :deep(.avatar--large) {
    width: 68px;
    height: 68px;
    font-size: var(--text-lg);
  }

  .call-surface__timer {
    font-size: var(--text-xl);
  }

  .call-surface__status {
    min-height: 48px;
    margin-top: 6px;
  }

  .call-surface__controls {
    padding-block: 0 var(--space-2);
  }

  .call-surface__content.is-dtmf-open {
    padding-bottom: 18px;
  }

  .call-surface__content.is-dtmf-open .call-surface__meta {
    display: none;
  }

  .call-surface__dtmf-display {
    margin-bottom: 2px;
  }
}

/* A window this low has room for the words and the buttons, not for the picture. */
@media (max-height: 620px) {
  .call-surface__content,
  .call-surface__content.is-dtmf-open,
  .call-surface__content.is-devices-open {
    padding-block: max(var(--space-1), env(safe-area-inset-top)) var(--space-1);
  }

  .call-surface__avatar {
    display: none;
  }

  .call-surface__status,
  .call-surface__content.is-dtmf-open .call-surface__status {
    min-height: 0;
    flex-direction: row;
    gap: var(--space-2);
  }

  .call-surface__timer,
  .call-surface__content.is-dtmf-open .call-surface__timer {
    font-size: var(--text-lg);
  }

  .call-surface__content.is-dtmf-open .call-surface__name {
    display: none;
  }

  .call-surface__dtmf-display {
    min-height: 30px;
    line-height: var(--leading-xl);
  }

  .call-control {
    min-height: 0;
    gap: var(--space-1);
  }

  .call-control__icon {
    width: var(--touch-target);
    height: var(--touch-target);
  }
}

@media (prefers-reduced-motion: reduce) {
  .dtmf-enter-active,
  .dtmf-leave-active,
  .call-control__icon,
  .call-surface__ring {
    transition: none;
    animation: none;
  }

  .call-surface__ring {
    display: none;
  }
}
</style>
