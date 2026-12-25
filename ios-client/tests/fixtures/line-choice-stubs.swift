import Foundation

struct ModemDeckContact { var id = "", preferredLineId: String? }
struct ModemDeckDialSuggestion {
    struct Phone { let id: String? }
    let contact: ModemDeckContact, phone = Phone(id: "phone")
}

// INSERT_PRODUCT_METHODS

@MainActor final class Calls {
    var call: String?, started: [String] = []
    func start(lineID: String, number: String, displayName: String, recording: Bool?) async { started.append("\(number) from \(lineID)") }
}
@MainActor final class Controller {
    var bootstrap: ModemDeckBootstrap?, dialDraft = Draft(), dialRequestRevision = 0, isOnline = true
    let callController = Calls()
    // INSERT_CONTROLLER_METHODS
}
@MainActor final class Draft { var number = "", selectedLineID = "", lineSelectionOverridden = false }
@MainActor final class Dialer {
    let controller: Controller
    var draft: Draft { controller.dialDraft }
    var matchedContact: ModemDeckContact?
    init(_ controller: Controller) { self.controller = controller }
    // INSERT_DIALER_METHODS
}
@MainActor final class DirectMessage {
    let controller: Controller, preferredLineID: String?
    var usedLineID = ""
    init(_ controller: Controller, preferredLineID: String?) { self.controller = controller; self.preferredLineID = preferredLineID }
    // INSERT_DIRECT_MESSAGE_METHODS
}
@MainActor final class NewMessage {
    struct Draft {
        struct Contact { let id: String, phoneID: String? }
        var typed = "", contact: Contact?, lineID = "", linePicked = false
    }
    enum Field { case recipient, content }
    let controller: Controller
    var draft = Draft(), focus: Field?, contacts: [String: ModemDeckContact] = [:]
    var chosen: ModemDeckDialSuggestion? { draft.contact.flatMap { contacts[$0.id] }.map { .init(contact: $0) } }
    init(_ controller: Controller) { self.controller = controller }
    func choose(preferring line: String?) {
        let contact = ModemDeckContact(id: "prefers \(line ?? "none")", preferredLineId: line)
        contacts[contact.id] = contact
        setRecipient(.init(contact: contact))
    }
    // INSERT_NEW_MESSAGE_METHODS
}

/// The app with its lines. SwiftUI runs `chooseLine` when a screen opens and when the usable lines change.
@MainActor final class App {
    enum Line { case works, doesNotAnswer, unplugged }
    let controller = Controller()
    lazy var dialer = Dialer(controller)
    lazy var message = NewMessage(controller)
    let defaultLine: String
    init(default line: String = "A") { defaultLine = line; set(["A": .works, "B": .works]); dialer.chooseLine(); message.chooseLine() }
    func set(_ states: [String: Line]) {
        let all = states.keys.sorted().map { id in
            let works = states[id] == .works
            return ModemDeckLine(
                id: id, phoneNumber: "", operatorName: "", homeCountryIso: nil, servingOperatorName: "", registrationState: "home", roaming: false,
                deviceName: "", lineLabel: id, lineColor: nil, state: "registered", signalQuality: nil,
                capabilities: .init(modem: true, sim: true, voice: true, messaging: true, media: true, dial: works, answerCall: works,
                                    rejectCall: true, hangupCall: true, sendDtmf: true, sendMessage: works))
        }
        let calls = dialer.lines.map(\.id), messages = message.lines.map(\.id)
        controller.bootstrap = ModemDeckBootstrap(
            capabilities: .init(agentConnected: true, dial: true, message: true, wssAudio: true, deviceControl: true,
                                volteControl: true, vowifiControl: true, unavailableReasons: nil),
            lines: all.filter { states[$0.id] != .unplugged }, lineCatalog: all,
            lineSettings: .init(defaultLineId: defaultLine, revision: 1), systemSettings: .init(language: "auto", revision: 1))
        if dialer.lines.map(\.id) != calls { dialer.chooseLine() }
        if message.lines.map(\.id) != messages { message.chooseLine() }
    }
}

@main struct Tests {
    /// "Call" on a call, a recording, a conversation or a contact that belongs to line B.
    @MainActor static func callsBack(while trouble: App.Line) async {
        let app = App(), controller = app.controller
        await controller.startCall(lineID: "B", number: "0311112222", displayName: "")
        precondition(controller.callController.started == ["0311112222 from B"] && controller.dialRequestRevision == 0)

        app.set(["A": .works, "B": trouble])
        await controller.startCall(lineID: "B", number: "0322223333", displayName: "")
        precondition(controller.callController.started.count == 1, "nothing goes out from another SIM")
        precondition(controller.dialRequestRevision == 1 && controller.dialDraft.number == "0322223333", "the dialer opens with the number")
        app.dialer.chooseLine()
        precondition(controller.dialDraft.selectedLineID == "B" && app.dialer.selectedLine == nil, "and shows which line cannot call")

        // The system asks for another call (from Phone Recents). It names no line, so the app proposes one.
        controller.requestDial(number: "0344445555"); app.dialer.chooseLine()
        precondition(controller.dialRequestRevision == 2 && app.dialer.selectedLine?.id == "A")
    }

    @MainActor static func main() async {
        await callsBack(while: .doesNotAnswer)
        await callsBack(while: .unplugged)

        // A contact that follows the default line, which is not the first one.
        let follows = App(default: "B"), calls = follows.controller.callController
        precondition(follows.dialer.selectedLine?.id == "B", "the dialer proposes the default line")
        precondition(DirectMessage(follows.controller, preferredLineID: "").line?.id == "B")
        await follows.controller.startCall(lineID: "", number: "0366667777", displayName: "")
        precondition(calls.started == ["0366667777 from B"])
        follows.set(["A": .works, "B": .doesNotAnswer])
        await follows.controller.startCall(lineID: "", number: "0377778888", displayName: "")
        follows.dialer.chooseLine()
        precondition(calls.started.count == 1 && follows.dialer.selectedLine?.id == "A", "the dialer proposes another line first")

        // "Send Message" in the dialer goes out from the line picked there.
        let writes = App()
        writes.dialer.matchedContact = ModemDeckContact(preferredLineId: "A")
        precondition(DirectMessage(writes.controller, preferredLineID: writes.dialer.messageLineID).line?.id == "A")
        writes.dialer.draft.selectedLineID = "B"; writes.dialer.draft.lineSelectionOverridden = true
        precondition(DirectMessage(writes.controller, preferredLineID: writes.dialer.messageLineID).line?.id == "B")

        // A message to the other side of a call, or one that was not sent, belongs to line B.
        for trouble in [App.Line.doesNotAnswer, .unplugged] {
            let app = App(), page = DirectMessage(app.controller, preferredLineID: "B")
            precondition(page.line?.id == "B" && page.lineReady)
            app.set(["A": .works, "B": trouble])
            precondition(page.line?.id == "B" && !page.lineReady, "the page keeps its line, and nothing goes out from another SIM")
            app.set(["A": trouble, "B": trouble])
            precondition(page.line?.id == "B" && !page.lineReady)
        }
        let removed = DirectMessage(App().controller, preferredLineID: "a line the account no longer has")
        precondition(removed.line?.id == "A" && removed.lineReady)
        // Opened for no line in particular, it sends from the default one, which fails there and then.
        let fails = App(), sends = DirectMessage(fails.controller, preferredLineID: "")
        sends.usedLineID = sends.line!.id
        fails.set(["A": .doesNotAnswer, "B": .works])
        precondition(sends.line?.id == "A" && !sends.lineReady, "what was not sent stays on the page")

        // Nobody chose a default line.
        let any = App(default: "")
        await any.controller.startCall(lineID: "", number: "0388889999", displayName: "")
        precondition(any.controller.callController.started == ["0388889999 from A"])

        for trouble in [App.Line.doesNotAnswer, .unplugged] {
            // The user picked line B and has not called or sent yet.
            let app = App()
            precondition(app.dialer.selectedLine?.id == "A" && app.message.selectedLine?.id == "A", "the app proposes the default line")
            app.dialer.draft.selectedLineID = "B"; app.dialer.draft.lineSelectionOverridden = true
            app.message.draft.lineID = "B"
            app.set(["A": .works, "B": trouble])
            precondition(app.dialer.selectedLine == nil && app.message.selectedLine == nil,
                         "nothing may go out from another SIM than the one that was picked")
            app.set(["A": .works, "B": .works])
            precondition(app.dialer.selectedLine?.id == "B" && app.message.selectedLine?.id == "B", "the picked line is back")

            // Nobody picked a line: calls go out from one that works, and from the default as soon as it does.
            let other = App()
            other.set(["A": trouble, "B": .works])
            precondition(other.dialer.selectedLine?.id == "B")
            other.set(["A": .works, "B": .works])
            precondition(other.dialer.selectedLine?.id == "A")
        }
        // A contact has a line of its own.
        let app = App()
        app.dialer.matchedContact = ModemDeckContact(preferredLineId: "B"); app.dialer.chooseLine()
        precondition(app.dialer.selectedLine?.id == "B")
        app.message.choose(preferring: "B")
        precondition(app.message.selectedLine?.id == "B" && app.message.focus == .content)
        app.message.choose(preferring: nil)
        precondition(app.message.selectedLine?.id == "A", "nobody asked for line B for this one")
        app.message.choose(preferring: "B"); app.message.setRecipient(nil)
        precondition(app.message.selectedLine?.id == "A" && app.message.focus == .recipient)
        app.message.draft.lineID = "B"; app.message.draft.linePicked = true
        app.message.choose(preferring: "A")
        precondition(app.message.selectedLine?.id == "B", "picked by hand")
        for trouble in [App.Line.doesNotAnswer, .unplugged] {
            let app = App()
            app.set(["A": .works, "B": trouble])
            app.message.choose(preferring: "B")
            precondition(app.message.draft.lineID == "B" && app.message.selectedLine == nil, "it does not go out from another SIM unasked")
        }
        // The default line was away when a new message was begun and left. It is back when the form is opened again.
        let away = App()
        away.set(["A": .doesNotAnswer, "B": .works])
        let form = NewMessage(away.controller)
        form.chooseLine(anew: true)
        precondition(form.selectedLine?.id == "B")
        away.set(["A": .works, "B": .works]); form.chooseLine()
        precondition(form.selectedLine?.id == "B", "not while somebody writes")
        form.chooseLine(anew: true)
        precondition(form.selectedLine?.id == "A", "nobody asked for line B")
        form.draft.lineID = "B"; form.draft.linePicked = true; form.chooseLine(anew: true)
        precondition(form.selectedLine?.id == "B", "picked by hand")
        print("line choice passed")
    }
}
