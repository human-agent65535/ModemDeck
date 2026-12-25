import Combine
import Foundation
import os

enum ModemDeckRoute: Hashable { case call(String) }

struct ModemDeckContactPhone: Hashable {
    let originalNumber: String, canonicalE164: String?
    var displayNumber: String { originalNumber }
}
struct ModemDeckContact: Identifiable, Hashable { let id: String, displayName: String, phones: [ModemDeckContactPhone] }
struct ModemDeckRecording: Hashable {
    let call: ModemDeckCallRecord
    var favorite = false
}
struct ModemDeckCallsStore {
    var calls: [ModemDeckCallRecord] = [], recordings: [ModemDeckRecording] = [], contacts: [ModemDeckContact] = []
}

// INSERT_PRODUCT_METHODS

@MainActor struct RecordingsPage {
    let store: ModemDeckCallsStore
    var query = "", lineFilter = "", favoriteOnly = false
    // INSERT_RECORDINGS_METHODS
}

@main struct Tests {
    /// Far enough from midnight for all of them to be of one day.
    static let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
    static let mom = "+12025550177", lin = "+12025550178"

    static func missed(_ id: String, _ minutesBefore: Double, number: String = mom, line: String = "main", read: Bool = false,
                       favorite: Bool = false, answered: Bool = false, direction: String = "incoming") -> ModemDeckCallRecord {
        ModemDeckCallRecord(id: id, lineId: line, direction: direction, remoteNumber: number, contactName: nil, contactId: nil,
                            startedAt: ModemDeckDateText.timestamp(noon.addingTimeInterval(-minutesBefore * 60), fractionalSeconds: false),
                            endedAt: nil, durationSeconds: answered ? 60 : 0, missed: !answered, read: read || answered, favorite: favorite, failureCode: nil)
    }
    static let three = [missed("m3", 1), missed("m2", 4), missed("m1", 7)]
    static let calledBack = missed("out", 10, answered: true, direction: "outgoing")

    static func ids(_ groups: [ModemDeckCallGroup]) -> [[String]] { groups.map { $0.calls.map(\.id) } }

    /// The time the processor worked, whatever else it had to do.
    static func work(_ job: () -> Void) -> Double {
        var start = timespec(), end = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &start)
        job()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &end)
        return Double(end.tv_sec - start.tv_sec) + Double(end.tv_nsec - start.tv_nsec) / 1e9
    }

    @MainActor static func main() {
        // From one number, on one line and day, with nothing between them. The rest have a row each, as does who hid the number.
        let history = three + [
            calledBack, missed("m0", 20), missed("other-line", 25, line: "travel"),
            missed("no-number-2", 30, number: ""), missed("no-number-1", 31, number: ""),
            missed("talk-2", 40, number: lin, answered: true), missed("talk-1", 41, number: lin, answered: true),
            missed("morning", 60), missed("last-night", 13 * 60), missed("last-evening", 14 * 60)
        ]
        let rows = [["m3", "m2", "m1"], ["out"], ["m0"], ["other-line"], ["no-number-2"], ["no-number-1"], ["talk-2"], ["talk-1"], ["morning"], ["last-night", "last-evening"]]
        precondition(ids(ModemDeckCallGroup.groups(of: history)) == rows)
        // The server lists them by when they ended.
        precondition(ids(ModemDeckCallGroup.groups(of: history.reversed())) == rows, "the order they come in must not matter")
        precondition(ids(ModemDeckCallGroup.groups(of: [missed("written-2", 1, number: "+1 (202) 555-0177"), missed("written-1", 2)])) == [["written-2", "written-1"]])

        // Not seen as long as one of them was not, a favorite once all of them are.
        let mixed = ModemDeckCallGroup.groups(of: [missed("a", 1, read: true, favorite: true), missed("b", 2)])[0]
        let done = ModemDeckCallGroup.groups(of: [missed("a", 1, read: true, favorite: true), missed("b", 2, read: true, favorite: true)])[0]
        precondition(mixed.unseen && !mixed.favorite && !done.unseen && done.favorite)
        precondition(!ModemDeckCallGroup.groups(of: [calledBack])[0].unseen, "only a missed call waits to be seen")

        // One more call leaves it the same row, with the time of the latest.
        let before = ModemDeckCallGroup.groups(of: three)[0], after = ModemDeckCallGroup.groups(of: [missed("m4", 0)] + three)[0]
        precondition(before.id == after.id && after.latest.id == "m4" && after.calls.count == 4)

        // What a filter leaves next to each other shares a row, in the list and on the page opened from it.
        var store = ModemDeckCallsStore(calls: history)
        let filter = ModemDeckCallsFilter()
        func shown(_ change: (ModemDeckCallsFilter) -> Void) -> [[String]] {
            let filter = ModemDeckCallsFilter()
            change(filter)
            return ids(filter.groups(in: store))
        }
        precondition(ids(filter.groups(in: store)) == rows)
        precondition(shown { $0.kind = "missed"; $0.lineID = "main" }.first == ["m3", "m2", "m1", "m0"])
        precondition(shown { $0.direction = "outgoing" } == [["out"]])
        precondition(shown { $0.lineID = "travel" } == [["other-line"]])
        store.recordings = [ModemDeckRecording(call: missed("talk-1", 41, number: lin, answered: true))]
        precondition(shown { $0.kind = "recorded" } == [["talk-1"]])
        store.calls = [missed("f3", 1, favorite: true), missed("f2", 2), missed("f1", 3, favorite: true)]
        precondition(shown { $0.favoriteOnly = true } == [["f3", "f1"]])

        store.calls = history
        for id in ["m3", "m2", "m1"] {
            precondition(filter.group(of: id, in: store)?.calls.map(\.id) == ["m3", "m2", "m1"], "any of its calls leads to the row")
        }
        filter.kind = "missed"
        precondition(filter.group(of: "m0", in: store)?.calls.map(\.id) == ["m3", "m2", "m1", "m0"], "the page is about the calls that the row stands for")
        filter.direction = "outgoing"
        precondition(filter.group(of: "m2", in: store)?.calls.map(\.id) == ["m3", "m2", "m1"], "a filter that hides the row leaves what is open as it is")
        precondition(filter.group(of: "gone", in: store) == nil)

        // Calls and recordings are found like people everywhere else.
        store.contacts = [ModemDeckContact(id: "mom", displayName: "妈妈示例", phones: [.init(originalNumber: "+1 202 555 0177", canonicalE164: mom)])]
        store.calls = [missed("from-mom", 1), missed("from-lin", 2, number: lin)]
        store.recordings = store.calls.map { ModemDeckRecording(call: $0) }
        for (typed, found) in [("mama", ["from-mom"]), ("mmsl", ["from-mom"]), ("555 0178", ["from-lin"]), ("", ["from-mom", "from-lin"]), ("nobody", [])] {
            precondition(shown { $0.query = typed }.flatMap(\.self) == found, "calls, \(typed)")
            precondition(RecordingsPage(store: store, query: typed).filteredRecordings.map(\.call.id) == found, "recordings, \(typed)")
        }

        // Typing does not hold up a long list. A number that nobody saved has no pinyin to look for, and the page beside the
        // list asks for the same rows once more.
        store.contacts = []
        store.calls = (0..<2_000).map { missed("stranger-\($0)", Double($0), number: "+861390000\(1_000 + $0)") }
        filter.kind = "all"
        filter.direction = "all"
        precondition(filter.groups(in: store).count == 2_000)
        let spelled = work { for number in 0..<2_000 { _ = ModemDeckPeopleSearch("m").finds(name: "妈妈\(number)") } }
        filter.query = "m"
        let typed = work { precondition(filter.groups(in: store).isEmpty) }
        precondition(typed * 3 < spelled, "\(typed) s for numbers, \(spelled) s for names")
        filter.query = "139"
        let first = work { precondition(filter.groups(in: store).count == 2_000) }
        let again = work { for _ in 0..<10 { precondition(filter.group(of: "stranger-7", in: store)?.id == "stranger-7") } }
        precondition(again < first, "\(first) s, then \(again) s for the same rows ten times")
        print("call rows passed")
    }
}
