import { compactPhoneSyntax } from './lineIdentity'
import { isSupportedCountry, parsePhoneNumberFromString, type CountryCode } from 'libphonenumber-js/min'
import type { LineSummary } from '../api/types'

export type CommunicationAddressKind =
  | 'subscriber'
  | 'short_code'
  | 'alphanumeric'
  | 'unknown'

export function communicationAddressKind(value: string): CommunicationAddressKind {
  const source = value.trim()
  if (!source) return 'unknown'

  const compact = compactPhoneSyntax(source)
  if (/^\+[1-9]\d{7,14}$/.test(compact)) return 'subscriber'
  if (/^\d{2,6}$/.test(compact)) return 'short_code'

  const characters = Array.from(source)
  if (
    characters.length <= 32 &&
    /\p{L}/u.test(source) &&
    /^[\p{L}\p{N} ._-]+$/u.test(source)
  ) {
    return 'alphanumeric'
  }
  return 'unknown'
}

export function isContactPhoneCandidate(value: string): boolean {
  const source = value.trim()
  if (!source || !/^[+\d\s().\-/]+$/.test(source)) return false

  const compact = compactPhoneSyntax(source)
  const digits = compact.replace(/\D/g, '')
  return (
    digits.length >= 7 &&
    digits.length <= 15 &&
    (/^\+[1-9]\d+$/.test(compact) || /^\d+$/.test(compact))
  )
}

export function defaultContactPhoneRegion(lines: readonly LineSummary[] = [], defaultLineID = ''): string {
  const preferred = lines.find(line => line.id === defaultLineID)
  for (const line of [preferred, ...lines]) {
    const region = line?.home_country_iso?.trim().toUpperCase()
    if (region && isSupportedCountry(region as CountryCode)) return region
  }
  return ''
}

export function contactNumberIdentity(value: string, region: string): string {
  const source = value.trim()
  if (source.length > 64 || /\p{Cc}/u.test(source) || !isContactPhoneCandidate(source)) return ''
  const compact = compactPhoneSyntax(source)
  const country = region.trim().toUpperCase() as CountryCode
  if (!compact.startsWith('+') && !isSupportedCountry(country)) return ''
  const parsed = parsePhoneNumberFromString(compact, { defaultCountry: country, extract: false })
  if (!parsed?.isPossible()) return ''
  // The pinned parser retains the calling-code source. Like the Go parser,
  // reject an inferred country code and require a valid IDD for a leading 00.
  const sourceKind = (parsed as typeof parsed & { __countryCallingCodeSource?: string }).__countryCallingCodeSource
  if (sourceKind === 'FROM_NUMBER_WITHOUT_PLUS_SIGN' ||
    (compact.startsWith('00') && sourceKind !== 'FROM_NUMBER_WITH_IDD')) return ''
  return parsed.number
}

export function isOneWayMessageSender(value: string): boolean {
  return communicationAddressKind(value) === 'alphanumeric'
}
