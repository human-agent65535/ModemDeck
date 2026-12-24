import CryptoKit
import Foundation

class CXAction { let uuid = UUID(); func fulfill() {}; func fail() {} }
class CXCallAction: CXAction { let callUUID: UUID; init(_ id: UUID) { callUUID = id } }
final class CXAnswerCallAction: CXCallAction {}
final class CXStartCallAction: CXCallAction {}
final class CXEndCallAction: CXCallAction {}
final class CXProvider {}
enum CXCallEndedReason { case failed, remoteEnded }
enum ModemDeckErrorLanguage { static func text(_ chinese: String, _ english: String) -> String { english } }
enum ModemDeckNativeError: Error { case noActiveCall, microphoneDenied, notConfigured }
enum ModemDeckCallAudioError: Error { case callEnded }
struct ServerRefused: Error {}
final class ModemDeckCallAudioSession {
    static func prepareAudioSession() {}
    func startControlHeartbeat() {}
    func connect(completion: @escaping (Result<Void, Error>) -> Void) {}
    func stop() {}
}
struct PresentedCall { var activeAt: Date? }
struct PendingOutgoingCall { let completion: (Result<UUID, Error>) -> Void }
final class Tone { func start(audioSession: Int) {} }

// INSERT_PRODUCT_METHODS

/// One incoming call that several devices ring for.
@MainActor final class Server {
    enum Call { case ringing, ours, over }
    var call = Call.ringing
    /// An answer that the server is still working on.
    var answering: ((Result<Void, Error>) -> Void)?
    var testCallOver = false
    func actOnTestCall(_ verb: String, completion: @escaping (Result<Void, Error>) -> Void) {
        switch verb {
        case "answer": answering = completion
        case "hangup": testCallOver = true; completion(.success(()))
        default: completion(.failure(ServerRefused()))
        }
    }
    func act(_ verb: String, completion: @escaping (Result<Void, Error>) -> Void) {
        switch verb {
        case "answer": answering = completion
        case "hangup" where call == .ours, "reject" where call == .ringing: call = .over; completion(.success(()))
        default: completion(.failure(ServerRefused()))
        }
    }
    func finishAnswer(connected: Bool) {
        if connected { call = .ours }
        answering!(connected ? .success(()) : .failure(ServerRefused()))
    }
}

@MainActor private final class Phone {
    struct CallControlTarget { let callID: String; let credential: ModemDeckCredential }
    let server = Server(), uuid = UUID()
    var microphone: ((Bool) -> Void)?
    var callIDsByUUID: [UUID: String] = [:]
    var presentedCalls: [UUID: PresentedCall] = [:]
    var callAudioSessions: [UUID: ModemDeckCallAudioSession] = [:]
    var providerCallActions: [UUID: CXCallAction] = [:]
    var pendingOutgoingCalls: [UUID: PendingOutgoingCall] = [:]
    var pendingCallEnds: [UUID: ModemDeckCallEndOperation] = [:]
    var pendingEndIntents: [UUID: ModemDeckCallEndIntent] = [:]
    var preferredRecordingByUUID: [UUID: Bool] = [:]
    var testCallUUIDs: Set<UUID> = [], audioTestCallUUIDs: Set<UUID> = [], preparationCallUUIDs: Set<UUID> = []
    var answeredCallUUIDs: Set<UUID> = [], answerRequestedCallUUIDs: Set<UUID> = [], answerRequestsInFlight: Set<UUID> = []
    var outgoingCallUUIDs: Set<UUID> = []
    var activeAudioSession: Int?
    let testCallTone = Tone()

    init() {
        callIDsByUUID[uuid] = "call"
        presentedCalls[uuid] = PresentedCall()
        callAudioSessions[uuid] = ModemDeckCallAudioSession()
    }
    func requestMicrophoneAccess(completion: @escaping (Bool) -> Void) { microphone = completion }
    func loadCredential() -> ModemDeckCredential? { ModemDeckCredential(serverURL: "https://server.invalid", token: "token") }
    func sendCallAction(verb: String, callUUID: UUID, digits: String = "", recordingEnabled: Bool? = nil, operationID: String? = nil,
                        target: CallControlTarget? = nil, completion: @escaping (Result<Void, Error>) -> Void) {
        if audioTestCallUUIDs.contains(callUUID) { server.actOnTestCall(verb, completion: completion) } else { server.act(verb, completion: completion) }
    }
    func readCallEndState(target: CallControlTarget, completion: @escaping (Result<ModemDeckCallEndOperation.Observation, Error>) -> Void) {
        completion(.success(server.call == .over ? .ended : server.call == .ours ? .owned : .ringing))
    }
    func reportCallEnded(with uuid: UUID, endedAt: Date, reason: CXCallEndedReason) {}
    var shown: String?
    func cleanupCall(_ uuid: UUID, failureMessage: String? = nil, terminationState: String? = nil) {
        shown = failureMessage
        callIDsByUUID.removeValue(forKey: uuid)
        answerRequestedCallUUIDs.remove(uuid); answeredCallUUIDs.remove(uuid)
    }
    func trackProviderCallAction(_ action: CXCallAction) { providerCallActions[action.uuid] = action }
    func configureCallHistory(enabled: Bool) {}
    func finishRequestedCallAction(_ actionUUID: UUID, result: Result<Void, Error>) {}
    func scheduleTestCallTimeout(_ uuid: UUID, after delay: TimeInterval) {}
    func publishCallTermination(_ callID: String, status: String, scope: String) {}
    func publishCallState() {}
    func markCallActive(_ uuid: UUID) {}
    func savePendingEndIntents() {}
    func beginCallEndBackgroundTask(_ uuid: UUID) {}
    func finishCallEndBackgroundTask(_ uuid: UUID) {}
    // INSERT_COORDINATOR_METHODS
}

@MainActor func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.7)) }

@main struct Tests {
    @MainActor static func main() {
        // The server could not answer it for this phone.
        do {
            let phone = Phone(), answer = CXAnswerCallAction(phone.uuid)
            phone.provider(CXProvider(), perform: answer); phone.microphone!(true)
            phone.server.finishAnswer(connected: false); settle()
            precondition(phone.server.call == .ringing, "the other devices must go on ringing")
            precondition(phone.pendingCallEnds.isEmpty && phone.callIDsByUUID.isEmpty, "this phone is done with the call")
        }
        // The system gives up waiting for the answer, and then the server says that it failed.
        do {
            let phone = Phone(), answer = CXAnswerCallAction(phone.uuid)
            phone.provider(CXProvider(), perform: answer); phone.microphone!(true)
            phone.provider(CXProvider(), timedOutPerforming: answer)
            precondition(phone.shown?.isEmpty == false, "nobody else has taken the call, so the screen must say what went wrong")
            phone.server.finishAnswer(connected: false); settle()
            precondition(phone.server.call == .ringing, "the other devices must go on ringing")
            precondition(phone.pendingCallEnds.isEmpty)
        }
        // The system gives up while the person still reads the question about the microphone.
        do {
            let phone = Phone(), answer = CXAnswerCallAction(phone.uuid)
            phone.provider(CXProvider(), perform: answer)
            phone.provider(CXProvider(), timedOutPerforming: answer); settle()
            precondition(phone.server.call == .ringing, "the other devices must go on ringing")
            phone.microphone!(true); settle()
            precondition(phone.server.answering == nil && phone.server.call == .ringing, "a late permission does not answer the call")
        }
        // The system gives up, but the answer went through: nobody is on this phone any more.
        do {
            let phone = Phone(), answer = CXAnswerCallAction(phone.uuid)
            phone.provider(CXProvider(), perform: answer); phone.microphone!(true)
            phone.provider(CXProvider(), timedOutPerforming: answer)
            phone.server.finishAnswer(connected: true); settle()
            precondition(phone.server.call == .over, "the caller must not be left in an empty call")
        }
        // A test call rings on this phone only, so a failed answer ends it on the server.
        for timesOut in [false, true] {
            let phone = Phone(), answer = CXAnswerCallAction(phone.uuid)
            phone.testCallUUIDs.insert(phone.uuid); phone.audioTestCallUUIDs.insert(phone.uuid)
            phone.provider(CXProvider(), perform: answer); phone.microphone!(true)
            if timesOut { phone.provider(CXProvider(), timedOutPerforming: answer) } else { phone.server.finishAnswer(connected: false) }
            precondition(phone.server.testCallOver, "the test must not go on without the phone")
        }
        // Declining ends it for everybody, as intended.
        do {
            let phone = Phone()
            phone.provider(CXProvider(), perform: CXEndCallAction(phone.uuid)); settle()
            precondition(phone.server.call == .over && phone.shown == nil)
        }
        print("failed answers passed")
    }
}
