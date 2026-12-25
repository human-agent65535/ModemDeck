import Combine
import Foundation

struct ModemDeckAPIClient {}
@MainActor final class ModemDeckCallsFilter {}
enum ModemDeckSectionForm {}
struct ModemDeckRecording {
    struct Call { let id: String }
    struct Segment { let id: String }
    let id: String, call: Call, segment: Segment
}
@MainActor final class ModemDeckRecordingPlayer {
    static var open: Set<String> = [], playing: Set<String> = [], paused: Set<String> = []
    private let segmentID: String
    init(api: ModemDeckAPIClient, callID: String, segmentID: String) {
        self.segmentID = segmentID
        Self.open.insert(segmentID)
    }
    func play() { Self.playing.insert(segmentID) }
    func pause() {
        Self.playing.remove(segmentID)
        Self.paused.insert(segmentID)
    }
    isolated deinit {
        Self.open.remove(segmentID)
        Self.playing.remove(segmentID)
    }
}

// INSERT_PRODUCT_METHODS

@main struct Tests {
    @MainActor static func main() {
        let navigation = ModemDeckSectionNavigation()
        let write = ModemDeckRoute.writeTo(number: "+12025550103", contactID: nil, lineID: "line")
        func play(_ id: String) {
            navigation.player(for: .init(id: id, call: .init(id: "call"), segment: .init(id: id)), api: .init()).play()
        }

        navigation.open(.call("a"))
        navigation.detailPath = [.recording("a1")]
        play("a1")
        precondition(navigation.path == [.call("a"), .recording("a1")], "one column shows the same pages in the same order")
        precondition(navigation.selection == .call("a") && navigation.detailPath == [.recording("a1")])
        precondition(ModemDeckRecordingPlayer.open == ["a1"])

        navigation.open(.call("b"))
        precondition(navigation.selection == .call("b") && navigation.detailPath.isEmpty, "the previous item's pages must go with it")
        precondition(ModemDeckRecordingPlayer.open.isEmpty, "a recording whose page is closed must not play on")
        precondition(ModemDeckRecordingPlayer.paused == ["a1"], "nor start to play once it is loaded")

        // Recordings has its own list; what was open in Calls waits underneath.
        navigation.detailPath = [write]
        navigation.path.append(.recordings)
        precondition(navigation.showsRecordings && navigation.selection == nil)
        navigation.open(.recording("r1"))
        navigation.path.append(write)
        precondition(navigation.selection == .recording("r1") && navigation.detailPath == [write])
        navigation.open(.recording("r2"))
        precondition(navigation.path == [.call("b"), write, .recordings, .recording("r2")])
        navigation.closeSelection()
        precondition(navigation.showsRecordings && navigation.selection == nil, "deleting a recording returns to its list")
        navigation.closeRecordings()
        precondition(navigation.selection == .call("b") && navigation.detailPath == [write])

        navigation.closeSelection()
        precondition(navigation.path.isEmpty)

        // Opening a page looks at every call on it, and staying at those that come in. Whatever covers the page or draws it
        // anew does not open it again.
        navigation.open(.call("m1"))
        precondition(navigation.unknown(["m1", "other"], on: .call("m1")) == ["m1", "other"])
        precondition(navigation.unknown(["m1", "other"], on: .call("m1")).isEmpty)
        navigation.path.append(write)
        navigation.path.removeLast()
        precondition(navigation.unknown(["m1", "other"], on: .call("m1")).isEmpty, "a page over it was closed")
        precondition(navigation.unknown(["m2", "m1", "other"], on: .call("m1")) == ["m2"], "one more came in")
        navigation.open(.call("other"))
        navigation.open(.call("m1"))
        precondition(navigation.unknown(["m2", "m1", "other"], on: .call("m1")).contains("m1"), "opened once more")
        navigation.closeSelection()

        // Only the recording in front plays. One with something over it waits where it was stopped.
        navigation.path = [.call("a"), .recording("a1")]
        play("a1")
        navigation.path.append(.recordings)
        precondition(ModemDeckRecordingPlayer.playing.isEmpty && ModemDeckRecordingPlayer.open == ["a1"], "managing recordings covers it")
        navigation.open(.recording("r1"))
        play("r1")
        precondition(ModemDeckRecordingPlayer.playing == ["r1"], "two recordings at once")
        navigation.closeRecordings()
        precondition(ModemDeckRecordingPlayer.playing.isEmpty && ModemDeckRecordingPlayer.open == ["a1"])
        play("a1")
        navigation.path.append(write)
        precondition(ModemDeckRecordingPlayer.playing.isEmpty, "a page over it")
        navigation.path.removeLast()
        play("a1")
        navigation.pausePlayback()
        precondition(ModemDeckRecordingPlayer.playing.isEmpty && ModemDeckRecordingPlayer.open == ["a1"], "another tab")
    }
}
