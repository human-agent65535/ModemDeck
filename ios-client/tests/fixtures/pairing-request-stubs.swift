import Foundation
struct ModemDeckCredential { let serverURL: String; let token: String }
struct ModemDeckMobileSession: Decodable { let authenticated: Bool }
// INSERT_PRODUCT_GLOBALS
enum ModemDeckAPIError: Error { case notPaired, invalidResponse; case server(status: Int, code: String, body: ModemDeckServerError? = nil) }
final class CredentialStore {
    var current = ModemDeckCredential(serverURL: "https://example.invalid", token: "old")
    func load() throws -> ModemDeckCredential? { current }
}
extension Notification.Name {
    static let modemDeckAuthenticationFailed = Notification.Name("auth")
    static let modemDeckRequestConnectivity = Notification.Name("connectivity")
}
func authorizedRequest(credential: ModemDeckCredential, path: String, method: String, headers: [String: String], body: Data?, timeout: Double) throws -> URLRequest {
    var request = URLRequest(url: URL(string: credential.serverURL + path)!)
    request.httpMethod = method
    request.setValue("Bearer " + credential.token, forHTTPHeaderField: "Authorization")
    return request
}
func validatedCredential(serverURL: String, token: String) throws -> ModemDeckCredential {
    ModemDeckCredential(serverURL: serverURL, token: token)
}
final class Session {
    var status = 200
    var requests: [URLRequest] = []
    var onRequest: (() -> Void)?
    /// What a server says to an exchange of the pairing code; nil on a server that has none.
    var exchange: (status: Int, body: String)?
    /// Any other request ends like this.
    var outcome: Result<(status: Int, body: String), URLError>?
    func diagnosticData(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        onRequest?()
        if let outcome {
            let answer = try outcome.get()
            return (Data(answer.body.utf8), HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: nil, headerFields: nil)!)
        }
        var status = status
        var payload = status == 200 ? #"{"authenticated":true}"# : #"{"code":"authentication_required","message":"Denied"}"#
        if request.url!.path == "/api/v1/mobile/pairing/redeem" {
            (status, payload) = exchange ?? (404, #"{"code":"not_found","message":"API endpoint was not found"}"#)
        }
        return (Data(payload.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}
final class API {
    let credentialStore = CredentialStore()
    let decoder = JSONDecoder()
    let session = Session(), downloads = Session()
// INSERT_PRODUCT_METHODS
}
final class Counts { var auth = 0; var connectivity = 0; var reachable: Bool? }
@main struct Tests {
    static func main() async throws {
        let counts = Counts()
        let auth = NotificationCenter.default.addObserver(forName: .modemDeckAuthenticationFailed, object: nil, queue: nil) { _ in counts.auth += 1 }
        let connectivity = NotificationCenter.default.addObserver(forName: .modemDeckRequestConnectivity, object: nil, queue: nil) {
            counts.connectivity += 1
            counts.reachable = $0.userInfo?["reachable"] as? Bool
        }
        defer { NotificationCenter.default.removeObserver(auth); NotificationCenter.default.removeObserver(connectivity) }
        let current = API()
        _ = try await current.data(path: "/calls", credential: current.credentialStore.current)
        precondition(counts.connectivity == 1 && counts.auth == 0)
        let replaced = API()
        let original = replaced.credentialStore.current
        replaced.session.status = 401
        replaced.session.onRequest = { replaced.credentialStore.current = ModemDeckCredential(serverURL: "https://example.invalid", token: "new") }
        do { _ = try await replaced.data(path: "/calls", credential: original); preconditionFailure("late old 401 accepted") }
        catch is CancellationError {}
        for _ in 0..<20 { await Task.yield() }
        precondition(counts.auth == 0 && counts.connectivity == 1, "old response must not revoke/connect a replacement pairing")
        do { _ = try await replaced.data(path: "/calls", credential: original); preconditionFailure("stale request started") }
        catch is CancellationError {}
        precondition(replaced.session.requests.count == 1, "already stale credentials must not start another request")
        let verifier = API()
        let candidate = ModemDeckCredential(serverURL: "https://example.invalid", token: "candidate")
        let verified = try await verifier.verify(candidate)
        precondition(verified.authenticated && verifier.session.requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer candidate")
        verifier.session.status = 401
        do { _ = try await verifier.verify(candidate); preconditionFailure("invalid pairing verified") }
        catch ModemDeckAPIError.server {}
        for _ in 0..<20 { await Task.yield() }
        precondition(counts.auth == 0 && counts.connectivity == 1, "pair verification must not alter the current account")
        let code = ModemDeckCredential(serverURL: "https://example.invalid", token: "code")
        let sent = { (api: API) in api.session.requests.map { "\($0.httpMethod!) \($0.url!.path) \($0.value(forHTTPHeaderField: "Authorization")!)" } }

        let phone = API()
        phone.session.exchange = (200, #"{"token":"own","session":{"authenticated":true}}"#)
        let pairing = try await phone.pair(with: code)
        precondition(pairing.credential.token == "own" && pairing.credential.serverURL == code.serverURL && pairing.session.authenticated,
                     "a paired phone must keep the credential made for it, not the code")
        precondition(sent(phone) == ["POST /api/v1/mobile/pairing/redeem Bearer code"])

        let earlierServer = API()
        let earlierPairing = try await earlierServer.pair(with: code)
        precondition(earlierPairing.credential.token == "code" && earlierPairing.session.authenticated,
                     "a server without the exchange must still pair")
        precondition(sent(earlierServer) == ["POST /api/v1/mobile/pairing/redeem Bearer code", "GET /api/v1/mobile/session Bearer code"])

        for refusal in [(401, #"{"code":"authentication_required","message":"Authentication is required"}"#),
                        (409, #"{"code":"pairing_code_used","message":"This pairing code has already been used"}"#)] {
            let late = API()
            late.session.exchange = refusal
            do { _ = try await late.pair(with: code); preconditionFailure("a used code paired another phone") }
            catch ModemDeckAPIError.server(_, let code, _) {
                precondition(code == "pairing_rejected", "the user must read that the code is used, not that a session expired")
            }
            precondition(late.session.requests.count == 1)
        }
        for _ in 0..<20 { await Task.yield() }
        precondition(counts.auth == 0 && counts.connectivity == 1, "pairing must not alter the current account")

        let revoked = API()
        revoked.session.status = 401
        do { _ = try await revoked.data(path: "/calls", credential: revoked.credentialStore.current); preconditionFailure("current 401 accepted") }
        catch ModemDeckAPIError.server {}
        for _ in 0..<2000 { if counts.auth == 1 { break }; await Task.yield() }
        precondition(counts.auth == 1, "normal pinned pagination must still handle current-session revocation")

        // Whoever names a failure is the server itself, so it can be reached; only silence, or a proxy
        // that did not reach it, means offline.
        let modemUnavailable = #"{"code":"communications_unavailable","message":"The modem rejected the message","outcome":"not_sent"}"#
        for (outcome, reachable) in [
            (Result<(status: Int, body: String), URLError>.success((503, modemUnavailable)), true),
            (.success((502, modemUnavailable)), true), (.success((409, #"{"code":"revision_conflict"}"#)), true),
            (.success((502, "<html>Bad Gateway</html>")), false), (.success((503, "")), false), (.success((504, #"{"message":"upstream"}"#)), false),
            (.failure(URLError(.networkConnectionLost)), false)
        ] {
            let phone = API()
            phone.session.outcome = outcome
            counts.reachable = nil
            do { _ = try await phone.data(path: "/messages", credential: phone.credentialStore.current); preconditionFailure("a failure passed as success") } catch {}
            for _ in 0..<2000 { if counts.reachable != nil { break }; await Task.yield() }
            precondition(counts.reachable == reachable, "\(outcome)")
        }
    }
}
