<script setup lang="ts">
import { computed, onBeforeUnmount, ref, watch } from 'vue'
import { Pause, Play, RotateCcw, RotateCw } from '@lucide/vue'
import { useI18n } from 'vue-i18n'
import type { CallRecordingSegment } from '../api/types'
import {
  applySelectedAudioOutput,
  audioState,
  cancelSelectedAudioOutputApplication
} from '../state/audio'
import { userErrorMessage } from '../utils/errorMessage'
import { formatPlaybackTime } from '../utils/format'
import RecordingEarlyEndLabel from './RecordingEarlyEndLabel.vue'

const props = withDefaults(
  defineProps<{
    src: string
    segment: Pick<CallRecordingSegment, 'status' | 'failure_code'>
    label?: string
    compact?: boolean
  }>(),
  {
    label: '',
    compact: false
  }
)

// Around the middle of the handle, where a finger or the mouse still means it.
const HANDLE_REACH = 14
// Up to this distance from the line a drag keeps up with the finger. Every SLOWER_BY further it goes a
// half, a third, a quarter as far: on a phone a pixel of a long recording stands for ten seconds.
const FULL_SPEED_REACH = 16
const SLOWER_BY = 20

const { t } = useI18n()
const audio = ref<HTMLAudioElement>()
const slider = ref<HTMLInputElement>()
const currentTime = ref(0)
const duration = ref(0)
/** Where the handle is held, and which time the mouse is over. */
const dragged = ref<number>()
const pointed = ref<number>()
const shownTime = computed(() => dragged.value ?? pointed.value)
/** A drag at full speed cannot hit a second. */
const coarse = ref(false)
let lastPoint = { x: 0, y: 0 }
const playing = ref(false)
const playbackError = ref('')
// Call recordings are long and speech-only: speed and short skips, as in Voice Memos.
const playbackRates = [1, 1.5, 2] as const
const playbackRate = ref<number>(1)

const accessibleLabel = computed(() => props.label || t('recordings.playback'))
const volume = computed(() =>
  Math.min(1, Math.max(0, audioState.recordingPlaybackVolume / 100))
)
const timelineMaximum = computed(() => Math.max(1, duration.value))
const timelineValue = computed(() => withinRecording(dragged.value ?? currentTime.value))

function withinRecording(time: number): number {
  return Math.min(duration.value, Math.max(0, time))
}

function syncTimeline(element: HTMLAudioElement): void {
  currentTime.value = Number.isFinite(element.currentTime) ? element.currentTime : 0
  duration.value = Number.isFinite(element.duration) ? element.duration : 0
}

function onMetadata(event: Event): void {
  playbackError.value = ''
  syncTimeline(event.currentTarget as HTMLAudioElement)
}

function onTimeUpdate(event: Event): void {
  syncTimeline(event.currentTarget as HTMLAudioElement)
}

function onPlay(): void {
  playing.value = true
  playbackError.value = ''
}

function onPause(event: Event): void {
  playing.value = false
  syncTimeline(event.currentTarget as HTMLAudioElement)
}

function onEnded(event: Event): void {
  playing.value = false
  syncTimeline(event.currentTarget as HTMLAudioElement)
}

function onError(): void {
  playing.value = false
  playbackError.value = t('audio.playbackFailed')
}

function resetPlayback(): void {
  playing.value = false
  currentTime.value = 0
  duration.value = 0
  playbackError.value = ''
  endPointing()
}

function seekTo(time: number): void {
  const element = audio.value
  if (!element || duration.value <= 0) return
  element.currentTime = withinRecording(time)
  currentTime.value = element.currentTime
}

function seek(event: Event): void {
  const time = (event.currentTarget as HTMLInputElement).valueAsNumber
  if (Number.isFinite(time)) seekTo(time)
}

function skip(seconds: number): void {
  seekTo(currentTime.value + seconds)
}

function startDrag(event: PointerEvent): void {
  if (duration.value <= 0 || event.button !== 0) return
  const line = event.currentTarget as HTMLElement
  const { left, width } = line.getBoundingClientRect()
  line.setPointerCapture(event.pointerId)
  slider.value?.focus()
  const x = event.clientX - left
  const handle = (currentTime.value / duration.value) * width
  dragged.value = Math.abs(x - handle) <= HANDLE_REACH
    ? currentTime.value
    : withinRecording((x / width) * duration.value)
  pointed.value = undefined
  coarse.value = duration.value > width
  lastPoint = { x: event.clientX, y: event.clientY }
}

function movePointer(event: PointerEvent): void {
  if (duration.value <= 0) return
  const { left, width } = (event.currentTarget as HTMLElement).getBoundingClientRect()
  if (dragged.value === undefined) {
    if (event.pointerType === 'mouse') {
      pointed.value = withinRecording(((event.clientX - left) / width) * duration.value)
    }
    return
  }
  const distance = Math.max(0, Math.abs(event.clientY - lastPoint.y) - FULL_SPEED_REACH)
  const moved = ((event.clientX - lastPoint.x) / width) * duration.value
  dragged.value = withinRecording(dragged.value + moved / (1 + distance / SLOWER_BY))
  lastPoint.x = event.clientX
}

function endDrag(): void {
  if (dragged.value !== undefined) seekTo(dragged.value)
  dragged.value = undefined
}

function endPointing(): void {
  dragged.value = undefined
  pointed.value = undefined
}

function onKeydown(event: KeyboardEvent): void {
  if (event.altKey || event.ctrlKey || event.metaKey) return
  if (event.key === 'ArrowLeft' || event.key === 'ArrowDown') skip(-5)
  else if (event.key === 'ArrowRight' || event.key === 'ArrowUp') skip(5)
  else if (event.key !== ' ') return
  else if (!event.repeat) void togglePlayback()
  event.preventDefault()
}

function cycleRate(): void {
  const index = playbackRates.indexOf(playbackRate.value as (typeof playbackRates)[number])
  playbackRate.value = playbackRates[(index + 1) % playbackRates.length] ?? 1
  if (audio.value) audio.value.playbackRate = playbackRate.value
}

async function togglePlayback(): Promise<void> {
  const element = audio.value
  if (!element) return
  if (!element.paused) {
    element.pause()
    return
  }

  playbackError.value = ''
  element.volume = volume.value
  element.playbackRate = playbackRate.value
  if (!(await applySelectedAudioOutput(element))) {
    playbackError.value =
      audioState.outputRoutingError || t('audio.playbackFailed')
    return
  }
  try {
    await element.play()
  } catch (error) {
    playbackError.value =
      userErrorMessage(error, t('audio.playbackFailed'))
  }
}

watch(volume, nextVolume => {
  if (audio.value) audio.value.volume = nextVolume
})

watch(
  () => audioState.selectedOutputID,
  () => {
    const element = audio.value
    if (element && !element.paused) void applySelectedAudioOutput(element)
  }
)

watch(() => props.src, resetPlayback)

onBeforeUnmount(() => {
  const element = audio.value
  if (!element) return
  element.pause()
  cancelSelectedAudioOutputApplication(element)
})
</script>

<template>
  <div
    class="recording-audio-player"
    :class="{ 'recording-audio-player--compact': compact }"
    role="group"
    :aria-label="accessibleLabel"
  >
    <RecordingEarlyEndLabel
      class="recording-audio-player__status"
      :segment="segment"
    />
    <audio
      ref="audio"
      class="recording-audio-player__native"
      :src="src"
      :volume="volume"
      preload="metadata"
      @durationchange="onMetadata"
      @loadedmetadata="onMetadata"
      @timeupdate="onTimeUpdate"
      @play="onPlay"
      @pause="onPause"
      @ended="onEnded"
      @emptied="resetPlayback"
      @error="onError"
    />

    <button
      class="recording-audio-player__toggle"
      type="button"
      :aria-label="playing ? t('recordings.pause') : t('recordings.play')"
      :title="playing ? t('recordings.pause') : t('recordings.play')"
      @click="togglePlayback"
    >
      <Pause v-if="playing" :size="compact ? 15 : 17" fill="currentColor" />
      <Play v-else :size="compact ? 15 : 17" fill="currentColor" />
    </button>

    <span class="recording-audio-player__progress">
      <span
        class="recording-audio-player__timeline"
        @mousedown.prevent
        @pointerdown="startDrag"
        @pointermove="movePointer"
        @pointerup="endDrag"
        @pointercancel="endPointing"
        @pointerleave="pointed = undefined"
      >
        <span
          v-if="shownTime !== undefined"
          class="recording-audio-player__bubble"
          :class="{ 'is-dragged': dragged !== undefined }"
          :style="{ left: `${(shownTime / timelineMaximum) * 100}%` }"
          aria-hidden="true"
        >{{ formatPlaybackTime(shownTime) }}</span>
        <progress
          :value="timelineValue"
          :max="timelineMaximum"
          aria-hidden="true"
        />
        <input
          ref="slider"
          class="ui-range"
          type="range"
          min="0"
          :max="timelineMaximum"
          step="0.1"
          :value="timelineValue"
          :disabled="duration <= 0"
          :aria-label="t('recordings.seek')"
          :aria-valuetext="formatPlaybackTime(timelineValue)"
          @input="seek"
          @keydown="onKeydown"
        />
      </span>
      <span class="recording-audio-player__time" aria-hidden="true">
        <span>{{ formatPlaybackTime(timelineValue) }}</span>
        <span v-if="coarse && dragged !== undefined">{{ t('recordings.fineSeek') }}</span>
        <span>{{ formatPlaybackTime(duration) }}</span>
      </span>
    </span>

    <span v-if="!compact" class="recording-audio-player__extras">
      <button
        type="button"
        :disabled="duration <= 0"
        :aria-label="t('recordings.skipBack')"
        :title="t('recordings.skipBack')"
        @click="skip(-10)"
      >
        <RotateCcw :size="15" aria-hidden="true" />{{ t('common.durationSeconds', { count: 10 }) }}
      </button>
      <button
        type="button"
        :disabled="duration <= 0"
        :aria-label="t('recordings.skipForward')"
        :title="t('recordings.skipForward')"
        @click="skip(10)"
      >
        {{ t('common.durationSeconds', { count: 10 }) }}<RotateCw :size="15" aria-hidden="true" />
      </button>
      <button
        type="button"
        :aria-label="t('recordings.playbackSpeed', { rate: playbackRate })"
        :title="t('recordings.playbackSpeed', { rate: playbackRate })"
        @click="cycleRate"
      >
        {{ playbackRate }}×
      </button>
    </span>

    <span
      v-if="playbackError"
      class="recording-audio-player__error"
      role="alert"
    >
      {{ playbackError }}
    </span>
  </div>
</template>

<style scoped>
.recording-audio-player {
  display: grid;
  width: 100%;
  min-width: 0;
  grid-template-columns: 44px minmax(0, 1fr) auto;
  align-items: center;
  gap: var(--space-3);
}

.recording-audio-player__native {
  display: none;
}

.recording-audio-player__status {
  grid-column: 1 / -1;
  justify-self: start;
}

.recording-audio-player__extras {
  display: inline-flex;
  align-items: center;
  gap: var(--space-1);
}

.recording-audio-player__extras button {
  display: inline-flex;
  min-width: 44px;
  height: 32px;
  align-items: center;
  justify-content: center;
  gap: var(--space-1);
  padding: 0 var(--space-2);
  color: var(--muted-strong);
  font-size: var(--text-sm);
  font-variant-numeric: tabular-nums;
  font-weight: var(--weight-strong);
  background: var(--surface-subtle);
  border: 1px solid var(--border);
  border-radius: var(--radius-pill);
}

.recording-audio-player__toggle {
  display: inline-grid;
  width: 44px;
  height: 44px;
  place-items: center;
  color: var(--on-accent);
  background: var(--accent);
  border-radius: 50%;
  transition:
    background-color var(--motion-base) var(--ease-standard),
    transform var(--motion-fast) var(--ease-standard);
}

.recording-audio-player__toggle:hover {
  background: var(--accent-strong);
}

.recording-audio-player__toggle:active {
  transform: scale(0.96);
}

.recording-audio-player__progress {
  display: grid;
  min-width: 0;
  gap: 2px;
}

/* It follows the finger off the line, so the page must not scroll then. */
.recording-audio-player__timeline {
  position: relative;
  display: block;
  height: 18px;
  cursor: pointer;
  touch-action: none;
}

.recording-audio-player__timeline::before {
  position: absolute;
  inset: -13px 0;
  content: "";
}

.recording-audio-player__bubble {
  position: absolute;
  z-index: 1;
  bottom: calc(100% + 2px);
  padding: 1px 6px;
  color: var(--surface);
  font-size: var(--text-xs);
  font-variant-numeric: tabular-nums;
  background: var(--text);
  border-radius: var(--radius-xs);
  pointer-events: none;
  transform: translateX(-50%);
}

/* Large, and clear of the finger. */
.recording-audio-player__bubble.is-dragged {
  bottom: calc(100% + 14px);
  padding: 3px 9px;
  font-size: var(--text-md);
  font-weight: var(--weight-strong);
}

.recording-audio-player__timeline progress,
.recording-audio-player__timeline input {
  position: absolute;
  top: 50%;
  left: 0;
  width: 100%;
  margin: 0;
  transform: translateY(-50%);
}

.recording-audio-player__timeline progress {
  height: 6px;
  overflow: hidden;
  appearance: none;
  background: var(--control-muted);
  border: 0;
  border-radius: var(--radius-pill);
}

.recording-audio-player__timeline progress::-webkit-progress-bar {
  background: var(--control-muted);
  border-radius: var(--radius-pill);
}

.recording-audio-player__timeline progress::-webkit-progress-value {
  background: var(--accent-strong);
  border-radius: var(--radius-pill);
}

.recording-audio-player__timeline progress::-moz-progress-bar {
  background: var(--accent-strong);
  border-radius: var(--radius-pill);
}

.recording-audio-player__timeline input {
  pointer-events: none;

  --ui-range-track-color: transparent;
  --ui-range-progress-color: transparent;
  --ui-range-thumb-size: 14px;

  height: 18px;
}

.recording-audio-player__time {
  display: flex;
  min-width: 0;
  justify-content: space-between;
  gap: var(--space-2);
  color: var(--muted);
  font-size: var(--text-xs);
  font-variant-numeric: tabular-nums;
  line-height: 1.2;
  white-space: nowrap;
}

.recording-audio-player__time > :not(:first-child, :last-child) {
  overflow: hidden;
  text-overflow: ellipsis;
}

@media (max-width: 560px) {
  .recording-audio-player__extras {
    grid-column: 1 / -1;
    justify-content: center;
    gap: var(--space-2);
  }

  .recording-audio-player__extras button {
    height: 40px;
    padding-inline: var(--space-3);
  }
}

.recording-audio-player__error {
  grid-column: 1 / -1;
  color: var(--danger);
  font-size: var(--text-2xs);
}

.recording-audio-player--compact {
  grid-template-columns: 32px minmax(0, 1fr);
  gap: var(--space-2);
}

.recording-audio-player--compact .recording-audio-player__toggle {
  width: 32px;
  height: 32px;
}

@media (prefers-reduced-motion: reduce) {
  .recording-audio-player__toggle {
    transition: none;
  }
}
</style>
