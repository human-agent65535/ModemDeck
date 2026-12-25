import TinyPinyin from 'tiny-pinyin'

/**
 * How people are found by what is typed, in every list and in the dialer: any part of the name as
 * written, its pinyin from any syllable, its initials, or digits of a number however it is written.
 * The iOS app applies the same rule.
 */
export type CommunicationQuery = {
  /** As typed, trimmed and in lower case; empty means no search. */
  text: string
  /** With a plain letter in it, all of it in pinyin; without one, a name is only compared as written. */
  letters: string
  /** The digits typed for a number. */
  digits: string
}

/** With a letter in it, what is typed is a name; anything else may be a number. */
export function searchesByName(value: string): boolean {
  return /\p{L}/u.test(value)
}

export function communicationQuery(value: string): CommunicationQuery {
  const text = value.trim().toLocaleLowerCase()
  return {
    text,
    letters: /[a-z]/.test(withoutMarks(text)) ? plainWords(text).join('') : '',
    digits: searchesByName(text) ? '' : text.replace(/\D/g, '')
  }
}

/** Unicode does not take the stroke of the Vietnamese đ for a mark. */
function withoutMarks(value: string): string {
  return value.normalize('NFD').replace(/\p{M}/gu, '').toLowerCase().replaceAll('đ', 'd')
}

/** The words of a name in plain letters and digits, and each Chinese character as its pinyin. */
function plainWords(name: string): string[] {
  // Without collation data for Chinese the name is still searched as written.
  const spaced = /\p{Script=Han}/u.test(name) && TinyPinyin.isSupported()
    ? TinyPinyin.parse(name)
        .map(token => (token.type === 2 ? ` ${token.target} ` : token.source))
        .join('')
    : name
  return withoutMarks(spaced).split(/[^a-z0-9]+/).filter(Boolean)
}

type NameForms = {
  written: string
  /** Each word or pinyin syllable joined from that point to the end of the name. */
  suffixes: string[]
  initials: string
}

const forms = new Map<string, NameForms>()

/** Converting names to pinyin is slow enough to keep the result across keystrokes. */
export function nameForms(name: string): NameForms {
  const known = forms.get(name)
  if (known) return known
  const words = plainWords(name)
  const found = {
    written: name.toLocaleLowerCase(),
    suffixes: words.map((_, index) => words.slice(index).join('')),
    initials: words.map(word => word.charAt(0)).join('')
  }
  forms.set(name, found)
  return found
}

export function matchesName({ text, letters }: CommunicationQuery, name: string): boolean {
  const { written, suffixes, initials } = nameForms(name)
  return (
    written.includes(text) ||
    (letters.length > 0 &&
      (initials.includes(letters) || suffixes.some(suffix => suffix.startsWith(letters))))
  )
}

export function matchesNumber({ digits }: CommunicationQuery, number: string): boolean {
  return digits.length > 0 && number.replace(/\D/g, '').includes(digits)
}

/** Callers decide what an empty query means, since lists show everybody and suggestions nobody. */
export function matchesCommunicationQuery(
  query: CommunicationQuery,
  person: { names: ReadonlyArray<string | undefined>; numbers: readonly string[] }
): boolean {
  return (
    person.names.some(name => name && matchesName(query, name)) ||
    person.numbers.some(number => matchesNumber(query, number))
  )
}

/** The numbers of a contact count as saved and in full international form. */
export function matchesContact(
  query: CommunicationQuery,
  contact: { display_name: string; phones: ReadonlyArray<{ number: string; normalized_number: string }> }
): boolean {
  return matchesCommunicationQuery(query, {
    names: [contact.display_name],
    numbers: contact.phones.flatMap(phone => [phone.number, phone.normalized_number])
  })
}
