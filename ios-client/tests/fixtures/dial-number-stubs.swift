import Combine
import Foundation

// INSERT_PRODUCT_METHODS

@MainActor final class Calls: ObservableObject {
    struct Call { let callID: String }
    @Published var call: Call?
    var canStart = true, errorMessage = "", started: [String] = []
    /// The call is on the screen from here on. The server has not read its number yet.
    func start(lineID: String, number: String, displayName: String, recording: Bool?, reportsFailureInline: Bool) async {
        started.append("\(displayName) at \(number)")
        call = errorMessage.isEmpty ? Call(callID: "prepared \(started.count)") : nil
    }
}
@MainActor final class Dialer {
    struct Line { let id: String }
    struct Controller { let isOnline = true }
    @MainActor final class Store { var contacts: [ModemDeckContact] = [] }
    @MainActor final class Draft {
        var number = "", recording = false, recordingInitialized = false
        func clear() { number = "" }
    }
    /// The SIM of another country than the numbers.
    let selectedLine: Line? = Line(id: "cn")
    let controller = Controller(), callController = Calls(), contactsStore = Store(), draft = Draft()
    var validationAttempted = false
    // INSERT_DIALER_METHODS

    /// One call after another: there is no second one beside a call.
    func dial(_ number: String) async -> String {
        callController.call = nil
        await settled()
        draft.number = number
        let calls = callController.started.count
        startCall()
        while callController.started.count == calls { await Task.yield() }
        await settled()
        return callController.started[calls]
    }
    func settled() async { for _ in 0..<200 { await Task.yield() } }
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
        // What the server refuses once the call is to go out stays, to be completed, and so does what nothing came of.
        for (result, left) in [(nil, "2025550199"), (Calls.Call(callID: "call"), "")] {
            _ = await dialer.dial("2025550199")
            precondition(dialer.draft.number == "2025550199", "It stays while the call is prepared")
            dialer.callController.call = result
            await dialer.settled()
            precondition(dialer.draft.number == left, "\(String(describing: result)): \(dialer.draft.number)")
        }
        dialer.callController.errorMessage = "No microphone"
        _ = await dialer.dial("2025550199")
        precondition(dialer.draft.number == "2025550199")
        print("dialed number passed")
    }
}
