import Combine
import Foundation
import os

enum ModemDeckDateText {
    static func date(_ value: String) -> Date? { ISO8601DateFormatter().date(from: value) }
    static func timestamp(_ date: Date, fractionalSeconds: Bool) -> String { ISO8601DateFormatter().string(from: date) }
}

// INSERT_PRODUCT_METHODS

/// The server's side of a send. It notes every request it passes to the modem and never passes one on twice;
/// what it cannot pass on at all, it refuses without a note.
@MainActor final class ModemDeckAPIClient {
    enum Line { case works, unplugged, modemRefuses, answerLost, noNetwork }
    var line = Line.works
    /// Servers up to v1.27.7 do not say what became of a failed send.
    var saysOutcome = true
    /// The messages that left the modem.
    private(set) var sent: [String] = []
    private var notes: [String: String] = [:]

    private func refusal(_ status: Int, _ code: String, _ outcome: String) -> ModemDeckAPIError {
        let answer = saysOutcome ? #"{"code":"\#(code)","message":"developer text","outcome":"\#(outcome)"}"# : #"{"code":"\#(code)","message":"developer text"}"#
        return .server(status: status, code: code, body: ModemDeckServerError.decode(Data(answer.utf8)))
    }

    func sendMessage(lineID: String, to peer: String, content: String, requestID: String) async throws -> ModemDeckMessage {
        if line == .noNetwork { throw URLError(.timedOut) }
        // The line is looked up before the request is.
        if line == .unplugged { throw refusal(404, "not_found", "not_sent") }
        switch notes[requestID] {
        case "sent": break
        case let note?: throw refusal(409, note, note == "request_failed" ? "not_sent" : "unknown")
        case nil:
            if line == .modemRefuses { notes[requestID] = "request_failed"; throw refusal(503, "communications_unavailable", "not_sent") }
            sent.append(content)
            notes[requestID] = line == .answerLost ? "request_indeterminate" : "sent"
            if line == .answerLost { throw URLError(.timedOut) }
        }
        return ModemDeckMessage(id: Int64(100 + sent.count), lineId: lineID, peer: peer, direction: "outgoing", content: content,
                                timestamp: "2026-12-25T10:00:00Z", type: 2, status: 0, state: nil, deliveryStatus: "submitted")
    }
    // INSERT_API_METHODS

    // What the phone keeps when the app is closed.
    var stored = Data("[]".utf8)
    func cachedOutbox() -> [ModemDeckOutgoingMessage] { (try? JSONDecoder().decode([ModemDeckOutgoingMessage].self, from: stored)) ?? [] }
    func cacheOutbox(_ outbox: [ModemDeckOutgoingMessage]) { stored = try! JSONEncoder().encode(outbox) }
}

@main struct Tests {
    /// The app with one message somebody is trying to send.
    @MainActor final class Phone {
        let api = ModemDeckAPIClient()
        lazy var outbox = ModemDeckMessageOutbox(api: api)
        func tapSend(while line: ModemDeckAPIClient.Line, _ content: String = "hello", attempt: String = "attempt") async {
            api.line = line
            _ = try? await outbox.deliver(lineID: "line", to: "+8613000000102", content: content, attempt: attempt)
        }
        func restartApp() { outbox = ModemDeckMessageOutbox(api: api) }
        /// What stands below the message; nil once the server lists it.
        var bubble: ModemDeckDelivery? { outbox.messages.first?.delivery }
    }

    /// A send whose answer does not come, then one that ends another way.
    @MainActor static func unanswered(then line: ModemDeckAPIClient.Line, restart: Bool = false) async -> Phone {
        let phone = Phone()
        await phone.tapSend(while: .answerLost)
        precondition(phone.bubble == .unconfirmed, "no answer does not mean that it was not sent")
        if restart { phone.restartApp() }
        await phone.tapSend(while: line)
        return phone
    }

    static func listed(_ id: Int64, _ content: String, incoming: Bool = false, _ status: String = "delivered", _ time: String = "2026-12-25T10:00:00Z") -> ModemDeckMessage {
        ModemDeckMessage(id: id, lineId: "line", peer: "+8613000000102", direction: incoming ? "incoming" : "outgoing", content: content,
                         timestamp: time, type: incoming ? 1 : 2, status: 0, state: nil, deliveryStatus: incoming ? "" : status)
    }

    static func thread(_ peer: String, _ lastID: Int64, _ content: String, _ status: String, _ time: String) -> ModemDeckMessageThread {
        ModemDeckMessageThread(key: "line:" + peer, lineId: "line", peer: peer, contactId: nil, contactName: nil, lastMessageId: lastID, lastTimestamp: time,
                               lastContent: content, lastDeliveryStatus: status, unreadCount: 0, firstUnreadMessageId: nil, markedUnread: false, favorite: false)
    }

    /// What is written in New Message, closing the form at any time.
    @MainActor static func newMessage() async {
        let api = ModemDeckAPIClient(), outbox = ModemDeckMessageOutbox(api: api), drafts = ModemDeckNewMessageDrafts()
        outbox.onSettled = drafts.settled
        func send(_ draft: ModemDeckNewMessageDraft, while line: ModemDeckAPIClient.Line) async {
            api.line = line
            _ = try? await outbox.deliver(lineID: draft.lineID, to: draft.typed, content: draft.content, attempt: draft.attempt)
        }
        let written = drafts.draft(for: "")
        written.typed = "+8613000000102"; written.lineID = "B"; written.content = "half written"
        let reopened = drafts.draft(for: "")
        precondition([reopened.typed, reopened.lineID, reopened.content] == ["+8613000000102", "B", "half written"], "it is there when the form opens again")

        // Opened for somebody in particular: not with what was meant for someone else, which is still there afterwards.
        let other = drafts.draft(for: "+8613000000188")
        precondition([other.typed, other.lineID, other.content] == ["+8613000000188", "", ""])
        other.content = "for the other one"
        precondition(drafts.draft(for: "").content == "half written" && drafts.draft(for: "+8613000000188").content == "for the other one")
        other.typed = "+8613000000199"
        precondition(drafts.draft(for: "+8613000000188").typed == "+8613000000188", "the form shows who it was opened for")

        // Refused: it stays to be corrected. An unchanged one is the same message, a changed one is another.
        let first = written.attempt
        await send(written, while: .unplugged)
        outbox.remove(first)
        precondition(drafts.draft(for: "").content == "half written" && written.attempt == first)
        written.content = "written"
        precondition(written.attempt != first)
        // No answer, then sent from its conversation: the form does not offer it again.
        await send(written, while: .noNetwork)
        precondition(drafts.draft(for: "").content == "written")
        await send(written, while: .works)
        let next = drafts.draft(for: "")
        precondition([next.typed, next.lineID, next.content] == ["", "", ""] && api.sent == ["written"], "sent, so the form is empty")
        // Deleted in its conversation, or taken back to be written again there: it is the same message, so the form does not keep it.
        next.typed = "+8613000000102"; next.content = "next"
        await send(next, while: .noNetwork)
        outbox.discard(next.attempt)
        precondition(drafts.draft(for: "").content.isEmpty, "deleted in its conversation")
        drafts.draft(for: "").content = "last"
        drafts.clear()
        precondition(drafts.draft(for: "").content.isEmpty, "unpaired")
    }

    /// Whom a new message goes to: a number as it is typed, or somebody from the contacts.
    @MainActor static func recipient() {
        func phone(_ id: String, _ written: String, _ canonical: String?) -> ModemDeckContactPhone {
            .init(id: id, label: "mobile", originalNumber: written, canonicalE164: canonical, region: nil, primary: false)
        }
        func mother(_ phones: ModemDeckContactPhone...) -> [ModemDeckContact] {
            [ModemDeckContact(id: "mom", displayName: "妈妈", avatar: nil, phones: phones, favorite: false, notes: nil,
                              preferredLineId: nil, revision: nil, createdAt: nil, updatedAt: nil)]
        }
        var contacts = mother(phone("home", "130 0000 0101", "+8613000000101"), phone("carrier", "10086", nil)), threads: [ModemDeckMessageThread] = []
        let draft = ModemDeckNewMessageDraft(recipient: "")
        draft.lineID = "line"
        func check(_ number: String?, _ shown: String?, _ why: String = "", _ line: UInt = #line) {
            let chosen = draft.chosen(in: contacts)
            precondition(draft.recipient(in: contacts, threads: threads) == number && chosen?.phone.displayNumber == shown, "line \(line) \(why)")
        }
        draft.typed = " 130 0000 0101 "
        check("130 0000 0101", nil)
        for name in ["", "mama", "妈", "妈妈2"] {
            draft.typed = name
            check(nil, nil, "a name is not a number to send to: \(name)")
        }
        let typed = draft.attempt
        draft.contact = .init(id: "mom", phoneID: "home")
        check("+8613000000101", "130 0000 0101", "with the country code: another SIM may send it")
        precondition(draft.attempt != typed)
        draft.contact = .init(id: "mom", phoneID: "carrier")
        check("10086", "10086")

        // The form is closed, and the contact gets another number, or loses this one.
        contacts = mother(phone("home", "130 0000 0102", "+8613000000102"))
        check(nil, nil, "that number is gone, so somebody has to be chosen again")
        draft.contact = .init(id: "mom", phoneID: "home")
        check("+8613000000102", "130 0000 0102")
        contacts = []
        check(nil, nil)

        // A sender of notices has no country in its conversation. On another line there is none with it.
        contacts = mother(phone("home", "10690000005", "+8610690000005"))
        threads = [thread("10690000005", 7, "【银行】", "", "2026-12-25T10:00:00Z")]
        check("10690000005", "10690000005")
        draft.lineID = "other"
        check("+8610690000005", "10690000005")
    }

    @MainActor static func main() async {
        await sends()
        await newMessage()
        recipient()
        conversation()
        list()
        print("outbox passed")
    }

    @MainActor static func sends() async {
        // The answer is lost, the retry is refused because the line is just out of service, then it works again.
        let lost = await unanswered(then: .unplugged)
        precondition(lost.bubble == .unconfirmed, "refusing the second attempt says nothing about the first")
        await lost.tapSend(while: .works)
        precondition(lost.api.sent == ["hello"], "the other side must not get the message twice: \(lost.api.sent)")
        precondition(lost.bubble == .possiblySent, "the server says that it cannot find out")
        await lost.tapSend(while: .works)
        precondition(lost.api.sent == ["hello", "hello"] && lost.bubble == nil, "told so, the user sends another one")

        // The same when the app was closed in between.
        let closed = await unanswered(then: .unplugged, restart: true)
        precondition(closed.bubble == .unconfirmed)
        await closed.tapSend(while: .works)
        precondition(closed.api.sent == ["hello"], "closing the app must not make it forget the first attempt")

        // Refused for certain: not sent, and the next tap sends it.
        for line in [ModemDeckAPIClient.Line.unplugged, .modemRefuses] {
            let refused = Phone()
            await refused.tapSend(while: line)
            precondition(refused.bubble == .failed && refused.api.sent.isEmpty, "\(line)")
            await refused.tapSend(while: .works)
            precondition(refused.bubble == nil && refused.api.sent == ["hello"], "\(line)")
        }

        // No network, more than once: still nobody knows, and it goes out once.
        let offline = Phone()
        await offline.tapSend(while: .noNetwork)
        await offline.tapSend(while: .noNetwork)
        precondition(offline.bubble == .unconfirmed)
        await offline.tapSend(while: .works)
        precondition(offline.bubble == nil && offline.api.sent == ["hello"])

        // A server that does not say what became of it: only a clear refusal is one.
        let earlier = Phone()
        earlier.api.saysOutcome = false
        await earlier.tapSend(while: .modemRefuses)
        precondition(earlier.bubble == .unconfirmed, "503 alone does not say that it was not sent")
        await earlier.tapSend(while: .works)
        precondition(earlier.bubble == nil && earlier.api.sent == ["hello"], "the server knows the first one never left")
        let earlierUnplugged = Phone()
        earlierUnplugged.api.saysOutcome = false
        await earlierUnplugged.tapSend(while: .unplugged)
        precondition(earlierUnplugged.bubble == .failed)

        // The very first message did not go out, and later the other side writes. It does not stay the last one for good.
        let first = Phone()
        await first.tapSend(while: .unplugged)
        precondition(reads([listed(1, "a", incoming: true)], first.outbox.messages) == ["hello:failed", "a:"])

        // The app was closed while a message was on its way.
        let killed = Phone()
        killed.api.stored = Data(#"[{"id":"a","requestID":"a","lineID":"line","peer":"+8613000000102","content":"hello","state":{"sending":{}},"mayHaveBeenSent":false}]"#.utf8)
        precondition(killed.bubble == .unconfirmed)
        // Kept by a version that called every failure failed.
        let updated = Phone()
        updated.api.stored = Data(#"[{"id":"a","requestID":"a-kept","lineID":"line","peer":"+8613000000102","content":"hello","state":{"failed":{"reason":"x"}}}]"#.utf8)
        precondition(updated.bubble == .unconfirmed && updated.outbox.messages[0].requestID == "a-kept")
        await updated.tapSend(while: .unplugged, attempt: "a")
        precondition(updated.bubble == .unconfirmed && updated.outbox.messages[0].requestID == "a-kept", "it may have gone out before the update")
        // The same version, told that the server cannot find out: the next try is a new message, and nothing is known against it.
        let askedAgain = Phone()
        askedAgain.api.stored = Data(#"[{"id":"a","requestID":"a-new","lineID":"line","peer":"+8613000000102","content":"hello","state":{"possiblySent":{}}}]"#.utf8)
        precondition(askedAgain.bubble == .possiblySent)
        await askedAgain.tapSend(while: .unplugged, attempt: "a")
        precondition(askedAgain.bubble == .failed, "refused for certain, so it did not go out")
    }

    static func outgoing(
        _ content: String, _ state: ModemDeckOutgoingMessage.State, after: Int64?, at time: String = "2026-12-25T12:00:00Z", to peer: String = "+86 130 0000 0102"
    ) -> ModemDeckOutgoingMessage {
        ModemDeckOutgoingMessage(id: ModemDeckOutgoingMessage.newAttempt(), requestID: "r", lineID: "line", peer: peer, content: content, state: state,
                                 mayHaveBeenSent: false, triedAt: ModemDeckDateText.date(time), after: after)
    }

    /// A conversation as it reads: "content: what stands below it", with "again" where the same text went out later.
    static func reads(_ messages: [ModemDeckMessage], _ outbox: [ModemDeckOutgoingMessage] = []) -> [String] {
        ModemDeckConversationEntry.conversation(messages, outbox: outbox)
            .map { "\($0.content):\($0.delivery?.rawValue ?? "")\($0.repeated ? " again" : "")" }
    }

    static func conversation() {
        let failed = ModemDeckOutgoingMessage.State.failed(reason: "")
        precondition(reads([listed(1, "a"), listed(2, "b", incoming: true)], [outgoing("c", failed, after: 2)]) == ["a:delivered", "b:", "c:failed"])
        precondition(reads([listed(1, "a"), listed(2, "b", incoming: true)], [outgoing("c", failed, after: 1)]) == ["a:delivered", "c:failed", "b:"],
                     "what stopped stays where it was tried")
        precondition(reads([listed(1, "a"), listed(2, "b", incoming: true)], [outgoing("c", .sending, after: 1)]).last == "c:sending", "what is on its way stands last")
        precondition(reads([listed(1, "a")], [outgoing("c", .unconfirmed, after: nil)]).last == "c:unconfirmed", "kept by a version that did not note its place")
        // Nothing can be done about a message while it is on its way.
        for (state, open) in [(ModemDeckOutgoingMessage.State.sending, false), (failed, true), (.unconfirmed, true), (.possiblySent, true)] {
            let entry = ModemDeckConversationEntry.conversation([], outbox: [outgoing("c", state, after: 1)])[0]
            precondition(entry.canBeTakenBack == open && entry.canBeSentAgain == open, "\(state)")
        }
        // Both kinds of failure alike: once the same text went out or may have gone out again, there is nothing left to do.
        precondition(reads([listed(1, "a", "failed"), listed(2, "x", incoming: true)]) == ["a:failed", "x:"])
        precondition(reads([listed(1, "a", "failed"), listed(2, "a")]) == ["a:failed again", "a:delivered"])
        precondition(reads([listed(1, "a", "failed"), listed(2, "a", incoming: true)]) == ["a:failed", "a:"], "the other side writing the same is not a second try")
        precondition(reads([listed(1, "a", "failed")], [outgoing("a", .sending, after: 1)]) == ["a:failed again", "a:sending"])
        precondition(reads([listed(2, "a")], [outgoing("a", failed, after: 1)]) == ["a:failed again", "a:delivered"])
        for later in [ModemDeckOutgoingMessage.State.sending, .unconfirmed, .possiblySent] {
            for earlier in [failed, .unconfirmed, .possiblySent] {
                precondition(reads([], [outgoing("a", earlier, after: 1), outgoing("a", later, after: 1)]).first?.hasSuffix(" again") == true, "\(earlier) \(later)")
            }
        }
        // A later try that certainly did not go out settles nothing about one that may have: asking again about
        // that one is safe, and sending the later one again could deliver the text twice.
        precondition(reads([], [outgoing("a", .unconfirmed, after: 1), outgoing("a", failed, after: 1)]) == ["a:unconfirmed", "a:failed"])
        precondition(reads([listed(2, "a", "failed")], [outgoing("a", .possiblySent, after: 1)]) == ["a:possiblySent", "a:failed"])
        precondition(reads([], [outgoing("a", failed, after: 1), outgoing("a", failed, after: 1)]) == ["a:failed again", "a:failed"])
        precondition(reads([], [outgoing("a", .unconfirmed, after: 1), outgoing("a", failed, after: 1), outgoing("a", .sending, after: 1)])
                     == ["a:unconfirmed again", "a:failed again", "a:sending"])
    }

    static func list() {
        let threads = [
            thread("+8613000000104", 9, "new", "", "2026-12-25T11:00:00Z"),
            thread("+8613000000102", 8, "old", "submitted", "2026-12-24T09:00:00Z"),
            thread("+8613000000103", 7, "bounced", "failed", "2026-12-23T09:00:00Z")
        ]
        func reads(_ outbox: [ModemDeckOutgoingMessage]) -> [String] {
            threads.ending(with: outbox).map { "\($0.lastContent ?? "") \($0.lastDelivery?.rawValue ?? "")" }
        }
        precondition(reads([]) == ["new ", "old submitted", "bounced failed"])
        let failed = ModemDeckOutgoingMessage.State.failed(reason: "")
        precondition(reads([outgoing("c", failed, after: 9)]) == ["c failed", "new ", "bounced failed"], "written last, so it comes first, sent or not")
        precondition(reads([outgoing("c", .unconfirmed, after: 9)]).first == "c unconfirmed")
        precondition(reads([outgoing("c", failed, after: 7)]) == ["new ", "old submitted", "bounced failed"], "a newer message ends the conversation")
        precondition(reads([outgoing("c", failed, after: 9), outgoing("d", failed, after: 9)]).first == "d failed")
        // The first message to a number: the server lists no conversation yet, so this app does.
        let first = [outgoing("e", failed, after: 9, to: "+8613000000199"), outgoing("f", .unconfirmed, after: 9, to: "+8613000000199")]
        precondition(reads(first) == ["f unconfirmed", "new ", "old submitted", "bounced failed"], "\(reads(first))")
        precondition(threads.ending(with: first).map(\.listed) == [false, true, true, true])
    }
}
