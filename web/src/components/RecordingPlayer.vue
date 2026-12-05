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

const { t } = useI18n()
const audio = ref<HTMLAudioElement>()
const currentTime = ref(0)
const duration = ref(0)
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
const timelineValue = computed(() =>
  Math.min(timelineMaximum.value, Math.max(0, currentTime.value))
)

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
}

function seek(event: Event): void {
  const element = audio.value
  if (!element || duration.value <= 0) return
  const nextTime = (event.currentTarget as HTMLInputElement).valueAsNumber
  if (!Number.isFinite(nextTime)) return
  element.currentTime = Math.min(duration.value, Math.max(0, nextTime))
  currentTime.value = element.currentTime
}

function skip(seconds: number): void {
  const element = audio.value
  if (!element || duration.value <= 0) return
  element.currentTime = Math.min(duration.value, Math.max(0, element.currentTime + seconds))
  currentTime.value = element.currentTime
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
      <span class="recording-audio-player__timeline">
        <progress
          :value="timelineValue"
          :max="timelineMaximum"
          aria-hidden="true"
        />
        <input
          class="ui-range"
          type="range"
          min="0"
          :max="timelineMaximum"
          step="0.1"
          :value="timelineValue"
          :disabled="duration <= 0"
          :aria-label="t('recordings.seek')"
          :aria-valuetext="formatPlaybackTime(currentTime)"
          @input="seek"
        />
      </span>
      <span class="recording-audio-player__time" aria-hidden="true">
        <span>{{ formatPlaybackTime(currentTime) }}</span>
        <span>{{ formatPlaybackTime(duration) }}</span>
      </span>
    </span>

    <span v-if="!compact" class="recording-audio-player__extras">
      <button
        class="icon-button"
        type="button"
        :disabled="duration <= 0"
        :aria-label="t('recordings.skipBack')"
        :title="t('recordings.skipBack')"
        @click="skip(-10)"
      >
        <RotateCcw :size="17" />
      </button>
      <button
        class="icon-button"
        type="button"
        :disabled="duration <= 0"
        :aria-label="t('recordings.skipForward')"
        :title="t('recordings.skipForward')"
        @click="skip(10)"
      >
        <RotateCw :size="17" />
      </button>
      <button
        class="recording-audio-player__rate"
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

.recording-audio-player__rate {
  min-width: 44px;
  height: 32px;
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

.recording-audio-player__timeline {
  position: relative;
  display: block;
  height: 18px;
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
  --ui-range-track-color: transparent;
  --ui-range-progress-color: transparent;
  --ui-range-thumb-size: 14px;

  height: 18px;
}

.recording-audio-player__time {
  display: flex;
  min-width: 0;
  justify-content: space-between;
  color: var(--muted);
  font-size: var(--text-xs);
  font-variant-numeric: tabular-nums;
  line-height: 1.2;
}

@media (max-width: 560px) {
  .recording-audio-player__extras {
    grid-column: 1 / -1;
    justify-content: center;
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
