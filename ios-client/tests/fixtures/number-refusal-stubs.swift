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
        // Another request has no number in it.
        precondition(ModemDeckAPIError.server(status: 400, code: "invalid_argument").localizedDescription != number)
        print("number refusal passed")
    }
}
