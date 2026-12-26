import Foundation
import os

struct ModemDeckMessage: Decodable {}
struct ModemDeckMessageResponse: Decodable { let message: ModemDeckMessage }
struct ModemDeckCallPreparation: Decodable { let preparationId: String; var clientSessionID: String? }

// INSERT_PRODUCT_METHODS

/// A server that refuses everything it is asked.
final class API {
    let encoder = JSONEncoder(), refusal: ModemDeckAPIError
    init(_ code: String) { refusal = .server(status: 400, code: code) }
    func decode<T: Decodable>(_ type: T.Type, path: String, method: String = "GET", headers: [String: String] = [:], body: Data? = nil) async throws -> T {
        throw refusal
    }
    // INSERT_API_METHODS
}

enum ModemDeckCallAudioError: Error { case invalidResponse }
struct ModemDeckHTTPError: Error { let status: Int }
struct ModemDeckCallResponse: Decodable { struct Call: Decodable { let id: String }; let call: Call }
/// The server's answer to a call that is to go out. Refusing one, it closes the audio before it answers.
final class ModemDeckMediaRequest {
    static var refuses = true, beforeAnswer: () -> Void = {}
    var onRetry: ((Int, Error) -> Void)?
    init(queue: DispatchQueue) {}
    func start(_ request: URLRequest, deadline: Date, completion: (Data?, URLResponse?, Error?) -> Void) {
        Self.beforeAnswer()
        completion(Data((Self.refuses ? #"{"code":"invalid_argument","message":"destination is not dialable"}"# : #"{"call":{"id":"call"}}"#).utf8),
                   HTTPURLResponse(url: request.url!, statusCode: Self.refuses ? 400 : 201, httpVersion: nil, headerFields: nil), nil)
    }
}
final class Socket {
    enum Close { case goingAway }
    func cancel(with: Close, reason: Data?) {}
}
typealias URLSessionWebSocketTask = Socket
/// A call that is ready to go out, which is when the server reads its number.
final class CallAudio {
    struct Gate { func beginCommit(socketReady: Bool, audioRunning: Bool, uplinkReady: Bool) -> Bool { true } }
    struct Engine { let isRunning = true }
    enum Reason { case send }
    let queue = DispatchQueue(label: "test"), credential = "", preparation: ModemDeckCallPreparation? = .init(preparationId: "p"), preparationGate = Gate()
    let engine: Engine? = Engine(), activated = true, uplinkReady = true, reportedActive = false, connectDeadline = Date.distantFuture
    var socket: Socket? = Socket(), ready = true, sending = false, pingInFlight = false, sendQueue: [Data] = [], captureSamples: [Float] = []
    var stopped = false, preparationCommitted = false, callID = "", boundCallID: String?, commitExchange: ModemDeckMediaRequest?
    var socketLoss: Error?, reconnectDeadline = Date.distantPast, reconnectAttempts = 0, connectCompletion: (() -> Void)?
    var onPreparedCallCommitted: ((ModemDeckCallResponse.Call) -> Void)?
    var told: [String] = []
    func setConnectionStage(_ stage: String) {}
    func recordConnectionEvent(_ event: String, error: Error? = nil) {}
    func recordDroppedFrames(_ count: Int, reason: Reason) {}
    func publishMediaState(_ state: String) {}
    func stopAudio() {}
    func finishConnection(_ result: Result<Void, Error>) {}
    func allowReconnect() { reconnectDeadline = Date().addingTimeInterval(8) }
    func releaseForReconnect(deadline: Date) {}
    func preparationPath(_ id: String) -> String { id }
    func failMedia(_ error: Error) { told.append(error.localizedDescription); stopped = true }
    func authorizedRequest(credential: String, path: String, method: String, headers: [String: String], body: Data, timeout: Double) throws -> URLRequest {
        URLRequest(url: URL(string: "https://example.org/\(path)")!)
    }
    /// Its connection for the audio breaks.
    func lose() { transportFailed(task: socket, error: ModemDeckCallAudioError.invalidResponse) }
    // INSERT_CALL_METHODS
}

@main struct Tests {
    static func main() async {
        ModemDeckErrorLanguage.setChinese(true)
        /// What somebody reads who wrote a message or dialed.
        func told(_ code: String) async -> [String] {
            let api = API(code)
            var told: [String] = []
            do { _ = try await api.sendMessage(lineID: "line", to: "13800138000", content: "hello", requestID: "id") } catch { told.append(error.localizedDescription) }
            do { _ = try await api.prepareCall(lineID: "line", number: "13800138000", recordingEnabled: nil) } catch { told.append(error.localizedDescription) }
            return told
        }
        let number = "这条线路认不出这个号码，请加上 + 和国家码，例如 +86…"
        let unreadable = await told("invalid_argument"), away = await told("communications_unavailable")
        precondition(unreadable == [number, number], "\(unreadable)")
        precondition(away == Array(repeating: ModemDeckAPIError.server(status: 400, code: "communications_unavailable").localizedDescription, count: 2))
        // The reason counts, not that the audio is gone as well by then.
        for loses in [false, true] {
            let refused = CallAudio()
            ModemDeckMediaRequest.beforeAnswer = { if loses { refused.lose() } }
            refused.commitPreparationIfReady()
            precondition(refused.told == [number], "\(loses): \(refused.told)")
        }
        // A call that does go out gets its audio back, as it does later on.
        ModemDeckMediaRequest.refuses = false
        let accepted = CallAudio()
        ModemDeckMediaRequest.beforeAnswer = accepted.lose
        accepted.commitPreparationIfReady()
        precondition(accepted.told.isEmpty && accepted.callID == "call" && accepted.reconnectAttempts == 1, "\(accepted.told)")
        // Before that there is no answer to wait for.
        let unasked = CallAudio()
        unasked.lose()
        precondition(unasked.told.count == 1 && unasked.reconnectAttempts == 0)
        // The server says no more of a text that is too long, though its number may be right.
        for (length, says) in [(1_600, number), (1_601, "短信最多 1600 字，请分成几条发。")] {
            do { _ = try await API("invalid_argument").sendMessage(lineID: "line", to: "+8613800138000", content: String(repeating: "字", count: length) + "\n", requestID: "id") } catch {
                precondition(error.localizedDescription == says, "\(length): \(error.localizedDescription)")
            }
        }
        // Another request has no number in it.
        precondition(ModemDeckAPIError.server(status: 400, code: "invalid_argument").localizedDescription != number)
        print("number refusal passed")
    }
}
