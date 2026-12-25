import Foundation

/// How people are found by what is typed, in every list and in the dialer: any part of the name as written, its pinyin
/// from any syllable, its initials, or digits of a number however it is written. The Web applies the same rule.
struct ModemDeckPeopleSearch {
    /// As typed, trimmed and in lower case.
    private let text: String
    /// With a plain letter in it, all of it in pinyin. Without one, a name is only compared as written.
    private let letters: String
    /// The digits typed for a number.
    let digits: String
    /// With a letter in it, what is typed is a name; anything else may be a number.
    let isName: Bool

    init(_ typed: String) {
        text = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        isName = text.contains(where: \.isLetter)
        letters = ModemDeckNameForms.plain(text).contains { $0.isASCII && $0.isLetter } ? ModemDeckNameForms.words(of: text).joined() : ""
        digits = isName ? "" : text.filter(ModemDeckPhoneIdentity.isASCIIDigit)
    }

    /// Nothing is typed: a list then shows everybody, and suggestions nobody.
    var isEmpty: Bool { text.isEmpty }

    @MainActor func finds(name: String) -> Bool {
        // Somebody who is not saved goes by the number. Without a letter there is no pinyin to work out.
        guard name.utf8.contains(where: { $0 > UInt8(ascii: "@") }) else { return name.contains(text) }
        let forms = ModemDeckNameForms.of(name)
        return forms.written.contains(text) || (!letters.isEmpty &&
            (forms.initials.contains(letters) || forms.suffixes.contains { $0.hasPrefix(letters) }))
    }

    func finds(number: String) -> Bool {
        !digits.isEmpty && number.filter(ModemDeckPhoneIdentity.isASCIIDigit).contains(digits)
    }

    /// Somebody by the name that is shown and the number behind it.
    @MainActor func finds(name: String, number: String) -> Bool { finds(name: name) || finds(number: number) }

    /// The numbers of a contact count as saved and with their country code.
    func finds(_ phone: ModemDeckContactPhone) -> Bool {
        finds(number: phone.originalNumber) || finds(number: phone.canonicalE164 ?? "")
    }

    @MainActor func finds(_ contact: ModemDeckContact) -> Bool {
        finds(name: contact.displayName) || contact.phones.contains { finds($0) }
    }
}

extension [ModemDeckContact] {
    /// Everybody that what is typed finds, and everybody while nothing is.
    @MainActor func modemDeckFound(by typed: String) -> [ModemDeckContact] {
        let search = ModemDeckPeopleSearch(typed)
        return search.isEmpty ? self : filter { search.finds($0) }
    }
}

/// The forms of a name that are searched.
struct ModemDeckNameForms {
    let written: String
    /// Each word or pinyin syllable joined from that point to the end of the name, in plain letters and digits.
    let suffixes: [String]
    let initials: String

    private init(_ name: String) {
        written = name.lowercased()
        let words = Self.words(of: name)
        suffixes = words.indices.map { words[$0...].joined() }
        initials = String(words.compactMap(\.first))
    }

    /// The words of a name in plain letters and digits, and each Chinese character as its pinyin.
    static func words(of name: String) -> [Substring] {
        // A syllable begins beside a digit or a letter as well. Among themselves the characters stay together, since the
        // system knows how one reads in some words: 重庆 is Chongqing.
        var spaced = "", inChinese = false
        for scalar in name.unicodeScalars {
            if scalar.properties.isIdeographic != inChinese { spaced += " " }
            inChinese = scalar.properties.isIdeographic
            spaced.unicodeScalars.append(scalar)
        }
        return plain(spaced.applyingTransform(.mandarinToLatin, reverse: false) ?? spaced)
            .split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
    }

    /// Lower case without accents. Unicode does not take the stroke of the Vietnamese đ for one.
    static func plain(_ value: String) -> String {
        (value.applyingTransform(.stripDiacritics, reverse: false) ?? value).lowercased().replacingOccurrences(of: "đ", with: "d")
    }

    @MainActor private static var known: [String: ModemDeckNameForms] = [:]

    /// Converting names to pinyin is slow enough to keep the result across keystrokes.
    @MainActor static func of(_ name: String) -> ModemDeckNameForms {
        if let forms = known[name] { return forms }
        if known.count > 5_000 { known.removeAll() }
        let forms = ModemDeckNameForms(name)
        known[name] = forms
        return forms
    }
}
