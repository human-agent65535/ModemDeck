import Foundation

enum UIApplication { @MainActor static let shared = App() }
@MainActor final class App { func registerForRemoteNotifications() {} }
class CXAction { let uuid = UUID() }
class CXCallAction: CXAction { let callUUID: UUID; init(_ id: UUID) { callUUID = id } }
final class CXAnswerCallAction: CXCallAction {}
enum CXCallEndedReason { case failed, remoteEnded, unanswered, answeredElsewhere, declinedElsewhere }
struct ObservedCall { let uuid: UUID; let hasConnected: Bool }
final class CXCallController { struct Observer { let calls: [ObservedCall] = [] }; let callObserver = Observer() }
enum ModemDeckCallEndOperation { enum Observation { case ended, owned, ringing, occupied, unknown } }
struct ModemDeckCredential {}
struct CallControlTarget { let callID: String; let credential: ModemDeckCredential }
extension Notification.Name { static let modemDeckAuthenticationFailed = Notification.Name("auth") }
enum ModemDeckBackoff {
    static let connectionSeconds: [TimeInterval] = []
    static func delay(_ schedule: [TimeInterval], attempt: Int) -> TimeInterval { 0.02 }
}
func authorizedRequest(credential: ModemDeckCredential, path: String, method: String,
                       headers: [String: String], timeout: Double) throws -> URLRequest {
    URLRequest(url: URL(string: "https://server.invalid" + path)!)
}
struct PresentedCall { let direction: String; let createdAt: Date; var outgoingPhase = "" }
final class ModemDeckCallAudioSession { func applyRuntimeState(phase: String) {} }

// INSERT_PRODUCT_GLOBALS

/// What the server knows. A stream reports a call's state when it opens and when it changes,
/// closes after an end, and is refused for a call the server has no record of.
@MainActor final class Server {
    static var shared = Server()
    var states: [String: ModemDeckRuntimeCallState] = [:]
    var streamsHang = false
    var streams: [ModemDeckRuntimeCallStream] = []
    var requested: [String] = []
    func set(_ id: String, phase: String = "active", ended: String? = nil) {
        states[id] = ModemDeckRuntimeCallState(
            id: id, revision: 1, lineID: "line", direction: "outgoing", remoteNumber: "", displayName: nil,
            phase: ended == nil ? phase : "ended", active: ended == nil, ended: ended != nil, wasAnswered: true,
            endReason: ended, failureCode: nil, controlState: ended == nil ? "owned" : "", mediaAvailable: true
        )
        for stream in streams { stream.report() }
    }
}
@MainActor final class ModemDeckRuntimeCallStream {
    let callID: String, onState: (ModemDeckRuntimeCallState) -> Void, onCompletion: (Int, Error?) -> Void
    init(request: URLRequest, onState: @escaping (ModemDeckRuntimeCallState) -> Void, onCompletion: @escaping (Int, Error?) -> Void) {
        callID = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems![0].value!
        self.onState = onState; self.onCompletion = onCompletion
    }
    func start() {
        Server.shared.requested.append(callID)
        guard !Server.shared.streamsHang else { return }
        DispatchQueue.main.async {
            guard Server.shared.states[self.callID] != nil else { self.onCompletion(404, nil); return }
            Server.shared.streams.append(self)
            self.report()
        }
    }
    func report() {
        guard let state = Server.shared.states[callID] else { return }
        onState(state)
        if state.ended { cancel(); DispatchQueue.main.async { self.onCompletion(200, nil) } }
    }
    func cancel() { Server.shared.streams.removeAll { $0 === self } }
}

@MainActor final class Coordinator {
    static let callStatePollInterval: TimeInterval = 0.1
    var credentialStore: Int? = 1
    let callController = CXCallController()
    var callIDsByUUID: [UUID: String] = [:]
    var presentedCalls: [UUID: PresentedCall] = [:]
    var callAudioSessions: [UUID: ModemDeckCallAudioSession] = [:]
    var testCallUUIDs: Set<UUID> = [], preparationCallUUIDs: Set<UUID> = [], outgoingCallUUIDs: Set<UUID> = []
    var answeredCallUUIDs: Set<UUID> = [], answerRequestedCallUUIDs: Set<UUID> = []
    var providerCallActions: [UUID: CXCallAction] = [:]
    var callStatePolls: [UUID: DispatchWorkItem] = [:]
    var runtimeCallStream: ModemDeckRuntimeCallStream?
    var runtimeCallReconnectWorkItem: DispatchWorkItem?
    var runtimeCallRetryAttempt = 0, runtimeCallGeneration = 0
    var runtimeCallTargetID: String?
    var runtimeCallRevision: Int64 = -1
    var runtimeCallReported = false
    var reads = 0
    var ended: [CXCallEndedReason] = []

    func configureDiagnostics() {}
    func syncTokens() {}
    func resumePendingCallEnds() {}
    func publishCallState() {}
    func loadCredential() -> ModemDeckCredential? { .init() }
    func readCallEndState(target: CallControlTarget,
                          completion: @escaping (Result<ModemDeckCallEndOperation.Observation, Error>) -> Void) {
        reads += 1
        DispatchQueue.main.async {
            let state = Server.shared.states[target.callID]
            completion(.success(state?.active == true ? .owned : .ended))
        }
    }
    func reportCallEnded(with uuid: UUID, endedAt: Date, reason: CXCallEndedReason) { ended.append(reason) }
    func cleanupCall(_ uuid: UUID, failureMessage: String? = nil, terminationState: String? = nil) {
        callStatePolls.removeValue(forKey: uuid)?.cancel()
        callIDsByUUID.removeValue(forKey: uuid)
        stopRuntimeCallStream()
    }
    /// A call this device placed and that is being talked on.
    func connected(_ callID: String) {
        Server.shared = Server(); Server.shared.set(callID)
        let uuid = UUID()
        callIDsByUUID[uuid] = callID
        presentedCalls[uuid] = PresentedCall(direction: "outgoing", createdAt: Date())
        outgoingCallUUIDs.insert(uuid); answeredCallUUIDs.insert(uuid)
        startRuntimeCallStream(forceRestart: true)
        spin(0.05)
    }
    // INSERT_PRODUCT_METHODS
}

@MainActor func spin(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

@main struct Tests {
    @MainActor static func main() {
        // Coming back to the app, or changing networks, while a call is still being prepared.
        for returns in [Coordinator.applicationDidBecomeActive, Coordinator.connectionMayBeAvailable] {
            Server.shared = Server()
            let c = Coordinator(), uuid = UUID()
            c.callIDsByUUID[uuid] = "preparation"
            c.presentedCalls[uuid] = PresentedCall(direction: "outgoing", createdAt: Date())
            c.outgoingCallUUIDs.insert(uuid); c.preparationCallUUIDs.insert(uuid)
            returns(c)()
            spin(0.1)
            precondition(c.ended.isEmpty && c.callIDsByUUID[uuid] != nil, "a call that is being prepared must go on")
            precondition(Server.shared.requested.isEmpty, "the server has no call to follow yet")
            c.preparationCallUUIDs.remove(uuid); c.callIDsByUUID[uuid] = "call"; Server.shared.set("call")
            c.startRuntimeCallStream(forceRestart: true)
            spin(0.05)
            precondition(Server.shared.streams.map(\.callID) == ["call"], "the placed call is followed")
        }
        // A call whose stream reports it needs no other reads, and ends as soon as the server says so.
        do {
            let c = Coordinator(); c.connected("call")
            spin(0.3)
            precondition(c.reads == 0, "a followed call is not read as well")
            Server.shared.set("call", ended: "remote_hangup")
            precondition(c.ended == [.remoteEnded] && c.callIDsByUUID.isEmpty)
        }
        // The network changed and the new stream connects but says nothing, and the other side hangs up.
        do {
            let c = Coordinator(); c.connected("call")
            Server.shared.streamsHang = true
            c.connectionMayBeAvailable()
            spin(0.05)
            Server.shared.set("call", ended: "remote_hangup")
            spin(0.3)
            precondition(c.ended == [.remoteEnded], "an end that a silent stream does not report must still be noticed")
        }
        // Some modems only stop listing a call when the other side hangs up.
        do {
            let c = Coordinator(); c.connected("call")
            Server.shared.set("call", ended: "not_present_in_snapshot")
            precondition(c.ended == [.remoteEnded] && c.callIDsByUUID.isEmpty, "the call screen must close at once")
        }
        print("call following passed")
    }
}
