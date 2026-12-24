import Foundation

class CXAction { let uuid = UUID() }
class CXCallAction: CXAction { let callUUID: UUID; init(_ id: UUID) { callUUID = id } }
final class CXAnswerCallAction: CXCallAction {}
enum CXCallEndedReason { case failed, remoteEnded, unanswered, answeredElsewhere }
enum ModemDeckCallEndOperation { enum Observation { case ended, owned, ringing, occupied, unknown } }
struct ModemDeckCredential { let token: String }
struct CallControlTarget { let callID: String; let credential: ModemDeckCredential }
final class Stream {}

final class Coordinator {
    // Short bounds keep the run loop test fast; the product values are checked separately.
    static let incomingRingTimeout: TimeInterval = 0.2
    static let callStatePollInterval: TimeInterval = 0.02
    var callIDsByUUID: [UUID: String] = [:]
    var testCallUUIDs: Set<UUID> = []
    var outgoingCallUUIDs: Set<UUID> = []
    var answeredCallUUIDs: Set<UUID> = []
    var answerRequestedCallUUIDs: Set<UUID> = []
    var preparationCallUUIDs: Set<UUID> = []
    var providerCallActions: [UUID: CXCallAction] = [:]
    var runtimeCallStream: Stream?
    var runtimeCallTargetID: String?
    var runtimeCallReported = true
    var ringTimeouts: [UUID: DispatchWorkItem] = [:]
    var callStatePolls: [UUID: DispatchWorkItem] = [:]
    var credential: ModemDeckCredential? = ModemDeckCredential(token: "token")
    var reads: [(String, (Result<ModemDeckCallEndOperation.Observation, Error>) -> Void)] = []
    var ended: [(UUID, CXCallEndedReason)] = []
    var cleaned: [(UUID, String?)] = []

    func loadCredential() -> ModemDeckCredential? { credential }
    func readCallEndState(target: CallControlTarget,
                          completion: @escaping (Result<ModemDeckCallEndOperation.Observation, Error>) -> Void) {
        reads.append((target.callID, completion))
    }
    func reportCallEnded(with uuid: UUID, endedAt: Date, reason: CXCallEndedReason) { ended.append((uuid, reason)) }
    func cleanupCall(_ uuid: UUID, failureMessage: String? = nil, terminationState: String? = nil) {
        ringTimeouts.removeValue(forKey: uuid)?.cancel()
        callStatePolls.removeValue(forKey: uuid)?.cancel()
        callIDsByUUID.removeValue(forKey: uuid)
        cleaned.append((uuid, terminationState))
    }
    // INSERT_PRODUCT_METHODS
}

func spin(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

@main struct Tests {
    static func main() {
        // A ringing call is read while it rings, one read at a time, and its end closes CallKit.
        do {
            let c = Coordinator(), id = UUID()
            c.callIDsByUUID[id] = "call"
            c.runtimeCallStream = Stream(); c.runtimeCallTargetID = "call"
            c.scheduleCallStatePoll(id)
            spin(0.1)
            precondition(c.reads.count == 1 && c.reads[0].0 == "call", "a ringing call is polled even with a stream")
            c.scheduleCallStatePoll(id)
            spin(0.1)
            precondition(c.reads.count == 1, "a poll in flight is not overlapped")
            c.reads[0].1(.success(.ringing))
            spin(0.1)
            precondition(c.reads.count == 2, "a call still ringing is read again")
            c.reads[1].1(.failure(URLError(.timedOut)))
            spin(0.1)
            precondition(c.reads.count == 3, "a failed read keeps polling")
            c.reads[2].1(.success(.ended))
            precondition(c.ended.count == 1 && c.ended[0].0 == id && c.ended[0].1 == .unanswered)
            precondition(c.cleaned.count == 1 && c.callIDsByUUID.isEmpty && c.callStatePolls.isEmpty)
            spin(0.1)
            precondition(c.reads.count == 3, "polling stops with the call")
        }
        // Answered elsewhere is reported as such.
        do {
            let c = Coordinator(), id = UUID()
            c.callIDsByUUID[id] = "call"
            c.scheduleCallStatePoll(id); spin(0.1)
            c.reads[0].1(.success(.occupied))
            precondition(c.ended.map(\.1) == [.answeredElsewhere] && c.cleaned.map(\.1) == ["handled_elsewhere"])
        }
        // An answered call is read only while its stream is down.
        do {
            let c = Coordinator(), id = UUID()
            c.callIDsByUUID[id] = "call"; c.answeredCallUUIDs.insert(id)
            c.runtimeCallStream = Stream(); c.runtimeCallTargetID = "call"
            c.scheduleCallStatePoll(id); spin(0.1)
            precondition(c.reads.isEmpty, "a followed answered call needs no poll")
            c.runtimeCallTargetID = "other"
            c.scheduleCallStatePoll(id); spin(0.1)
            precondition(c.reads.count == 1, "a stream following another call does not cover this one")
            c.runtimeCallStream = nil
            c.reads[0].1(.success(.owned)); spin(0.1)
            precondition(c.reads.count == 2, "a call without a stream keeps polling")
            c.runtimeCallStream = Stream(); c.runtimeCallTargetID = "call"
            c.reads[1].1(.success(.owned)); spin(0.1)
            precondition(c.reads.count == 2 && c.callStatePolls.isEmpty, "polling stops once the stream is back")
            c.runtimeCallStream = nil
            c.scheduleCallStatePoll(id); spin(0.1)
            c.reads[2].1(.success(.ended))
            precondition(c.ended.map(\.1) == [.remoteEnded])
        }
        // Synthetic calls and uncommitted outgoing preparations are never read from the server.
        for kind in ["test", "preparation"] {
            let c = Coordinator(), id = UUID()
            c.callIDsByUUID[id] = "call"
            if kind == "test" { c.testCallUUIDs.insert(id) } else { c.preparationCallUUIDs.insert(id); c.outgoingCallUUIDs.insert(id) }
            c.scheduleCallStatePoll(id); spin(0.1)
            precondition(c.reads.isEmpty && c.callStatePolls.isEmpty, "\(kind) calls are not polled")
        }
        // A read that completes after the call ended changes nothing.
        do {
            let c = Coordinator(), id = UUID()
            c.callIDsByUUID[id] = "call"
            c.scheduleCallStatePoll(id); spin(0.1)
            c.cleanupCall(id)
            c.reads[0].1(.success(.ended))
            precondition(c.ended.isEmpty && c.callStatePolls.isEmpty)
        }
        // Without a credential the poll stops rather than reading.
        do {
            let c = Coordinator(), id = UUID()
            c.callIDsByUUID[id] = "call"; c.credential = nil
            c.scheduleCallStatePoll(id); spin(0.1)
            precondition(c.reads.isEmpty && c.callStatePolls.isEmpty)
        }
        // The ring bound ends an unanswered call locally, and only an unanswered one.
        for state in ["ringing", "answered", "answering", "answer-action", "outgoing", "test"] {
            let c = Coordinator(), id = UUID()
            c.callIDsByUUID[id] = "call"
            switch state {
            case "answered": c.answeredCallUUIDs.insert(id)
            case "answering": c.answerRequestedCallUUIDs.insert(id)
            case "answer-action": let action = CXAnswerCallAction(id); c.providerCallActions[action.uuid] = action
            case "outgoing": c.outgoingCallUUIDs.insert(id)
            case "test": c.testCallUUIDs.insert(id)
            default: break
            }
            c.scheduleRingTimeout(id)
            spin(0.1)
            precondition(c.ended.isEmpty, "the bound has not passed yet")
            spin(0.25)
            if state == "ringing" {
                precondition(c.ended.count == 1 && c.ended[0].1 == .unanswered && c.cleaned.count == 1)
            } else {
                precondition(c.ended.isEmpty && c.cleaned.isEmpty, "\(state) calls outlive the ring bound")
            }
            precondition(c.ringTimeouts.isEmpty)
        }
        // Cleanup cancels a pending ring bound.
        do {
            let c = Coordinator(), id = UUID()
            c.callIDsByUUID[id] = "call"
            c.scheduleRingTimeout(id)
            c.cleanupCall(id)
            spin(0.3)
            precondition(c.ended.isEmpty)
        }
        print("ring backstop regressions passed")
    }
}
