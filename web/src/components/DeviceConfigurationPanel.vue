<script setup lang="ts">
import { useUnsavedChangesGuard } from '../composables/useUnsavedChangesGuard'
import {
  AlertCircle,
  AudioLines,
  Cable,
  CardSim,
  Check,
  CheckCircle2,
  ChevronDown,
  Cpu,
  Database,
  LoaderCircle,
  MessageSquareText,
  Network,
  Pencil,
  Phone,
  PhoneIncoming,
  Plane,
  Plus,
  RadioTower,
  RotateCw,
  Save,
  Send,
  ShieldAlert,
  Tag,
  Trash2,
  X
} from '@lucide/vue'
import { computed, nextTick, onMounted, ref, watch } from 'vue'
import { useI18n } from 'vue-i18n'
import { useRoute, useRouter } from 'vue-router'
import { gateway } from '../api/client'
import { knownCallBearerLabel } from '../callBearer'
import { ApiError } from '../api/types'
import { useInitialLoadBarrier } from '../composables/useInitialLoadBarrier'
import { useSettingsMutation } from '../composables/useSettingsMutation'
import type {
  ConnectionProfile,
  DeviceFeatureCapability,
  IncomingCallPolicy,
  IPFamily,
  LineColorPresetID,
  LineSummary,
  MobileNetwork,
  NetworkSelectionMode,
  SIMOperation,
  SIMStatus,
  USSDStatus
} from '../api/types'
import { callState } from '../state/call'
import { requestConfirmation, requestDiscardConfirmation } from '../state/confirmation'
import { showError, showSuccess, withdrawFeedback } from '../state/feedback'
import {
  connectData,
  deviceConfigurationResource,
  deviceConfigurationState,
  disconnectData,
  loadDeviceConfiguration,
  reprobeVoiceCapabilities,
  restartModem,
  selectDeviceConfiguration,
  setDeliveryReportsEnabled,
  setIncomingCallPolicy,
  setRadioEnabled,
  setVoLTEPolicy
} from '../state/deviceConfiguration'
import { loadNetwork, networkState } from '../state/network'
import { sessionState } from '../state/session'
import {
  activateNetworkSelection,
  enterManualNetworkSelection,
  loadNetworkSelection,
  networkSelectionResource,
  scanMobileNetworks,
  selectManualNetwork,
  useAutomaticNetworkSelection
} from '../state/networkSelection'
import {
  bootstrapResource,
  defaultLineID,
  deleteDevice as deleteDeviceRecord,
  devicesResource,
  displayModuleLines,
  lineHasCallControl,
  lineKey,
  lineLabel,
  loadBootstrap,
  loadDevices,
  renameDevice,
  updateDefaultLine,
  updateLineLabel
} from '../state/workspace'
import { operatorFacts } from '../utils/operatorNetwork'
import { LINE_TONE_PRESETS, lineTonePreset } from '../utils/lineTone'
import {
  accessTechnologyLabel,
  detailedServingTechnologyLabel,
  servingBandLabel
} from '../utils/radioAccess'
import LineTag from './LineTag.vue'
import LoadFailure from './LoadFailure.vue'
import ModuleCard from './ModuleCard.vue'
import SensitiveValue from './SensitiveValue.vue'
import SelectControl from './SelectControl.vue'
import SignalBars from './SignalBars.vue'
import NoModem from './NoModem.vue'
import StatePanel from './StatePanel.vue'
import LoadingSkeletonBoundary from './skeletons/LoadingSkeletonBoundary.vue'
import SectionSkeleton from './skeletons/SectionSkeleton.vue'
import DeviceWorkspace from './settings/DeviceWorkspace.vue'
import SettingsLoadBoundary from './settings/SettingsLoadBoundary.vue'
import { LocalizedError, userErrorMessage } from '../utils/errorMessage'

type DeviceTab = 'overview' | 'network' | 'sim' | 'sms' | 'voice' | 'ussd'
type AsyncStatus = 'idle' | 'loading' | 'ready' | 'error'
type LineIncomingCallChoice = Extract<IncomingCallPolicy, 'receive' | 'do_not_disturb'>

const { t } = useI18n()
const route = useRoute()
const router = useRouter()
const tabs = computed<Array<{ id: DeviceTab; label: string; icon: typeof RadioTower }>>(() => [
  { id: 'overview', label: t('device.overview'), icon: RadioTower },
  { id: 'network', label: t('device.network'), icon: Network },
  { id: 'sim', label: 'SIM', icon: CardSim },
  { id: 'sms', label: t('device.smsSettings'), icon: MessageSquareText },
  { id: 'voice', label: t('device.calls'), icon: Phone },
  { id: 'ussd', label: 'USSD', icon: Send }
])

const activeTab = ref<DeviceTab>('overview')
const deviceDetailOpen = ref(false)
const requestedDeviceLineID = computed(() =>
  route.name === 'settings' &&
  route.params.section === 'devices' &&
  typeof route.query.device === 'string'
    ? route.query.device
    : ''
)
const { loading: initialLoading, waitFor: waitForInitialLoad } = useInitialLoadBarrier()
const apn = ref('')
const ipFamily = ref<IPFamily>('ipv4v6')
const incomingPolicyDraft = ref<LineIncomingCallChoice>('receive')
const voltePolicyDraft = ref<'enabled' | 'disabled' | ''>('')

const moduleError = ref('')
const moduleDeletePending = ref('')
const moduleNameEditing = ref(false)
const moduleNameDraft = ref('')
const moduleNamePending = ref(false)
const moduleNameError = ref('')
const moduleNameInput = ref<HTMLInputElement | null>(null)
const lineLabelDraft = ref('')
const lineColorDraft = ref<LineColorPresetID>('teal')
const lineLabelPending = ref(false)
const lineLabelError = ref('')
const lineTonePresets = LINE_TONE_PRESETS

const simStatus = ref<SIMStatus | null>(null)
const simLoadStatus = ref<AsyncStatus>('idle')
const simError = ref('')
const simOperation = ref<SIMOperation>('send_pin')
const simPIN = ref('')
const simPUK = ref('')
const simNewPIN = ref('')
const simProtectionEnabled = ref(true)
const simPending = ref(false)
let lineServiceGeneration = 0
const profiles = ref<ConnectionProfile[]>([])
const profileLoadStatus = ref<AsyncStatus>('idle')
const profileError = ref('')
const editingProfileID = ref<number | null>(null)
const profileName = ref('')
const profileAPN = ref('')
const profileIPFamily = ref('ipv4v6')
const profileUser = ref('')
const profilePassword = ref('')
const profilePending = ref(false)
const profileBaseline = ref(profileDraftSignature())
const profileIPFamilyOptions = [
  { value: 'ipv4', label: 'IPv4' },
  { value: 'ipv6', label: 'IPv6' },
  { value: 'ipv4v6', label: 'IPv4 + IPv6' }
]
const simOperationOptions = computed(() => [
  { value: 'send_pin', label: t('device.unlockPIN') },
  { value: 'send_puk', label: t('device.unlockPUK') },
  { value: 'enable_pin', label: t('device.pinProtection') },
  { value: 'change_pin', label: t('device.changePIN') }
])

const ussdStatus = ref<USSDStatus | null>(null)
const ussdLoadStatus = ref<AsyncStatus>('idle')
const ussdError = ref('')
const ussdCommand = ref('')
const ussdResult = ref('')
const ussdPending = ref(false)

function selectProfileIPFamily(value: string): void {
  profileIPFamily.value = value
}

function selectSIMOperation(value: string): void {
  simOperation.value = value as SIMOperation
}

const lines = computed(() => bootstrapResource.data?.lines || [])
const moduleLines = computed(() => displayModuleLines(lines.value, devicesResource.data))
const networkSnapshot = computed(() => networkState.snapshot)
const selectedLineID = computed(() => deviceConfigurationState.selectedLineID)
const selectedLine = computed(() =>
  lines.value.find(line => line.id === selectedLineID.value)
)
const selectedDeviceIMEI = computed(() => {
  if (selectedLine.value?.device_imei) return selectedLine.value.device_imei
  if (!selectedLineID.value) return ''
  return (
    deviceConfigurationResource(selectedLineID.value).data?.hardware?.identity
      .equipment_identifier || ''
  )
})
const selectedDevice = computed(() =>
  devicesResource.data.find(device => device.imei === selectedDeviceIMEI.value)
)
const simOperatorFacts = computed(() =>
  operatorFacts(simStatus.value, '—', key => t(key))
)
const simAttemptsLeft = computed(() =>
  ['PIN', 'PUK'].flatMap(code => {
    const attempts = simStatus.value?.unlock_retries[`sim-${code.toLowerCase()}`]
    return attempts === undefined ? [] : `${code} ${attempts}`
  }).join(' · ')
)
const selectedModuleName = computed(() => {
  const line = selectedLine.value
  const device = selectedDevice.value
  return (
    device?.name.trim() ||
    line?.device_name.trim() ||
    device?.model.trim() ||
    line?.model?.trim() ||
    selectedLineID.value
  )
})
const selectedStoredModuleName = computed(
  () => selectedDevice.value?.name.trim() || selectedLine.value?.device_name.trim() || ''
)
const moduleNameDirty = computed(
  () => moduleNameDraft.value.trim() !== selectedStoredModuleName.value
)
const selectedExplicitLineLabel = computed(() => {
  const label = selectedLine.value?.line_label.trim() || ''
  return label.toLocaleLowerCase() === selectedModuleName.value.toLocaleLowerCase() ? '' : label
})
const currentSIMIdentity = computed(() => {
  const line = selectedLine.value
  if (!line) return ''
  const label = lineLabel(line).trim()
  const number = line.phone_number.trim()
  if (label && number && label !== number) return `${label} · ${number}`
  if (label || number) return label || number
  const identifier = simStatus.value?.identifier.trim()
  return identifier ? t('device.iccidSuffix', { suffix: identifier.slice(-4) }) : ''
})
const selectedResource = computed(() =>
  selectedLineID.value ? deviceConfigurationResource(selectedLineID.value) : null
)
const deviceMutation = useSettingsMutation({
  about: 'device',
  errorMessage: cause =>
    userErrorMessage(cause, selectedResource.value?.error || t('runtime.requestFailed'))
})
const selectedNetworkSelection = computed(() =>
  selectedLineID.value ? networkSelectionResource(selectedLineID.value) : null
)
const configuration = computed(() => selectedResource.value?.data || null)
const hardware = computed(() => configuration.value?.hardware)
const selectedOperatorFacts = computed(() => {
  const line = selectedLine.value
  const flightMode =
    hardware.value?.flight_mode_known === true && hardware.value.flight_mode
  return operatorFacts(
    line && flightMode
      ? {
          ...line,
          state: 'disabled',
          registration_state_known: false,
          roaming: false
        }
      : line,
    '—',
    key => t(key)
  )
})
const apnPlaceholder = computed(() => automaticAPNLabel(hardware.value?.automatic_apn))
const incomingCalls = computed(() => configuration.value?.incoming_calls)
const messaging = computed(() => configuration.value?.messaging)
const savingOperation = computed(() => selectedResource.value?.savingOperation || '')
const hardwareBusy = computed(
  () => savingOperation.value !== '' || selectedResource.value?.recovering === true
)

function lineRecovering(line: LineSummary): boolean {
  const lineID = selectedLineID.value
  if (!lineID) return false
  const resource = deviceConfigurationResource(lineID)
  if (!resource.recovering) return false
  if (line.id === lineID) return true
  const equipmentIdentifier =
    resource.data?.hardware?.identity.equipment_identifier.trim() || ''
  return Boolean(equipmentIdentifier && line.device_imei.trim() === equipmentIdentifier)
}

async function runDeviceMutation(
  setting: string,
  operation: () => Promise<boolean>
): Promise<boolean> {
  const result = await deviceMutation.run(async () => {
    const saved = await operation()
    if (!saved) {
      // The resource error is already the localized text for this failure.
      throw new LocalizedError(selectedResource.value?.error || t('runtime.requestFailed'))
    }
    return true
  }, `${setting}:${selectedLineID.value}`)
  return result.ok
}
const connectedDataConnection = computed(() =>
  hardware.value?.data_connections.find(connection => connection.connected)
)
const dataConnectionStatusLabel = computed(() => {
  if (connectedDataConnection.value) return t('device.dataConnected')
  return hardware.value?.network_enabled || savingOperation.value === 'connect_data'
    ? t('device.dataConnecting')
    : t('device.dataDisconnected')
})
const dataConnectionFacts = computed(() => {
  const connection = connectedDataConnection.value
  if (!connection) return []

  const facts: Array<{ label: string; value: string }> = []
  const add = (label: string, value: string | number | undefined) => {
    if (value === undefined || value === '') return
    facts.push({ label, value: String(value) })
  }
  const addIPConfiguration = (
    family: 'IPv4' | 'IPv6',
    configuration: typeof connection.ipv4
  ) => {
    if (configuration.address) {
      add(t('device.ipAddress', { family }), configuration.address)
      add(t('device.ipPrefix', { family }), `/${configuration.prefix}`)
    }
    add(t('device.ipGateway', { family }), configuration.gateway)
    if (configuration.dns.length) {
      add(`${family} DNS`, configuration.dns.join(t('common.listSeparator')))
    }
    if (configuration.mtu > 0) add(`${family} MTU`, configuration.mtu)
  }

  add(t('traffic.interface'), connection.interface)
  add('APN', connection.apn)
  add(t('device.ipMode'), ipFamilyLabel(connection.ip_family))
  addIPConfiguration('IPv4', connection.ipv4)
  addIPConfiguration('IPv6', connection.ipv6)
  return facts
})
const selectedLineFallback = computed(() => {
  const line = selectedLine.value
  if (line) return lineLabel({ ...line, line_label: '' })
  const index = lines.value.findIndex(line => lineKey(line) === selectedLineID.value)
  return t('device.lineNumber', { number: index >= 0 ? index + 1 : 1 })
})
const selectedLineColor = computed<LineColorPresetID>(() => {
  const line = selectedLine.value
  return line ? lineTonePreset(line).id : 'teal'
})
const lineIdentityDirty = computed(
  () =>
    lineLabelDraft.value.trim() !== (selectedLine.value?.line_label || '') ||
    lineColorDraft.value !== selectedLineColor.value
)
const voiceAvailable = computed(() => lineHasCallControl(selectedLine.value))
const incomingCallControlUnavailable = computed(() => {
  const capabilities = selectedLine.value?.capabilities
  return (
    capabilities?.dial === false &&
    capabilities.answer === false &&
    capabilities.reject === false &&
    capabilities.hangup === false
  )
})
const rejectCallUnavailable = computed(
  () =>
    !incomingCallControlUnavailable.value &&
    selectedLine.value?.capabilities?.reject === false
)
const voiceMediaAvailable = computed(
  () => selectedLine.value?.capabilities?.media === true
)
const voiceCallControlWarning = computed(() => {
  const status = hardware.value?.voice_verification?.usb_configuration
  return status === 'read_failed' || status === 'invalid_response'
})
const voiceCallControlDetail = computed(() => {
  const status = hardware.value?.voice_verification?.usb_configuration
  switch (status) {
    case 'enabled':
      return voiceAvailable.value
        ? t('device.usbConfigurationConfirmed')
        : t('device.unavailable')
    case 'disabled':
      return t('device.usbCallControlDisabled')
    case 'read_failed':
      return voiceAvailable.value
        ? t('device.availableUsbReadFailed')
        : t('device.usbConfigurationReadFailed')
    case 'invalid_response':
      return voiceAvailable.value
        ? t('device.availableUsbInvalid')
        : t('device.usbConfigurationInvalid')
    default:
      return voiceAvailable.value ? t('device.available') : t('device.unavailable')
  }
})
const voiceMediaDetail = computed(() => {
  switch (hardware.value?.voice_verification?.media_routing) {
    case 'enabled':
      return t('device.mediaRoutingEnabled')
    case 'disabled':
      return t('device.mediaRoutingDisabled')
    case 'read_failed':
      return t('device.mediaRoutingReadFailed')
    case 'invalid_response':
      return t('device.mediaRoutingInvalid')
    case 'rejected':
      return t('device.mediaRoutingRejected')
    case 'inactive':
      return t('device.mediaRoutingInactive')
    case 'probe_pending':
      return t('device.mediaRoutingProbePending')
    case 'supported':
      return t('device.mediaRoutingSupported')
    default:
      return voiceMediaAvailable.value ? t('device.available') : t('device.unavailable')
  }
})
const selectedLineCall = computed(() => {
  const line = selectedLine.value
  if (!line) return null
  const key = lineKey(line)
  return (
    callState.sessions.find(
      session =>
        session.line_id === key &&
        session.phase !== 'ended' &&
        session.phase !== 'failed'
    ) || null
  )
})
// Locale-independent lowercasing first, so a Turkish-locale browser still reads
// `VOWIFI` as VoWiFi; the helper itself lowercases with the browser locale.
const selectedCallBearer = computed(() =>
  knownCallBearerLabel(selectedLineCall.value?.bearer?.trim().toLowerCase())
)
const selectedLineVoLTEEnabled = computed(() => {
  const volte = hardware.value?.volte
  return volte?.policy_known === true && volte.policy === 'enabled'
})
const selectedLineVoLTEAvailable = computed(
  () =>
    selectedLineVoLTEEnabled.value &&
    hardware.value?.volte.modem_capability_enabled === true
)
const selectedVoiceModeTitle = computed(() =>
  selectedCallBearer.value ? t('device.currentCallBearer') : t('device.voiceMode')
)
const selectedVoiceModeLabel = computed(() => {
  if (selectedCallBearer.value) return selectedCallBearer.value
  return selectedLineVoLTEEnabled.value ? t('device.voltePreferred') : 'GSM'
})

function networkRuntime(line: LineSummary) {
  return networkSnapshot.value?.lines.find(runtime => runtime.line_id === lineKey(line))
}
const flightModeWritable = computed(
  () =>
    hardware.value?.flight_mode_known === true &&
    hardware.value.capabilities.flight_mode.writable &&
    hardware.value.capabilities.radio.writable
)
const dataConnectionWritable = computed(() => {
  const current = hardware.value
  return Boolean(
    current?.capabilities.data_connection.writable &&
      current.radio.enabled_known &&
      current.radio.enabled &&
      current.flight_mode_known &&
      !current.flight_mode
  )
})
const dataConnectionDetail = computed(() => {
  const current = hardware.value
  if (!current) return ''
  const capability = current.capabilities.data_connection
  if (!capability.writable) return readOnlyReason(capability) || t('device.notWritable')
  if (!current.radio.enabled_known || !current.flight_mode_known) {
    return t('device.radioStateUnavailableForData')
  }
  if (current.flight_mode) {
    return t('runtime.turnOffFlightModeForData')
  }
  if (!current.radio.enabled) {
    return t('runtime.waitForRadioRecoveryForData')
  }
  return ''
})
const volteStatusLabel = computed(() => {
  const capability = hardware.value?.capabilities.volte
  const volte = hardware.value?.volte
  if (!capability || !volte) return t('lines.unknownState')
  if (!capability.supported) return t('device.unsupported')
  if (!capability.implemented) return t('device.notImplemented')
  if (!volte.policy_known) return t('lines.unknownState')
  if (volte.restart_required) return t('device.savedRestartRequired')
  return volte.policy === 'enabled' ? t('device.enabled') : t('device.disabled')
})
const volteCarrierConfiguration = computed(() => {
  const provisioning = hardware.value?.volte.provisioning
  if (
    !provisioning?.carrier_configuration_reported ||
    !provisioning.carrier_configuration
  ) {
    return t('device.notReported')
  }
  return provisioning.carrier_configuration_revision_reported &&
    provisioning.carrier_configuration_revision
    ? `${provisioning.carrier_configuration} · ${provisioning.carrier_configuration_revision}`
    : provisioning.carrier_configuration
})
const volteIMSProfile = computed(() => {
  const provisioning = hardware.value?.volte.provisioning
  if (!provisioning?.ims_profile_reported) return t('device.notReported')
  return provisioning.ims_profile_present
    ? t('device.detected')
    : t('device.notDetected')
})
const volteStatusDetail = computed(() => {
  const capability = hardware.value?.capabilities.volte
  const volte = hardware.value?.volte
  if (!capability || !volte) return t('device.capabilityUnknown')
  if (!capability.supported) return capability.reason || t('device.unsupported')
  if (!capability.implemented) return capability.reason || t('device.notImplemented')
  if (!capability.writable) return capability.reason || t('device.readOnly')
  if (!volte.policy_known) return t('device.unreadableStatus')
  return ''
})

function automaticAPNLabel(value?: string): string {
  const resolvedAPN = value?.trim()
  return resolvedAPN
    ? t('device.automaticAPN', { apn: resolvedAPN })
    : t('device.automatic')
}

function ipFamilyLabel(value: string): string {
  switch (value.trim().toLowerCase()) {
    case 'ipv4':
      return 'IPv4'
    case 'ipv6':
      return 'IPv6'
    case 'ipv4v6':
      return 'IPv4 + IPv6'
    default:
      return value.trim()
  }
}

function simTypeLabel(value: SIMStatus['sim_type']): string {
  switch (value) {
    case 'physical':
      return t('device.physicalSIM')
    case 'esim':
      return 'eSIM'
    default:
      return t('common.unknown')
  }
}

// ModemManager runs a SIM that only misses its second code (set_lock_status, mm-iface-modem.c).
function simLockLabel(lock: string): string {
  switch (lock) {
    case 'none':
    case 'sim-pin2':
    case 'sim-puk2':
      return t('device.notLocked')
    case 'sim-pin':
    case 'sim-puk':
      return t('device.codeRequired', { code: lock.slice('sim-'.length).toUpperCase() })
    case 'unknown':
      return t('common.unknown')
    default:
      return t('device.simRestricted')
  }
}

function ussdStateLabel(state: string): string {
  switch (state) {
    case 'idle':
      return t('device.ussdIdle')
    case 'active':
      return t('device.ussdActive')
    case 'user-response':
      return t('device.ussdUserResponse')
    default:
      return t('common.unknown')
  }
}

function esimStatusLabel(value: SIMStatus['esim_status']): string {
  switch (value) {
    case 'with_profiles':
      return t('device.existingProfiles')
    case 'no_profiles':
      return t('device.noProfiles')
    default:
      return t('common.unknown')
  }
}

function modemPortTypeLabel(type: string): string {
  switch (type) {
    case 'net':
      return t('device.portNetwork')
    case 'at':
      return t('device.portAT')
    case 'qcdm':
      return t('device.portQCDM')
    case 'gps':
      return 'GNSS'
    case 'qmi':
      return t('device.portQMI')
    case 'mbim':
      return t('device.portMBIM')
    case 'audio':
      return t('device.portAudio')
    case 'ignored':
      return t('device.portIgnored')
    default:
      return t('common.unknown')
  }
}

watch(
  [lines, defaultLineID],
  ([currentLines, currentDefaultLineID]) => {
    if (
      selectedLineID.value &&
      deviceConfigurationResource(selectedLineID.value).recovering
    ) {
      return
    }
    if (
      selectedLineID.value &&
      currentLines.some(line => line.id === selectedLineID.value)
    ) {
      return
    }
    const next =
      currentLines.find(line => line.id === currentDefaultLineID) ||
      currentLines.find(line => line.id)
    if (next?.id) selectLine(next, false)
    else {
      resetLineServices()
      selectDeviceConfiguration('')
      deviceDetailOpen.value = false
    }
  },
  { immediate: true }
)

watch(
  [requestedDeviceLineID, lines, () => bootstrapResource.status],
  ([lineID, currentLines, bootstrapStatus]) => {
    deviceDetailOpen.value = Boolean(lineID)
    if (!lineID) return

    const requestedLine = currentLines.find(line => line.id === lineID && !line.module_only)
    if (requestedLine) {
      selectLine(requestedLine, false)
      return
    }

    if (bootstrapStatus === 'ready') updateDeviceRoute('', true)
  },
  { immediate: true }
)

watch(
  selectedLineID,
  () => {
    apn.value = ''
  },
  { immediate: true }
)

watch(
  [selectedLineID, () => selectedLine.value?.id || ''],
  ([lineID, availableLineID], [, previousAvailableLineID]) => {
    if (!lineID || availableLineID !== lineID) return
    void loadDeviceConfiguration(lineID, previousAvailableLineID !== lineID)
  },
  { immediate: true }
)

// A line has a data connection in these two states only.
watch(
  [selectedLineID, () => selectedLine.value?.state],
  ([lineID, state], [previousLineID, previousState]) => {
    if (
      lineID &&
      lineID === previousLineID &&
      [state, previousState].some(value => value === 'connected' || value === 'disconnecting')
    ) {
      void loadDeviceConfiguration(lineID, true)
    }
  }
)

watch(selectedLineID, lineID => activateNetworkSelection(lineID), { immediate: true })

watch(
  () => incomingCalls.value?.revision,
  () => {
    incomingPolicyDraft.value = lineIncomingCallChoice(incomingCalls.value?.policy)
  }
)

// Without a connection the IP mode is what the user chose for this line.
watch(
  [
    selectedLineID,
    () => (connectedDataConnection.value || hardware.value?.data_connections[0])?.ip_family
  ],
  ([lineID, family], [previousLineID]) => {
    if (family === 'ipv4' || family === 'ipv6' || family === 'ipv4v6') {
      ipFamily.value = family
    } else if (lineID !== previousLineID) {
      ipFamily.value = 'ipv4v6'
    }
  },
  { immediate: true }
)

watch(
  [
    selectedLineID,
    () => hardware.value?.volte.policy_known,
    () => hardware.value?.volte.policy
  ],
  () => {
    voltePolicyDraft.value =
      hardware.value?.volte.policy_known && hardware.value.volte.policy
        ? hardware.value.volte.policy
        : ''
  },
  { immediate: true }
)

watch(
  [
    () => selectedLine.value?.iccid,
    () => selectedLine.value?.line_label,
    () => selectedLine.value?.line_color
  ],
  resetLineIdentity,
  { immediate: true }
)

watch(
  [
    () => selectedLine.value?.device_imei,
    () => selectedDevice.value?.name,
    () => selectedLine.value?.device_name
  ],
  resetModuleName,
  { immediate: true }
)

watch(activeTab, tab => void loadActiveLineService(tab))

function selectLine(line: LineSummary, openDetail = true): void {
  if (!line.id || line.module_only) return
  if (openDetail) {
    deviceDetailOpen.value = true
    if (requestedDeviceLineID.value !== line.id) updateDeviceRoute(line.id)
  }
  if (line.id === selectedLineID.value) {
    const resource = deviceConfigurationResource(line.id)
    if (resource.status !== 'ready') void loadDeviceConfiguration(line.id, true)
    return
  }
  resetLineServices()
  activateNetworkSelection(line.id)
  selectDeviceConfiguration(line.id)
  void loadActiveLineService()
}

// The navigation updateDeviceRoute last started; chooseLine waits for it.
let deviceNavigation: Promise<unknown> = Promise.resolve()

function updateDeviceRoute(lineID: string, replace = false): void {
  const query = { ...route.query }
  if (lineID) query.device = lineID
  else delete query.device

  const location = {
    name: 'settings' as const,
    params: { section: 'devices' },
    query
  }
  deviceNavigation = (replace ? router.replace(location) : router.push(location)).catch(
    () => undefined
  )
}

function resetLineServices(): void {
  lineServiceGeneration += 1
  editProfile()
  simStatus.value = null
  simLoadStatus.value = 'idle'
  simError.value = ''
  simPIN.value = ''
  simPUK.value = ''
  simNewPIN.value = ''
  profiles.value = []
  profileLoadStatus.value = 'idle'
  profileError.value = ''
  ussdStatus.value = null
  ussdLoadStatus.value = 'idle'
  ussdError.value = ''
  ussdCommand.value = ''
  ussdResult.value = ''
}

async function loadActiveLineService(tab = activeTab.value): Promise<void> {
  if (tab === 'sim') {
    await loadSIM()
    return
  }
  if (tab === 'network') {
    await Promise.all([
      loadProfiles(),
      selectedLineID.value
        ? loadNetworkSelection(selectedLineID.value)
        : Promise.resolve(false)
    ])
    return
  }
  if (tab === 'ussd') await loadUSSD()
}

function isCurrentLineServiceRequest(lineID: string, generation: number): boolean {
  return selectedLineID.value === lineID && lineServiceGeneration === generation
}

function mobileNetworkName(network: MobileNetwork): string {
  return network.operator_long || network.operator_short || network.operator_code
}

function mobileNetworkTechnology(network: MobileNetwork): string {
  if (network.access_technology_names.length) {
    return network.access_technology_names.join(' / ')
  }
  return accessTechnologyLabel(network.access_technologies) || t('device.unknownTechnology')
}

function mobileNetworkStatusLabel(network: MobileNetwork): string {
  switch (network.status) {
    case 'current':
      return t('device.current')
    case 'available':
      return t('device.available')
    case 'forbidden':
      return t('device.unavailable')
    default:
      return t('lines.unknownState')
  }
}

async function changeNetworkSelectionMode(mode: NetworkSelectionMode): Promise<void> {
  const lineID = selectedLineID.value
  const target = selectedNetworkSelection.value
  if (!lineID || !target || target.policyStatus !== 'ready' || target.saving) return
  if (target.mode === mode) return
  if (mode === 'manual') {
    await enterManualNetworkSelection(lineID)
    return
  }
  await useAutomaticNetworkSelection(lineID)
}

async function refreshMobileNetworks(): Promise<void> {
  if (selectedLineID.value) await scanMobileNetworks(selectedLineID.value)
}

async function chooseMobileNetwork(network: MobileNetwork): Promise<void> {
  if (!selectedLineID.value || network.status === 'forbidden') return
  await selectManualNetwork(selectedLineID.value, network)
}

function deviceFor(line: LineSummary) {
  return devicesResource.data.find(device => device.imei === line.device_imei)
}

function readOnlyReason(capability: DeviceFeatureCapability): string {
  if (!capability.supported) return capability.reason || t('device.unsupported')
  if (!capability.implemented) return capability.reason || t('device.notImplemented')
  if (!capability.readable) return capability.reason || t('device.unreadable')
  return ''
}

function capabilityStatus(capability: DeviceFeatureCapability, id = ''): string {
  if (
    id === 'volte' &&
    hardware.value?.volte.policy_known === false &&
    capability.supported &&
    capability.implemented
  ) {
    return t('lines.unknownState')
  }
  if (capability.writable) return t('device.readWrite')
  if (capability.readable) return t('device.readOnly')
  if (capability.supported && capability.implemented) {
    return t('device.temporarilyUnavailable')
  }
  if (capability.supported) return t('device.notImplemented')
  return t('device.unsupported')
}

// A line stores follow_global, receive or do_not_disturb; follow_global now
// means receive, so the line choice is do-not-disturb or receive.
function lineIncomingCallChoice(policy: IncomingCallPolicy | undefined): LineIncomingCallChoice {
  return policy === 'do_not_disturb' ? 'do_not_disturb' : 'receive'
}

function policyLabel(policy: IncomingCallPolicy): string {
  return lineIncomingCallChoice(policy) === 'do_not_disturb'
    ? t('device.doNotDisturb')
    : t('device.receiveCalls')
}

async function makeDefault(line: LineSummary): Promise<void> {
  const lineID = lineKey(line)
  if (!lineID || lineID === defaultLineID.value) return
  try {
    await updateDefaultLine(lineID)
    withdrawFeedback('default-line')
  } catch (error) {
    showError(userErrorMessage(error, t('device.defaultLineSaveFailed')), 'default-line')
  }
}

async function deleteHistoricalModule(line: LineSummary): Promise<void> {
  if (sessionState.role !== 'admin') return
  const device = deviceFor(line)
  if (
    !line.module_only ||
    !device ||
    device.present ||
    moduleDeletePending.value
  ) {
    return
  }
  const confirmed = await requestConfirmation({
    title: t('device.deleteModuleTitle'),
    message: t('device.deleteModuleMessage', {
      name: lineLabel(line),
      imei: device.imei
    }),
    confirmLabel: t('common.delete'),
    tone: 'danger'
  })
  if (!confirmed) return

  moduleDeletePending.value = device.imei
  moduleError.value = ''
  try {
    await deleteDeviceRecord(device.imei)
  } catch (error) {
    moduleError.value =
      error instanceof ApiError && error.code === 'device_present'
        ? t('device.deleteConnectedModuleFailed')
        : userErrorMessage(error, t('device.deleteModuleFailed'))
  } finally {
    moduleDeletePending.value = ''
  }
}

async function beginModuleNameEdit(): Promise<void> {
  if (sessionState.role !== 'admin') return
  if (!selectedLine.value?.device_imei || moduleNamePending.value) return
  moduleNameDraft.value = selectedStoredModuleName.value
  moduleNameError.value = ''
  moduleNameEditing.value = true
  await nextTick()
  moduleNameInput.value?.focus()
  moduleNameInput.value?.select()
}

function resetModuleName(): void {
  moduleNameEditing.value = false
  moduleNameDraft.value = selectedStoredModuleName.value
  moduleNameError.value = ''
}

function cancelModuleNameEdit(): void {
  if (!moduleNamePending.value) resetModuleName()
}

async function saveModuleName(): Promise<void> {
  if (sessionState.role !== 'admin') return
  const imei = selectedLine.value?.device_imei.trim() || ''
  if (!imei || moduleNamePending.value || !moduleNameDirty.value) return
  const name = moduleNameDraft.value.trim()
  if (Array.from(name).length > 100) {
    moduleNameError.value = t('device.moduleNameTooLong')
    return
  }
  moduleNamePending.value = true
  moduleNameError.value = ''
  try {
    await renameDevice(imei, { name })
    moduleNameEditing.value = false
    showSuccess(t('common.saved'), `module-name:${imei}`)
  } catch (error) {
    moduleNameError.value =
      userErrorMessage(error, t('device.moduleNameSaveFailed'))
    showError(moduleNameError.value, `module-name:${imei}`)
  } finally {
    moduleNamePending.value = false
  }
}

async function saveLineLabel(): Promise<void> {
  const line = selectedLine.value
  const lineID = line ? lineKey(line) : ''
  if (!lineID || lineLabelPending.value || !lineIdentityDirty.value) return
  const value = lineLabelDraft.value.trim()
  if (Array.from(value).length > 16) {
    lineLabelError.value = t('device.lineLabelTooLong')
    return
  }
  lineLabelPending.value = true
  lineLabelError.value = ''
  try {
    await updateLineLabel(lineID, {
      line_label: value,
      line_color: lineColorDraft.value
    })
    showSuccess(t('common.saved'), `line-label:${lineID}`)
  } catch (error) {
    lineLabelError.value =
      userErrorMessage(error, t('device.lineLabelSaveFailed'))
    showError(lineLabelError.value, `line-label:${lineID}`)
  } finally {
    lineLabelPending.value = false
  }
}

function resetLineIdentity(): void {
  lineLabelDraft.value = selectedLine.value?.line_label || ''
  lineColorDraft.value = selectedLineColor.value
  lineLabelError.value = ''
}

function lineColorLabel(color: LineColorPresetID): string {
  return t(`device.lineColors.${color}`)
}

async function changeRadio(event: Event): Promise<void> {
  if (!selectedLineID.value) return
  const control = event.target as HTMLInputElement
  const flightModeEnabled = control.checked
  if (
    flightModeEnabled &&
    !(await requestConfirmation({
      title: t('device.enableFlightModeTitle'),
      message: t('device.enableFlightModeMessage'),
      confirmLabel: t('device.turnOn')
    }))
  ) {
    control.checked = Boolean(hardware.value?.flight_mode)
    return
  }
  const saved = await runDeviceMutation('flight-mode', () =>
    setRadioEnabled(selectedLineID.value, !flightModeEnabled)
  )
  if (!saved) control.checked = Boolean(hardware.value?.flight_mode)
}

async function applyDataConnection(): Promise<boolean> {
  if (!selectedLineID.value || !dataConnectionWritable.value) return false
  return runDeviceMutation('mobile-data', () =>
    connectData(selectedLineID.value, apn.value, ipFamily.value)
  )
}

async function stopDataConnection(): Promise<boolean> {
  if (!selectedLineID.value) return false
  const confirmed = await requestConfirmation({
    title: t('device.disableDataTitle'),
    message: t('device.disableDataMessage'),
    confirmLabel: t('device.turnOff')
  })
  if (!confirmed) return false
  return runDeviceMutation('mobile-data', () =>
    disconnectData(selectedLineID.value)
  )
}

async function changeDataConnection(event: Event): Promise<void> {
  const control = event.target as HTMLInputElement
  const enabled = control.checked
  const saved = enabled ? await applyDataConnection() : await stopDataConnection()
  if (!saved) control.checked = Boolean(hardware.value?.network_enabled)
}

async function applyVoLTE(event: Event): Promise<void> {
  if (!selectedLineID.value) return
  const control = event.target as HTMLInputElement
  const previousPolicy =
    hardware.value?.volte.policy_known && hardware.value.volte.policy
      ? hardware.value.volte.policy
      : 'disabled'
  const nextPolicy = control.checked ? 'enabled' : 'disabled'
  voltePolicyDraft.value = nextPolicy
  const confirmed = await requestConfirmation({
    title: t('device.volteTitle', {
      action: nextPolicy === 'enabled' ? t('device.turnOn') : t('device.turnOff')
    }),
    message: t('device.restartRequiredMessage'),
    confirmLabel: t('device.saveRestartRequired')
  })
  if (!confirmed) {
    control.checked = previousPolicy === 'enabled'
    voltePolicyDraft.value = previousPolicy
    return
  }
  const saved = await runDeviceMutation('volte', () =>
    setVoLTEPolicy(selectedLineID.value, nextPolicy)
  )
  if (!saved) {
    control.checked = previousPolicy === 'enabled'
    voltePolicyDraft.value = previousPolicy
  }
}

async function reprobeVoice(): Promise<void> {
  if (!selectedLineID.value) return
  await reprobeVoiceCapabilities(selectedLineID.value)
}

async function applyModemRestart(): Promise<void> {
  if (!selectedLineID.value) return
  const confirmed = await requestConfirmation({
    title: t('device.restartTitle'),
    message: t('device.restartMessage'),
    confirmLabel: t('device.restart'),
    tone: 'danger'
  })
  if (!confirmed) return
  await restartModem(selectedLineID.value)
}

async function applyIncomingPolicy(): Promise<void> {
  if (selectedLineID.value) {
    const saved = await runDeviceMutation('incoming-calls', () =>
      setIncomingCallPolicy(selectedLineID.value, incomingPolicyDraft.value)
    )
    if (!saved) {
      incomingPolicyDraft.value = lineIncomingCallChoice(incomingCalls.value?.policy)
    }
  }
}

async function applyDeliveryReports(event: Event): Promise<void> {
  if (!selectedLineID.value || !messaging.value) return
  const control = event.target as HTMLInputElement
  const previous = messaging.value.delivery_reports_enabled
  const saved = await runDeviceMutation('delivery-reports', () =>
    setDeliveryReportsEnabled(
      selectedLineID.value,
      control.checked
    )
  )
  if (!saved) control.checked = previous
}

async function loadSIM(force = false): Promise<void> {
  const lineID = selectedLineID.value
  if (!lineID || (simLoadStatus.value === 'ready' && !force)) return
  const generation = lineServiceGeneration
  simLoadStatus.value = 'loading'
  simError.value = ''
  try {
    const status = await gateway.getSIMStatus(lineID)
    if (!isCurrentLineServiceRequest(lineID, generation)) return
    simStatus.value = status
    simLoadStatus.value = 'ready'
    if (simStatus.value.unlock_required.includes('puk')) simOperation.value = 'send_puk'
    else if (simStatus.value.unlock_required.includes('pin')) simOperation.value = 'send_pin'
  } catch (error) {
    if (!isCurrentLineServiceRequest(lineID, generation)) return
    simLoadStatus.value = 'error'
    simError.value = userErrorMessage(error, t('device.simLoadFailed'))
  }
}

async function applySIMCommand(): Promise<void> {
  if (!selectedLineID.value || simPending.value) return
  const label: Record<SIMOperation, string> = {
    send_pin: t('device.submitPIN'),
    send_puk: t('device.submitPUK'),
    enable_pin: simProtectionEnabled.value
      ? t('device.enablePINProtection')
      : t('device.disablePINProtection'),
    change_pin: t('device.changePIN')
  }
  const confirmed = await requestConfirmation({
    title: label[simOperation.value],
    confirmLabel: t('device.confirm')
  })
  if (!confirmed) return
  simPending.value = true
  simError.value = ''
  try {
    await gateway.commandSIM(selectedLineID.value, {
      operation: simOperation.value,
      ...(simPIN.value ? { pin: simPIN.value } : {}),
      ...(simPUK.value ? { puk: simPUK.value } : {}),
      ...(simNewPIN.value ? { new_pin: simNewPIN.value } : {}),
      ...(simOperation.value === 'enable_pin'
        ? { enabled: simProtectionEnabled.value }
        : {})
    })
    simPIN.value = ''
    simPUK.value = ''
    simNewPIN.value = ''
    await loadSIM(true)
  } catch (error) {
    simError.value = userErrorMessage(error, t('device.simOperationFailed'))
  } finally {
    simPending.value = false
  }
}

async function loadProfiles(force = false): Promise<void> {
  const lineID = selectedLineID.value
  if (!lineID || (profileLoadStatus.value === 'ready' && !force)) return
  const generation = lineServiceGeneration
  profileLoadStatus.value = 'loading'
  profileError.value = ''
  try {
    const nextProfiles = await gateway.listConnectionProfiles(lineID)
    if (!isCurrentLineServiceRequest(lineID, generation)) return
    profiles.value = nextProfiles
    profileLoadStatus.value = 'ready'
  } catch (error) {
    if (!isCurrentLineServiceRequest(lineID, generation)) return
    profileLoadStatus.value = 'error'
    profileError.value =
      userErrorMessage(error, t('device.profilesLoadFailed'))
  }
}

function editProfile(profile?: ConnectionProfile): void {
  editingProfileID.value = profile?.profile_id ?? null
  profileName.value = profile?.profile_name || ''
  profileAPN.value = profile?.apn || ''
  profileIPFamily.value = profile?.ip_family || 'ipv4v6'
  profileUser.value = profile?.user || ''
  profilePassword.value = ''
  profileBaseline.value = profileDraftSignature()
}

// The profile form is an explicit-save form: Save is available only once a
// field differs from what was loaded into it.
function profileDraftSignature(): string {
  return JSON.stringify([
    profileName.value.trim(),
    profileAPN.value.trim(),
    profileIPFamily.value,
    profileUser.value.trim(),
    profilePassword.value
  ])
}
const profileDirty = computed(() => profileDraftSignature() !== profileBaseline.value)

// Module name, line identity and the connection profile are drafts until
// saved. Choosing another device or leaving the page asks before dropping them.
const deviceDraftsDirty = computed(
  () => moduleNameDirty.value || lineIdentityDirty.value || profileDirty.value
)
let discardAlreadyConfirmed = false
const confirmDiscardDeviceDrafts = useUnsavedChangesGuard(
  () => !discardAlreadyConfirmed && deviceDraftsDirty.value,
  () => {
    resetModuleName()
    resetLineIdentity()
    editProfile()
  }
)

async function chooseLine(line: LineSummary): Promise<void> {
  if (line.id && line.id !== selectedLineID.value) {
    if (!(await confirmDiscardDeviceDrafts())) return
  }
  // The route change selectLine makes must not ask a second time.
  discardAlreadyConfirmed = true
  try {
    selectLine(line)
    await deviceNavigation
  } finally {
    discardAlreadyConfirmed = false
  }
}

async function chooseProfile(profile?: ConnectionProfile): Promise<void> {
  if (profile && profile.profile_id === editingProfileID.value) return
  if (profileDirty.value && !(await requestDiscardConfirmation())) return
  editProfile(profile)
}

async function saveProfile(): Promise<void> {
  if (!selectedLineID.value || profilePending.value) return
  if (!profileName.value.trim() && !profileAPN.value.trim()) {
    profileError.value = t('device.profileNameOrAPN')
    return
  }
  const lineID = selectedLineID.value
  const generation = lineServiceGeneration
  const input = {
    ...(editingProfileID.value === null ? {} : { profile_id: editingProfileID.value }),
    profile_name: profileName.value.trim(),
    apn: profileAPN.value.trim(),
    ip_family: profileIPFamily.value,
    user: profileUser.value.trim(),
    ...(profilePassword.value ? { password: profilePassword.value } : {})
  }
  const confirmed = await requestConfirmation({
    title: t('device.saveProfileTitle'),
    confirmLabel: t('common.save')
  })
  if (!confirmed || !isCurrentLineServiceRequest(lineID, generation)) return
  profilePending.value = true
  profileError.value = ''
  try {
    await gateway.saveConnectionProfile(lineID, input)
    if (isCurrentLineServiceRequest(lineID, generation)) {
      editProfile()
      await loadProfiles(true)
    }
    showSuccess(t('common.saved'), `connection-profile:${lineID}`)
  } catch (error) {
    const message = userErrorMessage(error, t('device.profileSaveFailed'))
    if (isCurrentLineServiceRequest(lineID, generation)) profileError.value = message
    showError(message, `connection-profile:${lineID}`)
  } finally {
    profilePending.value = false
  }
}

async function deleteProfile(profile: ConnectionProfile): Promise<void> {
  if (!selectedLineID.value || profilePending.value) return
  const confirmed = await requestConfirmation({
    title: t('device.deleteProfileTitle'),
    message: t('device.deleteProfileMessage', {
      name: profile.profile_name || profile.profile_id
    }),
    confirmLabel: t('common.delete'),
    tone: 'danger'
  })
  if (!confirmed) return
  profilePending.value = true
  profileError.value = ''
  try {
    await gateway.deleteConnectionProfile(selectedLineID.value, {
      profile_id: profile.profile_id
    })
    if (editingProfileID.value === profile.profile_id) editProfile()
    await loadProfiles(true)
  } catch (error) {
    profileError.value =
      userErrorMessage(error, t('device.profileDeleteFailed'))
  } finally {
    profilePending.value = false
  }
}

async function loadUSSD(force = false): Promise<void> {
  const lineID = selectedLineID.value
  if (!lineID || (ussdLoadStatus.value === 'ready' && !force)) return
  const generation = lineServiceGeneration
  ussdLoadStatus.value = 'loading'
  ussdError.value = ''
  try {
    const status = await gateway.getUSSDStatus(lineID)
    if (!isCurrentLineServiceRequest(lineID, generation)) return
    ussdStatus.value = status
    ussdLoadStatus.value = 'ready'
  } catch (error) {
    if (!isCurrentLineServiceRequest(lineID, generation)) return
    ussdLoadStatus.value = 'error'
    ussdError.value = userErrorMessage(error, t('device.ussdLoadFailed'))
  }
}

async function submitUSSD(action: 'initiate' | 'respond' | 'cancel'): Promise<void> {
  if (!selectedLineID.value || ussdPending.value) return
  ussdPending.value = true
  ussdError.value = ''
  try {
    const result = await gateway.commandUSSD(selectedLineID.value, {
      action,
      ...(action === 'cancel' ? {} : { command: ussdCommand.value.trim() })
    })
    ussdResult.value = result.response || ''
    if (action !== 'respond') ussdCommand.value = ''
    await loadUSSD(true)
  } catch (error) {
    ussdError.value = userErrorMessage(error, t('device.ussdRequestFailed'))
  } finally {
    ussdPending.value = false
  }
}

async function loadInitialDeviceWorkspace(): Promise<void> {
  await Promise.allSettled([
    loadBootstrap(),
    loadDevices(),
    loadNetwork(true, true)
  ])
  await nextTick()
  if (selectedLineID.value) {
    await loadDeviceConfiguration(selectedLineID.value)
  }
}

onMounted(() => {
  void waitForInitialLoad([() => loadInitialDeviceWorkspace()])
})
</script>

<template>
  <SettingsLoadBoundary
    :loading="initialLoading"
    :loading-title="t('device.loadingModules')"
    loading-shape="workbench"
  >
  <DeviceWorkspace
    class="device-configuration"
    :label="t('device.modules')"
    :detail-open="deviceDetailOpen"
  >
    <template #selector>
      <div class="device-module-list">
        <header class="module-toolbar">
          <div>
            <h3 id="device-configuration-title">{{ t('device.modules') }}</h3>
            <span>{{ t('device.moduleCount', { count: moduleLines.length }) }}</span>
          </div>
        </header>

        <LoadingSkeletonBoundary
          :loading="bootstrapResource.status === 'loading' || bootstrapResource.status === 'idle'"
        >
          <template #skeleton>
            <SectionSkeleton
              :label="t('device.loadingModules')"
              variant="cards"
              :rows="2"
            />
          </template>
          <StatePanel
            v-if="bootstrapResource.status === 'error'"
            state="error"
            :title="t('device.modulesLoadFailed')"
            :detail="bootstrapResource.error"
            retryable
            @retry="loadBootstrap(true)"
          />
          <NoModem v-else-if="moduleLines.length === 0" />
          <div v-else class="module-grid">
          <ModuleCard
            v-for="line in moduleLines"
            :key="lineKey(line)"
            :line="line"
            :device="deviceFor(line)"
            :runtime="networkRuntime(line)"
            :selected="line.id === selectedLineID || lineRecovering(line)"
            :recovering="lineRecovering(line)"
            :selectable="!line.module_only && !lineRecovering(line)"
            :deletable="
              Boolean(
                sessionState.role === 'admin' &&
                  line.module_only &&
                  deviceFor(line)?.present === false
              )
            "
            :delete-pending="moduleDeletePending === line.device_imei"
            :default-line="lineKey(line) === defaultLineID"
            :flight-mode="
              line.id === selectedLineID && hardware?.flight_mode_known
                ? hardware.flight_mode
                : undefined
            "
            actions
            @select="chooseLine(line)"
            @make-default="makeDefault(line)"
            @delete="deleteHistoricalModule(line)"
          />
          </div>
        </LoadingSkeletonBoundary>
        <p v-if="moduleError" class="field-error device-module-list__error" role="alert">
          {{ moduleError }}
        </p>
      </div>
    </template>

    <div v-if="selectedLineID" class="device-detail">
      <header class="selected-module-context">
        <div class="selected-module-context__identity">
          <span>{{ t('device.currentModule') }}</span>
          <div class="selected-module-context__name">
            <form
              v-if="moduleNameEditing"
              class="module-name-editor"
              @submit.prevent="saveModuleName"
            >
              <input
                ref="moduleNameInput"
                v-model="moduleNameDraft"
                maxlength="100"
                autocomplete="off"
                :placeholder="selectedModuleName"
                :aria-label="t('device.moduleName')"
                :disabled="moduleNamePending"
                @keydown.escape.prevent="cancelModuleNameEdit"
              />
              <button
                class="module-name-editor__save"
                type="submit"
                :title="t('common.save')"
                :aria-label="t('common.save')"
                :disabled="moduleNamePending || !moduleNameDirty"
              >
                <LoaderCircle v-if="moduleNamePending" class="spin" :size="16" />
                <Check v-else :size="16" />
              </button>
              <button
                class="module-name-editor__cancel"
                type="button"
                :title="t('common.cancel')"
                :aria-label="t('common.cancel')"
                :disabled="moduleNamePending"
                @click="cancelModuleNameEdit"
              >
                <X :size="16" />
              </button>
            </form>
            <template v-else>
              <strong>{{ selectedModuleName }}</strong>
              <button
                v-if="sessionState.role === 'admin' && selectedLine?.device_imei"
                class="module-name-edit-button"
                type="button"
                :title="t('device.editModuleName')"
                :aria-label="t('device.editModuleName')"
                @click="beginModuleNameEdit"
              >
                <Pencil :size="15" />
              </button>
            </template>
            <LineTag
              v-if="selectedLine && selectedExplicitLineLabel"
              :line="selectedLine"
              :fallback="selectedLineFallback"
            />
            <button
              v-if="selectedLine && lineKey(selectedLine) !== defaultLineID"
              class="secondary-action selected-module-context__default"
              type="button"
              @click="makeDefault(selectedLine)"
            >
              <CheckCircle2 :size="15" />
              {{ t('lines.setDefaultLine') }}
            </button>
          </div>
          <p v-if="moduleNameError" class="module-name-error" role="alert">
            {{ moduleNameError }}
          </p>
        </div>
      </header>

      <nav class="device-tabs" :aria-label="t('device.moduleSettings')">
        <button
          v-for="tab in tabs"
          :key="tab.id"
          type="button"
          :class="{ 'is-selected': activeTab === tab.id }"
          :aria-current="activeTab === tab.id ? 'page' : undefined"
          @click="activeTab = tab.id"
        >
          <component :is="tab.icon" :size="16" />
          {{ tab.label }}
        </button>
      </nav>

      <LoadingSkeletonBoundary
        :loading="selectedResource?.status === 'loading' || selectedResource?.status === 'idle'"
      >
        <template #skeleton>
          <div class="device-configuration__body device-configuration__body--skeleton">
            <section class="configuration-section">
              <SectionSkeleton
                :label="t('device.loadingModule')"
                variant="facts"
                :rows="6"
              />
            </section>
            <section class="configuration-section">
              <SectionSkeleton
                :label="t('device.loadingModule')"
                variant="rows"
                :rows="4"
              />
            </section>
          </div>
        </template>
        <StatePanel
          v-if="selectedResource?.status === 'error' && !configuration"
          state="error"
          :title="t('device.moduleLoadFailed')"
          :detail="selectedResource.error"
          retryable
          @retry="loadDeviceConfiguration(selectedLineID, true)"
        />

        <div v-else-if="hardware && incomingCalls && messaging" class="device-configuration__body">
        <div v-if="selectedResource?.recovering" class="device-recovery-notice" role="status">
          <LoaderCircle class="spin" :size="18" />
          <span>
            <strong>{{ t('device.radioRecovering') }}</strong>
            <small>{{ t('device.loadingModule') }}</small>
          </span>
        </div>
        <LoadFailure
          v-if="selectedResource?.error"
          @retry="loadDeviceConfiguration(selectedLineID, true)"
        >
          <p class="inline-error" role="alert">
            <AlertCircle :size="16" />
            {{ selectedResource.error }}
          </p>
        </LoadFailure>

        <template v-if="activeTab === 'overview'">
          <section class="configuration-section">
            <header><Tag :size="18" /><h4>{{ t('device.lineIdentity') }}</h4></header>
            <form class="line-label-form" @submit.prevent="saveLineLabel">
              <div class="line-label-form__name">
                <label>
                  <span>{{ t('device.lineLabel') }}</span>
                  <input
                    v-model="lineLabelDraft"
                    maxlength="16"
                    autocomplete="off"
                    :placeholder="t('device.suggested', { label: selectedLineFallback })"
                    :disabled="lineLabelPending || !selectedLine || !lineKey(selectedLine)"
                    aria-describedby="line-label-status"
                  />
                </label>
                <LineTag
                  v-if="selectedLine"
                  :line="{
                    ...selectedLine,
                    line_label: lineLabelDraft.trim(),
                    line_color: lineColorDraft
                  }"
                  :fallback="selectedLineFallback"
                />
              </div>
              <div class="line-label-form__controls">
                <fieldset
                  class="line-color-picker"
                  :disabled="lineLabelPending || !selectedLine || !lineKey(selectedLine)"
                >
                  <legend>{{ t('device.lineTagColor') }}</legend>
                  <div class="line-color-picker__options">
                    <label v-for="preset in lineTonePresets" :key="preset.id">
                      <input
                        class="ui-choice-input--hidden"
                        v-model="lineColorDraft"
                        type="radio"
                        name="line-color"
                        :value="preset.id"
                        :aria-label="
                          t('device.selectLineColor', {
                            color: lineColorLabel(preset.id)
                          })
                        "
                      />
                      <span
                        :title="lineColorLabel(preset.id)"
                        :style="{
                          color: preset.foreground,
                          backgroundColor: preset.background,
                          borderColor: preset.border
                        }"
                      >
                        <Check v-if="lineColorDraft === preset.id" :size="14" />
                      </span>
                    </label>
                  </div>
                </fieldset>
                <div class="line-label-form__actions">
                  <button
                    class="primary-action"
                    type="submit"
                    :disabled="
                      lineLabelPending ||
                      !selectedLine ||
                      !lineKey(selectedLine) ||
                      !lineIdentityDirty
                    "
                  >
                    <LoaderCircle v-if="lineLabelPending" class="spin" :size="16" />
                    <Save v-else :size="16" />
                    {{ t('common.save') }}
                  </button>
                </div>
              </div>
            </form>
            <p
              id="line-label-status"
              class="line-label-status"
              :class="{ 'is-error': lineLabelError }"
              :role="lineLabelError ? 'alert' : 'status'"
            >
              {{
                !selectedLine || !lineKey(selectedLine)
                  ? t('device.simMissingLabel')
                  : lineLabelError
              }}
            </p>
          </section>

          <section class="configuration-section configuration-summary">
            <header>
              <Cpu :size="18" />
              <h4>{{ t('device.hardwareInformation') }}</h4>
            </header>
            <dl>
              <div>
                <dt>{{ t('device.manufacturer') }}</dt>
                <dd>{{ hardware.identity.manufacturer || '—' }}</dd>
              </div>
              <div><dt>{{ t('lines.model') }}</dt><dd>{{ hardware.identity.model || '—' }}</dd></div>
              <div v-if="hardware.details.hardware_revision">
                <dt>{{ t('device.hardwareVersion') }}</dt>
                <dd>{{ hardware.details.hardware_revision }}</dd>
              </div>
              <div v-for="fact in selectedOperatorFacts" :key="fact.id">
                <dt>{{ fact.label }}</dt>
                <dd>{{ fact.value }}</dd>
              </div>
              <div>
                <dt>{{ t('lines.signal') }}</dt>
                <dd class="configuration-summary__signal">
                  <SignalBars
                    :value="selectedLine?.signal_quality"
                    :flight-mode="hardware.flight_mode_known && hardware.flight_mode"
                  />
                  <span>
                    {{
                      hardware.flight_mode_known && hardware.flight_mode
                        ? t('device.flightMode')
                        : selectedLine?.signal_quality == null
                          ? '—'
                          : `${selectedLine.signal_quality}%`
                    }}
                  </span>
                </dd>
              </div>
              <div
                v-if="hardware.details.access_technologies != null || hardware.details.serving_radio"
              >
                <dt>{{ t('device.accessTechnology') }}</dt>
                <dd>
                  {{
                    detailedServingTechnologyLabel(
                      hardware.details.serving_radio,
                      hardware.details.access_technologies
                    ) || t('device.unknownTechnology')
                  }}
                </dd>
              </div>
              <div
                v-if="hardware.details.access_technologies != null || hardware.details.serving_radio"
              >
                <dt>{{ t('device.currentBand') }}</dt>
                <dd>
                  {{ servingBandLabel(hardware.details.serving_radio) || t('device.notReported') }}
                </dd>
              </div>
              <div>
                <dt>IMEI</dt>
                <dd>
                  <SensitiveValue
                    :value="hardware.identity.equipment_identifier"
                    label="IMEI"
                  />
                </dd>
              </div>
              <div>
                <dt>{{ t('lines.firmware') }}</dt>
                <dd>{{ hardware.identity.firmware || '—' }}</dd>
              </div>
              <div>
                <dt>ICCID</dt>
                <dd><SensitiveValue :value="selectedLine?.iccid" label="ICCID" /></dd>
              </div>
              <div>
                <dt>{{ t('device.primaryPort') }}</dt>
                <dd>{{ hardware.details.primary_port || selectedDevice?.port || '—' }}</dd>
              </div>
              <div v-if="selectedDevice?.signal_dbm != null">
                <dt>RSSI</dt>
                <dd>{{ selectedDevice.signal_dbm }} dBm</dd>
              </div>
              <div v-if="selectedDevice?.signal_rsrp != null">
                <dt>RSRP</dt>
                <dd>{{ selectedDevice.signal_rsrp }} dBm</dd>
              </div>
              <div v-if="selectedDevice?.signal_rsrq != null">
                <dt>RSRQ</dt>
                <dd>{{ selectedDevice.signal_rsrq }} dB</dd>
              </div>
              <div v-if="hardware.details.snr != null">
                <dt>SNR</dt>
                <dd>{{ hardware.details.snr }} dB</dd>
              </div>
            </dl>
            <details v-if="hardware.details.ports.length" class="hardware-ports">
              <summary class="ui-disclosure-summary">
                <span><Cable :size="16" />{{ t('device.portDetails') }}</span>
                <small>{{ t('device.moduleCount', { count: hardware.details.ports.length }) }}</small>
                <ChevronDown
                  class="ui-disclosure-summary__chevron"
                  :size="16"
                  aria-hidden="true"
                />
              </summary>
              <ul>
                <li v-for="port in hardware.details.ports" :key="`${port.name}:${port.type_code}`">
                  <code>{{ port.name }}</code>
                  <span>{{ modemPortTypeLabel(port.type) }}</span>
                </li>
              </ul>
            </details>
          </section>
        </template>

        <template v-else-if="activeTab === 'network'">
          <section class="configuration-section">
            <header><Plane :size="18" /><h4>{{ t('device.radio') }}</h4></header>
            <label class="configuration-toggle">
              <span>
                <strong>{{ t('device.flightMode') }}</strong>
                <small v-if="!hardware.flight_mode_known">{{ t('lines.unknownState') }}</small>
                <small v-else-if="!flightModeWritable">
                  {{ readOnlyReason(hardware.capabilities.flight_mode) || t('device.notWritable') }}
                </small>
              </span>
              <span class="configuration-toggle__control">
                <input
                  class="ui-switch"
                  type="checkbox"
                  role="switch"
                  :checked="hardware.flight_mode"
                  :disabled="hardwareBusy || !flightModeWritable"
                  @change="changeRadio"
                />
              </span>
            </label>
          </section>

          <section class="configuration-section">
            <header class="network-selection-heading">
              <RadioTower :size="18" />
              <h4>{{ t('device.networkSelection') }}</h4>
              <small
                v-if="
                  selectedNetworkSelection?.policy?.mode === 'manual' &&
                  selectedNetworkSelection.policy.operator_code
                "
              >
                {{
                  t('device.currentTarget', {
                    operator: selectedNetworkSelection.policy.operator_code
                  })
                }}
              </small>
            </header>
            <div class="network-selection">
              <LoadingSkeletonBoundary
                :loading="selectedNetworkSelection?.policyStatus === 'loading'"
              >
                <template #skeleton>
                  <SectionSkeleton
                    :label="t('device.loadingNetworkSettings')"
                    variant="form"
                    :rows="3"
                  />
                </template>
                <div
                  v-if="
                    selectedNetworkSelection?.policyStatus === 'error' ||
                    selectedNetworkSelection?.policyStatus === 'forbidden'
                  "
                  class="network-selection__load-error"
                >
                  <p>{{ selectedNetworkSelection.policyError }}</p>
                  <button
                    class="secondary-action"
                    type="button"
                    @click="loadNetworkSelection(selectedLineID, true)"
                  >
                    {{ t('common.retry') }}
                  </button>
                </div>
                <template v-else-if="selectedNetworkSelection?.policyStatus === 'ready'">
                <fieldset
                  class="network-selection-mode"
                  :data-selection="selectedNetworkSelection.mode"
                  :disabled="selectedNetworkSelection.saving"
                >
                  <legend class="sr-only">{{ t('device.networkSelectionMode') }}</legend>
                  <div class="network-selection-mode__options">
                    <span class="network-selection-mode__slider" aria-hidden="true" />
                    <label>
                      <input
                        class="ui-choice-input--hidden"
                        type="radio"
                        value="auto"
                        :checked="selectedNetworkSelection.mode === 'auto'"
                        @change="changeNetworkSelectionMode('auto')"
                      />
                      <span>{{ t('device.automatic') }}</span>
                    </label>
                    <label>
                      <input
                        class="ui-choice-input--hidden"
                        type="radio"
                        value="manual"
                        :checked="selectedNetworkSelection.mode === 'manual'"
                        @change="changeNetworkSelectionMode('manual')"
                      />
                      <span>{{ t('device.manual') }}</span>
                    </label>
                  </div>
                  <LoaderCircle
                    v-if="selectedNetworkSelection.saving"
                    class="spin network-selection-mode__pending"
                    :size="16"
                  />
                </fieldset>

                <p
                  v-if="selectedNetworkSelection.policyError"
                  class="inline-error network-selection__policy-error"
                  role="status"
                  :title="
                    selectedNetworkSelection.policy?.applied === false
                      ? selectedNetworkSelection.policy.last_error
                      : undefined
                  "
                >
                  {{ selectedNetworkSelection.policyError }}
                </p>

                <div
                  v-if="selectedNetworkSelection.mode === 'manual'"
                  class="manual-network-selection"
                >
                  <header>
                    <strong>{{ t('device.availableNetworks') }}</strong>
                    <button
                      class="secondary-action"
                      type="button"
                      :disabled="
                        selectedNetworkSelection.scanStatus === 'loading' ||
                        selectedNetworkSelection.saving
                      "
                      @click="refreshMobileNetworks"
                    >
                      <RotateCw
                        :class="{ spin: selectedNetworkSelection.scanStatus === 'loading' }"
                        :size="15"
                      />
                      {{ t('device.searchAgain') }}
                    </button>
                  </header>

                  <div
                    v-if="selectedNetworkSelection.scanStatus === 'loading'"
                    class="network-scan-state"
                    role="status"
                  >
                    <LoaderCircle class="spin" :size="17" />
                    {{ t('device.searchingNetworks') }}
                  </div>
                  <div
                    v-else-if="selectedNetworkSelection.scanStatus === 'error'"
                    class="network-scan-state is-error"
                    role="status"
                  >
                    <AlertCircle :size="17" />
                    {{ selectedNetworkSelection.scanError }}
                  </div>
                  <p
                    v-else-if="selectedNetworkSelection.scanStatus === 'idle'"
                    class="network-scan-state"
                  >
                    {{ t('device.searchToSelect') }}
                  </p>
                  <p
                    v-else-if="!selectedNetworkSelection.scan?.networks.length"
                    class="network-scan-state"
                  >
                    {{ t('device.noAvailableNetworks') }}
                  </p>
                  <div v-else class="mobile-network-list">
                    <button
                      v-for="network in selectedNetworkSelection.scan.networks"
                      :key="`${network.operator_code}-${network.access_technologies}`"
                      type="button"
                      :class="{
                        'is-selected':
                          selectedNetworkSelection.policy?.mode === 'manual' &&
                          selectedNetworkSelection.policy.operator_code ===
                            network.operator_code,
                        'is-forbidden': network.status === 'forbidden'
                      }"
                      :disabled="
                        network.status === 'forbidden' ||
                        selectedNetworkSelection.saving
                      "
                      @click="chooseMobileNetwork(network)"
                    >
                      <span class="mobile-network-list__identity">
                        <strong>{{ mobileNetworkName(network) }}</strong>
                        <small>
                          {{ network.operator_code }} · {{ mobileNetworkTechnology(network) }}
                        </small>
                      </span>
                      <span class="mobile-network-list__status">
                        <LoaderCircle
                          v-if="
                            selectedNetworkSelection.selectingOperatorCode ===
                            network.operator_code
                          "
                          class="spin"
                          :size="16"
                        />
                        <CheckCircle2
                          v-else-if="
                            selectedNetworkSelection.policy?.mode === 'manual' &&
                            selectedNetworkSelection.policy.operator_code ===
                              network.operator_code
                          "
                          :size="16"
                        />
                        <span>{{ mobileNetworkStatusLabel(network) }}</span>
                      </span>
                    </button>
                  </div>
                </div>
                </template>
              </LoadingSkeletonBoundary>
            </div>
          </section>

          <section class="configuration-section">
            <header><Network :size="18" /><h4>{{ t('device.mobileNetwork') }}</h4></header>
            <label class="configuration-toggle data-toggle">
              <span>
                <strong>{{ t('device.mobileData') }}</strong>
                <small v-if="dataConnectionDetail">
                  {{ dataConnectionDetail }}
                </small>
              </span>
              <span class="configuration-toggle__control">
                <input
                  class="ui-switch"
                  type="checkbox"
                  role="switch"
                  :checked="hardware.network_enabled"
                  :disabled="hardwareBusy || !dataConnectionWritable"
                  @change="changeDataConnection"
                />
              </span>
            </label>
            <div class="data-primary-settings">
              <label class="data-apn-field">
                <span>APN</span>
                <input
                  v-model.trim="apn"
                  :placeholder="apnPlaceholder"
                  :disabled="
                    hardwareBusy ||
                    hardware.network_enabled ||
                    !dataConnectionWritable
                  "
                />
              </label>
              <fieldset
                class="ip-mode-field"
                :disabled="
                  hardwareBusy ||
                  hardware.network_enabled ||
                  !dataConnectionWritable
                "
              >
                <legend>{{ t('device.ipMode') }}</legend>
                <div class="ip-mode-options">
                  <label>
                    <input class="ui-choice-input--hidden" v-model="ipFamily" type="radio" value="ipv4" />
                    <span>IPv4</span>
                  </label>
                  <label>
                    <input class="ui-choice-input--hidden" v-model="ipFamily" type="radio" value="ipv6" />
                    <span>IPv6</span>
                  </label>
                  <label>
                    <input class="ui-choice-input--hidden" v-model="ipFamily" type="radio" value="ipv4v6" />
                    <span>IPv4 + IPv6</span>
                  </label>
                </div>
              </fieldset>
              <p v-if="hardware.network_enabled && dataConnectionWritable">
                {{ t('device.dataLocksAPN') }}
              </p>
            </div>
            <div
              class="data-connection-status"
              :class="{ 'is-connected': Boolean(connectedDataConnection) }"
              role="status"
            >
              <span class="data-connection-status__dot" aria-hidden="true" />
              <span>
                <strong>{{ dataConnectionStatusLabel }}</strong>
              </span>
            </div>
            <dl v-if="dataConnectionFacts.length" class="data-connection-facts">
              <div v-for="fact in dataConnectionFacts" :key="fact.label">
                <dt>{{ fact.label }}</dt>
                <dd>{{ fact.value }}</dd>
              </div>
            </dl>
          </section>

          <section class="configuration-section">
            <details class="advanced-profiles">
              <summary class="ui-disclosure-summary">
                <span>
                  <Database :size="18" /><strong>{{ t('device.advancedProfiles') }}</strong>
                </span>
                <small v-if="profiles.length">
                  {{ t('device.moduleCount', { count: profiles.length }) }}
                </small>
                <ChevronDown
                  class="ui-disclosure-summary__chevron"
                  :size="16"
                  aria-hidden="true"
                />
              </summary>
              <div class="advanced-profiles__body">
                <div class="advanced-profiles__actions">
                  <button class="secondary-action" type="button" @click="chooseProfile()">
                    <Plus :size="15" />
                    {{ t('common.add') }}
                  </button>
                </div>
                <LoadingSkeletonBoundary :loading="profileLoadStatus === 'loading'">
                  <template #skeleton>
                    <SectionSkeleton
                      :label="t('device.loadingProfiles')"
                      variant="rows"
                      :rows="3"
                    />
                  </template>
                  <p v-if="profileError" class="inline-error">{{ profileError }}</p>
                  <div v-else class="profile-list">
                  <div
                    v-for="profile in profiles"
                    :key="profile.profile_id"
                    :class="{ 'is-selected': editingProfileID === profile.profile_id }"
                  >
                    <button type="button" @click="chooseProfile(profile)">
                      <span>
                        <strong>{{ profile.profile_name || `Profile ${profile.profile_id}` }}</strong>
                        <small>{{ profile.apn || t('device.noAPN') }}</small>
                      </span>
                      <span>{{ profile.ip_family || profile.ip_type }}</span>
                    </button>
                    <button
                      class="icon-button"
                      type="button"
                      :title="t('device.deleteProfile')"
                      @click.stop="deleteProfile(profile)"
                    >
                      <Trash2 :size="16" />
                    </button>
                  </div>
                  </div>
                </LoadingSkeletonBoundary>
                <form class="profile-form" @submit.prevent="saveProfile">
                  <label><span>{{ t('device.name') }}</span><input v-model.trim="profileName" /></label>
                  <label><span>APN</span><input v-model.trim="profileAPN" /></label>
                  <div class="field">
                    <span>IP</span>
                    <SelectControl
                      :model-value="profileIPFamily"
                      :options="profileIPFamilyOptions"
                      label="IP"
                      @change="selectProfileIPFamily"
                    />
                  </div>
                  <label>
                    <span>{{ t('common.username') }}</span>
                    <input v-model.trim="profileUser" autocomplete="username" />
                  </label>
                  <label>
                    <span>{{ t('common.password') }}</span>
                    <input
                      v-model="profilePassword"
                      type="password"
                      autocomplete="new-password"
                    />
                  </label>
                  <button
                    class="primary-action"
                    type="submit"
                    :disabled="profilePending || !profileDirty"
                  >
                    <LoaderCircle v-if="profilePending" class="spin" :size="16" />
                    <Save v-else :size="16" />
                    {{ t('common.save') }}
                  </button>
                </form>
              </div>
            </details>
          </section>
        </template>

        <template v-else-if="activeTab === 'sim'">
          <section class="configuration-section">
            <header><CardSim :size="18" /><h4>SIM</h4></header>
            <LoadingSkeletonBoundary :loading="simLoadStatus === 'loading'">
              <template #skeleton>
                <SectionSkeleton
                  :label="t('device.loadingSIM')"
                  variant="facts"
                  :rows="6"
                />
              </template>
              <p v-if="simError" class="inline-error">{{ simError }}</p>
              <template v-else-if="simStatus">
              <dl class="configuration-facts">
                <div>
                  <dt>ICCID</dt>
                  <dd><SensitiveValue :value="simStatus.identifier" label="ICCID" /></dd>
                </div>
                <div>
                  <dt>IMSI</dt>
                  <dd><SensitiveValue :value="simStatus.imsi" label="IMSI" /></dd>
                </div>
                <div v-if="simStatus.sim_type !== 'unknown'">
                  <dt>{{ t('device.simType') }}</dt>
                  <dd>{{ simTypeLabel(simStatus.sim_type) }}</dd>
                </div>
                <div v-for="fact in simOperatorFacts" :key="fact.id">
                  <dt>{{ fact.label }}</dt>
                  <dd>{{ fact.value }}</dd>
                </div>
                <div>
                  <dt>{{ t('device.locked') }}</dt>
                  <dd>{{ simLockLabel(simStatus.unlock_required) }}</dd>
                </div>
                <div v-if="simAttemptsLeft">
                  <dt>{{ t('device.attemptsLeft') }}</dt>
                  <dd>{{ simAttemptsLeft }}</dd>
                </div>
                <template v-if="simStatus.sim_slots_known">
                  <div>
                    <dt>{{ t('device.currentSlot') }}</dt>
                    <dd>{{ simStatus.current_sim_slot_known ? simStatus.current_sim_slot : '—' }}</dd>
                  </div>
                  <div>
                    <dt>{{ t('device.primarySlot') }}</dt>
                    <dd>{{ simStatus.primary_sim_slot_known ? simStatus.primary_sim_slot : '—' }}</dd>
                  </div>
                </template>
                <template v-if="simStatus.sim_type === 'esim'">
                  <div>
                    <dt>{{ t('device.esimStatus') }}</dt>
                    <dd>{{ esimStatusLabel(simStatus.esim_status) }}</dd>
                  </div>
                  <div><dt>EID</dt><dd>{{ simStatus.eid || '—' }}</dd></div>
                  <div>
                    <dt>{{ t('device.profileManagement') }}</dt>
                    <dd>
                      {{
                        simStatus.profile_management.supported
                          ? t('device.available')
                          : t('device.notSupportedYet')
                      }}
                    </dd>
                  </div>
                </template>
              </dl>
              <div
                v-if="simStatus.sim_slots.length > 0"
                class="sim-slot-list"
                :aria-label="t('device.simSlots')"
              >
                <div
                  v-for="slot in simStatus.sim_slots"
                  :key="slot.index"
                  class="sim-slot"
                  :class="{ 'is-current': slot.current }"
                >
                  <span class="sim-slot__name">
                    {{
                      simStatus.sim_slots_known
                        ? t('device.slot', { number: slot.index })
                        : t('device.currentSIM')
                    }}
                  </span>
                  <strong class="sim-slot__state">
                    {{ slot.present ? t('device.cardInserted') : t('device.noCard') }}
                  </strong>
                  <span
                    v-if="slot.present && slot.sim_type !== 'unknown'"
                    class="sim-slot__type"
                  >
                    {{ simTypeLabel(slot.sim_type) }}
                  </span>
                  <span v-if="slot.current" class="sim-slot__badge">{{ t('device.inUse') }}</span>
                  <span v-if="slot.current && currentSIMIdentity" class="sim-slot__identity">
                    {{ currentSIMIdentity }}
                  </span>
                </div>
              </div>
              </template>
            </LoadingSkeletonBoundary>
          </section>

          <section class="configuration-section">
            <header><ShieldAlert :size="18" /><h4>PIN</h4></header>
            <form class="sim-form" @submit.prevent="applySIMCommand">
              <div class="field">
                <span>{{ t('device.operation') }}</span>
                <SelectControl
                  :model-value="simOperation"
                  :options="simOperationOptions"
                  :label="t('device.operation')"
                  @change="selectSIMOperation"
                />
              </div>
              <label v-if="simOperation !== 'send_puk'">
                <span>{{ simOperation === 'change_pin' ? t('device.currentPIN') : 'PIN' }}</span>
                <input v-model="simPIN" type="password" inputmode="numeric" maxlength="8" autocomplete="off" />
              </label>
              <label v-if="simOperation === 'send_puk'">
                <span>PUK</span>
                <input v-model="simPUK" type="password" inputmode="numeric" maxlength="8" autocomplete="off" />
              </label>
              <label v-if="simOperation === 'send_puk' || simOperation === 'change_pin'">
                <span>{{ t('device.newPIN') }}</span>
                <input v-model="simNewPIN" type="password" inputmode="numeric" maxlength="8" autocomplete="off" />
              </label>
              <label v-if="simOperation === 'enable_pin'" class="inline-check">
                <input v-model="simProtectionEnabled" class="ui-check" type="checkbox" />
                <span>{{ t('device.enableProtection') }}</span>
              </label>
              <button class="primary-action" type="submit" :disabled="simPending">
                <LoaderCircle v-if="simPending" class="spin" :size="16" />
                {{ t('device.apply') }}
              </button>
            </form>
          </section>
        </template>

        <template v-else-if="activeTab === 'sms'">
          <section class="configuration-section">
            <header>
              <MessageSquareText :size="18" /><h4>{{ t('device.smsSettings') }}</h4>
            </header>
            <label class="configuration-toggle">
              <span>
                <strong>{{ t('device.requestDeliveryReports') }}</strong>
                <small
                  v-if="messaging.delivery_reports_support === 'unsupported'"
                  class="configuration-toggle__unsupported"
                >
                  {{ t('device.deliveryReportsUnsupported') }}
                </small>
                <small v-else>{{ t('device.deliveryReportsDescription') }}</small>
              </span>
              <span class="configuration-toggle__control">
                <input
                  class="ui-switch"
                  type="checkbox"
                  role="switch"
                  :aria-label="t('device.requestDeliveryReports')"
                  :checked="messaging.delivery_reports_enabled"
                  :disabled="hardwareBusy"
                  @change="applyDeliveryReports"
                />
              </span>
            </label>
          </section>
        </template>

        <template v-else-if="activeTab === 'voice'">
          <section class="configuration-section">
            <header>
              <Phone :size="18" />
              <h4>{{ t('device.voice') }}</h4>
              <button
                class="secondary-action voice-reprobe"
                type="button"
                :disabled="hardwareBusy"
                @click="reprobeVoice"
              >
                <LoaderCircle
                  v-if="savingOperation === 'reprobe_voice'"
                  class="spin"
                  :size="16"
                />
                <RotateCw v-else :size="16" />
                {{ t('device.reprobeVoice') }}
              </button>
            </header>
            <div class="voice-capabilities">
              <div
                class="voice-status"
                :class="{
                  'is-available': voiceAvailable,
                  'is-warning': voiceCallControlWarning
                }"
              >
                <CheckCircle2 v-if="voiceAvailable" :size="18" />
                <AlertCircle v-else :size="18" />
                <span>
                  <strong>{{ t('diagnostics.callControl') }}</strong>
                  <small>{{ voiceCallControlDetail }}</small>
                </span>
              </div>
              <div
                class="voice-status"
                :class="{ 'is-available': voiceMediaAvailable }"
              >
                <AudioLines :size="18" />
                <span>
                  <strong>{{ t('lines.voiceCalling') }}</strong>
                  <small>{{ voiceMediaDetail }}</small>
                </span>
              </div>
              <div
                class="voice-status"
                :class="{ 'is-available': selectedLineVoLTEAvailable }"
              >
                <RadioTower :size="18" />
                <span>
                  <strong>{{ selectedVoiceModeTitle }}</strong>
                  <small>{{ selectedVoiceModeLabel }}</small>
                </span>
              </div>
              <div
                class="voice-status"
                :class="{ 'is-available': hardware.capabilities.vowifi.readable }"
              >
                <Network :size="18" />
                <span>
                  <strong>VoWiFi</strong>
                  <small>{{ capabilityStatus(hardware.capabilities.vowifi, 'vowifi') }}</small>
                </span>
              </div>
            </div>
          </section>

          <section class="configuration-section">
            <header>
              <PhoneIncoming :size="18" /><h4>{{ t('device.incomingCalls') }}</h4>
            </header>
            <fieldset
              class="incoming-policy"
              :disabled="hardwareBusy || incomingCallControlUnavailable"
              :aria-describedby="
                incomingCallControlUnavailable
                  ? 'incoming-policy-call-control-unavailable'
                  : rejectCallUnavailable
                    ? 'incoming-policy-reject-unavailable'
                    : undefined
              "
            >
              <legend>{{ t('device.linePolicy') }}</legend>
              <div
                class="incoming-policy__options"
                :data-selection="incomingPolicyDraft"
              >
                <span class="incoming-policy__slider" aria-hidden="true" />
                <label>
                  <input
                    class="ui-choice-input--hidden"
                    v-model="incomingPolicyDraft"
                    type="radio"
                    value="receive"
                    @change="applyIncomingPolicy"
                  />
                  <span>{{ t('device.receive') }}</span>
                </label>
                <label>
                  <input
                    class="ui-choice-input--hidden"
                    v-model="incomingPolicyDraft"
                    type="radio"
                    value="do_not_disturb"
                    :disabled="rejectCallUnavailable"
                    @change="applyIncomingPolicy"
                  />
                  <span>{{ t('device.doNotDisturb') }}</span>
                </label>
              </div>
            </fieldset>
            <div v-if="!incomingCallControlUnavailable" class="incoming-policy__status">
              <span>{{ t('device.current') }}</span>
              <strong>{{ policyLabel(incomingCalls.effective_policy) }}</strong>
              <small v-if="!incomingCalls.global_receive_calls">
                {{ t('device.globalDoNotDisturbNote') }}
              </small>
            </div>
            <p
              v-if="incomingCallControlUnavailable"
              id="incoming-policy-call-control-unavailable"
              class="incoming-policy__notice"
            >
              {{ t('device.callControlUnavailable') }}
            </p>
            <p
              v-else-if="rejectCallUnavailable"
              id="incoming-policy-reject-unavailable"
              class="incoming-policy__notice"
            >
              {{ t('device.rejectUnavailable') }}
            </p>
          </section>

          <section class="configuration-section">
            <header><RadioTower :size="18" /><h4>VoLTE</h4></header>
            <label class="configuration-toggle">
              <span>
                <strong>{{ t('device.enableVolte') }}</strong>
                <small v-if="volteStatusDetail">{{ volteStatusDetail }}</small>
                <small v-else>{{ volteStatusLabel }}</small>
              </span>
              <span class="configuration-toggle__control">
                <input
                  class="ui-switch"
                  type="checkbox"
                  role="switch"
                  :aria-label="t('device.enableVolte')"
                  :checked="voltePolicyDraft === 'enabled'"
                  :disabled="hardwareBusy || !hardware.capabilities.volte.writable"
                  @change="applyVoLTE"
                />
              </span>
            </label>
            <dl class="configuration-facts volte-provisioning">
              <div>
                <dt>{{ t('device.carrierConfiguration') }}</dt>
                <dd>{{ volteCarrierConfiguration }}</dd>
              </div>
              <div>
                <dt>{{ t('device.imsProfile') }}</dt>
                <dd>{{ volteIMSProfile }}</dd>
              </div>
            </dl>
            <div
              v-if="hardware.volte.restart_required && !selectedResource?.recovering"
              class="restart-required"
              role="status"
            >
              <span>
                <strong>{{ t('device.waitingRestart') }}</strong>
                <small>{{ t('device.volteWritten') }}</small>
              </span>
              <button
                class="primary-action restart-action"
                type="button"
                :disabled="hardwareBusy"
                @click="applyModemRestart"
              >
                <LoaderCircle
                  v-if="savingOperation === 'restart_modem'"
                  class="spin"
                  :size="16"
                />
                <RotateCw v-else :size="16" />
                {{ t('device.restartModem') }}
              </button>
            </div>
          </section>
        </template>

        <template v-else>
          <section class="configuration-section">
            <header><Send :size="18" /><h4>USSD</h4></header>
            <LoadingSkeletonBoundary :loading="ussdLoadStatus === 'loading'">
              <template #skeleton>
                <SectionSkeleton
                  :label="t('device.loadingUSSD')"
                  variant="facts"
                  :rows="3"
                />
              </template>
              <p v-if="ussdError" class="inline-error">{{ ussdError }}</p>
              <div v-else-if="ussdStatus" class="ussd-status">
                <strong>{{ ussdStateLabel(ussdStatus.state) }}</strong>
                <span v-if="ussdStatus.network_notification">{{ ussdStatus.network_notification }}</span>
                <span v-if="ussdStatus.network_request">{{ ussdStatus.network_request }}</span>
              </div>
            </LoadingSkeletonBoundary>
            <form class="ussd-form" @submit.prevent="submitUSSD(ussdStatus?.state === 'user-response' ? 'respond' : 'initiate')">
              <input v-model.trim="ussdCommand" placeholder="*123#" autocomplete="off" />
              <button class="primary-action" type="submit" :disabled="ussdPending || !ussdCommand">
                <LoaderCircle v-if="ussdPending" class="spin" :size="16" />
                <Send v-else :size="16" />
                {{ t('device.send') }}
              </button>
              <button
                v-if="ussdStatus && ussdStatus.state !== 'idle'"
                class="secondary-action"
                type="button"
                :disabled="ussdPending"
                @click="submitUSSD('cancel')"
              >
                {{ t('device.cancelSession') }}
              </button>
            </form>
            <pre v-if="ussdResult">{{ ussdResult }}</pre>
          </section>
        </template>
        </div>
      </LoadingSkeletonBoundary>
    </div>
  </DeviceWorkspace>
  </SettingsLoadBoundary>
</template>

<style scoped>
.device-configuration {
  --device-workspace-gutter: clamp(20px, 2.8vw, 42px);

  width: 100%;
  min-width: 0;
}

.device-module-list {
  min-width: 0;
  padding-inline: var(--device-workspace-gutter);
}

.device-detail {
  min-width: 0;
  padding-bottom: var(--settings-page-end-gutter);
}

.module-toolbar,
.configuration-section > header {
  display: flex;
  align-items: center;
  gap: 9px;
}

.module-toolbar {
  min-height: 46px;
  justify-content: space-between;
  border-bottom: 1px solid var(--border);
}

.module-toolbar > div {
  display: flex;
  align-items: baseline;
  gap: var(--space-2);
}

.module-toolbar h3,
.configuration-section h4 {
  margin: 0;
  font-size: var(--text-md);
}

.module-toolbar span {
  color: var(--muted);
  font-size: var(--text-xs);
}

.module-grid {
  display: grid;
  width: min(100%, 852px);
  grid-template-columns: repeat(auto-fit, minmax(min(320px, 100%), 1fr));
  align-items: stretch;
  justify-content: start;
  gap: var(--space-3);
  padding: 14px 1px 16px;
}

.module-grid > :deep(.module-card) {
  width: 100%;
  height: auto;
  max-width: var(--card-max);
}

.device-module-list__error {
  margin: 0 0 14px;
}

.data-apn-field,
.profile-form label,
.sim-form label,
.configuration-control-row label {
  display: grid;
  gap: 5px;
}

.data-apn-field > span,
.profile-form label > span,
.sim-form label > span,
.configuration-control-row label > span {
  color: var(--muted);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
}

.data-apn-field input,
.profile-form input,
.profile-form select,
.sim-form input,
.sim-form select,
.configuration-control-row select,
.ussd-form input {
  width: 100%;
  height: 36px;
  min-width: 0;
  padding: 0 9px;
  font-size: var(--text-sm);
  color: var(--text);
  background: var(--surface);
  border: 1px solid var(--border-strong);
  border-radius: var(--radius-xs);
}

.primary-action,
.secondary-action {
  display: inline-flex;
  min-height: 34px;
  align-items: center;
  justify-content: center;
  gap: 6px;
  padding: 0 11px;
  font-size: var(--text-sm);
  font-weight: var(--weight-strong);
  border-radius: var(--radius-xs);
}

.primary-action {
  color: var(--on-accent);
  background: var(--accent);
}

.secondary-action {
  color: var(--text);
  background: var(--surface);
  border: 1px solid var(--border-strong);
}

.primary-action:disabled,
.secondary-action:disabled {
  cursor: not-allowed;
  opacity: 0.55;
}

.device-tabs {
  display: flex;
  min-width: 0;
  padding-inline: var(--device-workspace-gutter);
  overflow-x: auto;
  border-bottom: 1px solid var(--border);
}

.device-tabs button {
  display: inline-flex;
  min-width: 104px;
  min-height: 44px;
  flex: 0 1 132px;
  align-items: center;
  justify-content: center;
  gap: 6px;
  color: var(--muted);
  font-size: var(--text-sm);
  border-bottom: 2px solid transparent;
}

.device-tabs button.is-selected {
  color: var(--accent-strong);
  background: var(--surface-selected);
  border-bottom-color: var(--accent);
}

.selected-module-context {
  min-width: 0;
  padding: 14px var(--device-workspace-gutter);
  border-bottom: 1px solid var(--border);
}

.selected-module-context__identity {
  display: flex;
  min-width: 0;
  flex-direction: column;
  gap: 3px;
}

.selected-module-context__identity > span {
  color: var(--muted);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
}

.selected-module-context__name {
  display: flex;
  min-width: 0;
  align-items: center;
  gap: var(--space-2);
}

.selected-module-context__name > strong {
  min-width: 0;
  overflow: hidden;
  font-size: var(--text-md);
  text-overflow: ellipsis;
  white-space: nowrap;
}

.selected-module-context__default {
  width: auto;
  margin-left: auto;
  white-space: nowrap;
}

.module-name-edit-button,
.module-name-editor button {
  display: grid;
  width: 30px;
  height: 30px;
  flex: 0 0 30px;
  place-items: center;
  color: var(--muted);
  border: 1px solid transparent;
  border-radius: var(--radius-xs);
}

.module-name-edit-button:hover,
.module-name-editor button:hover:not(:disabled) {
  color: var(--accent-strong);
  background: var(--surface-selected);
  border-color: var(--border-strong);
}

.module-name-editor button.module-name-editor__save {
  color: var(--accent-strong);
}

.module-name-editor button.module-name-editor__save:hover:not(:disabled) {
  color: var(--accent-strong);
  background: var(--accent-soft);
  border-color: var(--accent);
}

.module-name-editor button.module-name-editor__cancel {
  color: var(--danger);
}

.module-name-editor button.module-name-editor__cancel:hover:not(:disabled) {
  color: var(--danger);
  background: var(--danger-soft);
  border-color: var(--danger);
}

.module-name-editor {
  display: flex;
  min-width: 0;
  max-width: min(100%, 460px);
  align-items: center;
  gap: 5px;
}

.module-name-editor input {
  width: min(360px, 55vw);
  height: 34px;
  min-width: 160px;
  padding: 0 9px;
  font-size: var(--text-md);
}

.module-name-error {
  margin: 2px 0 0;
  color: var(--danger);
  font-size: var(--text-xs);
}

.device-configuration__body {
  width: 100%;
  min-width: 0;
  padding-inline: var(--device-workspace-gutter);
}

.device-recovery-notice {
  display: flex;
  width: min(100%, 520px);
  min-height: 52px;
  align-items: center;
  gap: 10px;
  margin-top: 14px;
  padding: 9px 11px;
  color: var(--warning-strong);
  background: var(--warning-soft);
  border: 1px solid var(--warning-border);
  border-radius: var(--radius-sm);
}

.device-recovery-notice > span {
  display: flex;
  min-width: 0;
  flex-direction: column;
  gap: 2px;
}

.device-recovery-notice small {
  color: var(--warning);
  font-size: var(--text-xs);
}

.configuration-section {
  padding: 18px 0;
  border-bottom: 1px solid var(--border);
}

.configuration-section > header {
  min-height: 32px;
  margin-bottom: 13px;
  color: var(--accent-strong);
}

.configuration-section > header h4 {
  color: var(--text);
}

.voice-reprobe {
  margin-left: auto;
}

.line-label-form {
  display: grid;
  width: min(100%, 720px);
  gap: var(--space-3);
}

.line-label-form__name {
  display: flex;
  min-width: 0;
  align-items: flex-end;
  gap: 10px;
  flex-wrap: wrap;
}

.line-label-form__name > label {
  display: grid;
  width: min(100%, 240px);
  gap: 5px;
}

.line-label-form__name > label > span,
.line-color-picker legend {
  color: var(--muted);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
}

.line-label-form__name > label input {
  width: 100%;
  height: 36px;
  min-width: 0;
  padding: 0 9px;
  font-size: var(--text-sm);
  color: var(--text);
  background: var(--surface);
  border: 1px solid var(--border-strong);
  border-radius: var(--radius-xs);
}

.line-color-picker {
  min-width: 0;
  padding: 0;
  margin: 0;
  border: 0;
}

.line-color-picker legend {
  padding: 0;
  margin-bottom: 5px;
}

.line-color-picker__options {
  display: grid;
  grid-template-columns: repeat(8, 30px);
  gap: 7px 6px;
}

.line-color-picker__options label {
  position: relative;
  display: grid;
  place-items: center;
  cursor: pointer;
}

.line-color-picker__options span {
  display: grid;
  width: 30px;
  height: 26px;
  place-items: center;
  border: 1px solid;
  border-radius: var(--radius-xs);
  transition:
    box-shadow var(--motion-fast) var(--ease-standard),
    transform var(--motion-fast) var(--ease-standard);
}

.line-color-picker__options label:hover span {
  transform: translateY(-1px);
}

.line-color-picker__options input:checked + span {
  box-shadow:
    0 0 0 2px var(--surface),
    0 0 0 4px currentColor;
}

.line-color-picker__options input:focus-visible + span {
  outline: 2px solid var(--accent);
  outline-offset: 3px;
}

.line-color-picker:disabled label {
  cursor: not-allowed;
  opacity: 0.55;
}

.line-label-form__controls {
  display: flex;
  align-items: flex-end;
  gap: var(--space-3);
  flex-wrap: wrap;
}

.line-label-form__actions {
  display: flex;
  margin-left: auto;
  align-items: center;
  gap: 10px;
}

.line-label-form__actions .primary-action {
  width: auto;
}

.line-label-form__name > :deep(.line-tag) {
  height: 34px;
  max-width: 160px;
  padding: 0 10px;
  font-size: var(--text-sm);
  line-height: 32px;
  border-radius: var(--radius-xs);
}

.line-label-status {
  min-height: 18px;
  margin: 5px 0 0;
  color: var(--accent-strong);
  font-size: var(--text-xs);
}

.line-label-status.is-error {
  color: var(--danger);
}

.section-action {
  margin-left: auto;
}

.configuration-summary dl,
.configuration-facts {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 12px 20px;
  margin: 0;
}

.configuration-summary dt,
.configuration-facts dt {
  color: var(--muted);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
}

.configuration-summary dd,
.configuration-facts dd {
  margin: 3px 0 0;
  overflow-wrap: anywhere;
  font-size: var(--text-sm);
}

.configuration-summary__signal {
  display: flex;
  align-items: center;
  gap: 7px;
}

.hardware-ports {
  margin-top: 14px;
  padding-top: var(--space-3);
  border-top: 1px solid var(--border);
}

.hardware-ports > summary {
  display: flex;
  min-height: 32px;
  align-items: center;
  gap: var(--space-2);
  color: var(--text);
  cursor: pointer;
}

.hardware-ports > summary > span {
  display: inline-flex;
  align-items: center;
  gap: var(--space-2);
}

.hardware-ports > summary > span svg {
  color: var(--accent-strong);
}

.hardware-ports > summary > small {
  margin-left: auto;
  color: var(--muted);
  font-size: var(--text-xs);
}

.hardware-ports ul {
  display: grid;
  gap: 0;
  margin: 8px 0 0;
  padding: 0;
  border: 1px solid var(--border);
  border-radius: var(--radius-sm);
  list-style: none;
}

.hardware-ports li {
  display: flex;
  min-width: 0;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-4);
  padding: 9px 11px;
  border-bottom: 1px solid var(--border);
}

.hardware-ports li:last-child {
  border-bottom: 0;
}

.hardware-ports code {
  overflow-wrap: anywhere;
  color: var(--text);
  font-size: var(--text-xs);
}

.hardware-ports li span {
  flex: 0 0 auto;
  color: var(--muted);
  font-size: var(--text-xs);
}

.configuration-toggle,
.voice-status,
.ussd-status {
  display: flex;
  width: 100%;
  max-width: var(--settings-field-max);
  min-height: 56px;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-3);
}

.configuration-toggle > span:first-child,
.ussd-status {
  display: flex;
  flex-direction: column;
  align-items: flex-start;
  justify-content: center;
  gap: 2px;
}

.configuration-toggle small {
  color: var(--muted);
  font-size: var(--text-xs);
}

.configuration-toggle small.configuration-toggle__unsupported {
  color: var(--danger);
  font-weight: var(--weight-strong);
}

.configuration-toggle__control {
  display: flex;
  align-items: center;
  gap: 7px;
}

.restart-required {
  display: flex;
  width: 100%;
  max-width: var(--settings-field-max);
  min-height: 52px;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-3);
  margin-top: var(--space-2);
  padding: 8px 10px;
  color: var(--warning-strong);
  background: var(--warning-soft);
  border: 1px solid var(--warning-border);
  border-radius: var(--radius-sm);
}

.volte-provisioning {
  width: 100%;
  max-width: var(--settings-preference-content-max);
  grid-template-columns: repeat(2, minmax(0, 1fr));
  padding-top: var(--space-3);
  margin-top: var(--space-1);
  border-top: 1px solid var(--border);
}

.restart-required > span {
  display: flex;
  min-width: 0;
  flex-direction: column;
  gap: 1px;
}

.restart-required small {
  color: var(--warning);
  font-size: var(--text-xs);
}

.restart-action {
  flex: 0 0 auto;
  background: var(--warning);
}

.data-toggle {
  padding-bottom: var(--space-3);
  border-bottom: 1px solid var(--border);
}

.data-primary-settings {
  display: grid;
  width: 100%;
  max-width: var(--settings-device-content-max);
  grid-template-columns: minmax(180px, 320px) minmax(280px, 420px);
  align-items: end;
  gap: 14px;
  margin-top: 14px;
}

.data-primary-settings > p {
  grid-column: 1 / -1;
  color: var(--muted);
  font-size: var(--text-xs);
}

.data-apn-field input:disabled {
  color: var(--muted);
  cursor: not-allowed;
  background: var(--surface-sunken);
}

.ip-mode-field {
  min-width: 0;
  margin: 0;
  padding: 0;
  border: 0;
}

.ip-mode-field legend {
  margin-bottom: 5px;
  color: var(--muted);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
}

.ip-mode-options {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 3px;
  padding: 3px;
  background: var(--surface-subtle);
  border: 1px solid var(--border-strong);
  border-radius: var(--radius-sm);
}

.ip-mode-options label {
  position: relative;
  min-width: 0;
  cursor: pointer;
}

.ip-mode-options span {
  display: flex;
  min-height: 30px;
  align-items: center;
  justify-content: center;
  padding: 0 8px;
  color: var(--muted);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
  white-space: nowrap;
  border-radius: var(--radius-xs);
}

.ip-mode-options input:checked + span {
  color: var(--text);
  background: var(--control-selected);
  box-shadow: var(--elev-1);
}

.ip-mode-options input:focus-visible + span {
  outline: 2px solid var(--accent);
  outline-offset: 1px;
}

.ip-mode-field:disabled .ip-mode-options {
  cursor: not-allowed;
  opacity: 0.55;
}

.ip-mode-field:disabled .ip-mode-options label {
  cursor: not-allowed;
}

.data-connection-status {
  display: flex;
  width: 100%;
  max-width: var(--settings-device-content-max);
  min-height: 42px;
  align-items: center;
  gap: 9px;
  margin-top: 14px;
  padding-top: var(--space-3);
  color: var(--muted);
  border-top: 1px solid var(--border);
}

.data-connection-status__dot {
  width: 8px;
  height: 8px;
  flex: 0 0 auto;
  background: var(--muted);
  border-radius: 50%;
}

.data-connection-status.is-connected .data-connection-status__dot {
  background: var(--accent);
}

.data-connection-status > span:last-child {
  display: flex;
  min-width: 0;
  flex-direction: column;
  gap: 1px;
}

.data-connection-status strong {
  color: var(--text);
  font-size: var(--text-sm);
}

.data-connection-status small {
  overflow: hidden;
  color: var(--muted);
  font-size: var(--text-xs);
  text-overflow: ellipsis;
  white-space: nowrap;
}

.data-connection-facts {
  display: grid;
  width: 100%;
  max-width: var(--settings-device-content-max);
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 10px 20px;
  padding: 12px 0;
  margin: 0;
  border-top: 1px solid var(--border);
  border-bottom: 1px solid var(--border);
}

.data-connection-facts > div {
  min-width: 0;
}

.data-connection-facts dt {
  color: var(--muted);
  font-size: var(--text-2xs);
  font-weight: var(--weight-strong);
}

.data-connection-facts dd {
  margin: 3px 0 0;
  overflow-wrap: anywhere;
  font-size: var(--text-xs);
}

.network-selection {
  width: 100%;
  max-width: var(--settings-device-content-max);
}

.manual-network-selection > header {
  display: flex;
  min-height: 34px;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-3);
}

.network-selection-heading small {
  margin-left: auto;
  color: var(--muted);
  font-size: var(--text-xs);
}

.network-selection__load-error {
  display: flex;
  max-width: var(--settings-field-max);
  align-items: center;
  justify-content: space-between;
  gap: var(--space-3);
}

.network-selection__load-error p {
  margin: 0;
  color: var(--danger);
  font-size: var(--text-xs);
}

.network-selection-mode {
  position: relative;
  width: 100%;
  max-width: 340px;
  margin: 7px 0 0;
  padding: 0 28px 0 0;
  border: 0;
}

.network-selection-mode__options {
  position: relative;
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  padding: 3px;
  overflow: hidden;
  isolation: isolate;
  background: var(--surface-subtle);
  border: 1px solid var(--border-strong);
  border-radius: var(--radius-sm);
}

.network-selection-mode__slider {
  position: absolute;
  z-index: 0;
  top: 3px;
  bottom: 3px;
  left: 3px;
  width: calc((100% - 6px) / 2);
  pointer-events: none;
  background: var(--control-selected);
  border-radius: var(--radius-xs);
  box-shadow: var(--elev-1);
  transition: transform var(--motion-base) var(--ease-standard);
}

.network-selection-mode[data-selection='manual'] .network-selection-mode__slider {
  transform: translateX(100%);
}

.network-selection-mode__options label {
  position: relative;
  z-index: 1;
  cursor: pointer;
}

.network-selection-mode__options label > span {
  display: flex;
  min-height: 32px;
  align-items: center;
  justify-content: center;
  color: var(--muted);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
  border-radius: var(--radius-xs);
}

.network-selection-mode__options input:checked + span {
  color: var(--text);
}

.network-selection-mode__options input:focus-visible + span {
  outline: 2px solid var(--accent);
  outline-offset: 1px;
}

.network-selection-mode:disabled {
  opacity: 0.6;
}

.network-selection-mode:disabled label {
  cursor: not-allowed;
}

.network-selection-mode__pending {
  position: absolute;
  top: 11px;
  right: 0;
  color: var(--muted);
}

.network-selection__policy-error {
  margin-bottom: 0;
}

.manual-network-selection {
  margin-top: 14px;
  padding-top: var(--space-3);
  border-top: 1px solid var(--border);
}

.manual-network-selection > header .secondary-action {
  min-height: 30px;
}

.network-scan-state {
  display: flex;
  min-height: 50px;
  align-items: center;
  gap: var(--space-2);
  margin: 5px 0 0;
  color: var(--muted);
  font-size: var(--text-xs);
}

.network-scan-state.is-error {
  color: var(--danger);
}

.mobile-network-list {
  margin-top: 6px;
  border-top: 1px solid var(--border);
}

.mobile-network-list > button {
  display: grid;
  width: 100%;
  min-height: 58px;
  grid-template-columns: minmax(0, 1fr) auto;
  align-items: center;
  gap: var(--space-4);
  padding: 9px 8px;
  color: inherit;
  text-align: left;
  border-bottom: 1px solid var(--border);
}

.mobile-network-list > button:hover:not(:disabled),
.mobile-network-list > button:focus-visible {
  background: var(--surface-selected);
}

.mobile-network-list > button:focus-visible {
  outline: 2px solid var(--accent);
  outline-offset: -2px;
}

.mobile-network-list > button.is-selected {
  color: var(--accent-strong);
}

.mobile-network-list > button.is-forbidden {
  cursor: not-allowed;
  opacity: 0.55;
}

.mobile-network-list__identity {
  display: flex;
  min-width: 0;
  flex-direction: column;
  gap: 2px;
}

.mobile-network-list__identity strong {
  overflow: hidden;
  font-size: var(--text-sm);
  text-overflow: ellipsis;
  white-space: nowrap;
}

.mobile-network-list__identity small,
.mobile-network-list__status {
  color: var(--muted);
  font-size: var(--text-xs);
}

.mobile-network-list__status {
  display: inline-flex;
  align-items: center;
  gap: 6px;
}

.mobile-network-list > button.is-selected .mobile-network-list__status {
  color: var(--accent-strong);
}

@media (prefers-reduced-motion: reduce) {
  .network-selection-mode__slider {
    transition: none;
  }
}

.advanced-profiles > summary {
  display: flex;
  min-height: 32px;
  align-items: center;
  gap: var(--space-2);
  color: var(--text);
  cursor: pointer;
}

.advanced-profiles > summary > span {
  display: inline-flex;
  align-items: center;
  gap: 9px;
}

.advanced-profiles > summary > span svg {
  color: var(--accent-strong);
}

.advanced-profiles > summary > small {
  margin-left: auto;
  color: var(--muted);
  font-size: var(--text-xs);
}

.advanced-profiles__body {
  margin-top: var(--space-3);
  padding-top: var(--space-3);
  border-top: 1px solid var(--border);
}

.advanced-profiles__actions {
  display: flex;
  justify-content: flex-end;
}

.profile-list {
  display: grid;
  gap: 7px;
  margin-top: var(--space-3);
}

.profile-list > div {
  display: grid;
  min-width: 0;
  min-height: 48px;
  grid-template-columns: minmax(0, 1fr) auto;
  align-items: center;
  gap: 10px;
  padding: var(--space-1);
  background: var(--surface-subtle);
  border: 1px solid var(--border);
  border-radius: var(--radius-xs);
}

.profile-list > div > button:first-child {
  display: grid;
  min-width: 0;
  min-height: 38px;
  grid-template-columns: minmax(0, 1fr) auto;
  align-items: center;
  gap: 10px;
  padding: 4px 6px;
  color: inherit;
  text-align: left;
  background: transparent;
}

.profile-list small,
.profile-list > div > button > span:nth-child(2) {
  color: var(--muted);
  font-size: var(--text-xs);
}

.profile-list > div.is-selected {
  border-color: var(--accent);
}

.profile-list > div > button > span:first-child {
  display: flex;
  min-width: 0;
  flex-direction: column;
  gap: 2px;
}

.profile-form,
.sim-form {
  display: grid;
  grid-template-columns: repeat(5, minmax(120px, 1fr)) auto;
  align-items: end;
  gap: 9px;
  margin-top: var(--space-3);
}

.sim-form {
  grid-template-columns: repeat(4, minmax(130px, 1fr)) auto;
}

.inline-check {
  display: flex !important;
  min-height: 36px;
  align-items: center;
  gap: 7px;
}

.sim-slot-list {
  display: flex;
  flex-wrap: wrap;
  gap: var(--space-2);
  margin-top: var(--space-3);
  padding-top: var(--space-3);
  border-top: 1px solid var(--border);
}

.sim-slot {
  display: grid;
  min-width: 190px;
  grid-template-columns: minmax(0, 1fr) auto;
  grid-template-areas:
    "name badge"
    "state badge"
    "type badge"
    "identity identity";
  gap: 3px 10px;
  padding: 10px 12px;
  background: var(--surface-subtle);
  border: 1px solid var(--border);
  border-radius: var(--radius-sm);
}

.sim-slot__name {
  grid-area: name;
  color: var(--muted);
  font-size: var(--text-2xs);
}

.sim-slot__state {
  grid-area: state;
  font-size: var(--text-sm);
  font-weight: var(--weight-strong);
}

.sim-slot__type {
  grid-area: type;
  color: var(--muted);
  font-size: var(--text-2xs);
}

.sim-slot__badge {
  grid-area: badge;
  align-self: center;
  color: var(--accent-strong);
  font-size: var(--text-2xs);
  font-weight: var(--weight-strong);
}

.sim-slot__identity {
  grid-area: identity;
  min-width: 0;
  overflow: hidden;
  color: var(--muted);
  font-size: var(--text-2xs);
  text-overflow: ellipsis;
  white-space: nowrap;
}

.sim-slot.is-current {
  border-color: var(--accent);
  background: var(--accent-soft);
}

.configuration-control-row {
  display: grid;
  width: 100%;
  max-width: var(--settings-preference-content-max);
  grid-template-columns: minmax(180px, 520px) auto;
  align-items: end;
  justify-content: start;
  gap: 9px;
}

.configuration-control-row + .configuration-facts {
  margin-top: 13px;
}

.configuration-control-status {
  display: flex;
  flex-wrap: wrap;
  gap: 5px 8px;
  margin: 9px 0 0;
  color: var(--muted);
  font-size: var(--text-xs);
}

.configuration-control-status strong {
  color: var(--text);
}

.incoming-policy {
  width: 100%;
  max-width: var(--settings-field-max);
  margin: 0;
  padding: 0;
  border: 0;
}

.incoming-policy legend {
  margin-bottom: 5px;
  color: var(--muted);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
}

.incoming-policy__options {
  position: relative;
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 0;
  padding: 3px;
  overflow: hidden;
  isolation: isolate;
  background: var(--surface-subtle);
  border: 1px solid var(--border-strong);
  border-radius: var(--radius-sm);
}

.incoming-policy__slider {
  position: absolute;
  z-index: 0;
  top: 3px;
  bottom: 3px;
  left: 3px;
  width: calc((100% - 6px) / 2);
  pointer-events: none;
  background: var(--control-selected);
  border-radius: var(--radius-xs);
  box-shadow: var(--elev-1);
  transform: translateX(0);
  transition: transform var(--motion-base) var(--ease-standard);
}

.incoming-policy__options[data-selection='do_not_disturb'] .incoming-policy__slider {
  transform: translateX(100%);
}

.incoming-policy__options label {
  position: relative;
  z-index: 1;
  min-width: 0;
  cursor: pointer;
}

.incoming-policy__options span {
  display: flex;
  min-height: 32px;
  align-items: center;
  justify-content: center;
  padding: 0 8px;
  color: var(--muted);
  font-size: var(--text-xs);
  font-weight: var(--weight-strong);
  border-radius: var(--radius-xs);
}

.incoming-policy__options input:checked + span {
  color: var(--text);
}

.incoming-policy__options input:focus-visible + span {
  outline: 2px solid var(--accent);
  outline-offset: 1px;
}

.incoming-policy:disabled {
  cursor: not-allowed;
  opacity: 0.55;
}

.incoming-policy:disabled label {
  cursor: not-allowed;
}

@media (prefers-reduced-motion: reduce) {
  .incoming-policy__slider {
    transition: none;
  }
}

.incoming-policy__status {
  display: flex;
  min-height: 28px;
  flex-wrap: wrap;
  align-items: center;
  gap: 6px;
  color: var(--muted);
  font-size: var(--text-xs);
}

.incoming-policy__status strong {
  color: var(--text);
}

.incoming-policy__status small {
  margin-left: var(--space-1);
  color: var(--muted);
}

.incoming-policy__notice {
  min-height: 28px;
  margin: 0;
  color: var(--muted);
  font-size: var(--text-xs);
  line-height: 28px;
}

.incoming-policy__options input:disabled + span {
  cursor: not-allowed;
  opacity: 0.5;
}

.voice-capabilities {
  display: grid;
  width: 100%;
  max-width: 1120px;
  grid-template-columns: repeat(auto-fit, minmax(min(100%, 190px), 1fr));
  gap: var(--space-2);
}

.voice-status {
  justify-content: flex-start;
  padding: 0 12px;
  color: var(--danger);
  background: var(--surface-subtle);
  border: 1px solid var(--border);
  border-radius: var(--radius-xs);
}

.voice-status span {
  display: flex;
  flex-direction: column;
  gap: 2px;
}

.voice-status small {
  color: var(--muted);
  font-size: var(--text-xs);
}

.voice-status.is-available {
  color: var(--accent-strong);
}

.voice-status.is-warning {
  color: var(--warning);
}

.voice-status.is-pending {
  color: var(--muted-strong);
}

.inline-error,
.inline-warning {
  display: flex;
  align-items: flex-start;
  gap: 7px;
  margin: 10px 0;
  color: var(--danger);
  font-size: var(--text-xs);
}

.inline-warning {
  color: var(--warning);
}

.ussd-form {
  display: flex;
  gap: var(--space-2);
  margin-top: var(--space-3);
}

.ussd-form input {
  flex: 1;
}

.ussd-status {
  gap: var(--space-1);
}

.ussd-status span {
  color: var(--muted);
  font-size: var(--text-xs);
}

pre {
  margin: 12px 0 0;
  padding: 10px;
  overflow: auto;
  font-size: var(--text-xs);
  white-space: pre-wrap;
  background: var(--surface-subtle);
  border: 1px solid var(--border);
  border-radius: var(--radius-xs);
}

@media (max-width: 1100px) {
  .profile-form,
  .sim-form {
    grid-template-columns: repeat(2, minmax(0, 1fr));
  }

}

@media (max-width: 640px) {
  .device-configuration {
    --device-workspace-gutter: 16px;
  }

  .device-module-list {
    padding-inline: var(--device-workspace-gutter);
    padding-bottom: max(
      var(--settings-page-end-gutter),
      env(safe-area-inset-bottom)
    );
  }

  .module-grid {
    width: 100%;
    grid-template-columns: minmax(0, 1fr);
  }

  .module-grid > :deep(.module-card) {
    max-width: none;
  }

  .device-detail {
    padding-bottom: max(
      var(--settings-page-end-gutter),
      env(safe-area-inset-bottom)
    );
  }

  .selected-module-context {
    padding-block: 10px;
  }

  .selected-module-context__identity > span {
    display: none;
  }

  .selected-module-context__default {
    width: auto;
  }

  .line-label-form,
  .data-primary-settings,
  .profile-form,
  .sim-form,
  .configuration-control-row,
  .configuration-summary dl,
  .configuration-facts,
  .data-connection-facts {
    grid-template-columns: 1fr;
  }

  .primary-action,
  .secondary-action {
    width: 100%;
  }

  .restart-required {
    max-width: none;
    align-items: stretch;
    flex-direction: column;
  }

  .module-toolbar > .secondary-action,
  .section-action,
  .manual-network-selection > header .secondary-action {
    width: auto;
  }

  .ussd-form {
    flex-direction: column;
  }

  .voice-capabilities {
    grid-template-columns: 1fr;
  }
}

</style>
