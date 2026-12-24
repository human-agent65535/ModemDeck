import {
  parsePhoneNumberFromString,
  type CountryCode
} from 'libphonenumber-js/min'
import type { Contact, ContactInput } from '../api/types'
import { translate } from '../i18n'

export type TransferPhone = {
  label: string
  number: string
  region?: string
}

export type TransferContact = {
  display_name: string
  avatar?: string
  notes?: string
  phones: TransferPhone[]
}

export type ContactTransfer = {
  contacts: TransferContact[]
  skipped: number
}

export type ContactImportPlan = {
  existing?: Contact
  input?: ContactInput
  conflict: boolean
}

const supportedImageTypes = new Set(['jpeg', 'jpg', 'png', 'webp'])

function normalizedRegion(value: string): CountryCode | undefined {
  const region = value.trim().toUpperCase()
  return /^[A-Z]{2}$/.test(region) ? (region as CountryCode) : undefined
}

export function normalizedTransferPhone(
  value: string,
  defaultRegion = ''
): TransferPhone | undefined {
  const source = value.trim().replace(/^tel:/i, '')
  if (!source) return undefined
  const parsed = parsePhoneNumberFromString(source, normalizedRegion(defaultRegion))
  if (!parsed?.isPossible()) return undefined
  return {
    label: '',
    number: parsed.number,
    region: parsed.country
  }
}

function phoneKey(value: string, defaultRegion = ''): string {
  return normalizedTransferPhone(value, defaultRegion)?.number || ''
}

function normalizeTransferContact(
  contact: TransferContact,
  defaultRegion = ''
): TransferContact | undefined {
  const displayName = contact.display_name.trim()
  if (!displayName) return undefined

  const seen = new Set<string>()
  const phones: TransferPhone[] = []
  for (const phone of contact.phones) {
    const normalized = normalizedTransferPhone(phone.number, phone.region || defaultRegion)
    if (!normalized || seen.has(normalized.number)) continue
    seen.add(normalized.number)
    phones.push({
      label: phone.label.trim() || translate('contacts.phone'),
      number: normalized.number,
      region: normalized.region
    })
  }
  if (phones.length === 0) return undefined

  return {
    display_name: displayName,
    avatar: contact.avatar?.trim() || undefined,
    notes: contact.notes?.trim() || undefined,
    phones
  }
}

export function addTransferContact(
  transfer: ContactTransfer,
  contact: TransferContact,
  defaultRegion: string
): void {
  const normalized = normalizeTransferContact(contact, defaultRegion)
  if (!normalized) {
    transfer.skipped += 1
    return
  }
  transfer.contacts.push(normalized)
  transfer.skipped += contact.phones.filter(
    phone => phone.number.trim() && !normalizedTransferPhone(phone.number, phone.region || defaultRegion)
  ).length
}

function contactPhoneKey(phone: Contact['phones'][number]): string {
  return phoneKey(phone.normalized_number || phone.number, phone.region)
}

export function planContactImport(
  transfer: TransferContact,
  contacts: Contact[],
  defaultRegion = ''
): ContactImportPlan {
  const normalized = normalizeTransferContact(transfer, defaultRegion)
  if (!normalized) return { conflict: false }

  const importedKeys = new Set(normalized.phones.map(phone => phone.number))
  const matches = contacts.filter(contact =>
    contact.phones.some(phone => importedKeys.has(contactPhoneKey(phone)))
  )
  if (matches.length > 1) return { conflict: true }

  const existing = matches[0]
  const phones: ContactInput['phones'] = []
  const seen = new Set<string>()
  for (const phone of existing?.phones || []) {
    const key = contactPhoneKey(phone)
    if (!key || seen.has(key)) continue
    seen.add(key)
    phones.push({
      id: phone.id,
      label: phone.label,
      number: phone.normalized_number || phone.number,
      region: phone.region,
      primary: phone.primary
    })
  }
  for (const phone of normalized.phones) {
    if (seen.has(phone.number)) continue
    seen.add(phone.number)
    phones.push({
      label: phone.label,
      number: phone.number,
      region: phone.region,
      primary: phones.length === 0
    })
  }
  if (!phones.some(phone => phone.primary) && phones[0]) phones[0].primary = true

  return {
    existing,
    conflict: false,
    input: {
      display_name: normalized.display_name,
      avatar: normalized.avatar || existing?.avatar,
      favorite: existing?.favorite || false,
      notes: normalized.notes || existing?.notes,
      preferred_line_id: existing?.preferred_line_id,
      revision: existing?.revision,
      phones
    }
  }
}

export type ContactImportPreview = {
  created: number
  updated: number
  skipped: number
}

// Counts what an import would do before anything is written, so the user can
// confirm how many contacts are created and how many existing ones are replaced.
export function previewContactImport(
  transfer: ContactTransfer,
  contacts: Contact[],
  defaultRegion = ''
): ContactImportPreview {
  const preview: ContactImportPreview = { created: 0, updated: 0, skipped: transfer.skipped }
  for (const contact of transfer.contacts) {
    const plan = planContactImport(contact, contacts, defaultRegion)
    if (plan.conflict || !plan.input) preview.skipped += 1
    else if (plan.existing) preview.updated += 1
    else preview.created += 1
  }
  return preview
}

// Decides whether a failed contact write is about that one contact or about the
// connection to ModemDeck. A rejected contact (validation, conflict, not found)
// is counted and the import goes on. Anything else — no network, a server
// fault, an expired login, rate limiting — would fail every remaining contact
// the same way, so the import stops there.
export function contactImportFailureStopsImport(error: unknown): boolean {
  const status = (error as { status?: unknown } | null)?.status
  if (typeof status !== 'number') return true
  if (status === 401 || status === 403 || status === 429) return true
  return status < 400 || status >= 500
}

const softLineBreak = /=[ \t]*$/

function unfoldVCard(source: string): string[] {
  const unfolded: string[] = []
  let soft = false
  for (const line of source.split(/\r\n|\r|\n/)) {
    // After a soft line break the text goes on with this line as it is. Elsewhere
    // a leading space or tab only marks a continued line.
    const previous = soft || /^[ \t]/.test(line) ? unfolded.pop() : undefined
    const text: string = previous === undefined ? line : previous + (soft ? line : line.slice(1))
    const property = softLineBreak.test(line) ? propertyParts(text) : undefined
    soft = property !== undefined && vCardEncoding(property.parameters) === 'QUOTED-PRINTABLE'
    unfolded.push(soft ? text.replace(softLineBreak, '') : text)
  }
  return unfolded
}

function vCardParameter(parameters: string, name: string): string {
  for (const parameter of parameters.split(';')) {
    const separator = parameter.indexOf('=')
    if (separator > 0 && parameter.slice(0, separator).trim().toUpperCase() === name) {
      return parameter.slice(separator + 1).trim()
    }
  }
  return ''
}

// vCard 2.1 also allows the encoding as a bare parameter, as in TEL;CELL;QUOTED-PRINTABLE.
const bareVCardEncodings = new Set(['QUOTED-PRINTABLE', 'BASE64', '7BIT', '8BIT'])

function vCardEncoding(parameters: string): string {
  const declared = vCardParameter(parameters, 'ENCODING')
  if (declared) return declared.toUpperCase()
  return (
    parameters
      .split(';')
      .map(parameter => parameter.trim().toUpperCase())
      .find(parameter => bareVCardEncodings.has(parameter)) || ''
  )
}

function decodeQuotedPrintable(value: string, charset: string): string {
  const bytes: number[] = []
  const encoder = new TextEncoder()
  for (let index = 0; index < value.length; index += 1) {
    const character = value[index] || ''
    if (character !== '=') {
      bytes.push(...encoder.encode(character))
      continue
    }
    const hex = value.slice(index + 1, index + 3)
    if (!/^[0-9A-Fa-f]{2}$/.test(hex)) {
      throw new Error(`vCard quoted-printable value has an invalid escape: =${hex}`)
    }
    bytes.push(Number.parseInt(hex, 16))
    index += 2
  }
  // An unknown charset or bytes that are not valid in it throw here.
  return new TextDecoder(charset || 'utf-8', { fatal: true }).decode(Uint8Array.from(bytes))
}

function vCardTextValue(property: { name: string; parameters: string; value: string }): string {
  const encoding = vCardEncoding(property.parameters)
  if (!encoding || encoding === '7BIT' || encoding === '8BIT') return property.value
  if (encoding === 'QUOTED-PRINTABLE') {
    return decodeQuotedPrintable(property.value, vCardParameter(property.parameters, 'CHARSET'))
  }
  throw new Error(`vCard ${property.name} uses an unsupported encoding: ${encoding}`)
}

function unescapeVCardText(value: string): string {
  return value.replace(/\\([nN,;\\])/g, (_, escaped: string) => {
    if (escaped === 'n' || escaped === 'N') return '\n'
    return escaped
  })
}

function structuredVCardName(value: string): string {
  const [family = '', given = '', additional = '', prefix = '', suffix = ''] =
    value.split(';').map(unescapeVCardText)
  return [prefix, given, additional, family, suffix].filter(Boolean).join(' ')
}

function propertyParts(line: string): {
  name: string
  parameters: string
  value: string
} | undefined {
  const separator = line.indexOf(':')
  if (separator < 0) return undefined
  const header = line.slice(0, separator)
  const [qualifiedName = '', ...parameterParts] = header.split(';')
  const name = (qualifiedName.split('.').at(-1) || '').toUpperCase()
  if (!name) return undefined
  return {
    name,
    parameters: parameterParts.join(';'),
    value: line.slice(separator + 1)
  }
}

function vCardPhoneLabel(parameters: string): string {
  const values = parameters
    .split(/[;,]/)
    .map(value => value.replace(/^TYPE=/i, '').trim().toUpperCase())
  if (values.includes('CELL')) return translate('contacts.mobile')
  if (values.includes('HOME')) return translate('contacts.home')
  if (values.includes('WORK')) return translate('contacts.work')
  return translate('contacts.phone')
}

// Imported labels are written in the language in use, so an export in that
// language recognizes them as well as the English and Chinese spellings.
function vCardPhoneType(label: string): string {
  const normalized = label.trim()
  if (normalized === translate('contacts.mobile') || /mobile|cell|手机|移动/i.test(label)) {
    return 'CELL'
  }
  if (normalized === translate('contacts.home') || /home|住宅|家庭/i.test(label)) return 'HOME'
  if (normalized === translate('contacts.work') || /work|office|公司|工作/i.test(label)) {
    return 'WORK'
  }
  return 'VOICE'
}

function vCardPhoto(parameters: string, value: string): string | undefined {
  if (!/(?:^|;)ENCODING=(?:B|BASE64)(?:;|$)/i.test(parameters)) return undefined
  const match = parameters.match(/(?:^|;)TYPE=([^;]+)/i)
  const rawType = (match?.[1] || 'jpeg').split(',')[0]?.trim().toLowerCase() || 'jpeg'
  const imageType = rawType === 'jpg' ? 'jpeg' : rawType
  if (!supportedImageTypes.has(rawType) || !/^[A-Za-z0-9+/=]+$/.test(value)) {
    return undefined
  }
  return `data:image/${imageType};base64,${value}`
}

export function parseVCard(
  source: string,
  defaultRegion = ''
): ContactTransfer {
  const transfer: ContactTransfer = { contacts: [], skipped: 0 }
  let current:
    | {
        fn: string
        structuredName: string
        notes: string
        avatar?: string
        phones: TransferPhone[]
      }
    | undefined

  for (const line of unfoldVCard(source)) {
    const normalizedLine = line.trim()
    if (/^BEGIN:VCARD$/i.test(normalizedLine)) {
      current = { fn: '', structuredName: '', notes: '', phones: [] }
      continue
    }
    if (/^END:VCARD$/i.test(normalizedLine)) {
      if (!current) continue
      addTransferContact(
        transfer,
        {
          display_name: current.fn || current.structuredName,
          avatar: current.avatar,
          notes: current.notes,
          phones: current.phones
        },
        defaultRegion
      )
      current = undefined
      continue
    }
    if (!current) continue
    const property = propertyParts(line)
    if (!property) continue
    switch (property.name) {
      case 'FN':
        current.fn = unescapeVCardText(vCardTextValue(property))
        break
      case 'N':
        current.structuredName = structuredVCardName(vCardTextValue(property))
        break
      case 'TEL':
        current.phones.push({
          label: vCardPhoneLabel(property.parameters),
          number: unescapeVCardText(vCardTextValue(property))
        })
        break
      case 'NOTE':
        current.notes = unescapeVCardText(vCardTextValue(property))
        break
      case 'PHOTO':
        current.avatar = vCardPhoto(property.parameters, property.value)
        break
    }
  }
  return transfer
}

function escapeVCardText(value: string): string {
  return value
    .replace(/\\/g, '\\\\')
    .replace(/\r?\n/g, '\\n')
    .replace(/,/g, '\\,')
    .replace(/;/g, '\\;')
}

function photoLine(avatar: string | undefined): string {
  const match = avatar?.match(/^data:image\/(gif|jpe?g|png|webp);base64,(.+)$/i)
  if (!match) return ''
  const type = (match[1] || 'jpeg').toUpperCase().replace('JPG', 'JPEG')
  return `PHOTO;ENCODING=b;TYPE=${type}:${match[2]}`
}

export function serializeContactsToVCard(contacts: Contact[]): string {
  const cards = contacts.map(contact => {
    const lines = [
      'BEGIN:VCARD',
      'VERSION:3.0',
      `FN:${escapeVCardText(contact.display_name)}`,
      `N:;${escapeVCardText(contact.display_name)};;;`
    ]
    for (const phone of contact.phones) {
      const type = vCardPhoneType(phone.label)
      lines.push(`TEL;TYPE=${type}:${phone.normalized_number || phone.number}`)
    }
    if (contact.notes) lines.push(`NOTE:${escapeVCardText(contact.notes)}`)
    const photo = photoLine(contact.avatar)
    if (photo) lines.push(photo)
    lines.push('END:VCARD')
    return lines.join('\r\n')
  })
  return `${cards.join('\r\n')}\r\n`
}
