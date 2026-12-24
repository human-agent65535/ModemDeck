import CryptoKit
import Foundation
import os

enum ModemDeckSessionPhase { case launching, unpaired, loading, paired, unavailable }
enum ModemDeckConnectionState { case checking, online, offline }
struct ModemDeckMobileSession { let authenticated: Bool; var username = "owner" }
struct ModemDeckBootstrap {}

// INSERT_PRODUCT_METHODS

/// What stays on the phone when the app is closed.
@MainActor final class Phone {
    static var shared = Phone()
    enum Keychain { case works, locked, refusesRemoval }
    var keychain = Keychain.works
    var stored: ModemDeckCredential?
    var cachedMessages = false, pushConfigured = false, badge = 0, removalPending = false
    func paired(_ token: String) { stored = ModemDeckCredential(serverURL: "https://server.invalid", token: token); cachedMessages = true; pushConfigured = true; badge = 3 }
    var forgotten: Bool { stored == nil && !cachedMessages && !pushConfigured && badge == 0 }
}
struct KeychainFailure: Error {}
@MainActor final class ModemDeckCredentialStore {
    nonisolated static func keychainFailureStatus(_ error: Error) -> Int32? { error is KeychainFailure ? -25308 : nil }
    func load() throws -> ModemDeckCredential? {
        if Phone.shared.keychain == .locked { throw KeychainFailure() }
        return Phone.shared.stored
    }
    func save(_ credential: ModemDeckCredential) throws { Phone.shared.stored = credential }
    func clear() throws {
        if Phone.shared.keychain == .refusesRemoval { throw KeychainFailure() }
        Phone.shared.stored = nil
    }
}
@MainActor final class ModemDeckPushCoordinator {
    static let shared = ModemDeckPushCoordinator()
    func configure(store: ModemDeckCredentialStore) { Phone.shared.pushConfigured = true }
    func clearConfiguration() { Phone.shared.pushConfigured = false }
}
@MainActor final class UNUserNotificationCenter {
    static func current() -> UNUserNotificationCenter { UNUserNotificationCenter() }
    func setBadgeCount(_ count: Int) async throws { Phone.shared.badge = count }
}
@MainActor final class API {
    enum Server { case accepts, refuses, unreachable }
    var server = Server.accepts
    var requests: [String] = []
    func answer(_ request: String) throws {
        requests.append(request)
        switch server {
        case .accepts: break
        case .refuses: throw ModemDeckAPIError.server(status: 401, code: "pairing_rejected", message: "")
        case .unreachable: throw URLError(.notConnectedToInternet)
        }
    }
    func pair(with code: ModemDeckCredential) async throws -> (credential: ModemDeckCredential, session: ModemDeckMobileSession) {
        try answer("pair")
        return (ModemDeckCredential(serverURL: code.serverURL, token: "own"), ModemDeckMobileSession(authenticated: true))
    }
    func revokePairing() async throws { try answer("revoke") }
    func clearCachedData() { Phone.shared.cachedMessages = false }
    func cachedStartupData() async -> (session: ModemDeckMobileSession?, bootstrap: ModemDeckBootstrap?, contacts: [Int], threads: [Int], unread: Int, calls: [Int], recordings: [Int]) {
        (nil, nil, [], [], 0, [], [])
    }
}
@MainActor final class Store {
    func clear() {}
    func restore(_ values: [Int]) {}
    func restore(threads: [Int], unread: Int) {}
    func restore(calls: [Int], recordings: [Int]) {}
}
@MainActor final class Recovery {
    var running = false, asked = 0
    func enable() { running = true }
    func stop() { running = false }
    func requestFailed() { asked += 1 }
}

@MainActor final class Controller {
    var phase = ModemDeckSessionPhase.launching, connectionState = ModemDeckConnectionState.checking
    var session: ModemDeckMobileSession?, bootstrap: ModemDeckBootstrap?
    var errorMessage = "", callsFilter = "all"
    var pairingInProgress = false, reconnecting = false, credentialUnreadable = false
    var refreshGeneration = 0
    var credentialRemovalPending: Bool { get { Phone.shared.removalPending } set { Phone.shared.removalPending = newValue } }
    let credentialStore = ModemDeckCredentialStore(), api = API(), recovery = Recovery(), dialDraft = Store()
    let contactsStore = Store(), messagesStore = Store(), callsStore = Store(), incomingCallMode = Store()
    func stopRuntimeEvents(resetWatermark: Bool) {}
    func stopMessageEvents() {}
    func refresh() async { if phase == .paired { connectionState = .online } }
    func refreshNotificationStatus() async {}
    func refreshMicrophoneStatus() {}
    func text(_ chinese: String, _ english: String) -> String { english }
    // INSERT_CONTROLLER_METHODS
}

let code = #"{"version":1,"type":"modemdeck.ios.pairing","server_url":"https://server.invalid","token":"md_ios_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}"#

@main struct Tests {
    @MainActor static func open(_ prepare: (Phone) -> Void = { _ in }) async -> Controller {
        Phone.shared = Phone(); prepare(Phone.shared)
        let controller = Controller()
        await controller.start()
        return controller
    }
    @MainActor static func main() async {
        ModemDeckErrorLanguage.setChinese(false)
        // Pairing: the phone keeps the credential it was given, not the code, and starts working.
        do {
            let app = await open()
            precondition(app.phase == .unpaired && app.errorMessage.isEmpty)
            await app.pair(using: code)
            precondition(app.phase == .paired && app.connectionState == .online && app.errorMessage.isEmpty)
            precondition(Phone.shared.stored?.token == "own" && Phone.shared.pushConfigured && app.recovery.running)
            let restarted = Controller(); await restarted.start()
            precondition(restarted.phase == .paired && restarted.connectionState == .online, "the pairing survives a restart")
        }
        // Anything else that a camera reads, and a code the server refuses, changes nothing on the phone.
        for text in ["https://example.com", #"{"version":1,"type":"other","server_url":"https://server.invalid","token":"x"}"#,
                     code.replacingOccurrences(of: "https", with: "http")] {
            let app = await open(); await app.pair(using: text)
            precondition(app.phase == .unpaired && !app.errorMessage.isEmpty && Phone.shared.forgotten && app.api.requests.isEmpty)
        }
        do {
            let app = await open(); app.api.server = .refuses; await app.pair(using: code)
            precondition(app.phase == .unpaired && Phone.shared.forgotten && !app.pairingInProgress)
            precondition(app.errorMessage == "This pairing code no longer works. Create a new one in Web settings.")
            app.api.server = .accepts; await app.pair(using: code)
            precondition(app.phase == .paired && app.errorMessage.isEmpty, "the next code works")
        }
        // Disconnecting needs the server: without it the phone stays paired and can try again.
        do {
            let app = await open { $0.paired("own") }
            app.api.server = .unreachable; await app.disconnect()
            precondition(app.phase == .paired && !app.errorMessage.isEmpty && Phone.shared.stored != nil && Phone.shared.cachedMessages)
            app.api.server = .accepts; await app.disconnect()
            precondition(app.phase == .unpaired && Phone.shared.forgotten && !app.recovery.running)
            precondition(app.errorMessage.isEmpty, "the error of the first attempt is over")
            await app.pair(using: code)
            precondition(app.phase == .paired, "the phone can be paired again")
        }
        // Three ways the pairing ends without asking the server again. Each forgets everything, without an error.
        for end in [Controller.handleAuthenticationFailure, Controller.removeLocalPairing, Controller.passwordChanged] {
            let app = await open { $0.paired("own") }
            app.api.server = .refuses // the server does not know the credential any more
            await end(app)()
            precondition(app.phase == .unpaired && Phone.shared.forgotten && app.session == nil)
            precondition(app.api.requests.isEmpty && app.errorMessage.isEmpty, "nothing failed, so nothing is reported")
        }
        // A call push can start the app before the phone is unlocked. That is not the end of the pairing.
        do {
            let app = await open { $0.paired("own"); $0.keychain = .locked }
            precondition(app.phase != .unpaired && Phone.shared.stored != nil && Phone.shared.cachedMessages)
            Phone.shared.keychain = .works; await app.retryUnreadableCredential()
            precondition(app.phase == .paired && app.connectionState == .online)
        }
        // The Keychain refused to delete the credential: the app must not come back to that account.
        do {
            let app = await open { $0.paired("own"); $0.keychain = .refusesRemoval }
            await app.disconnect()
            precondition(app.phase == .unpaired && Phone.shared.stored != nil)
            let still = Controller(); await still.start()
            precondition(still.phase == .unpaired, "the account that was left must stay closed")
            Phone.shared.keychain = .works
            let later = Controller(); await later.start()
            precondition(later.phase == .unpaired && Phone.shared.stored == nil && !Phone.shared.removalPending)
        }
        print("pairing flow passed")
    }
}
