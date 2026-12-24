import Foundation

struct ModemDeckContact { let preferredLineId: String? }

// INSERT_PRODUCT_METHODS

@MainActor final class Controller {
    var bootstrap: ModemDeckBootstrap?
    // INSERT_CONTROLLER_METHODS
}
@MainActor final class Draft { var number = "", selectedLineID = "", lineSelectionOverridden = false }
@MainActor final class Dialer {
    let controller: Controller, draft = Draft()
    var matchedContact: ModemDeckContact?
    init(_ controller: Controller) { self.controller = controller }
    // INSERT_DIALER_METHODS
}
@MainActor final class NewMessage {
    let controller: Controller
    var selectedLineID = ""
    init(_ controller: Controller) { self.controller = controller }
    // INSERT_NEW_MESSAGE_METHODS
}

/// The app with its lines. SwiftUI runs `chooseLine` when a screen opens and when the usable lines change.
@MainActor final class App {
    enum Line { case works, doesNotAnswer, unplugged }
    let controller = Controller()
    lazy var dialer = Dialer(controller)
    lazy var message = NewMessage(controller)
    init() { set(["A": .works, "B": .works]); dialer.chooseLine(); message.chooseLine() }
    func set(_ states: [String: Line]) {
        let all = states.keys.sorted().map { id in
            let works = states[id] == .works
            return ModemDeckLine(
                id: id, phoneNumber: "", operatorName: "", servingOperatorName: "", registrationState: "home", roaming: false,
                deviceName: "", lineLabel: id, lineColor: nil, state: "registered", signalQuality: nil,
                capabilities: .init(modem: true, sim: true, voice: true, messaging: true, media: true, dial: works, answerCall: works,
                                    rejectCall: true, hangupCall: true, sendDtmf: true, sendMessage: works))
        }
        let calls = dialer.lines.map(\.id), messages = message.lines.map(\.id)
        controller.bootstrap = ModemDeckBootstrap(
            capabilities: .init(agentConnected: true, dial: true, message: true, wssAudio: true, deviceControl: true,
                                volteControl: true, vowifiControl: true, unavailableReasons: nil),
            lines: all.filter { states[$0.id] != .unplugged }, lineCatalog: all,
            lineSettings: .init(defaultLineId: "A", revision: 1), systemSettings: .init(language: "auto", revision: 1))
        if dialer.lines.map(\.id) != calls { dialer.chooseLine() }
        if message.lines.map(\.id) != messages { message.chooseLine() }
    }
}

@main struct Tests {
    @MainActor static func main() {
        for trouble in [App.Line.doesNotAnswer, .unplugged] {
            // The user picked line B and has not called or sent yet.
            let app = App()
            precondition(app.dialer.selectedLine?.id == "A" && app.message.selectedLine?.id == "A", "the app proposes the default line")
            app.dialer.draft.selectedLineID = "B"; app.dialer.draft.lineSelectionOverridden = true
            app.message.selectedLineID = "B"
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
        print("line choice passed")
    }
}
