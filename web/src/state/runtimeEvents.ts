import { reactive, readonly } from 'vue'
import { gateway, setServerAnswerHandler } from '../api/client'
import type { RuntimeState, UpdateOperation } from '../api/types'
import { acceptRuntimeActiveCalls } from './call'
import { refreshUnconfirmedDeviceConfigurations } from './deviceConfiguration'
import { acceptNetworkSnapshot } from './network'
import { acceptRuntimeCallRecordings } from './recording'
import {
  requestApplicationVersionCheck,
  setApplicationUpdateNoticeSuppressed
} from './staleAssetRecovery'
import { acceptRuntimeCommunicationState } from './workspace'

// The stream breaks now and then and is back at once.
const DISCONNECTED_AFTER_MS = 5_000

const state = reactive({
  connected: false,
  /** Without the server for longer than a moment. */
  disconnected: false,
  /** The last request found no server. */
  unanswered: false,
  lastHeartbeatAt: '',
  lastObservedAt: '',
  epoch: '',
  dataRevision: 0,
  dataWatermark: '',
  streamRevision: 0,
  lineIDSignature: ''
})

let disconnectTimer: ReturnType<typeof setTimeout> | undefined
let closeStream: (() => void) | undefined
let generation = 0
let initialized = false
let lastEpoch = ''
let lastRevision = -1
let lastCommunication = ''
let monitoredUpdateOperationID = ''
const updateOperationListeners = new Set<(operation: UpdateOperation) => void>()

export const runtimeEventState = readonly(state)

setServerAnswerHandler(answered => {
  state.unanswered = !answered
})

function streamAnswered(): void {
  clearTimeout(disconnectTimer)
  disconnectTimer = undefined
  state.connected = true
  state.disconnected = false
  state.unanswered = false
}

function streamSilent(): void {
  state.connected = false
  if (disconnectTimer !== undefined || state.disconnected) return
  disconnectTimer = setTimeout(() => {
    disconnectTimer = undefined
    state.disconnected = true
  }, DISCONNECTED_AFTER_MS)
}

export function acceptRuntimeState(runtime: RuntimeState): void {
  if (runtime.epoch === lastEpoch && runtime.revision < lastRevision) return

  const wasInitialized = initialized
  const processChanged = wasInitialized && runtime.epoch !== lastEpoch

  initialized = true
  lastEpoch = runtime.epoch
  lastRevision = runtime.revision
  streamAnswered()
  state.lastObservedAt = runtime.observed_at
  state.epoch = runtime.epoch
  state.dataRevision = runtime.data_revision
  state.dataWatermark = `${runtime.epoch}:${runtime.data_revision}`

  if (runtime.communication) {
    const signature = JSON.stringify(runtime.communication)
    if (signature !== lastCommunication) {
      lastCommunication = signature
      state.lineIDSignature = JSON.stringify([
        runtime.communication.lines.map(line => line.id).sort(),
        runtime.communication.line_catalog.map(line => line.id).sort()
      ])
      acceptRuntimeCommunicationState(runtime.communication)
      void refreshUnconfirmedDeviceConfigurations()
    }
  }
  if (runtime.network) {
    acceptNetworkSnapshot(
      runtime.network.status,
      runtime.network.proxies,
      true
    )
  }
  if (runtime.calls) acceptRuntimeActiveCalls(runtime.calls)
  if (runtime.recordings) {
    acceptRuntimeCallRecordings(runtime.recordings)
  }
  if (!wasInitialized || processChanged) requestApplicationVersionCheck()
}

function openRuntimeEvents(): void {
  generation += 1
  const currentGeneration = generation
  closeStream = gateway.subscribeRuntimeEvents({
    onOpen: () => {
      if (currentGeneration !== generation) return
      streamAnswered()
      state.streamRevision += 1
    },
    onHeartbeat: observedAt => {
      if (currentGeneration !== generation) return
      streamAnswered()
      state.lastHeartbeatAt = observedAt
    },
    onState: runtime => {
      if (currentGeneration !== generation) return
      acceptRuntimeState(runtime)
    },
    onUpdateOperation: operation => {
      if (currentGeneration !== generation) return
      for (const listener of updateOperationListeners) listener(operation)
      if (
        operation.id === monitoredUpdateOperationID &&
        (operation.state === 'succeeded' || operation.state === 'failed')
      ) {
        monitorRuntimeUpdateOperation()
      }
    },
    onError: () => {
      if (currentGeneration !== generation) return
      streamSilent()
    }
  }, monitoredUpdateOperationID)
}

export function initializeRuntimeEvents(): void {
  if (closeStream) return
  streamSilent()
  openRuntimeEvents()
}

/** Connects again now rather than at its next turn. */
export function reconnectRuntimeEvents(): void {
  if (!closeStream || state.connected) return
  generation += 1
  closeStream()
  openRuntimeEvents()
}

export function monitorRuntimeUpdateOperation(operationID = ''): void {
  const normalizedOperationID = operationID.trim()
  if (normalizedOperationID === monitoredUpdateOperationID) {
    setApplicationUpdateNoticeSuppressed(Boolean(normalizedOperationID))
    return
  }
  monitoredUpdateOperationID = normalizedOperationID
  setApplicationUpdateNoticeSuppressed(Boolean(normalizedOperationID))
  if (!closeStream) return
  generation += 1
  closeStream()
  closeStream = undefined
  openRuntimeEvents()
}

export function subscribeRuntimeUpdateOperations(
  listener: (operation: UpdateOperation) => void
): () => void {
  updateOperationListeners.add(listener)
  return () => updateOperationListeners.delete(listener)
}

export function shutdownRuntimeEvents(): void {
  generation += 1
  closeStream?.()
  closeStream = undefined
  monitoredUpdateOperationID = ''
  setApplicationUpdateNoticeSuppressed(false)
  updateOperationListeners.clear()
  initialized = false
  lastEpoch = ''
  lastRevision = -1
  lastCommunication = ''
  clearTimeout(disconnectTimer)
  disconnectTimer = undefined
  state.connected = false
  state.disconnected = false
  state.unanswered = false
  state.lastHeartbeatAt = ''
  state.lastObservedAt = ''
  state.epoch = ''
  state.dataRevision = 0
  state.dataWatermark = ''
  state.streamRevision = 0
  state.lineIDSignature = ''
}
