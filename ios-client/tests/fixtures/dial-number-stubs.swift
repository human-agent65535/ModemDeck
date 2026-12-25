import Foundation

// INSERT_PRODUCT_METHODS

@MainActor final class Calls {
    var canStart = true, call: String?, errorMessage = "", started: [String] = []
    func start(lineID: String, number: String, displayName: String, recording: Bool?, reportsFailureInline: Bool) async {
        started.append("\(displayName) at \(number)")
    }
}
@MainActor final class Dialer {
    struct Line { let id: String }
    struct Controller { let isOnline = true }
    @MainActor final class Store { var contacts: [ModemDeckContact] = [] }
    @MainActor final class Draft {
        var number = "", recording = false, recordingInitialized = false
        func clear() {}
    }
    /// The SIM of another country than the numbers.
    let selectedLine: Line? = Line(id: "cn")
    let controller = Controller(), callController = Calls(), contactsStore = Store(), draft = Draft()
    var validationAttempted = false
    // INSERT_DIALER_METHODS

    func dial(_ number: String) async -> String {
        draft.number = number
        let calls = callController.started.count
        startCall()
        while callController.started.count == calls { await Task.yield() }
        return callController.started[calls]
    }
}

@main struct Tests {
    static func phone(_ saved: String, _ full: String?) -> ModemDeckContactPhone {
        ModemDeckContactPhone(id: saved, label: "mobile", originalNumber: saved, canonicalE164: full, region: "US", primary: false)
    }
    static func contact(_ name: String, _ phones: [ModemDeckContactPhone]) -> ModemDeckContact {
        ModemDeckContact(id: name, displayName: name, avatar: nil, phones: phones, favorite: false, notes: nil,
                         preferredLineId: nil, revision: nil, createdAt: nil, updatedAt: nil)
    }

    @MainActor static func main() async {
        let dialer = Dialer()
        dialer.contactsStore.contacts = [
            contact("Neighbour", [phone("+1 202 555 0101", "+12025550101"), phone("202 555 0177", "+12025550177")]),
            contact("Shop", [phone("202 555 0188", "+12025550188")]), contact("Shop too", [phone("(202) 555-0188", "+12025550188")])
        ]
        // Whoever is named is called, whichever way the number is entered.
        for entered in ["2025550177", "202-555-0177", "+12025550177", "+1 (202) 555-0177"] {
            let called = await dialer.dial(entered)
            precondition(called == "Neighbour at +12025550177", "\(entered): \(called)")
        }
        // Nobody is named: the number goes out as it was entered, for the country of the line.
        for entered in ["2025550199", "2025550188"] {
            let called = await dialer.dial(entered)
            precondition(called == "\(entered) at \(entered)", called)
        }
        print("dialed number passed")
    }
}
