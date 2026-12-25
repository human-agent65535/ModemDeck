import Foundation
import Combine
struct ModemDeckMessage { let id: Int64; let timestamp: String; let incoming: Bool; var content = "", delivery: ModemDeckDelivery?, code: String?, links: [ModemDeckMessageLink]? }
struct ModemDeckMessageThread { let id: String; let lineId: String; let peer: String; let firstUnreadMessageId: Int64? }
struct Meta { let hasMore: Bool; let nextCursor: String }
typealias ModemDeckPageMeta = Meta
struct ModemDeckMessagesResponse { let messages: [ModemDeckMessage]; let meta: Meta }
struct Summary {}
enum Action { case read }
enum ModemDeckAPIError: LocalizedError {
 case invalidResponse, server(status: Int, code: String, body: String?)
 var code: String { if case .server(_, let code, _) = self { return code } else { return "" } }
 var errorDescription: String? { "failed \(code)" }
}
enum ModemDeckPhoneIdentity { static func sameThreadPeer(_ left: String, _ right: String) -> Bool { left == right } }
enum ModemDeckDateText {
 static func date(_ value: String) -> Date? { ISO8601DateFormatter().date(from: value) }
 static func timestamp(_ date: Date, fractionalSeconds: Bool) -> String { ISO8601DateFormatter().string(from: date) }
}
@MainActor final class ModemDeckAPIClient {
 var cache: [ModemDeckMessage] = []
 var response = ModemDeckMessagesResponse(messages: [], meta: Meta(hasMore: false, nextCursor: ""))
 func cachedMessages(lineID: String, peer: String) -> [ModemDeckMessage] { cache }
 var older: ModemDeckMessagesResponse?
 /// The message each first page was to go back to, if any.
 var askedThrough: [Int64?] = [], askedCursors: [String] = []
 func messagePage(lineID: String, peer: String, cursor: String = "", through messageID: Int64? = nil) async throws -> ModemDeckMessagesResponse {
  if cursor.isEmpty { askedThrough.append(messageID) } else { askedCursors.append(cursor) }
  if hangs { try await Task.sleep(for: .seconds(60)) }
  if let listed { return try answer(listed, before: Int64(cursor), through: knowsThrough ? messageID : nil) }
  return cursor.isEmpty ? response : (older ?? response)
 }
 /// The whole conversation on the server, which answers with two messages at a time, and with all of them back to one
 /// that is asked for. Servers of the last version do not know how to do that.
 var listed: ClosedRange<Int64>?, online = true, hangs = false, knowsThrough = true
 private func answer(_ listed: ClosedRange<Int64>, before: Int64?, through: Int64?) throws -> ModemDeckMessagesResponse {
  guard online else { throw URLError(.notConnectedToInternet) }
  if let through, before == nil, !listed.contains(through) { throw ModemDeckAPIError.server(status: 404, code: "message_not_found", body: nil) }
  let last = before.map { $0 - 1 } ?? listed.upperBound
  let first = max(listed.lowerBound, (before == nil ? through ?? last + 1 : last + 1) - 2)
  return .init(messages: (first...last).map { .init(id: $0, timestamp: "2026-09-05T01:00:00Z", incoming: true) },
               meta: .init(hasMore: first > listed.lowerBound, nextCursor: first > listed.lowerBound ? String(first) : ""))
 }
 func cacheMessages(_ messages: [ModemDeckMessage], lineID: String, peer: String) { cache = messages }
 func markThreadRead(lineID: String, peer: String, throughMessageID: Int64) async throws -> Summary { Summary() }
 var sendFails = false
 var sentRequests: [String] = []
 func sendMessage(lineID: String, to: String, content: String, requestID: String) async throws -> ModemDeckMessage {
  sentRequests.append(requestID)
  if sendFails { throw ModemDeckAPIError.invalidResponse }
  return ModemDeckMessage(id: 100, timestamp: "2026-09-05T02:00:00Z", incoming: false)
 }
 func sendOutcomeUnknown(_ error: Error) -> Bool { true }
 // Stands in for the pairing's stored data: it outlives every store, as a file outlives the app.
 var storedOutbox = Data("[]".utf8)
 func cachedOutbox() -> [ModemDeckOutgoingMessage] { (try? JSONDecoder().decode([ModemDeckOutgoingMessage].self, from: storedOutbox)) ?? [] }
 func cacheOutbox(_ outbox: [ModemDeckOutgoingMessage]) { storedOutbox = try! JSONEncoder().encode(outbox) }
}
@MainActor final class ModemDeckMessagesStore {
 let pendingSends: ModemDeckMessageOutbox
 init(api: ModemDeckAPIClient) { pendingSends = ModemDeckMessageOutbox(api: api) }
 private var drafts: [String: ModemDeckMessageDraft] = [:]
 func draft(for threadID: String) -> ModemDeckMessageDraft {
  if let existing = drafts[threadID] { return existing }
  let draft = ModemDeckMessageDraft()
  drafts[threadID] = draft
  return draft
 }
 func apply(_ action: Action, to ids: Set<String>) {}
 func apply(_ summary: Summary) {}
 func load() async {}
}

// INSERT_PRODUCT_METHODS

@main struct Verification {
 /// A conversation opened at a message from a search, with all that was written since.
 @MainActor static func foundLongAgo() async {
  let api = ModemDeckAPIClient(), messagesStore = ModemDeckMessagesStore(api: api)
  let thread = ModemDeckMessageThread(id: "line:peer", lineId: "line", peer: "peer", firstUnreadMessageId: nil)
  func open(at message: Int64) -> ModemDeckConversationStore { .init(api: api, thread: thread, messagesStore: messagesStore, openedAt: message) }
  func asked() -> String {
   defer { api.askedThrough = []; api.askedCursors = [] }
   return "\(api.askedThrough.map { $0.map(String.init) ?? "-" }) \(api.askedCursors)"
  }
  func check(_ store: ModemDeckConversationStore, _ shown: ClosedRange<Int64>, _ requests: String, _ line: UInt = #line) {
   let asked = asked()
   precondition(store.messages.map(\.id) == Array(shown) && asked == requests, "line \(line): \(store.messages.map(\.id)) \(asked)")
  }

  // Everything comes with one request, and again with one when a new message is there. What is on screen stays as it is.
  api.listed = 1...20
  let found = open(at: 10)
  await found.load()
  check(found, 8...20, #"["10"] []"#)
  api.listed = 1...21
  await found.load()
  check(found, 8...21, #"["8"] []"#)
  _ = await found.loadOlder()
  check(found, 6...21, #"[] ["8"]"#)
  // The rest was deleted elsewhere: this is another conversation now, and begins at its end.
  api.listed = 15...40
  await found.load()
  check(found, 39...40, #"["6", "-"] []"#)

  // A server that does not know how to go back to a message answers with its newest page.
  api.knowsThrough = false; api.listed = 1...20
  let paged = open(at: 14)
  await paged.load()
  check(paged, 13...20, #"["14"] ["19", "17", "15"]"#)
  api.listed = 1...21
  await paged.load()
  check(paged, 13...21, #"["13"] ["20", "18", "16", "14"]"#)
  api.knowsThrough = true

  // The end of the conversation, which is all the phone has, is not what was looked for.
  api.online = false
  for message in [Int64(3), 20] {
   api.cache = [19, 20].map { .init(id: $0, timestamp: "2026-09-05T01:00:00Z", incoming: true) }
   let offline = open(at: message)
   await offline.load()
   precondition(offline.lacksFound == (message == 3) && offline.errorMessage.isEmpty == (message == 20), "\(message): \(offline.errorMessage)")
   api.online = true
   await offline.load()
   precondition(!offline.lacksFound && offline.errorMessage.isEmpty && offline.messages.contains { $0.id == message })
   api.online = false
  }
 }

 /// A notification comes for the open conversation. The message itself comes from the server, which may be out of reach.
 @MainActor static func notified() async {
  func seen(online: Bool = true, hangs: Bool = false, leaves: Bool = false) async -> (Bool, Duration) {
   let api = ModemDeckAPIClient()
   let thread = ModemDeckMessageThread(id: "line:peer", lineId: "line", peer: "peer", firstUnreadMessageId: nil)
   let store = ModemDeckConversationStore(api: api, thread: thread, messagesStore: ModemDeckMessagesStore(api: api))
   api.listed = 1...20
   await store.load()
   api.listed = 1...21; api.online = online; api.hangs = hangs
   let started = ContinuousClock.now
   Task { await store.load() }
   let seen = await store.receives("21", within: .milliseconds(400)) { !leaves || ContinuousClock.now - started < .milliseconds(50) }
   return (seen, ContinuousClock.now - started)
  }
  let (arrived, soon) = await seen()
  precondition(arrived && soon < .milliseconds(300), "it is on the page: \(soon)")
  let (offline, _) = await seen(online: false), (hanging, late) = await seen(hangs: true)
  precondition(!offline && !hanging, "nobody saw it")
  precondition(late < .seconds(1), "the system waits for an answer: \(late)")
  let (left, gone) = await seen(hangs: true, leaves: true)
  precondition(!left && gone < .milliseconds(300), "nobody looks at the page any more: \(gone)")
 }

 @MainActor static func main() async {
  let api = ModemDeckAPIClient()
  func message(_ id: Int64) -> ModemDeckMessage { .init(id: id, timestamp: "2026-09-05T01:00:00Z", incoming: true) }
  api.cache = [message(1)]
  api.response = .init(messages: [message(3)], meta: .init(hasMore: false, nextCursor: ""))
  let thread = ModemDeckMessageThread(id: "line:peer", lineId: "line", peer: "peer", firstUnreadMessageId: nil)
  let messagesStore = ModemDeckMessagesStore(api: api)
  let store = ModemDeckConversationStore(api: api, thread: thread, messagesStore: messagesStore)
  await store.load()
  precondition(store.messages.map(\.id) == [3] && api.cache.map(\.id) == [3], "deleted cached messages returned")
  api.response = .init(messages: [message(4)], meta: .init(hasMore: true, nextCursor: "older"))
  api.older = .init(messages: [message(3)], meta: .init(hasMore: false, nextCursor: ""))
  await store.load()
  precondition(store.messages.map(\.id) == [3, 4], "refresh truncated the previously displayed window")
  api.response = .init(messages: [message(4)], meta: .init(hasMore: false, nextCursor: ""))
  await store.load()
  precondition(store.messages.map(\.id) == [4] && api.cache.map(\.id) == [4], "remote deletion not reconciled")
  let draft = ModemDeckMessageDraft()
  var field = ""
  let shown = draft.written.sink { field = $0 }
  draft.text = "ok"
  let firstAttempt = draft.sendAttempt
  draft.text = "ok"
  precondition(draft.sendAttempt == firstAttempt, "rewriting the same text must retry the same SMS")
  draft.text = "ok!"
  draft.text = "ok"
  precondition(draft.sendAttempt != firstAttempt, "the same words typed again are a new SMS")
  // A send whose outcome is unknown stays in the outbox; retry repeats the same request and lands it.
  api.sendFails = true
  let failed = await store.send("hello", attempt: "attempt-1")
  precondition(!failed && store.outbox.count == 1, "a failed send must remain as a bubble")
  precondition(store.entries.last?.delivery == .unconfirmed, "the conversation must show what became of it")
  precondition(store.errorMessage.isEmpty, "a failed send is reported on its bubble, not a banner")
  // Leaving the conversation drops its store; the failed SMS must still be there on return.
  let reopened = ModemDeckConversationStore(api: api, thread: thread, messagesStore: messagesStore)
  precondition(reopened.outbox.map(\.id) == ["attempt-1"], "a failed SMS must survive leaving the conversation")
  // Killing the app drops every store; the stored SMS comes back with the request it was sent under.
  let relaunched = ModemDeckConversationStore(api: api, thread: thread, messagesStore: ModemDeckMessagesStore(api: api))
  precondition(relaunched.outbox.map(\.requestID) == ["attempt-1"], "an unconfirmed SMS must survive a relaunch")
  let elsewhere = ModemDeckMessageThread(id: "line:other", lineId: "line", peer: "other", firstUnreadMessageId: nil)
  precondition(
   ModemDeckConversationStore(api: api, thread: elsewhere, messagesStore: messagesStore).outbox.isEmpty,
   "an unconfirmed SMS belongs to its own conversation only"
  )
  api.sendFails = false
  let retried = await store.retry(store.outbox[0])
  precondition(retried && store.outbox.isEmpty && store.messages.last?.id == 100, "retry must land the message")
  precondition(api.sentRequests == ["attempt-1", "attempt-1"], "retry must repeat the same request")
  precondition(api.cachedOutbox().isEmpty, "a confirmed SMS must leave the stored outbox")
  api.sendFails = true
  _ = await store.send("given up", attempt: "attempt-d")
  store.discard(store.outbox[0])
  precondition(store.outbox.isEmpty && api.cachedOutbox().isEmpty, "a discarded failure must disappear for good")
  // A retry can confirm an SMS that a refresh already listed; it must not appear twice.
  api.sendFails = false
  _ = await store.send("listed", attempt: "attempt-l")
  precondition(store.messages.filter { $0.id == 100 }.count == 1, "a confirmed SMS already in the list must not be duplicated")
  // The conversation can know a newer message than the list does; what answers that one stands below it.
  messagesStore.pendingSends.newestMessageID = { 3 }
  api.sendFails = true
  _ = await store.send("answer", attempt: "attempt-r")
  precondition(store.entries.last?.content == "answer", "\(store.entries.map(\.id))")
  // A message that did not go out is written again, and what was typed since stays.
  draft.text = "typed since"
  draft.takeBack("did not go out")
  precondition(draft.text == "did not go out\ntyped since" && field == draft.text, "the field must show what is sent next")
  draft.write("")
  precondition(draft.text.isEmpty && field.isEmpty, "what was sent must leave the field")
  _ = shown

  // What is new comes below what is on screen. Older messages above it would push down what somebody reads there.
  let long = ModemDeckConversationStore(api: api, thread: thread, messagesStore: messagesStore)
  api.response = .init(messages: [message(3), message(4)], meta: .init(hasMore: true, nextCursor: "before 3"))
  await long.load()
  api.response = .init(messages: [message(4), message(5)], meta: .init(hasMore: true, nextCursor: "before 4"))
  api.older = .init(messages: [message(2), message(3)], meta: .init(hasMore: true, nextCursor: "before 2"))
  await long.load()
  precondition(long.messages.map(\.id) == [3, 4, 5], "\(long.messages.map(\.id))")
  api.older = .init(messages: [message(1), message(2)], meta: .init(hasMore: false, nextCursor: ""))
  _ = await long.loadOlder()
  precondition(api.askedCursors.last == "before 3" && long.messages.map(\.id) == [1, 2, 3, 4, 5] && !long.hasMore)

  await foundLongAgo()
  await notified()
  print("authoritative cache reconciliation and drafts passed")
 }
}
