import Foundation

enum CXCallEndedReason { case failed, remoteEnded, unanswered }
final class CXCallUpdate {}
final class CXProviderConfiguration { var includesCallsInRecents = true }
struct ReportFailure: Error {}
final class CXProvider {
    var configuration = CXProviderConfiguration()
    var failReports = false
    var reported: [(UUID, Bool)] = []
    var ended: [(UUID, CXCallEndedReason)] = []
    func reportNewIncomingCall(with uuid: UUID, update: CXCallUpdate, completion: @escaping (Error?) -> Void) {
        reported.append((uuid, configuration.includesCallsInRecents))
        completion(failReports ? ReportFailure() : nil)
    }
    func reportCall(with uuid: UUID, endedAt: Date, reason: CXCallEndedReason) { ended.append((uuid, reason)) }
}
struct PresentedCall { let callID: String; var outgoingPhase = "connecting"; let createdAt: Date }

@MainActor
final class Coordinator {
    var callIDsByUUID: [UUID: String] = [:]
    var presentedCalls: [UUID: PresentedCall] = [:]
    var testCallUUIDs: Set<UUID> = []
    var preparationCallUUIDs: Set<UUID> = []
    var answeredCallUUIDs: Set<UUID> = []
    var answerRequestedCallUUIDs: Set<UUID> = []
    var outgoingCallUUIDs: Set<UUID> = []
    var endedCallUUIDs: Set<UUID> = []
    let callProvider = CXProvider()
    var commands: [String] = []

    func rememberEndedCall(_ uuid: UUID) { endedCallUUIDs.insert(uuid) }
    func configureCallHistory(enabled: Bool) { callProvider.configuration.includesCallsInRecents = enabled }
    // A decline must never reach the server: this records any attempt so the test can refuse it.
    func sendCallAction(verb: String, callUUID: UUID) { commands.append(verb) }
    func callStatePayload(uuid: UUID, call: PresentedCall, state: String) -> [String: Any] {
        ["callID": call.callID, "state": state]
    }
    func add(_ callID: String, at seconds: TimeInterval, uuid: UUID = UUID(), test: Bool = false) -> UUID {
        callIDsByUUID[uuid] = callID
        presentedCalls[uuid] = PresentedCall(callID: callID, createdAt: Date(timeIntervalSince1970: seconds))
        if test { testCallUUIDs.insert(uuid) }
        return uuid
    }
    // INSERT_PRODUCT_METHODS
}

@MainActor func spin() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }

@main struct Tests {
    @MainActor static func main() {
        // The current call is the earliest one, whatever order the dictionary yields.
        for _ in 0..<50 {
            let c = Coordinator()
            let later = c.add("later", at: 20)
            let test = c.add("test", at: 5, test: true)
            let earliest = c.add("earliest", at: 10)
            precondition(c.primaryCallUUID() == test)
            precondition(c.primaryCallUUID(realOnly: true) == earliest, "the stream follows the earliest real call")
            precondition(c.currentCallStatePayload()["callID"] as? String == "test")
            c.callIDsByUUID.removeValue(forKey: test)
            precondition(c.currentCallStatePayload()["callID"] as? String == "earliest")
            c.callIDsByUUID.removeValue(forKey: earliest)
            precondition(c.primaryCallUUID(realOnly: true) == later)
        }
        // Calls created at the same instant are ordered by UUID, not by hashing.
        let a = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let b = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        for _ in 0..<50 {
            let c = Coordinator()
            _ = c.add("b", at: 1, uuid: b); _ = c.add("a", at: 1, uuid: a)
            precondition(c.primaryCallUUID() == a)
        }
        precondition(Coordinator().currentCallStatePayload()["state"] as? String == "idle")
        // The state follows the call it reports.
        do {
            let c = Coordinator()
            let first = c.add("first", at: 1)
            _ = c.add("second", at: 2)
            c.answeredCallUUIDs.insert(first)
            precondition(c.currentCallStatePayload()["state"] as? String == "active")
        }

        // A second call is reported to CallKit and ended at once as missed, locally only.
        for (testCall, failing) in [(false, false), (true, false), (false, true)] {
            let c = Coordinator(), id = UUID()
            c.callProvider.configuration.includesCallsInRecents = false
            c.callProvider.failReports = failing
            var completed = 0
            c.declineConcurrentCall(uuid: id, callID: "second", update: CXCallUpdate(),
                                    testCall: testCall, mustReport: true) { completed += 1 }
            spin()
            precondition(completed == 1, "PushKit's completion runs once")
            precondition(c.callProvider.reported.count == 1 && c.callProvider.reported[0].0 == id)
            precondition(c.callProvider.reported[0].1 == !testCall, "a real missed call goes to Recents")
            precondition(c.callProvider.ended.map(\.0) == (failing ? [] : [id]))
            precondition(failing || c.callProvider.ended[0].1 == .unanswered)
            precondition(c.callProvider.configuration.includesCallsInRecents == false, "Recents setting restored")
            precondition(c.endedCallUUIDs.contains(id), "a late duplicate or terminal push cannot revive it")
            precondition(c.callIDsByUUID.isEmpty && c.commands.isEmpty, "nothing is claimed and the server is not told")
        }
        // A push that need not be reported is only remembered.
        do {
            let c = Coordinator(), id = UUID()
            var completed = 0
            c.declineConcurrentCall(uuid: id, callID: "second", update: CXCallUpdate(),
                                    testCall: false, mustReport: false) { completed += 1 }
            spin()
            precondition(completed == 1 && c.callProvider.reported.isEmpty && c.endedCallUUIDs.contains(id))
        }
        print("call concurrency regressions passed")
    }
}
