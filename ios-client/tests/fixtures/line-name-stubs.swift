import Foundation

// INSERT_PRODUCT_METHODS

struct Record { let lineId: String }
struct Controller { let bootstrap: ModemDeckBootstrap? }
/// A row of the list of messages, with what it says about the line the conversation came over.
struct MessageRow {
    let thread: Record, controller: Controller
    // INSERT_MESSAGE_ROW
}

@main struct Tests {
    /// The names that rows show for records of line A and of line B, while some lines are in use. Both were at some time.
    static func names(inUse: [String]) -> [String?] {
        let all = ["A", "B"].map { id in
            ModemDeckLine(id: id, phoneNumber: "", operatorName: "", homeCountryIso: nil, servingOperatorName: "", registrationState: "home",
                          roaming: false, deviceName: "", lineLabel: id, lineColor: nil, state: "registered", signalQuality: nil, capabilities: nil)
        }
        let controller = Controller(bootstrap: ModemDeckBootstrap(
            capabilities: .init(agentConnected: true, dial: true, message: true, wssAudio: true, deviceControl: true,
                                volteControl: true, vowifiControl: true, unavailableReasons: nil),
            lines: all.filter { inUse.contains($0.id) }, lineCatalog: all,
            lineSettings: .init(defaultLineId: "A", revision: 1), systemSettings: .init(language: "auto", revision: 1)
        ))
        return ["A", "B"].map { MessageRow(thread: Record(lineId: $0), controller: controller).line?.displayName }
    }

    static func main() {
        precondition(names(inUse: ["A", "B"]) == ["A", "B"], "with several lines in use, every row names its own")
        precondition(names(inUse: ["A"]) == [nil, "B"], "the only line in use is not named, one that is gone is")
        precondition(names(inUse: []) == [nil, nil], "while the modem restarts, the names do not come up for a moment")
        print("line names passed")
    }
}
