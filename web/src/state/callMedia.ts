import { computed, reactive, watch } from 'vue'
import { loadAudioCore } from './audioCore.ts'
import { fixtureCallMediaPreview, fixtureMode, gateway } from '../api/client'
import type { CallSession, OutgoingCallPreparation } from '../api/types'
import { translate } from '../i18n'
import { LocalizedError, userErrorMessage } from '../utils/errorMessage'
import { browserSoundState } from './browserSounds'
import type { CallMediaTarget } from './callAudioProtocol'
import { CALL_MEDIA_CHANNEL, createCallMediaClaims, type CallMediaClaims } from './callMediaClaim'
import { CALL_AUDIO_FORMAT, callAudioWebSocketURL, decodeCallAudioPacket, encodeCallAudioPacket, isCallAudioReady, isRecoverableCallAudioError, validateCallAudioProgress } from './callAudioProtocol'
import {
  applySelectedAudioOutput,
  audioState,
  cancelSelectedAudioOutputApplication,
  markAudioInputActive,
  markAudioInputError,
  markAudioInputInactive,
  markAudioInputSwitching,
  markAudioOutputInactive,
  microphoneMeterLevel,
  refreshAudioDevices,
  selectedAudioInputConstraints
} from './audio'

export type CallMediaStatus =
  | 'idle'
  | 'unavailable'
  | 'requesting'
  | 'connecting'
  | 'recovering'
  | 'active'
  | 'error'
  /** Another tab sharing this session plays the call's audio. */
  | 'elsewhere'

const MEDIA_CONNECT_TIMEOUT_MS = 5000
const MEDIA_RECONNECT_DELAY_MS = 500
const MEDIA_STABLE_WINDOW_MS = 1000
const MEDIA_STABLE_FRAMES = 40
// Transport resource bounds, not an audio freshness/deadline policy.
const MEDIA_WRITE_TIMEOUT_MS = 2000
const MEDIA_HEALTH_INTERVAL_MS = 1000
const MEDIA_RECOVERY_TIMEOUT_MS = 15_000
// How long a prepared outgoing call waits for its media before the dial fails.
const OUTGOING_MEDIA_READY_TIMEOUT_MS = 15_000
// One lock per media scope: only one tab of this browser plays a line's audio,
// while calls on other lines play independently. A prepared outgoing call and
// the call it commits to share their line, so they share one lock.
const MEDIA_LOCK_PREFIX = 'modemdeck-call-media:'

function lineMediaScope(lineID: string): string {
  return `line:${lineID}`
}

function callTestMediaScope(testID: string): string {
  return `call-test:${testID}`
}

export const callMediaState = reactive<{
  callID: string
  status: CallMediaStatus
  error: string
  muted: boolean
  playbackBlocked: boolean
  microphoneLevel: number
}>({
  callID: '',
  status: 'idle',
  error: '',
  muted: false,
  playbackBlocked: false,
  microphoneLevel: 0
})

/** There is a microphone to mute and a sound to route. */
export const callMediaControllable = computed(() =>
  ['connecting', 'recovering', 'active'].includes(callMediaState.status)
)

type PreparationMedia = {
  id: string; path: string; callID: string; startedAt: number; encoded: boolean; uplinkReady: boolean;
  resolve: () => void; reject: (error: Error) => void; timeout: number
}
let preparationMedia: PreparationMedia | undefined
function logPreparation(stage: string, error?: unknown): void {
  const preparation = preparationMedia
  if (preparation) console.debug('outgoing_media', { stage, preparation_id: preparation.id,
    call_id: preparation.callID || undefined, elapsed_ms: Math.round(performance.now() - preparation.startedAt),
    error: error instanceof Error ? error.name : undefined })
}
function settlePreparationMedia(): void {
  const preparation = preparationMedia
  if (!preparation || !preparedCallMediaIsReady()) return
  window.clearTimeout(preparation.timeout)
  preparation.resolve()
}

let generation = 0
let attemptedCallID = ''
let answeredCallID = ''
let currentCallID = ''
// The presented call keeps its line and mute choice across transport interruptions.
let currentScope = ''
let socket: WebSocket | undefined
let audioRuntime: AudioRuntime | undefined
let reconnectTimeoutID: number | undefined
let connectTimeoutID: number | undefined
let socketWatchdogID: number | undefined
let localStream: MediaStream | undefined
let remoteStream: MediaStream | undefined
let remoteAudio: HTMLAudioElement | undefined
let inputReplaceGeneration = 0
let queuedInputDeviceID: string | undefined
let inputSwitchPromise: Promise<void> | undefined
let recoveryTimeoutID: number | undefined
let mediaLockAbort: AbortController | undefined
// The diagnostic that owns browser media, if any. Keyed by test ID so ending
// that test releases it even after media state was already cleared.
let testMediaCallID = ''

type MediaOwnership = {
  generation: number
  target: CallMediaTarget
  ownerToken: string
  releaseCallID?: string
  claimed: boolean
  release: () => void
  cleanup: Promise<void>
}

let mediaOwnership: MediaOwnership | undefined

type MicrophonePipeline = {
  capture: MediaStream
  context: AudioContext
  source: MediaStreamAudioSourceNode
  gain: GainNode
  limiter: DynamicsCompressorNode
}

type AudioRuntime = {
  context: AudioContext
  node: AudioWorkletNode
  destination: MediaStreamAudioDestinationNode
  contextEpoch: number
  cancelInitialization?: () => void
  receivePending: number
  lastPacket?: { sequence: number; timestamp: number }
  sentBytes: number
  pendingWrites: { endOffset: number; sentAt: number }[]
  realOutputSamples: number
  lastRealRenderUs: number
  ingressCapacity: number
  sendCapacity: number
  resetSequence: boolean
  ready: boolean
  ringback?: boolean
  ringbackRequested?: boolean
  lastActivity: number
  recoveryAttempts: number
  stableSince?: number
  lastSentAt: number
  lastReceivedAt: number
  sentFrames: number
  receivedFrames: number
}

let microphonePipeline: MicrophonePipeline | undefined

function clearRecoveryWindow(): void {
  if (recoveryTimeoutID === undefined) return
  window.clearTimeout(recoveryTimeoutID)
  recoveryTimeoutID = undefined
}

function stopMicrophonePipeline(pipeline: MicrophonePipeline): void {
  for (const track of pipeline.capture.getTracks()) track.stop()
  pipeline.source.disconnect()
  pipeline.gain.disconnect()
  pipeline.limiter.disconnect()
}

async function createMicrophonePipeline(capture: MediaStream): Promise<MicrophonePipeline> {
  const runtime = audioRuntime
  if (!runtime) throw new LocalizedError(translate('runtime.callAudioFailed'))
  const context = runtime.context
  try {
    const source = context.createMediaStreamSource(capture)
    const gain = context.createGain()
    gain.gain.value = audioState.microphoneGain / 100
    const limiter = context.createDynamicsCompressor()
    limiter.threshold.value = -3
    limiter.knee.value = 0
    limiter.ratio.value = 20
    limiter.attack.value = 0.003
    limiter.release.value = 0.1
    source.connect(gain).connect(limiter).connect(runtime.node)
    return { capture, context, source, gain, limiter }
  } catch (error) {
    for (const track of capture.getTracks()) track.stop()
    throw error
  }
}

function clearSocketResources(): void {
  if (socketWatchdogID !== undefined) window.clearInterval(socketWatchdogID)
  socketWatchdogID = undefined
  if (connectTimeoutID !== undefined) window.clearTimeout(connectTimeoutID)
  connectTimeoutID = undefined
  if (reconnectTimeoutID !== undefined) window.clearTimeout(reconnectTimeoutID)
  reconnectTimeoutID = undefined
  const old = socket
  socket = undefined
  if (old) {
    old.onopen = old.onmessage = old.onerror = old.onclose = null
    old.close()
  }
  if (audioRuntime) {
    audioRuntime.ready = false
    audioRuntime.lastPacket = undefined
    audioRuntime.sentBytes = 0
    audioRuntime.pendingWrites.length = 0
    audioRuntime.resetSequence = true
    updateAudioRuntime(audioRuntime)
  }
}

function stopResources(): void {
  if (preparationMedia) {
    window.clearTimeout(preparationMedia.timeout)
    preparationMedia.reject(new Error('Outgoing media preparation stopped'))
    preparationMedia = undefined
  }
  generation += 1
  inputReplaceGeneration += 1
  queuedInputDeviceID = undefined
  currentCallID = ''
  clearRecoveryWindow()
  mediaClaims?.cancelMuteRequest()
  mediaLockAbort?.abort()
  mediaLockAbort = undefined
  mediaOwnership?.release()

  audioRuntime?.cancelInitialization?.()
  clearSocketResources()
  if (audioRuntime) {
    audioRuntime.node.port.onmessage = null
    audioRuntime.node.disconnect()
    audioRuntime.destination.disconnect()
    void audioRuntime.context.close()
    audioRuntime = undefined
  }
  if (microphonePipeline) {
    stopMicrophonePipeline(microphonePipeline)
    microphonePipeline = undefined
  } else {
    for (const track of localStream?.getTracks() || []) track.stop()
  }
  for (const track of remoteStream?.getTracks() || []) track.stop()
  localStream = undefined
  remoteStream = undefined

  if (remoteAudio) {
    cancelSelectedAudioOutputApplication(remoteAudio)
    remoteAudio.pause()
    remoteAudio.srcObject = null
    remoteAudio.remove()
    remoteAudio = undefined
  }
  markAudioInputInactive()
  markAudioOutputInactive()
}

function setIdle(status: 'idle' | 'unavailable', callID = '', muted = false, scope = ''): void {
  stopResources()
  currentScope = scope
  callMediaState.callID = callID
  callMediaState.status = status
  callMediaState.error = ''
  callMediaState.muted = muted
  callMediaState.playbackBlocked = false
  callMediaState.microphoneLevel = 0
}

function mediaError(error: unknown): string {
  if (error instanceof DOMException) {
    if (error.name === 'NotAllowedError') return translate('runtime.microphoneUnauthorized')
    if (error.name === 'NotFoundError' || error.name === 'OverconstrainedError') {
      return audioState.selectedInputID
        ? translate('runtime.microphoneUnavailable')
        : translate('runtime.noMicrophone')
    }
    if (error.name === 'NotReadableError') return translate('runtime.microphoneBusy')
  }
  return userErrorMessage(error, translate('runtime.callAudioFailed'))
}

async function playRemoteAudio(): Promise<void> {
  const element = remoteAudio
  if (!element) return
  element.volume = audioState.callVolume / 100
  if (!(await applySelectedAudioOutput(element))) {
    element.pause()
    callMediaState.playbackBlocked = false
    return
  }
  if (remoteAudio !== element) return
  const context = audioRuntime?.context
  if (context && context.state !== 'running' && context.state !== 'closed') await context.resume().catch(() => undefined)
  await element.play().then(
    () => {
      callMediaState.playbackBlocked = Boolean(context && context.state !== 'running')
      settlePreparationMedia()
    },
    () => {
      callMediaState.playbackBlocked = true
    }
  )
}

function attachRemoteAudio(stream: MediaStream): void {
  if (!remoteAudio) {
    remoteAudio = document.createElement('audio')
    remoteAudio.autoplay = true
    remoteAudio.setAttribute('playsinline', '')
    remoteAudio.hidden = true
    document.body.append(remoteAudio)
  }
  remoteAudio.srcObject = stream
  void playRemoteAudio()
}

function failConnection(callID: string, token: number, error: unknown): void {
  if (generation !== token || currentCallID !== callID) return
  logPreparation('failure', error)
  preparationMedia?.reject(error instanceof Error ? error : new Error(mediaError(error)))
  callMediaState.callID = preparationMedia?.callID || callID
  stopResources()
  callMediaState.status = 'error'
  callMediaState.error = mediaError(error)
  markAudioInputError(callMediaState.error)
}

function beginRecoveryWindow(callID: string, token: number): void {
  if (recoveryTimeoutID !== undefined) return
  recoveryTimeoutID = window.setTimeout(() => {
    recoveryTimeoutID = undefined
    failConnection(
      callID,
      token,
      new LocalizedError(translate('runtime.callAudioConnectionFailed'))
    )
  }, MEDIA_RECOVERY_TIMEOUT_MS)
}

function isCurrent(callID: string, token: number): boolean {
  return generation === token && currentCallID === callID
}

function settleMediaRecovery(runtime: AudioRuntime): void {
  if (recoveryTimeoutID === undefined) return
  const now = performance.now()
  if (now - runtime.lastSentAt > MEDIA_HEALTH_INTERVAL_MS || now - runtime.lastReceivedAt > MEDIA_HEALTH_INTERVAL_MS ||
      now - runtime.lastRealRenderUs / 1000 > MEDIA_HEALTH_INTERVAL_MS || runtime.realOutputSamples === 0 ||
      (runtime.pendingWrites[0] && now - runtime.pendingWrites[0].sentAt > MEDIA_HEALTH_INTERVAL_MS)) {
    runtime.stableSince = undefined
    return
  }
  runtime.stableSince ??= now
  if (now - runtime.stableSince < MEDIA_STABLE_WINDOW_MS || runtime.sentFrames < MEDIA_STABLE_FRAMES ||
      runtime.receivedFrames < MEDIA_STABLE_FRAMES || runtime.realOutputSamples < 48000) return
  // A ready handshake alone does not prove useful media. Keep the original
  // deadline across repeated early failures; reset only after healthy duplex.
  clearRecoveryWindow()
  runtime.recoveryAttempts = 0
}

function recoverConnection(callID: string, token: number, ownership: MediaOwnership): void {
  if (!isCurrent(callID, token)) return
  if (preparationMedia && !preparationMedia.callID) {
    failConnection(callID, token, new Error('Outgoing media transport disconnected before commit'))
    return
  }
  clearSocketResources()
  beginRecoveryWindow(callID, token)
  callMediaState.status = 'recovering'
  callMediaState.error = ''
  const attempt = audioRuntime ? audioRuntime.recoveryAttempts++ : 0
  const delay = MEDIA_RECONNECT_DELAY_MS * 2 ** Math.min(attempt, 2)
  // Release immediately: WebSocket.close itself may flush buffered frames.
  // Wait for the old owner to release before the next upgrade. DELETE is
  // owner scoped, so stale tabs cannot release a replacement owner's media.
  void releaseOwnedMedia(callID, ownership).then(() => {
    if (!isCurrent(callID, token)) return
    reconnectTimeoutID = window.setTimeout(() => {
      reconnectTimeoutID = undefined
      if (isCurrent(callID, token)) void openAudioSocket(callID, token, ownership)
    }, delay)
  }).catch(() => {
    if (!isCurrent(callID, token)) return
    reconnectTimeoutID = window.setTimeout(() => {
      reconnectTimeoutID = undefined
      if (isCurrent(callID, token)) recoverConnection(callID, token, ownership)
    }, delay)
  })
}

function releaseOwnedMedia(callID: string, ownership: MediaOwnership): Promise<void> {
  return ownership.target === 'call-tests'
    ? gateway.releaseCallTestMedia(callID, ownership.ownerToken)
    : gateway.releaseCallMedia(ownership.releaseCallID || callID, ownership.ownerToken)
}

function updateAudioRuntime(runtime: AudioRuntime): void {
  // A new device/connection epoch invalidates packets already in MessagePort.
  // NetEq alone decides network lateness while this epoch is running.
  runtime.contextEpoch += 1
  if (preparationMedia && !preparationMedia.callID) preparationMedia.encoded = false
  runtime.receivePending = 0
  runtime.realOutputSamples = 0
  runtime.lastRealRenderUs = -Infinity
  runtime.sentFrames = runtime.receivedFrames = 0
  runtime.stableSince = undefined
  runtime.lastSentAt = runtime.lastReceivedAt = -Infinity
  if (runtime.ready && runtime.context.state === 'running') {
    runtime.node.port.postMessage({ type: 'activate', epoch: runtime.contextEpoch,
      nowUs: performance.now() * 1000, contextTime: runtime.context.currentTime,
      sequence: runtime.resetSequence ? 0 : undefined })
    runtime.resetSequence = false
    runtime.node.port.postMessage({ type: 'ringback', enabled: Boolean(runtime.ringback), epoch: runtime.contextEpoch })
  } else {
    runtime.node.port.postMessage({ type: 'deactivate', epoch: runtime.contextEpoch })
  }
}

type WorkletAudioMessage = { type: string; epoch: number; sequence: number; payload: Uint8Array; message?: string; realOutputSamples?: number; lastRealRenderUs?: number; captureRMS?: number; renderErrors?: number; ingressCapacity?: number; sendCapacity?: number }
function receiveAudioMessage(callID: string, token: number, ownership: MediaOwnership, runtime: AudioRuntime, data: WorkletAudioMessage): void {
  if (!isCurrent(callID, token) || audioRuntime !== runtime || data.epoch !== runtime.contextEpoch) return
  if (data.type === 'error') {
    if (data.message?.includes('backpressure')) recoverConnection(callID, token, ownership)
    else failConnection(callID, token, new Error(data.message || translate('runtime.callAudioFailed')))
    return
  }
  if (!runtime.ready || runtime.context.state !== 'running') return
  if (data.type === 'health') {
    if (ownership.target === 'call-tests') callMediaState.microphoneLevel = microphoneMeterLevel(data.captureRMS ?? 0)
    runtime.realOutputSamples = data.realOutputSamples ?? 0
    runtime.lastRealRenderUs = data.lastRealRenderUs ?? -Infinity
  } else if (data.type === 'received') {
    runtime.receivePending = Math.max(0, runtime.receivePending - 1)
    runtime.receivedFrames += 1
    runtime.lastReceivedAt = performance.now()
  } else if (data.type === 'encoded') {
    runtime.node.port.postMessage({ type: 'ack', epoch: runtime.contextEpoch })
    const connection = socket
    if (connection?.readyState !== WebSocket.OPEN) return
    if (updateSocketProgress(runtime, connection) || runtime.pendingWrites.length >= runtime.sendCapacity) {
      recoverConnection(callID, token, ownership)
      return
    }
    try {
      const packet = encodeCallAudioPacket(data.sequence, data.payload)
      connection.send(packet)
      runtime.sentBytes += packet.byteLength
      runtime.pendingWrites.push({ endOffset: runtime.sentBytes, sentAt: performance.now() })
    } catch (error) {
      failConnection(callID, token, error)
      return
    }
    if (preparationMedia && !preparationMedia.encoded) {
      preparationMedia.encoded = true
      logPreparation('local_audio_running')
      settlePreparationMedia()
    }
    runtime.sentFrames += 1
    runtime.lastSentAt = performance.now()
  }
}

function updateSocketProgress(runtime: AudioRuntime, connection: WebSocket): boolean {
  // WebSocket exposes bytes, not completed frames. Keep only frame boundaries
  // and timestamps so a steadily draining nonempty queue never looks stalled.
  const drainedBytes = runtime.sentBytes - connection.bufferedAmount
  while (runtime.pendingWrites[0] && runtime.pendingWrites[0].endOffset <= drainedBytes) runtime.pendingWrites.shift()
  return Boolean(runtime.pendingWrites[0] && performance.now() - runtime.pendingWrites[0].sentAt > MEDIA_WRITE_TIMEOUT_MS)
}

async function openAudioSocket(callID: string, token: number, ownership: MediaOwnership): Promise<void> {
  const runtime = audioRuntime
  if (!runtime || !isCurrent(callID, token)) return
  connectTimeoutID = window.setTimeout(() => recoverConnection(callID, token, ownership), MEDIA_CONNECT_TIMEOUT_MS)
  const target = preparationMedia?.callID
    ? callAudioWebSocketURL(preparationMedia.callID, window.location)
    : preparationMedia?.path
      ? new URL(preparationMedia.path, window.location.href)
      : callAudioWebSocketURL(callID, window.location, ownership.target)
  if (target instanceof URL) {
    if (target.origin !== new URL(window.location.href).origin) throw new Error('Outgoing media must use the same origin')
    target.protocol = target.protocol === 'https:' ? 'wss:' : 'ws:'
  }
  const connection = new WebSocket(target)
  socket = connection
  connection.binaryType = 'arraybuffer'
  connection.onopen = () => {
    if (!isCurrent(callID, token) || socket !== connection) return
    ownership.claimed = true
    connection.send(JSON.stringify({ type: 'start', ...CALL_AUDIO_FORMAT, owner_token: ownership.ownerToken }))
    runtime.sentBytes = connection.bufferedAmount
    runtime.pendingWrites.length = 0
  }
  connection.onmessage = event => {
    if (!isCurrent(callID, token) || socket !== connection) return
    try {
      runtime.lastActivity = Date.now()
      if (typeof event.data === 'string') {
        const message = JSON.parse(event.data) as Record<string, unknown>
        if (message.type === 'error') {
          if (isRecoverableCallAudioError(message.code)) {
            recoverConnection(callID, token, ownership)
            return
          }
          throw new Error(typeof message.message === 'string' ? message.message : translate('runtime.callAudioFailed'))
        }
        if (message.type === 'uplink_ready' && preparationMedia) {
          preparationMedia.uplinkReady = true
          logPreparation('uplink_ready')
          settlePreparationMedia()
          return
        }
        if (message.type === 'bound' && preparationMedia) {
          if (typeof message.call_id !== 'string' || message.hardware_media !== true) throw new Error('Invalid outgoing media binding')
          if (preparationMedia.callID && preparationMedia.callID !== message.call_id) throw new Error('Outgoing media binding mismatch')
          preparationMedia.callID = message.call_id
          ownership.releaseCallID = message.call_id
          logPreparation('bound')
          return
        }
        if (message.type === 'ready') {
          if (runtime.ready || !isCallAudioReady(message)) throw new LocalizedError(translate('runtime.callAudioFailed'))
          logPreparation('wss_ready')
          runtime.ready = true
          updateAudioRuntime(runtime)
          if (connectTimeoutID !== undefined) window.clearTimeout(connectTimeoutID)
          connectTimeoutID = undefined
          callMediaState.status = 'active'
          callMediaState.error = ''
          socketWatchdogID = window.setInterval(() => {
            if (!isCurrent(callID, token) || socket !== connection) return
            const stalled = updateSocketProgress(runtime, connection)
            settleMediaRecovery(runtime)
            if (Date.now() - runtime.lastActivity > 15_000 || stalled) {
              recoverConnection(callID, token, ownership)
            }
          }, 50)
          void playRemoteAudio()
        }
        return
      }
      if (!runtime.ready || !(event.data instanceof ArrayBuffer)) throw new LocalizedError(translate('runtime.callAudioFailed'))
      const packet = decodeCallAudioPacket(event.data)
      validateCallAudioProgress(runtime.lastPacket, packet)
      runtime.lastPacket = { sequence: packet.sequence, timestamp: packet.timestamp }
      if (runtime.context.state !== 'running') return
      if (runtime.receivePending >= runtime.ingressCapacity) {
        recoverConnection(callID, token, ownership)
        return
      }
      runtime.receivePending += 1
      runtime.node.port.postMessage({ type: 'packet', payload: packet.payload, sequence: packet.sequence,
        timestamp: packet.timestamp, nowUs: performance.now() * 1000, epoch: runtime.contextEpoch }, [packet.payload.buffer])
    } catch (error) {
      failConnection(callID, token, error)
    }
  }
  connection.onerror = () => { /* onclose owns the bounded recovery */ }
  connection.onclose = event => {
    if (!isCurrent(callID, token) || socket !== connection) return
    if (event.code === 1008 || event.code === 1002 || event.code === 1003) {
      failConnection(callID, token, new LocalizedError(translate('runtime.callAudioConnectionFailed')))
    } else recoverConnection(callID, token, ownership)
  }
}

async function connect(callID: string, token: number, ownership: MediaOwnership): Promise<void> {
  let pendingContext: AudioContext | undefined
  try {
    callMediaState.status = 'requesting'
    if (!navigator.mediaDevices?.getUserMedia || typeof AudioWorkletNode === 'undefined' || typeof WebAssembly === 'undefined') {
      throw new LocalizedError(translate('runtime.microphoneHTTPSRequired'))
    }
    const wasmBinary = await loadAudioCore()
    if (!isCurrent(callID, token)) return
    const capture = await navigator.mediaDevices.getUserMedia({ audio: selectedAudioInputConstraints(), video: false })
    if (!isCurrent(callID, token)) {
      for (const track of capture.getTracks()) track.stop()
      return
    }
    mediaClaims?.cancelMuteRequest()
    setMicrophone(capture)
    setCallMute(callMediaState.muted)
    pendingContext = new AudioContext({ latencyHint: 'interactive', sampleRate: 48000 })
    // Autoplay may need the existing Resume button; capture can still connect.
    void pendingContext.resume().catch(() => undefined)
    const { default: workletURL } = await import('./callAudio.worklet.ts?worker&url')
    await pendingContext.audioWorklet.addModule(workletURL)
    if (!isCurrent(callID, token)) {
      void pendingContext.close()
      return
    }
    const context = pendingContext
    const node = new AudioWorkletNode(context, 'modemdeck-call-audio', { numberOfInputs: 1, numberOfOutputs: 1, outputChannelCount: [1], processorOptions: { wasmBinary } })
    const destination = context.createMediaStreamDestination()
    node.connect(destination)
    const runtime: AudioRuntime = { context, node, destination, contextEpoch: 0, receivePending: 0, sentBytes: 0, pendingWrites: [], realOutputSamples: 0, lastRealRenderUs: -Infinity, ingressCapacity: 0, sendCapacity: 0,
      resetSequence: true, ready: false, lastActivity: Date.now(), recoveryAttempts: 0,
      lastSentAt: -Infinity, lastReceivedAt: -Infinity, sentFrames: 0, receivedFrames: 0 }
    audioRuntime = runtime
    const initialized = new Promise<void>((resolve, reject) => {
      const timeout = window.setTimeout(() => reject(new LocalizedError(translate('runtime.callAudioFailed'))), MEDIA_CONNECT_TIMEOUT_MS)
      runtime.cancelInitialization = () => {
        window.clearTimeout(timeout)
        runtime.cancelInitialization = undefined
        resolve()
      }
      node.onprocessorerror = () => {
        runtime.cancelInitialization = undefined
        window.clearTimeout(timeout)
        reject(new LocalizedError(translate('runtime.callAudioFailed')))
        failConnection(callID, token, new LocalizedError(translate('runtime.callAudioFailed')))
      }
      node.port.onmessage = ({ data }: MessageEvent<WorkletAudioMessage>) => {
        if (data.type === 'ready') {
          if (!data.ingressCapacity || !data.sendCapacity) { reject(new Error('Invalid audio resource limits')); return }
          runtime.ingressCapacity = data.ingressCapacity
          runtime.sendCapacity = data.sendCapacity
          runtime.cancelInitialization = undefined
          window.clearTimeout(timeout)
          resolve()
        } else receiveAudioMessage(callID, token, ownership, runtime, data)
      }
    })
    callMediaState.playbackBlocked = context.state !== 'running'
    context.onstatechange = () => {
      if (!isCurrent(callID, token) || audioRuntime !== runtime) return
      callMediaState.playbackBlocked = context.state !== 'running'
      updateAudioRuntime(runtime)
    }
    pendingContext = undefined
    const pipeline = await createMicrophonePipeline(capture)
    if (!isCurrent(callID, token) || audioRuntime !== runtime) {
      stopMicrophonePipeline(pipeline)
      return
    }
    microphonePipeline = pipeline
    markAudioInputActive()
    remoteStream = destination.stream
    attachRemoteAudio(remoteStream)
    callMediaState.status = 'connecting'
    // Expose Resume before waiting: a suspended WebKit renderer may defer its
    // processor ready message until the existing user gesture resumes audio.
    await initialized
    logPreparation('worklet_ready')
    if (!isCurrent(callID, token) || audioRuntime !== runtime) return
    await playRemoteAudio()
    if (!isCurrent(callID, token)) return
    // Already the text the audio settings show for this output.
    if (audioState.outputRoutingError) throw new LocalizedError(audioState.outputRoutingError)
    await openAudioSocket(callID, token, ownership)
  } catch (error) {
    if (pendingContext) void pendingContext.close()
    failConnection(callID, token, error)
  }
}

let mediaClaims: CallMediaClaims | undefined

// Without Web Locks no tab can hold call media, so there is nothing to claim.
function callMediaClaims(): CallMediaClaims | undefined {
  if (!navigator.locks?.request) return undefined
  mediaClaims ??= createCallMediaClaims({
    tabID: globalThis.crypto.randomUUID(),
    locks: navigator.locks,
    channel: typeof BroadcastChannel === 'undefined' ? undefined : new BroadcastChannel(CALL_MEDIA_CHANNEL),
    muteForCall: (scope, callID, claimedHere) => {
      // An explicit claimant keeps its choice even while its capture is interrupted.
      if (!claimedHere && mediaOwnership?.generation !== generation) return undefined
      if (currentScope !== scope || (preparationMedia?.callID || callMediaState.callID) !== callID) return undefined
      return callMediaState.muted
    },
    onClaimedElsewhere: scope => {
      // Step aside, so the claiming tab can take the microphone and speaker.
      // A tab already waiting keeps waiting; its wait follows the new claim.
      if (currentScope !== scope) return
      if (answeredCallID === callMediaState.callID) answeredCallID = ''
      setCallMute(true)
      if (currentCallID && callMediaState.status !== 'elsewhere') {
        startCallMedia(preparationMedia?.callID || currentCallID, scope, true)
      }
    }
  })
  return mediaClaims
}

/** Starts listening for other tabs' claims, before any call reaches this tab. */
export function startCallMediaCoordination(): void {
  if (fixtureMode) return
  callMediaClaims()
}

export function stopCallMediaCoordination(): void {
  answeredCallID = ''
  mediaClaims?.close()
  mediaClaims = undefined
}

/** Marks this tab as the one that should play the audio of calls on the line. */
export function claimCallMedia(lineID: string, answeredID?: string): void {
  if (fixtureMode) return
  if (answeredID) answeredCallID = answeredID
  callMediaClaims()?.claim(lineMediaScope(lineID))
}

async function holdMedia(callID: string, token: number): Promise<void> {
  let releaseLock: () => void = () => undefined
  const released = new Promise<void>(resolve => {
    releaseLock = resolve
  })
  let completeCleanup: () => void = () => undefined
  const cleanup = new Promise<void>(resolve => {
    completeCleanup = resolve
  })
  const ownership: MediaOwnership = {
    generation: token,
    target: testMediaCallID === callID ? 'call-tests' : 'calls',
    ownerToken: globalThis.crypto.randomUUID(),
    claimed: false,
    releaseCallID: preparationMedia ? undefined : callID,
    release: releaseLock,
    cleanup
  }
  mediaOwnership = ownership
  try {
    await connect(callID, token, ownership)
    await released
  } finally {
    try {
      if (ownership.claimed && ownership.releaseCallID) {
        await releaseOwnedMedia(callID, ownership).catch(() => undefined)
      }
    } finally {
      if (mediaOwnership === ownership) mediaOwnership = undefined
      completeCleanup()
    }
  }
}

async function ownAndConnect(
  callID: string,
  scope: string,
  token: number,
  controller: AbortController,
  takeOver = false
): Promise<void> {
  try {
    const claims = callMediaClaims()
    if (!claims) throw new LocalizedError(translate('runtime.callAudioFailed'))
    if (takeOver) {
      claims.takeOver(scope, callID, muted => {
        if (isCurrent(callID, token) && claims.claimedHere(scope)) callMediaState.muted = muted
      })
    }
    for (;;) {
      if (!isCurrent(callID, token)) return
      if (claims.claimedElsewhere(scope)) {
        callMediaState.muted = true
        callMediaState.status = 'elsewhere'
        await claims.waitForClaimantExit(scope, controller.signal)
        continue
      }
      const lockName = `${MEDIA_LOCK_PREFIX}${scope}`
      if (!claims.claimedHere(scope)) {
        // Unclaimed (for example after a reload): take the audio only if no tab plays it.
        const held = await navigator.locks.request(lockName, { ifAvailable: true }, lock =>
          lock && isCurrent(callID, token) && !claims.claimedElsewhere(scope) ? holdMedia(callID, token).then(() => true) : false
        )
        if (held || !isCurrent(callID, token)) return
        callMediaState.muted = true
        callMediaState.status = 'elsewhere'
      }
      // Wait for the tab that plays the audio to let go of it.
      const claimedMeanwhile = await navigator.locks.request(
        lockName,
        { mode: 'exclusive', signal: controller.signal },
        async lock => {
          if (!lock || !isCurrent(callID, token)) return false
          if (claims.claimedElsewhere(scope)) return true
          callMediaState.status = 'requesting'
          await holdMedia(callID, token)
          return false
        }
      )
      if (!claimedMeanwhile) return
    }
  } catch (error) {
    if (controller.signal.aborted || generation !== token || currentCallID !== callID) {
      return
    }
    failConnection(callID, token, error)
  } finally {
    if (mediaLockAbort === controller) mediaLockAbort = undefined
  }
}

export async function prepareOutgoingCallMedia(preparation: OutgoingCallPreparation, lineID: string): Promise<void> {
  stopResources()
  testMediaCallID = ''
  if (fixtureMode) {
    callMediaState.callID = preparation.preparation_id
    callMediaState.status = 'active'
    return
  }
  const id = preparation.preparation_id
  const ready = new Promise<void>((resolve, reject) => {
    preparationMedia = { id, path: preparation.media_socket_path, callID: '', startedAt: performance.now(),
      encoded: false, uplinkReady: false, resolve, reject,
      timeout: window.setTimeout(
        () => reject(new LocalizedError(translate('runtime.callAudioFailed'))),
        OUTGOING_MEDIA_READY_TIMEOUT_MS
      ) }
  })
  currentCallID = attemptedCallID = id
  currentScope = lineMediaScope(lineID)
  callMediaState.callID = id
  callMediaState.status = 'requesting'
  callMediaState.error = ''
  callMediaState.muted = false
  callMediaState.playbackBlocked = false
  callMediaState.microphoneLevel = 0
  const controller = new AbortController()
  mediaLockAbort = controller
  logPreparation('prepare')
  claimCallMedia(lineID)
  void ownAndConnect(id, currentScope, generation, controller)
  await ready
}

export function preparedCallMediaIsReady(): boolean {
  if (fixtureMode) return true
  return Boolean(preparationMedia?.encoded && preparationMedia.uplinkReady && audioRuntime?.ready &&
    audioRuntime.context.state === 'running' && !callMediaState.playbackBlocked && !audioState.outputRoutingError &&
    socket?.readyState === WebSocket.OPEN)
}

export function adoptPreparedCallMedia(session: CallSession): void {
  if (preparationMedia) {
    if (preparationMedia.callID && preparationMedia.callID !== session.id) throw new Error('Outgoing commit binding mismatch')
    if (lineMediaScope(session.line_id) !== currentScope) throw new Error('Outgoing commit line mismatch')
    preparationMedia.callID = session.id
    if (mediaOwnership) mediaOwnership.releaseCallID = session.id
    logPreparation('commit')
  }
  callMediaState.callID = session.id
}

// Call tests have no line; real calls need theirs to scope their media.
export function syncCallMedia(
  session: (Pick<CallSession, 'id' | 'phase' | 'media_available'> & Partial<Pick<CallSession, 'line_id'>>) | null,
  target: CallMediaTarget = 'calls',
  startMuted = true
): void {
  if (target === 'call-tests') {
    testMediaCallID = session?.id || ''
  } else if (testMediaCallID) {
    // Empty real-call snapshots do not interrupt an app-owned diagnostic.
    if (!session) return
    testMediaCallID = ''
  }
  if (session && preparationMedia && (session.id === preparationMedia.id || session.id === preparationMedia.callID) &&
      session.phase !== 'ended' && session.phase !== 'failed' && session.phase !== 'ending') {
    const requested = session.phase === 'ringing-out'
    const ringback = requested && browserSoundState.waiting
    if (audioRuntime) {
      audioRuntime.ringbackRequested = requested
      audioRuntime.ringback = ringback
    }
    audioRuntime?.node.port.postMessage({ type: 'ringback', enabled: ringback, epoch: audioRuntime.contextEpoch })
    return
  }
  if (fixtureCallMediaPreview) {
    if (!session || !['active', 'dialing', 'ringing-out', 'connecting'].includes(session.phase)) {
      attemptedCallID = ''
      setIdle('idle')
      return
    }
    if (callMediaState.callID === session.id && callMediaState.status === 'active') return
    setIdle('idle')
    callMediaState.callID = session.id
    callMediaState.status = 'active'
    return
  }
  if (!session || !['active', 'dialing', 'ringing-out', 'connecting'].includes(session.phase)) {
    attemptedCallID = ''
    setIdle('idle')
    return
  }
  const freshAnswer = session.id === answeredCallID
  const sameCall = callMediaState.callID === session.id
  const muted = target === 'calls' && !freshAnswer && (sameCall ? callMediaState.muted : startMuted)
  if (!session.media_available) {
    attemptedCallID = ''
    setIdle('unavailable', session.id, muted, session.line_id ? lineMediaScope(session.line_id) : '')
    return
  }
  if (currentCallID === session.id || attemptedCallID === session.id) return
  if (target === 'call-tests') {
    startCallMedia(session.id, callTestMediaScope(session.id), false)
    return
  }
  if (!session.line_id) throw new Error('Call media needs the call line')
  if (freshAnswer) answeredCallID = ''
  startCallMedia(session.id, lineMediaScope(session.line_id), muted)
}

function startCallMedia(callID: string, scope: string, mute: boolean | 'takeover'): void {
  stopResources()
  attemptedCallID = callID
  currentCallID = callID
  currentScope = scope
  callMediaState.callID = callID
  callMediaState.status = 'requesting'
  callMediaState.error = ''
  callMediaState.muted = mute !== false
  callMediaState.playbackBlocked = false
  callMediaState.microphoneLevel = 0
  const token = generation
  const controller = new AbortController()
  mediaLockAbort = controller
  void ownAndConnect(callID, scope, token, controller, mute === 'takeover')
}

export function retryCallMedia(session: CallSession | null): void {
  if (!session || !['active', 'dialing', 'ringing-out', 'connecting'].includes(session.phase) || !session.media_available) return
  const scope = lineMediaScope(session.line_id)
  if (!fixtureMode && callMediaClaims()?.claimedElsewhere(scope)) {
    startCallMedia(session.id, scope, 'takeover')
    return
  }
  claimCallMedia(session.line_id)
  attemptedCallID = ''
  syncCallMedia(session)
}

/** Takes the call's audio from the tab that plays it now. */
export function moveCallAudioHere(session: CallSession | null): void {
  if (!session || callMediaState.status !== 'elsewhere' || currentCallID !== session.id) return
  startCallMedia(session.id, lineMediaScope(session.line_id), 'takeover')
}

function setMicrophone(capture: MediaStream): void {
  localStream = capture
  for (const track of capture.getAudioTracks()) {
    // Only the device going away ends a track by itself; stopping one here stays silent.
    track.addEventListener('ended', () => {
      if (localStream === capture) queueCallInputReplacement(audioState.selectedInputID)
    })
  }
}

function microphoneGone(): boolean {
  return localStream?.getAudioTracks().every(track => track.readyState === 'ended') ?? false
}

function setCallMute(muted: boolean): void {
  for (const track of localStream?.getAudioTracks() || []) track.enabled = !muted
  callMediaState.muted = muted
}

export function toggleCallMute(): void {
  if (fixtureCallMediaPreview) {
    if (callMediaState.status === 'active') {
      callMediaState.muted = !callMediaState.muted
    }
    return
  }
  if (!localStream) return
  setCallMute(!callMediaState.muted)
}

export function resumeCallAudio(): void {
  if (!remoteAudio) return
  void playRemoteAudio()
}

async function replaceCallInput(deviceID: string): Promise<void> {
  if (!audioRuntime || !localStream || !microphonePipeline || !currentCallID) return
  const runtime = audioRuntime
  const stream = localStream
  const pipeline = microphonePipeline
  const callID = currentCallID
  const token = ++inputReplaceGeneration
  let replacement: MediaStream | undefined
  let replacementPipeline: MicrophonePipeline | undefined
  markAudioInputSwitching()
  try {
    replacement = await navigator.mediaDevices.getUserMedia({ audio: selectedAudioInputConstraints(deviceID), video: false })
    // Disable capture before connecting the new graph. Read the latest mute
    // value only when installed, so an in-flight switch cannot unmute audio.
    for (const track of replacement.getAudioTracks()) track.enabled = false
    if (token !== inputReplaceGeneration || runtime !== audioRuntime || stream !== localStream || callID !== currentCallID) {
      for (const track of replacement.getTracks()) track.stop()
      return
    }
    replacementPipeline = await createMicrophonePipeline(replacement)
    if (token !== inputReplaceGeneration || runtime !== audioRuntime || stream !== localStream || callID !== currentCallID) {
      stopMicrophonePipeline(replacementPipeline)
      return
    }
    setMicrophone(replacement)
    microphonePipeline = replacementPipeline
    stopMicrophonePipeline(pipeline)
    setCallMute(callMediaState.muted)
    replacement = undefined
    replacementPipeline = undefined
    markAudioInputActive()
    callMediaState.error = ''
    void refreshAudioDevices()
  } catch (error) {
    if (replacementPipeline) stopMicrophonePipeline(replacementPipeline)
    else for (const track of replacement?.getTracks() || []) track.stop()
    if (token !== inputReplaceGeneration || callID !== currentCallID) return
    const message = mediaError(error)
    markAudioInputError(message)
    // The other side is still heard but no longer hears this one, so the call has to say so.
    if (microphoneGone()) callMediaState.error = message
  }
}

function queueCallInputReplacement(deviceID: string): void {
  queuedInputDeviceID = deviceID
  if (inputSwitchPromise) return

  inputSwitchPromise = (async () => {
    while (queuedInputDeviceID !== undefined) {
      const nextDeviceID = queuedInputDeviceID
      queuedInputDeviceID = undefined
      await replaceCallInput(nextDeviceID)
    }
  })().finally(() => {
    inputSwitchPromise = undefined
  })
}

export function shutdownCallMedia(): void {
  testMediaCallID = ''
  attemptedCallID = ''
  setIdle('idle')
}

export function suspendCallMedia(callID: string): void {
  if (callMediaState.callID !== callID) return
  attemptedCallID = ''
  setIdle('idle', callID, callMediaState.muted, currentScope)
}

export function stopCallTestMedia(callID: string): void {
  if (callID && testMediaCallID === callID) shutdownCallMedia()
}

export async function releaseCallMediaForSessionEnd(): Promise<void> {
  const ownership = mediaOwnership
  shutdownCallMedia()
  if (ownership?.claimed) await ownership.cleanup
}

watch(
  () => [audioState.selectedOutputID, audioState.devicesRevision] as const,
  () => {
    if (remoteAudio) void playRemoteAudio()
  }
)

// A call that lost its microphone takes it again once it is back.
watch(
  () => [audioState.devicesRevision, callMediaState.status] as const,
  () => {
    if (microphoneGone()) queueCallInputReplacement(audioState.selectedInputID)
  }
)

watch(
  () => audioState.callVolume,
  volume => {
    if (remoteAudio) remoteAudio.volume = volume / 100
  }
)

watch(
  () => audioState.microphoneGain,
  gain => {
    const pipeline = microphonePipeline
    if (!pipeline) return
    pipeline.gain.gain.setTargetAtTime(
      gain / 100,
      pipeline.context.currentTime,
      0.015
    )
  }
)

watch(
  () => audioState.selectedInputID,
  deviceID => {
    if (audioRuntime && localStream && currentCallID) queueCallInputReplacement(deviceID)
  }
)

watch(() => browserSoundState.waiting, enabled => {
  const runtime = audioRuntime
  if (!runtime) return
  runtime.ringback = Boolean(runtime.ringbackRequested && enabled)
  runtime.node.port.postMessage({ type: 'ringback', enabled: runtime.ringback, epoch: runtime.contextEpoch })
})
