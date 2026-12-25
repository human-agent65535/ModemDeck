import Combine
import Foundation

// INSERT_PRODUCT_METHODS

@MainActor final class ModemDeckAPIClient {
    var reachable = true
    var receiveCalls = true { didSet { if receiveCalls != oldValue { revision += 1 } } }
    private var policy = "receive", revision = 1, policyRevision = 1
    private(set) var accountReads = 0

    /// Holds back the answers to what is asked from now on; they say what was the case when it was asked.
    var slow = false
    private var held: [CheckedContinuation<Void, Never>] = []
    var waiting: Int { held.count }
    func answerAll() {
        slow = false
        held.forEach { $0.resume() }
        held = []
    }

    private func answer<T>(_ value: T) async throws -> T {
        if slow { await withCheckedContinuation { held.append($0) } }
        guard reachable else { throw URLError(.timedOut) }
        return value
    }
    func callSettings() async throws -> ModemDeckGlobalCallSettings {
        accountReads += 1
        return try await answer(.init(receiveCalls: receiveCalls, revision: revision))
    }
    func updateCallSettings(receiveCalls: Bool, revision: Int) async throws -> ModemDeckGlobalCallSettings {
        self.receiveCalls = receiveCalls
        return .init(receiveCalls: receiveCalls, revision: self.revision)
    }
    func lineIncomingCalls(lineID: String) async throws -> ModemDeckLineIncomingCalls { try await answer(line) }
    func updateLineIncomingCallPolicy(lineID: String, policy: String, revision: Int) async throws -> ModemDeckLineIncomingCalls {
        self.policy = policy
        policyRevision += 1
        return line
    }
    private var line: ModemDeckLineIncomingCalls {
        .init(policy: policy, revision: policyRevision, effectivePolicy: receiveCalls ? policy : "do_not_disturb", globalReceiveCalls: receiveCalls,
              enforcement: .init(available: true))
    }
}

@main struct Tests {
    @MainActor static func main() async throws {
        // The first read fails. The next one, whatever causes it, reads everything there is to know.
        let api = ModemDeckAPIClient(), store = ModemDeckIncomingCallModeStore(api: api)
        api.reachable = false
        await store.refresh(account: true, lineIDs: ["a", "b"])
        precondition(store.settings == nil && store.linePolicies.isEmpty && store.doNotDisturb == nil)
        api.reachable = true
        api.receiveCalls = false
        await store.refresh(account: true, lineIDs: ["a", "b"])
        precondition(store.settings != nil && Set(store.linePolicies.keys) == ["a", "b"] && store.doNotDisturb == true)
        try await store.setDoNotDisturb(false)
        precondition(store.doNotDisturb == false && api.receiveCalls)

        // Somebody else turns it on, and a line is added.
        api.receiveCalls = false
        await store.refresh(account: true, lineIDs: ["a", "b", "c"])
        precondition(store.doNotDisturb == true && store.linePolicies.count == 3)
        await store.refresh(account: true, lineIDs: ["a"])
        precondition(Set(store.linePolicies.keys) == ["a"], "a line that is gone takes what is known about it along")

        // The user changes something while an earlier read is still on its way: its answer is out of date.
        func answersLate(_ change: () async throws -> Void) async throws {
            api.slow = true
            let late = Task { await store.refresh(account: true, lineIDs: ["a"]) }
            let lateLines = Task { await store.loadLinePolicies(lineIDs: ["a"]) }
            while api.waiting < 2 { await Task.yield() }
            api.slow = false
            try await change()
            api.answerAll()
            await late.value
            await lateLines.value
        }
        try await answersLate { try await store.setDoNotDisturb(false) }
        precondition(store.doNotDisturb == false, "the switch must not jump back")
        try await answersLate { try await store.setLinePolicy("do_not_disturb", lineID: "a") }
        precondition(store.linePolicies["a"]?.policy == "do_not_disturb", "nor the one of a line")

        // A member may not read the setting itself, but is told by the lines, also while the connection is broken.
        let memberAPI = ModemDeckAPIClient(), member = ModemDeckIncomingCallModeStore(api: memberAPI)
        memberAPI.receiveCalls = false
        await member.refresh(account: false, lineIDs: ["a"])
        precondition(member.doNotDisturb == true && member.settings == nil && memberAPI.accountReads == 0)
        memberAPI.reachable = false
        await member.refresh(account: false, lineIDs: ["a"])
        precondition(member.doNotDisturb == true, "one failed read must not say that calls ring")
        print("incoming call mode passed")
    }
}
