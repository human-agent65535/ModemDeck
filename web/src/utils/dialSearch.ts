import { communicationQuery, matchesName, matchesNumber, nameForms, searchesByName } from './communicationSearch'
import { phoneKeypad } from './phoneKeypad'

const keypadDigit = new Map<string, string>(
  phoneKeypad.flatMap(key =>
    Array.from(key.letters.toLowerCase()).map(letter => [letter, key.digit] as [string, string])
  )
)

function keypadDigits(value: string): string {
  return Array.from(value, character => keypadDigit.get(character) ?? character).join('')
}

/** Digits spelling the name with the letters on the keys, in pinyin from any syllable or as initials. */
function spellsName(digits: string, name: string): boolean {
  const { suffixes, initials } = nameForms(name)
  return (
    keypadDigits(initials).includes(digits) ||
    suffixes.some(suffix => keypadDigits(suffix.slice(0, digits.length)) === digits)
  )
}

export type DialSuggestion<Contact, Phone> = { contact: Contact; phone: Phone }

/**
 * Phones of contacts matching the entry, best first: those whose name matches before those whose
 * number does. Where the field is a dial pad (`spellsNames`), digits also spell names from two on.
 */
export function dialSuggestions<
  Phone extends { number: string; normalized_number: string },
  Contact extends { display_name: string; phones: Phone[] }
>(
  contacts: readonly Contact[],
  value: string,
  options: { spellsNames: boolean; minimumNumberDigits: number; limit: number }
): DialSuggestion<Contact, Phone>[] {
  const query = communicationQuery(value)
  const { text, digits } = query
  const named = searchesByName(text)
  if (options.limit <= 0 || (!named && digits.length < Math.min(2, options.minimumNumberDigits))) return []
  const keypadEntry = options.spellsNames && !named && !/[+*#]/.test(text)

  const nameMatches: DialSuggestion<Contact, Phone>[] = []
  const numberMatches: DialSuggestion<Contact, Phone>[] = []
  for (const contact of contacts) {
    const nameMatched =
      matchesName(query, contact.display_name) || (keypadEntry && spellsName(digits, contact.display_name))
    for (const phone of contact.phones) {
      if (nameMatched) {
        nameMatches.push({ contact, phone })
      } else if (
        digits.length >= options.minimumNumberDigits &&
        [phone.number, phone.normalized_number].some(number => matchesNumber(query, number))
      ) {
        numberMatches.push({ contact, phone })
      }
    }
    if (nameMatches.length >= options.limit) break
  }
  return [...nameMatches, ...numberMatches].slice(0, options.limit)
}
