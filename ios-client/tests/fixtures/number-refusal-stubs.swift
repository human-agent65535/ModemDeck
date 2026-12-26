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
final class ModemDeckMediaRequest {
    var onRetry: ((Int, Error?) -> Void)?
    init(queue: DispatchQueue) {}
    func start(_ request: URLRequest, deadline: Date, completion: (Data?, URLResponse?, Error?) -> Void) {
        completion(Data(#"{"code":"invalid_argument","message":"destination is not dialable"}"#.utf8),
                   HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil), nil)
    }
}
/// A call that is ready to go out, which is when the server reads its number.
final class CallAudio {
    struct Gate { func beginCommit(socketReady: Bool, audioRunning: Bool, uplinkReady: Bool) -> Bool { true } }
    struct Engine { let isRunning = true }
    let queue = DispatchQueue(label: "test"), credential = "", preparation: ModemDeckCallPreparation? = .init(preparationId: "p"), preparationGate = Gate()
    let engine: Engine? = Engine(), ready = true, activated = true, uplinkReady = true
    var stopped = false, preparationCommitted = false, callID = "", boundCallID: String?, commitExchange: ModemDeckMediaRequest?, told: [String] = []
    var onPreparedCallCommitted: ((ModemDeckCallResponse.Call) -> Void)?
    func setConnectionStage(_ stage: String) {}
    func recordConnectionEvent(_ event: String) {}
    func finishConnection(_ result: Result<Void, Error>) {}
    func preparationPath(_ id: String) -> String { id }
    func failMedia(_ error: Error) { told.append(error.localizedDescription) }
    func authorizedRequest(credential: String, path: String, method: String, headers: [String: String], body: Data, timeout: Double) throws -> URLRequest {
        URLRequest(url: URL(string: "https://example.org/\(path)")!)
    }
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
        let audio = CallAudio()
        audio.commitPreparationIfReady()
        precondition(audio.told == [number], "\(audio.told)")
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
