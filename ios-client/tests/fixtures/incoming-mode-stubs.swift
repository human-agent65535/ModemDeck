import Combine
import Foundation

// INSERT_PRODUCT_METHODS

@MainActor final class ModemDeckAPIClient {
    var reachable = true, receiveCalls = true
    private(set) var accountReads = 0
    private func answer<T>(_ value: T) throws -> T {
        guard reachable else { throw URLError(.timedOut) }
        return value
    }
    func callSettings() async throws -> ModemDeckGlobalCallSettings {
        accountReads += 1
        return try answer(.init(receiveCalls: receiveCalls, revision: 1))
    }
    func updateCallSettings(receiveCalls: Bool, revision: Int) async throws -> ModemDeckGlobalCallSettings {
        self.receiveCalls = receiveCalls
        return try answer(.init(receiveCalls: receiveCalls, revision: revision + 1))
    }
    func lineIncomingCalls(lineID: String) async throws -> ModemDeckLineIncomingCalls {
        try answer(.init(policy: "receive", revision: 1, effectivePolicy: receiveCalls ? "receive" : "do_not_disturb", globalReceiveCalls: receiveCalls,
                          enforcement: .init(available: true)))
    }
    func updateLineIncomingCallPolicy(lineID: String, policy: String, revision: Int) async throws -> ModemDeckLineIncomingCalls {
        try await lineIncomingCalls(lineID: lineID)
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

        // A member may not read the setting itself, but is told by the lines.
        let memberAPI = ModemDeckAPIClient(), member = ModemDeckIncomingCallModeStore(api: memberAPI)
        memberAPI.receiveCalls = false
        await member.refresh(account: false, lineIDs: ["a"])
        precondition(member.doNotDisturb == true && member.settings == nil && memberAPI.accountReads == 0)
        print("incoming call mode passed")
    }
}
