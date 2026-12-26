import type {
  BootstrapResponse,
  CallDirection,
  CallRecord,
  CommunicationCapabilities,
  CommunicationCapabilityName,
  Contact,
  ContactPhone,
  Device,
  DeviceSIM,
  LineSummary,
  Message,
  MessageDeliveryStatus,
  MessageLink,
  MessageMatch,
  MessageThread,
  NumberDestination,
  Page,
  PageMeta,
  RecordingCall,
  ServingRadio,
  SystemLanguage
} from './types'
import { isLineColorPresetID } from './types'
import {
  objectValue,
  requiredBoolean,
  requiredString as parseRequiredString,
  requiredTimestamp,
  stringValue,
  type JsonRecord
} from './parse'

// Bootstrap and list payloads accept numeric IDs, so required strings take numbers here.
function requiredString(source: JsonRecord, path: string, key: string): string {
  return parseRequiredString(source, path, key, { acceptNumber: true })
}

function numberValue(source: JsonRecord, key: string, fallback = 0): number {
  const value = Number(source[key])
  return Number.isFinite(value) ? value : fallback
}

function nullableNumber(source: JsonRecord, key: string, zeroIsUnknown = false): number | null {
  const raw = source[key]
  if (raw === undefined || raw === null || raw === '') return null
  const value = Number(raw)
  if (!Number.isFinite(value) || (zeroIsUnknown && value === 0)) return null
  return value
}

function timestamp(source: JsonRecord, path: string, key: string): string {
  return requiredTimestamp(source, path, key, { acceptNumber: true })
}

function optionalTimestamp(source: JsonRecord, key: string): string | undefined {
  const value = stringValue(source, key)
  return value && Number.isFinite(Date.parse(value)) ? value : undefined
}

function listValue(value: unknown, key: string): unknown[] {
  const source = objectValue(value, 'response')
  if (!Array.isArray(source[key])) throw new Error(`response.${key} 必须是数组`)
  return source[key] as unknown[]
}

export function parsePageMeta(value: unknown, path = 'response.meta'): PageMeta {
  const source = objectValue(value, path)
  const limit = Number(source.limit)
  const nextCursor = source.next_cursor
  const hasMore = source.has_more
  if (!Number.isSafeInteger(limit) || limit <= 0) {
    throw new Error(`${path}.limit 必须是正整数`)
  }
  if (typeof nextCursor !== 'string') {
    throw new Error(`${path}.next_cursor 必须是字符串`)
  }
  if (typeof hasMore !== 'boolean') {
    throw new Error(`${path}.has_more 必须是布尔值`)
  }
  if (hasMore !== Boolean(nextCursor.trim())) {
    throw new Error(`${path}.has_more 与 next_cursor 不一致`)
  }
  return {
    limit,
    next_cursor: nextCursor.trim(),
    has_more: hasMore
  }
}

function parsePage<T>(
  value: unknown,
  key: string,
  parser: (item: unknown) => T
): Page<T> {
  const source = objectValue(value, 'response')
  if (!Array.isArray(source[key])) throw new Error(`response.${key} 必须是数组`)
  return {
    items: source[key].map(parser),
    meta: parsePageMeta(source.meta)
  }
}

const COMMUNICATION_CAPABILITIES: CommunicationCapabilityName[] = [
  'modem',
  'sim',
  'voice',
  'messaging',
  'media',
  'dial',
  'answer',
  'reject',
  'hangup',
  'dtmf',
  'message'
]

function parseCommunicationCapabilities(
  value: unknown,
  path: string
): CommunicationCapabilities | undefined {
  if (value === undefined || value === null) return undefined
  const source = objectValue(value, path)
  const capabilities: CommunicationCapabilities = {}
  for (const key of COMMUNICATION_CAPABILITIES) {
    const wireKey =
      key === 'answer'
        ? 'answer_call'
        : key === 'hangup'
          ? 'hangup_call'
          : key === 'reject'
            ? 'reject_call'
            : key === 'dtmf'
              ? 'send_dtmf'
              : key === 'message'
                ? 'send_message'
                : key
    if (source[wireKey] === undefined) continue
    if (typeof source[wireKey] !== 'boolean') {
      throw new Error(`${path}.${wireKey} 必须是布尔值`)
    }
    capabilities[key] = source[wireKey]
  }
  return capabilities
}

function parseModemPorts(value: unknown, path: string) {
  if (value === undefined || value === null) return undefined
  if (!Array.isArray(value)) throw new Error(`${path} 必须是数组`)
  return value.map((entry, index) => {
    const source = objectValue(entry, `${path}[${index}]`)
    const typeCode = Number(source.type_code)
    if (!Number.isSafeInteger(typeCode) || typeCode < 0) {
      throw new Error(`${path}[${index}].type_code 必须是非负整数`)
    }
    return {
      name: requiredString(source, `${path}[${index}]`, 'name'),
      type: requiredString(source, `${path}[${index}]`, 'type'),
      type_code: typeCode
    }
  })
}

function parseServingRadio(value: unknown, path: string): ServingRadio | undefined {
  if (value === undefined || value === null) return undefined
  const source = objectValue(value, path)
  const accessTechnology = requiredString(source, path, 'access_technology')
  const rawChannel = source.channel
  let channel: number | undefined
  if (rawChannel !== undefined && rawChannel !== null && rawChannel !== '') {
    const parsed = Number(rawChannel)
    if (!Number.isSafeInteger(parsed) || parsed < 0) {
      throw new Error(`${path}.channel 必须是非负整数`)
    }
    channel = parsed
  }
  return {
    access_technology: accessTechnology,
    ...(stringValue(source, 'duplex_mode')
      ? { duplex_mode: stringValue(source, 'duplex_mode') }
      : {}),
    ...(stringValue(source, 'band') ? { band: stringValue(source, 'band') } : {}),
    ...(channel !== undefined ? { channel } : {}),
    ...(stringValue(source, 'channel_type')
      ? { channel_type: stringValue(source, 'channel_type') }
      : {}),
    ...(stringValue(source, 'source') ? { source: stringValue(source, 'source') } : {})
  }
}

function normalizePhone(value: unknown, contactId: string, index: number): ContactPhone {
  const source = objectValue(value, `contact.phones[${index}]`)
  return {
    id: stringValue(source, 'id') || `${contactId}-phone-${index + 1}`,
    label: stringValue(source, 'label'),
    number: requiredString(source, `contact.phones[${index}]`, 'original_number'),
    normalized_number: stringValue(source, 'canonical_e164') || undefined,
    region: stringValue(source, 'region') || undefined,
    primary: typeof source.primary === 'boolean' ? source.primary : index === 0
  }
}

export function parseContact(value: unknown): Contact {
  const source = objectValue(value, 'contact')
  const id = requiredString(source, 'contact', 'id')
  const rawPhones = Array.isArray(source.phones) ? source.phones : []
  return {
    id,
    display_name: requiredString(source, 'contact', 'display_name'),
    avatar: stringValue(source, 'avatar') || undefined,
    phones: rawPhones.map((phone, index) => normalizePhone(phone, id, index)),
    favorite: requiredBoolean(source, 'contact', 'favorite'),
    notes: stringValue(source, 'notes') || undefined,
    preferred_line_id: stringValue(source, 'preferred_line_id') || undefined,
    revision: Number.isFinite(Number(source.revision)) ? Number(source.revision) : undefined,
    created_at: optionalTimestamp(source, 'created_at'),
    updated_at: optionalTimestamp(source, 'updated_at')
  }
}

export function parseContacts(value: unknown): Page<Contact> {
  return parsePage(value, 'contacts', parseContact)
}

export function parseContactResponse(value: unknown): Contact {
  const source = objectValue(value, 'response')
  return parseContact(source.contact)
}

function deliveryStatusValue(source: JsonRecord, path: string, key: string): MessageDeliveryStatus {
  const value = stringValue(source, key)
  if (value !== '' && value !== 'submitted' && value !== 'delivered' && value !== 'failed') {
    throw new Error(`${path}.${key} 未知：${value}`)
  }
  return value
}

export function parseThread(value: unknown): MessageThread {
  const source = objectValue(value, 'thread')
  const peer = requiredString(source, 'thread', 'peer')
  const lastType = numberValue(source, 'last_type')
  return {
    key: requiredString(source, 'thread', 'key'),
    line_id: requiredString(source, 'thread', 'line_id'),
    peer,
    contact_id: stringValue(source, 'contact_id') || undefined,
    contact_name: stringValue(source, 'contact_name') || undefined,
    last_message_id: requiredString(source, 'thread', 'last_message_id'),
    last_timestamp: stringValue(source, 'last_timestamp'),
    last_content: stringValue(source, 'last_content') || undefined,
    last_type: lastType === 1 || lastType === 2 ? lastType : undefined,
    last_delivery_status: deliveryStatusValue(source, 'thread', 'last_delivery_status'),
    unread_count: Math.max(0, numberValue(source, 'unread_count')),
    first_unread_message_id: stringValue(source, 'first_unread_message_id') || undefined,
    marked_unread: requiredBoolean(source, 'thread', 'marked_unread'),
    favorite: requiredBoolean(source, 'thread', 'favorite')
  }
}

export function parseThreads(value: unknown): Page<MessageThread> {
  return parsePage(value, 'threads', parseThread)
}

function parseMessageLink(value: unknown): MessageLink {
  const path = 'message.links'
  const source = objectValue(value, path)
  return {
    text: requiredString(source, path, 'text'),
    url: requiredString(source, path, 'url'),
    host: requiredString(source, path, 'host')
  }
}

export function parseMessage(value: unknown): Message {
  const source = objectValue(value, 'message')
  const type = numberValue(source, 'type')
  if (type !== 1 && type !== 2) throw new Error(`message.type 未知：${type}`)
  return {
    id: requiredString(source, 'message', 'id'),
    request_id: stringValue(source, 'request_id') || undefined,
    line_id: requiredString(source, 'message', 'line_id'),
    peer: requiredString(source, 'message', 'peer'),
    direction: type === 1 ? 'incoming' : 'outgoing',
    content: stringValue(source, 'content'),
    code: stringValue(source, 'code') || undefined,
    links: Array.isArray(source.links) ? source.links.map(parseMessageLink) : undefined,
    timestamp: stringValue(source, 'timestamp'),
    type,
    status: numberValue(source, 'status'),
    delivery_status:
      deliveryStatusValue(source, 'message', 'delivery_status') || (type === 2 ? 'submitted' : '')
  }
}

export function parseMessages(value: unknown): Page<Message> {
  return parsePage(value, 'messages', parseMessage)
}

function parseMessageMatch(value: unknown): MessageMatch {
  const source = objectValue(value, 'message')
  const match = objectValue(source.match, 'message.match')
  // The spaces beside what was found belong to the text.
  const part = (key: string): string => String(match[key] ?? '')
  return {
    ...parseMessage(value),
    thread_key: requiredString(source, 'message', 'thread_key'),
    contact_name: stringValue(source, 'contact_name') || undefined,
    match: { before: part('before'), text: part('text'), after: part('after') }
  }
}

export function parseNumberDestination(value: unknown): NumberDestination {
  const source = objectValue(value, 'destination')
  const local = source.local === null ? null : objectValue(source.local, 'destination.local')
  return {
    country_iso: parseRequiredString(source, 'destination', 'country_iso', { allowEmpty: true }),
    calling_code: parseRequiredString(source, 'destination', 'calling_code', { allowEmpty: true }),
    local: local && {
      country_iso: requiredString(local, 'destination.local', 'country_iso'),
      calling_code: requiredString(local, 'destination.local', 'calling_code'),
      number: requiredString(local, 'destination.local', 'number')
    }
  }
}

export function parseMessageMatches(value: unknown): Page<MessageMatch> {
  return parsePage(value, 'messages', parseMessageMatch)
}

function directionValue(source: JsonRecord, path: string): CallDirection {
  const value = requiredString(source, path, 'direction')
  if (value !== 'incoming' && value !== 'outgoing') throw new Error(`${path}.direction 未知：${value}`)
  return value
}

export function parseCallRecord(value: unknown): CallRecord {
  const source = objectValue(value, 'call')
  return {
    ...parseCallFields(source),
    has_recordings: requiredBoolean(source, 'call', 'has_recordings')
  }
}

// A recording entry embeds its call without the call list's recording flag.
export function parseRecordingCall(value: unknown): RecordingCall {
  return parseCallFields(objectValue(value, 'call'))
}

function parseCallFields(source: JsonRecord): RecordingCall {
  return {
    id: requiredString(source, 'call', 'id'),
    line_id: requiredString(source, 'call', 'line_id'),
    direction: directionValue(source, 'call'),
    // A withheld caller ID is stored and returned as ''.
    remote_number: parseRequiredString(source, 'call', 'remote_number', {
      acceptNumber: true,
      allowEmpty: true
    }),
    display_name: stringValue(source, 'contact_name') || undefined,
    contact_id: stringValue(source, 'contact_id') || undefined,
    started_at: timestamp(source, 'call', 'started_at'),
    ended_at: optionalTimestamp(source, 'ended_at'),
    duration_seconds: Math.max(0, numberValue(source, 'duration_seconds')),
    missed: source.missed === true,
    do_not_disturb: source.do_not_disturb === true,
    read: source.read === true,
    favorite: source.favorite === true,
    failure_reason: stringValue(source, 'failure_code') || undefined
  }
}

export function parseCalls(value: unknown): Page<CallRecord> {
  return parsePage(value, 'calls', parseCallRecord)
}

function parseSIM(value: unknown): DeviceSIM {
  const source = objectValue(value, 'device.sim')
  return {
    iccid: stringValue(source, 'iccid'),
    imsi: stringValue(source, 'imsi'),
    phone_number: stringValue(source, 'phone_number'),
    operator: stringValue(source, 'operator'),
    home_operator_code: stringValue(source, 'home_operator_code'),
    home_operator_name: stringValue(source, 'home_operator_name'),
    home_country_iso: stringValue(source, 'home_country_iso'),
    serving_operator_code: stringValue(source, 'serving_operator_code'),
    serving_operator_name: stringValue(source, 'serving_operator_name'),
    serving_country_iso: stringValue(source, 'serving_country_iso'),
    registration_state_known: source.registration_state_known === true,
    registration_state_code: numberValue(source, 'registration_state_code'),
    registration_state: stringValue(source, 'registration_state'),
    roaming: source.roaming === true,
    current_imei: stringValue(source, 'current_imei'),
    reg_status: numberValue(source, 'reg_status'),
    reg_status_text: stringValue(source, 'reg_status_text'),
    lac: stringValue(source, 'lac'),
    cell_id: stringValue(source, 'cell_id'),
    apn: stringValue(source, 'apn'),
    ims_status: numberValue(source, 'ims_status'),
    last_seen: stringValue(source, 'last_seen')
  }
}

export function parseDevice(value: unknown): Device {
  const source = objectValue(value, 'device')
  return {
    imei: requiredString(source, 'device', 'imei'),
    endpoint_id: stringValue(source, 'endpoint_id'),
    name: stringValue(source, 'name'),
    model: stringValue(source, 'model'),
    firmware: stringValue(source, 'firmware'),
    port: stringValue(source, 'port'),
    public_ip: stringValue(source, 'public_ip'),
    private_ip: stringValue(source, 'private_ip'),
    public_ipv6: stringValue(source, 'public_ipv6'),
    private_ipv6: stringValue(source, 'private_ipv6'),
    state: stringValue(source, 'state') || undefined,
    current_iccid: stringValue(source, 'current_iccid'),
    sim_inserted: source.sim_inserted === true,
    signal_quality: nullableNumber(source, 'signal_quality'),
    signal_dbm: nullableNumber(source, 'signal_dbm', true),
    signal_rsrq: nullableNumber(source, 'signal_rsrq', true),
    signal_rsrp: nullableNumber(source, 'signal_rsrp', true),
    last_seen: optionalTimestamp(source, 'last_seen'),
    present: source.present === true,
    sim: source.sim ? parseSIM(source.sim) : undefined,
    capabilities: parseCommunicationCapabilities(source.capabilities, 'device.capabilities')
  }
}

export function parseDevices(value: unknown): Device[] {
  return listValue(value, 'devices').map(parseDevice)
}

export function parseDeviceResponse(value: unknown): Device {
  const source = objectValue(value, 'device_response')
  return parseDevice(source.device)
}

export function parseLine(value: unknown): LineSummary {
  const source = objectValue(value, 'line')
  const rawAccessTechnologies = nullableNumber(source, 'access_technologies')
  const rawFailureReasonCode = nullableNumber(source, 'failure_reason_code')
  const rawSignalSNR = nullableNumber(source, 'signal_snr', true)
  const rawLineColor = stringValue(source, 'line_color')
  const line: LineSummary = {
    id: requiredString(source, 'line', 'id'),
    iccid: stringValue(source, 'iccid'),
    imsi: stringValue(source, 'imsi'),
    phone_number: stringValue(source, 'phone_number'),
    operator: stringValue(source, 'operator'),
    home_operator_code: stringValue(source, 'home_operator_code'),
    home_operator_name: stringValue(source, 'home_operator_name'),
    home_country_iso: stringValue(source, 'home_country_iso'),
    serving_operator_code: stringValue(source, 'serving_operator_code'),
    serving_operator_name: stringValue(source, 'serving_operator_name'),
    serving_country_iso: stringValue(source, 'serving_country_iso'),
    registration_state_known: source.registration_state_known === true,
    registration_state_code: numberValue(source, 'registration_state_code'),
    registration_state: stringValue(source, 'registration_state'),
    roaming: source.roaming === true,
    emergency_only: source.emergency_only === true,
    device_imei: stringValue(source, 'device_imei'),
    device_name: stringValue(source, 'device_name'),
    line_label: stringValue(source, 'line_label'),
    line_color: isLineColorPresetID(rawLineColor) ? rawLineColor : '',
    model: stringValue(source, 'model') || undefined,
    firmware: stringValue(source, 'firmware') || undefined,
    hardware_revision: stringValue(source, 'hardware_revision') || undefined,
    primary_port: stringValue(source, 'primary_port') || undefined,
    ports: parseModemPorts(source.ports, 'line.ports'),
    access_technologies:
      rawAccessTechnologies != null && rawAccessTechnologies > 0
        ? rawAccessTechnologies
        : undefined,
    serving_radio: parseServingRadio(source.serving_radio, 'line.serving_radio'),
    state: stringValue(source, 'state') || undefined,
    failure_reason: stringValue(source, 'failure_reason') || undefined,
    failure_reason_code:
      rawFailureReasonCode != null && rawFailureReasonCode > 0
        ? rawFailureReasonCode
        : undefined,
    radio_desired_enabled: requiredBoolean(source, 'line', 'radio_desired_enabled'),
    radio_desired_enabled_known: requiredBoolean(
      source,
      'line',
      'radio_desired_enabled_known'
    ),
    signal_quality: nullableNumber(source, 'signal_quality') ?? undefined,
    signal_snr: rawSignalSNR ?? undefined,
    capabilities: parseCommunicationCapabilities(source.capabilities, 'line.capabilities')
  }
  return line
}

export function parseLineResponse(value: unknown): LineSummary {
  const source = objectValue(value, 'line_response')
  return parseLine(source.line ?? source)
}

export function parseRuntimeCapabilities(
  value: unknown,
  path = 'capabilities'
): BootstrapResponse['capabilities'] {
  const capabilities = objectValue(value, path)
  const booleanKeys = [
    'agent_connected',
    'dial',
    'message',
    'wss_audio',
    'device_control',
    'volte_control',
    'vowifi_control'
  ] as const
  for (const key of booleanKeys) {
    if (typeof capabilities[key] !== 'boolean') {
      throw new Error(`${path}.${key} 必须是布尔值`)
    }
  }
  const reasons =
    capabilities.unavailable_reasons && typeof capabilities.unavailable_reasons === 'object'
      ? (capabilities.unavailable_reasons as JsonRecord)
      : {}
  return {
    agent_connected: capabilities.agent_connected as boolean,
    dial: capabilities.dial as boolean,
    message: capabilities.message as boolean,
    wss_audio: capabilities.wss_audio as boolean,
    device_control: capabilities.device_control as boolean,
    volte_control: capabilities.volte_control as boolean,
    vowifi_control: capabilities.vowifi_control as boolean,
    unavailable_reasons: {
      dial: stringValue(reasons, 'dial') || undefined,
      message: stringValue(reasons, 'message') || undefined
    }
  }
}

export function parseBootstrap(value: unknown): BootstrapResponse {
  const source = objectValue(value, 'bootstrap')
  const capabilities = parseRuntimeCapabilities(
    source.capabilities,
    'bootstrap.capabilities'
  )
  const lines = Array.isArray(source.lines) ? source.lines.map(parseLine) : []
  const lineCatalog = Array.isArray(source.line_catalog)
    ? source.line_catalog.map(parseLine)
    : lines
  const lineSettings = objectValue(source.line_settings, 'bootstrap.line_settings')
  const lineSettingsRevision = numberValue(lineSettings, 'revision')
  if (!Number.isSafeInteger(lineSettingsRevision) || lineSettingsRevision < 1) {
    throw new Error('bootstrap.line_settings.revision 必须是正整数')
  }
  const systemSettings = objectValue(source.system_settings, 'bootstrap.system_settings')
  const language = stringValue(systemSettings, 'language')
  if (
    language !== 'auto' &&
    language !== 'zh-CN' &&
    language !== 'zh-TW' &&
    language !== 'en-US' &&
    language !== 'ja-JP' &&
    language !== 'vi-VN' &&
    language !== 'es-ES' &&
    language !== 'de-DE' &&
    language !== 'fr-FR' &&
    language !== 'pt-BR'
  ) {
    throw new Error('bootstrap.system_settings.language is not supported')
  }
  const systemSettingsRevision = numberValue(systemSettings, 'revision')
  if (!Number.isSafeInteger(systemSettingsRevision) || systemSettingsRevision < 1) {
    throw new Error('bootstrap.system_settings.revision must be a positive integer')
  }
  return {
    capabilities,
    lines,
    line_catalog: lineCatalog,
    line_settings: {
      default_line_id: stringValue(lineSettings, 'default_line_id'),
      revision: lineSettingsRevision
    },
    system_settings: {
      language: language as SystemLanguage,
      revision: systemSettingsRevision
    }
  }
}
