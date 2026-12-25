import Foundation

// INSERT_PRODUCT_METHODS

struct Store { var contacts: [ModemDeckContact], conversations: [ModemDeckMessageThread] }
@MainActor struct ContactsPage {
    let store: Store
    var query = ""
    // INSERT_CONTACTS_METHODS
}
@MainActor struct MessagesPage {
    let store: Store
    var query = "", statusFilter = "all", lineFilter = "", favoriteOnly = false
    // INSERT_MESSAGES_METHODS
}

@main struct Tests {
    /// Whom somebody finds by what is typed, the same as on the Web (web/contract-tests/people-search.test.mjs).
    static let people = [
        ("林示例", "+1 202 555 0110"), ("Đặng Mẫu", "+1 202 555 0143"), ("示例2", "+1 202 555 0154"), ("98号 样本", "+1 202 555 0165"),
        ("测试20", "+1 202 555 0176")
    ]
    static let everybody = people.map(\.0)
    static let finds: [(String, [String])] = [
        ("示例", ["林示例", "示例2"]), ("林示", ["林示例"]), ("shili", ["林示例", "示例2"]), ("Lin Shi", ["林示例"]), ("lsl", ["林示例"]),
        ("dang", ["Đặng Mẫu"]), ("ĐẶNG", ["Đặng Mẫu"]), ("đm", ["Đặng Mẫu"]),
        // With a letter or a Chinese character in it, only names are compared, and digits with them.
        ("示例2", ["示例2"]), ("林示2", []), ("林shi", ["林示例"]), ("号 样", ["98号 样本"]),
        // Digits by themselves go for numbers, and for names as they are written.
        ("20", everybody), ("4", ["Đặng Mẫu", "示例2"]), ("98", ["98号 样本"]), ("3", ["Đặng Mẫu"]), ("555-0110", ["林示例"]),
        ("(202) 555 0154", ["示例2"]), ("+12025550165", ["98号 样本"]), ("202 555", everybody), ("linshixyz", []), ("0199", []),
        // Nothing is typed.
        (" ", everybody)
    ]

    /// The numbers as saved, and with their country code if that is something else.
    static func contact(_ name: String, _ numbers: (String, String?)...) -> ModemDeckContact {
        ModemDeckContact(
            id: name, displayName: name, avatar: nil,
            phones: numbers.map { .init(id: nil, label: "mobile", originalNumber: $0, canonicalE164: $1 ?? $0.filter { $0 != " " }, region: nil, primary: true) },
            favorite: false, notes: nil, preferredLineId: nil, revision: 1, createdAt: nil, updatedAt: nil
        )
    }

    @MainActor static func main() {
        let contacts = people.map { contact($0.0, ($0.1, nil)) }
        let threads = people.enumerated().map { index, person in
            let peer = person.1.filter { $0 != " " }
            return ModemDeckMessageThread(
                key: peer, lineId: "line", peer: peer, contactId: person.0, contactName: nil, lastMessageId: Int64(index + 1),
                lastTimestamp: "", lastContent: "See you", lastDeliveryStatus: nil, unreadCount: 0, firstUnreadMessageId: nil,
                markedUnread: false, favorite: false
            )
        }
        let store = Store(contacts: contacts, conversations: threads)
        for (typed, expected) in finds {
            let found = ContactsPage(store: store, query: typed).filteredContacts.map(\.displayName)
            precondition(found == expected, "contacts, \(typed): \(found)")
            let messages = MessagesPage(store: store, query: typed)
            let conversations = messages.filteredThreads.map(messages.displayName(for:))
            precondition(conversations == expected, "messages, \(typed): \(conversations)")
        }
        // A contact is found by a number as it was saved and with its country code.
        let local = contact("本地示例", ("130 0000 0110", "+8613000000110"))
        for typed in ["13000000110", "130-0000", "+86 130 0000 0110"] {
            precondition(ContactsPage(store: Store(contacts: [local], conversations: []), query: typed).filteredContacts.count == 1, typed)
        }

        // A pinyin syllable begins after a digit as well.
        for typed in ["hao", "hyb", "98hao"] {
            precondition(ContactsPage(store: store, query: typed).filteredContacts.map(\.displayName) == ["98号 样本"], typed)
        }

        // The system knows how a character reads in some words.
        let city = Store(contacts: [contact("重庆样本2", ("+1 202 555 0187", nil))], conversations: [])
        for typed in ["chongqing", "qingyang", "cqyb"] { precondition(ContactsPage(store: city, query: typed).filteredContacts.count == 1, typed) }

        // The dialer, as on the Web (web/contract-tests/dial-search.test.mjs).
        let dialed = [
            contact("示例联系人", ("+1 202 555 0101", nil)), contact("John Smith", ("+1 202 555 0177", nil), ("+44 20 7946 0000", nil)),
            contact("Zoë Ödegaard", ("+47 22 00 00 00", nil)), contact("Đỗ Mẫu", ("+84 90 000 0002", nil))
        ]
        func suggested(_ typed: String, onKeypad: Bool = true) -> [String] {
            dialed.modemDeckDialSuggestions(for: typed, onKeypad: onKeypad, limit: 20).map { "\($0.contact.displayName) \($0.phone.displayNumber)" }
        }
        func check(_ typed: String, _ expected: [String], onKeypad: Bool = true) {
            precondition(suggested(typed, onKeypad: onKeypad) == expected, "\(typed): \(suggested(typed, onKeypad: onKeypad))")
        }
        for typed in ["示例", "shili", "lianxi", "sl", "sllxr", "lxr", "ShiLi"] { check(typed, ["示例联系人 +1 202 555 0101"]) }
        check("xyz", [])
        // s=7 and l=5 are initials, 5646 spells "john", 76484 "smith", 963 "zoe" and 36 "do".
        check("75", ["示例联系人 +1 202 555 0101"])
        check("5646", ["John Smith +1 202 555 0177", "John Smith +44 20 7946 0000"])
        check("76484", ["John Smith +1 202 555 0177", "John Smith +44 20 7946 0000"])
        check("963", ["Zoë Ödegaard +47 22 00 00 00"])
        check("36", ["Đỗ Mẫu +84 90 000 0002"])
        check("0177", ["John Smith +1 202 555 0177"])
        // Two digits on the keys only spell. A service code is dialed, not spelled.
        check("20", [])
        check("*75#", [])
        // Only the keys have letters printed on them. Elsewhere one digit is enough for a number.
        check("5646", [], onKeypad: false)
        check("9", ["John Smith +44 20 7946 0000", "Đỗ Mẫu +84 90 000 0002"], onKeypad: false)
        print("people search passed")
    }
}
