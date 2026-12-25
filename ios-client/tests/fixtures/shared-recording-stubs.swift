import Foundation

struct ModemDeckRecording {
    struct Segment { let createdAt: String; let segmentIndex: Int }
    let segment: Segment
}
final class API: @unchecked Sendable {
    var reads = 0, fail = false
    func recordingAudio(callID: String, segmentID: String) async throws -> Data {
        reads += 1
        if fail { throw NSError(domain: "offline", code: 1) }
        return Data("ogg".utf8)
    }
}

@MainActor final class Player {
    let api = API(), callID = "call", segmentID = "segment"
    var download: Task<Data, Error>?, sharedFolder: URL?
    var errorMessage = ""
    // INSERT_PLAYER_METHODS
}

// INSERT_PRODUCT_METHODS

@main struct Tests {
    @MainActor static func main() async throws {
        // Whoever gets the file sees whom the call was with and when, in local time.
        let recorded = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 9, minute: 8, second: 7))!
        func name(_ person: String, segment: Int = 1) -> String {
            ModemDeckRecording(segment: .init(createdAt: ModemDeckDateText.timestamp(recorded, fractionalSeconds: true), segmentIndex: segment)).fileName(with: person)
        }
        for (person, segment, expected) in [
            ("妈妈", 1, "妈妈 2026-12-05 09.08.ogg"), ("妈妈", 2, "妈妈 2026-12-05 09.08 (2).ogg"), ("+1 202 555 0101", 1, "+1 202 555 0101 2026-12-05 09.08.ogg"),
            ("A/B: \"C\"", 1, "A-B- -C- 2026-12-05 09.08.ogg")
        ] {
            precondition(name(person, segment: segment) == expected, name(person, segment: segment))
        }

        // It is read once for playing and sharing. A read that failed is told, and the next one tries again.
        let player = Player()
        player.api.fail = true
        var file = await player.file(named: name("妈妈"))
        precondition(file == nil && !player.errorMessage.isEmpty)
        player.api.fail = false
        for person in ["妈妈", String(repeating: "长", count: 128)] {
            file = await player.file(named: name(person))
            precondition(file?.lastPathComponent == name(person) && player.errorMessage.isEmpty, player.errorMessage)
            let content = try Data(contentsOf: file!)
            precondition(content == Data("ogg".utf8))
        }
        _ = try await player.audio()
        precondition(player.api.reads == 2, "\(player.api.reads) reads")
        try FileManager.default.removeItem(at: player.sharedFolder!)
        print("shared recording passed")
    }
}
