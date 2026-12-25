<script setup lang="ts">
import {
  Activity,
  AudioLines,
  AlertTriangle,
  CheckCircle2,
  ChevronsDown,
  CircleHelp,
  Database,
  Download,
  LoaderCircle,
  LockKeyhole,
  MessageSquare,
  MicOff,
  Pause,
  PhoneCall,
  Play,
  RadioTower,
  RotateCw,
  Search,
  Server,
  Trash2,
  Volume2,
  XCircle
} from '@lucide/vue'
import { computed, nextTick, onBeforeUnmount, onMounted, ref, watch } from 'vue'
import { useI18n } from 'vue-i18n'
import { gateway } from '../api/client'
import { knownCallBearerLabel } from '../callBearer'
import type {
  DiagnosticActiveCall,
  DiagnosticLogEntry,
  DiagnosticLogLevel,
  DiagnosticLogQuery,
  DiagnosticsSnapshot,
  DeviceFeatureCapability,
  DiagnosticLineSummary,
  LineSummary
} from '../api/types'
import { useDebouncedCallback } from '../composables/useDebouncedCallback'
import { useInitialLoadBarrier } from '../composables/useInitialLoadBarrier'
import { audioState, refreshAudioDevices } from '../state/audio'
import { requestConfirmation } from '../state/confirmation'
import { useDiagnosticDevices } from '../state/diagnosticDevices'
import {
  bootstrapResource,
  lineLabel,
  lineName,
  loadBootstrap
} from '../state/workspace'
import {
  isRegisteredNetwork,
  registrationStateLabel
} from '../utils/operatorNetwork'
import {
  detailedServingTechnologyLabel,
  servingBandLabel,
  servingChannelLabel
} from '../utils/radioAccess'
import { useLoadFailure } from '../composables/useLoadFailure'
import LoadFailure from './LoadFailure.vue'
import SettingsLoadBoundary from './settings/SettingsLoadBoundary.vue'
import SelectControl from './SelectControl.vue'
import LoadingSkeletonBoundary from './skeletons/LoadingSkeletonBoundary.vue'
import SectionSkeleton from './skeletons/SectionSkeleton.vue'
import { errorResourceStatus, userErrorMessage } from '../utils/errorMessage'
import { callDirectionLabel, formatDateTime } from '../utils/format'

type SnapshotState = 'idle' | 'loading' | 'ready' | 'forbidden' | 'error'
type LogConnectionState =
  | 'connecting'
  | 'live'
  | 'reconnecting'
  | 'paused'

const { t } = useI18n()
const MAX_LOCAL_LOGS = 1000
const HISTORY_LIMIT = 500
const LOG_PAUSE_MS = 100
const SNAPSHOT_INTERVAL_MS = 10_000
const LOG_FILTER_DEBOUNCE_MS = 300

const snapshot = ref<DiagnosticsSnapshot | null>(null)
const snapshotState = ref<SnapshotState>('idle')
const snapshotError = ref('')
let snapshotLoad: Promise<void> | undefined
const { loading: initialLoading, waitFor: waitForInitialLoad } = useInitialLoadBarrier()
const logs = ref<DiagnosticLogEntry[]>([])
const logsLoading = ref(false)
const logsTruncated = ref(false)
const logError = ref('')
const logLevel = ref<DiagnosticLogLevel | ''>('')
const logComponent = ref('')
const logSearch = ref('')
const connectionState = ref<LogConnectionState>('connecting')
const paused = ref(false)
const autoFollow = ref(true)
const downloading = ref(false)
const logViewport = ref<HTMLElement | null>(null)
const lastSeenID = ref(0)
let arrivedLogs: DiagnosticLogEntry[] = []
const selectedDiagnosticLineID = ref('')
const retainedRecoveryLines = ref<Record<string, LineSummary>>({})
const {
  diagnosticDeviceResource,
  loadDiagnosticDeviceConfiguration,
  resetDiagnosticUSBDevice,
  refreshUnconfirmedDiagnosticDevices
} = useDiagnosticDevices()

let closeLogStream: (() => void) | null = null
let reconnectTimer: number | undefined
let snapshotTimer: number | undefined
let reconnectAttempt = 0
let streamGeneration = 0
let disposed = false

const statusLabel = computed(() => {
  switch (snapshot.value?.status) {
    case 'ok':
      return t('diagnostics.statusOK')
    case 'degraded':
      return t('diagnostics.statusDegraded')
    case 'unavailable':
      return t('diagnostics.statusUnavailable')
    default:
      return t('diagnostics.statusLoading')
  }
})

const browserAudioAvailable = computed(
  () => audioState.microphoneAccessStatus === 'granted'
)

const browserAudioTone = computed(() => {
  switch (audioState.microphoneAccessStatus) {
    case 'granted':
      return 'available'
    case 'prompt':
    case 'pending':
      return 'pending'
    case 'no-device':
      return 'warning'
    default:
      return 'unavailable'
  }
})

const browserAudioDetail = computed(() => {
  switch (audioState.microphoneAccessStatus) {
    case 'insecure-context':
      return t('diagnostics.httpsRequired')
    case 'unsupported':
      return t('diagnostics.audioProcessingUnsupported')
    case 'prompt':
      return t('diagnostics.microphonePermissionWaiting')
    case 'pending':
      return t('diagnostics.microphonePermissionRequesting')
    case 'granted':
      return t('diagnostics.audioAuthorized', {
        inputs: audioState.inputs.length,
        outputs: audioState.outputs.length
      })
    case 'denied':
      return t('diagnostics.microphoneBlocked')
    case 'no-device':
      return t('diagnostics.noMicrophone')
    default:
      return audioState.microphoneAccessError || t('diagnostics.audioInitializationFailed')
  }
})

const connectionLabel = computed(() => {
  const labels: Record<LogConnectionState, string> = {
    live: t('diagnostics.live'),
    connecting: t('diagnostics.connecting'),
    reconnecting: t('diagnostics.reconnecting'),
    paused: t('diagnostics.paused')
  }
  return labels[connectionState.value]
})

const runtimeErrors = computed(() => {
  const current = snapshot.value
  if (!current) return []
  return [
    { scope: t('diagnostics.database'), message: current.database.error },
    { scope: t('diagnostics.hostAgent'), message: current.host_agent.last_error },
    { scope: t('diagnostics.callRuntime'), message: current.call_runtime.error }
  ].filter((item): item is { scope: string; message: string } => Boolean(item.message))
})

const knownComponents = computed(() =>
  Array.from(new Set(logs.value.map(entry => entry.component))).sort((left, right) =>
    left.localeCompare(right)
  )
)

const diagnosticLines = computed(() =>
  (snapshot.value?.lines || []).filter(line => Boolean(line.id.trim()))
)
const diagnosticLineOptions = computed(() =>
  diagnosticLines.value.map(line => ({
    value: line.id,
    label: lineLabel(line)
  }))
)
const logLevelOptions = computed(() => [
  { value: '', label: t('diagnostics.allLevels') },
  { value: 'debug', label: t('diagnostics.levelDebug') },
  { value: 'info', label: t('diagnostics.levelInfo') },
  { value: 'warn', label: t('diagnostics.levelWarn') },
  { value: 'error', label: t('diagnostics.levelError') }
])
const logComponentOptions = computed(() => [
  { value: '', label: t('diagnostics.component') },
  ...knownComponents.value.map(component => ({
    value: component,
    label: component
  }))
])
const failedLines = computed(() =>
  diagnosticLines.value.filter(
    line => line.state?.trim().toLowerCase() === 'failed'
  )
)
const allDiagnosticLinesFailed = computed(
  () =>
    diagnosticLines.value.length > 0 &&
    failedLines.value.length === diagnosticLines.value.length
)
const diagnosticLineIDs = computed(() => diagnosticLines.value.map(line => line.id))
const availableRecoveryLines = computed<LineSummary[]>(() => {
  const unique = new Map<string, LineSummary>()
  const candidates = [
    ...diagnosticLines.value,
    ...(bootstrapResource.data?.lines || []),
    ...(bootstrapResource.data?.line_catalog || [])
  ]
  for (const line of candidates) {
    const lineID = line.id.trim()
    if (lineID && !unique.has(lineID)) unique.set(lineID, line)
  }
  return Array.from(unique.values())
})
const recoveryLineIDs = computed(() =>
  availableRecoveryLines.value.map(line => line.id)
)
const recoveryLines = computed<LineSummary[]>(() => {
  const current = [...availableRecoveryLines.value]
  const currentIDs = new Set(current.map(line => line.id))
  for (const line of Object.values(retainedRecoveryLines.value)) {
    if (!currentIDs.has(line.id)) current.push(line)
  }
  return current
})
const selectedDiagnosticLine = computed(() =>
  diagnosticLines.value.find(line => line.id === selectedDiagnosticLineID.value)
)
const selectedDiagnosticResource = computed(() =>
  selectedDiagnosticLineID.value
    ? diagnosticDeviceResource(selectedDiagnosticLineID.value)
    : null
)

function selectDiagnosticLine(lineID: string): void {
  selectedDiagnosticLineID.value = lineID
}

function selectLogLevel(level: string): void {
  logLevel.value = level as DiagnosticLogLevel | ''
}

function selectLogComponent(component: string): void {
  logComponent.value = component
}
const selectedDiagnosticHardware = computed(
  () => selectedDiagnosticResource.value?.hardware
)
const diagnosticCapabilities = computed<
  Array<{ id: string; label: string; capability: DeviceFeatureCapability }>
>(() => {
  const capabilities = selectedDiagnosticHardware.value?.capabilities
  if (!capabilities) return []
  return [
    { id: 'voice', label: t('diagnostics.callControl'), capability: capabilities.voice },
    {
      id: 'flight_mode',
      label: t('device.flightMode'),
      capability: capabilities.flight_mode
    },
    { id: 'vowifi', label: 'VoWiFi', capability: capabilities.vowifi },
    { id: 'volte', label: 'VoLTE', capability: capabilities.volte },
    { id: 'esim', label: 'eSIM', capability: capabilities.esim },
    { id: 'ussd', label: 'USSD', capability: capabilities.ussd },
    {
      id: 'connection_profile',
      label: t('device.connectionProfiles'),
      capability: capabilities.connection_profile
    },
    { id: 'radio', label: t('device.radio'), capability: capabilities.radio },
    {
      id: 'data_connection',
      label: t('device.mobileData'),
      capability: capabilities.data_connection
    },
    {
      id: 'at_terminal',
      label: t('diagnostics.capabilityAtTerminal'),
      capability: capabilities.at_terminal
    },
    {
      id: 'usb_reset',
      label: t('device.usbHardReset'),
      capability: capabilities.usb_reset
    }
  ]
})

function lineStateLabel(state?: string): string {
  switch (state?.toLowerCase()) {
    case 'connected':
      return t('lines.connected')
    case 'registered':
      return t('lines.registered')
    case 'enabled':
      return t('lines.enabled')
    case 'searching':
      return t('network.searching')
    case 'connecting':
      return t('diagnostics.stateConnecting')
    case 'disconnecting':
      return t('diagnostics.stateDisconnecting')
    case 'disabled':
      return t('lines.disabled')
    case 'disabling':
      return t('diagnostics.stateDisabling')
    case 'enabling':
      return t('diagnostics.stateEnabling')
    case 'locked':
      return t('lines.simLocked')
    case 'failed':
      return t('lines.failed')
    case 'initializing':
      return t('diagnostics.stateInitializing')
    default:
      return state || t('lines.unknownState')
  }
}

function lineFailureEvidence(line: LineSummary): string {
  const reason = line.failure_reason?.trim()
  const code = line.failure_reason_code
  if (reason && code !== undefined) return `${reason} · #${code}`
  if (reason) return reason
  if (code !== undefined) return `#${code}`
  return t('diagnostics.notReported')
}

function lineRegistrationLabel(line: LineSummary): string {
  return registrationStateLabel(line, lineStateLabel(line.state), key => t(key))
}

function lineStateTone(
  line: LineSummary
): 'positive' | 'warning' | 'negative' | 'neutral' {
  const modemState = line.state?.toLowerCase()
  if (modemState === 'failed' || modemState === 'locked') return 'negative'
  if (modemState === 'disabled') return 'neutral'
  if (isRegisteredNetwork(line)) return 'positive'

  if (line.registration_state_known) {
    switch (line.registration_state?.toLowerCase()) {
      case 'searching':
      case 'emergency-only':
        return 'warning'
      case 'denied':
        return 'negative'
      default:
        return 'neutral'
    }
  }

  switch (modemState) {
    case 'connected':
    case 'registered':
      return 'positive'
    case 'enabled':
    case 'searching':
    case 'connecting':
    case 'disconnecting':
    case 'disabling':
    case 'enabling':
    case 'initializing':
      return 'warning'
    default:
      return 'neutral'
  }
}

function lineSignalLabel(line: LineSummary): string {
  return line.signal_quality === undefined ? t('diagnostics.notReported') : `${line.signal_quality}%`
}

function lineRegistrationEvidence(line: DiagnosticLineSummary): string {
  if (!line.registration_state_known) return t('lines.unknownState')
  const state = line.registration_state || t('diagnostics.notReported')
  return `${state} · #${line.registration_state_code}`
}

function lineRadioEvidence(line: DiagnosticLineSummary): string {
  if (!line.radio_desired_enabled_known) return t('lines.unknownState')
  return line.radio_desired_enabled ? t('device.enabled') : t('device.disabled')
}

function lineAccessMask(line: DiagnosticLineSummary): string {
  if (line.access_technologies === undefined) return t('diagnostics.notReported')
  return `0x${line.access_technologies.toString(16).toUpperCase()}`
}

function lineAccessTechnologyEvidence(line: DiagnosticLineSummary): string {
  return (
    detailedServingTechnologyLabel(line.serving_radio, line.access_technologies) ||
    t('diagnostics.notReported')
  )
}

function lineBandEvidence(line: DiagnosticLineSummary): string {
  return servingBandLabel(line.serving_radio) || t('diagnostics.notReported')
}

function lineChannelEvidence(line: DiagnosticLineSummary): string {
  return servingChannelLabel(line.serving_radio) || t('diagnostics.notReported')
}

function lineSignalEvidence(line: DiagnosticLineSummary): string {
  const values = [lineSignalLabel(line)]
  if (line.signal_snr !== undefined) values.push(`SNR ${line.signal_snr} dB`)
  return values.join(' · ')
}

function capabilityStatus(capability: DeviceFeatureCapability): string {
  if (capability.writable) return t('device.readWrite')
  if (capability.readable) return t('device.readOnly')
  if (capability.supported && capability.implemented) {
    return t('device.temporarilyUnavailable')
  }
  if (capability.supported) return t('device.notImplemented')
  return t('device.unsupported')
}

function capabilityFlags(capability: DeviceFeatureCapability): string {
  return [
    `supported=${capability.supported}`,
    `implemented=${capability.implemented}`,
    `readable=${capability.readable}`,
    `writable=${capability.writable}`
  ].join(' · ')
}

function recoveryResource(line: LineSummary) {
  return diagnosticDeviceResource(line.id)
}

function usbResetCapability(line: LineSummary): DeviceFeatureCapability | undefined {
  return recoveryResource(line).hardware?.capabilities.usb_reset
}

function recoveryPending(line: LineSummary): boolean {
  const resource = recoveryResource(line)
  return resource.status === 'loading' || resource.resetting
}

function recoveryAvailable(line: LineSummary): boolean {
  if (!recoveryLineIDs.value.includes(line.id)) return false
  const capability = usbResetCapability(line)
  return Boolean(capability?.supported && capability.implemented && capability.writable)
}

function recoveryDetail(line: LineSummary): string {
  const resource = recoveryResource(line)
  if (resource.resetting) return t('device.usbResetRecovering')
  if (resource.error) return resource.error
  if (resource.status === 'idle' || resource.status === 'loading') {
    return t('common.loading')
  }
  const capability = usbResetCapability(line)
  if (!capability?.supported) return capability?.reason || t('device.unsupported')
  if (!capability.implemented) return capability.reason || t('device.notImplemented')
  if (!capability.writable) {
    return capability.reason || t('device.temporarilyUnavailable')
  }
  return t('device.usbResetDescription')
}

async function applyUSBReset(line: LineSummary): Promise<void> {
  if (!recoveryAvailable(line) || recoveryPending(line)) return
  const confirmed = await requestConfirmation({
    title: t('device.usbResetTitle'),
    message: t('device.usbResetMessage'),
    confirmLabel: t('device.usbHardReset'),
    tone: 'danger'
  })
  if (!confirmed) return
  retainedRecoveryLines.value = {
    ...retainedRecoveryLines.value,
    [line.id]: line
  }
  try {
    await resetDiagnosticUSBDevice(line.id)
    await loadSnapshot()
  } finally {
    if (recoveryLineIDs.value.includes(line.id)) {
      const retained = { ...retainedRecoveryLines.value }
      delete retained[line.id]
      retainedRecoveryLines.value = retained
    }
  }
}

function callLineLabel(call: DiagnosticActiveCall): string {
  const line = snapshot.value?.lines.find(candidate => candidate.id === call.line_id)
  return line ? lineLabel(line) : lineName(call.line_id)
}

function callPhaseLabel(phase: string): string {
  switch (phase) {
    case 'dialing':
      return t('calls.dialing')
    case 'ringing':
      return t('diagnostics.ringing')
    case 'connecting':
      return t('diagnostics.connectingCall')
    case 'active':
      return t('diagnostics.activeCall')
    case 'ending':
      return t('diagnostics.endingCall')
    case 'ended':
      return t('diagnostics.endedCall')
    case 'failed':
      return t('diagnostics.failedCall')
    default:
      return phase || t('lines.unknownState')
  }
}

function callBearerLabel(bearer: string): string {
  return knownCallBearerLabel(bearer) || bearer || t('diagnostics.bearerUnknown')
}

function audioDescription(call: DiagnosticActiveCall): string {
  if (call.phase !== 'active') return t('diagnostics.audioAfterConnect')
  if (!call.media_available) return t('diagnostics.modemAudioUnavailable')
  const values = [
    call.audio_encoding,
    call.audio_resolution,
    call.audio_rate ? `${call.audio_rate / 1000} kHz` : ''
  ].filter(Boolean)
  return values.length ? values.join(' · ') : t('diagnostics.audioAvailable')
}

function callAudioUnavailable(call: DiagnosticActiveCall): boolean {
  return call.phase === 'active' && !call.media_available
}

function formatTimestamp(value: string, timeOnly = false): string {
  // An unparseable value comes back unchanged; only an empty one needs the dash.
  return formatDateTime(value, timeOnly ? 'logTime' : 'log') || '—'
}

function formatFields(fields?: Record<string, unknown>): string {
  if (!fields) return ''
  return Object.entries(fields)
    .sort(([left], [right]) => left.localeCompare(right))
    .map(([key, value]) => {
      if (typeof value === 'string') return `${key}=${value}`
      try {
        return `${key}=${JSON.stringify(value)}`
      } catch {
        return `${key}=${String(value)}`
      }
    })
    .join(' ')
}

function currentLogQuery(after?: number): DiagnosticLogQuery {
  return {
    limit: HISTORY_LIMIT,
    ...(after && after > 0 ? { after } : {}),
    ...(logLevel.value ? { level: logLevel.value } : {}),
    ...(logComponent.value.trim() ? { component: logComponent.value.trim() } : {}),
    ...(logSearch.value.trim() ? { search: logSearch.value.trim() } : {})
  }
}

function closeStream(): void {
  closeLogStream?.()
  closeLogStream = null
  arrivedLogs = []
  if (reconnectTimer !== undefined) {
    window.clearTimeout(reconnectTimer)
    reconnectTimer = undefined
  }
}

async function scrollToLatest(): Promise<void> {
  if (!autoFollow.value) return
  await nextTick()
  const viewport = logViewport.value
  if (viewport) viewport.scrollTop = viewport.scrollHeight
}

// The stream can bring thousands of lines at once, and drawing the list takes its time.
function appendLog(entry: DiagnosticLogEntry): void {
  if (arrivedLogs.push(entry) === 1) window.setTimeout(showArrivedLogs, LOG_PAUSE_MS)
}

function showArrivedLogs(): void {
  const newest = arrivedLogs.at(-1)
  if (!newest) return
  const byID = new Map([...logs.value, ...arrivedLogs].map(entry => [entry.id, entry]))
  arrivedLogs = []
  logs.value = [...byID.values()].sort((left, right) => left.id - right.id).slice(-MAX_LOCAL_LOGS)
  lastSeenID.value = Math.max(lastSeenID.value, newest.id)
  logError.value = ''
  void scrollToLatest()
}

function scheduleReconnect(generation: number): void {
  if (disposed || paused.value || generation !== streamGeneration) return
  connectionState.value = 'reconnecting'
  const delay = Math.min(10_000, 1000 * 2 ** reconnectAttempt)
  reconnectAttempt += 1
  reconnectTimer = window.setTimeout(() => {
    reconnectTimer = undefined
    connectLogStream(generation)
  }, delay)
}

function connectLogStream(generation = streamGeneration): void {
  if (disposed || paused.value || generation !== streamGeneration) return
  closeStream()
  connectionState.value = reconnectAttempt > 0 ? 'reconnecting' : 'connecting'
  closeLogStream = gateway.subscribeDiagnosticLogs(currentLogQuery(lastSeenID.value), {
    onOpen() {
      if (generation !== streamGeneration || disposed) return
      reconnectAttempt = 0
      connectionState.value = 'live'
      logError.value = ''
    },
    onEntry(entry) {
      if (generation !== streamGeneration || disposed || paused.value) return
      appendLog(entry)
    },
    onReset(oldestID, _newestID) {
      if (generation !== streamGeneration || disposed) return
      logs.value = []
      logsTruncated.value = true
      lastSeenID.value = oldestID > 0 ? oldestID - 1 : 0
    },
    onError(error) {
      if (generation !== streamGeneration || disposed || paused.value) return
      closeLogStream = null
      logError.value = userErrorMessage(error, t('diagnostics.logStreamInterrupted'))
      scheduleReconnect(generation)
    }
  })
}

function loadSnapshot(): Promise<void> {
  snapshotLoad ??= readSnapshot().finally(() => { snapshotLoad = undefined })
  return snapshotLoad
}

async function readSnapshot(): Promise<void> {
  if (!snapshot.value) snapshotState.value = 'loading'
  try {
    const current = await gateway.getDiagnostics()
    snapshot.value = current
    snapshotState.value = 'ready'
    snapshotError.value = ''
    void refreshUnconfirmedDiagnosticDevices(recoveryLineIDs.value)
  } catch (error) {
    snapshotError.value = userErrorMessage(error, t('diagnostics.snapshotFailed'))
    if (snapshot.value) {
      snapshotState.value = 'ready'
      return
    }
    snapshotState.value = errorResourceStatus(error)
  }
}

const snapshotFailureQuiet = useLoadFailure(() => !snapshot.value && snapshotState.value !== 'forbidden', loadSnapshot)

async function loadLogs(): Promise<void> {
  const generation = ++streamGeneration
  closeStream()
  reconnectAttempt = 0
  logsLoading.value = true
  logError.value = ''
  if (!paused.value) connectionState.value = 'connecting'
  try {
    const page = await gateway.listDiagnosticLogs(currentLogQuery())
    if (generation !== streamGeneration || disposed) return
    logs.value = page.entries.slice(-MAX_LOCAL_LOGS)
    logsTruncated.value = page.truncated || page.entries.length > MAX_LOCAL_LOGS
    lastSeenID.value = Math.max(
      page.newest_id,
      ...page.entries.map(entry => entry.id),
      0
    )
    await scrollToLatest()
    if (paused.value) {
      connectionState.value = 'paused'
    } else {
      connectLogStream(generation)
    }
  } catch (error) {
    if (generation !== streamGeneration || disposed) return
    logError.value = userErrorMessage(error, t('diagnostics.logsFailed'))
    scheduleReconnect(generation)
  } finally {
    if (generation === streamGeneration) logsLoading.value = false
  }
}

function togglePause(): void {
  paused.value = !paused.value
  if (paused.value) {
    closeStream()
    connectionState.value = 'paused'
    return
  }
  reconnectAttempt = 0
  connectLogStream()
}

function clearLocalLogs(): void {
  logs.value = []
  logsTruncated.value = false
}

async function downloadLogs(): Promise<void> {
  if (downloading.value) return
  downloading.value = true
  logError.value = ''
  try {
    const blob = await gateway.downloadDiagnosticLogs(currentLogQuery())
    const url = URL.createObjectURL(blob)
    const link = document.createElement('a')
    link.href = url
    link.download = `modemdeck-logs-${new Date().toISOString().replace(/[:.]/g, '-')}.ndjson`
    document.body.append(link)
    link.click()
    link.remove()
    URL.revokeObjectURL(url)
  } catch (error) {
    logError.value = userErrorMessage(error, t('diagnostics.downloadFailed'))
  } finally {
    downloading.value = false
  }
}

function handleLogScroll(): void {
  const viewport = logViewport.value
  if (!viewport || !autoFollow.value) return
  if (viewport.scrollHeight - viewport.scrollTop - viewport.clientHeight > 72) {
    autoFollow.value = false
  }
}

const logFilterReload = useDebouncedCallback(() => {
  void loadLogs()
}, LOG_FILTER_DEBOUNCE_MS)

watch([logLevel, logComponent, logSearch], () => logFilterReload.schedule())

watch(autoFollow, enabled => {
  if (enabled) void scrollToLatest()
})

watch(
  () =>
    `${recoveryLineIDs.value.join('\u0000')}\u0001${diagnosticLineIDs.value.join('\u0000')}`,
  () => {
    const retained = { ...retainedRecoveryLines.value }
    let retainedChanged = false
    for (const lineID of recoveryLineIDs.value) {
      if (!retained[lineID] || recoveryResource(retained[lineID]).resetting) continue
      delete retained[lineID]
      retainedChanged = true
    }
    if (retainedChanged) retainedRecoveryLines.value = retained
    if (!diagnosticLineIDs.value.includes(selectedDiagnosticLineID.value)) {
      selectedDiagnosticLineID.value = diagnosticLineIDs.value[0] || ''
    }
    for (const lineID of recoveryLineIDs.value) {
      void loadDiagnosticDeviceConfiguration(lineID)
    }
  },
  { immediate: true }
)

async function loadInitialDiagnostics(): Promise<void> {
  await Promise.allSettled([
    loadSnapshot(),
    loadLogs(),
    loadBootstrap(),
    refreshAudioDevices()
  ])
  await nextTick()
  await Promise.allSettled(
    recoveryLineIDs.value.map(lineID =>
      loadDiagnosticDeviceConfiguration(lineID)
    )
  )
}

onMounted(() => {
  void waitForInitialLoad([() => loadInitialDiagnostics()])
  snapshotTimer = window.setInterval(() => {
    void loadSnapshot()
  }, SNAPSHOT_INTERVAL_MS)
})

onBeforeUnmount(() => {
  disposed = true
  streamGeneration += 1
  closeStream()
  logFilterReload.cancel()
  if (snapshotTimer !== undefined) window.clearInterval(snapshotTimer)
})
</script>

<template>
  <section class="diagnostics-panel" :aria-label="t('settings.diagnostics')">
    <SettingsLoadBoundary
      :loading="initialLoading"
      :loading-title="t('diagnostics.loadingStatus')"
      loading-shape="diagnostics"
    >
      <section class="diagnostics-section">
        <header class="section-heading">
          <div>
            <h3>{{ t('diagnostics.runtimeStatus') }}</h3>
          </div>
          <span
            v-if="snapshot"
            class="overall-status"
            :class="`is-${snapshot.status}`"
          >
            <Activity :size="15" />
            {{ statusLabel }}
          </span>
        </header>

        <div v-if="!snapshot && !snapshotFailureQuiet" class="runtime-errors" role="alert">
          <p v-if="snapshotState !== 'loading'">
            <AlertTriangle :size="15" />
            <strong>
              {{
                snapshotState === 'forbidden'
                  ? t('diagnostics.viewForbidden')
                  : t('diagnostics.snapshotFailed')
              }}
            </strong>
            <span v-if="snapshotError">{{ snapshotError }}</span>
          </p>
          <button
            v-if="snapshotState !== 'forbidden'"
            class="text-button"
            type="button"
            :disabled="snapshotState === 'loading'"
            @click="loadSnapshot"
          >
            <LoaderCircle
              v-if="snapshotState === 'loading'"
              class="spin"
              :size="15"
            />
            {{
              snapshotState === 'loading'
                ? t('common.loading')
                : t('common.retry')
            }}
          </button>
        </div>

        <LoadFailure v-if="snapshot && snapshotError" @retry="loadSnapshot">
          <p class="inline-error" role="alert">
            <AlertTriangle :size="15" />
            {{ snapshotError }}
          </p>
        </LoadFailure>

        <div v-if="runtimeErrors.length" class="runtime-errors">
          <p v-for="error in runtimeErrors" :key="error.scope">
            <AlertTriangle :size="15" />
            <strong>{{ error.scope }}</strong>
            <span>{{ error.message }}</span>
          </p>
        </div>

        <section
          v-if="failedLines.length > 0"
          class="line-health-alert"
          :class="{ 'is-degraded': !allDiagnosticLinesFailed }"
          role="alert"
        >
          <header class="line-health-alert__summary">
            <span class="line-health-alert__icon">
              <XCircle v-if="allDiagnosticLinesFailed" :size="19" />
              <AlertTriangle v-else :size="19" />
            </span>
            <span>
              <strong>
                {{
                  allDiagnosticLinesFailed
                    ? t('diagnostics.allLinesFailed')
                    : t('diagnostics.someLinesFailed')
                }}
              </strong>
              <small>
                {{
                  allDiagnosticLinesFailed
                    ? t('diagnostics.allLinesFailedDetail')
                    : t('diagnostics.someLinesFailedDetail', {
                        failed: failedLines.length,
                        total: diagnosticLines.length
                      })
                }}
              </small>
            </span>
            <strong class="line-health-alert__count">
              {{
                t('diagnostics.failedLineCount', {
                  failed: failedLines.length,
                  total: diagnosticLines.length
                })
              }}
            </strong>
          </header>

          <div class="line-health-alert__lines">
            <article v-for="line in failedLines" :key="line.id">
              <span class="line-health-alert__identity">
                <strong>{{ lineLabel(line) }}</strong>
                <small>{{ line.endpoint_id || line.id }}</small>
                <code>{{ lineFailureEvidence(line) }}</code>
              </span>
              <span class="line-state is-negative">
                {{ lineStateLabel(line.state) }}
              </span>
            </article>
          </div>
        </section>

        <div class="service-grid">
          <article
            v-if="snapshot"
            class="service-status"
            :class="{ 'is-unavailable': !snapshot.database.available }"
          >
            <span class="service-status__icon"><Database :size="19" /></span>
            <span>
              <strong>{{ t('diagnostics.database') }}</strong>
              <small>
                {{
                  snapshot.database.available
                    ? t('diagnostics.available')
                    : t('diagnostics.unavailable')
                }}
              </small>
            </span>
            <CheckCircle2 v-if="snapshot.database.available" :size="18" />
            <XCircle v-else :size="18" />
          </article>
          <article
            v-if="snapshot"
            class="service-status"
            :class="{ 'is-unavailable': !snapshot.host_agent.connected }"
          >
            <span class="service-status__icon"><Server :size="19" /></span>
            <span>
              <strong>{{ t('diagnostics.hostAgent') }}</strong>
              <small>
                {{
                  snapshot.host_agent.connected
                    ? t('diagnostics.connected')
                    : t('diagnostics.disconnectedStatus')
                }}
              </small>
            </span>
            <CheckCircle2 v-if="snapshot.host_agent.connected" :size="18" />
            <XCircle v-else :size="18" />
          </article>
          <article
            v-if="snapshot"
            class="service-status"
            :class="{ 'is-unavailable': !snapshot.call_runtime.available }"
          >
            <span class="service-status__icon"><PhoneCall :size="19" /></span>
            <span>
              <strong>{{ t('diagnostics.callRuntime') }}</strong>
              <small>
                {{
                  snapshot.call_runtime.available
                    ? t('diagnostics.available')
                    : t('diagnostics.unavailable')
                }}
              </small>
            </span>
            <CheckCircle2 v-if="snapshot.call_runtime.available" :size="18" />
            <XCircle v-else :size="18" />
          </article>
          <article
            class="service-status"
            :class="`is-${browserAudioTone}`"
          >
            <span class="service-status__icon"><AudioLines :size="19" /></span>
            <span>
              <strong>{{ t('diagnostics.browserAudio') }}</strong>
              <small>{{ browserAudioDetail }}</small>
            </span>
            <CheckCircle2 v-if="browserAudioAvailable" :size="18" />
            <LoaderCircle
              v-else-if="audioState.microphoneAccessStatus === 'pending'"
              class="spin"
              :size="18"
            />
            <CircleHelp
              v-else-if="audioState.microphoneAccessStatus === 'prompt'"
              :size="18"
            />
            <LockKeyhole
              v-else-if="
                audioState.microphoneAccessStatus === 'insecure-context' ||
                audioState.microphoneAccessStatus === 'denied'
              "
              :size="18"
            />
            <MicOff
              v-else-if="
                audioState.microphoneAccessStatus === 'unsupported' ||
                audioState.microphoneAccessStatus === 'no-device'
              "
              :size="18"
            />
            <AlertTriangle v-else :size="18" />
          </article>
        </div>

        <dl v-if="snapshot" class="agent-facts">
          <div>
            <dt>{{ t('diagnostics.hardwareService') }}</dt>
            <dd>{{ snapshot.host_agent.provider || '—' }}</dd>
          </div>
          <div>
            <dt>{{ t('diagnostics.agentVersion') }}</dt>
            <dd>{{ snapshot.host_agent.agent_version || '—' }}</dd>
          </div>
          <div>
            <dt>{{ t('diagnostics.runtimeVersion') }}</dt>
            <dd>{{ snapshot.host_agent.runtime_version || '—' }}</dd>
          </div>
          <div>
            <dt>{{ t('diagnostics.buildRevision') }}</dt>
            <dd>{{ snapshot.host_agent.revision || '—' }}</dd>
          </div>
        </dl>
      </section>

      <section v-if="snapshot" class="diagnostics-section">
        <header class="section-heading line-evidence-heading">
          <div>
            <h3>{{ t('diagnostics.deviceEvidence') }}</h3>
            <span>{{ t('diagnostics.lineCount', { count: snapshot.lines.length }) }}</span>
          </div>
          <SelectControl
            v-if="diagnosticLines.length > 1"
            class="diagnostic-line-select"
            :model-value="selectedDiagnosticLineID"
            :options="diagnosticLineOptions"
            :label="t('diagnostics.deviceEvidence')"
            compact
            @change="selectDiagnosticLine"
          />
        </header>

        <article v-if="selectedDiagnosticLine" class="line-evidence">
          <header class="line-evidence__header">
            <span class="line-evidence__icon"><RadioTower :size="18" /></span>
            <span class="line-evidence__identity">
              <strong>{{ lineLabel(selectedDiagnosticLine) }}</strong>
              <small>{{ selectedDiagnosticLine.endpoint_id || selectedDiagnosticLine.id }}</small>
            </span>
            <span
              class="line-state"
              :class="`is-${lineStateTone(selectedDiagnosticLine)}`"
            >
              {{ lineRegistrationLabel(selectedDiagnosticLine) }}
            </span>
          </header>

          <dl class="line-evidence__facts">
            <div>
              <dt>{{ t('diagnostics.lineID') }}</dt>
              <dd><code>{{ selectedDiagnosticLine.id }}</code></dd>
            </div>
            <div>
              <dt>{{ t('diagnostics.endpointID') }}</dt>
              <dd>
                <code>
                  {{
                    selectedDiagnosticLine.endpoint_id ||
                    t('diagnostics.notReported')
                  }}
                </code>
              </dd>
            </div>
            <div>
              <dt>{{ t('diagnostics.modemState') }}</dt>
              <dd><code>{{ selectedDiagnosticLine.state || t('diagnostics.notReported') }}</code></dd>
            </div>
            <div v-if="selectedDiagnosticLine.state?.toLowerCase() === 'failed'">
              <dt>{{ t('diagnostics.failureReason') }}</dt>
              <dd><code>{{ lineFailureEvidence(selectedDiagnosticLine) }}</code></dd>
            </div>
            <div>
              <dt>{{ t('diagnostics.registrationEvidence') }}</dt>
              <dd><code>{{ lineRegistrationEvidence(selectedDiagnosticLine) }}</code></dd>
            </div>
            <div>
              <dt>{{ t('device.radio') }}</dt>
              <dd>{{ lineRadioEvidence(selectedDiagnosticLine) }}</dd>
            </div>
            <div>
              <dt>{{ t('device.accessTechnology') }}</dt>
              <dd><code>{{ lineAccessTechnologyEvidence(selectedDiagnosticLine) }}</code></dd>
            </div>
            <div>
              <dt>{{ t('device.currentBand') }}</dt>
              <dd><code>{{ lineBandEvidence(selectedDiagnosticLine) }}</code></dd>
            </div>
            <div>
              <dt>{{ t('diagnostics.radioChannel') }}</dt>
              <dd><code>{{ lineChannelEvidence(selectedDiagnosticLine) }}</code></dd>
            </div>
            <div>
              <dt>{{ t('diagnostics.accessMask') }}</dt>
              <dd><code>{{ lineAccessMask(selectedDiagnosticLine) }}</code></dd>
            </div>
            <div>
              <dt>{{ t('diagnostics.signalStrength') }}</dt>
              <dd>{{ lineSignalEvidence(selectedDiagnosticLine) }}</dd>
            </div>
            <template v-if="selectedDiagnosticHardware">
              <div>
                <dt>{{ t('diagnostics.configurationRevision') }}</dt>
                <dd><code>{{ selectedDiagnosticHardware.revision }}</code></dd>
              </div>
              <div>
                <dt>{{ t('diagnostics.powerState') }}</dt>
                <dd>
                  <code>
                    {{
                      selectedDiagnosticHardware.radio.power_state ||
                      t('diagnostics.notReported')
                    }}
                    · #{{ selectedDiagnosticHardware.radio.power_state_code }}
                  </code>
                </dd>
              </div>
              <div>
                <dt>{{ t('diagnostics.networkRuntime') }}</dt>
                <dd>
                  {{
                    selectedDiagnosticHardware.network_enabled
                      ? t('device.enabled')
                      : t('device.disabled')
                  }}
                </dd>
              </div>
              <div v-if="selectedDiagnosticHardware.voice_verification">
                <dt>{{ t('diagnostics.usbCallControl') }}</dt>
                <dd>
                  <code>
                    {{ selectedDiagnosticHardware.voice_verification.usb_configuration }}
                  </code>
                </dd>
              </div>
              <div v-if="selectedDiagnosticHardware.voice_verification">
                <dt>{{ t('diagnostics.usbAudioRoute') }}</dt>
                <dd>
                  <code>
                    {{ selectedDiagnosticHardware.voice_verification.media_routing }}
                  </code>
                </dd>
              </div>
            </template>
          </dl>

          <section class="capability-evidence">
            <header>
              <h4>{{ t('device.capabilities') }}</h4>
              <small v-if="selectedDiagnosticResource?.status === 'loading'">
                {{ t('common.loading') }}
              </small>
            </header>

            <p
              v-if="selectedDiagnosticResource?.error"
              class="inline-error"
              role="alert"
            >
              <AlertTriangle :size="15" />
              {{ selectedDiagnosticResource.error }}
            </p>
            <div v-else-if="diagnosticCapabilities.length" class="diagnostic-capability-grid">
              <article v-for="item in diagnosticCapabilities" :key="item.id">
                <span class="diagnostic-capability__title">
                  <CheckCircle2 v-if="item.capability.readable" :size="15" />
                  <XCircle v-else :size="15" />
                  {{ item.label }}
                </span>
                <strong>{{ capabilityStatus(item.capability) }}</strong>
                <code>{{ item.capability.backend || 'backend=unknown' }}</code>
                <small v-if="item.capability.reason">{{ item.capability.reason }}</small>
                <code class="diagnostic-capability__flags">
                  {{ capabilityFlags(item.capability) }}
                </code>
              </article>
            </div>
            <p v-else class="empty-row">{{ t('diagnostics.notReported') }}</p>
          </section>
        </article>
        <p v-else class="empty-row">{{ t('diagnostics.noLines') }}</p>
      </section>

      <section class="diagnostics-section">
        <header class="section-heading">
          <div>
            <h3>{{ t('device.faultRecovery') }}</h3>
            <span>{{ t('device.usbResetDescription') }}</span>
          </div>
        </header>

        <div v-if="recoveryLines.length" class="recovery-list">
          <article
            v-for="line in recoveryLines"
            :key="line.id"
            class="recovery-action"
          >
            <span class="recovery-action__icon"><RotateCw :size="18" /></span>
            <span class="recovery-action__identity">
              <strong>{{ lineLabel(line) }}</strong>
              <small>{{ recoveryDetail(line) }}</small>
            </span>
            <button
              class="primary-action recovery-action__button"
              type="button"
              :disabled="recoveryPending(line) || !recoveryAvailable(line)"
              @click="applyUSBReset(line)"
            >
              <LoaderCircle
                v-if="recoveryPending(line)"
                class="spin"
                :size="16"
              />
              <RotateCw v-else :size="16" />
              {{ t('device.usbHardReset') }}
            </button>
          </article>
        </div>
        <LoadFailure
          v-else-if="
            !snapshot &&
            (bootstrapResource.status === 'error' ||
              bootstrapResource.status === 'forbidden')
          "
          :forbidden="bootstrapResource.status === 'forbidden'"
          @retry="loadBootstrap(true)"
        >
          <div class="runtime-errors" role="alert">
            <p>
              <AlertTriangle :size="15" />
              <strong>{{ t('runtime.requestFailed') }}</strong>
              <span v-if="bootstrapResource.error">{{ bootstrapResource.error }}</span>
            </p>
            <button
              v-if="bootstrapResource.status === 'error'"
              class="text-button"
              type="button"
              @click="loadBootstrap(true)"
            >
              {{ t('common.retry') }}
            </button>
          </div>
        </LoadFailure>
        <p
          v-else-if="bootstrapResource.status === 'loading'"
          class="empty-row"
        >
          {{ t('common.loading') }}
        </p>
        <p v-else class="empty-row">{{ t('diagnostics.noLines') }}</p>
      </section>

      <section v-if="snapshot" class="diagnostics-section">
        <header class="section-heading">
          <div>
            <h3>{{ t('diagnostics.currentCalls') }}</h3>
            <span>{{ t('diagnostics.callCount', { count: snapshot.active_calls.length }) }}</span>
          </div>
        </header>
        <div v-if="snapshot.active_calls.length" class="active-call-list">
          <article v-for="call in snapshot.active_calls" :key="call.id" class="active-call">
            <span class="active-call__icon"><PhoneCall :size="18" /></span>
            <span class="active-call__identity">
              <strong>{{ callLineLabel(call) }}</strong>
              <small>
                {{ callDirectionLabel(call.direction, { style: 'diagnostic' }) }} ·
                {{ callPhaseLabel(call.phase) }} ·
                {{ callBearerLabel(call.bearer) }}
              </small>
            </span>
            <span
              class="active-call__audio"
              :class="{ 'is-unavailable': callAudioUnavailable(call) }"
            >
              <Volume2 :size="15" />
              {{ audioDescription(call) }}
            </span>
          </article>
        </div>
        <p v-else class="empty-row">{{ t('diagnostics.noActiveCalls') }}</p>
      </section>

    <section class="diagnostics-section log-section">
      <header class="section-heading log-heading">
        <div>
          <h3>{{ t('diagnostics.runtimeLogs') }}</h3>
          <span class="connection-state" :class="`is-${connectionState}`">
            <span />
            {{ connectionLabel }}
          </span>
        </div>
        <div class="log-actions">
          <label class="follow-control">
            <input v-model="autoFollow" class="ui-check" type="checkbox" />
            <ChevronsDown :size="15" />
            <span>{{ t('diagnostics.autoFollow') }}</span>
          </label>
          <button
            class="diagnostic-action"
            type="button"
            :title="paused ? t('diagnostics.resumeLogs') : t('diagnostics.pauseLogs')"
            :aria-label="paused ? t('diagnostics.resumeLogs') : t('diagnostics.pauseLogs')"
            @click="togglePause"
          >
            <Play v-if="paused" :size="17" />
            <Pause v-else :size="17" />
          </button>
          <button
            class="diagnostic-action"
            type="button"
            :title="t('diagnostics.clearLogs')"
            :aria-label="t('diagnostics.clearLogs')"
            :disabled="logs.length === 0"
            @click="clearLocalLogs"
          >
            <Trash2 :size="17" />
          </button>
          <button
            class="diagnostic-action"
            type="button"
            :title="t('diagnostics.downloadLogs')"
            :aria-label="t('diagnostics.downloadLogs')"
            :disabled="downloading"
            @click="downloadLogs"
          >
            <LoaderCircle v-if="downloading" class="spin" :size="17" />
            <Download v-else :size="17" />
          </button>
        </div>
      </header>

      <div class="log-filters">
        <SelectControl
          :model-value="logLevel"
          :options="logLevelOptions"
          :label="t('diagnostics.logLevel')"
          compact
          @change="selectLogLevel"
        />
        <div class="filter-input">
          <Server :size="15" />
          <SelectControl
            :model-value="logComponent"
            :options="logComponentOptions"
            :label="t('diagnostics.component')"
            compact
            @change="selectLogComponent"
          />
        </div>
        <label class="filter-input filter-input--search">
          <Search :size="15" />
          <span class="sr-only">{{ t('diagnostics.searchLogs') }}</span>
          <input
            v-model="logSearch"
            type="search"
            maxlength="200"
            :placeholder="t('diagnostics.searchLogs')"
            :aria-label="t('diagnostics.searchLogs')"
          />
        </label>
      </div>

      <LoadFailure v-if="logError" @retry="loadLogs">
        <p class="inline-error" role="alert">
          <AlertTriangle :size="15" />
          {{ logError }}
        </p>
      </LoadFailure>
      <p v-if="logsTruncated" class="log-notice">{{ t('diagnostics.truncatedLogs') }}</p>

      <div
        ref="logViewport"
        class="log-viewport"
        role="log"
        aria-live="polite"
        @scroll.passive="handleLogScroll"
      >
        <LoadingSkeletonBoundary :loading="logsLoading && logs.length === 0">
          <template #skeleton>
            <SectionSkeleton
              :label="t('diagnostics.loadingLogs')"
              variant="lines"
              :rows="8"
            />
          </template>
          <div v-if="logs.length === 0" class="log-empty">
            <MessageSquare :size="18" />
            {{ t('diagnostics.emptyLogs') }}
          </div>
          <article
            v-for="entry in logs"
            v-else
            :key="entry.id"
            class="log-entry"
            :class="`is-${entry.level}`"
          >
            <time :datetime="entry.timestamp">{{ formatTimestamp(entry.timestamp, true) }}</time>
            <span class="log-level">{{ entry.level }}</span>
            <span class="log-component">
              {{ entry.source ? `${entry.source} · ${entry.component}` : entry.component }}
            </span>
            <span class="log-message">{{ entry.message }}</span>
            <code v-if="entry.fields && Object.keys(entry.fields).length">
              {{ formatFields(entry.fields) }}
            </code>
            <small v-if="entry.caller">{{ entry.caller }}</small>
          </article>
        </LoadingSkeletonBoundary>
      </div>
    </section>
    </SettingsLoadBoundary>
  </section>
</template>

<style scoped>
.diagnostics-panel {
  display: grid;
  width: 100%;
  min-width: 0;
  gap: 26px;
}

.diagnostics-section {
  min-width: 0;
}

.section-heading {
  display: flex;
  min-height: 40px;
  align-items: flex-start;
  justify-content: space-between;
  gap: var(--space-4);
  padding-bottom: 11px;
  border-bottom: 1px solid var(--border);
}

.section-heading > div:first-child {
  display: flex;
  min-width: 0;
  align-items: center;
  gap: 10px;
}

.section-heading h3 {
  margin: 0;
  color: var(--text);
  font-size: var(--text-md);
  text-transform: none;
}

.section-heading span {
  color: var(--muted);
  font-size: var(--text-xs);
}

.overall-status,
.connection-state {
  display: inline-flex;
  flex: 0 0 auto;
  align-items: center;
  gap: 6px;
  color: var(--accent-strong);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
}

.overall-status.is-ok,
.connection-state.is-live {
  color: var(--success);
}

.overall-status.is-degraded,
.connection-state.is-reconnecting,
.connection-state.is-connecting {
  color: var(--warning);
}

.overall-status.is-unavailable {
  color: var(--danger);
}

.connection-state > span {
  width: 7px;
  height: 7px;
  color: inherit;
  background: currentColor;
  border-radius: 50%;
}

.connection-state.is-paused {
  color: var(--muted);
}

.service-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  border-bottom: 1px solid var(--border);
}

.service-status {
  display: grid;
  min-width: 0;
  min-height: 76px;
  grid-template-columns: 34px minmax(0, 1fr) auto;
  align-items: center;
  gap: 10px;
  padding: 12px 16px;
  color: var(--accent-strong);
  border-right: 1px solid var(--border);
}

.service-status:nth-child(2n) {
  border-right: 0;
}

.service-status:nth-child(n + 3) {
  border-top: 1px solid var(--border);
}

.service-status:only-child {
  grid-column: 1 / -1;
  border-right: 0;
}

.service-status.is-unavailable {
  color: var(--danger);
}

.service-status.is-pending,
.service-status.is-warning {
  color: var(--warning);
}

.service-status__icon {
  display: grid;
  width: 34px;
  height: 34px;
  place-items: center;
  color: currentColor;
  background: var(--surface-hover);
  border-radius: 50%;
}

.service-status > span:nth-child(2) {
  display: flex;
  min-width: 0;
  flex-direction: column;
  gap: 3px;
}

.service-status strong {
  overflow: hidden;
  color: var(--text);
  font-size: var(--text-sm);
  text-overflow: ellipsis;
  white-space: nowrap;
}

.service-status small {
  color: currentColor;
  font-size: var(--text-xs);
}

.agent-facts {
  display: grid;
  grid-template-columns: repeat(4, minmax(0, 1fr));
  margin: 0;
  border-bottom: 1px solid var(--border);
}

.agent-facts > div {
  min-width: 0;
  padding: 11px 12px;
}

.agent-facts dt {
  color: var(--muted);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
}

.agent-facts dd {
  margin: 4px 0 0;
  overflow: hidden;
  font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
  font-size: var(--text-sm);
  text-overflow: ellipsis;
  white-space: nowrap;
}

.runtime-errors {
  display: grid;
  gap: 7px;
  margin-top: var(--space-3);
  padding: 10px 12px;
  background: var(--danger-soft);
  border-left: 3px solid var(--danger);
  border-radius: var(--radius-xs);
}

.runtime-errors p,
.inline-error {
  display: flex;
  min-width: 0;
  align-items: flex-start;
  gap: 7px;
  color: var(--danger);
  font-size: var(--text-xs);
  line-height: 1.45;
}

.runtime-errors svg,
.inline-error svg {
  flex: 0 0 auto;
  margin-top: 1px;
}

.runtime-errors strong {
  flex: 0 0 auto;
}

.runtime-errors span {
  min-width: 0;
  overflow-wrap: anywhere;
}

.runtime-errors > .text-button {
  width: fit-content;
  justify-self: start;
}

.line-health-alert {
  display: grid;
  gap: 10px;
  margin: 12px 0;
  padding: var(--space-3);
  color: var(--danger);
  background: var(--danger-soft);
  border-left: 3px solid var(--danger);
  border-radius: var(--radius-xs);
}

.line-health-alert.is-degraded {
  color: var(--warning-strong);
  background: var(--warning-soft);
  border-color: var(--warning-border);
}

.line-health-alert__summary {
  display: grid;
  min-width: 0;
  grid-template-columns: 34px minmax(0, 1fr) auto;
  align-items: center;
  gap: 10px;
}

.line-health-alert__icon {
  display: grid;
  width: 32px;
  height: 32px;
  place-items: center;
  color: currentColor;
  background: var(--surface);
  border-radius: 50%;
}

.line-health-alert__summary > span:nth-child(2),
.line-health-alert__identity {
  display: flex;
  min-width: 0;
  flex-direction: column;
  gap: 2px;
}

.line-health-alert__summary strong {
  color: var(--text);
  font-size: var(--text-sm);
}

.line-health-alert__summary small {
  color: currentColor;
  font-size: var(--text-xs);
  line-height: 1.4;
}

.line-health-alert__count {
  white-space: nowrap;
}

.line-health-alert__lines {
  display: grid;
  gap: var(--space-2);
}

.line-health-alert__lines article {
  display: grid;
  min-width: 0;
  grid-template-columns: minmax(0, 1fr) auto;
  align-items: center;
  gap: 9px;
  padding: 9px;
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius-xs);
}

.line-health-alert__identity strong,
.line-health-alert__identity small {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.line-health-alert__identity strong {
  color: var(--text);
  font-size: var(--text-sm);
}

.line-health-alert__identity small,
.line-health-alert__identity code {
  color: var(--muted);
  font-size: var(--text-2xs);
}

.line-health-alert__identity code {
  overflow-wrap: anywhere;
  white-space: normal;
}

.inline-error {
  margin-top: 10px;
}

.recovery-list {
  display: grid;
  border-bottom: 1px solid var(--border);
}

.diagnostic-line-select {
  width: min(220px, 32vw);
  min-width: 150px;
  max-width: 220px;
}

.line-evidence {
  min-width: 0;
  padding: 13px 0 0;
  border-bottom: 1px solid var(--border);
}

.line-evidence__header {
  display: grid;
  min-width: 0;
  grid-template-columns: 34px minmax(0, 1fr) auto;
  align-items: center;
  gap: 10px;
}

.recovery-action:last-child {
  border-bottom: 0;
}

.line-evidence__icon,
.recovery-action__icon {
  display: grid;
  width: 32px;
  height: 32px;
  flex: 0 0 32px;
  place-items: center;
  color: var(--blue);
  background: var(--blue-soft);
  border-radius: 50%;
}

.line-evidence__identity,
.recovery-action__identity {
  display: flex;
  min-width: 0;
  flex: 1;
  flex-direction: column;
  gap: 2px;
}

.line-evidence__identity strong,
.line-evidence__identity small,
.recovery-action__identity strong,
.recovery-action__identity small {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.line-evidence__identity strong,
.recovery-action__identity strong {
  font-size: var(--text-sm);
}

.line-evidence__identity small,
.recovery-action__identity small,
.line-state {
  color: var(--muted);
  font-size: var(--text-xs);
}

.recovery-action__identity small {
  white-space: normal;
}

.line-state {
  flex: 0 0 auto;
  padding: 4px 8px;
  color: var(--muted);
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius-xs);
  font-weight: var(--weight-strong);
}

.line-state.is-positive {
  color: var(--accent-strong);
  background: var(--accent-soft);
  border-color: var(--success-border);
}

.line-state.is-warning {
  color: var(--warning-strong);
  background: var(--warning-soft);
  border-color: var(--warning-border);
}

.line-state.is-negative {
  color: var(--danger);
  background: var(--danger-soft);
  border-color: var(--danger-border);
}

.line-evidence__facts {
  display: grid;
  min-width: 0;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  margin: 13px 0 0 44px;
  border-top: 1px solid var(--border);
}

.line-evidence__facts > div {
  min-width: 0;
  padding: 10px 12px 10px 0;
  border-bottom: 1px solid var(--border);
}

.line-evidence__facts > div:nth-child(even) {
  padding-left: 10px;
  border-left: 1px solid var(--border);
}

.line-evidence__facts dt {
  color: var(--muted);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
}

.line-evidence__facts dd {
  margin: 4px 0 0;
  overflow-wrap: anywhere;
  color: var(--text);
  font-size: var(--text-sm);
  line-height: 1.35;
}

.line-evidence__facts code,
.capability-evidence code {
  font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
  font-size: var(--text-xs);
  overflow-wrap: anywhere;
}

.capability-evidence {
  margin: 14px 0 0 44px;
}

.capability-evidence > header {
  display: flex;
  min-height: 38px;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
}

.capability-evidence h4 {
  margin: 0;
  font-size: var(--text-sm);
}

.capability-evidence header small {
  color: var(--muted);
  font-size: var(--text-xs);
}

.diagnostic-capability-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  border-top: 1px solid var(--border);
}

.diagnostic-capability-grid > article {
  display: grid;
  min-width: 0;
  align-content: start;
  gap: var(--space-1);
  padding: 10px 12px 11px 0;
  border-bottom: 1px solid var(--border);
}

.diagnostic-capability-grid > article:nth-child(even) {
  padding-left: 10px;
  border-left: 1px solid var(--border);
}

.diagnostic-capability__title {
  display: inline-flex;
  min-width: 0;
  align-items: center;
  gap: 6px;
  color: var(--muted);
  font-size: var(--text-xs);
}

.diagnostic-capability__title svg {
  flex: 0 0 auto;
}

.diagnostic-capability-grid strong {
  font-size: var(--text-sm);
}

.diagnostic-capability-grid small {
  overflow-wrap: anywhere;
  color: var(--muted);
  font-size: var(--text-xs);
}

.diagnostic-capability-grid > article > code:not(.diagnostic-capability__flags) {
  color: var(--accent-strong);
}

.diagnostic-capability__flags {
  color: var(--muted);
  font-size: var(--text-2xs) !important;
  line-height: 1.4;
}

.recovery-action {
  display: grid;
  min-width: 0;
  min-height: 70px;
  grid-template-columns: 34px minmax(0, 1fr) auto;
  align-items: center;
  gap: 10px;
  padding: 10px 0;
  border-bottom: 1px solid var(--border);
}

.recovery-action__icon {
  color: var(--warning);
  background: var(--warning-soft);
}

.recovery-action__button {
  display: inline-flex;
  min-width: 132px;
  min-height: 36px;
  align-items: center;
  justify-content: center;
  gap: 7px;
  padding: 0 13px;
  color: var(--on-accent);
  background: var(--danger);
  border-radius: var(--radius-xs);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
}

.recovery-action__button:hover:not(:disabled) {
  filter: brightness(0.94);
}

.recovery-action__button:disabled {
  color: var(--muted);
  background: var(--surface-hover);
}

.active-call-list {
  display: grid;
}

.active-call {
  display: grid;
  min-width: 0;
  min-height: 64px;
  grid-template-columns: 34px minmax(0, 1fr) auto;
  align-items: center;
  gap: 10px;
  border-bottom: 1px solid var(--border);
}

.active-call__icon {
  display: grid;
  width: 32px;
  height: 32px;
  place-items: center;
  color: var(--accent-strong);
  background: var(--accent-soft);
  border-radius: 50%;
}

.active-call__identity {
  display: flex;
  min-width: 0;
  flex-direction: column;
  gap: 3px;
}

.active-call__identity strong,
.active-call__identity small {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.active-call__identity strong {
  font-size: var(--text-sm);
}

.active-call__identity small {
  color: var(--muted);
  font-size: var(--text-xs);
}

.active-call__audio {
  display: inline-flex;
  align-items: center;
  gap: 5px;
  color: var(--accent-strong);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
}

.active-call__audio.is-unavailable {
  color: var(--danger);
}

.empty-row {
  min-height: 56px;
  padding: 20px 0;
  color: var(--muted);
  font-size: var(--text-xs);
}

.log-heading {
  align-items: center;
}

.log-actions {
  display: flex;
  flex: 0 0 auto;
  align-items: center;
  gap: var(--space-1);
}

.diagnostic-action {
  display: grid;
  width: 32px;
  height: 32px;
  place-items: center;
  color: var(--muted);
  background: transparent;
  border-radius: 50%;
}

.diagnostic-action:hover:not(:disabled) {
  color: var(--text);
  background: var(--surface-hover);
}

.follow-control {
  display: inline-flex;
  min-height: 30px;
  align-items: center;
  gap: 5px;
  padding: 0 7px;
  color: var(--muted);
  font-size: var(--text-xs);
  cursor: pointer;
}

.log-filters {
  display: grid;
  grid-template-columns: minmax(104px, 0.5fr) minmax(0, 0.8fr) minmax(0, 1.2fr);
  gap: var(--space-2);
  padding: 11px 0;
}

.log-filters label,
.log-filters > :deep(.select-control),
.filter-input :deep(.select-control) {
  min-width: 0;
}

.filter-input {
  display: flex;
  width: 100%;
  min-width: 0;
  height: 34px;
  align-items: center;
  gap: 7px;
  color: var(--muted);
}

.filter-input > svg {
  flex: 0 0 auto;
}

.filter-input input {
  min-width: 0;
  flex: 1;
  padding: 0;
  font-size: var(--text-xs);
  background: transparent;
  border: 0;
}

.log-notice {
  padding-bottom: var(--space-2);
  color: var(--warning);
  font-size: var(--text-xs);
}

.log-viewport {
  height: clamp(280px, 42vh, 520px);
  min-width: 0;
  overflow: auto;
  background: var(--terminal-background);
  border: 1px solid var(--terminal-border);
  border-radius: var(--radius-sm);
  scrollbar-color: var(--terminal-scrollbar) var(--terminal-background);
}

.log-empty {
  display: flex;
  min-height: 160px;
  align-items: center;
  justify-content: center;
  gap: 7px;
  color: var(--terminal-muted);
  font-size: var(--text-xs);
}

.log-entry {
  display: grid;
  min-width: 0;
  grid-template-columns: 72px 48px minmax(90px, 140px) minmax(180px, 1fr);
  gap: 7px;
  padding: 7px 10px;
  color: var(--terminal-text);
  font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
  font-size: var(--text-xs);
  line-height: 1.45;
  border-bottom: 1px solid var(--terminal-border);
}

.log-entry:last-child {
  border-bottom: 0;
}

.log-entry time,
.log-entry small {
  color: var(--terminal-faint);
}

.log-level {
  color: var(--terminal-info);
  font-weight: var(--weight-strong);
  text-transform: uppercase;
}

.log-entry.is-warn .log-level {
  color: var(--terminal-warn);
}

.log-entry.is-error .log-level {
  color: var(--terminal-error);
}

.log-entry.is-debug .log-level {
  color: var(--terminal-muted);
}

.log-component {
  overflow: hidden;
  color: var(--terminal-component);
  text-overflow: ellipsis;
  white-space: nowrap;
}

.log-message,
.log-entry code,
.log-entry small {
  min-width: 0;
  overflow-wrap: anywhere;
}

.log-entry code,
.log-entry small {
  grid-column: 4;
}

.log-entry code {
  color: var(--terminal-code);
  white-space: pre-wrap;
}

@media (max-width: 1100px) {
  .service-grid {
    grid-template-columns: 1fr;
  }

  .service-status {
    border-right: 0;
    border-bottom: 1px solid var(--border);
    border-top: 0;
  }

  .service-status:last-child {
    border-bottom: 0;
  }

  .agent-facts {
    grid-template-columns: repeat(2, minmax(0, 1fr));
  }

  .log-filters {
    grid-template-columns: 120px minmax(130px, 0.8fr) minmax(180px, 1.2fr);
  }
}

@media (max-width: 640px) {
  .section-heading,
  .log-heading {
    align-items: flex-start;
  }

  .log-heading {
    flex-direction: column;
  }

  .log-actions {
    width: 100%;
    justify-content: flex-end;
  }

  .follow-control {
    margin-right: auto;
  }

  .agent-facts,
  .log-filters {
    grid-template-columns: 1fr;
  }

  .diagnostic-line-select {
    width: 100%;
    max-width: none;
  }

  .line-evidence-heading {
    flex-direction: column;
    align-items: stretch;
  }

  .line-health-alert__summary {
    grid-template-columns: 34px minmax(0, 1fr);
  }

  .line-health-alert__count {
    grid-column: 2;
  }

  .line-evidence__facts,
  .diagnostic-capability-grid {
    grid-template-columns: 1fr;
  }

  .line-evidence__facts,
  .capability-evidence {
    margin-left: 0;
  }

  .line-evidence__facts > div:nth-child(even),
  .diagnostic-capability-grid > article:nth-child(even) {
    padding-left: 0;
    border-left: 0;
  }

  .recovery-action {
    grid-template-columns: 34px minmax(0, 1fr);
  }

  .recovery-action__button {
    width: 100%;
    grid-column: 2;
  }

  .active-call {
    grid-template-columns: 34px minmax(0, 1fr);
    padding: 10px 0;
  }

  .active-call__audio {
    grid-column: 2;
  }

  .log-entry {
    grid-template-columns: 66px 44px minmax(0, 1fr);
  }

  .log-message,
  .log-entry code,
  .log-entry small {
    grid-column: 1 / -1;
  }
}
</style>
