<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, onMounted, ref, useId, watch } from 'vue'
import { useI18n } from 'vue-i18n'
import {
  Circle,
  Delete,
  Grid3x3,
  Keyboard,
  LoaderCircle,
  Minus,
  Phone,
  X
} from '@lucide/vue'
import {
  callState,
  dial,
  isLiveCallSession,
  lineHasActiveCall,
  occupiedLineIDs as collectOccupiedLineIDs,
  showActiveCallForLine
} from '../state/call'
import {
  closeDialer,
  minimizeCallSurface,
  openDialer,
  showCallSurface,
  uiState
} from '../state/ui'
import {
  dialerRecordingState,
  rememberCallRecordingPreference,
  resetDialerRecording,
  setDialerRecording
} from '../state/recording'
import {
  bootstrapResource,
  capabilityReason,
  contactIndexEntry,
  defaultLineID,
  lineCanPlaceVoiceCall,
  lineForKey,
  lineKey,
  loadContactIndex,
  resolveCommunicationTarget,
  searchableContactIndex
} from '../state/workspace'
import { playDTMFTone } from '../state/dtmfAudio'
import { focusTopmostOverlay, overlayOpen } from '../state/overlay'
import { normalizeDialTarget } from '../utils/dialTarget'
import { formatDialInput, isDialEntry, phoneDestination, stripDialFormatting } from '../utils/format'
import { phoneKeypad } from '../utils/phoneKeypad'
import { dialSuggestions } from '../utils/dialSearch'
import BaseAvatar from './BaseAvatar.vue'
import ContactSuggestInput from './ContactSuggestInput.vue'
import CallSurface from './CallSurface.vue'
import { callTestInProgress, callTestSession, presentedCallSession } from '../state/callTestRuntime'
import LineSelector from './LineSelector.vue'
import LoadFailure from './LoadFailure.vue'

const { t } = useI18n()
const props = withDefaults(
  defineProps<{
    permanent?: boolean
    nonModal?: boolean
  }>(),
  {
    permanent: false,
    nonModal: false
  }
)

const number = ref('')
const contactLabel = ref('')
const selectedLineId = ref('')
// The draft stays raw for dialing; the field shows it grouped for reading.
const formattedNumber = computed(() =>
  formatDialInput(number.value, lineForKey(selectedLineId.value)?.home_country_iso)
)
// In em: digits and signs are about this wide, the spaces between them half of it.
const numberWidth = computed(() =>
  Array.from(formattedNumber.value).reduce((width, char) => width + (char === ' ' ? 0.32 : 0.65), 0)
)
const selectedContactID = ref('')
const selectedContactPreferredLineID = computed(() =>
  contactIndexEntry(selectedContactID.value)?.preferred_line_id
)
const inputAutofocus = ref(false)
const draftContextLineKey = ref('')
const numberSourceLineID = ref('')
const lineSelectionOverridden = ref(false)
const numberFocused = ref(false)
const numberTouched = ref(false)
const validationAttempted = ref(false)
const panelRef = ref<HTMLElement>()
const validationMessageId = `dialer-validation-${useId()}`
let resettingDraft = false
let zeroHoldTimer: number | undefined
let zeroPointerId: number | undefined
let zeroLongPressTriggered = false
let callReturnFocus: HTMLElement | null = null
let dialerReturnFocus: HTMLElement | null = null

const zeroLongPressDelay = 500

const lines = computed(() => bootstrapResource.data?.lines || [])
const voiceCallingAvailable = computed(
  () =>
    bootstrapResource.data?.capabilities.dial === true &&
    bootstrapResource.data?.capabilities.wss_audio === true
)
const dialLines = computed(() =>
  voiceCallingAvailable.value
    ? lines.value.filter(lineCanPlaceVoiceCall)
    : []
)
const occupiedLineIDs = computed(() =>
  collectOccupiedLineIDs()
)
const occupiedLineCount = computed(() => occupiedLineIDs.value.size)
const availableDialLines = computed(() =>
  dialLines.value.filter(line => !occupiedLineIDs.value.has(lineKey(line)))
)
// The picked line is also shown while it is unplugged.
const shownLines = computed(() => {
  const picked = lineForKey(selectedLineId.value)
  return !picked || lines.value.includes(picked) ? lines.value : [...lines.value, picked]
})
const unavailableDialLineIDs = computed(() =>
  shownLines.value.filter(line => !dialLines.value.includes(line)).map(lineKey)
)
const activeCallPresent = computed(() => Boolean(presentedCallSession.value))
const showingCall = computed(
  () => activeCallPresent.value && !uiState.callMinimized
)
const liveCallCount = computed(() => callState.sessions.filter(isLiveCallSession).length)
// With several live calls the call surface lists them, so the line picker is not reused.
const showLineSwitcher = computed(
  () =>
    !showingCall.value ||
    (callState.session?.control_state === 'occupied' && liveCallCount.value < 2)
)
const lineSwitcherID = computed({
  get: () =>
    (showingCall.value || callState.owned)
      ? callState.session?.line_id || selectedLineId.value
      : selectedLineId.value,
  set: (lineID: string) => {
    if (callState.owned) return
    if (lineHasActiveCall(lineID)) {
      showActiveCallForLine(lineID)
      return
    }
    selectedLineId.value = lineID
    lineSelectionOverridden.value = true
    if (showingCall.value) openDialer('', '', lineID)
  }
})
const callSurfaceVisible = computed(() => showingCall.value)
const selectedLine = computed(() =>
  dialLines.value.find(line => lineKey(line) === selectedLineId.value)
)
const selectedLineBusy = computed(() =>
  selectedLine.value
    ? occupiedLineIDs.value.has(lineKey(selectedLine.value))
    : false
)
const dialUnavailable = computed(() => capabilityReason('dial'))
const activeCallUnavailable = computed(() => {
  return callState.owned || callTestInProgress.value ? t('dialer.activeCall') : ''
})
const dialTarget = computed(() =>
  normalizeDialTarget(lineSelectionOverridden.value ? number.value : resolvedDialTarget.value.number)
)
const validationError = computed(() => {
  switch (dialTarget.value.error) {
    case 'too_long':
      return t('dialer.numberTooLong')
    case 'invalid_character':
      return t('dialer.useDialableCharacters')
    case 'invalid_length':
      return t('dialer.enterDialableNumber')
    default:
      return ''
  }
})
const validationVisible = computed(
  () =>
    Boolean(validationError.value) &&
    (validationAttempted.value || (numberTouched.value && !numberFocused.value))
)
const callUnavailableReason = computed(
  () =>
    dialUnavailable.value ||
    activeCallUnavailable.value ||
    (dialLines.value.length === 0 ? t('dialer.noLines') : '') ||
    (!selectedLineId.value ? t('dialer.selectLine') : '') ||
    (selectedLineBusy.value ? t('calls.lineInUse') : '') ||
    (!lineCanPlaceVoiceCall(selectedLine.value)
      ? t('dialer.selectedLineUnsupported')
      : '')
)
const disabledReason = computed(
  () =>
    callUnavailableReason.value ||
    validationError.value ||
    (!number.value.trim() ? t('dialer.enterNumber') : '')
)
const callButtonDisabled = computed(
  () =>
    callState.busy ||
    Boolean(callUnavailableReason.value) ||
    !number.value.trim()
)
function focusNumber(): void {
  inputAutofocus.value = false
  void nextTick(() => {
    inputAutofocus.value = true
  })
}

const resolvedDialTarget = computed(() => resolveCommunicationTarget('dial', {
  contextKey: draftContextLineKey.value,
  preferredLineID: selectedContactPreferredLineID.value,
  sourceLineID: numberSourceLineID.value,
  availableLines: availableDialLines.value,
  number: number.value
}))

function syncResolvedLine(force = false): void {
  // A picked line stays, also while it cannot be used: the call would go out from another SIM.
  if (lineSelectionOverridden.value) return
  if (!force && selectedLine.value && number.value.trim()) return
  const resolved = resolvedDialTarget.value.line ?? dialLines.value[0]
  selectedLineId.value = resolved ? lineKey(resolved) : ''
}

function beginDraft(target = '', label = '', focus = false, contextLineKey = ''): void {
  resettingDraft = true
  listsMatches.value = false
  number.value = target
  contactLabel.value = label
  selectedContactID.value = ''
  draftContextLineKey.value = contextLineKey
  numberSourceLineID.value = ''
  lineSelectionOverridden.value = false
  numberTouched.value = false
  validationAttempted.value = false
  syncResolvedLine(true)
  resettingDraft = false
  void resetDialerRecording()
  if (focus) focusNumber()
}

function applyDialRequest(focus: boolean): void {
  const dialImmediately = uiState.dialImmediately
  uiState.dialImmediately = false
  beginDraft(uiState.dialTarget, uiState.dialLabel, focus, uiState.dialLineKey)
  if (!dialImmediately) return
  // The line to return a call on counts as picked.
  if (uiState.dialLineKey) {
    selectedLineId.value = uiState.dialLineKey
    lineSelectionOverridden.value = true
  }
  void nextTick(placeCall)
}

watch(
  () => uiState.dialRequestRevision,
  revision => {
    if (revision > 0) applyDialRequest(true)
    void loadContactIndex()
  }
)

watch(
  () => uiState.dialerOpen,
  (open, previous) => {
    if (open) {
      if (
        !props.permanent &&
        !props.nonModal &&
        !previous &&
        document.activeElement instanceof HTMLElement
      ) {
        dialerReturnFocus = document.activeElement
      }
      focusNumber()
      void loadContactIndex()
      return
    }
    if (
      previous &&
      !activeCallPresent.value &&
      !props.permanent &&
      !props.nonModal
    ) {
      restoreDialogFocus()
    }
  }
)

watch(
  [callSurfaceVisible, () => props.permanent, () => props.nonModal],
  async (
    [showing, permanent, nonModal],
    [previous, wasPermanent, wasNonModal]
  ) => {
    if (showing && (!previous || wasPermanent || wasNonModal)) {
      callReturnFocus =
        dialerReturnFocus?.isConnected
          ? dialerReturnFocus
          : document.activeElement instanceof HTMLElement && document.activeElement !== document.body
            ? document.activeElement
            : null
      if (!permanent && !nonModal) {
        await nextTick()
        panelRef.value?.focus()
      }
      return
    }
    if (!showing && previous) restoreDialogFocus()
  }
)

// A call that is over still shows for a moment, without the button that had the focus.
watch(() => presentedCallSession.value && isLiveCallSession(presentedCallSession.value), live => {
  if (!live && overlayOpen.value) restoreDialogFocus()
})

watch(
  [dialLines, occupiedLineIDs, defaultLineID, number],
  () => syncResolvedLine(),
  { immediate: true }
)
watch(() => resolvedDialTarget.value.line, () => syncResolvedLine(true))

watch(number, (value, previous) => {
  numberTouched.value = false
  validationAttempted.value = false
  if (resettingDraft || !previous.trim() || value.trim()) return
  contactLabel.value = ''
  void resetDialerRecording()
})

function updateNumber(value: string): void {
  if (value === number.value) return
  // Keep the line used to interpret this edit even if the contact changes the sending line.
  numberSourceLineID.value = value.trim() ? selectedLineId.value : ''
  number.value = value
}

function appendDigit(digit: string): void {
  listsMatches.value = false
  updateNumber(number.value + digit)
  contactLabel.value = ''
  selectedContactID.value = ''
  void playDTMFTone(digit)
  // Suggestions show while the field has focus; a tap on a phone keypad key can take it away.
  if (!numberFocused.value) focusNumber()
}

// A list under the field would cover the keys, so it opens only for what is typed in the field.
// Otherwise the best match is one line under the number; "+N" opens the full list.
const listsMatches = ref(false)
const keypadSuggestions = computed(() =>
  !listsMatches.value && !contactLabel.value
    ? dialSuggestions(searchableContactIndex.value, number.value, {
        spellsNames: true,
        minimumNumberDigits: 3,
        limit: 6
      })
    : []
)

function showAllMatches(): void {
  listsMatches.value = true
  focusNumber()
}

// Touch screens type with the keypad above; the system keyboard is there for names.
const touchInput = ref(false)
const systemKeyboard = ref(false)
const numberInput = ref<InstanceType<typeof ContactSuggestInput> | null>(null)
const numberInputMode = computed<'text' | 'none'>(() =>
  touchInput.value && !systemKeyboard.value ? 'none' : 'text'
)
let coarsePointerQuery: MediaQueryList | undefined

function syncTouchInput(): void {
  touchInput.value = Boolean(coarsePointerQuery?.matches)
}

function setSystemKeyboard(on: boolean): void {
  if (systemKeyboard.value === on) return
  systemKeyboard.value = on
  numberInput.value?.refocus(numberInputMode.value)
}

function clearZeroHold(): void {
  if (zeroHoldTimer !== undefined) window.clearTimeout(zeroHoldTimer)
  zeroHoldTimer = undefined
}

function startZeroHold(event: PointerEvent): void {
  if (event.pointerType === 'mouse' && event.button !== 0) return

  clearZeroHold()
  zeroPointerId = event.pointerId
  zeroLongPressTriggered = false
  ;(event.currentTarget as HTMLButtonElement).setPointerCapture(event.pointerId)
  zeroHoldTimer = window.setTimeout(() => {
    if (zeroPointerId !== event.pointerId) return
    zeroLongPressTriggered = true
    appendDigit('+')
  }, zeroLongPressDelay)
}

function finishZeroHold(event: PointerEvent): void {
  if (zeroPointerId !== event.pointerId) return

  clearZeroHold()
  if (!zeroLongPressTriggered) appendDigit('0')
  const button = event.currentTarget as HTMLButtonElement
  if (button.hasPointerCapture(event.pointerId)) button.releasePointerCapture(event.pointerId)
  zeroPointerId = undefined
}

function cancelZeroHold(event: PointerEvent): void {
  if (zeroPointerId !== event.pointerId) return
  clearZeroHold()
  zeroPointerId = undefined
  zeroLongPressTriggered = false
}

function handleKeyClick(digit: string, event: MouseEvent): void {
  if (digit === '0') {
    if (event.detail === 0) appendDigit('0')
    return
  }
  appendDigit(digit)
}

function preventZeroContextMenu(digit: string, event: MouseEvent): void {
  if (digit === '0') event.preventDefault()
}

function removeDigit(): void {
  updateNumber(Array.from(number.value).slice(0, -1).join(''))
  contactLabel.value = ''
  selectedContactID.value = ''
}

const dialCharacter = /[\d+*#]/

function editNumber(value: string): void {
  listsMatches.value = true
  contactLabel.value = ''
  selectedContactID.value = ''
  const stripped = stripDialFormatting(value)
  // The field also searches contacts by name: only a dialable entry loses its grouping.
  if (!isDialEntry(value)) {
    updateNumber(value)
    return
  }
  const input = document.activeElement instanceof HTMLInputElement &&
    document.activeElement.closest('.dialer-panel')
    ? document.activeElement
    : null
  const caret = input?.selectionStart ?? value.length
  let digitsBeforeCaret = Array.from(value.slice(0, caret)).filter(char => dialCharacter.test(char)).length
  let next = stripped
  // Deleting a grouping space or bracket removes the digit before the caret instead of doing nothing.
  if (stripped === number.value && value.length < formattedNumber.value.length && digitsBeforeCaret > 0) {
    next = stripped.slice(0, digitsBeforeCaret - 1) + stripped.slice(digitsBeforeCaret)
    digitsBeforeCaret -= 1
  }
  updateNumber(next)
  if (!input) return
  // Regrouping rewrites the text; keep the caret after the same digit.
  void nextTick(() => {
    const text = input.value
    let position = 0
    for (let seen = 0; position < text.length && seen < digitsBeforeCaret; position += 1) {
      if (dialCharacter.test(text.charAt(position))) seen += 1
    }
    input.setSelectionRange(position, position)
  })
}

function chooseContact(suggestion?: {
  contact: { id: string; display_name: string }
  phone: { number: string; normalized_number?: string }
}): void {
  if (!suggestion) return
  listsMatches.value = false
  number.value = phoneDestination(suggestion.phone)
  contactLabel.value = suggestion.contact.display_name
  selectedContactID.value = suggestion.contact.id
  numberTouched.value = false
  validationAttempted.value = false
  syncResolvedLine(true)
  // As on iOS: once a contact is chosen the keypad and call button come back into view.
  setSystemKeyboard(false)
}

function focusNumberInput(): void {
  numberFocused.value = true
}

function blurNumberInput(): void {
  numberFocused.value = false
  numberTouched.value = true
}

async function placeCall(): Promise<void> {
  validationAttempted.value = true
  syncResolvedLine(true)
  if (
    callState.busy ||
    callUnavailableReason.value ||
    !number.value.trim() ||
    dialTarget.value.error
  ) {
    return
  }
  const recordingReady = dialerRecordingState.status === 'ready'
  const recordingEnabled = dialerRecordingState.enabled
  const placed = await dial(
    dialTarget.value.original,
    selectedLineId.value,
    recordingReady ? recordingEnabled : undefined
  )
  if (!placed) return
  if (recordingReady && callState.session) {
    rememberCallRecordingPreference(callState.session.id, recordingEnabled)
  }
  beginDraft()
}

function changeRecording(): void {
  setDialerRecording(!dialerRecordingState.enabled)
}

function restoreDialogFocus(): void {
  const target = callReturnFocus?.isConnected
    ? callReturnFocus
    : dialerReturnFocus?.isConnected
      ? dialerReturnFocus
      : props.permanent ? panelRef.value
        : Array.from(document.querySelectorAll<HTMLElement>('[data-dialer-return-focus]')).find(element => element.getClientRects().length > 0)
  callReturnFocus = null
  dialerReturnFocus = null
  const focused = document.activeElement
  // Somebody may be writing beside the panel.
  if (focused && focused !== document.body && !panelRef.value?.contains(focused)) return
  if (overlayOpen.value) focusTopmostOverlay()
  else target?.focus()
}

function trapCallFocus(event: KeyboardEvent): void {
  if (
    props.permanent ||
    props.nonModal ||
    !callSurfaceVisible.value ||
    event.key !== 'Tab' ||
    !panelRef.value
  ) {
    return
  }

  const focusable = Array.from(
    panelRef.value.querySelectorAll<HTMLElement>(
      'button:not(:disabled), [href], input:not(:disabled), [tabindex]:not([tabindex="-1"])'
    )
  ).filter(element => !element.hidden && element.getClientRects().length > 0)
  if (focusable.length === 0) {
    event.preventDefault()
    panelRef.value.focus()
    return
  }

  const first = focusable[0]
  const last = focusable[focusable.length - 1]
  if (!first || !last) return
  const current = document.activeElement
  if (event.shiftKey && (current === first || current === panelRef.value)) {
    event.preventDefault()
    last.focus()
  } else if (!event.shiftKey && (current === last || current === panelRef.value)) {
    event.preventDefault()
    first.focus()
  }
}

onMounted(() => {
  applyDialRequest(false)
  void loadContactIndex()
  coarsePointerQuery = window.matchMedia('(pointer: coarse)')
  syncTouchInput()
  coarsePointerQuery.addEventListener('change', syncTouchInput)
})

onBeforeUnmount(() => {
  coarsePointerQuery?.removeEventListener('change', syncTouchInput)
  clearZeroHold()
  restoreDialogFocus()
})
</script>

<template>
  <Teleport to="body" :disabled="permanent && !showingCall">
    <Transition name="dialer-surface">
      <div
        v-if="permanent || uiState.dialerOpen || callSurfaceVisible"
        :class="[
          permanent ? 'dialer-host dialer-host--permanent' : 'drawer-backdrop',
          {
            'drawer-backdrop--call': !permanent && callSurfaceVisible,
            'drawer-backdrop--nonmodal': !permanent && nonModal,
            'is-above-dialogs': showingCall && overlayOpen
          }
        ]"
        :inert="overlayOpen && !showingCall"
        @mousedown.self="
          !permanent && !nonModal && !showingCall && closeDialer()
        "
      >
        <aside
          ref="panelRef"
          class="dialer-panel"
          :class="{
            'dialer-panel--permanent': permanent,
            'dialer-panel--call': showingCall
          }"
          :role="permanent ? undefined : nonModal ? 'complementary' : 'dialog'"
          :aria-modal="!permanent && !nonModal ? true : undefined"
          :aria-label="showingCall ? t('shell.calls') : t('dialer.title')"
          :tabindex="-1"
          @keydown="trapCallFocus"
          @keydown.esc="
            !permanent && (showingCall ? minimizeCallSurface() : closeDialer())
          "
        >
          <header class="tool-header dialer-toolbar">
            <span class="dialer-toolbar__title">
              <h2>{{ showingCall ? t('shell.calls') : t('dialer.title') }}</h2>
              <span class="dialer-status-slot">
                <button
                  v-if="!showingCall && activeCallPresent"
                  class="dialer-active-calls dialer-active-calls--busy"
                  type="button"
                  :title="t('shell.returnToCall')"
                  :aria-label="callTestSession ? t('shell.returnToCall') : `${t('shell.returnToCall')} · ${occupiedLineCount}`"
                  @click="showCallSurface"
                >
                  <Phone :size="15" />
                  <span>{{ callTestSession ? 1 : occupiedLineCount }}</span>
                </button>
                <span
                  v-else-if="occupiedLineCount > 0"
                  class="dialer-active-calls dialer-active-calls--busy dialer-active-calls--static"
                  :aria-label="`${occupiedLineCount} ${t('calls.lineInUse')}`"
                >
                  <Phone :size="15" />
                  <span>{{ occupiedLineCount }}</span>
                </span>
              </span>
            </span>
            <span class="dialer-header-actions">
              <button
                v-if="!permanent"
                class="icon-button"
                type="button"
                :title="showingCall ? t('calls.minimize') : t('common.close')"
                :aria-label="showingCall ? t('calls.minimizeCall') : t('dialer.close')"
                @click="showingCall ? minimizeCallSurface() : closeDialer()"
              >
                <Minus v-if="showingCall" :size="20" />
                <X v-else :size="19" />
              </button>
            </span>
          </header>

          <div v-if="showLineSwitcher" class="dialer-line-switcher">
            <LineSelector
              v-model="lineSwitcherID"
              :lines="shownLines"
              :placeholder="dialLines.length > 0 ? t('dialer.selectLine') : t('dialer.noLines')"
              :default-line-id="defaultLineID"
              :disabled-values="unavailableDialLineIDs"
              :disabled-value-label="t('dialer.voiceUnavailable')"
              :status-values="[...occupiedLineIDs]"
              :status-value-label="t('calls.lineInUse')"
              :disabled="callState.owned"
              :label="t('dialer.line')"
              :unavailable-label="t('dialer.voiceUnavailable')"
            />
          </div>

          <Transition name="call-presentation" mode="out-in">
          <CallSurface v-if="showingCall && presentedCallSession" :session="presentedCallSession" />

          <div v-else class="dialer-panel__body">
            <div class="dialer-panel__scroll">
              <div class="dialer-number-entry">
                <div
                  class="dialer-number-control"
                  :class="{
                    'has-inline-validation': validationVisible,
                    'is-invalid': validationVisible
                  }"
                  :style="{ '--number-width': Math.max(1, numberWidth) }"
                >
                  <span v-if="touchInput" class="dialer-number-leading">
                    <button
                      class="icon-button dialer-keyboard-button"
                      :class="{ 'is-active': systemKeyboard }"
                      type="button"
                      :title="systemKeyboard ? t('dialer.showKeypad') : t('dialer.searchWithKeyboard')"
                      :aria-label="systemKeyboard ? t('dialer.showKeypad') : t('dialer.searchWithKeyboard')"
                      :aria-pressed="systemKeyboard"
                      @mousedown.prevent
                      @click="setSystemKeyboard(!systemKeyboard)"
                    >
                      <Grid3x3 v-if="systemKeyboard" :size="18" />
                      <Keyboard v-else :size="18" />
                    </button>
                  </span>
                  <ContactSuggestInput
                    ref="numberInput"
                    :model-value="formattedNumber"
                    :autofocus="inputAutofocus"
                    :invalid="validationVisible"
                    :described-by="validationVisible ? validationMessageId : ''"
                    spells-names
                    :input-mode="numberInputMode"
                    :menu-hidden="!listsMatches"
                    @update:model-value="editNumber"
                    @select="chooseContact"
                    @submit="placeCall"
                    @focus="focusNumberInput"
                    @blur="blurNumberInput"
                  />
                  <span v-if="number" class="dialer-number-trailing">
                    <span
                      v-if="validationVisible"
                      :id="validationMessageId"
                      class="dialer-inline-validation"
                      role="status"
                      :title="validationError"
                    >
                      <span aria-hidden="true">{{ t('dialer.invalidShort') }}</span>
                      <span class="sr-only">{{ validationError }}</span>
                    </span>
                    <button
                      class="icon-button dialer-backspace-button"
                      type="button"
                      :title="t('dialer.backspace')"
                      :aria-label="t('dialer.backspace')"
                      @mousedown.prevent
                      @click="removeDigit"
                    >
                      <Delete :size="18" />
                    </button>
                  </span>
                </div>
              </div>

              <div class="dialer-context">
                <div v-if="contactLabel" class="dialer-contact-match">
                  <BaseAvatar :name="contactLabel" size="small" />
                  <span class="dialer-contact-match__copy">
                    <small>{{ t('dialer.matchedContact') }}</small>
                    <strong>{{ contactLabel }}</strong>
                  </span>
                </div>
                <div v-else-if="keypadSuggestions[0]" class="dialer-keypad-match">
                  <button
                    class="dialer-contact-match dialer-keypad-match__best"
                    type="button"
                    @mousedown.prevent
                    @click="chooseContact(keypadSuggestions[0])"
                  >
                    <BaseAvatar
                      :name="keypadSuggestions[0].contact.display_name"
                      :contact-id="keypadSuggestions[0].contact.id"
                      size="small"
                    />
                    <span class="dialer-contact-match__copy">
                      <strong>{{ keypadSuggestions[0].contact.display_name }}</strong>
                      <small>{{ keypadSuggestions[0].phone.number }}</small>
                    </span>
                  </button>
                  <button
                    v-if="keypadSuggestions.length > 1"
                    class="dialer-keypad-match__more"
                    type="button"
                    :aria-label="t('dialer.moreMatches', { count: keypadSuggestions.length - 1 })"
                    @mousedown.prevent
                    @click="showAllMatches"
                  >
                    +{{ keypadSuggestions.length - 1 }}
                  </button>
                </div>
                <p v-if="dialerRecordingState.status === 'ready'" class="dialer-recording-note">
                  {{ t(dialerRecordingState.enabled ? 'dialer.recordingEnabled' : 'dialer.recordingDisabled') }}
                </p>
                <LoadFailure v-if="dialerRecordingState.error" @retry="resetDialerRecording">
                  <p class="dialer-recording__error" role="alert">
                    {{ dialerRecordingState.error }}
                  </p>
                </LoadFailure>
              </div>

              <p v-if="dialUnavailable || dialLines.length === 0" class="unavailable-note">
                {{ dialUnavailable || t('dialer.noLines') }}
              </p>
              <p v-if="callState.error" class="field-error">{{ callState.error }}</p>

              <div class="dialer-keypad-stage">
                <div class="keypad" role="group" :aria-label="t('dialer.keypad')">
                  <button
                    v-for="key in phoneKeypad"
                    :key="key.digit"
                    class="keypad__key"
                    :class="{ 'keypad__key--zero': key.digit === '0' }"
                    type="button"
                    :aria-label="key.digit"
                    @mousedown.prevent
                    @click="handleKeyClick(key.digit, $event)"
                    @contextmenu="preventZeroContextMenu(key.digit, $event)"
                    @pointerdown="key.digit === '0' && startZeroHold($event)"
                    @pointerup="key.digit === '0' && finishZeroHold($event)"
                    @pointercancel="key.digit === '0' && cancelZeroHold($event)"
                  >
                    <strong>{{ key.digit }}</strong>
                    <small v-if="key.letters">{{ key.letters }}</small>
                  </button>
                </div>
              </div>
            </div>

            <div class="dialer-primary-actions keypad-action-grid">
              <button
                class="dialer-recording-action keypad-action-item"
                :class="{ 'is-active': dialerRecordingState.enabled }"
                type="button"
                :disabled="dialerRecordingState.status !== 'ready' || callState.pendingAction === 'dial'"
                :title="dialerRecordingState.error || t('dialer.recording')"
                :aria-label="t('dialer.recording')"
                :aria-pressed="dialerRecordingState.enabled"
                @click="changeRecording"
              >
                <span class="dialer-recording-action__icon" aria-hidden="true">
                  <Circle :size="20" fill="currentColor" />
                </span>
                <small>{{ t('calls.record') }}</small>
              </button>
              <span class="dialer-primary-action keypad-action-item">
                <button
                  class="call-button"
                  type="button"
                  :disabled="callButtonDisabled"
                  :title="disabledReason || t('calls.dial')"
                  :aria-label="t('calls.dial')"
                  @click="placeCall"
                >
                  <LoaderCircle v-if="callState.pendingAction === 'dial'" class="spin" :size="22" />
                  <Phone v-else :size="22" />
                </button>
                <small>{{ t('calls.dial') }}</small>
              </span>
            </div>
          </div>
          </Transition>
        </aside>
      </div>
    </Transition>
  </Teleport>
</template>

<style scoped>
.call-presentation-enter-active,
.call-presentation-leave-active {
  transition: opacity var(--motion-base) var(--ease-standard);
}
.call-presentation-enter-from,
.call-presentation-leave-to { opacity: 0; }
@media (prefers-reduced-motion: reduce) {
  .call-presentation-enter-active,
  .call-presentation-leave-active { transition: none; }
}

.dialer-surface-enter-active,
.dialer-surface-leave-active {
  transition: opacity var(--motion-base) var(--ease-standard);
}

.dialer-surface-enter-active .dialer-panel,
.dialer-surface-leave-active .dialer-panel {
  transition:
    opacity var(--motion-base) var(--ease-standard),
    transform var(--motion-slow) var(--ease-emphasized);
}

.dialer-surface-enter-from,
.dialer-surface-leave-to,
.dialer-surface-enter-from .dialer-panel,
.dialer-surface-leave-to .dialer-panel {
  opacity: 0;
}

.dialer-surface-enter-from .dialer-panel,
.dialer-surface-leave-to .dialer-panel {
  transform: translateY(var(--space-2)) scale(0.99);
}

.drawer-backdrop {
  position: fixed;
  z-index: var(--layer-drawer);
  inset: 0;
  display: flex;
  align-items: flex-end;
  justify-content: flex-end;
  padding: var(--space-5);
  background: rgb(var(--shadow-color) / 18%);
}

.drawer-backdrop--call {
  z-index: var(--layer-call);
  align-items: center;
  justify-content: center;
}

.dialer-host--permanent {
  position: fixed;
  z-index: 12;
  top: var(--header-height);
  right: 0;
  bottom: 0;
  width: var(--dialer-width);
  overflow: hidden;
  background: var(--surface);
  border-left: 1px solid var(--border);
}

.dialer-panel {
  display: flex;
  width: min(370px, calc(100vw - 32px));
  min-height: 0;
  max-height: calc(100dvh - 40px);
  flex-direction: column;
  overflow: hidden;
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius-sm);
  box-shadow: var(--shadow);
}

/* The sheet takes the focus for its buttons, it is not one itself. */
.dialer-panel:focus-visible {
  outline: none;
}

.dialer-panel :deep(.field) {
  margin-top: var(--space-3);
}

.dialer-panel--call {
  /* A live call outranks the workspace it floats over. */
  background: linear-gradient(180deg, var(--accent-soft) 0, var(--surface) 120px);
  border-radius: var(--radius-lg);
  box-shadow: var(--elev-3);
}

.dialer-panel--call .dialer-toolbar {
  background: transparent;
  border-bottom-color: transparent;
}

.dialer-panel--permanent {
  width: 100%;
  height: 100%;
  max-height: none;
  border: 0;
  border-radius: 0;
  box-shadow: none;
}

.drawer-backdrop--call .dialer-panel--call {
  width: min(420px, calc(100vw - 40px));
  height: min(720px, calc(100dvh - 40px));
  max-height: none;
}

.dialer-header-actions {
  display: flex;
  margin-left: auto;
  align-items: center;
  gap: 3px;
}

.dialer-status-slot {
  display: flex;
  width: 52px;
  align-items: center;
  justify-content: flex-start;
}

.dialer-toolbar__title {
  display: grid;
  width: 104px;
  min-width: 0;
  grid-template-columns: minmax(0, 52px) 52px;
  align-items: center;
}

.dialer-toolbar__title h2 {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.dialer-active-calls {
  display: inline-flex;
  min-width: 28px;
  height: 28px;
  align-items: center;
  justify-content: center;
  gap: var(--space-1);
  padding: 0 7px;
  color: var(--accent-strong);
  font: inherit;
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
  background: var(--accent-soft);
  border: 1px solid transparent;
  border-radius: var(--radius-md);
  cursor: pointer;
}

.dialer-active-calls--static {
  cursor: default;
}

/* A call in progress is live, not an error: red stays reserved for missed calls and failures. */
.dialer-active-calls--busy {
  color: var(--success);
  background: var(--success-soft);
}

.dialer-active-calls--busy.dialer-active-calls--static {
  color: var(--muted-strong);
  background: var(--control-muted);
}

.dialer-line-switcher {
  flex: 0 0 auto;
  margin: 16px 20px 0;
  padding-bottom: 13px;
  border-bottom: 1px solid var(--border);
}

.dialer-panel__body {
  display: flex;
  min-height: 0;
  flex: 1;
  flex-direction: column;
  overflow: hidden;
}

.dialer-panel__scroll {
  display: flex;
  min-height: 0;
  flex: 1;
  flex-direction: column;
  padding: 0 20px 14px;
  overflow-y: auto;
}

/* Its list of contacts lies over the keys. */
.dialer-number-entry {
  position: relative;
  z-index: 1;
  padding: 14px 0 8px;
}

.dialer-number-control {
  /* What the buttons at both ends take from the number. */
  --number-start: 50px;
  --number-end: 50px;

  position: relative;
  container-type: inline-size;
}

.dialer-number-control.has-inline-validation {
  --number-end: 104px;
}

.dialer-number-entry :deep(.suggest-input__field) {
  height: 68px;
  justify-content: center;
  padding: 0 var(--number-end) 0 var(--number-start);
  color: var(--muted);
  background: transparent;
  border: 0;
  border-bottom: 2px solid var(--border);
  border-radius: 0;
  box-shadow: none;
  transition:
    border-color var(--motion-base) var(--ease-standard),
    background var(--motion-base) var(--ease-standard);
}

.dialer-number-entry :deep(.suggest-input__field:focus-within) {
  color: var(--accent);
  background: color-mix(in srgb, var(--accent) 4%, transparent);
}

.dialer-number-entry :deep(.suggest-input__field > svg) {
  display: none;
}

/* A long number is written smaller, so that all of it can be seen. */
.dialer-number-entry :deep(.suggest-input__field input) {
  padding: 0;
  color: var(--text);
  font-size: clamp(
    16px,
    calc((100cqi - var(--number-start) - var(--number-end)) / var(--number-width)),
    32px
  );
  font-weight: var(--weight-regular);
  font-variant-numeric: tabular-nums;
  letter-spacing: 0.02em;
  text-align: center;
}

.dialer-number-entry :deep(.suggest-input__field input:focus-visible) {
  outline: none;
  box-shadow: none;
}

.dialer-number-entry :deep(.suggest-input__field input::placeholder) {
  color: var(--muted);
  font-size: var(--text-base);
  font-weight: var(--weight-regular);
  letter-spacing: 0;
}

.dialer-number-control.is-invalid :deep(.suggest-input__field),
.dialer-number-control.is-invalid :deep(.suggest-input__field:focus-within) {
  border-color: var(--danger);
  box-shadow: 0 0 0 3px color-mix(in srgb, var(--danger) 11%, transparent);
}

.dialer-number-entry :deep(.suggest-menu) {
  max-height: min(220px, 28dvh);
}

.dialer-number-trailing {
  position: absolute;
  z-index: 2;
  top: 50%;
  right: 7px;
  display: inline-flex;
  align-items: center;
  gap: 2px;
  transform: translateY(-50%);
}

.dialer-inline-validation {
  max-width: 52px;
  overflow: hidden;
  color: var(--danger);
  font-size: var(--text-2xs);
  font-weight: var(--weight-strong);
  text-overflow: ellipsis;
  white-space: nowrap;
}

.dialer-number-leading {
  position: absolute;
  z-index: 2;
  top: 50%;
  left: 7px;
  display: inline-flex;
  transform: translateY(-50%);
}

.dialer-number-leading .dialer-keyboard-button {
  width: 38px;
  height: 38px;
  color: var(--muted);
}

.dialer-number-leading .dialer-keyboard-button.is-active {
  color: var(--accent);
}

.dialer-number-trailing .dialer-backspace-button {
  width: 38px;
  height: 38px;
  color: var(--muted);
}

.dialer-number-trailing .dialer-backspace-button:hover {
  color: var(--text);
}

/* Whose number it is, and whether the call will be recorded. */
.dialer-context {
  display: grid;
  gap: var(--space-2);
}

.dialer-contact-match {
  display: flex;
  width: fit-content;
  min-width: 0;
  max-width: 100%;
  align-items: center;
  gap: var(--space-2);
  margin-inline: auto;
  padding: 5px 11px 5px 6px;
  background: var(--accent-soft);
  border: 1px solid color-mix(in srgb, var(--accent) 12%, transparent);
  border-radius: var(--radius-pill);
}

.dialer-contact-match__copy {
  display: grid;
  min-width: 0;
  line-height: 1.15;
}

.dialer-contact-match__copy small {
  color: var(--muted);
  font-size: var(--text-2xs);
}

.dialer-contact-match__copy :is(strong, small) {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.dialer-contact-match__copy strong {
  color: var(--text);
  font-size: var(--text-sm);
}

.dialer-keypad-match {
  display: flex;
  min-width: 0;
  align-items: center;
  justify-content: center;
  gap: var(--space-2);
}

.dialer-keypad-match .dialer-keypad-match__best {
  margin-inline: 0;
  color: inherit;
  font: inherit;
  text-align: start;
  cursor: pointer;
}

.dialer-keypad-match__best:hover {
  border-color: color-mix(in srgb, var(--accent) 32%, transparent);
}

.dialer-keypad-match__more {
  min-width: 44px;
  min-height: 36px;
  padding: 0 var(--space-2);
  color: var(--accent);
  font: inherit;
  font-size: var(--text-sm);
  font-weight: var(--weight-strong);
  background: var(--surface-hover);
  border-radius: var(--radius-pill);
}

.dialer-recording-note {
  color: var(--muted);
  font-size: var(--text-xs);
}

.dialer-recording__error {
  color: var(--danger);
  font-size: var(--text-xs);
}

/* The keys are as large as the height allows, and stay below whatever is written above. */
.dialer-keypad-stage {
  --keypad-row-gap: 9px;

  display: flex;
  min-height: 146px;
  flex: 1 1 311px;
  align-items: flex-end;
  justify-content: center;
  padding: 24px 0 12px;
  container-type: size;
}

.dialer-keypad-stage > .keypad {
  --keypad-track-size: clamp(32px, calc((100cqb - 3 * var(--keypad-row-gap)) / 4), 62px);

  margin: 0;
  row-gap: var(--keypad-row-gap);
}

.dialer-keypad-stage .keypad__key {
  touch-action: manipulation;
  user-select: none;
}

.dialer-keypad-stage .keypad__key strong {
  font-size: min(var(--text-display), calc(var(--keypad-track-size) * 0.46));
}

.dialer-primary-actions {
  min-width: 0;
}

.dialer-primary-action {
  grid-column: 2;
}

/* Per-call recording starts from the account default, as on iOS. */
.dialer-recording-action {
  grid-column: 1;
  color: var(--muted);
  font-size: var(--text-2xs);
}

.dialer-recording-action__icon {
  display: inline-flex;
  width: var(--keypad-action-secondary-size);
  height: var(--keypad-action-secondary-size);
  align-items: center;
  justify-content: center;
  color: var(--text);
  background: var(--surface-hover);
  border: 1px solid var(--border);
  border-radius: 50%;
  transition:
    color var(--motion-base) var(--ease-standard),
    background var(--motion-base) var(--ease-standard),
    border-color var(--motion-base) var(--ease-standard);
}

.dialer-recording-action:not(.is-active):hover:not(:disabled)
  .dialer-recording-action__icon {
  background: var(--control-muted);
}

.dialer-recording-action.is-active .dialer-recording-action__icon {
  color: var(--on-accent);
  background: var(--danger);
  border-color: var(--danger);
}

.dialer-recording-action:disabled {
  cursor: not-allowed;
  opacity: 0.5;
}

.dialer-recording-action > small {
  color: inherit;
  white-space: nowrap;
}

.dialer-primary-action .call-button {
  width: var(--keypad-action-primary-size);
  height: var(--keypad-action-primary-size);
  flex-basis: var(--keypad-action-primary-size);
}

.dialer-primary-action small {
  color: var(--muted);
  font-size: var(--text-2xs);
}

/* Without room to spare there is one line below the number, whatever it says: a contact that
   is found while somebody dials must not move the keys. */
@media (max-width: 640px), (max-height: 760px) {
  .dialer-panel__scroll {
    padding-bottom: 6px;
  }

  .dialer-number-entry {
    padding: 8px 0 0;
  }

  .dialer-context {
    height: 40px;
    flex: 0 0 auto;
    align-content: center;
  }

  .dialer-context:has(.dialer-contact-match) .dialer-recording-note {
    display: none;
  }

  .dialer-contact-match {
    height: 34px;
    padding-block: 0;
  }

  .dialer-contact-match :deep(.avatar) {
    width: 24px;
    height: 24px;
    font-size: var(--text-2xs);
  }

  .dialer-contact-match__copy {
    align-items: baseline;
    grid-auto-flow: column;
    gap: 6px;
  }

  .dialer-keypad-match__more {
    min-height: 34px;
  }

  .dialer-keypad-stage {
    padding: 0;
  }
}

@media (max-height: 760px) {
  .dialer-line-switcher {
    margin-top: 10px;
    padding-bottom: var(--space-2);
  }

  .dialer-line-switcher :deep(.line-selector) {
    gap: var(--space-1);
  }

  .dialer-line-switcher :deep(.line-selector__control) {
    min-height: 52px;
    padding-block: var(--space-1);
  }

  .dialer-line-switcher :deep(.line-identity__icon) {
    width: 32px;
    height: 32px;
  }

  .dialer-number-entry :deep(.suggest-input__field) {
    height: 54px;
  }

  .dialer-keypad-stage {
    --keypad-row-gap: 6px;
  }

  .dialer-primary-actions {
    --keypad-action-primary-size: 56px;
    --keypad-action-secondary-size: 48px;

    min-height: 96px;
    padding-block: 8px 10px;
  }
}

@media (max-height: 620px) {
  .dialer-toolbar {
    min-height: 48px;
    padding-block: var(--space-1);
  }

  .dialer-line-switcher {
    margin-top: 6px;
    padding-bottom: 6px;
  }

  .dialer-line-switcher :deep(.line-selector) {
    gap: 0;
  }

  /* The control says it as well. */
  .dialer-line-switcher :deep(.line-selector__label) {
    display: none;
  }

  .dialer-line-switcher :deep(.line-selector__control) {
    min-height: 46px;
    padding-block: 2px;
  }

  .dialer-number-entry {
    padding-top: var(--space-1);
  }

  .dialer-number-entry :deep(.suggest-input__field) {
    height: 46px;
  }

  .dialer-primary-actions {
    --keypad-action-primary-size: 48px;
    --keypad-action-secondary-size: 42px;

    min-height: 0;
    padding-block: 6px;
  }

  .dialer-primary-actions .keypad-action-item {
    min-height: 0;
    gap: 2px;
  }
}

@media (max-width: 1100px) {
  .drawer-backdrop--call {
    padding: var(--space-3);
  }

  .drawer-backdrop--call .dialer-panel--call {
    width: 100%;
    height: calc(100dvh - 24px);
    max-height: none;
  }
}

@media (max-width: 640px) {
  .drawer-backdrop {
    padding: 0 0 var(--mobile-nav-height);
  }

  .dialer-panel {
    width: 100%;
    height: min(720px, calc(100dvh - var(--mobile-nav-height) - 8px));
    max-height: none;
    border-right: 0;
    border-bottom: 0;
    border-left: 0;
    border-radius: var(--radius-sm) var(--radius-sm) 0 0;
  }

  /* The phone call sheet covers the whole screen; AppShell hides the tab bar. */
  .drawer-backdrop--call {
    padding: 0;
  }

  .drawer-backdrop--call .dialer-panel--call {
    height: 100dvh;
    border-radius: 0;
    box-shadow: none;
  }

  .dialer-surface-enter-from .dialer-panel,
  .dialer-surface-leave-to .dialer-panel {
    transform: translateY(var(--space-3));
  }
}

@media (min-width: 641px) and (max-width: 1479px) {
  .drawer-backdrop--nonmodal {
    z-index: var(--layer-dialer-nonmodal);
    align-items: flex-end;
    justify-content: flex-end;
    padding: var(--space-5);
    pointer-events: none;
    background: transparent;
  }

  .drawer-backdrop--nonmodal .dialer-panel {
    pointer-events: auto;
  }

  .drawer-backdrop--nonmodal .dialer-panel--call {
    width: min(420px, calc(100vw - 40px));
    height: min(720px, calc(100dvh - 40px));
    max-height: none;
  }
}

/* Beside the page a call stays below the menus that open there. */
.is-above-dialogs {
  z-index: var(--layer-call);
}

@media (prefers-reduced-motion: reduce) {
  .dialer-surface-enter-active,
  .dialer-surface-leave-active,
  .dialer-surface-enter-active .dialer-panel,
  .dialer-surface-leave-active .dialer-panel {
    transition: none;
  }

  .dialer-surface-enter-from .dialer-panel,
  .dialer-surface-leave-to .dialer-panel {
    transform: none;
  }
}
</style>
