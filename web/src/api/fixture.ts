import type { ListQuery, MessageQuery, MessageSearchQuery, ModemDeckGateway } from './gateway'
import type {
  ActiveCallSnapshot,
  AboutInfo,
  BootstrapResponse,
  CallFilter,

  CallRecordingSegment,
  CallRecordingState,
  CallRecord,
  CallSession,
  CallTestStatus,
  CommandReceipt,
  ConnectionProfile,
  Contact,
  ContactInput,
  CreateMemberInput,
  CreateDeviceInput,
  CreateProxyInput,
  DeleteConnectionProfileInput,
  Device,
  DeviceConfiguration,
  DeviceFeatureCapability,
  DeviceHardwareConfiguration,
  DiagnosticLogEntry,
  DiagnosticLogPage,
  DiagnosticLogQuery,
  DiagnosticLogStreamHandlers,
  DiagnosticsSnapshot,
  GlobalCallSettings,
  IncomingCallPolicy,
  LineLabelResult,
  LineSettings,
  LineSummary,
  IOSPairingDevice,
  IOSPairingPendingCredential,
  IOSPairingResult,
  IOSPairingStatus,
  Message,
  MessageEventStreamHandlers,
  MessageReadInput,
  MessageThread,
  MobileNetworkScan,
  NetworkSelectionPolicy,
  NetworkStatus,
  OutgoingCallReservation,
  Page,
  ProxyDeleteResult,
  ProxyInstance,
  ProxyMutation,
  RecordingSettings,
  RenameDeviceInput,
  RuntimeEventStreamHandlers,
  RuntimeState,
  SaveConnectionProfileInput,
  SendMessageInput,
  SIMCommandInput,
  SIMStatus,
  SystemSettings,
  TelegramUnit,
  TelegramUnitInput,
  TLSSettings,
  UpdateCheck,
  UpdateComponent,
  UpdateOperation,
  UpdateOperationComponentState,
  UpdateDeviceConfigurationInput,
  UpdateGlobalCallSettingsInput,
  UpdateLineLabelInput,
  UpdateLineSettingsInput,
  UpdateMemberInput,
  UpdateSystemSettingsInput,
  UpdateNetworkSelectionInput,
  UpdateProxyInput,
  UpdateTLSSettingsInput,
  USSDCommandInput,
  USSDResponse,
  USSDStatus,
  UserAccount
} from './types'
import {
  ApiError,
  IOS_PAIRING_DEVICE_LIMIT,
  isLineColorPresetID
} from './types'
import { parsePhoneNumberFromString } from 'libphonenumber-js/min'
import { contactNumberIdentity } from '../utils/communicationAddress'
import { normalizeDialTarget } from '../utils/dialTarget'
import { isIPAddress, isLoopbackAddress } from '../utils/ipAddress'
import { normalizedPhoneIdentity, phoneIdentitiesMatch } from '../utils/lineIdentity'
import {
  minimumPasswordCharacters,
  passwordCharacterCount
} from '../utils/password'
import { proxyCredentialError } from '../utils/proxyCredentials'

const MAIN_ICCID = '8986012345678900001'
const TRAVEL_ICCID = '8984045678901230002'
const MAIN_IMSI = '001010000000001'
const TRAVEL_IMSI = '001020000000002'
const MAIN_PHONE = '+1 202 555 0101'
const TRAVEL_PHONE = '+1 202 555 0102'
const ALEX_NAME = 'Alex Rowan'
const ALEX_PHONE = '+1 202 555 0103'
const CASEY_NAME = 'Casey Morgan'
const MEMBER_PROFILE_NAME = 'Casey Park'
const CASEY_PHONE = '+1 202 555 0104'
const CASEY_WORK_PHONE = '+1 202 555 0105'
const SAMPLE_CONTACT_NAME = 'Sample Contact'
const SAMPLE_CONTACT_PHONE = '+1 202 555 0106'
const UNKNOWN_CALLER_PHONE = '+1 202 555 0107'
const FIXTURE_APPLICATION_VERSION =
  typeof import.meta.env?.VITE_MODEMDECK_BUILD_ID === 'string' &&
  import.meta.env.VITE_MODEMDECK_BUILD_ID.trim()
    ? import.meta.env.VITE_MODEMDECK_BUILD_ID.trim()
    : 'v9.8.7'

function fixtureThreadKey(
  lineID: string,
  peer: string
): string {
  return `${lineID.trim()}|${peer.trim()}`
}

function fixtureThreadForQuery(
  query: MessageQuery | MessageReadInput
): MessageThread | undefined {
  const lineID = query.line_id.trim()
  const peer = query.peer.trim()
  return threads.find(thread => {
    return thread.line_id === lineID && thread.peer.trim() === peer
  })
}

type FixtureContact = Contact & { revision: number }

const contacts: FixtureContact[] = [
  {
    id: 'contact-alex',
    display_name: ALEX_NAME,
    favorite: true,
    preferred_line_id: 'line-fixture-main',
    phones: [{ id: 'phone-alex', label: 'Mobile', number: ALEX_PHONE, primary: true }],
    notes: 'Demo contact',
    revision: 3
  },
  {
    id: 'contact-casey',
    display_name: CASEY_NAME,
    favorite: false,
    preferred_line_id: 'line-fixture-travel',
    phones: [
      { id: 'phone-casey-mobile', label: 'Mobile', number: CASEY_PHONE, primary: true },
      { id: 'phone-casey-work', label: 'Work', number: CASEY_WORK_PHONE, primary: false }
    ],
    revision: 2
  },
  {
    id: 'contact-riley',
    display_name: SAMPLE_CONTACT_NAME,
    favorite: false,
    phones: [{ id: 'phone-sample-contact', label: 'Mobile', number: SAMPLE_CONTACT_PHONE, primary: true }],
    revision: 1
  }
]

const threads: MessageThread[] = [
  {
    key: fixtureThreadKey('line-fixture-main', ALEX_PHONE),
    line_id: 'line-fixture-main',
    peer: ALEX_PHONE,
    contact_id: 'contact-alex',
    contact_name: ALEX_NAME,
    last_message_id: '102',
    last_timestamp: '2026-07-23T09:42:00Z',
    last_content: 'Thanks — I’ll check it later.',
    unread_count: 1,
    marked_unread: false,
    favorite: true
  },
  {
    key: fixtureThreadKey('line-fixture-travel', CASEY_PHONE),
    line_id: 'line-fixture-travel',
    peer: CASEY_PHONE,
    contact_id: 'contact-casey',
    contact_name: CASEY_NAME,
    last_message_id: '103',
    last_timestamp: '2026-07-22T14:18:00Z',
    last_content: 'The demo workspace is ready.',
    unread_count: 0,
    marked_unread: false,
    favorite: false
  },
  {
    key: fixtureThreadKey('line-fixture-main', SAMPLE_CONTACT_PHONE),
    line_id: 'line-fixture-main',
    peer: SAMPLE_CONTACT_PHONE,
    contact_id: 'contact-riley',
    contact_name: SAMPLE_CONTACT_NAME,
    last_message_id: '105',
    last_timestamp: '2026-07-20T06:05:00Z',
    last_content: 'Got it, thank you.',
    unread_count: 0,
    marked_unread: false,
    favorite: false
  }
]

const messagesByThread: Record<string, Message[]> = {
  [fixtureThreadKey('line-fixture-main', ALEX_PHONE)]: [
    {
      id: '101',
      line_id: 'line-fixture-main',
      peer: ALEX_PHONE,
      direction: 'outgoing',
      content: 'The test device is back online.',
      timestamp: '2026-07-23T09:38:00Z',
      type: 2,
      status: 2,
      delivery_status: 'delivered'
    },
    {
      id: '102',
      line_id: 'line-fixture-main',
      peer: ALEX_PHONE,
      direction: 'incoming',
      content: 'Thanks — I’ll check it later.',
      timestamp: '2026-07-23T09:42:00Z',
      type: 1,
      status: 1,
      delivery_status: ''
    }
  ],
  [fixtureThreadKey('line-fixture-travel', CASEY_PHONE)]: [
    {
      id: '103',
      line_id: 'line-fixture-travel',
      peer: CASEY_PHONE,
      direction: 'incoming',
      content: 'The demo workspace is ready.',
      timestamp: '2026-07-22T14:18:00Z',
      type: 1,
      status: 1,
      delivery_status: ''
    }
  ],
  [fixtureThreadKey('line-fixture-main', SAMPLE_CONTACT_PHONE)]: [
    {
      id: '104',
      line_id: 'line-fixture-main',
      peer: SAMPLE_CONTACT_PHONE,
      direction: 'outgoing',
      content: 'The sample report is available.',
      timestamp: '2026-07-20T05:59:00Z',
      type: 2,
      status: 2,
      delivery_status: 'submitted'
    },
    {
      id: '105',
      line_id: 'line-fixture-main',
      peer: SAMPLE_CONTACT_PHONE,
      direction: 'incoming',
      content: 'Got it, thank you.',
      timestamp: '2026-07-20T06:05:00Z',
      type: 1,
      status: 1,
      delivery_status: ''
    }
  ]
}

const calls: CallRecord[] = [
  {
    id: 'call-1',
    line_id: 'line-fixture-main',
    direction: 'incoming',
    remote_number: ALEX_PHONE,
    display_name: ALEX_NAME,
    contact_id: 'contact-alex',
    started_at: '2026-07-23T08:52:00Z',
    ended_at: '2026-07-23T08:57:12Z',
    duration_seconds: 312,
    missed: false,
    do_not_disturb: false,
    read: false,
    favorite: true,
    has_recordings: true
  },
  {
    id: 'call-2',
    line_id: 'line-fixture-main',
    direction: 'incoming',
    remote_number: UNKNOWN_CALLER_PHONE,
    started_at: '2026-07-22T11:14:00Z',
    ended_at: '2026-07-22T11:14:31Z',
    duration_seconds: 0,
    missed: true,
    do_not_disturb: false,
    read: false,
    favorite: false,
    has_recordings: false
  },
  {
    id: 'call-3',
    line_id: 'line-fixture-travel',
    direction: 'outgoing',
    remote_number: CASEY_PHONE,
    display_name: CASEY_NAME,
    contact_id: 'contact-casey',
    started_at: '2026-07-22T07:30:00Z',
    ended_at: '2026-07-22T07:33:46Z',
    duration_seconds: 226,
    missed: false,
    do_not_disturb: false,
    read: false,
    favorite: false,
    has_recordings: true
  },
  {
    id: 'call-4',
    line_id: 'line-fixture-main',
    direction: 'incoming',
    remote_number: UNKNOWN_CALLER_PHONE,
    started_at: '2026-07-21T23:42:00Z',
    ended_at: '2026-07-21T23:42:01Z',
    duration_seconds: 0,
    missed: false,
    do_not_disturb: true,
    read: false,
    favorite: false,
    has_recordings: false
  }
]
const favoriteRecordingCallIDs = new Set<string>(['call-1'])

const diagnosticLogFixtures: DiagnosticLogEntry[] = [
  {
    id: 41,
    timestamp: '2026-07-23T11:58:42Z',
    level: 'info',
    source: 'application',
    component: 'application',
    caller: 'main.go:42',
    message: 'ModemDeck service started',
    fields: { version: 'fixture', address: ':8080' }
  },
  {
    id: 42,
    timestamp: '2026-07-23T11:58:43Z',
    level: 'info',
    source: 'application',
    component: 'communications',
    caller: 'diagnostic_logging.go:32',
    message: 'hardware snapshot synchronized',
    fields: { provider: 'modemmanager', line_count: 2, revision: 'fixture-revision-8' }
  },
  {
    id: 43,
    timestamp: '2026-07-23T11:59:12Z',
    level: 'info',
    source: 'application',
    component: 'devices',
    caller: 'device_configuration.go:188',
    message: 'device configuration applied',
    fields: {
      line_id: 'line-fixture-main',
      operation: 'set_volte_policy',
      revision: 'fixture-revision-8'
    }
  },
  {
    id: 44,
    timestamp: '2026-07-23T12:00:00Z',
    level: 'info',
    source: 'application',
    component: 'communications',
    caller: 'diagnostic_logging.go:61',
    message: 'SMS received',
    fields: { line_id: 'line-fixture-travel', message_id: 'fixture-message-44' }
  }
]

function clone<T>(value: T): T {
  return structuredClone(value)
}

function fixtureLineKey(line: LineSummary): string {
  return line.id.trim()
}

function includes(value: string | undefined, query: string): boolean {
  return (value || '').toLocaleLowerCase().includes(query)
}

function normalizedQuery(query: ListQuery = {}): string {
  return (query.q || '').trim().toLocaleLowerCase()
}

function fixturePageLimit(query: { limit?: number }): number {
  const requested = Number(query.limit)
  return Number.isSafeInteger(requested) && requested > 0
    ? Math.min(requested, 200)
    : 50
}

function fixturePageOffset(query: { cursor?: string }): number {
  if (!query.cursor) return 0
  const match = /^fixture:(\d+)$/.exec(query.cursor)
  if (!match) throw new ApiError('分页游标无效', 400, 'invalid_argument', 'cursor')
  return Number(match[1])
}

function fixturePage<T>(
  values: T[],
  query: { cursor?: string; limit?: number }
): Page<T> {
  const offset = fixturePageOffset(query)
  const limit = fixturePageLimit(query)
  const items = values.slice(offset, offset + limit)
  const nextOffset = offset + items.length
  const hasMore = nextOffset < values.length
  return clone({
    items,
    meta: {
      limit,
      next_cursor: hasMore ? `fixture:${nextOffset}` : '',
      has_more: hasMore
    }
  })
}

function fixtureMessagePage(values: Message[], query: MessageQuery): Page<Message> {
  const loaded = fixturePageOffset(query)
  const limit = fixturePageLimit(query)
  const end = Math.max(0, values.length - loaded)
  const place = query.through && !query.cursor ? values.findIndex(message => message.id === query.through) : end
  if (place < 0) throw new ApiError('Message is no longer in this conversation', 404, 'message_not_found')
  const start = Math.max(0, place - limit)
  const items = values.slice(start, end)
  const nextLoaded = loaded + items.length
  const hasMore = start > 0
  return clone({
    items,
    meta: {
      limit,
      next_cursor: hasMore ? `fixture:${nextLoaded}` : '',
      has_more: hasMore
    }
  })
}

let fixtureRecordingURL = ''

function recordingFixtureURL(): string {
  if (fixtureRecordingURL) return fixtureRecordingURL
  const sampleRate = 8000
  const sampleCount = sampleRate
  const bytes = new Uint8Array(44 + sampleCount * 2)
  const view = new DataView(bytes.buffer)
  const write = (offset: number, value: string) => {
    for (let index = 0; index < value.length; index += 1) {
      view.setUint8(offset + index, value.charCodeAt(index))
    }
  }
  write(0, 'RIFF')
  view.setUint32(4, bytes.length - 8, true)
  write(8, 'WAVE')
  write(12, 'fmt ')
  view.setUint32(16, 16, true)
  view.setUint16(20, 1, true)
  view.setUint16(22, 1, true)
  view.setUint32(24, sampleRate, true)
  view.setUint32(28, sampleRate * 2, true)
  view.setUint16(32, 2, true)
  view.setUint16(34, 16, true)
  write(36, 'data')
  view.setUint32(40, sampleCount * 2, true)
  for (let index = 0; index < sampleCount; index += 1) {
    const envelope = Math.min(1, index / 200, (sampleCount - index) / 200)
    const sample = Math.sin((2 * Math.PI * 440 * index) / sampleRate) * envelope
    view.setInt16(44 + index * 2, Math.round(sample * 5000), true)
  }
  fixtureRecordingURL = URL.createObjectURL(new Blob([bytes], { type: 'audio/wav' }))
  return fixtureRecordingURL
}

export type FixtureGatewayOptions = {
  lineCount?: number
  noDevices?: boolean
  initialIncomingCall?: boolean | 'occupied'
  initialConcurrentCalls?: boolean
  initialOutgoingReservation?: 'owned' | 'occupied'
  initialSoftwareUpdate?: boolean | 'hardware'
  initialDiagnosticsFailure?: boolean
  externalAccessDiagnostic?: 'origin-sni'
}

function fixtureLines(count: number): LineSummary[] {
  const result: LineSummary[] = []
  if (count >= 1) {
    result.push({
      id: 'line-fixture-main',
      iccid: MAIN_ICCID,
      imsi: MAIN_IMSI,
      phone_number: MAIN_PHONE,
      operator: 'Aurora Mobile',
      home_operator_code: '00101',
      home_operator_name: 'Aurora Mobile',
      home_country_iso: 'ZZ',
      serving_operator_code: '00101',
      serving_operator_name: 'Aurora Mobile',
      serving_country_iso: 'ZZ',
      registration_state_known: true,
      registration_state_code: 1,
      registration_state: 'home',
      roaming: false,
      emergency_only: false,
      device_imei: '860000000006656',
      device_name: 'Main cellular modem',
      line_label: 'Line A',
      line_color: 'violet',
      model: 'Fixture modem 1',
      firmware: 'Fixture 1.0',
      state: 'registered',
      radio_desired_enabled: true,
      radio_desired_enabled_known: true,
      access_technologies: 1 << 14,
      serving_radio: {
        access_technology: 'lte',
        duplex_mode: 'fdd',
        band: 'B1',
        channel: 100,
        channel_type: 'earfcn',
        source: 'quectel-qnwinfo'
      },
      signal_quality: 82,
      capabilities: {
        modem: true,
        sim: true,
        voice: true,
        messaging: true,
        media: true,
        dial: true,
        answer: true,
        reject: true,
        hangup: true,
        dtmf: true,
        message: true
      }
    })
  }
  if (count >= 2) {
    result.push({
      id: 'line-fixture-travel',
      iccid: TRAVEL_ICCID,
      imsi: TRAVEL_IMSI,
      phone_number: TRAVEL_PHONE,
      operator: 'Pine Wireless',
      home_operator_code: '00102',
      home_operator_name: 'Pine Wireless',
      home_country_iso: 'ZZ',
      serving_operator_code: '00101',
      serving_operator_name: 'Aurora Mobile',
      serving_country_iso: 'ZZ',
      registration_state_known: true,
      registration_state_code: 5,
      registration_state: 'roaming',
      roaming: true,
      emergency_only: false,
      device_imei: '860000000009347',
      device_name: 'Travel cellular modem',
      line_label: 'Line B',
      line_color: 'teal',
      model: 'Fixture modem 2',
      firmware: 'Fixture 1.0',
      state: 'registered',
      radio_desired_enabled: true,
      radio_desired_enabled_known: true,
      access_technologies: 1 << 14,
      serving_radio: {
        access_technology: 'lte',
        duplex_mode: 'fdd',
        band: 'B3',
        channel: 1650,
        channel_type: 'earfcn',
        source: 'quectel-qnwinfo'
      },
      signal_quality: 76,
      capabilities: {
        modem: true,
        sim: true,
        voice: true,
        messaging: true,
        media: false,
        dial: true,
        answer: true,
        reject: false,
        hangup: true,
        dtmf: false,
        message: true
      }
    })
  }
  for (let index = result.length; index < count; index += 1) {
    const displayIndex = index + 1
    result.push({
      id: `line-fixture-${displayIndex}`,
      iccid: `89860000000000000${String(displayIndex).padStart(2, '0')}`,
      imsi: `0010100000000${String(displayIndex).padStart(2, '0')}`,
      phone_number: `+1 202 555 ${String(100 + displayIndex).padStart(4, '0')}`,
      operator: `Fixture Network ${displayIndex}`,
      home_operator_code: `001${String(displayIndex).padStart(2, '0')}`,
      home_operator_name: `Fixture Network ${displayIndex}`,
      home_country_iso: 'ZZ',
      serving_operator_code: `001${String(displayIndex).padStart(2, '0')}`,
      serving_operator_name: `Fixture Network ${displayIndex}`,
      serving_country_iso: 'ZZ',
      registration_state_known: true,
      registration_state_code: 1,
      registration_state: 'home',
      roaming: false,
      emergency_only: false,
      device_imei: `8600000000${String(displayIndex).padStart(5, '0')}`,
      device_name: `Cellular modem ${displayIndex}`,
      line_label: '',
      line_color: '',
      model: `Fixture modem ${displayIndex}`,
      firmware: 'Fixture 1.0',
      state: 'registered',
      radio_desired_enabled: true,
      radio_desired_enabled_known: true,
      signal_quality: Math.max(10, 80 - displayIndex),
      capabilities: {
        modem: true,
        sim: true,
        voice: true,
        messaging: true,
        media: displayIndex % 2 === 1,
        dial: true,
        answer: true,
        reject: displayIndex % 2 === 1,
        hangup: true,
        dtmf: true,
        message: true
      }
    })
  }
  return result
}

function feature(
  backend: string,
  overrides: Partial<DeviceFeatureCapability> = {}
): DeviceFeatureCapability {
  return {
    backend,
    supported: true,
    implemented: true,
    readable: true,
    writable: true,
    ...overrides
  }
}

function fixtureHardware(line: LineSummary, index: number): DeviceHardwareConfiguration {
  const volteAvailable = index === 0
  return {
    line_id: line.id,
    revision: 'fixture-revision-1',
    observed_at: '2026-07-23T12:00:00Z',
    identity: {
      manufacturer: 'Fixture',
      model: `Modem ${index + 1}`,
      firmware: 'fixture-fw-1',
      equipment_identifier: line.device_imei
    },
    details: {
      hardware_revision: `fixture-hw-${index + 1}`,
      primary_port: `cdc-wdm${index}`,
      access_technologies: line.access_technologies ?? (index === 0 ? 1 << 14 : 1 << 5),
      serving_radio: line.serving_radio,
      snr: index === 0 ? 8.5 : null,
      ports: [
        { name: `cdc-wdm${index}`, type: 'qmi', type_code: 6 },
        { name: `ttyUSB${index * 2 + 2}`, type: 'at', type_code: 3 },
        { name: `wwan${index}`, type: 'net', type_code: 2 }
      ]
    },
    radio: {
      enabled: true,
      enabled_known: true,
      power_state: 'on',
      power_state_code: 3
    },
    flight_mode: false,
    flight_mode_known: true,
    network_enabled: index === 0,
    automatic_apn: '',
    data_connections:
      index === 0
        ? [
            {
              id: 'bearer-fixture-main',
              connected: true,
              apn: 'fixture',
              ip_family: 'ipv4',
              interface: 'wwan0',
              ipv4: {
                method: 'static',
                address: '10.0.0.2',
                prefix: 30,
                gateway: '10.0.0.1',
                dns: ['1.1.1.1'],
                mtu: 1500
              },
              ipv6: {
                method: '',
                address: '',
                prefix: 0,
                gateway: '',
                dns: [],
                mtu: 0
              }
            }
          ]
        : [],
    voice_verification: {
      usb_configuration: 'enabled',
      media_routing: line.capabilities?.media ? 'enabled' : 'rejected'
    },
    volte: {
      policy_known: volteAvailable,
      modem_capability_known: volteAvailable,
      modem_capability_enabled: volteAvailable,
      restart_required: false,
      provisioning: {
        backend: 'modemmanager',
        carrier_configuration: volteAvailable ? 'Fixture-VoLTE' : 'Fixture-Generic',
        carrier_configuration_reported: true,
        carrier_configuration_revision: '1',
        carrier_configuration_revision_reported: true,
        ims_profile_reported: true,
        ims_profile_present: volteAvailable
      },
      ...(volteAvailable
        ? {
            policy: 'enabled' as const,
            configuration_mode: 'forced_enabled' as const,
            profile_id: 'fixture-volte-v1'
          }
        : {})
    },
    capabilities: {
      voice: feature('modemmanager', {
        writable: false
      }),
      radio: feature('modemmanager'),
      data_connection: feature('modemmanager'),
      flight_mode: feature('modemmanager', {
        reason: 'represented by radio.enabled; disabling the modem enters low-power state'
      }),
      vowifi: feature('vendor_extension', {
        supported: false,
        implemented: false,
        readable: false,
        writable: false,
        reason: 'ModemManager has no generic VoWiFi policy interface'
      }),
      volte: feature('vendor_extension', {
        supported: volteAvailable,
        implemented: volteAvailable,
        readable: volteAvailable,
        writable: volteAvailable,
        reason: volteAvailable
          ? undefined
          : 'no exact manufacturer, model, and firmware profile was resolved'
      }),
      esim: feature('vendor_extension', {
        supported: false,
        implemented: false,
        readable: false,
        writable: false,
        reason: 'eSIM profile provisioning is unavailable'
      }),
      at_terminal: feature('vendor_extension', {
        supported: false,
        implemented: false,
        readable: false,
        writable: false,
        reason: 'arbitrary AT access is intentionally not exposed'
      }),
      ussd: feature('modemmanager', {
        implemented: true,
        readable: true,
        writable: true
      }),
      connection_profile: feature('modemmanager', {
        implemented: true,
        readable: true,
        writable: true
      }),
      usb_reset: feature('linux_usbfs', {
        implemented: true,
        readable: true,
        writable: true
      })
    }
  }
}

export function createFixtureGateway(options: FixtureGatewayOptions = {}): ModemDeckGateway {
  let callTest: CallTestStatus | undefined
  const fixturePreparations = new Map<string, { lineKey: string; number: string; recordingEnabled?: boolean; call?: CallSession }>()
  const diagnosticLogs = clone(diagnosticLogFixtures)
  const diagnosticLogSubscribers = new Map<
    number,
    { query: DiagnosticLogQuery; handlers: DiagnosticLogStreamHandlers }
  >()
  let diagnosticLogSubscriberSequence = 0
  const requestedLineCount = Math.max(0, Math.trunc(options.lineCount ?? 2))
  const lines = options.noDevices ? [] : fixtureLines(requestedLineCount)
  const externalAccessDiagnostic =
    options.externalAccessDiagnostic ||
    (typeof window !== 'undefined'
      ? new URLSearchParams(window.location.search).get('externalAccessFixture')
      : '')
  const previewOriginSNI = externalAccessDiagnostic === 'origin-sni'
  const previewSoftwareUpdate = options.initialSoftwareUpdate
  let fixtureApplicationVersion = previewSoftwareUpdate
    ? 'v1.9.2'
    : FIXTURE_APPLICATION_VERSION
  const hardwareUpdateFixture = previewSoftwareUpdate === 'hardware'
  const softwareUpdateComponents: UpdateComponent[] = [
    { name: 'api', current_version: 'v1.9.2', target_version: 'v1.9.3', changed: true },
    { name: 'web', current_version: 'v1.9.2', target_version: 'v1.9.3', changed: true },
    {
      name: 'hardware',
      current_version: 'v1.9.2',
      target_version: hardwareUpdateFixture ? 'v1.9.3' : 'v1.9.2',
      changed: hardwareUpdateFixture
    },
    {
      name: 'updater',
      current_version: 'v1.9.2',
      target_version: 'v1.9.3',
      changed: true
    },
    {
      name: 'cloudflared',
      current_version: hardwareUpdateFixture ? '2026.6.0' : '2026.10.3',
      target_version: '2026.10.3',
      changed: hardwareUpdateFixture
    }
  ]
  let fixtureUpdateOperation: UpdateOperation | undefined
  const runtimeEventSubscribers = new Map<RuntimeEventStreamHandlers, string>()

  let dataRevision = 1

  function fixtureRuntimeState(): RuntimeState {
    return {
      epoch: 'fixture',
      revision: dataRevision,
      data_revision: dataRevision,
      observed_at: new Date().toISOString()
    }
  }

  function publishDataChange(): void {
    dataRevision += 1
    for (const subscriber of runtimeEventSubscribers.keys()) subscriber.onState(fixtureRuntimeState())
  }

  /** Whoever has seen one missed call of a number, or calls it, has seen all of them. */
  function markCallerSeen(number: string): void {
    for (const call of calls) {
      if (call.missed && phoneIdentitiesMatch(call.remote_number, number)) call.read = true
    }
  }

  function publishFixtureUpdateOperation(): void {
    if (!fixtureUpdateOperation) return
    for (const [subscriber, operationID] of runtimeEventSubscribers) {
      if (operationID !== fixtureUpdateOperation.id) continue
      subscriber.onUpdateOperation(clone(fixtureUpdateOperation))
    }
  }

  function setFixtureComponentState(
    name: UpdateComponent['name'],
    state: UpdateOperationComponentState
  ): void {
    const component = fixtureUpdateOperation?.components?.find(item => item.name === name)
    if (!component) return
    component.state = state
    publishFixtureUpdateOperation()
  }
  const users: UserAccount[] = [
    {
      id: 'user_admin',
      username: 'fixture',
      role: 'admin',
      enabled: true,
      ios_pairing_enabled: true,
      ios_pairing_has_credential: false,
      ios_pairing_paired: false,
      ios_pairing_device_count: 0,
      ios_pairing_pending: false,
      revision: 1,
      profile_name: ALEX_NAME,
      line_ids: lines.map(line => line.id),
      created_at: '2026-07-23 12:00:00',
      updated_at: '2026-07-23 12:00:00'
    },
    {
      id: 'user_fixture_member',
      username: 'casey',
      role: 'member',
      enabled: true,
      ios_pairing_enabled: false,
      ios_pairing_has_credential: false,
      ios_pairing_paired: false,
      ios_pairing_device_count: 0,
      ios_pairing_pending: false,
      revision: 2,
      profile_name: MEMBER_PROFILE_NAME,
      line_ids: lines[1] ? [lines[1].id] : [],
      created_at: '2026-07-24 12:00:00',
      updated_at: '2026-07-24 12:00:00'
    }
  ]
  if (
    (options.initialIncomingCall === 'occupied' || options.initialConcurrentCalls) &&
    lines[1]
  ) {
    lines[1].capabilities = {
      ...lines[1].capabilities,
      voice: true,
      media: true,
      dial: true
    }
  }
  const fixtureDeviceList = options.noDevices
    ? []
    : lines.map((line, index): Device => ({
        imei: line.device_imei,
        endpoint_id: line.id,
        name: line.device_name,
        model: `Fixture modem ${index + 1}`,
        firmware: 'Fixture 1.0',
        port: `cdc-wdm${index}`,
        public_ip: '',
        private_ip: index === 0 ? '10.0.0.2' : '',
        public_ipv6: '',
        private_ipv6: '',
        state: line.state,
        current_iccid: line.iccid,
        sim_inserted: true,
        signal_quality: line.signal_quality || null,
        signal_dbm: -70 - index,
        signal_rsrq: -10 - index,
        signal_rsrp: -95 - index,
        last_seen: '2026-07-23T12:00:00Z',
        present: true,
        capabilities: clone(line.capabilities || {}),
        sim: {
          iccid: line.iccid,
          imsi: line.imsi,
          phone_number: line.phone_number,
          operator: line.operator,
          home_operator_code: line.home_operator_code,
          home_operator_name: line.home_operator_name,
          home_country_iso: line.home_country_iso,
          serving_operator_code: line.serving_operator_code,
          serving_operator_name: line.serving_operator_name,
          serving_country_iso: line.serving_country_iso,
          registration_state_known: line.registration_state_known,
          registration_state_code: line.registration_state_code,
          registration_state: line.registration_state,
          roaming: line.roaming,
          current_imei: line.device_imei,
          reg_status: line.registration_state_code,
          reg_status_text: line.registration_state,
          lac: '',
          cell_id: '',
          apn: index === 0 ? 'fixture' : '',
          ims_status: index === 0 ? 1 : 0,
          last_seen: '2026-07-23T12:00:00Z'
        }
      }))
  const hardwareByLine = new Map(
    lines.map((line, index) => [line.id, fixtureHardware(line, index)])
  )
  const hardwareRevisionByLine = new Map(lines.map(line => [line.id, 1]))
  const policyByLine = new Map(
    lines.map(line => [
      line.id,
      {
        policy: 'follow_global' as IncomingCallPolicy,
        revision: 1,
        updated_at: '2026-07-23 12:00:00'
      }
    ])
  )
  const messagePolicyByLine = new Map(
    lines.map(line => [
      line.id,
      {
        delivery_reports_enabled: false,
        delivery_reports_support: 'unknown' as const,
        revision: 1
      }
    ])
  )
  const networkSelectionByLine = new Map<string, NetworkSelectionPolicy>(
    lines.map((line, index) => [
      fixtureLineKey(line),
      {
        line_id: fixtureLineKey(line),
        mode: index === 1 ? 'manual' : 'auto',
        ...(index === 1 ? { operator_code: '00101' } : {}),
        revision: 1,
        applied: true,
        applied_at: '2026-07-23T12:00:00Z'
      }
    ])
  )
  let sequence = 200
  let globalCallSettings: GlobalCallSettings = {
    receive_calls: true,
    revision: 1
  }
  let lineSettings: LineSettings = {
    default_line_id: lines[0] ? fixtureLineKey(lines[0]) : '',
    revision: 1
  }
  let systemSettings: SystemSettings = {
    language: 'auto',
    revision: 1
  }
  const cloudflareStatus = {
    enabled: true,
    connector_connected: true,
    connected: !previewOriginSNI,
    public_url: 'https://mobile.modemdeck.example',
    api_urls: ['https://mobile.modemdeck.example'],
    verified_api_urls: previewOriginSNI
      ? []
      : ['https://mobile.modemdeck.example'],
    web_urls: ['https://web.modemdeck.example'],
    origin_routes: [
      {
        kind: 'api' as const,
        public_url: 'https://mobile.modemdeck.example',
        service_url: previewOriginSNI
          ? 'https://modemdeck:7575'
          : 'http://modemdeck:7575',
        https: previewOriginSNI,
        http2: previewOriginSNI,
        tls_name_configured: false,
        tls_verification: true
      },
      {
        kind: 'web' as const,
        public_url: 'https://web.modemdeck.example',
        service_url: previewOriginSNI
          ? 'https://modemdeck:7576'
          : 'http://modemdeck:7576',
        https: previewOriginSNI,
        http2: previewOriginSNI,
        tls_name_configured: false,
        tls_verification: true
      }
    ]
  }
  let cloudflareOriginTLS = previewOriginSNI
    ? {
        enabled: true,
        covers_routes: true,
        subject: '*.modemdeck.example',
        issuer: 'Cloudflare Origin CA',
        dns_names: ['*.modemdeck.example'],
        not_before: '2026-08-01T00:00:00Z',
        not_after: '2041-08-01T00:00:00Z',
        fingerprint_sha256:
          '4F:52:49:47:49:4E:2D:53:4E:49:2D:46:49:58:54:55:52:45',
        expired: false
      }
    : {
        enabled: false,
        covers_routes: false,
        subject: '',
        issuer: '',
        dns_names: [] as string[],
        not_before: '',
        not_after: '',
        fingerprint_sha256: '',
        expired: false
      }
  const iosPairingDeviceLimit = IOS_PAIRING_DEVICE_LIMIT
  let iosPairingDevices: IOSPairingDevice[] = [
    {
      id: 'ios-fixture-phone',
      credential_created_at: '2026-07-20T06:15:00Z',
      paired_at: '2026-07-20T06:16:00Z',
      last_seen_at: '2026-08-03T05:10:00Z',
      device: {
        device_name: 'Test iPhone',
        device_model: 'iPhone',
        os_name: 'iOS',
        os_version: '26.0',
        app_version: '0.1.0'
      }
    },
    {
      id: 'ios-fixture-tablet',
      credential_created_at: '2026-08-01T01:20:00Z',
      paired_at: '2026-08-01T01:21:00Z',
      last_seen_at: '2026-08-03T05:08:00Z',
      device: {
        device_name: 'Test iPad',
        device_model: 'iPad',
        os_name: 'iPadOS',
        os_version: '26.0',
        app_version: '0.1.0'
      }
    }
  ]
  let iosPairingPending: IOSPairingPendingCredential | undefined

  function currentIOSPairingStatus(): IOSPairingStatus {
    const primary = iosPairingDevices[0]
    const credentialCreatedAt =
      iosPairingPending?.credential_created_at || primary?.credential_created_at
    return {
      allowed: true,
      availability: 'ready',
      has_credential: Boolean(primary || iosPairingPending),
      paired: Boolean(primary),
      devices: clone(iosPairingDevices),
      ...(iosPairingPending ? { pending: clone(iosPairingPending) } : {}),
      device_limit: iosPairingDeviceLimit,
      server_urls: [...cloudflareStatus.verified_api_urls],
      ...(credentialCreatedAt
        ? { credential_created_at: credentialCreatedAt }
        : {}),
      ...(primary
        ? {
            paired_at: primary.paired_at,
            ...(primary.device ? { device: clone(primary.device) } : {}),
            ...(primary.last_seen_at
              ? { last_seen_at: primary.last_seen_at }
              : {})
          }
        : {})
    }
  }

  function syncFixtureAdminIOSPairing(): void {
    const user = users.find(candidate => candidate.id === 'user_admin')
    if (!user) return
    const status = currentIOSPairingStatus()
    user.ios_pairing_has_credential = status.has_credential
    user.ios_pairing_credential_created_at = status.credential_created_at
    user.ios_pairing_paired = status.paired
    user.ios_pairing_paired_at = status.paired_at
    user.ios_pairing_device_count = status.devices.length
    user.ios_pairing_pending = Boolean(status.pending)
  }

  syncFixtureAdminIOSPairing()
  const connectionProfiles = new Map<string, ConnectionProfile[]>(
    lines.map(line => [
      fixtureLineKey(line),
      [
        {
          profile_id: 1,
          profile_name: 'ims',
          apn: 'ims',
          ip_family: 'ipv4v6',
          ip_type: 3,
          apn_type: 2,
          allowed_auth: 0,
          access_type_preference: 0,
          roaming_allowance: 0,
          profile_source: 0
        },
        {
          profile_id: 2,
          profile_name: 'data',
          apn: '',
          ip_family: 'ipv4v6',
          ip_type: 3,
          apn_type: 1,
          allowed_auth: 0,
          access_type_preference: 0,
          roaming_allowance: 0,
          profile_source: 0
        }
      ]
    ])
  )
  const initialCallTimestamp = new Date().toISOString()
  let activeCall: CallSession | undefined =
    options.initialConcurrentCalls && lines[0]
      ? {
          id: 'call-fixture-concurrent-main',
          line_id: fixtureLineKey(lines[0]),
          direction: 'outgoing',
          remote_number: ALEX_PHONE,
          display_name: ALEX_NAME,
          phase: 'active',
          control_state: 'occupied',
          media_available: false,
          created_at: initialCallTimestamp,
          active_at: initialCallTimestamp,
          bearer: 'volte'
        }
      : options.initialIncomingCall && lines[0]
      ? {
          id: 'call-fixture-incoming',
          line_id: fixtureLineKey(lines[0]),
          direction: 'incoming',
          remote_number: ALEX_PHONE,
          display_name: ALEX_NAME,
          phase: options.initialIncomingCall === 'occupied' ? 'active' : 'ringing',
          control_state:
            options.initialIncomingCall === 'occupied' ? 'occupied' : 'available',
          media_available: false,
          created_at: initialCallTimestamp,
          ...(options.initialIncomingCall === 'occupied'
            ? {
                active_at: initialCallTimestamp,
                bearer: 'volte'
              }
            : {})
        }
      : undefined
  const additionalActiveCalls: CallSession[] =
    options.initialConcurrentCalls && lines[1]
      ? [
          {
            id: 'call-fixture-concurrent-secondary',
            line_id: fixtureLineKey(lines[1]),
            direction: 'incoming',
            remote_number: CASEY_PHONE,
            display_name: CASEY_NAME,
            phase: 'active',
            control_state: 'occupied',
            media_available: false,
            created_at: initialCallTimestamp,
            active_at: initialCallTimestamp,
            bearer: 'volte'
          }
        ]
      : []
  const outgoingReservations: OutgoingCallReservation[] =
    options.initialOutgoingReservation && lines[0]
      ? [
          {
            request_id: 'request-fixture-outgoing',
            line_id: fixtureLineKey(lines[0]),
            control_state: options.initialOutgoingReservation,
            created_at: new Date().toISOString()
          }
        ]
      : []
  let activeCallRecording: CallRecordingState | undefined = activeCall
    ? {
        call_id: activeCall.id,
        enabled: false,
        status: 'off'
      }
    : undefined
  let activeCallRecordingSegments: CallRecordingSegment[] = []
  let activeCallRecordingSequence = 0

  function startFixtureRecordingSegment(): void {
    if (!activeCall || activeCallRecordingSegments.some(segment => segment.status === 'recording')) {
      return
    }
    activeCallRecordingSequence += 1
    const startedAt = new Date().toISOString()
    activeCallRecordingSegments.push({
      id: `recording-${activeCall.id}-${activeCallRecordingSequence}`,
      call_id: activeCall.id,
      segment_index: activeCallRecordingSequence,
      status: 'recording',
      recorded_at: startedAt,
      started_at: startedAt,
      duration_seconds: 0,
      size_bytes: 0,
      playable: false
    })
    if (activeCallRecording) {
      activeCallRecording.status = 'recording'
      activeCallRecording.active_segment_id =
        `recording-${activeCall.id}-${activeCallRecordingSequence}`
      delete activeCallRecording.last_error_code
    }
  }

  function finishFixtureRecordingSegment(): void {
    const segment = activeCallRecordingSegments.find(item => item.status === 'recording')
    if (!segment) return
    const endedAt = new Date().toISOString()
    segment.status = 'ready'
    segment.ended_at = endedAt
    segment.duration_seconds = Math.max(
      1,
      Math.floor((Date.parse(endedAt) - Date.parse(segment.started_at || endedAt)) / 1000)
    )
    segment.size_bytes = 16_044
    segment.playable = true
    segment.content_type = 'audio/wav'
    segment.download_url = recordingFixtureURL()
    if (activeCallRecording?.active_segment_id === segment.id) {
      activeCallRecording.status = activeCallRecording.enabled ? 'ready' : 'off'
      delete activeCallRecording.active_segment_id
      delete activeCallRecording.last_error_code
    }
  }
  let callPolls = 0
  let recordingSettings: RecordingSettings = {
    default_enabled: false,
    revision: 1
  }
  let tlsSettings: TLSSettings = {
    mode: 'automatic',
    subject: 'CN=modemdeck.local',
    issuer: 'ModemDeck Local CA',
    dns_names: ['modemdeck.local', 'gateway.modemdeck.local'],
    ip_addresses: ['192.168.1.10'],
    not_before: '2026-07-01T00:00:00Z',
    not_after: '2026-09-29T23:59:59Z',
    fingerprint_sha256:
      '75:8A:8F:23:1C:9B:43:D7:5F:6E:41:65:14:29:CC:20:B1:E6:C9:8A:C7:31:58:5D:D0:19:BE:02:C3:7A:E4:91',
    expired: false,
    renews_automatically: true
  }
  const telegramUnits: TelegramUnit[] = [
    {
      id: 'telegram-main',
      display_name: '主线路通知',
      enabled: true,
      chat_id: '-1001234567890',
      admin_id: '100000001',
      assigned_user_id: 'user_fixture_member',
      assigned_username: 'casey',
      all_assigned_lines: true,
      effective_enabled: true,
      line_scopes: [],
      incoming_sms: true,
      missed_calls: true,
      token_configured: true,
      bot_username: 'modemdeck_main_bot',
      revision: 3
    },
    {
      id: 'telegram-travel',
      display_name: '旅行线路通知',
      enabled: false,
      chat_id: '-1001234567891',
      admin_id: '100000002',
      assigned_user_id: 'user_admin',
      assigned_username: 'fixture',
      all_assigned_lines: false,
      effective_enabled: false,
      line_scopes: ['line-fixture-travel'],
      incoming_sms: true,
      missed_calls: false,
      token_configured: true,
      bot_username: 'modemdeck_travel_bot',
      revision: 2
    }
  ]
  function resolvedFixtureTelegramUnit(unit: TelegramUnit): TelegramUnit {
    const assignedUser = users.find(user => user.id === unit.assigned_user_id)
    const assignedLineIDs = new Set(assignedUser?.line_ids || [])
    return {
      ...unit,
      assigned_username: assignedUser?.username || '',
      effective_enabled: unit.enabled && assignedUser?.enabled === true,
      line_scopes: unit.all_assigned_lines
        ? [...assignedLineIDs]
        : unit.line_scopes.filter(lineID => assignedLineIDs.has(lineID))
    }
  }
  const proxyPasswords = new Set<string>()
  const proxies: ProxyInstance[] = lines.slice(0, 2).map((line, index) => {
    const secured = index === 1
    const id = `proxy-fixture-${index + 1}`
    if (secured) proxyPasswords.add(id)
    return {
      id,
      name: `${line.line_label || `线路 ${index + 1}`} ${secured ? 'HTTP' : 'SOCKS5'} ${secured ? 3128 : 1080}`,
      line_id: fixtureLineKey(line),
      enabled: true,
      mode: secured ? 'http' : 'socks5',
      listen_address: secured ? '0.0.0.0' : '127.0.0.1',
      listen_port: secured ? 3128 : 1080,
      auth_enabled: secured,
      username: secured ? 'deck' : '',
      has_password: secured,
      revision: 1,
      applied_revision: 1,
      apply_state: 'applied',
      created_at: '2026-07-23T12:00:00Z',
      updated_at: '2026-07-23T12:00:00Z'
    }
  })

  function fixtureLineConnected(lineID: string): boolean {
    return lines.findIndex(line => fixtureLineKey(line) === lineID) === 0
  }

  function fixtureNetworkStatus(): NetworkStatus {
    const networkLines = lines.map((line, index) => ({
      line_id: fixtureLineKey(line),
      connected: index === 0,
      interface: index === 0 ? 'wwan0' : '',
      addresses: index === 0 ? ['192.0.2.10', '2001:db8::10'] : [],
      dns: index === 0 ? ['1.1.1.1', '8.8.8.8'] : [],
      rx_bytes: index === 0 ? 4_820_001_423 : 736_010_442,
      tx_bytes: index === 0 ? 682_040_112 : 95_100_882,
      error: ''
    }))
    const runtimeProxies = proxies.map((proxy, index) => {
      const lineExists = lines.some(line => fixtureLineKey(line) === proxy.line_id)
      const connected = fixtureLineConnected(proxy.line_id)
      const state = !proxy.enabled
        ? 'disabled'
        : !lineExists
          ? 'error'
          : connected
            ? 'running'
            : 'waiting_for_bearer'
      return {
        id: proxy.id,
        line_id: proxy.line_id,
        state,
        running: state === 'running',
        mode: proxy.mode,
        listen_address: proxy.listen_address,
        listen_port: proxy.listen_port,
        interface: state === 'running' ? 'wwan0' : '',
        runtime_epoch: state === 'running' ? `fixture-runtime-${proxy.revision}` : '',
        started_at: state === 'running' ? '2026-07-23T12:00:00Z' : undefined,
        bytes_up: state === 'running' ? 14_200_000 + index * 2_000_000 : 0,
        bytes_down: state === 'running' ? 184_000_000 + index * 8_000_000 : 0,
        connections: state === 'running' ? 82 + index * 11 : 0,
        active_connections: state === 'running' ? 3 + index : 0,
        last_error: state === 'error' ? 'configured line is unavailable' : ''
      } satisfies NetworkStatus['proxies'][number]
    })
    return {
      available: true,
      state: 'available',
      boot_epoch: 'fixture-network-boot',
      observed_at: '2026-07-23T12:00:00Z',
      lines: networkLines,
      proxies: runtimeProxies,
      today_total: {
        rx_bytes: 2_182_000_000,
        tx_bytes: 269_000_000
      },
      today_usage: [
        ...lines.map((line, index) => ({
          scope_kind: 'line' as const,
          scope_id: fixtureLineKey(line),
          rx_bytes: index === 0 ? 1_842_000_000 : 340_000_000,
          tx_bytes: index === 0 ? 224_000_000 : 45_000_000
        })),
        ...proxies.map((proxy, index) => ({
          scope_kind: 'proxy' as const,
          scope_id: proxy.id,
          rx_bytes: 184_000_000 + index * 8_000_000,
          tx_bytes: 14_200_000 + index * 2_000_000
        }))
      ],
      month_total: {
        rx_bytes: 30_880_000_000,
        tx_bytes: 4_370_000_000
      },
      month_usage: [
        ...lines.map((line, index) => ({
          scope_kind: 'line' as const,
          scope_id: fixtureLineKey(line),
          rx_bytes: index === 0 ? 22_640_000_000 : 8_240_000_000,
          tx_bytes: index === 0 ? 3_240_000_000 : 1_130_000_000
        })),
        ...proxies.map((proxy, index) => ({
          scope_kind: 'proxy' as const,
          scope_id: proxy.id,
          rx_bytes: 2_840_000_000 + index * 80_000_000,
          tx_bytes: 620_000_000 + index * 20_000_000
        }))
      ],
      stale: false,
      apply_pending: false,
      apply_status: 'applied',
      apply_attempts: 0,
      apply_exhausted: false
    }
  }

  function fixtureProxyError(message: string, field = ''): ApiError {
    return new ApiError(message, 400, 'invalid_argument', field)
  }

  function validateFixtureProxy(
    input: CreateProxyInput | UpdateProxyInput,
    existing?: ProxyInstance
  ): void {
    if (!lines.some(line => fixtureLineKey(line) === input.line_id)) {
      throw fixtureProxyError('线路不存在', 'line_id')
    }
    if (input.mode !== 'http' && input.mode !== 'socks5') {
      throw fixtureProxyError('代理协议无效', 'mode')
    }
    if (!isIPAddress(input.listen_address)) {
      throw fixtureProxyError('监听地址必须是 IPv4 或 IPv6 地址', 'listen_address')
    }
    if (
      !Number.isSafeInteger(input.listen_port) ||
      input.listen_port < 1024 ||
      input.listen_port > 65535
    ) {
      throw fixtureProxyError('监听端口无效', 'listen_port')
    }
    if (!isLoopbackAddress(input.listen_address) && !input.auth_enabled) {
      throw fixtureProxyError('非本机监听必须启用认证', 'auth_enabled')
    }
    const credentialError = proxyCredentialError(
      input.mode,
      input.username,
      input.password || '',
      existing?.has_password
    )
    if (credentialError) {
      const field = /username/i.test(credentialError) ? 'username' : 'password'
      throw fixtureProxyError(credentialError, field)
    }
    if (
      input.auth_enabled &&
      (!input.username.trim() || (!input.password && !existing?.has_password))
    ) {
      throw fixtureProxyError('认证需要用户名和密码', 'password')
    }
  }

  function configurationForLine(lineID: string): DeviceConfiguration {
    const line = lines.find(candidate => candidate.id === lineID)
    const hardware = hardwareByLine.get(lineID)
    const policy = policyByLine.get(lineID)
    const messagePolicy = messagePolicyByLine.get(lineID)
    if (!line || !hardware || !policy || !messagePolicy) {
      throw new ApiError('线路不存在', 404, 'not_found')
    }
    const rejectAvailable = line.capabilities?.reject === true
    // Account-wide do-not-disturb covers every line; otherwise only a line set
    // to do_not_disturb is quiet (follow_global and receive both ring).
    const effectivePolicy: IncomingCallPolicy =
      !globalCallSettings.receive_calls || policy.policy === 'do_not_disturb'
        ? 'do_not_disturb'
        : 'receive'
    return {
      hardware: clone(hardware),
      incoming_calls: {
        policy: policy.policy,
        revision: policy.revision,
        effective_policy: effectivePolicy,
        global_receive_calls: globalCallSettings.receive_calls,
        global_revision: globalCallSettings.revision,
        updated_at: policy.updated_at,
        enforcement: {
          mode: 'one_shot_reject',
          max_submissions_per_call: 1,
          new_incoming_ringing_only: true,
          available: rejectAvailable,
          config_only: !rejectAvailable,
          ...(!rejectAvailable
            ? { reason: 'the attached line does not currently advertise reject-call capability' }
            : {})
        }
      },
      messaging: clone(messagePolicy)
    }
  }

  function advanceHardwareRevision(lineID: string, hardware: DeviceHardwareConfiguration): void {
    const revision = (hardwareRevisionByLine.get(lineID) || 1) + 1
    hardwareRevisionByLine.set(lineID, revision)
    hardware.revision = `fixture-revision-${revision}`
    hardware.observed_at = '2026-07-23T12:01:00Z'
  }

  function filteredDiagnosticLogs(query: DiagnosticLogQuery = {}): DiagnosticLogPage {
    const level = query.level || ''
    const component = query.component?.trim().toLocaleLowerCase() || ''
    const search = query.search?.trim().toLocaleLowerCase() || ''
    const after = query.after || 0
    const limit = Math.max(1, Math.min(2000, Math.trunc(query.limit || 500)))
    const matching = diagnosticLogs.filter(entry => {
      if (entry.id <= after) return false
      if (level && entry.level !== level) return false
      if (component && entry.component.toLocaleLowerCase() !== component) return false
      if (!search) return true
      return [
        entry.message,
        entry.source || '',
        entry.component,
        entry.caller || '',
        JSON.stringify(entry.fields || {})
      ].some(value => value.toLocaleLowerCase().includes(search))
    })
    return {
      entries: clone(matching.slice(-limit)),
      oldest_id: diagnosticLogs[0]?.id || 0,
      newest_id: diagnosticLogs.at(-1)?.id || 0,
      truncated: matching.length > limit || (after > 0 && after + 1 < (diagnosticLogs[0]?.id || 0))
    }
  }

  function diagnosticLogMatches(
    entry: DiagnosticLogEntry,
    query: DiagnosticLogQuery = {}
  ): boolean {
    if (entry.id <= (query.after || 0)) return false
    if (query.level && entry.level !== query.level) return false
    const component = query.component?.trim().toLocaleLowerCase() || ''
    if (component && entry.component.toLocaleLowerCase() !== component) return false
    const search = query.search?.trim().toLocaleLowerCase() || ''
    if (!search) return true
    return [
      entry.message,
      entry.source || '',
      entry.component,
      entry.caller || '',
      JSON.stringify(entry.fields || {})
    ].some(value => value.toLocaleLowerCase().includes(search))
  }

  function appendDiagnosticLog(
    level: DiagnosticLogEntry['level'],
    component: string,
    message: string,
    fields?: Record<string, unknown>,
    source = 'application'
  ): void {
    const entry: DiagnosticLogEntry = {
      id: (diagnosticLogs.at(-1)?.id || 0) + 1,
      timestamp: new Date().toISOString(),
      level,
      source,
      component,
      message,
      ...(fields && Object.keys(fields).length ? { fields: clone(fields) } : {})
    }
    diagnosticLogs.push(entry)
    if (diagnosticLogs.length > 2000) diagnosticLogs.splice(0, diagnosticLogs.length - 2000)
    for (const subscriber of diagnosticLogSubscribers.values()) {
      if (diagnosticLogMatches(entry, subscriber.query)) {
        subscriber.handlers.onEntry(clone(entry))
      }
    }
  }

  return {
    async getAbout(): Promise<AboutInfo> {
      return {
        name: 'ModemDeck',
        version: fixtureApplicationVersion,
        repository_url: 'https://github.com/human-agent65535/ModemDeck',
        license_name: 'PolyForm Noncommercial 1.0.0',
        license_url: 'https://github.com/human-agent65535/ModemDeck/blob/modemdeck/LICENSE',
        notices_url:
          'https://github.com/human-agent65535/ModemDeck/blob/modemdeck/THIRD_PARTY_NOTICES.md'
      }
    },

    async checkForUpdates(_refresh = false): Promise<UpdateCheck> {
      if (previewSoftwareUpdate) {
        if (fixtureApplicationVersion === 'v1.9.3') {
          return {
            status: 'up_to_date',
            current_version: fixtureApplicationVersion,
            checked_at: new Date().toISOString(),
            apply_available: false,
            components: softwareUpdateComponents.map(component => ({
              ...component,
              current_version: component.target_version,
              changed: false
            })),
            hardware_confirmation_required: false,
            operation: fixtureUpdateOperation ? clone(fixtureUpdateOperation) : undefined
          }
        }
        return {
          status: 'update_available',
          current_version: fixtureApplicationVersion,
          latest_version: 'v1.9.3',
          release_name: 'ModemDeck v1.9.3',
          release_url: 'https://github.com/human-agent65535/ModemDeck/releases/tag/v1.9.3',
          release_notes: `## Highlights

- Update API, Web, Hardware, Updater, and Cloudflared from one screen.
- Show exactly which containers will change before the update starts.
- Require explicit confirmation before a Hardware update can interrupt cellular service.

## Fixed

- Keep unchanged Hardware containers online during application-only updates.
- Stop automatic recovery after a failed rollback and show the operator what to do next.

**Full Changelog**: https://github.com/human-agent65535/ModemDeck/compare/v1.9.2...v1.9.3`,
          published_at: '2026-08-02T00:00:00Z',
          checked_at: new Date().toISOString(),
          apply_available: true,
          components: clone(softwareUpdateComponents),
          hardware_confirmation_required: hardwareUpdateFixture,
          operation: fixtureUpdateOperation ? clone(fixtureUpdateOperation) : undefined
        }
      }
      return {
        status: 'unavailable',
        current_version: fixtureApplicationVersion,
        checked_at: new Date().toISOString(),
        error_code: 'github_no_release',
        apply_available: false,
        hardware_confirmation_required: false
      }
    },

    async applySoftwareUpdate(
      version: string,
      confirmHardware: boolean
    ): Promise<UpdateOperation> {
      if (!previewSoftwareUpdate || version !== 'v1.9.3') {
        throw new ApiError('Fixture updater is unavailable', 503, 'updater_unavailable')
      }
      if (hardwareUpdateFixture && !confirmHardware) {
        throw new ApiError(
          'Hardware update confirmation is required',
          409,
          'hardware_confirmation_required'
        )
      }
      fixtureUpdateOperation = {
        id: 'fixture-update-operation',
        state: 'running',
        target_version: version,
        started_at: new Date().toISOString(),
        components: softwareUpdateComponents
          .filter(component => component.changed)
          .map(component => ({ name: component.name, state: 'pending' }))
      }
      publishFixtureUpdateOperation()

      const changedNames = fixtureUpdateOperation.components?.map(component => component.name) || []
      let delay = 350
      for (const name of changedNames) {
        globalThis.setTimeout(() => setFixtureComponentState(name, 'pulling'), delay)
        delay += 450
        globalThis.setTimeout(() => setFixtureComponentState(name, 'staged'), delay)
        delay += 180
      }
      globalThis.setTimeout(() => {
        if (!fixtureUpdateOperation) return
        for (const component of fixtureUpdateOperation.components || []) {
          component.state = 'restarting'
        }
        publishFixtureUpdateOperation()
      }, delay)
      delay += 900
      globalThis.setTimeout(() => {
        if (!fixtureUpdateOperation) return
        for (const component of fixtureUpdateOperation.components || []) {
          component.state = 'ready'
        }
        fixtureUpdateOperation.state = 'succeeded'
        fixtureUpdateOperation.finished_at = new Date().toISOString()
        fixtureApplicationVersion = 'v1.9.3'
        publishFixtureUpdateOperation()
      }, delay)

      return clone(fixtureUpdateOperation)
    },

    async getSoftwareUpdateStatus(): Promise<UpdateOperation> {
      if (!fixtureUpdateOperation) {
        throw new ApiError('No fixture update operation', 404, 'operation_not_found')
      }
      return clone(fixtureUpdateOperation)
    },

    async getBootstrap(): Promise<BootstrapResponse> {
      return {
        capabilities: {
          agent_connected: true,
          dial: true,
          message: true,
          wss_audio: true,
          device_control: true,
          volte_control: true,
          vowifi_control: true,
          unavailable_reasons: {}
        },
        lines: clone(lines),
        line_catalog: clone(lines),
        line_settings: clone(lineSettings),
        system_settings: clone(systemSettings)
      }
    },

    async listUsers(): Promise<UserAccount[]> {
      return clone(users)
    },

    async createMember(input: CreateMemberInput): Promise<UserAccount> {
      if (users.some(user => user.username.toLowerCase() === input.username.toLowerCase())) {
        throw new ApiError('Username is already in use', 409, 'username_conflict')
      }
      if (passwordCharacterCount(input.password) < minimumPasswordCharacters) {
        throw new ApiError('Password is too short', 422, 'password_too_short')
      }
      sequence += 1
      const user: UserAccount = {
        id: `user_fixture_${sequence}`,
        username: input.username,
        role: 'member',
        enabled: true,
        ios_pairing_enabled: input.ios_pairing_enabled,
        ios_pairing_has_credential: false,
        ios_pairing_paired: false,
        ios_pairing_device_count: 0,
        ios_pairing_pending: false,
        revision: 1,
        line_ids: [...input.line_ids],
        created_at: '2026-07-29 12:00:00',
        updated_at: '2026-07-29 12:00:00'
      }
      users.push(user)
      return clone(user)
    },

    async updateMember(id: string, input: UpdateMemberInput): Promise<UserAccount> {
      const index = users.findIndex(user => user.id === id)
      const current = users[index]
      if (!current) throw new ApiError('User was not found', 404, 'user_not_found')
      if (current.revision !== input.revision) {
        throw new ApiError('User changed since it was loaded', 409, 'revision_conflict')
      }
      if (
        current.role === 'admin' &&
        (!input.enabled || Boolean(input.password))
      ) {
        throw new ApiError('User data is invalid', 400, 'invalid_user')
      }
      if (
        input.password &&
        passwordCharacterCount(input.password) < minimumPasswordCharacters
      ) {
        throw new ApiError('Password is too short', 422, 'password_too_short')
      }
      const updated: UserAccount = {
        ...current,
        username: input.username,
        enabled: input.enabled,
        ios_pairing_enabled:
          current.role === 'admin' ? true : input.ios_pairing_enabled,
        ...(!input.enabled ||
        !input.ios_pairing_enabled ||
        Boolean(input.password)
          ? {
              ios_pairing_has_credential: false,
              ios_pairing_credential_created_at: undefined,
              ios_pairing_paired: false,
              ios_pairing_paired_at: undefined,
              ios_pairing_device_count: 0,
              ios_pairing_pending: false
            }
          : {}),
        line_ids: [...input.line_ids],
        revision: current.revision + 1,
        updated_at: '2026-07-29 12:01:00'
      }
      users[index] = updated
      return clone(updated)
    },

    async setMemberPassword(id: string, password: string): Promise<void> {
      const user = users.find(candidate => candidate.id === id && candidate.role === 'member')
      if (!user) throw new ApiError('User was not found', 404, 'user_not_found')
      if (passwordCharacterCount(password) < minimumPasswordCharacters) {
        throw new ApiError('Password is too short', 422, 'password_too_short')
      }
      user.revision += 1
      user.ios_pairing_has_credential = false
      user.ios_pairing_credential_created_at = undefined
      user.ios_pairing_paired = false
      user.ios_pairing_paired_at = undefined
      user.ios_pairing_device_count = 0
      user.ios_pairing_pending = false
    },

    async revokeUserIOSPairing(id: string): Promise<void> {
      const user = users.find(candidate => candidate.id === id)
      if (!user) throw new ApiError('User was not found', 404, 'user_not_found')
      user.ios_pairing_has_credential = false
      user.ios_pairing_credential_created_at = undefined
      user.ios_pairing_paired = false
      user.ios_pairing_paired_at = undefined
      user.ios_pairing_device_count = 0
      user.ios_pairing_pending = false
      if (id === 'user_admin') {
        iosPairingDevices = []
        iosPairingPending = undefined
        syncFixtureAdminIOSPairing()
      }
    },

    async getExternalAccessStatus() {
      return {
        cloudflare: clone(cloudflareStatus),
        origin_tls: clone(cloudflareOriginTLS)
      }
    },

    async refreshExternalAccess() {
      return {
        cloudflare: clone(cloudflareStatus),
        origin_tls: clone(cloudflareOriginTLS)
      }
    },

    async installCloudflareOriginTLS(input) {
      if (!input.certificate_pem.trim() || !input.private_key_pem.trim()) {
        throw new ApiError('Certificate and private key are required', 400)
      }
      cloudflareOriginTLS = {
        enabled: true,
        covers_routes: true,
        subject: 'CN=*.modemdeck.example',
        issuer: 'Cloudflare Origin SSL Certificate Authority',
        dns_names: ['*.modemdeck.example'],
        not_before: '2026-07-24T00:00:00Z',
        not_after: '2031-07-24T00:00:00Z',
        fingerprint_sha256:
          '81:5A:6D:03:7F:48:5B:61:AC:B1:C9:65:8E:52:25:43:2E:31:F4:BB:95:67:74:E3:CD:97:51:26:F4:E0:4D:10',
        expired: false
      }
      return clone(cloudflareOriginTLS)
    },

    async disableCloudflareOriginTLS() {
      cloudflareOriginTLS = {
        enabled: false,
        covers_routes: false,
        subject: '',
        issuer: '',
        dns_names: [],
        not_before: '',
        not_after: '',
        fingerprint_sha256: '',
        expired: false
      }
      return clone(cloudflareOriginTLS)
    },

    async getIOSPairing(): Promise<IOSPairingResult> {
      return {
        pairing: currentIOSPairingStatus()
      }
    },

    async createIOSPairing(serverURL?: string): Promise<IOSPairingResult> {
      if (!serverURL && cloudflareStatus.verified_api_urls.length !== 1) {
        throw new ApiError(
          'Choose an API address for this iOS pairing',
          422,
          'server_url_required'
        )
      }
      const selectedServerURL = serverURL || cloudflareStatus.verified_api_urls[0]
      if (
        !selectedServerURL ||
        !cloudflareStatus.verified_api_urls.includes(selectedServerURL)
      ) {
        throw new ApiError(
          'The selected API address is unavailable',
          422,
          'invalid_server_url'
        )
      }
      if (iosPairingDevices.length >= iosPairingDeviceLimit) {
        throw new ApiError(
          'Revoke an Apple device before pairing another one',
          409,
          'ios_pairing_device_limit'
        )
      }
      iosPairingPending = {
        id: `ios-${globalThis.crypto.randomUUID()}`,
        credential_created_at: new Date().toISOString()
      }
      syncFixtureAdminIOSPairing()
      return {
        pairing: currentIOSPairingStatus(),
        payload: {
          version: 1,
          type: 'modemdeck.ios.pairing',
          server_url: selectedServerURL,
          token: 'md_ios_Zml4dHVyZS1wYWlyaW5nLXRva2VuLTAwMDAwMDAwMDAwMDA'
        }
      }
    },

    async revokeIOSPairing(credentialID: string): Promise<void> {
      const pendingMatches = iosPairingPending?.id === credentialID
      const activeMatches = iosPairingDevices.some(
        device => device.id === credentialID
      )
      if (!pendingMatches && !activeMatches) {
        throw new ApiError(
          'The paired Apple device was not found',
          404,
          'ios_pairing_credential_not_found'
        )
      }
      if (pendingMatches) iosPairingPending = undefined
      iosPairingDevices = iosPairingDevices.filter(
        device => device.id !== credentialID
      )
      syncFixtureAdminIOSPairing()
    },

    async startCallTest() {
      if (callTest?.phase === 'active' && Date.now() < Date.parse(callTest.expires_at)) {
        throw new ApiError('A call test is already running', 429, 'test_call_busy')
      }
      const now = Date.now()
      callTest = {
        id: `test-fixture-${now}`, phase: 'active', test_phase: 'connecting',
        accepted_at: new Date(now).toISOString(), expires_at: new Date(now + 60_000).toISOString()
      }
      return clone(callTest)
    },

    async getCallTestStatus(id: string) {
      if (!callTest || callTest.id !== id) throw new ApiError('Test call not found', 404, 'test_call_not_found')
      const elapsed = Date.now() - Date.parse(callTest.accepted_at)
      if (elapsed >= 60_000) callTest.phase = 'ended'
      const phases = ['guide', 'tone', 'speak', 'playback_prompt', 'playback', 'pause']
      const phase = callTest.phase === 'ended' ? 'completed' : phases[Math.floor(elapsed / 4000) % phases.length]!
      callTest.test_phase = phase
      callTest.test_audio = {
        phase, remaining_ms: 4000 - elapsed % 4000, captured_frames: 180,
        captured_dbfs: -24, captured_peak_dbfs: -12,
        received_packets: Math.floor(elapsed / 20), sent_packets: Math.floor(elapsed / 20)
      }
      return clone(callTest)
    },

    async endCallTest(id: string) {
      if (callTest?.id === id) callTest.phase = 'ended'
    },

    async releaseCallTestMedia() {},

    async sendIOSTestCall(credentialID?: string) {
      if (!credentialID && iosPairingDevices.length !== 1) {
        throw new ApiError(
          'Choose an Apple device for the test call',
          422,
          'ios_pairing_credential_required'
        )
      }
      const target = credentialID
        ? iosPairingDevices.find(device => device.id === credentialID)
        : iosPairingDevices[0]
      if (!target) {
        throw new ApiError(
          'The paired Apple device has not registered for incoming calls',
          409,
          'pushkit_not_registered'
        )
      }
      return {
        id: globalThis.crypto.randomUUID(),
        accepted_at: new Date().toISOString()
      }
    },

    async listContacts(query: ListQuery = {}) {
      const q = normalizedQuery(query)
      return fixturePage(
        contacts.filter(
          contact =>
            !q ||
            includes(contact.display_name, q) ||
            contact.phones.some(phone => includes(phone.number, q))
        ).sort((left, right) =>
          left.display_name.localeCompare(right.display_name) ||
          left.id.localeCompare(right.id)
        ),
        query
      )
    },

    async listContactIndex() {
      return contacts
        .map(contact => ({
          id: contact.id,
          display_name: contact.display_name,
          revision: contact.revision,
          preferred_line_id: contact.preferred_line_id ?? '',
          phones: contact.phones.slice().sort((a, b) =>
            Number(b.primary) - Number(a.primary) || a.id.localeCompare(b.id)
          ).map(phone => ({
            number: phone.number,
            normalized_number: phone.normalized_number ?? ''
          }))
        }))
        .sort((a, b) => a.display_name.localeCompare(b.display_name) || a.id.localeCompare(b.id))
    },

    async getContact(id: string) {
      const contact = contacts.find(contact => contact.id === id)
      if (!contact) throw new ApiError('联系人不存在', 404, 'contact_not_found')
      return clone(contact)
    },

    async createContact(input: ContactInput): Promise<Contact> {
      sequence += 1
      const contact: FixtureContact = {
        id: `contact-fixture-${sequence}`,
        display_name: input.display_name,
        avatar: input.avatar,
        favorite: input.favorite,
        notes: input.notes,
        preferred_line_id: input.preferred_line_id,
        revision: 1,
        phones: input.phones.map((phone, index) => ({
          id: `phone-fixture-${sequence}-${index + 1}`,
          label: phone.label,
          number: phone.number,
          region: phone.region,
          primary: phone.primary
        }))
      }
      contacts.push(contact)
      return clone(contact)
    },

    async updateContact(id: string, input: ContactInput): Promise<Contact> {
      const index = contacts.findIndex(contact => contact.id === id)
      const current = contacts[index]
      if (index < 0 || !current) throw new ApiError('联系人不存在', 404)
      const updated: FixtureContact = {
        ...current,
        display_name: input.display_name,
        avatar: input.avatar,
        favorite: input.favorite,
        notes: input.notes,
        preferred_line_id: input.preferred_line_id,
        revision: current.revision + 1,
        phones: input.phones.map((phone, phoneIndex) => ({
          id: phone.id || `phone-fixture-${sequence}-${phoneIndex + 1}`,
          label: phone.label,
          number: phone.number,
          region: phone.region,
          primary: phone.primary
        }))
      }
      contacts[index] = updated
      return clone(updated)
    },

    async deleteContact(id: string): Promise<void> {
      const index = contacts.findIndex(contact => contact.id === id)
      if (index < 0) throw new ApiError('联系人不存在', 404)
      contacts.splice(index, 1)
    },

    async deleteContacts(items): Promise<void> {
      for (const item of items) {
        const index = contacts.findIndex(contact => contact.id === item.id)
        if (index < 0) throw new ApiError('联系人不存在', 404)
        contacts.splice(index, 1)
      }
    },

    async listThreads(query: ListQuery = {}) {
      const q = normalizedQuery(query)
      return fixturePage(
        threads
          .map(thread => {
            const last = messagesByThread[thread.key]?.at(-1)
            return { ...thread, last_type: last?.type, last_delivery_status: last?.delivery_status }
          })
          .filter(
            thread =>
              !q ||
              includes(thread.contact_name, q) ||
              includes(thread.peer, q) ||
              includes(thread.last_content, q)
          )
          .sort(
            (a, b) =>
              Date.parse(b.last_timestamp) - Date.parse(a.last_timestamp) ||
              b.key.localeCompare(a.key)
          ),
        query
      )
    },

    async listMessages(query: MessageQuery) {
      const thread = fixtureThreadForQuery(query)
      return fixtureMessagePage((thread && messagesByThread[thread.key]) || [], query)
    },

    async searchMessages(query: MessageSearchQuery) {
      const q = normalizedQuery(query)
      return fixturePage(
        threads
          .filter(thread => !query.line_id || thread.line_id === query.line_id)
          .flatMap(thread =>
            (messagesByThread[thread.key] || []).flatMap(message => {
              const text = message.content.replace(/\s/g, ' ')
              const at = text.toLocaleLowerCase().indexOf(q)
              return at < 0 ? [] : [{
                ...message,
                thread_key: thread.key,
                contact_name: thread.contact_name,
                match: {
                  before: `${at > 10 ? '…' : ''}${text.slice(Math.max(0, at - 10), at)}`,
                  text: text.slice(at, at + q.length),
                  after: text.slice(at + q.length)
                }
              }]
            })
          )
          .sort((a, b) => Date.parse(b.timestamp) - Date.parse(a.timestamp)),
        query
      )
    },

    subscribeMessageEvents(_handlers: MessageEventStreamHandlers): () => void {
      return () => undefined
    },

    subscribeRuntimeEvents(
      handlers: RuntimeEventStreamHandlers,
      updateOperationID = ''
    ): () => void {
      const normalizedUpdateOperationID = updateOperationID.trim()
      runtimeEventSubscribers.set(handlers, normalizedUpdateOperationID)
      queueMicrotask(() => {
        if (!runtimeEventSubscribers.has(handlers)) return
        handlers.onOpen()
        handlers.onState(fixtureRuntimeState())
        if (
          fixtureUpdateOperation &&
          normalizedUpdateOperationID === fixtureUpdateOperation.id
        ) {
          handlers.onUpdateOperation(clone(fixtureUpdateOperation))
        }
      })
      return () => {
        runtimeEventSubscribers.delete(handlers)
      }
    },

    async numberDestination(lineKey, number) {
      const home = lines.find(line => line.id === lineKey)?.home_country_iso ?? ''
      const parsed = parsePhoneNumberFromString(contactNumberIdentity(number, home))
      return { country_iso: parsed?.country ?? '', calling_code: parsed?.countryCallingCode ?? '', local: null }
    },

    async getUnreadSummary() {
      return {
        messages: threads.reduce(
          (total, thread) => total + Math.max(thread.unread_count, thread.marked_unread ? 1 : 0),
          0
        ),
        missed_calls: calls.filter(call => call.missed && !call.read).length
      }
    },

    async markThreadRead(query: MessageReadInput): Promise<void> {
      const thread = fixtureThreadForQuery(query)
      if (thread) {
        thread.unread_count = 0
        thread.marked_unread = false
      }
      publishDataChange()
    },

    async updateMessageThreads(action, inputs): Promise<void> {
      for (const input of inputs) {
        const thread = fixtureThreadForQuery(input)
        if (!thread) throw new ApiError('短信对话不存在', 404)
        switch (action) {
          case 'read':
            thread.unread_count = 0
            thread.marked_unread = false
            break
          case 'unread':
            thread.marked_unread = true
            break
          case 'favorite':
            thread.favorite = true
            break
          case 'unfavorite':
            thread.favorite = false
            break
          case 'delete': {
            const index = threads.findIndex(item => item.key === thread.key)
            if (index >= 0) threads.splice(index, 1)
            delete messagesByThread[thread.key]
            break
          }
        }
      }
      publishDataChange()
    },

    async deleteThread(query: MessageReadInput): Promise<void> {
      const thread = fixtureThreadForQuery(query)
      if (!thread) throw new ApiError('短信对话不存在', 404)
      const index = threads.findIndex(item => item.key === thread.key)
      if (index >= 0) threads.splice(index, 1)
      delete messagesByThread[thread.key]
      publishDataChange()
    },

    async sendMessage(input: SendMessageInput): Promise<Message> {
      sequence += 1
      const line = lines.find(item => fixtureLineKey(item) === input.line_id)
      if (!line) throw new ApiError('请选择线路', 400)
      const key = fixtureThreadKey(input.line_id, input.to)
      let thread = threads.find(item => item.key === key)
      if (!thread) {
        const contact = contacts.find(item =>
          item.phones.some(
            phone =>
              normalizedPhoneIdentity(phone.normalized_number || phone.number) ===
              normalizedPhoneIdentity(input.to)
          )
        )
        thread = {
          key,
          line_id: input.line_id,
          peer: input.to,
          contact_id: contact?.id,
          contact_name: contact?.display_name,
          last_message_id: String(sequence),
          last_timestamp: '2026-07-23T12:00:00Z',
          unread_count: 0,
          marked_unread: false,
          favorite: false
        }
        threads.unshift(thread)
        messagesByThread[key] = []
      }
      const message: Message = {
        id: String(sequence),
        request_id: input.request_id,
        line_id: thread.line_id,
        peer: input.to,
        direction: 'outgoing',
        content: input.content,
        timestamp: '2026-07-23T12:00:00Z',
        type: 2,
        status: 2,
        delivery_status: 'submitted'
      }
      messagesByThread[key]?.push(message)
      thread.last_message_id = message.id
      thread.last_content = message.content
      thread.last_timestamp = message.timestamp
      appendDiagnosticLog('info', 'messages', 'SMS submitted', {
        line_id: message.line_id,
        message_id: message.id,
        delivery_status: message.delivery_status
      })
      publishDataChange()
      return clone(message)
    },

    async listCalls(filter: CallFilter = 'all', query: ListQuery = {}) {
      const q = normalizedQuery(query)
      return fixturePage(
        calls.filter(call => {
          const filterMatch =
            filter === 'all' ||
            (filter === 'missed' && call.missed) ||
            (filter === 'incoming' && call.direction === 'incoming') ||
            (filter === 'outgoing' && call.direction === 'outgoing')
          return filterMatch && (!q || includes(call.display_name, q) || includes(call.remote_number, q))
        }).sort(
          (left, right) =>
            Date.parse(right.ended_at || right.started_at) -
              Date.parse(left.ended_at || left.started_at) ||
            right.id.localeCompare(left.id)
        ),
        query
      )
    },

    async markMissedCallsRead(): Promise<void> {
      for (const call of calls) {
        if (call.missed) call.read = true
      }
      publishDataChange()
    },

    async markMissedCallRead(id: string): Promise<void> {
      const call = calls.find(item => item.id === id)
      if (!call) throw new ApiError('通话记录不存在', 404)
      if (call.missed) call.read = true
      markCallerSeen(call.remote_number)
      publishDataChange()
    },

    async updateCalls(action, ids): Promise<void> {
      for (const id of ids) {
        const index = calls.findIndex(call => call.id === id)
        if (index < 0) throw new ApiError('通话记录不存在', 404)
        const call = calls[index]
        if (!call) continue
        if (action === 'delete') calls.splice(index, 1)
        else if (action === 'favorite' || action === 'unfavorite') {
          call.favorite = action === 'favorite'
        } else if (call.missed) {
          call.read = action === 'read'
          if (call.read) markCallerSeen(call.remote_number)
        }
      }
      publishDataChange()
    },

    async deleteCall(id: string): Promise<void> {
      const index = calls.findIndex(call => call.id === id)
      if (index < 0) throw new ApiError('通话记录不存在', 404)
      calls.splice(index, 1)
      publishDataChange()
    },

    async getActiveCallSnapshot(): Promise<ActiveCallSnapshot> {
      if (!activeCall || activeCall.phase === 'ended' || activeCall.phase === 'failed') {
        return {
          calls: clone(additionalActiveCalls),
          reservations: clone(outgoingReservations)
        }
      }
      if (activeCall.direction === 'outgoing') {
        const previousPhase = activeCall.phase
        callPolls += 1
        if (activeCall.phase === 'dialing' && callPolls >= 1) activeCall.phase = 'ringing-out'
        else if (activeCall.phase === 'ringing-out' && callPolls >= 2) {
          activeCall.phase = 'active'
          activeCall.active_at = new Date().toISOString()
          activeCall.bearer = 'volte'
          if (activeCallRecording?.enabled) {
            startFixtureRecordingSegment()
          }
        }
        if (activeCall.phase !== previousPhase) {
          appendDiagnosticLog('info', 'calls', 'call state changed', {
            call_id: activeCall.id,
            line_id: activeCall.line_id,
            previous_state: previousPhase,
            state: activeCall.phase,
            bearer: activeCall.bearer || ''
          })
        }
      }
      return {
        calls: [clone(activeCall), ...clone(additionalActiveCalls)],
        reservations: clone(outgoingReservations)
      }
    },

    async prepareCall(lineKey, number, recordingEnabled) {
      const id = crypto.randomUUID()
      recordingEnabled = recordingEnabled ?? recordingSettings.default_enabled
      fixturePreparations.set(id, { lineKey, number, recordingEnabled })
      return { preparation_id: id, recording_enabled: recordingEnabled, media_socket_path: `/api/v1/calls/preparations/${id}/media/ws`, expires_at: new Date(Date.now() + 20000).toISOString() }
    },
    async commitCallPreparation(id) {
      const input = fixturePreparations.get(id)
      if (!input) throw new ApiError('Preparation expired', 404)
      if (input.call) return clone(input.call)
      const { lineKey, number, recordingEnabled } = input
      const dialTarget = normalizeDialTarget(number)
      if (dialTarget.error) {
        throw new ApiError('Dial target is invalid', 400, 'invalid_argument', 'number')
      }
      sequence += 1
      callPolls = 0
      const contact = contacts.find(item =>
        item.phones.some(
          phone =>
            normalizedPhoneIdentity(phone.normalized_number || phone.number) ===
            normalizedPhoneIdentity(dialTarget.normalized)
        )
      )
      activeCall = {
        id: `call-fixture-${sequence}`,
        line_id: lineKey,
        direction: 'outgoing',
        remote_number: dialTarget.normalized,
        display_name: contact?.display_name,
        phase: 'dialing',
        control_state: 'owned',
        media_available: false,
        created_at: new Date().toISOString()
      }
      activeCallRecording = {
        call_id: activeCall.id,
        enabled: recordingEnabled ?? recordingSettings.default_enabled,
        status: (recordingEnabled ?? recordingSettings.default_enabled)
          ? 'pending'
          : 'off'
      }
      activeCallRecordingSegments = []
      activeCallRecordingSequence = 0
      markCallerSeen(activeCall.remote_number)
      publishDataChange()
      appendDiagnosticLog('info', 'calls', 'call observed', {
        call_id: activeCall.id,
        line_id: activeCall.line_id,
        direction: activeCall.direction,
        state: activeCall.phase
      })
      input.call = clone(activeCall)
      return clone(activeCall)
    },

    async cancelCallPreparation(id) {
      const call = fixturePreparations.get(id)?.call
      if (call && activeCall?.id === call.id) {
        activeCall.phase = 'ended'
        activeCall.ended_at = new Date().toISOString()
      }
      fixturePreparations.delete(id)
    },
    async renewCallPreparation() {},

    async callAction(
      id: string,
      action: 'answer' | 'reject' | 'hangup',
      recordingEnabled?: boolean
    ): Promise<void> {
      if (!activeCall || activeCall.id !== id) throw new ApiError('通话不存在', 404)
      const previousPhase = activeCall.phase
      if (action === 'answer') {
        if (activeCallRecording && typeof recordingEnabled === 'boolean') {
          activeCallRecording.enabled = recordingEnabled
          activeCallRecording.status = recordingEnabled ? 'pending' : 'off'
          delete activeCallRecording.active_segment_id
          delete activeCallRecording.last_error_code
        }
        activeCall.phase = 'active'
        activeCall.control_state = 'owned'
        activeCall.active_at = new Date().toISOString()
        activeCall.bearer = 'volte'
        if (activeCallRecording?.enabled) {
          startFixtureRecordingSegment()
        }
      } else {
        finishFixtureRecordingSegment()
        activeCall.phase = 'ended'
        activeCall.ended_at = new Date().toISOString()
      }
      appendDiagnosticLog('info', 'calls', 'call state changed', {
        call_id: activeCall.id,
        line_id: activeCall.line_id,
        action,
        previous_state: previousPhase,
        state: activeCall.phase,
        bearer: activeCall.bearer || ''
      })
    },

    async sendDTMF(id: string, digit: string): Promise<void> {
      if (!activeCall || activeCall.id !== id) throw new ApiError('通话不存在', 404)
      if (activeCall.phase !== 'active') throw new ApiError('通话尚未接通', 409)
      if (!/^[0-9*#A-D]$/.test(digit)) throw new ApiError('DTMF 按键无效', 400)
      appendDiagnosticLog('info', 'calls', 'DTMF submitted', { call_id: id })
    },

    async renewCallLease(id: string) {
      if (!activeCall || activeCall.id !== id) throw new ApiError('通话不存在', 404)
      return {
        call_id: id,
        expires_at: new Date(Date.now() + 15_000).toISOString()
      }
    },

    async releaseCallMedia(): Promise<void> {
      return undefined
    },

    async listRecordings(query: ListQuery = {}) {
      const q = normalizedQuery(query)
      return fixturePage(
        calls
          .filter(call => call.has_recordings)
          .filter(
            call =>
              !q ||
              includes(call.display_name, q) ||
              includes(call.remote_number, q)
          )
          .map(call => {
            const recordedAt =
              call.id === 'call-1'
                ? '2026-07-23T08:52:04Z'
                : '2026-07-22T07:30:03Z'
            return {
              id: `recording-${call.id}`,
              call_id: call.id,
              segment_index: 1,
              status: 'ready' as const,
              recorded_at: recordedAt,
              started_at: recordedAt,
              ended_at:
                call.id === 'call-1'
                  ? '2026-07-23T08:52:05Z'
                  : '2026-07-22T07:30:04Z',
              duration_seconds: 1,
              size_bytes: 16044,
              playable: true,
              favorite: favoriteRecordingCallIDs.has(call.id),
              content_type: 'audio/wav',
              download_url: recordingFixtureURL(),
              call
            }
          })
          .sort(
            (left, right) =>
              Date.parse(right.recorded_at) - Date.parse(left.recorded_at) ||
              right.call_id.localeCompare(left.call_id) ||
              right.segment_index - left.segment_index ||
              right.id.localeCompare(left.id)
          ),
        query
      )
    },

    async getRecordingSettings(): Promise<RecordingSettings> {
      return clone(recordingSettings)
    },

    async updateRecordingSettings(settings: RecordingSettings): Promise<RecordingSettings> {
      if (settings.revision !== recordingSettings.revision) {
        throw new ApiError('录音设置已被修改', 409, 'conflict')
      }
      recordingSettings = {
        default_enabled: settings.default_enabled,
        revision: recordingSettings.revision + 1
      }
      return clone(recordingSettings)
    },

    async getTLSSettings(): Promise<TLSSettings> {
      return clone(tlsSettings)
    },

    async updateTLSSettings(input: UpdateTLSSettingsInput): Promise<TLSSettings> {
      if (input.operation === 'use_automatic') {
        tlsSettings = {
          mode: 'automatic',
          subject: 'CN=modemdeck.local',
          issuer: 'ModemDeck Local CA',
          dns_names: ['modemdeck.local', 'gateway.modemdeck.local'],
          ip_addresses: ['192.168.1.10'],
          not_before: '2026-07-01T00:00:00Z',
          not_after: '2026-09-29T23:59:59Z',
          fingerprint_sha256:
            '75:8A:8F:23:1C:9B:43:D7:5F:6E:41:65:14:29:CC:20:B1:E6:C9:8A:C7:31:58:5D:D0:19:BE:02:C3:7A:E4:91',
          expired: false,
          renews_automatically: true
        }
        return clone(tlsSettings)
      }
      if (!input.certificate_pem.trim() || !input.private_key_pem.trim()) {
        throw new ApiError('证书和私钥不能为空', 400)
      }
      tlsSettings = {
        mode: 'user',
        subject: 'CN=uploaded.modemdeck.local',
        issuer: 'ModemDeck Fixture CA',
        dns_names: ['uploaded.modemdeck.local'],
        ip_addresses: ['192.168.1.10'],
        not_before: '2026-07-24T00:00:00Z',
        not_after: '2027-07-24T00:00:00Z',
        fingerprint_sha256:
          'A4:19:3C:C2:F8:67:70:B1:05:55:7D:88:9F:00:0C:D6:2A:09:2E:58:90:3C:D9:50:B2:D8:C6:31:AF:B0:6E:42',
        expired: false,
        renews_automatically: false
      }
      return clone(tlsSettings)
    },

    async setCallRecording(id: string, enabled: boolean): Promise<CallRecordingState> {
      if (!activeCall || activeCall.id !== id || !activeCallRecording) {
        throw new ApiError('通话不存在', 404)
      }
      const wasActive = activeCallRecording.status === 'recording'
      activeCallRecording.enabled = enabled
      delete activeCallRecording.last_error_code
      if (wasActive && !enabled) finishFixtureRecordingSegment()
      if (!wasActive && enabled && activeCall.phase === 'active') {
        startFixtureRecordingSegment()
      } else if (!enabled && !wasActive) {
        activeCallRecording.status = 'off'
        delete activeCallRecording.active_segment_id
      } else if (enabled && activeCall.phase !== 'active') {
        activeCallRecording.status = 'pending'
        delete activeCallRecording.active_segment_id
      }
      return clone(activeCallRecording)
    },

    async getCallRecording(id: string) {
      if (!activeCall || activeCall.id !== id || !activeCallRecording) {
        throw new ApiError('通话不存在', 404)
      }
      return {
        state: clone(activeCallRecording),
        segments: clone(activeCallRecordingSegments)
      }
    },

    async listCallRecordings(id: string): Promise<CallRecordingSegment[]> {
      if (activeCall?.id === id) return clone(activeCallRecordingSegments)
      const call = calls.find(item => item.id === id)
      if (!call) throw new ApiError('通话记录不存在', 404)
      if (!call.has_recordings) return []
      return [
        {
          id: `recording-${id}`,
          call_id: id,
          segment_index: 1,
          status: 'ready',
          recorded_at:
            id === 'call-1' ? '2026-07-23T08:52:04Z' : '2026-07-22T07:30:03Z',
          started_at: id === 'call-1' ? '2026-07-23T08:52:04Z' : '2026-07-22T07:30:03Z',
          ended_at: id === 'call-1' ? '2026-07-23T08:52:05Z' : '2026-07-22T07:30:04Z',
          duration_seconds: 1,
          playable: true,
          content_type: 'audio/wav',
          size_bytes: 16044,
          download_url: recordingFixtureURL()
        }
      ]
    },

    async deleteRecording(callID: string, recordingID: string): Promise<void> {
      const call = calls.find(item => item.id === callID)
      if (!call) throw new ApiError('通话记录不存在', 404)
      if (recordingID !== `recording-${callID}` || !call.has_recordings) {
        throw new ApiError('录音不存在', 404)
      }
      // Each fixture call has at most one recording segment.
      call.has_recordings = false
    },

    async updateRecordings(action, recordings): Promise<void> {
      for (const recording of recordings) {
        const call = calls.find(item => item.id === recording.call_id)
        if (!call) {
          throw new ApiError('通话记录不存在', 404)
        }
        if (action === 'delete') {
          call.has_recordings = false
        } else if (action === 'favorite') {
          favoriteRecordingCallIDs.add(recording.call_id)
        } else {
          favoriteRecordingCallIDs.delete(recording.call_id)
        }
      }
    },

    async listDevices(): Promise<Device[]> {
      return clone(fixtureDeviceList)
    },

    async createDevice(input: CreateDeviceInput): Promise<Device> {
      const imei = input.imei.trim()
      if (!imei) throw new ApiError('IMEI 不能为空', 400, 'invalid_device')
      if (fixtureDeviceList.some(device => device.imei === imei)) {
        throw new ApiError('设备已存在', 409, 'device_exists')
      }
      const device: Device = {
        imei,
        endpoint_id: '',
        name: input.name?.trim() || '',
        model: '',
        firmware: '',
        port: '',
        public_ip: '',
        private_ip: '',
        public_ipv6: '',
        private_ipv6: '',
        current_iccid: '',
        sim_inserted: false,
        signal_quality: null,
        signal_dbm: null,
        signal_rsrq: null,
        signal_rsrp: null,
        present: false
      }
      fixtureDeviceList.push(device)
      return clone(device)
    },

    async renameDevice(imei: string, input: RenameDeviceInput): Promise<Device> {
      const device = fixtureDeviceList.find(item => item.imei === imei)
      if (!device) throw new ApiError('设备不存在', 404, 'device_not_found')
      device.name = input.name.trim()
      return clone(device)
    },

    async deleteDevice(imei: string): Promise<void> {
      const index = fixtureDeviceList.findIndex(item => item.imei === imei)
      if (index < 0) throw new ApiError('设备不存在', 404, 'device_not_found')
      if (fixtureDeviceList[index]?.present) {
        throw new ApiError('已连接的模组不能删除', 409, 'device_present')
      }
      fixtureDeviceList.splice(index, 1)
    },

    async updateLineLabel(lineID: string, input: UpdateLineLabelInput): Promise<LineLabelResult> {
      const normalizedLineID = lineID.trim()
      const line = lines.find(item => fixtureLineKey(item) === normalizedLineID)
      if (!line) throw new ApiError('线路不存在', 404, 'line_not_found')
      const label = input.line_label.trim()
      if (Array.from(label).length > 16) {
        throw new ApiError('线路标签不能超过 16 个字符', 400, 'invalid_line_label')
      }
      if (input.line_color !== undefined && !isLineColorPresetID(input.line_color)) {
        throw new ApiError('线路标签颜色无效', 400, 'invalid_line_color')
      }
      line.line_label = label
      if (input.line_color !== undefined) line.line_color = input.line_color
      return {
        line_id: fixtureLineKey(line),
        line_label: line.line_label,
        line_color: line.line_color || ''
      }
    },

    async getNetworkStatus(): Promise<NetworkStatus> {
      return clone(fixtureNetworkStatus())
    },

    async getNetworkSelection(lineID: string): Promise<NetworkSelectionPolicy> {
      const policy = networkSelectionByLine.get(lineID)
      if (!policy) throw new ApiError('线路不存在', 404, 'not_found')
      return clone(policy)
    },

    async updateNetworkSelection(
      lineID: string,
      input: UpdateNetworkSelectionInput
    ): Promise<NetworkSelectionPolicy> {
      const policy = networkSelectionByLine.get(lineID)
      if (!policy) throw new ApiError('线路不存在', 404, 'not_found')
      if (input.expected_revision !== policy.revision) {
        throw new ApiError('网络选择设置已被其他会话修改', 409, 'conflict')
      }
      const operatorCode = input.operator_code?.trim() || ''
      if (input.mode === 'manual' && !/^\d{5,6}$/.test(operatorCode)) {
        throw new ApiError('请选择运营商', 400, 'invalid_operator')
      }
      const updated: NetworkSelectionPolicy = {
        line_id: lineID,
        mode: input.mode,
        ...(input.mode === 'manual' ? { operator_code: operatorCode } : {}),
        revision: policy.revision + 1,
        applied: true,
        applied_at: '2026-07-23T12:01:00Z'
      }
      networkSelectionByLine.set(lineID, updated)
      return clone(updated)
    },

    async scanMobileNetworks(
      lineID: string,
      signal?: AbortSignal
    ): Promise<MobileNetworkScan> {
      signal?.throwIfAborted()
      if (!networkSelectionByLine.has(lineID)) {
        throw new ApiError('线路不存在', 404, 'not_found')
      }
      return {
        line_id: lineID,
        observed_at: '2026-07-23T12:02:00Z',
        networks: [
          {
            status: 'current',
            operator_code: '00101',
            operator_long: 'Aurora Mobile',
            operator_short: 'Aurora',
            access_technologies: 1 << 14,
            access_technology_names: ['LTE']
          },
          {
            status: 'available',
            operator_code: '00102',
            operator_long: 'Pine Wireless',
            operator_short: 'Pine',
            access_technologies: 1 << 14,
            access_technology_names: ['LTE']
          },
          {
            status: 'forbidden',
            operator_code: '44020',
            operator_long: 'SoftBank',
            operator_short: 'SoftBank',
            access_technologies: 1 << 14,
            access_technology_names: ['LTE']
          }
        ]
      }
    },

    async listProxies(): Promise<ProxyInstance[]> {
      return clone(proxies)
    },

    async createProxy(input: CreateProxyInput): Promise<ProxyMutation> {
      validateFixtureProxy(input)
      sequence += 1
      const id = `proxy-fixture-${sequence}`
      if (input.auth_enabled) proxyPasswords.add(id)
      const proxy: ProxyInstance = {
        id,
        name: input.name.trim(),
        line_id: input.line_id.trim(),
        enabled: input.enabled,
        mode: input.mode,
        listen_address: input.listen_address.trim(),
        listen_port: input.listen_port,
        auth_enabled: input.auth_enabled,
        username: input.auth_enabled ? input.username.trim() : '',
        has_password: input.auth_enabled,
        revision: 1,
        applied_revision: 1,
        apply_state: 'applied',
        created_at: '2026-07-23T12:05:00Z',
        updated_at: '2026-07-23T12:05:00Z'
      }
      proxies.push(proxy)
      return { proxy: clone(proxy), applied: true, status: 'applied' }
    },

    async updateProxy(id: string, input: UpdateProxyInput): Promise<ProxyMutation> {
      const index = proxies.findIndex(proxy => proxy.id === id)
      const existing = proxies[index]
      if (index < 0 || !existing) {
        throw new ApiError('代理不存在', 404, 'not_found')
      }
      if (input.revision !== existing.revision) {
        throw new ApiError('代理已被其他操作修改', 409, 'revision_conflict', 'revision')
      }
      validateFixtureProxy(input, existing)
      if (input.auth_enabled) {
        if (input.password) proxyPasswords.add(id)
      } else {
        proxyPasswords.delete(id)
      }
      const proxy: ProxyInstance = {
        ...existing,
        name: input.name.trim(),
        line_id: input.line_id.trim(),
        enabled: input.enabled,
        mode: input.mode,
        listen_address: input.listen_address.trim(),
        listen_port: input.listen_port,
        auth_enabled: input.auth_enabled,
        username: input.auth_enabled ? input.username.trim() : '',
        has_password: input.auth_enabled && proxyPasswords.has(id),
        revision: existing.revision + 1,
        applied_revision: existing.revision + 1,
        apply_state: 'applied',
        updated_at: '2026-07-23T12:06:00Z'
      }
      proxies[index] = proxy
      return { proxy: clone(proxy), applied: true, status: 'applied' }
    },

    async deleteProxy(id: string, revision: number): Promise<ProxyDeleteResult> {
      const index = proxies.findIndex(proxy => proxy.id === id)
      const existing = proxies[index]
      if (index < 0 || !existing) {
        throw new ApiError('代理不存在', 404, 'not_found')
      }
      if (revision !== existing.revision) {
        throw new ApiError('代理已被其他操作修改', 409, 'revision_conflict', 'revision')
      }
      proxies.splice(index, 1)
      proxyPasswords.delete(id)
      return { id, applied: true, status: 'applied' }
    },

    async getSIMStatus(lineID: string): Promise<SIMStatus> {
      const line = lines.find(item => fixtureLineKey(item) === lineID)
      if (!line) throw new ApiError('线路不存在', 404, 'not_found')
      const isESIM = lineID === 'line-fixture-travel'
      return {
        line_id: lineID,
        present: Boolean(line.iccid),
        active: Boolean(line.iccid),
        identifier: line.iccid,
        imsi: line.imsi,
        sim_type: isESIM ? 'esim' : 'physical',
        esim_status: isESIM ? 'with_profiles' : 'unknown',
        ...(isESIM ? { eid: '****5678' } : {}),
        sim_slots: isESIM
          ? [
              {
                index: 1,
                present: false,
                current: false,
                sim_type: 'unknown',
                esim_status: 'unknown'
              },
              {
                index: 2,
                present: true,
                current: true,
                sim_type: 'esim',
                esim_status: 'with_profiles',
                eid: '****5678'
              }
            ]
          : [
              {
                index: 1,
                present: true,
                current: true,
                sim_type: 'physical',
                esim_status: 'unknown'
              }
            ],
        sim_slots_known: true,
        primary_sim_slot: isESIM ? 2 : 1,
        primary_sim_slot_known: true,
        current_sim_slot: isESIM ? 2 : 1,
        current_sim_slot_known: true,
        profile_management: {
          supported: false,
          reason: '当前仅提供只读 eSIM 状态'
        },
        home_operator_code: line.home_operator_code,
        home_operator_name: line.home_operator_name,
        home_country_iso: line.home_country_iso,
        serving_operator_code: line.serving_operator_code,
        serving_operator_name: line.serving_operator_name,
        serving_country_iso: line.serving_country_iso,
        registration_state_known: line.registration_state_known,
        registration_state_code: line.registration_state_code,
        registration_state: line.registration_state,
        roaming: line.roaming,
        operator_identifier: line.home_operator_code,
        operator_name: line.operator,
        unlock_required: 'none',
        unlock_required_code: 1,
        unlock_retries: { 'sim-pin': 3, 'sim-puk': 10 },
        observed_at: '2026-07-23T12:00:00Z'
      }
    },

    async commandSIM(lineID: string, _input: SIMCommandInput): Promise<CommandReceipt> {
      if (!lines.some(item => fixtureLineKey(item) === lineID)) {
        throw new ApiError('线路不存在', 404, 'not_found')
      }
      return { request_id: `fixture-sim-${Date.now()}`, resource_id: lineID }
    },

    async listConnectionProfiles(lineID: string): Promise<ConnectionProfile[]> {
      return clone(connectionProfiles.get(lineID) || [])
    },

    async saveConnectionProfile(
      lineID: string,
      input: SaveConnectionProfileInput
    ): Promise<ConnectionProfile> {
      const profiles = connectionProfiles.get(lineID)
      if (!profiles) throw new ApiError('线路不存在', 404, 'not_found')
      const profileID =
        input.profile_id ?? Math.max(0, ...profiles.map(profile => profile.profile_id)) + 1
      const profile: ConnectionProfile = {
        profile_id: profileID,
        profile_name: input.profile_name || '',
        apn: input.apn || '',
        ip_family: input.ip_family || 'ipv4v6',
        ip_type: input.ip_family === 'ipv4' ? 1 : input.ip_family === 'ipv6' ? 2 : 3,
        apn_type: input.apn_type || 0,
        allowed_auth: input.allowed_auth || 0,
        user: input.user,
        access_type_preference: input.access_type_preference || 0,
        roaming_allowance: input.roaming_allowance || 0,
        profile_source: 0
      }
      connectionProfiles.set(
        lineID,
        profiles.filter(item => item.profile_id !== profileID).concat(profile)
      )
      return clone(profile)
    },

    async deleteConnectionProfile(
      lineID: string,
      input: DeleteConnectionProfileInput
    ): Promise<CommandReceipt> {
      const profiles = connectionProfiles.get(lineID)
      if (!profiles) throw new ApiError('线路不存在', 404, 'not_found')
      connectionProfiles.set(
        lineID,
        profiles.filter(
          profile =>
            (input.profile_id === undefined || profile.profile_id !== input.profile_id) &&
            (!input.profile_name || profile.profile_name !== input.profile_name)
        )
      )
      return { request_id: `fixture-profile-${Date.now()}`, resource_id: lineID }
    },

    async getUSSDStatus(lineID: string): Promise<USSDStatus> {
      if (!lines.some(item => fixtureLineKey(item) === lineID)) {
        throw new ApiError('线路不存在', 404, 'not_found')
      }
      return {
        line_id: lineID,
        state: 'idle',
        state_code: 1,
        observed_at: '2026-07-23T12:00:00Z'
      }
    },

    async commandUSSD(lineID: string, input: USSDCommandInput): Promise<USSDResponse> {
      if (!lines.some(item => fixtureLineKey(item) === lineID)) {
        throw new ApiError('线路不存在', 404, 'not_found')
      }
      return input.action === 'cancel' ? {} : { response: 'Fixture network response' }
    },

    async getDiagnostics(): Promise<DiagnosticsSnapshot> {
      if (options.initialDiagnosticsFailure) {
        throw new ApiError(
          'diagnostics 的线路或通话列表无效',
          0,
          'invalid_response'
        )
      }
      return {
        status: 'ok',
        observed_at: '2026-07-23T12:00:00Z',
        database: { available: true },
        host_agent: {
          connected: true,
          provider: 'modemmanager',
          agent_version: 'fixture-agent',
          runtime_version: 'go1.26.5',
          boot_epoch: 'fixture-boot',
          revision: 'fixture-revision-8',
          observed_at: '2026-07-23T12:00:00Z',
          capabilities: {
            discovery: true,
            snapshot: true,
            device_configuration: true,
            network: true,
            proxy: true,
            dial: true,
            answer_call: true,
            reject_call: true,
            hangup_call: true,
            send_dtmf: true,
            send_message: true,
            sim_management: true,
            connection_profiles: true,
            ussd: true,
            media: false
          }
        },
        call_runtime: { available: true },
        lines: clone(
          lines.map((line, index) => ({
            ...line,
            endpoint_id: `line_fixture_endpoint_${index + 1}`,
            access_technologies: index === 0 ? 1 << 14 : 1 << 5,
            signal_snr: index === 0 ? 8.5 : undefined
          }))
        ),
        active_calls:
          activeCall && activeCall.phase !== 'ended' && activeCall.phase !== 'failed'
            ? [
                {
                  id: activeCall.id,
                  line_id: activeCall.line_id,
                  direction: activeCall.direction,
                  phase: activeCall.phase,
                  bearer: activeCall.bearer || '',
                  media_available: activeCall.media_available,
                  ...(activeCall.phase === 'active'
                    ? {
                        audio_encoding: 'pcm',
                        audio_resolution: 's16le',
                        audio_rate: 8000
                      }
                    : {})
                }
              ]
            : []
      }
    },

    async listDiagnosticLogs(query: DiagnosticLogQuery = {}): Promise<DiagnosticLogPage> {
      return filteredDiagnosticLogs(query)
    },

    subscribeDiagnosticLogs(
      query: DiagnosticLogQuery,
      handlers: DiagnosticLogStreamHandlers
    ): () => void {
      diagnosticLogSubscriberSequence += 1
      const subscriberID = diagnosticLogSubscriberSequence
      const normalizedQuery = { ...query }
      diagnosticLogSubscribers.set(subscriberID, { query: normalizedQuery, handlers })
      handlers.onOpen()
      const oldestID = diagnosticLogs[0]?.id || 0
      const newestID = diagnosticLogs.at(-1)?.id || 0
      if (
        (normalizedQuery.after || 0) > newestID ||
        ((normalizedQuery.after || 0) > 0 && (normalizedQuery.after || 0) + 1 < oldestID)
      ) {
        handlers.onReset(oldestID, newestID)
        normalizedQuery.after = oldestID > 0 ? oldestID - 1 : 0
      }
      for (const entry of diagnosticLogs) {
        if (diagnosticLogMatches(entry, normalizedQuery)) handlers.onEntry(clone(entry))
      }
      return () => {
        diagnosticLogSubscribers.delete(subscriberID)
      }
    },

    async downloadDiagnosticLogs(query: DiagnosticLogQuery = {}): Promise<Blob> {
      const page = filteredDiagnosticLogs({ ...query, limit: 2000 })
      const content = page.entries.map(entry => JSON.stringify(entry)).join('\n')
      return new Blob([content ? `${content}\n` : ''], { type: 'application/x-ndjson' })
    },

    async getGlobalCallSettings(): Promise<GlobalCallSettings> {
      return clone(globalCallSettings)
    },

    async updateGlobalCallSettings(
      input: UpdateGlobalCallSettingsInput
    ): Promise<GlobalCallSettings> {
      if (input.expected_revision !== globalCallSettings.revision) {
        throw new ApiError('来电设置已被其他会话修改', 409, 'conflict')
      }
      globalCallSettings = {
        ...globalCallSettings,
        receive_calls: input.receive_calls,
        revision: globalCallSettings.revision + 1
      }
      return clone(globalCallSettings)
    },

    async updateLineSettings(input: UpdateLineSettingsInput): Promise<LineSettings> {
      if (input.expected_revision !== lineSettings.revision) {
        throw new ApiError('默认线路已被其他会话修改', 409, 'conflict')
      }
      if (!lines.some(line => fixtureLineKey(line) === input.default_line_id)) {
        throw new ApiError('线路不存在', 400, 'invalid_line')
      }
      lineSettings = {
        default_line_id: input.default_line_id,
        revision: lineSettings.revision + 1
      }
      return clone(lineSettings)
    },

    async getSystemSettings(): Promise<SystemSettings> {
      return clone(systemSettings)
    },

    async updateSystemSettings(
      input: UpdateSystemSettingsInput
    ): Promise<SystemSettings> {
      if (input.expected_revision !== systemSettings.revision) {
        throw new ApiError('System settings changed in another session', 409, 'conflict')
      }
      systemSettings = {
        language: input.language,
        revision: systemSettings.revision + 1
      }
      return clone(systemSettings)
    },

    async getDeviceConfiguration(lineID: string): Promise<DeviceConfiguration> {
      return configurationForLine(lineID)
    },

    async getDiagnosticDeviceConfiguration(
      lineID: string
    ): Promise<DeviceConfiguration> {
      return { hardware: configurationForLine(lineID).hardware }
    },

    async resetDiagnosticUSB(
      lineID: string,
      expectedDeviceRevision: string
    ): Promise<DeviceConfiguration> {
      const current = configurationForLine(lineID)
      const hardware = hardwareByLine.get(lineID)
      if (!hardware || expectedDeviceRevision !== current.hardware?.revision) {
        throw new ApiError('设备配置已被其他会话修改', 409, 'conflict')
      }
      if (!hardware.capabilities.usb_reset.writable) {
        throw new ApiError(
          hardware.capabilities.usb_reset.reason || 'USB 硬复位不可用',
          501,
          'not_supported'
        )
      }
      hardware.volte = {
        ...hardware.volte,
        restart_required: false
      }
      advanceHardwareRevision(lineID, hardware)
      appendDiagnosticLog('warn', 'devices', 'USB reset completed', {
        line_id: lineID,
        revision: hardware.revision
      })
      return { hardware: clone(hardware) }
    },

    async updateDeviceConfiguration(
      lineID: string,
      input: UpdateDeviceConfigurationInput
    ): Promise<DeviceConfiguration> {
      const current = configurationForLine(lineID)
      if (input.operation === 'set_incoming_call_policy') {
        const policy = policyByLine.get(lineID)
        if (!policy) throw new ApiError('线路不存在', 404, 'not_found')
        if (input.expected_policy_revision !== policy.revision) {
          throw new ApiError('线路来电策略已被其他会话修改', 409, 'conflict')
        }
        policy.policy = input.incoming_call_policy
        policy.revision += 1
        policy.updated_at = '2026-07-23 12:01:00'
        appendDiagnosticLog('info', 'devices', 'incoming call policy changed', {
          line_id: lineID,
          policy: policy.policy,
          revision: policy.revision
        })
        return { incoming_calls: configurationForLine(lineID).incoming_calls }
      }
      if (input.operation === 'set_delivery_reports_enabled') {
        const policy = messagePolicyByLine.get(lineID)
        if (!policy) throw new ApiError('线路不存在', 404, 'not_found')
        if (input.expected_message_policy_revision !== policy.revision) {
          throw new ApiError('短信送达回执设置已被其他会话修改', 409, 'conflict')
        }
        policy.delivery_reports_enabled = input.delivery_reports_enabled
        if (input.delivery_reports_enabled) {
          policy.delivery_reports_support = 'unknown'
        }
        policy.revision += 1
        appendDiagnosticLog('info', 'messages', 'delivery report policy changed', {
          line_id: lineID,
          enabled: policy.delivery_reports_enabled,
          revision: policy.revision
        })
        return { messaging: configurationForLine(lineID).messaging }
      }

      const hardware = hardwareByLine.get(lineID)
      if (!hardware) throw new ApiError('线路不存在', 404, 'not_found')
      if (input.expected_device_revision !== current.hardware?.revision) {
        throw new ApiError('设备配置已被其他会话修改', 409, 'conflict')
      }
      if (!input.request_id.trim()) {
        throw new ApiError('request_id 不能为空', 400, 'invalid_argument')
      }
      switch (input.operation) {
        case 'set_radio_enabled':
          hardware.radio.enabled = input.radio_enabled
          hardware.radio.enabled_known = true
          hardware.radio.power_state = input.radio_enabled ? 'on' : 'low'
          hardware.radio.power_state_code = input.radio_enabled ? 3 : 2
          hardware.flight_mode = !input.radio_enabled
          hardware.flight_mode_known = true
          if (!input.radio_enabled) {
            hardware.network_enabled = false
            hardware.data_connections = []
          }
          break
        case 'connect_data':
          if (
            !hardware.radio.enabled_known ||
            !hardware.radio.enabled ||
            !hardware.flight_mode_known ||
            hardware.flight_mode
          ) {
            throw new ApiError(
              '关闭飞行模式后才能开启移动数据',
              412,
              'failed_precondition'
            )
          }
          hardware.network_enabled = true
          hardware.data_connections = [
            {
              id: `bearer-${lineID}`,
              connected: true,
              apn: input.apn,
              ip_family: input.ip_family,
              interface: `wwan-${lineID}`,
              ipv4: {
                method: input.ip_family === 'ipv6' ? '' : 'static',
                address: input.ip_family === 'ipv6' ? '' : '10.0.0.2',
                prefix: input.ip_family === 'ipv6' ? 0 : 30,
                gateway: input.ip_family === 'ipv6' ? '' : '10.0.0.1',
                dns: input.ip_family === 'ipv6' ? [] : ['1.1.1.1'],
                mtu: input.ip_family === 'ipv6' ? 0 : 1500
              },
              ipv6: {
                method: input.ip_family === 'ipv4' ? '' : 'static',
                address: input.ip_family === 'ipv4' ? '' : '2001:db8::2',
                prefix: input.ip_family === 'ipv4' ? 0 : 64,
                gateway: input.ip_family === 'ipv4' ? '' : '2001:db8::1',
                dns: input.ip_family === 'ipv4' ? [] : ['2606:4700:4700::1111'],
                mtu: input.ip_family === 'ipv4' ? 0 : 1500
              }
            }
          ]
          break
        case 'disconnect_data':
          hardware.network_enabled = false
          hardware.data_connections = []
          break
        case 'set_volte_policy':
          if (!hardware.capabilities.volte.writable) {
            throw new ApiError(
              hardware.capabilities.volte.reason || 'VoLTE 配置不可写',
              501,
              'not_supported'
            )
          }
          hardware.volte = {
            ...hardware.volte,
            policy_known: true,
            policy: input.volte_policy,
            configuration_mode:
              input.volte_policy === 'enabled' ? 'forced_enabled' : 'forced_disabled',
            restart_required: true
          }
          break
        case 'reprobe_voice':
          hardware.voice_verification = hardware.capabilities.voice.supported
            ? {
                usb_configuration: 'enabled',
                media_routing: 'supported'
              }
            : {
                usb_configuration: 'disabled',
                media_routing: 'disabled'
              }
          break
        case 'restart_modem':
          hardware.volte = {
            ...hardware.volte,
            restart_required: false,
            modem_capability_enabled: hardware.volte.policy === 'enabled'
          }
          break
        case 'reset_usb':
          if (!hardware.capabilities.usb_reset.writable) {
            throw new ApiError(
              hardware.capabilities.usb_reset.reason || 'USB 硬复位不可用',
              501,
              'not_supported'
            )
          }
          hardware.volte = {
            ...hardware.volte,
            restart_required: false
          }
          break
      }
      advanceHardwareRevision(lineID, hardware)
      appendDiagnosticLog('info', 'devices', 'device configuration applied', {
        line_id: lineID,
        operation: input.operation,
        request_id: input.request_id,
        revision: hardware.revision
      })
      return { hardware: clone(hardware) }
    },

    async listTelegramUnits(): Promise<TelegramUnit[]> {
      return clone(telegramUnits.map(resolvedFixtureTelegramUnit))
    },

    async createTelegramUnit(input: TelegramUnitInput): Promise<TelegramUnit> {
      if (!input.bot_token) throw new ApiError('新建 Bot 需要 token', 400)
      sequence += 1
      const assignedUser = users.find(user => user.id === input.assigned_user_id)
      const unit: TelegramUnit = {
        id: `telegram-fixture-${sequence}`,
        display_name: input.display_name,
        enabled: input.enabled,
        chat_id: input.chat_id,
        admin_id: input.admin_id,
        assigned_user_id: input.assigned_user_id,
        assigned_username: assignedUser?.username || '',
        all_assigned_lines: input.line_scopes.length === 0,
        effective_enabled: input.enabled && assignedUser?.enabled === true,
        line_scopes: [...input.line_scopes],
        incoming_sms: input.incoming_sms,
        missed_calls: input.missed_calls,
        token_configured: true,
        revision: 1
      }
      telegramUnits.push(unit)
      return clone(unit)
    },

    async updateTelegramUnit(id: string, input: TelegramUnitInput): Promise<TelegramUnit> {
      const index = telegramUnits.findIndex(unit => unit.id === id)
      const current = telegramUnits[index]
      if (index < 0 || !current) throw new ApiError('Telegram Bot 不存在', 404)
      if (input.revision !== current.revision) throw new ApiError('Telegram Bot 已被修改', 409)
      const assignedUser = users.find(user => user.id === input.assigned_user_id)
      const updatedBase = { ...current }
      delete updatedBase.assigned_username
      const updated: TelegramUnit = {
        ...updatedBase,
        display_name: input.display_name,
        enabled: input.enabled,
        chat_id: input.chat_id,
        admin_id: input.admin_id,
        assigned_user_id: input.assigned_user_id,
        assigned_username: assignedUser?.username || '',
        all_assigned_lines: input.line_scopes.length === 0,
        effective_enabled: input.enabled && assignedUser?.enabled === true,
        line_scopes: [...input.line_scopes],
        incoming_sms: input.incoming_sms,
        missed_calls: input.missed_calls,
        token_configured: Boolean(input.bot_token) || current.token_configured,
        revision: current.revision + 1
      }
      telegramUnits[index] = updated
      return clone(updated)
    },

    async deleteTelegramUnit(id: string, revision: number): Promise<void> {
      const index = telegramUnits.findIndex(unit => unit.id === id)
      const current = telegramUnits[index]
      if (index < 0 || !current) throw new ApiError('Telegram Bot 不存在', 404)
      if (revision !== current.revision) throw new ApiError('Telegram Bot 已被修改', 409)
      telegramUnits.splice(index, 1)
    },

    async testTelegramUnit(id: string): Promise<void> {
      if (!telegramUnits.some(unit => unit.id === id)) throw new ApiError('Telegram Bot 不存在', 404)
    }
  }
}
