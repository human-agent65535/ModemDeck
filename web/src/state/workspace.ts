import { computed, reactive, type Ref } from 'vue'
import { gateway } from '../api/client'
import type {
  BootstrapResponse,
  CallFilter,
  CallRecord,
  CommunicationCapabilityName,
  Contact,
  ContactIndexEntry,
  ContactIndexPhone,
  ContactInput,
  ContactPhone,
  CreateDeviceInput,
  Device,
  IncomingMessageEvent,
  LineSummary,
  Message,
  MessageReadInput,
  MessageReadThroughInput,
  MessageThread,
  Page,
  Resource,
  RenameDeviceInput,
  RuntimeCommunicationState,
  SendMessageInput,
  TelegramUnit,
  TelegramUnitInput,
  UnreadSummary,
  UpdateLineLabelInput
} from '../api/types'
import { ApiError } from '../api/types'
import { translate } from '../i18n'
import { errorResourceStatus, LocalizedError, userErrorMessage } from '../utils/errorMessage'
import { formatPhoneNumber } from '../utils/format'
import { playOutgoingMessageSound } from './browserSounds'
import { contactNumberIdentity, defaultContactPhoneRegion, isContactPhoneCandidate } from '../utils/communicationAddress'
import { compactPhoneSyntax, lineTagFallback, normalizedPhoneIdentity } from '../utils/lineIdentity'
import {
  acceptPage,
  acceptReloadedPages,
  loadNextPage as loadNextPageFrom,
  PAGE,
  paginationState,
  reloadPages,
  resetPagination,
  type PaginationState
} from './pagination'

function resource<T>(data: T): Resource<T> {
  return reactive({ status: 'idle', data, error: '' }) as Resource<T>
}

function errorText(error: unknown): string {
  return userErrorMessage(error, translate('runtime.requestFailed'))
}

let workspaceGeneration = 0

async function load<T>(target: Resource<T>, loader: () => Promise<T>): Promise<T | null> {
  const generation = workspaceGeneration
  target.status = 'loading'
  target.error = ''
  try {
    const data = await loader()
    if (generation !== workspaceGeneration) return null
    target.data = data
    target.status = 'ready'
    return data
  } catch (error) {
    if (generation !== workspaceGeneration) return null
    target.status = errorResourceStatus(error)
    target.error = errorText(error)
    return null
  }
}

export const bootstrapResource = resource<BootstrapResponse | null>(null)
export const contactsResource = resource<Contact[]>([])
export const contactIndexResource = resource<ContactIndexEntry[]>([])
export const searchableContactIndex = computed(() =>
  contactIndexResource.status === 'ready' ? contactIndexResource.data : []
)
const contactsByID = computed(() => new Map(contactIndexResource.data.map(contact => [contact.id, contact])))
export const threadsResource = resource<MessageThread[]>([])
export const callsResource = resource<CallRecord[]>([])
export const unreadSummaryResource = resource<UnreadSummary | null>(null)
export const devicesResource = resource<Device[]>([])
export const telegramResource = resource<TelegramUnit[]>([])
export const messageResources = reactive<Record<string, Resource<Message[]>>>({})
export const contactsPagination = reactive(paginationState())
export const threadsPagination = reactive(paginationState())
export const callsPagination = reactive(paginationState())
export const messagePaginationStates = reactive<Record<string, PaginationState>>({})
export const threadReadErrors = reactive<Record<string, string>>({})
export const recentIncomingMessageIDs = reactive<Record<string, boolean>>({})
export const recentIncomingThreadKeys = reactive<Record<string, boolean>>({})
export const contactEditingAvailable = gateway.interactions.contacts

let threadsLoad: Promise<MessageThread[] | null> | undefined
let bootstrapLoad: Promise<BootstrapResponse | null> | undefined
let contactsLoad: Promise<Contact[] | null> | undefined
let contactIndexLoad: Promise<ContactIndexEntry[] | null> | undefined
let contactIndexRefreshHolds = 0
let contactIndexRefreshPending = false
const contactDetails = reactive(new Map<string, Resource<Contact | null>>())
const contactDetailLoads = new Map<string, Promise<Contact | null>>()
// How many places show the details of a contact now.
const shownContacts = new Map<string, number>()
const KEPT_CONTACT_DETAILS = 100
let devicesLoad: Promise<Device[] | null> | undefined
let telegramLoad: Promise<TelegramUnit[] | null> | undefined
let threadsRefresh: Promise<MessageThread[] | null> | undefined
let contactsRefresh: Promise<Contact[] | null> | undefined
let bootstrapRefresh: Promise<BootstrapResponse | null> | undefined
let devicesRefresh: Promise<Device[] | null> | undefined
let callsRefreshRequest: Promise<CallRecord[] | null> | undefined
let missedCallsReadRequest: Promise<void> | undefined
let unreadSummaryRequests = 0
const messageLoads = new Map<string, { through: string; operation: Promise<Message[] | null> }>()
const messageRefreshes = new Map<string, Promise<Message[] | null>>()
/** The message that each conversation was last opened at, or '' for its end. */
const messageTargets = new Map<string, string>()
const arrivalTimers = new Map<string, ReturnType<typeof setTimeout>>()
const pendingIncomingThreadMessageIDs = new Map<string, string>()
const pendingIncomingMessageIDs = new Map<string, Set<string>>()
let callsQueryFilter: CallFilter = 'all'

async function loadFirstPage<T>(
  target: Resource<T[]>,
  pagination: PaginationState,
  loader: () => Promise<Page<T>>
): Promise<T[] | null> {
  resetPagination(pagination)
  const generation = workspaceGeneration
  const pageGeneration = pagination.generation
  target.status = 'loading'
  target.error = ''
  try {
    const page = await loader()
    if (
      generation !== workspaceGeneration ||
      pageGeneration !== pagination.generation
    ) return null
    target.data = page.items
    target.status = 'ready'
    acceptPage(pagination, page.meta)
    return target.data
  } catch (error) {
    if (
      generation !== workspaceGeneration ||
      pageGeneration !== pagination.generation
    ) return null
    target.status = errorResourceStatus(error)
    target.error = errorText(error)
    pagination.error = target.error
    return null
  }
}

function refreshPages<T>(
  target: Resource<T[]>,
  pagination: PaginationState,
  loader: (query: { cursor?: string; limit?: number }) => Promise<Page<T>>
): Promise<T[] | null> {
  return refreshLoaded(target, pagination, () => reloadPages(target.data.length, loader))
}

async function refreshLoaded<T>(
  target: Resource<T[]>,
  pagination: PaginationState,
  reload: () => Promise<Page<T>>
): Promise<T[] | null> {
  const generation = workspaceGeneration
  const pageGeneration = pagination.generation
  try {
    const page = await reload()
    if (
      generation !== workspaceGeneration ||
      pageGeneration !== pagination.generation
    ) return null
    target.data = page.items
    acceptReloadedPages(pagination, page.meta)
    target.status = 'ready'
    target.error = ''
    return target.data
  } catch (error) {
    if (
      generation !== workspaceGeneration ||
      pageGeneration !== pagination.generation
    ) return null
    target.error = errorText(error)
    if (target.status === 'idle') target.status = errorResourceStatus(error)
    return null
  }
}

function loadNextPage<T>(
  target: Resource<T[]>,
  pagination: PaginationState,
  loader: (cursor: string) => Promise<Page<T>>,
  restart: () => Promise<Page<T>>,
  identity: (item: T) => string,
  prepend = false
): Promise<T[] | null> {
  return loadNextPageFrom({
    target,
    pagination,
    generation: () => workspaceGeneration,
    loader,
    restart: () => loadFirstPage(target, pagination, restart),
    identity,
    errorMessage: errorText,
    prepend
  })
}

export function createMessageReadCoordinator(
  request: (input: MessageReadThroughInput) => Promise<void>
): (input: MessageReadThroughInput) => Promise<void> {
  type PendingRead = {
    dirty: boolean
    input: MessageReadThroughInput
    operation: Promise<void>
  }
  const requests = new Map<string, PendingRead>()
  return input => {
    const key = `${input.line_id.trim()}\u0000${input.peer.trim()}`
    const pending = requests.get(key)
    if (pending) {
      pending.input = input
      pending.dirty = true
      return pending.operation
    }
    const entry = {
      dirty: false,
      input,
      operation: Promise.resolve()
    } satisfies PendingRead
    entry.operation = (async () => {
      do {
        const nextInput = entry.input
        entry.dirty = false
        await request(nextInput)
      } while (entry.dirty)
    })().finally(() => {
      if (requests.get(key) === entry) requests.delete(key)
    })
    requests.set(key, entry)
    return entry.operation
  }
}

const requestThreadRead = createMessageReadCoordinator(input => gateway.markThreadRead(input))

export function capabilityReason(capability: 'dial' | 'message'): string {
  const bootstrap = bootstrapResource.data
  if (!bootstrap) return translate('runtime.capabilityNotLoaded')
  const available = bootstrap.capabilities[capability]
  if (!available) {
    // The server's own reason is debug text. What the person can act on is whether the
    // host service is unreachable or this line simply lacks the capability.
    return translate(
      bootstrap.capabilities.agent_connected
        ? 'runtime.hostCapabilityMissing'
        : 'runtime.hostServiceUnavailable'
    )
  }
  if (
    capability === 'dial' &&
    (!bootstrap.capabilities.wss_audio ||
      !bootstrap.lines.some(lineCanPlaceVoiceCall))
  ) {
    return translate(
      bootstrap.lines.some(lineHasCallControl)
        ? 'runtime.callControlOnly'
        : 'runtime.voiceCallingUnavailable'
    )
  }
  if (!gateway.interactions[capability]) return translate('runtime.controlUnavailable')
  return ''
}

export function lineKey(line: LineSummary): string {
  return line.id.trim()
}

export function lineLabel(line: LineSummary): string {
  const explicit = line.line_label.trim()
  if (explicit) return explicit

  const moduleName = line.device_name.trim() || line.model?.trim()
  if (moduleName) return moduleName

  const identifier = (line.iccid || line.id || line.device_imei).trim()
  return identifier
    ? translate('runtime.lineSuffix', { suffix: identifier.slice(-4) })
    : translate('runtime.unnamedLine')
}

/** Names a line by its ID, which itself means nothing to a person. */
export function lineName(key: string): string {
  const line = lineForKey(key)
  return line ? lineLabel(line) : lineFallbackFor(key)
}

export function lineForKey(key: string): LineSummary | undefined {
  const bootstrap = bootstrapResource.data
  const normalizedKey = key.trim()
  if (!normalizedKey) return undefined
  return (
    bootstrap?.lines.find(line => lineKey(line) === normalizedKey) ||
    bootstrap?.line_catalog.find(line => lineKey(line) === normalizedKey)
  )
}

// Exact match within the given list: the key is not trimmed and nothing else is searched.
export function lineWithKey(lines: LineSummary[], key: string): LineSummary | undefined {
  return lines.find(line => lineKey(line) === key)
}

// A line filter falls back to every line once its line is no longer in `lines`.
export function resetMissingLineFilter(filterKey: Ref<string>, lines: LineSummary[]): void {
  if (filterKey.value !== 'all' && !lineWithKey(lines, filterKey.value)) filterKey.value = 'all'
}

// Only lines attached now. Unlike lineForKey it neither trims the key nor falls back to
// the catalog of retired lines, so a record on a retired line resolves to nothing here.
export function attachedLineForKey(key: string): LineSummary | undefined {
  return lineWithKey(bootstrapResource.data?.lines || [], key)
}

export const defaultLineID = computed(
  () => bootstrapResource.data?.line_settings.default_line_id || ''
)

// LineTag fallback text for the line a call, thread or recording was recorded on.
export function lineFallbackFor(lineID: string): string {
  return lineTagFallback(
    lineForKey(lineID),
    bootstrapResource.data?.lines || [],
    defaultLineID.value,
    lineID
  )
}

export function resolveCommunicationTarget(
  capability: CommunicationCapabilityName,
  options: {
    contextKey?: string
    preferredLineID?: string
    sourceLineID?: string
    availableLines?: readonly LineSummary[]
    number: string
  }
): { line: LineSummary | undefined; number: string } {
  const lines = options.availableLines ?? bootstrapResource.data?.lines ?? []
  const supported = (line: LineSummary | undefined) =>
    line && lineSupports(line, capability) !== false ? line : undefined
  const byID = (id?: string) =>
    supported(id ? lines.find(line => lineKey(line) === id.trim()) : undefined)

  const explicitlyPreferredLine = byID(options.preferredLineID)
  if (explicitlyPreferredLine) return { line: explicitlyPreferredLine, number: options.number }

  const inputLine = byID(options.sourceLineID)
  const contextLine = byID(options.contextKey)
  if (contextLine && (!inputLine || inputLine === contextLine)) {
    return { line: contextLine, number: options.number }
  }

  const sourceLine = inputLine ??
    byID(bootstrapResource.data?.line_settings.default_line_id) ??
    options.availableLines?.[0]
  const identity = contactNumberIdentity(options.number, sourceLine?.home_country_iso ?? '')
  const preferredLine = byID(indexedPhones.value.owners.get(identity)?.preferred_line_id)
  // Keep the identity used for the match when the destination line has another country.
  if (preferredLine) return { line: preferredLine, number: identity }
  return { line: sourceLine, number: options.number }
}

export function lineSupports(
  line: LineSummary | undefined,
  capability: CommunicationCapabilityName
): boolean | null {
  const value = line?.capabilities?.[capability]
  return typeof value === 'boolean' ? value : null
}

export function lineHasCallControl(line: LineSummary | undefined): boolean {
  return (
    lineSupports(line, 'dial') === true ||
    line?.capabilities?.answer === true ||
    line?.capabilities?.reject === true ||
    line?.capabilities?.hangup === true
  )
}

export function lineCanPlaceVoiceCall(line: LineSummary | undefined): boolean {
  return (
    lineSupports(line, 'dial') === true &&
    lineSupports(line, 'media') === true
  )
}

export function displayModuleLines(lines: LineSummary[], devices: Device[]): LineSummary[] {
  const result = lines.slice()
  const boundIMEIs = new Set(
    lines.map(line => line.device_imei.trim()).filter(identifier => Boolean(identifier))
  )
  for (const device of devices) {
    const imei = device.imei.trim()
    if (!imei || boundIMEIs.has(imei)) continue
    const sim = device.sim
    result.push({
      id: `module_${imei}`,
      iccid: device.sim_inserted ? device.current_iccid : '',
      imsi: device.sim_inserted ? sim?.imsi || '' : '',
      phone_number: device.sim_inserted ? sim?.phone_number || '' : '',
      operator: device.sim_inserted ? sim?.operator || '' : '',
      home_operator_code: device.sim_inserted ? sim?.home_operator_code || '' : '',
      home_operator_name: device.sim_inserted ? sim?.home_operator_name || '' : '',
      home_country_iso: device.sim_inserted ? sim?.home_country_iso || '' : '',
      serving_operator_code: device.sim_inserted ? sim?.serving_operator_code || '' : '',
      serving_operator_name: device.sim_inserted ? sim?.serving_operator_name || '' : '',
      serving_country_iso: device.sim_inserted ? sim?.serving_country_iso || '' : '',
      registration_state_known:
        device.sim_inserted && sim?.registration_state_known === true,
      registration_state_code: device.sim_inserted ? sim?.registration_state_code || 0 : 0,
      registration_state: device.sim_inserted ? sim?.registration_state || '' : '',
      roaming: device.sim_inserted && sim?.roaming === true,
      emergency_only: false,
      device_imei: imei,
      device_name: device.name,
      line_label: '',
      line_color: '',
      model: device.model || undefined,
      firmware: device.firmware || undefined,
      primary_port: device.port || undefined,
      state: !device.present
        ? 'disconnected'
        : device.sim_inserted
          ? device.state || 'unknown'
          : 'sim-missing',
      radio_desired_enabled: false,
      radio_desired_enabled_known: false,
      signal_quality: device.present ? device.signal_quality ?? undefined : undefined,
      capabilities: { modem: device.present },
      module_only: true
    })
  }
  return result
}

export function presentModuleLines(lines: LineSummary[], devices: Device[]): LineSummary[] {
  const devicesByIMEI = new Map(
    devices
      .map(device => [device.imei.trim(), device] as const)
      .filter(([imei]) => Boolean(imei))
  )
  const seen = new Set<string>()

  return displayModuleLines(lines, devices).filter(line => {
    const imei = line.device_imei.trim()
    const device = imei ? devicesByIMEI.get(imei) : undefined
    if (device?.present === false) return false
    if (line.module_only && device?.present !== true) return false

    const identity = imei ? `imei:${imei}` : `line:${lineKey(line)}`
    if (seen.has(identity)) return false
    seen.add(identity)
    return true
  })
}

export function deviceName(id: string): string {
  const device = devicesResource.data.find(item => item.imei === id)
  return device?.name || device?.model || id
}

const indexedPhones = computed(() => {
  const owners = new Map<string, ContactIndexEntry | undefined>()
  const saved = new Set<string>()
  for (const contact of contactIndexResource.data) {
    for (const phone of contact.phones) {
      const original = compactPhoneSyntax(phone.number)
      if (original) saved.add(original)
      const identity = contactPhoneIdentity(phone)
      if (!identity) continue
      saved.add(identity)
      if (!owners.has(identity)) owners.set(identity, contact)
      else if (owners.get(identity)?.id !== contact.id) owners.set(identity, undefined)
    }
  }
  return { owners, saved }
})

export function contactIndexEntry(id: string): ContactIndexEntry | undefined {
  return contactsByID.value.get(id)
}

export function contactPhoneRegion(lineID?: string): string {
  const bootstrap = bootstrapResource.data
  if (!bootstrap) return ''
  const line = lineID ? lineForKey(lineID) : undefined
  return defaultContactPhoneRegion(line ? [line] : [], lineID) ||
    defaultContactPhoneRegion(bootstrap.lines, defaultLineID.value)
}

export function contactForNumber(number: string, region = ''): ContactIndexEntry | undefined {
  return indexedPhones.value.owners.get(contactNumberIdentity(number, region))
}

export function contactIDForRecord(number: string, lineID?: string, recordedID?: string): string | undefined {
  if (!isContactPhoneCandidate(number)) return undefined
  if (contactIndexResource.status !== 'ready') return recordedID
  return contactForNumber(number, contactPhoneRegion(lineID))?.id
}

export function isSavedContactNumber(number: string, region = ''): boolean {
  const canonical = contactNumberIdentity(number, region)
  if (canonical) return indexedPhones.value.owners.has(canonical)
  return !region && indexedPhones.value.saved.has(compactPhoneSyntax(number))
}

export function contactPhoneForNumber(number: string, region = ''): ContactIndexPhone | undefined {
  const identity = contactNumberIdentity(number, region)
  const contact = indexedPhones.value.owners.get(identity)
  if (!contact) return undefined
  return contact.phones.find(phone => contactPhoneIdentity(phone) === identity)
}

export function displayPhoneNumber(number: string, lineReference = ''): string {
  const contactNumber = contactPhoneForNumber(number, contactPhoneRegion(lineReference))?.number.trim()
  if (contactNumber) return contactNumber
  return formatPhoneNumber(number, lineForKey(lineReference)?.home_country_iso)
}

/** `record` is the name carried on the call or thread; `contact` is the saved contact's. */
export type PeerNameSource = 'record' | 'contact'

// The name the user saved for a number wins over the name carried on a call or
// thread, on every page and in notifications.
export const CONTACT_NAME_FIRST: readonly PeerNameSource[] = ['contact', 'record']

export type CommunicationPeer = {
  number: string
  lineID: string
  recordName?: string
}

/** The other party of a call or thread: the first name in `sources`, else the number. */
export function communicationPeerName(
  peer: CommunicationPeer,
  sources: readonly PeerNameSource[]
): string {
  for (const source of sources) {
    const name =
      source === 'record' ? peer.recordName : contactForNumber(peer.number, contactPhoneRegion(peer.lineID))?.display_name
    if (name) return name
  }
  return displayPhoneNumber(peer.number, peer.lineID) || translate('calls.unknownNumber')
}

function contactPhoneIdentity(phone: Pick<ContactPhone, 'number' | 'normalized_number'>): string {
  const canonical = normalizedPhoneIdentity(phone.normalized_number)
  if (canonical.startsWith('+')) return canonical
  const explicitNumber = normalizedPhoneIdentity(phone.number)
  return explicitNumber.startsWith('+') ? explicitNumber : ''
}

export function loadBootstrap(force = false): Promise<BootstrapResponse | null> {
  if (!force && bootstrapResource.status === 'ready') return Promise.resolve(bootstrapResource.data)
  if (bootstrapLoad) return bootstrapLoad
  bootstrapLoad = load(bootstrapResource, () => gateway.getBootstrap()).finally(() => {
    bootstrapLoad = undefined
  })
  return bootstrapLoad
}

/** Like loadBootstrap, but what is there, data or failure, stays until the answer. */
export function refreshBootstrap(): Promise<BootstrapResponse | null> {
  bootstrapRefresh ??= refreshResource(bootstrapResource, () => gateway.getBootstrap()).finally(() => {
    bootstrapRefresh = undefined
  })
  return bootstrapRefresh
}

export function acceptRuntimeCommunicationState(
  state: RuntimeCommunicationState
): void {
  const bootstrap = bootstrapResource.data
  if (bootstrap) {
    bootstrap.capabilities = state.capabilities
    bootstrap.lines = state.lines
    bootstrap.line_catalog = state.line_catalog
    bootstrapResource.status = 'ready'
    bootstrapResource.error = ''
  }
  if (state.devices) {
    devicesResource.data = state.devices
    devicesResource.status = 'ready'
    devicesResource.error = ''
  }
}

export function loadContacts(force = false): Promise<Contact[] | null> {
  if (!force && contactsResource.status === 'ready') return Promise.resolve(contactsResource.data)
  if (contactsLoad) return contactsLoad
  contactsLoad = loadFirstPage(contactsResource, contactsPagination, () =>
    gateway.listContacts()
  ).finally(() => {
    contactsLoad = undefined
  })
  return contactsLoad
}

export function loadContactIndex(): Promise<ContactIndexEntry[] | null> {
  if (contactIndexResource.status === 'ready') return Promise.resolve(contactIndexResource.data)
  if (contactIndexLoad) return contactIndexLoad
  return refreshContactIndex()
}

function acceptContactIndex(data: ContactIndexEntry[]): void {
  const previous = contactIndexResource.data
  const previousByID = contactsByID.value
  const entries = data.map(entry => {
    const old = previousByID.get(entry.id)
    return old && sameContactVersion(old, entry) ? old : entry
  })
  if (entries.length !== previous.length || entries.some((entry, index) => entry !== previous[index])) {
    contactIndexResource.data = entries
  }
  for (const [id, target] of contactDetails) {
    const entry = contactsByID.value.get(id)
    if (target.data && (!entry || !sameContactVersion(target.data, entry))) {
      target.data = null
      if (!contactDetailLoads.has(id)) target.status = 'idle'
    } else if (entry && (target.status === 'error' || target.status === 'forbidden')) {
      const old = previousByID.get(id)
      if (old && old !== entry) target.status = 'idle'
    }
  }
}

export function contactMatchesIndex(contact: Contact): boolean {
  if (contactIndexResource.status !== 'ready') return true
  const entry = contactsByID.value.get(contact.id)
  return Boolean(entry && sameContactVersion(contact, entry))
}

function sameContactVersion(previous: ContactIndexEntry | Contact, next: ContactIndexEntry): boolean {
  return previous.id === next.id &&
    previous.revision === next.revision &&
    (previous.preferred_line_id ?? '') === next.preferred_line_id
}

export function refreshContactIndex(): Promise<ContactIndexEntry[] | null> {
  if (contactIndexResource.status !== 'ready') {
    contactIndexResource.status = 'loading'
    contactIndexResource.error = ''
  }
  if (contactIndexRefreshHolds) {
    contactIndexRefreshPending = true
    return contactIndexLoad ?? Promise.resolve(null)
  }
  const generation = workspaceGeneration
  // Serialize reads so a previous response cannot replace a newer snapshot.
  const previous = contactIndexLoad
  const operation = Promise.resolve(previous).then(async () => {
    if (contactIndexLoad !== operation || contactIndexRefreshPending) return null
    try {
      const data = await gateway.listContactIndex()
      if (generation !== workspaceGeneration) return null
      acceptContactIndex(data)
      contactIndexResource.status = 'ready'
      contactIndexResource.error = ''
      return contactIndexResource.data
    } catch (error) {
      if (generation !== workspaceGeneration || contactIndexResource.status === 'ready') return null
      contactIndexResource.status = errorResourceStatus(error)
      contactIndexResource.error = userErrorMessage(error, translate('contacts.loadFailed'))
      return null
    }
  }).finally(() => {
    if (contactIndexLoad === operation) contactIndexLoad = undefined
  })
  contactIndexLoad = operation
  return operation
}

export async function deferContactIndexRefresh<T>(mutate: () => Promise<T>): Promise<T> {
  const generation = workspaceGeneration
  contactIndexRefreshHolds += 1
  try {
    return await mutate()
  } finally {
    if (generation === workspaceGeneration) {
      contactIndexRefreshHolds -= 1
      if (contactIndexRefreshHolds === 0 && contactIndexRefreshPending) {
        contactIndexRefreshPending = false
        void refreshContactIndex()
      }
    }
  }
}

export function contactDetailResource(id: string | undefined): Resource<Contact | null> | undefined {
  return id ? contactDetails.get(id) : undefined
}

export function holdContactDetails(id: string): () => void {
  shownContacts.set(id, (shownContacts.get(id) ?? 0) + 1)
  return () => {
    const others = (shownContacts.get(id) ?? 1) - 1
    if (others) shownContacts.set(id, others)
    else shownContacts.delete(id)
  }
}

// Details carry avatars, so the oldest ones that nothing shows make room for new ones.
function storeContactDetails(id: string, details: Resource<Contact | null>): void {
  contactDetails.set(id, details)
  if (contactDetails.size <= KEPT_CONTACT_DETAILS) return
  for (const oldest of contactDetails.keys()) {
    if (oldest === id || shownContacts.has(oldest)) continue
    contactDetails.delete(oldest)
    contactDetailLoads.delete(oldest)
    return
  }
}

export function loadContactDetails(id: string, force = false): Promise<Contact | null> {
  const pending = contactDetailLoads.get(id)
  if (pending) return pending
  const target = contactDetails.get(id) ?? resource<Contact | null>(null)
  if (!force && target.status === 'ready' && target.data && contactMatchesIndex(target.data)) {
    return Promise.resolve(target.data)
  }
  storeContactDetails(id, target)
  target.status = 'loading'
  target.error = ''
  const current = () => contactDetails.get(id) === target
  const operation = (async () => {
    try {
      let contact = await gateway.getContact(id)
      if (!current()) return null
      if (!contactMatchesIndex(contact)) {
        await (contactIndexLoad ?? refreshContactIndex())
        if (!current()) return null
        contact = await gateway.getContact(id)
      }
      if (!current()) return null
      if (!contactMatchesIndex(contact)) throw new LocalizedError(translate('contacts.loadFailed'))
      target.data = contact
      target.status = 'ready'
      return contact
    } catch (error) {
      if (!current()) return null
      target.status = errorResourceStatus(error)
      target.error = errorText(error)
      return null
    }
  })().finally(() => {
    if (contactDetailLoads.get(id) === operation) contactDetailLoads.delete(id)
  })
  contactDetailLoads.set(id, operation)
  return operation
}

// Transfers need an authoritative full collection without replacing the
// interactive list's current page or selection.
export async function fetchAllContacts(): Promise<Contact[]> {
  const generation = workspaceGeneration
  const contacts = new Map<string, Contact>()
  const cursors = new Set<string>()
  let cursor: string | undefined
  do {
    const page = await gateway.listContacts({ limit: 100, ...(cursor ? { cursor } : {}) })
    if (generation !== workspaceGeneration) throw new LocalizedError(translate('auth.sessionExpired'))
    for (const contact of page.items) contacts.set(contact.id, contact)
    if (!page.meta.has_more) return Array.from(contacts.values())
    cursor = page.meta.next_cursor
    if (!cursor || cursors.has(cursor)) throw new LocalizedError(translate('runtime.requestFailed'))
    cursors.add(cursor)
  } while (cursor)
  return Array.from(contacts.values())
}

export function loadMoreContacts(): Promise<Contact[] | null> {
  return loadNextPage(
    contactsResource,
    contactsPagination,
    cursor => gateway.listContacts({ cursor }),
    () => gateway.listContacts(),
    contact => contact.id
  )
}

export function refreshContacts(): Promise<Contact[] | null> {
  if (contactsRefresh) return contactsRefresh
  contactsRefresh = refreshPages(
    contactsResource,
    contactsPagination,
    query => gateway.listContacts(query)
  ).finally(() => {
    contactsRefresh = undefined
  })
  return contactsRefresh
}

export function loadThreads(force = false): Promise<MessageThread[] | null> {
  if (!force && threadsResource.status === 'ready') return Promise.resolve(threadsResource.data)
  if (threadsLoad) return threadsLoad
  threadsLoad = loadFirstPage(
    threadsResource,
    threadsPagination,
    () => gateway.listThreads()
  ).finally(() => {
    threadsLoad = undefined
  })
  return threadsLoad
}

export function loadMoreThreads(): Promise<MessageThread[] | null> {
  return loadNextPage(
    threadsResource,
    threadsPagination,
    cursor => gateway.listThreads({ cursor }),
    () => gateway.listThreads(),
    thread => thread.key
  )
}

export function refreshThreads(): Promise<MessageThread[] | null> {
  if (threadsRefresh) return threadsRefresh
  threadsRefresh = refreshPages(
    threadsResource,
    threadsPagination,
    query => gateway.listThreads(query)
  ).finally(() => {
    threadsRefresh = undefined
  })
  return threadsRefresh
}

export function loadCalls(force = false, filter: CallFilter = 'all'): Promise<CallRecord[] | null> {
  if (!force && filter === callsQueryFilter && callsResource.status === 'ready') {
    return Promise.resolve(callsResource.data)
  }
  callsQueryFilter = filter
  return loadFirstPage(callsResource, callsPagination, () =>
    gateway.listCalls(filter)
  )
}

export function loadMoreCalls(): Promise<CallRecord[] | null> {
  return loadNextPage(
    callsResource,
    callsPagination,
    cursor => gateway.listCalls(callsQueryFilter, { cursor }),
    () => gateway.listCalls(callsQueryFilter),
    call => call.id
  )
}

export function refreshCalls(): Promise<CallRecord[] | null> {
  if (callsRefreshRequest) return callsRefreshRequest
  callsRefreshRequest = refreshPages(
    callsResource,
    callsPagination,
    query => gateway.listCalls(callsQueryFilter, query)
  ).finally(() => {
    callsRefreshRequest = undefined
  })
  return callsRefreshRequest
}

/** Refreshes calls after a change the server has applied; a refresh already in flight may predate it. */
export async function refreshCallsAfterChange(): Promise<CallRecord[] | null> {
  if (callsRefreshRequest) await callsRefreshRequest
  return refreshCalls()
}

export function markMissedCallsRead(): Promise<void> {
  if (!callsResource.data.some(call => call.missed && !call.read)) {
    return Promise.resolve()
  }
  if (missedCallsReadRequest) return missedCallsReadRequest
  missedCallsReadRequest = gateway
    .markMissedCallsRead()
    .then(() => {
      for (const call of callsResource.data) {
        if (call.missed) call.read = true
      }
    })
    .finally(() => {
      missedCallsReadRequest = undefined
    })
  return missedCallsReadRequest
}

export function refreshUnreadSummary(): Promise<UnreadSummary | null> {
  const request = (unreadSummaryRequests += 1)
  return refreshResource(
    unreadSummaryResource,
    () => gateway.getUnreadSummary(),
    // It may have been counted before the change that the newer request is about.
    () => request !== unreadSummaryRequests
  )
}

export function callCanHaveReadState(call: CallRecord): boolean {
  return call.missed
}

export async function updateMissedCallsReadState(
  calls: CallRecord[],
  read: boolean
): Promise<void> {
  const ids = Array.from(
    new Set(
      calls
        .filter(call => callCanHaveReadState(call) && call.read !== read)
        .map(call => call.id)
    )
  )
  if (ids.length === 0) return
  await gateway.updateCalls(read ? 'read' : 'unread', ids)
  const selected = new Set(ids)
  for (const call of callsResource.data) {
    if (selected.has(call.id) && call.missed) call.read = read
  }
}

export async function setCallsFavorite(
  calls: CallRecord[],
  favorite: boolean
): Promise<void> {
  const ids = Array.from(new Set(calls.map(call => call.id)))
  if (ids.length === 0) return
  await gateway.updateCalls(favorite ? 'favorite' : 'unfavorite', ids)
  const selected = new Set(ids)
  for (const call of callsResource.data) {
    if (selected.has(call.id)) call.favorite = favorite
  }
}

export async function deleteCalls(calls: CallRecord[]): Promise<void> {
  const ids = Array.from(new Set(calls.map(call => call.id)))
  if (ids.length === 0) return
  await gateway.updateCalls('delete', ids)
  const deleted = new Set(ids)
  callsResource.data = callsResource.data.filter(item => !deleted.has(item.id))
}

export function loadDevices(force = false): Promise<Device[] | null> {
  if (!force && devicesResource.status === 'ready') return Promise.resolve(devicesResource.data)
  if (devicesLoad) return devicesLoad
  devicesLoad = load(devicesResource, () => gateway.listDevices()).finally(() => {
    devicesLoad = undefined
  })
  return devicesLoad
}

export function refreshDevices(): Promise<Device[] | null> {
  devicesRefresh ??= refreshResource(devicesResource, () => gateway.listDevices()).finally(() => {
    devicesRefresh = undefined
  })
  return devicesRefresh
}

export async function refreshDeviceWorkspace(): Promise<void> {
  await Promise.all([refreshBootstrap(), refreshDevices()])
}

export async function createDevice(input: CreateDeviceInput): Promise<Device> {
  const saved = await gateway.createDevice(input)
  devicesResource.data = devicesResource.data
    .filter(device => device.imei !== saved.imei)
    .concat(saved)
    .sort((a, b) => (a.name || a.model || a.imei).localeCompare(b.name || b.model || b.imei))
  devicesResource.status = 'ready'
  devicesResource.error = ''
  return saved
}

export async function renameDevice(imei: string, input: RenameDeviceInput): Promise<Device> {
  const saved = await gateway.renameDevice(imei, input)
  devicesResource.data = devicesResource.data
    .map(device => (device.imei === saved.imei ? saved : device))
    .sort((a, b) => (a.name || a.model || a.imei).localeCompare(b.name || b.model || b.imei))
  devicesResource.status = 'ready'
  devicesResource.error = ''
  for (const line of bootstrapResource.data?.lines ?? []) {
    if (line.device_imei === saved.imei) line.device_name = saved.name
  }
  return saved
}

export async function deleteDevice(imei: string): Promise<void> {
  const normalizedIMEI = imei.trim()
  if (!normalizedIMEI) return
  await gateway.deleteDevice(normalizedIMEI)
  devicesResource.data = devicesResource.data.filter(
    device => device.imei !== normalizedIMEI
  )
  devicesResource.status = 'ready'
  devicesResource.error = ''
}

export async function updateLineLabel(
  lineID: string,
  input: UpdateLineLabelInput
): Promise<void> {
  const saved = await gateway.updateLineLabel(lineID, input)
  const normalizedLineID = lineID.trim()
  if (saved.line_id !== normalizedLineID) {
    throw new ApiError(translate('runtime.lineLabelMismatch'), 0, 'invalid_response')
  }
  const line = bootstrapResource.data?.lines.find(item => lineKey(item) === normalizedLineID)
  if (line) {
    line.line_label = saved.line_label
    line.line_color = saved.line_color
  }
  bootstrapResource.error = ''
}

export function loadTelegramUnits(force = false): Promise<TelegramUnit[] | null> {
  if (!force && telegramResource.status === 'ready') {
    return Promise.resolve(telegramResource.data)
  }
  if (telegramLoad) return telegramLoad
  telegramLoad = load(telegramResource, () => gateway.listTelegramUnits()).finally(() => {
    telegramLoad = undefined
  })
  return telegramLoad
}

export function messagesFor(threadKey: string): Resource<Message[]> {
  if (!messageResources[threadKey]) messageResources[threadKey] = resource<Message[]>([])
  return messageResources[threadKey]
}

export function messagePaginationFor(threadKey: string): PaginationState {
  if (!messagePaginationStates[threadKey]) {
    messagePaginationStates[threadKey] = paginationState()
  }
  return messagePaginationStates[threadKey]
}

export function messageQueryForThread(thread: MessageThread): MessageReadInput {
  return {
    line_id: thread.line_id,
    peer: thread.peer
  }
}

// IDs follow ingestion order, as on the server.
function newestMessageID(threadKey: string, atLeast: string): string {
  let newest = atLeast
  for (const message of messageResources[threadKey]?.data || []) {
    if (BigInt(message.id) > BigInt(newest)) newest = message.id
  }
  return newest
}

/** Of all messages, in any conversation, those known now have at most this ID and later ones a higher one. */
export function newestKnownMessageID(): string {
  let newest = '0'
  for (const thread of threadsResource.data) {
    if (!messageIDAtLeast(newest, thread.last_message_id)) newest = thread.last_message_id
    newest = newestMessageID(thread.key, newest)
  }
  return newest
}

/**
 * Marking read covers only messages this client has shown: the thread row's
 * latest message and any loaded conversation message. A message that arrives
 * after they rendered stays unread.
 */
function messageReadThroughInput(thread: MessageThread): MessageReadThroughInput {
  return {
    ...messageQueryForThread(thread),
    through_message_id: newestMessageID(thread.key, thread.last_message_id)
  }
}

function isGone(error: unknown): boolean {
  return error instanceof ApiError && error.code === 'message_not_found'
}

/** The latest messages of a conversation, or with `through` all of them back to that one. */
async function openingMessages(thread: MessageThread, through: string): Promise<Page<Message>> {
  messageTargets.set(thread.key, through)
  try {
    return await gateway.listMessages({ ...messageQueryForThread(thread), through })
  } catch (error) {
    // A refresh asks for the same again, which would not bring this one back.
    if (isGone(error)) messageTargets.delete(thread.key)
    throw error
  }
}

/**
 * Loads a conversation for whoever opens it at one of its messages, or at its end. While it is being
 * loaded already, only what was asked for last counts, whichever answer comes first.
 */
export async function loadMessages(
  thread: MessageThread,
  force = false,
  through = ''
): Promise<Message[] | null> {
  const target = messagesFor(thread.key)
  if (!force && target.status === 'ready') return target.data
  const pending = messageLoads.get(thread.key)
  if (pending?.through === through) return pending.operation
  const operation = loadFirstPage(
    target,
    messagePaginationFor(thread.key),
    () => openingMessages(thread, through)
  ).finally(() => {
    if (messageLoads.get(thread.key)?.operation === operation) messageLoads.delete(thread.key)
  })
  messageLoads.set(thread.key, { through, operation })
  return operation
}

export function loadMoreMessages(thread: MessageThread): Promise<Message[] | null> {
  const target = messagesFor(thread.key)
  return loadNextPage(
    target,
    messagePaginationFor(thread.key),
    cursor => gateway.listMessages({
      ...messageQueryForThread(thread),
      cursor
    }),
    () => gateway.listMessages(messageQueryForThread(thread)),
    message => message.id,
    true
  )
}

/**
 * What is loaded of a conversation as it is now, with all that came since. It begins with the same
 * message, so that none goes while it is being read, but is at least a page.
 */
async function reloadMessages(thread: MessageThread): Promise<Page<Message>> {
  const query = messageQueryForThread(thread)
  const target = messagesFor(thread.key)
  const from = target.data[1] ?? target.data[0]
  if (!from) return gateway.listMessages(query)
  // The server adds `limit` earlier ones to those it goes back through.
  const limit = Math.max(1, PAGE - Math.max(1, target.data.length - 1))
  let page: Page<Message>
  try {
    page = await gateway.listMessages({ ...query, through: from.id, limit })
  } catch (error) {
    // The conversation was deleted elsewhere, and began again since.
    if (isGone(error)) return gateway.listMessages(query)
    throw error
  }
  // An earlier page may have come meanwhile.
  const start = target.data.findIndex(message => message.id === page.items[0]?.id)
  if (start <= 0) return page
  const { hasMore, nextCursor } = messagePaginationFor(thread.key)
  return {
    items: [...target.data.slice(0, start), ...page.items],
    meta: { ...page.meta, has_more: hasMore, next_cursor: nextCursor }
  }
}

/**
 * Reads again all that is loaded of a conversation, or with `latest` no more than its latest page. The
 * first time is left to whoever opens it and knows which message is wanted. If that failed, the same is
 * asked for again.
 */
export function refreshMessages(thread: MessageThread, latest = false): Promise<Message[] | null> {
  // What is only being loaded may lack what came since.
  const loading = messageLoads.get(thread.key)
  if (loading) return loading.operation.then(() => refreshMessages(thread, latest))
  const pending = messageRefreshes.get(thread.key)
  if (pending) return pending
  const target = messagesFor(thread.key)
  const loaded = target.status === 'ready'
  const opening = loaded ? (latest ? '' : undefined) : messageTargets.get(thread.key)
  if (!loaded && opening === undefined) return Promise.resolve(null)
  const operation = refreshLoaded(
    target,
    messagePaginationFor(thread.key),
    () => opening === undefined ? reloadMessages(thread) : openingMessages(thread, opening)
  ).finally(() => {
    if (messageRefreshes.get(thread.key) === operation) messageRefreshes.delete(thread.key)
  })
  messageRefreshes.set(thread.key, operation)
  return operation
}

export function queueIncomingMessageArrival(event: IncomingMessageEvent): void {
  if (
    threadsResource.status === 'ready' &&
    threadsResource.data.some(thread => thread.key === event.thread_key)
  ) {
    const pendingID = pendingIncomingThreadMessageIDs.get(event.thread_key)
    if (!pendingID || messageIDAtLeast(event.message_id, pendingID)) {
      pendingIncomingThreadMessageIDs.set(event.thread_key, event.message_id)
    }
  }

  const messages = messageResources[event.thread_key]
  if (messages?.status !== 'ready') return
  const pendingIDs =
    pendingIncomingMessageIDs.get(event.thread_key) || new Set<string>()
  pendingIDs.add(event.message_id)
  pendingIncomingMessageIDs.set(event.thread_key, pendingIDs)
}

export async function refreshMessageWorkspace(activeThreadKey = ''): Promise<void> {
  const normalizedActiveKey = activeThreadKey.trim()
  let threads = await refreshThreads()
  if (!threads) return

  commitPendingIncomingThreadArrivals(threads)
  if (pendingIncomingThreadMessageIDs.size > 0) {
    const refreshedThreads = await refreshThreads()
    if (refreshedThreads) {
      threads = refreshedThreads
      commitPendingIncomingThreadArrivals(threads)
    }
  }
  discardHiddenIncomingMessageArrivals(normalizedActiveKey)

  if (!normalizedActiveKey) return

  const thread = threads.find(item => item.key === normalizedActiveKey)
  if (!thread) return

  const refreshedMessages = await refreshMessages(thread)
  if (refreshedMessages) {
    commitPendingIncomingMessageArrivals(thread.key, refreshedMessages)
  }
}

function commitPendingIncomingThreadArrivals(
  threads: readonly MessageThread[]
): void {
  const refreshedThreads = new Map(threads.map(thread => [thread.key, thread]))
  for (const [key, messageID] of pendingIncomingThreadMessageIDs) {
    const thread = refreshedThreads.get(key)
    if (!thread || !messageIDAtLeast(thread.last_message_id, messageID)) continue
    markArrival(recentIncomingThreadKeys, `thread:${key}`, key)
    pendingIncomingThreadMessageIDs.delete(key)
  }
}

export function messageIDAtLeast(current: string, expected: string): boolean {
  try {
    return BigInt(current) >= BigInt(expected)
  } catch {
    return current === expected
  }
}

function discardHiddenIncomingMessageArrivals(activeThreadKey: string): void {
  for (const key of pendingIncomingMessageIDs.keys()) {
    if (key !== activeThreadKey) pendingIncomingMessageIDs.delete(key)
  }
}

function commitPendingIncomingMessageArrivals(
  threadKey: string,
  messages: readonly Message[]
): void {
  const pendingIDs = pendingIncomingMessageIDs.get(threadKey)
  if (!pendingIDs) return

  const refreshedIDs = new Set(messages.map(message => message.id))
  for (const id of pendingIDs) {
    if (!refreshedIDs.has(id)) continue
    markArrival(recentIncomingMessageIDs, `message:${id}`, id)
    pendingIDs.delete(id)
  }
  if (pendingIDs.size === 0) pendingIncomingMessageIDs.delete(threadKey)
}

async function refreshResource<T>(
  target: Resource<T>,
  loader: () => Promise<T>,
  superseded: () => boolean = () => false
): Promise<T | null> {
  const generation = workspaceGeneration
  try {
    const data = await loader()
    if (generation !== workspaceGeneration || superseded()) return null
    target.data = data
    target.status = 'ready'
    target.error = ''
    return data
  } catch (error) {
    if (generation !== workspaceGeneration || superseded()) return null
    target.error = errorText(error)
    if (target.status === 'idle') target.status = 'error'
    return null
  }
}

export function resetWorkspaceState(): void {
  workspaceGeneration += 1
  for (const target of [bootstrapResource, unreadSummaryResource]) {
    target.status = 'idle'
    target.data = null
    target.error = ''
  }
  for (const target of [
    contactIndexResource,
    contactsResource,
    threadsResource,
    callsResource,
    devicesResource,
    telegramResource
  ]) {
    target.status = 'idle'
    target.data = []
    target.error = ''
  }
  for (const key of Object.keys(messageResources)) delete messageResources[key]
  for (const key of Object.keys(messagePaginationStates)) {
    delete messagePaginationStates[key]
  }
  resetPagination(contactsPagination)
  resetPagination(threadsPagination)
  resetPagination(callsPagination)
  callsQueryFilter = 'all'
  for (const key of Object.keys(threadReadErrors)) delete threadReadErrors[key]
  for (const key of Object.keys(recentIncomingMessageIDs)) {
    delete recentIncomingMessageIDs[key]
  }
  for (const key of Object.keys(recentIncomingThreadKeys)) {
    delete recentIncomingThreadKeys[key]
  }
  for (const timer of arrivalTimers.values()) clearTimeout(timer)
  arrivalTimers.clear()
  pendingIncomingThreadMessageIDs.clear()
  pendingIncomingMessageIDs.clear()
  messageLoads.clear()
  messageRefreshes.clear()
  messageTargets.clear()
  threadsLoad = undefined
  bootstrapLoad = undefined
  contactsLoad = undefined
  contactIndexLoad = undefined
  contactIndexRefreshHolds = 0
  contactIndexRefreshPending = false
  contactDetails.clear()
  contactDetailLoads.clear()
  devicesLoad = undefined
  telegramLoad = undefined
  threadsRefresh = undefined
  contactsRefresh = undefined
  bootstrapRefresh = undefined
  devicesRefresh = undefined
  callsRefreshRequest = undefined
  missedCallsReadRequest = undefined
}

function markArrival(
  target: Record<string, boolean>,
  timerKey: string,
  resourceKey: string
): void {
  target[resourceKey] = true
  const existing = arrivalTimers.get(timerKey)
  if (existing) clearTimeout(existing)
  arrivalTimers.set(timerKey, setTimeout(() => {
    delete target[resourceKey]
    arrivalTimers.delete(timerKey)
  }, 1400))
}

function messageReadError(error: unknown): string {
  if (error instanceof ApiError) {
    if (error.code === 'authentication_required' || error.code === 'csrf_failed') {
      return translate('runtime.markReadUnauthorized')
    }
    if (error.code === 'message_thread_not_found') {
      return translate('runtime.markReadMissing')
    }
    if (error.code === 'message_thread_identity_invalid') {
      return translate('runtime.markReadAmbiguousLine')
    }
    if (error.code === 'internal_error') {
      return translate('runtime.markReadSaveFailed')
    }
  }
  return translate('runtime.markReadFailed', { error: errorText(error) })
}

export async function markThreadRead(thread: MessageThread): Promise<boolean> {
  return !threadIsUnread(thread) || markRead(thread, messageReadThroughInput(thread))
}

/**
 * The open conversation acknowledges only what it shows. The list refreshes
 * first, so its row can already announce a message that is still loading here.
 */
export async function markShownMessagesRead(thread: MessageThread): Promise<boolean> {
  const shown = newestMessageID(thread.key, '0')
  if (!threadIsUnread(thread) || !messageIDAtLeast(shown, thread.first_unread_message_id || '1')) {
    return true
  }
  return markRead(thread, { ...messageQueryForThread(thread), through_message_id: shown })
}

async function markRead(thread: MessageThread, input: MessageReadThroughInput): Promise<boolean> {
  const key = thread.key
  threadReadErrors[key] = ''
  try {
    await requestThreadRead(input)
  } catch (error) {
    threadReadErrors[key] = messageReadError(error)
    return false
  }

  const current = threadsResource.data.find(
    item => item.key === key && item.peer === thread.peer
  )
  if (current) clearUnread(current, input)
  delete threadReadErrors[key]
  return true
}

function clearUnread(thread: MessageThread, read: MessageReadThroughInput): void {
  if (!messageIDAtLeast(read.through_message_id, thread.last_message_id)) return
  thread.unread_count = 0
  thread.marked_unread = false
}

export function threadIsUnread(thread: MessageThread): boolean {
  return thread.unread_count > 0 || thread.marked_unread
}

export async function markThreadsRead(threads: MessageThread[]): Promise<void> {
  await updateMessageThreadsState(threads.filter(threadIsUnread), 'read')
}

export async function markThreadsUnread(threads: MessageThread[]): Promise<void> {
  await updateMessageThreadsState(
    threads.filter(thread => !threadIsUnread(thread)),
    'unread'
  )
}

export async function setThreadsFavorite(
  threads: MessageThread[],
  favorite: boolean
): Promise<void> {
  await updateMessageThreadsState(
    threads.filter(thread => thread.favorite !== favorite),
    favorite ? 'favorite' : 'unfavorite'
  )
}

async function updateMessageThreadsState(
  threads: MessageThread[],
  action: 'read' | 'unread' | 'favorite' | 'unfavorite'
): Promise<void> {
  const unique = Array.from(
    new Map(threads.map(thread => [thread.key, thread])).values()
  )
  if (unique.length === 0) return
  if (action === 'read') {
    const reads = new Map(unique.map(thread => [thread.key, messageReadThroughInput(thread)]))
    await gateway.updateMessageThreads(action, Array.from(reads.values()))
    for (const thread of threadsResource.data) {
      const read = reads.get(thread.key)
      if (read) clearUnread(thread, read)
    }
    return
  }
  await gateway.updateMessageThreads(action, unique.map(messageQueryForThread))
  const keys = new Set(unique.map(thread => thread.key))
  for (const thread of threadsResource.data) {
    if (!keys.has(thread.key)) continue
    if (action === 'unread') {
      thread.marked_unread = true
    } else {
      thread.favorite = action === 'favorite'
    }
  }
}

export async function deleteMessageThreads(threads: MessageThread[]): Promise<void> {
  const unique = Array.from(
    new Map(threads.map(thread => [thread.key, thread])).values()
  )
  if (unique.length === 0) return
  await gateway.updateMessageThreads('delete', unique.map(messageQueryForThread))
  const deleted = new Set(unique.map(thread => thread.key))
  threadsResource.data = threadsResource.data.filter(item => !deleted.has(item.key))
  for (const key of deleted) {
    delete messageResources[key]
    delete threadReadErrors[key]
  }
}

export async function updateDefaultLine(lineID: string): Promise<void> {
  const bootstrap = bootstrapResource.data
  if (!bootstrap) throw new LocalizedError(translate('runtime.lineSettingsNotLoaded'))
  const settings = await gateway.updateLineSettings({
    default_line_id: lineID,
    expected_revision: bootstrap.line_settings.revision
  })
  bootstrap.line_settings = settings
}

export async function saveContact(input: ContactInput, id?: string): Promise<Contact> {
  const generation = workspaceGeneration
  let saved: Contact
  if (id) {
    if (!gateway.updateContact) throw new LocalizedError(translate('runtime.contactWriteUnsupported'))
    saved = await gateway.updateContact(id, input)
  } else {
    if (!gateway.createContact) throw new LocalizedError(translate('runtime.contactWriteUnsupported'))
    saved = await gateway.createContact(input)
  }
  if (generation !== workspaceGeneration) return saved
  const matches = contactMatchesIndex(saved)
  if (matches) {
    updateListedContact(saved)
    contactDetailLoads.delete(saved.id)
    storeContactDetails(saved.id, reactive({ status: 'ready', data: saved, error: '' }))
  }
  const refresh = refreshContactIndex()
  if (!matches && !contactIndexRefreshHolds) {
    void refresh.then(async () => {
      if (generation !== workspaceGeneration) return
      const contact = await loadContactDetails(saved.id, true)
      if (generation === workspaceGeneration && contact && contactMatchesIndex(contact)) {
        updateListedContact(contact)
      }
    })
  }
  return saved
}

function updateListedContact(saved: Contact): void {
  contactsResource.data = contactsResource.data
    .filter(contact => contact.id !== saved.id)
    .concat(saved)
    .sort((a, b) => a.display_name.localeCompare(b.display_name))
}

export async function deleteContact(contact: Pick<Contact, 'id' | 'revision'>): Promise<void> {
  await deleteContacts([contact])
}

export async function deleteContacts(contacts: Pick<Contact, 'id' | 'revision'>[]): Promise<void> {
  if (!gateway.deleteContacts) throw new LocalizedError(translate('runtime.contactWriteUnsupported'))
  const unique = Array.from(
    new Map(contacts.map(contact => [contact.id, contact])).values()
  )
  if (unique.length === 0) return
  // The server deletes only the revision the person saw. A contact without one cannot
  // be deleted safely, and sending 0 would only come back as a conflict.
  const targets = unique.map(contact => ({ id: contact.id, revision: contact.revision ?? 0 }))
  if (targets.some(target => target.revision <= 0)) {
    throw new LocalizedError(translate('errors.revision_conflict'))
  }
  const generation = workspaceGeneration
  await gateway.deleteContacts(targets)
  if (generation !== workspaceGeneration) return
  const deleted = new Set(unique.map(contact => contact.id))
  contactsResource.data = contactsResource.data.filter(item => !deleted.has(item.id))
  contactIndexResource.data = contactIndexResource.data.filter(item => !deleted.has(item.id))
  for (const id of deleted) {
    contactDetails.delete(id)
    contactDetailLoads.delete(id)
  }
  void refreshContactIndex()
}

/** Shows a message that was sent in its conversation, if that is in the list already. */
export function showSentMessage(sent: Message): MessageThread | undefined {
  const conversation = threadsResource.data.find(
    thread =>
      thread.line_id === sent.line_id &&
      normalizedPhoneIdentity(thread.peer) === normalizedPhoneIdentity(sent.peer)
  )
  if (!conversation) return undefined
  const target = messagesFor(conversation.key)
  if (!target.data.some(message => message.id === sent.id)) {
    target.data = [...target.data, sent]
  }
  target.status = 'ready'
  return conversation
}

export async function sendMessage(input: SendMessageInput): Promise<Message> {
  const sent = await gateway.sendMessage(input)
  playOutgoingMessageSound()
  // A refresh already in flight may not know the message yet.
  if (threadsRefresh) await threadsRefresh
  await refreshThreads()
  return sent
}

export async function saveTelegramUnit(
  input: TelegramUnitInput,
  id?: string
): Promise<TelegramUnit> {
  const saved = id
    ? await gateway.updateTelegramUnit(id, input)
    : await gateway.createTelegramUnit(input)
  telegramResource.data = telegramResource.data
    .filter(unit => unit.id !== saved.id)
    .concat(saved)
    .sort((a, b) => a.display_name.localeCompare(b.display_name))
  telegramResource.status = 'ready'
  telegramResource.error = ''
  return saved
}

export async function deleteTelegramUnit(unit: TelegramUnit): Promise<void> {
  await gateway.deleteTelegramUnit(unit.id, unit.revision)
  telegramResource.data = telegramResource.data.filter(item => item.id !== unit.id)
}

export async function ensureSearchData(): Promise<void> {
  await Promise.all([loadContactIndex(), loadThreads(), loadCalls()])
}
