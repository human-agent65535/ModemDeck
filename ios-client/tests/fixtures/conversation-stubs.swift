import Foundation
import Combine
struct ModemDeckMessage { let id: Int64; let timestamp: String; let incoming: Bool; var content = "", delivery: ModemDeckDelivery?, code: String?, links: [ModemDeckMessageLink]? }
struct ModemDeckMessageThread { let id: String; let lineId: String; let peer: String; let firstUnreadMessageId: Int64? }
struct Meta { let hasMore: Bool; let nextCursor: String }
typealias ModemDeckPageMeta = Meta
struct ModemDeckMessagesResponse { let messages: [ModemDeckMessage]; let meta: Meta }
struct Summary {}
enum Action { case read }
enum ModemDeckAPIError: Error {
 case invalidResponse
 var code: String { "" }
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
  return cursor.isEmpty ? response : (older ?? response)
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

  // Opened at a message from a search, the conversation comes with everything since. After that it is like any other.
  api.askedThrough = []
  api.response = .init(messages: [message(5), message(6), message(7), message(8)], meta: .init(hasMore: true, nextCursor: "older"))
  let found = ModemDeckConversationStore(api: api, thread: thread, messagesStore: messagesStore, openedAt: 6)
  await found.load()
  precondition(found.messages.map(\.id) == [5, 6, 7, 8] && found.hasMore)
  api.response = .init(messages: [message(8), message(9)], meta: .init(hasMore: true, nextCursor: "older"))
  api.older = .init(messages: [message(5), message(6), message(7)], meta: .init(hasMore: true, nextCursor: "oldest"))
  await found.load()
  precondition(found.messages.map(\.id) == [5, 6, 7, 8, 9], "a new message must not take away what is on screen")
  precondition(api.askedThrough == [6, nil], "\(api.askedThrough)")
  // A server that does not know how to go back to a message answers with its newest page.
  let paged = ModemDeckConversationStore(api: api, thread: thread, messagesStore: messagesStore, openedAt: 6)
  await paged.load()
  precondition(paged.messages.contains { $0.id == 6 })
  print("authoritative cache reconciliation and drafts passed")
 }
}
