import Combine
import Foundation

struct ModemDeckFoundMessage: Equatable { let id: Int64 }
struct Meta { let hasMore: Bool; let nextCursor: String }
struct ModemDeckFoundMessagesResponse { let messages: [ModemDeckFoundMessage]; let meta: Meta }

/// The server finds the messages 1 to 5 for "停", two at a time, and none for anything else.
@MainActor final class ModemDeckAPIClient {
    var asked: [String] = [], online = true
    var answers = AsyncStream<Void>.makeStream(), holds = false

    func searchMessages(_ text: String, lineID: String, cursor: String = "") async throws -> ModemDeckFoundMessagesResponse {
        asked.append([text, lineID, cursor].filter { !$0.isEmpty }.joined(separator: " "))
        if holds { for await _ in answers.stream { break } }
        guard online else { throw URLError(.notConnectedToInternet) }
        let start = Int64(cursor) ?? 1, all = text == "停" ? (start...5).map { ModemDeckFoundMessage(id: $0) } : []
        return .init(messages: Array(all.prefix(2)), meta: .init(hasMore: all.count > 2, nextCursor: all.count > 2 ? String(start + 2) : ""))
    }
}

// INSERT_PRODUCT_METHODS

/// What the list of messages shows below its conversations.
@MainActor struct Shown: Equatable, CustomStringConvertible {
    let ids: [Int64], note: String
    init(_ search: ModemDeckMessageSearch) {
        ids = search.found.map(\.id)
        note = search.searching ? "searching" : search.failed ? "failed" : search.hasMore ? "more" : ids.isEmpty ? "none" : ""
    }
    init(_ ids: [Int64], _ note: String) { self.ids = ids; self.note = note }
    nonisolated var description: String { "\(ids) \(note)" }
}

@main struct Tests {
    @MainActor static func main() async {
        let api = ModemDeckAPIClient(), search = ModemDeckMessageSearch(api: api)
        func check(_ ids: [Int64], _ note: String, _ line: UInt = #line) {
            precondition(Shown(search) == Shown(ids, note), "line \(line): \(Shown(search))")
        }
        func settle() async { for _ in 0..<50 { await Task.yield() } }
        /// SwiftUI runs the search in a task, which it cancels when something else is typed or the page goes away.
        func type(_ text: String, lineID: String = "") -> Task<Void, Never> {
            Task { await search.find(text.isEmpty ? nil : .init(text: text, lineID: lineID), after: .milliseconds(20)) }
        }

        // Nobody asks the server for every letter.
        let first = type("t")
        await settle()
        check([], "searching")
        first.cancel()
        await type("停").value
        precondition(api.asked == ["停"], "\(api.asked)")
        check([1, 2], "more")

        // Coming back from a conversation finds everything as it was left, further pages included.
        await search.more()
        check([1, 2, 3, 4], "more")
        await type("停").value
        check([1, 2, 3, 4], "more")
        await search.more()
        check([1, 2, 3, 4, 5], "")
        await search.more()
        precondition(api.asked == ["停", "停 3", "停 5"], "\(api.asked)")

        // What was found stays until the next answer is there. A line is part of what is looked for.
        api.holds = true
        let next = type("停", lineID: "B")
        try? await Task.sleep(for: .milliseconds(60))
        check([1, 2, 3, 4, 5], "searching")
        api.answers.continuation.yield()
        await next.value
        check([1, 2], "more")
        precondition(api.asked.last == "停 B")

        // More of the old text, when it comes at last, does not follow what is typed by then.
        let more = Task { await search.more() }
        await settle()
        let other = type("水")
        try? await Task.sleep(for: .milliseconds(60))
        api.answers.continuation.yield()
        api.answers.continuation.yield()
        await more.value; await other.value
        check([], "none")

        // No answer is not the same as nothing found, and can be asked again.
        api.holds = false; api.online = false
        await type("停").value
        check([], "failed")
        api.online = true
        await type("停").value
        check([1, 2], "more")
        api.online = false
        await search.more()
        check([1, 2], "failed")
        api.online = true
        await search.more()
        check([1, 2, 3, 4], "more")

        // Left before the answer came, it goes on when the page is back.
        api.holds = true
        let left = type("停", lineID: "A")
        try? await Task.sleep(for: .milliseconds(60))
        left.cancel()
        api.answers.continuation.yield()
        await left.value
        check([1, 2, 3, 4], "searching")
        api.answers = AsyncStream<Void>.makeStream(); api.holds = false
        await type("停", lineID: "A").value
        check([1, 2], "more")

        // Pulled down, the list asks once more, although nothing else is typed.
        let asked = api.asked.count
        await search.again()
        check([1, 2], "more")
        precondition(api.asked.count == asked + 1)

        await type("").value
        check([], "none")
        print("message search passed")
    }
}
