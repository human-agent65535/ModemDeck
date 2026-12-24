import Foundation
import os
import CryptoKit
import AVFoundation
import CallKit
import Darwin
import Intents
import PushKit
import Security
import UIKit
import UserNotifications

struct ModemDeckCredential: Codable {
    let serverURL: String
    let token: String

    var callControlScope: String {
        SHA256.hash(data: Data("\(serverURL)\u{0}\(token)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}

private struct ModemDeckCallEndIntent: Codable {
    let uuid: UUID
    let callID: String
    let verb: String
    let scope: String
    /// Absent on intents stored by earlier builds, which are kept until they complete.
    var createdAt: TimeInterval? = nil

    /// The server ends a call nobody owns long before this; after it the intent can only
    /// refer to a call that no longer exists, possibly under a pairing that is gone.
    static let retention: TimeInterval = 24 * 60 * 60

    var expired: Bool {
        guard let createdAt else { return false }
        return Date().timeIntervalSince1970 - createdAt > Self.retention
    }
}

// Owns only the remote termination transaction, which outlives CallKit's UI.
// All entry points and transport completions run on the main queue.
@MainActor
private final class ModemDeckCallEndOperation {
    enum Observation { case ended, owned, ringing, occupied, unknown }
    enum Outcome { case ended, handledElsewhere }
    /// Hangs up only a call that is this device's, and leaves one that still rings to the others.
    static let releaseVerb = "release"
    typealias Send = @MainActor (String, String, @escaping @MainActor (Result<Void, Error>) -> Void) -> Void
    typealias Read = @MainActor (@escaping @MainActor (Result<Observation, Error>) -> Void) -> Void

    private let send: Send
    private let read: Read
    private let schedule: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private let onComplete: @MainActor (Outcome) -> Void
    private let onDeferred: @MainActor (Error?) -> Void
    private let initialVerb: String
    private var waitingForAnswer: Bool
    private var inFlight = false
    private var paused = false
    private var finished = false
    private var commandAccepted = false
    private var retries = 0
    private var failedReads = 0
    private var scheduleGeneration = 0
    private var lastError: Error?
    private let retryDelays: [TimeInterval] = [0.5, 1, 2, 4, 8]

    init(
        verb: String,
        waitingForAnswer: Bool,
        send: @escaping Send,
        read: @escaping Read,
        schedule: @escaping @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { work() }
        },
        onComplete: @escaping @MainActor (Outcome) -> Void,
        onDeferred: @escaping @MainActor (Error?) -> Void
    ) {
        initialVerb = verb
        self.waitingForAnswer = waitingForAnswer
        self.send = send
        self.read = read
        self.schedule = schedule
        self.onComplete = onComplete
        self.onDeferred = onDeferred
    }

    func start() {
        guard !waitingForAnswer else { return }
        sendCommand(initialVerb)
    }

    func answerFinished() {
        guard waitingForAnswer else { return }
        waitingForAnswer = false
        // The answer may have succeeded despite an ambiguous HTTP failure.
        reconcile()
    }

    func resume() {
        guard !finished else { return }
        paused = false
        retries = 0
        failedReads = 0
        scheduleGeneration += 1
        reconcile()
    }

    func pause() {
        guard !finished else { return }
        paused = true
        scheduleGeneration += 1
        onDeferred(lastError)
    }

    func cancel() {
        finished = true
        scheduleGeneration += 1
    }

    private func sendCommand(_ verb: String) {
        guard !finished, !paused, !waitingForAnswer, !inFlight else { return }
        inFlight = true
        // A new attempt is permitted only after a successful state read. Never
        // blindly replay an indeterminate hardware command with a new identity.
        let requestID = "ios-callkit-\(verb)-\(UUID().uuidString.lowercased())"
        send(verb, requestID) { [weak self] result in
            guard let self, !self.finished else { return }
            self.inFlight = false
            switch result {
            case .success: self.commandAccepted = true
            case .failure(let error): self.lastError = error
            }
            self.reconcile()
        }
    }

    private func reconcile() {
        guard !finished, !paused, !waitingForAnswer, !inFlight else { return }
        inFlight = true
        read { [weak self] result in
            guard let self, !self.finished else { return }
            self.inFlight = false
            switch result {
            case .success(.ended): self.complete(.ended)
            case .success(.occupied): self.complete(.handledElsewhere)
            case .success(.ringing) where self.initialVerb == Self.releaseVerb: self.complete(.handledElsewhere)
            case .success(let state):
                self.failedReads = 0
                let sends = !self.commandAccepted && self.retries < self.retryDelays.count
                // The next call has to wait until this one has ended, so the server is asked for
                // as long as it still lists it.
                self.retry {
                    if !sends {
                        // A 2xx is command acceptance, not a terminal snapshot.
                        self.reconcile()
                    } else {
                        switch state {
                        case .owned: self.sendCommand("hangup")
                        case .ringing: self.sendCommand("reject")
                        default: self.reconcile()
                        }
                    }
                }
            case .failure(let error):
                self.lastError = error
                self.failedReads += 1
                guard self.failedReads <= self.retryDelays.count else { self.pause(); return }
                self.retry { self.reconcile() }
            }
        }
    }

    private func retry(_ operation: @escaping () -> Void) {
        guard !paused else { return }
        let delay = retryDelays[min(retries, retryDelays.count - 1)]
        retries += 1
        scheduleGeneration += 1
        let generation = scheduleGeneration
        schedule(delay) { [weak self] in
            guard let self, !self.finished, !self.paused,
                  generation == self.scheduleGeneration else { return }
            operation()
        }
    }

    private func complete(_ outcome: Outcome) {
        finished = true
        scheduleGeneration += 1
        onComplete(outcome)
    }
}

private enum ModemDeckNativeError: LocalizedError {
    case notConfigured
    case invalidServerURL
    case invalidToken
    case invalidPath
    case invalidMethod
    case invalidResponse
    case noActiveCall
    case microphoneDenied
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return ModemDeckErrorLanguage.text("此设备尚未与 ModemDeck 配对。", "This iOS device is not paired with ModemDeck.")
        case .invalidServerURL:
            return ModemDeckErrorLanguage.text(
                "配对地址无效：服务器地址必须以 https:// 开头。",
                "The pairing address is invalid. The server address must start with https://."
            )
        case .invalidToken:
            return ModemDeckErrorLanguage.text("配对码无效，请在网页设置中重新生成二维码。", "The pairing code is invalid. Generate a new QR code in Web settings.")
        case .invalidPath:
            return ModemDeckErrorLanguage.text("请求的 ModemDeck API 路径无效。", "The requested ModemDeck API path is invalid.")
        case .invalidMethod:
            return ModemDeckErrorLanguage.text("请求的 HTTP 方法无效。", "The requested HTTP method is invalid.")
        case .invalidResponse:
            return ModemDeckErrorLanguage.text("ModemDeck 返回了无法识别的响应，请稍后重试。", "ModemDeck returned an invalid response. Try again shortly.")
        case .noActiveCall:
            return ModemDeckErrorLanguage.text("当前没有进行中的 iOS 通话。", "There is no active iOS call.")
        case .microphoneDenied:
            return ModemDeckErrorLanguage.text("通话需要麦克风权限，请在“设置”中允许。", "Microphone access is required for calls. Allow it in Settings.")
        case .keychain(let status):
            return ModemDeckErrorLanguage.text("钥匙串操作失败（\(status)）。", "Keychain operation failed (\(status)).")
        }
    }
}

/// Keychain access is thread safe; the API client reads the pairing from background tasks.
final class ModemDeckCredentialStore: Sendable {
    private let service: String
    private let account = "active-ios-pairing"
    #if DEBUG
    private let uatCredential = OSAllocatedUnfairLock<ModemDeckCredential?>(initialState: nil)
    #endif

    init(bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "modemdeck") {
        service = "\(bundleIdentifier).ios-pairing"
    }

    func load() throws -> ModemDeckCredential? {
        #if DEBUG
        if let uatCredential = uatCredential.withLock({ $0 }) {
            return uatCredential
        }
        #endif
        var result: CFTypeRef?
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data else {
            throw ModemDeckNativeError.keychain(status)
        }
        do {
            return try JSONDecoder().decode(ModemDeckCredential.self, from: data)
        } catch {
            try? clear()
            throw ModemDeckNativeError.invalidResponse
        }
    }

    func save(_ credential: ModemDeckCredential) throws {
        let data = try JSONEncoder().encode(credential)
        let query = baseQuery()
        let update: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw ModemDeckNativeError.keychain(updateStatus)
        }
        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw ModemDeckNativeError.keychain(addStatus)
        }
    }

    func clear() throws {
        #if DEBUG
        let clearedUATCredential = uatCredential.withLock { credential in
            defer { credential = nil }
            return credential != nil
        }
        if clearedUATCredential {
            return
        }
        #endif
        let status = SecItemDelete(baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ModemDeckNativeError.keychain(status)
        }
    }

    /// The Keychain status behind a failed read, or nil when the read failed for
    /// another reason (a stored pairing that could not be decoded is removed).
    /// A caller uses it to tell "cannot be read right now" from "not paired".
    static func keychainFailureStatus(_ error: Error) -> OSStatus? {
        if case ModemDeckNativeError.keychain(let status) = error { return status }
        return nil
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    #if DEBUG
    func installUATCredential(_ credential: ModemDeckCredential) {
        uatCredential.withLock { $0 = credential }
    }
    #endif
}

private struct ModemDeckPushRegistration: Encodable {
    let apnsToken: String
    let voipToken: String
    let environment: String
    let bundleID: String

    enum CodingKeys: String, CodingKey {
        case apnsToken = "apns_token"
        case voipToken = "voip_token"
        case environment
        case bundleID = "bundle_id"
    }
}

struct ModemDeckNotificationRoute: Equatable {
    let messageID: String
    let lineID: String
    let threadKey: String
}

struct ModemDeckRuntimeCallState: Decodable {
    let id: String
    let revision: Int64
    let lineID: String
    let direction: String
    let remoteNumber: String
    let displayName: String?
    let phase: String
    let active: Bool
    let ended: Bool
    let wasAnswered: Bool
    let endReason: String?
    let failureCode: String?
    let controlState: String?
    let mediaAvailable: Bool

    enum CodingKeys: String, CodingKey {
        case id, revision, direction, phase, active, ended
        case lineID = "line_id"
        case remoteNumber = "remote_number"
        case displayName = "display_name"
        case wasAnswered = "was_answered"
        case endReason = "end_reason"
        case failureCode = "failure_code"
        case controlState = "control_state"
        case mediaAvailable = "media_available"
    }
}

final class ModemDeckRuntimeCallStream: NSObject, URLSessionDataDelegate {
    typealias StateHandler = (ModemDeckRuntimeCallState) -> Void
    typealias CompletionHandler = (_ status: Int, _ error: Error?) -> Void

    private let request: URLRequest
    private let onState: StateHandler
    private let onEvent: ((String, Data) -> Void)?
    private let onOpen: (() -> Void)?
    private let onCompletion: CompletionHandler
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var buffer = Data()
    private var eventName = "message"
    private var dataLines: [String] = []
    private var statusCode = 0
    private var accepted = false
    private var cancelled = false
    private var completed = false

    init(
        request: URLRequest,
        onState: @escaping StateHandler = { _ in },
        onEvent: ((String, Data) -> Void)? = nil,
        onOpen: (() -> Void)? = nil,
        onCompletion: @escaping CompletionHandler
    ) {
        self.request = request
        self.onState = onState
        self.onEvent = onEvent
        self.onOpen = onOpen
        self.onCompletion = onCompletion
        super.init()
    }

    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 90
        configuration.timeoutIntervalForResource = 7 * 24 * 60 * 60
        let session = URLSession(
            configuration: configuration,
            delegate: self,
            delegateQueue: .main
        )
        self.session = session
        let task = session.dataTask(with: request)
        self.task = task
        task.resume()
    }

    func cancel() {
        dispatchPrecondition(condition: .onQueue(.main))
        cancelled = true
        task?.cancel()
        session?.invalidateAndCancel()
        task = nil
        session = nil
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let response = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(status: 0, error: ModemDeckNativeError.invalidResponse)
            return
        }
        statusCode = response.statusCode
        ModemDeckDiagnostics.shared.recordRequest(dataTask.originalRequest, response: response, error: nil)
        let contentType = response.value(forHTTPHeaderField: "Content-Type")?
            .lowercased() ?? ""
        accepted = response.statusCode == 200 && contentType.contains("text/event-stream")
        completionHandler(accepted ? .allow : .cancel)
        if accepted {
            onOpen?()
        } else {
            finish(status: response.statusCode, error: nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        guard accepted, !completed, !cancelled else { return }
        buffer.append(data)
        consumeLines()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        ModemDeckDiagnostics.shared.recordRequest(task.originalRequest, response: task.response, error: error)
        guard !cancelled else { return }
        finish(status: statusCode, error: error)
    }

    private func consumeLines() {
        while !completed, !cancelled, let newline = buffer.firstIndex(of: 0x0A) {
            var lineData = buffer[..<newline]
            buffer.removeSubrange(...newline)
            if lineData.last == 0x0D {
                lineData = lineData.dropLast()
            }
            guard let line = String(data: lineData, encoding: .utf8) else {
                finish(status: statusCode, error: ModemDeckNativeError.invalidResponse)
                return
            }
            consume(line: line)
        }
    }

    private func consume(line: String) {
        if line.isEmpty {
            dispatchEvent()
            return
        }
        guard !line.hasPrefix(":") else { return }
        let parts = line.split(
            separator: ":",
            maxSplits: 1,
            omittingEmptySubsequences: false
        )
        let field = String(parts[0])
        var value = parts.count == 2 ? String(parts[1]) : ""
        if value.hasPrefix(" ") {
            value.removeFirst()
        }
        switch field {
        case "event":
            eventName = value.isEmpty ? "message" : value
        case "data":
            dataLines.append(value)
        default:
            break
        }
    }

    private func dispatchEvent() {
        defer {
            eventName = "message"
            dataLines.removeAll(keepingCapacity: true)
        }
        guard !dataLines.isEmpty,
              let data = dataLines.joined(separator: "\n").data(using: .utf8) else {
            return
        }
        guard eventName == "call_state" else {
            onEvent?(eventName, data)
            return
        }
        let decoder = JSONDecoder()
        guard let state = try? decoder.decode(ModemDeckRuntimeCallState.self, from: data) else {
            finish(status: statusCode, error: ModemDeckNativeError.invalidResponse)
            return
        }
        onState(state)
    }

    private func finish(status: Int, error: Error?) {
        guard !completed else { return }
        completed = true
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        onCompletion(status, error)
    }
}

/// Notified by the main-actor call coordinator.
@MainActor
protocol ModemDeckCallStateObserver: AnyObject {
    func callStateDidChange(_ state: [String: Any])
    func callTerminationDidChange(_ callID: String, status: String)
}

extension ModemDeckCallStateObserver {
    func callTerminationDidChange(_ callID: String, status: String) {}
}

/// Main-actor owner of PushKit, CallKit and call state. `@preconcurrency` on the delegate
/// conformances is sound because `PKPushRegistry(queue: .main)` and
/// `CXProvider.setDelegate(_:queue: .main)` deliver every callback on the main queue; the
/// runtime check it adds would trap if that ever changed.
@MainActor
final class ModemDeckPushCoordinator: NSObject, @preconcurrency PKPushRegistryDelegate, @preconcurrency CXProviderDelegate {
    static let shared = ModemDeckPushCoordinator()

    private struct RequestedCallAction {
        let callUUID: UUID
        let completion: @MainActor (Result<Void, Error>) -> Void
    }

    private struct PendingOutgoingCall {
        let preparation: ModemDeckCallPreparation
        let callID: String
        let lineID: String
        let remoteNumber: String
        let displayName: String
        let completion: @MainActor (Result<UUID, Error>) -> Void
    }

    private struct PresentedCall {
        var callID: String
        let lineID: String
        let remoteNumber: String
        let displayName: String
        let direction: String
        var outgoingPhase: String = "connecting"
        let testCall: Bool
        let createdAt: Date
        var activeAt: Date?
        var testPhase = ""
        var testRemainingMS = 0
        var serverInputDBFS = -96
        var capturedPeakDBFS = -96
        var serverReceivedPackets = 0
        var microphoneDBFS: Int?
        var mediaState = "connecting"
        var localCapturedFrames = 0
        var localSentPackets = 0
    }

    private struct CallControlTarget {
        let callID: String
        let credential: ModemDeckCredential
    }

    private static let maximumRememberedEndedCalls = 64
    /// The longest an incoming call rings here when nothing from the server ends it.
    private static let incomingRingTimeout: TimeInterval = 120
    /// How often the server's call state is read while a call rings or its stream is down.
    private static let callStatePollInterval: TimeInterval = 5

    private let callProvider: CXProvider
    private let callController = CXCallController()
    private var pushRegistry: PKPushRegistry?
    private var credentialStore: ModemDeckCredentialStore?
    private var apnsToken: String?
    private var voipToken: String?
    private var tokenSyncTask: URLSessionDataTask?
    private var tokenSyncRetryWorkItem: DispatchWorkItem?
    private var tokenSyncRetryAttempt = 0
    private var tokenSyncGeneration = 0
    private var apnsRegistrationRetryWorkItem: DispatchWorkItem?
    private var apnsRegistrationRetryAttempt = 0
    private var pendingNotificationRoute: ModemDeckNotificationRoute?
    private var runtimeCallStream: ModemDeckRuntimeCallStream?
    private var runtimeCallReconnectWorkItem: DispatchWorkItem?
    private var runtimeCallRetryAttempt = 0
    private var runtimeCallGeneration = 0
    private var runtimeCallTargetID: String?
    private var runtimeCallRevision: Int64 = -1
    /// Whether the current stream has reported its call. One that is still connecting may never.
    private var runtimeCallReported = false
    private var callIDsByUUID: [UUID: String] = [:]
    private var answeredCallUUIDs: Set<UUID> = []
    private var answerRequestedCallUUIDs: Set<UUID> = []
    private var answerRequestsInFlight: Set<UUID> = []
    private var pendingCallEnds: [UUID: ModemDeckCallEndOperation] = [:]
    private var callEndBackgroundTasks: [UUID: UIBackgroundTaskIdentifier] = [:]
    private static let pendingCallEndsKey = "modemdeck.pending-call-ends.v1"
    private lazy var pendingEndIntents: [UUID: ModemDeckCallEndIntent] = {
        guard let data = UserDefaults.standard.data(forKey: Self.pendingCallEndsKey) else { return [:] }
        // Each intent is a hang-up the server may still be owed: one unreadable entry must
        // not discard the others.
        struct Entry: Decodable {
            let intent: ModemDeckCallEndIntent?
            init(from decoder: Decoder) throws { intent = try? ModemDeckCallEndIntent(from: decoder) }
        }
        guard let entries = try? JSONDecoder().decode([Entry].self, from: data) else {
            ModemDeckDiagnostics.shared.record(.storage, "pending_call_ends_unreadable")
            return [:]
        }
        let readable = entries.compactMap(\.intent)
        if readable.count != entries.count {
            ModemDeckDiagnostics.shared.record(.storage, "pending_call_ends_unreadable")
        }
        let intents = readable.filter { !$0.expired }
        return Dictionary(intents.map { ($0.uuid, $0) }, uniquingKeysWith: { _, latest in latest })
    }()
    private var testCallUUIDs: Set<UUID> = []
    private var audioTestCallUUIDs: Set<UUID> = []
    private var outgoingCallUUIDs: Set<UUID> = []
    private var mutedCallUUIDs: Set<UUID> = []
    private var preferredRecordingByUUID: [UUID: Bool] = [:]
    private var requestedCallActions: [UUID: RequestedCallAction] = [:]
    private var providerCallActions: [UUID: CXCallAction] = [:]
    private var presentedCalls: [UUID: PresentedCall] = [:]
    private var callAudioSessions: [UUID: ModemDeckCallAudioSession] = [:]
    private var preparationCallUUIDs: Set<UUID> = []
    private var pendingOutgoingCalls: [UUID: PendingOutgoingCall] = [:]
    private var testCallTimeouts: [UUID: DispatchWorkItem] = [:]
    private var ringTimeouts: [UUID: DispatchWorkItem] = [:]
    private var callStatePolls: [UUID: DispatchWorkItem] = [:]
    private var endedCallUUIDs: Set<UUID> = []
    private var endedCallOrder: [UUID] = []
    private lazy var testCallTone = ModemDeckTestCallTone()
    private var activeAudioSession: AVAudioSession?
    private weak var callStateObserver: ModemDeckCallStateObserver?
    private var started = false

    private override init() {
        let configuration = CXProviderConfiguration()
        configuration.supportsVideo = false
        configuration.includesCallsInRecents = true
        configuration.maximumCallsPerCallGroup = 1
        configuration.maximumCallGroups = 1
        configuration.supportedHandleTypes = [.phoneNumber, .generic]
        callProvider = CXProvider(configuration: configuration)
        super.init()
        callProvider.setDelegate(self, queue: .main)
    }

    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !started else { return }
        started = true

        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        pushRegistry = registry
        UIApplication.shared.registerForRemoteNotifications()
    }

    func configure(store: ModemDeckCredentialStore) {
        let configure = { [weak self] in
            guard let self else { return }
            self.credentialStore = store
            self.configureDiagnostics()
            self.start()
            self.syncTokens()
            self.resumePendingCallEnds()
            self.startRuntimeCallStream(forceRestart: true)
        }
        if Thread.isMainThread {
            configure()
        } else {
            DispatchQueue.main.async(execute: configure)
        }
    }

    /// The number a system call request asks this app to call: a tap on one of this
    /// app's entries in Phone Recents, this app chosen on a contact card, or Siri.
    /// Recents still sends the older audio-call intent, so both are read.
    static func dialNumber(from activity: NSUserActivity) -> String? {
        let contacts = (activity.interaction?.intent as? CallIntentContacts)?.contacts
        let number = contacts?.first?.personHandle?.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return number.isEmpty ? nil : number
    }

    /// The number a system message request asks this app to write to: this app
    /// chosen on a contact card's message button, or a Siri suggestion.
    static func messageRecipient(from activity: NSUserActivity) -> String? {
        guard let intent = activity.interaction?.intent as? INSendMessageIntent else { return nil }
        let number = intent.recipients?.first?.personHandle?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return number.isEmpty ? nil : number
    }

    /// Tells the system an SMS to this number went through this app, which is what
    /// lets a contact card's message button offer the app. The text is not donated.
    static func donateSentMessage(to number: String) {
        let number = number.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !number.isEmpty else { return }
        let person = INPerson(
            personHandle: INPersonHandle(value: number, type: .phoneNumber),
            nameComponents: nil, displayName: nil, image: nil,
            contactIdentifier: nil, customIdentifier: nil
        )
        let intent = INSendMessageIntent(
            recipients: [person], outgoingMessageType: .outgoingMessageText, content: nil,
            speakableGroupName: nil, conversationIdentifier: number, serviceName: nil,
            sender: nil, attachments: nil
        )
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .outgoing
        // Intents may call this off-main and the SDK block is not @Sendable, so it must not
        // inherit this type's main-actor isolation.
        interaction.donate { @Sendable error in
            if let error { ModemDeckDiagnostics.shared.record(.app, "message_donation_failed", error: error) }
        }
    }

    /// Tells the system a real call with this number went through this app, which is
    /// what lets it offer the app for that contact. Test calls are never donated.
    private func donateCall(number: String, displayName: String, outgoing: Bool) {
        let person = INPerson(
            personHandle: INPersonHandle(value: number, type: .phoneNumber),
            nameComponents: nil, displayName: displayName, image: nil,
            contactIdentifier: nil, customIdentifier: nil
        )
        let intent = INStartCallIntent(
            callRecordFilter: nil, callRecordToCallBack: nil, audioRoute: .unknown,
            destinationType: .normal, contacts: [person], callCapability: .audioCall
        )
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = outgoing ? .outgoing : .incoming
        interaction.donate { @Sendable error in
            if let error { ModemDeckDiagnostics.shared.record(.callkit, "call_donation_failed", error: error) }
        }
    }

    func clearConfiguration() {
        // The numbers this pairing called or wrote to leave with it.
        INInteraction.deleteAll { @Sendable _ in }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.cancelPendingCallEnds()
            self.credentialStore = nil
            ModemDeckDiagnostics.shared.configure(scope: nil)
            self.apnsRegistrationRetryWorkItem?.cancel()
            self.apnsRegistrationRetryWorkItem = nil
            self.apnsRegistrationRetryAttempt = 0
            self.tokenSyncRetryWorkItem?.cancel()
            self.tokenSyncRetryWorkItem = nil
            self.tokenSyncRetryAttempt = 0
            self.tokenSyncGeneration &+= 1
            self.tokenSyncTask?.cancel()
            self.tokenSyncTask = nil
            self.stopRuntimeCallStream()
            self.endAllCalls(reason: .failed)
        }
    }

    func applicationDidBecomeActive() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.configureDiagnostics()
            UIApplication.shared.registerForRemoteNotifications()
            self.syncTokens()
            self.resumePendingCallEnds()
            self.startRuntimeCallStream()
        }
    }

    func connectionMayBeAvailable() {
        DispatchQueue.main.async { [weak self] in
            self?.resumePendingCallEnds()
            self?.startRuntimeCallStream(forceRestart: true)
            ModemDeckDiagnostics.shared.flush()
        }
    }

    private func configureDiagnostics() {
        guard let credential = loadCredential() else {
            ModemDeckDiagnostics.shared.configure(scope: nil)
            return
        }
        ModemDeckDiagnostics.shared.configure(scope: credential.callControlScope,
                                              authorization: "Bearer \(credential.token)") { data, completion in
            guard let request = try? authorizedRequest(credential: credential,
                path: "/api/v1/mobile/diagnostics", method: "POST",
                headers: ["Content-Type": "application/json"], body: data, timeout: 15) else {
                completion(400)
                return {}
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 15
            configuration.timeoutIntervalForResource = 20
            // Deliberately uninstrumented: uploading diagnostics must not generate
            // another upload. This session also outlives call audio teardown.
            let session = URLSession(configuration: configuration)
            let task = session.dataTask(with: request) { _, response, error in
                completion(error == nil ? (response as? HTTPURLResponse)?.statusCode ?? 0 : 0)
                session.finishTasksAndInvalidate()
            }
            task.resume()
            return { session.invalidateAndCancel() }
        }
    }

    private func startRuntimeCallStream(forceRestart: Bool = false) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard credentialStore != nil else { return }
        guard let target = primaryCallUUID(realOnly: true), let callID = callIDsByUUID[target] else {
            if runtimeCallStream != nil || runtimeCallReconnectWorkItem != nil {
                stopRuntimeCallStream()
            }
            return
        }
        if runtimeCallStream != nil,
           runtimeCallTargetID == callID,
           !forceRestart {
            return
        }
        runtimeCallGeneration &+= 1
        runtimeCallReconnectWorkItem?.cancel()
        runtimeCallReconnectWorkItem = nil
        runtimeCallStream?.cancel()
        runtimeCallStream = nil
        runtimeCallTargetID = callID
        runtimeCallRevision = -1
        runtimeCallReported = false

        var queryAllowed = CharacterSet.urlQueryAllowed
        queryAllowed.remove(charactersIn: "&=?+#")
        guard let encodedCallID = callID.addingPercentEncoding(
            withAllowedCharacters: queryAllowed
        ),
              let credential = loadCredential(),
              let request = try? authorizedRequest(
                  credential: credential,
                  path: "/api/v1/runtime/events?call_id=\(encodedCallID)",
                  method: "GET",
                  headers: ["Accept": "text/event-stream"],
                  timeout: 90
              ) else {
            scheduleRuntimeCallReconnect()
            return
        }
        let generation = runtimeCallGeneration
        let stream = ModemDeckRuntimeCallStream(
            request: request,
            onState: { [weak self] state in
                self?.acceptRuntimeCallState(state, callID: callID, generation: generation)
            },
            onCompletion: { [weak self] status, error in
                guard let self, generation == self.runtimeCallGeneration else { return }
                self.runtimeCallStream = nil
                if status == 401 {
                    NotificationCenter.default.post(
                        name: .modemDeckAuthenticationFailed,
                        object: nil
                    )
                    return
                }
                if status == 403 || status == 404 {
                    if let uuid = self.callIDsByUUID.first(where: {
                        $0.value == callID
                    })?.key {
                        self.reportCallEnded(
                            with: uuid,
                            endedAt: Date(),
                            reason: .failed
                        )
                        self.cleanupCall(uuid)
                    }
                    return
                }
                if let error, (error as NSError).code != NSURLErrorCancelled {
                    ModemDeckDiagnostics.shared.record(.network, "call_stream_closed", error: error)
                }
                self.scheduleRuntimeCallReconnect()
            }
        )
        runtimeCallStream = stream
        stream.start()
        scheduleCallStatePoll(target)
    }

    private func acceptRuntimeCallState(_ state: ModemDeckRuntimeCallState, callID: String, generation: Int) {
        guard generation == runtimeCallGeneration,
              state.id == callID, state.revision >= runtimeCallRevision else { return }
        // Ownership is live lease state and can change without a database revision.
        runtimeCallRetryAttempt = 0
        runtimeCallRevision = state.revision
        runtimeCallReported = true
        reconcileRuntimeCall(state)
    }

    private func scheduleRuntimeCallReconnect() {
        ModemDeckDiagnostics.shared.record(.network, "call_stream_reconnect", fields: ["attempt": String(runtimeCallRetryAttempt)])
        dispatchPrecondition(condition: .onQueue(.main))
        // Until the stream is back, the server's call state is read directly.
        for uuid in Array(callIDsByUUID.keys) { scheduleCallStatePoll(uuid) }
        guard credentialStore != nil,
              let callID = runtimeCallTargetID,
              callIDsByUUID.contains(where: {
                  $0.value == callID && !testCallUUIDs.contains($0.key)
              }) else {
            return
        }
        runtimeCallReconnectWorkItem?.cancel()
        let delay = ModemDeckBackoff.delay(ModemDeckBackoff.connectionSeconds, attempt: runtimeCallRetryAttempt)
        runtimeCallRetryAttempt += 1
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.runtimeCallReconnectWorkItem = nil
            self.startRuntimeCallStream()
        }
        runtimeCallReconnectWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func stopRuntimeCallStream() {
        dispatchPrecondition(condition: .onQueue(.main))
        runtimeCallGeneration &+= 1
        runtimeCallReconnectWorkItem?.cancel()
        runtimeCallReconnectWorkItem = nil
        runtimeCallRetryAttempt = 0
        runtimeCallStream?.cancel()
        runtimeCallStream = nil
        runtimeCallTargetID = nil
        runtimeCallRevision = -1
    }

    private func reconcileRuntimeCall(_ runtimeCall: ModemDeckRuntimeCallState) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let uuid = callIDsByUUID.first(where: {
            $0.value == runtimeCall.id && !testCallUUIDs.contains($0.key)
        })?.key else {
            return
        }
        let phase = runtimeCall.phase.lowercased()
        if runtimeCall.ended {
            reportCallEnded(
                with: uuid,
                endedAt: Date(),
                reason: callEndedReason(from: runtimeCall, uuid: uuid)
            )
            cleanupCall(uuid, terminationState: callEndedReason(from: runtimeCall, uuid: uuid) == .failed ? "failed" : "ended")
            return
        }
        if runtimeCall.controlState?.lowercased() == "occupied" {
            reportCallEnded(
                with: uuid,
                endedAt: Date(),
                reason: .answeredElsewhere
            )
            cleanupCall(uuid, terminationState: "handled_elsewhere")
            return
        }
        presentedCalls[uuid]?.outgoingPhase = phase
        callAudioSessions[uuid]?.applyRuntimeState(phase: phase)
        publishCallState()
    }

    func observeCallState(_ observer: ModemDeckCallStateObserver) {
        DispatchQueue.main.async { [weak self, weak observer] in
            guard let self, let observer else { return }
            self.callStateObserver = observer
            observer.callStateDidChange(self.currentCallStatePayload())
        }
    }

    func currentCallState(
        completion: @escaping @MainActor ([String: Any]) -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            completion(self?.currentCallStatePayload() ?? ["state": "idle"])
        }
    }

    func setCurrentCallMuted(
        _ muted: Bool,
        callID: String? = nil,
        completion: @escaping @MainActor (Result<Void, Error>) -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let uuid = self.answeredCallUUIDs.first(where: {
                      callID == nil || self.callIDsByUUID[$0] == callID
                  }) else {
                completion(.failure(ModemDeckNativeError.noActiveCall))
                return
            }
            let action = CXSetMutedCallAction(call: uuid, muted: muted)
            let actionUUID = action.uuid
            self.requestedCallActions[actionUUID] = RequestedCallAction(
                callUUID: uuid,
                completion: completion
            )
            self.callController.request(CXTransaction(action: action)) { error in
                DispatchQueue.main.async {
                    if let error {
                        self.finishRequestedCallAction(actionUUID, result: .failure(error))
                    }
                }
            }
        }
    }

    func setPreferredCallRecording(callID: String, enabled: Bool?) {
        let update = { [weak self] in
            guard let self,
                  let uuid = self.callIDsByUUID.first(where: { $0.value == callID })?.key else {
                return
            }
            if let enabled {
                self.preferredRecordingByUUID[uuid] = enabled
            } else {
                self.preferredRecordingByUUID.removeValue(forKey: uuid)
            }
        }
        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    func startOutgoingCall(
        callID: String,
        lineID: String,
        remoteNumber: String,
        displayName: String,
        preparation: ModemDeckCallPreparation,
        completion: @escaping @MainActor (Result<UUID, Error>) -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let existing = self.callIDsByUUID.first(where: {
                $0.value == callID
            })?.key {
                completion(.success(existing))
                return
            }
            do {
                try self.validateOutgoingCallStart()
            } catch {
                completion(.failure(error))
                return
            }
            self.configureCallHistory(enabled: true)
            ModemDeckCallAudioSession.prepareAudioSession()
            let uuid = UUID()
            self.pendingOutgoingCalls[uuid] = PendingOutgoingCall(
                preparation: preparation,
                callID: callID,
                lineID: lineID,
                remoteNumber: remoteNumber,
                displayName: displayName,
                completion: completion
            )
            let handle = CXHandle(type: .phoneNumber, value: remoteNumber)
            let action = CXStartCallAction(call: uuid, handle: handle)
            action.isVideo = false
            self.callController.request(CXTransaction(action: action)) { [weak self] error in
                guard let error else {
                    DispatchQueue.main.async {
                        self?.donateCall(number: remoteNumber, displayName: displayName, outgoing: true)
                    }
                    return
                }
                DispatchQueue.main.async {
                    guard let pending = self?.pendingOutgoingCalls.removeValue(
                        forKey: uuid
                    ) else {
                        return
                    }
                    pending.completion(.failure(error))
                }
            }
        }
    }

    func validateOutgoingCallStart() throws {
        dispatchPrecondition(condition: .onQueue(.main))
        guard callIDsByUUID.isEmpty, pendingOutgoingCalls.isEmpty, pendingCallEnds.isEmpty else {
            throw NSError(domain: "ModemDeckCallKit", code: 409, userInfo: [
                NSLocalizedDescriptionKey: pendingCallEnds.isEmpty
                    ? ModemDeckErrorLanguage.text("已有另一个 iOS 通话正在进行。", "Another iOS call is already active.")
                    : ModemDeckErrorLanguage.text("上一个通话仍在结束中。", "The previous call is still ending.")
            ])
        }
    }

    func answerCall(
        callID: String,
        completion: @escaping @MainActor (Result<Void, Error>) -> Void
    ) {
        requestCallKitAction(callID: callID, completion: completion) { uuid in
            CXAnswerCallAction(call: uuid)
        }
    }

    func requestMicrophoneAccess(
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        DispatchQueue.main.async {
            if #available(iOS 17.0, *) {
                switch AVAudioApplication.shared.recordPermission {
                case .granted:
                    completion(true)
                case .denied:
                    completion(false)
                case .undetermined:
                    // Like the iOS 16 block below: not @Sendable in the SDK, called off-main.
                    AVAudioApplication.requestRecordPermission { @Sendable granted in
                        DispatchQueue.main.async { completion(granted) }
                    }
                @unknown default:
                    completion(false)
                }
            } else {
                let session = AVAudioSession.sharedInstance()
                switch session.recordPermission {
                case .granted:
                    completion(true)
                case .denied:
                    completion(false)
                case .undetermined:
                    // The SDK does not mark this block @Sendable; without the annotation it
                    // would inherit main-actor isolation, but the system calls it off-main.
                    session.requestRecordPermission { @Sendable granted in
                        DispatchQueue.main.async { completion(granted) }
                    }
                @unknown default:
                    completion(false)
                }
            }
        }
    }

    func endCall(
        callID: String,
        completion: @escaping @MainActor (Result<Void, Error>) -> Void
    ) {
        requestCallKitAction(callID: callID, completion: completion) { uuid in
            CXEndCallAction(call: uuid)
        }
    }

    func playDTMF(
        callID: String,
        digits: String,
        completion: @escaping @MainActor (Result<Void, Error>) -> Void
    ) {
        requestCallKitAction(callID: callID, completion: completion) { uuid in
            CXPlayDTMFCallAction(call: uuid, digits: digits, type: .singleTone)
        }
    }

    func didRegisterForRemoteNotifications(deviceToken: Data) {
        ModemDeckDiagnostics.shared.record(.push, "registered")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.apnsRegistrationRetryWorkItem?.cancel()
            self.apnsRegistrationRetryWorkItem = nil
            self.apnsRegistrationRetryAttempt = 0
            self.apnsToken = deviceToken.hexString
            self.syncTokens()
        }
    }

    func didFailToRegisterForRemoteNotifications(error: Error) {
        DispatchQueue.main.async { [weak self] in
            ModemDeckDiagnostics.shared.record(.push, "registration_failed", error: error)
            self?.scheduleAPNSRegistrationRetry()
        }
    }

    /// Callable from any thread: notification delegates hop to the main queue here.
    nonisolated static func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) {
        // A push payload is an immutable property list decoded by the system; nothing
        // mutates it, so handing it to the main queue cannot race.
        nonisolated(unsafe) let userInfo = userInfo
        ModemDeckDiagnostics.shared.record(.push, "notification_received")
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .modemDeckRemoteNotification,
                object: nil,
                userInfo: userInfo
            )
        }
    }

    /// Callable from any thread: notification delegates hop to the main queue here.
    nonisolated static func handleNotificationResponse(_ userInfo: [AnyHashable: Any]) {
        // A push payload is an immutable property list decoded by the system; nothing
        // mutates it, so handing it to the main queue cannot race.
        nonisolated(unsafe) let userInfo = userInfo
        ModemDeckDiagnostics.shared.record(.push, "notification_opened")
        DispatchQueue.main.async {
            let coordinator = ModemDeckPushCoordinator.shared
            if let route = coordinator.notificationRoute(from: userInfo) {
                coordinator.pendingNotificationRoute = route
                NotificationCenter.default.post(
                    name: .modemDeckNotificationResponse,
                    object: nil,
                    userInfo: userInfo
                )
            }
            NotificationCenter.default.post(
                name: .modemDeckRemoteNotification,
                object: nil,
                userInfo: userInfo
            )
        }
    }

    func consumePendingNotificationRoute() -> ModemDeckNotificationRoute? {
        dispatchPrecondition(condition: .onQueue(.main))
        defer { pendingNotificationRoute = nil }
        return pendingNotificationRoute
    }

    func pushRegistry(
        _ registry: PKPushRegistry,
        didUpdate pushCredentials: PKPushCredentials,
        for type: PKPushType
    ) {
        guard type == .voIP else { return }
        ModemDeckDiagnostics.shared.record(.push, "voip_registered")
        voipToken = pushCredentials.token.hexString
        syncTokens()
    }

    func pushRegistry(
        _ registry: PKPushRegistry,
        didInvalidatePushTokenFor type: PKPushType
    ) {
        guard type == .voIP else { return }
        ModemDeckDiagnostics.shared.record(.push, "voip_registration_invalidated")
        voipToken = nil
    }

    func pushRegistry(
        _ registry: PKPushRegistry,
        didReceiveIncomingPushWith payload: PKPushPayload,
        for type: PKPushType,
        completion: @escaping () -> Void
    ) {
        guard type == .voIP else {
            completion()
            return
        }
        // PushKit calls this on the registry's main queue and this class only invokes the
        // completion there, so the system's non-Sendable handler never leaves the main actor.
        nonisolated(unsafe) let completion = completion
        handleVoIPPush(
            payload.dictionaryPayload,
            mustReport: true,
            completion: { completion() }
        )
    }

    @available(iOS 26.4, *)
    func pushRegistry(
        _ registry: PKPushRegistry,
        didReceiveIncomingVoIPPushWith payload: PKPushPayload,
        metadata: PKVoIPPushMetadata,
        withCompletionHandler completion: @escaping () -> Void
    ) {
        // See the iOS 16 variant: the handler is only invoked on the main actor.
        nonisolated(unsafe) let completion = completion
        handleVoIPPush(
            payload.dictionaryPayload,
            mustReport: metadata.mustReport,
            completion: { completion() }
        )
    }

    /// Reports the tokens Apple has handed out so far. The server keeps the one that is missing.
    private func syncTokens() {
        dispatchPrecondition(condition: .onQueue(.main))
        let hasAPNSToken = !(apnsToken ?? "").isEmpty
        let hasVoIPToken = !(voipToken ?? "").isEmpty
        guard let credentialStore, hasAPNSToken || hasVoIPToken else {
            return
        }

        let credential: ModemDeckCredential
        do {
            guard let loaded = try credentialStore.load() else { return }
            credential = loaded
        } catch {
            // The Keychain can be unreadable when a push wakes the app before the first
            // unlock; without a retry the server would keep a stale token.
            ModemDeckDiagnostics.shared.record(.push, "registration_sync_failed", error: error)
            scheduleTokenSyncRetry()
            return
        }

        guard let bundleID = Bundle.main.bundleIdentifier,
              !bundleID.isEmpty else {
            return
        }
        let configuredEnvironment = Bundle.main.object(
            forInfoDictionaryKey: "ModemDeckAPNSEnvironment"
        ) as? String
        let environment = configuredEnvironment == "production"
            ? "production"
            : "development"
        let registration = ModemDeckPushRegistration(
            apnsToken: apnsToken ?? "",
            voipToken: voipToken ?? "",
            environment: environment,
            bundleID: bundleID
        )
        let request: URLRequest
        do {
            request = try authorizedRequest(
                credential: credential,
                path: "/api/v1/mobile/push",
                method: "PUT",
                headers: [
                    "Accept": "application/json",
                    "Content-Type": "application/json"
                ],
                body: try JSONEncoder().encode(registration),
                timeout: 15
            )
        } catch {
            // Not retried: the same token and server address would fail the same way.
            ModemDeckDiagnostics.shared.record(.push, "registration_sync_failed", error: error)
            return
        }

        tokenSyncRetryWorkItem?.cancel()
        tokenSyncRetryWorkItem = nil
        tokenSyncGeneration &+= 1
        let generation = tokenSyncGeneration
        tokenSyncTask?.cancel()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        tokenSyncTask = URLSession(configuration: configuration).diagnosticDataTask(with: request) { [weak self] _, response, error in
            DispatchQueue.main.async {
                guard let self, generation == self.tokenSyncGeneration else { return }
                self.tokenSyncTask = nil
                if let error {
                    guard (error as NSError).code != NSURLErrorCancelled else { return }
                    ModemDeckDiagnostics.shared.record(.push, "registration_sync_failed", error: error)
                    self.scheduleTokenSyncRetry()
                    return
                }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard (200..<300).contains(status) else {
                    ModemDeckDiagnostics.shared.record(.push, "registration_sync_rejected", fields: ["http_status": String(status)])
                    if status == 401 {
                        NotificationCenter.default.post(
                            name: .modemDeckAuthenticationFailed,
                            object: nil
                        )
                    } else if status == 408 || status == 429 || status >= 500 {
                        self.scheduleTokenSyncRetry()
                    }
                    return
                }
                self.tokenSyncRetryAttempt = 0
            }
        }
        tokenSyncTask?.resume()
    }

    private func scheduleAPNSRegistrationRetry() {
        dispatchPrecondition(condition: .onQueue(.main))
        apnsRegistrationRetryWorkItem?.cancel()
        let delay = ModemDeckBackoff.delay(ModemDeckBackoff.pushSeconds, attempt: apnsRegistrationRetryAttempt)
        apnsRegistrationRetryAttempt += 1
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.apnsRegistrationRetryWorkItem = nil
            UIApplication.shared.registerForRemoteNotifications()
        }
        apnsRegistrationRetryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func scheduleTokenSyncRetry() {
        dispatchPrecondition(condition: .onQueue(.main))
        tokenSyncRetryWorkItem?.cancel()
        let delay = ModemDeckBackoff.delay(ModemDeckBackoff.pushSeconds, attempt: tokenSyncRetryAttempt)
        tokenSyncRetryAttempt += 1
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.tokenSyncRetryWorkItem = nil
            self.syncTokens()
        }
        tokenSyncRetryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func notificationRoute(
        from userInfo: [AnyHashable: Any]
    ) -> ModemDeckNotificationRoute? {
        let rawMessage = userInfo["modemdeck_message"]
        let message: [AnyHashable: Any]
        if let value = rawMessage as? [AnyHashable: Any] {
            message = value
        } else if let value = rawMessage as? [String: Any] {
            message = Dictionary(uniqueKeysWithValues: value.map { (AnyHashable($0.key), $0.value) })
        } else {
            return nil
        }
        let threadKey = (message["thread_key"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !threadKey.isEmpty else { return nil }
        return ModemDeckNotificationRoute(
            messageID: (message["message_id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            lineID: (message["line_id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            threadKey: threadKey
        )
    }

    private func handleVoIPPush(
        _ payload: [AnyHashable: Any],
        mustReport: Bool,
        completion: @escaping @MainActor () -> Void
    ) {
        if let callEnd = payload["modemdeck_call_end"] as? [AnyHashable: Any] {
            reportTerminalCall(
                from: callEnd,
                mustReport: mustReport,
                completion: completion
            )
            return
        }
        let call = (payload["modemdeck_call"] as? [AnyHashable: Any]) ??
            (payload["call"] as? [AnyHashable: Any]) ?? payload
        let event = stringValue(call["event"])?.lowercased() ?? "incoming"
        if event == "ended" || event == "terminal" || event == "cancelled" {
            reportTerminalCall(
                from: call,
                mustReport: mustReport,
                completion: completion
            )
            return
        }
        reportIncomingCall(from: call, mustReport: mustReport, completion: completion)
    }

    private func reportIncomingCall(
        from call: [AnyHashable: Any],
        mustReport: Bool,
        completion: @escaping @MainActor () -> Void
    ) {
        ModemDeckDiagnostics.shared.record(.push, "voip_incoming_received", callID: stringValue(call["call_id"]))
        let callID = stringValue(call["call_id"]) ?? stringValue(call["id"])
        guard let callID, !callID.isEmpty,
              let uuidText = stringValue(call["uuid"]),
              let uuid = UUID(uuidString: uuidText) else {
            ModemDeckDiagnostics.shared.record(.push, "invalid_incoming_identity")
            reportUnpresentedPush(
                uuid: stringValue(call["uuid"]).flatMap(UUID.init(uuidString:)),
                call: call,
                mustReport: mustReport,
                completion: completion
            )
            return
        }

        let number = stringValue(call["remote_number"]) ??
            stringValue(call["number"]) ??
            ModemDeckErrorLanguage.text("未知号码", "Unknown number")
        let lineID = stringValue(call["line_id"]) ?? ""
        let displayName = stringValue(call["display_name"]) ?? number
        let isTestCall = booleanValue(call["test_call"])
        let isAudioTest = isTestCall && booleanValue(call["test_audio"])
        let update = Self.callUpdate(number: number, displayName: displayName, testCall: isTestCall)

        // A late push for an ended call, or a duplicate for one already shown,
        // starts nothing new but must still be reported to CallKit.
        if endedCallUUIDs.contains(uuid) || callIDsByUUID[uuid] != nil {
            reportUnpresentedPush(uuid: uuid, call: call, mustReport: mustReport, completion: completion)
            return
        }
        // One call at a time: a call arriving while another rings or is in progress is declined.
        if !callIDsByUUID.isEmpty || !pendingOutgoingCalls.isEmpty {
            declineConcurrentCall(uuid: uuid, callID: callID, update: update,
                                  testCall: isTestCall, mustReport: mustReport, completion: completion)
            return
        }

        callIDsByUUID[uuid] = callID
        presentedCalls[uuid] = PresentedCall(
            callID: callID,
            lineID: lineID,
            remoteNumber: number,
            displayName: displayName,
            direction: "incoming",
            testCall: isTestCall,
            createdAt: Date(),
            activeAt: nil
        )
        answeredCallUUIDs.remove(uuid)
        answerRequestedCallUUIDs.remove(uuid)
        mutedCallUUIDs.remove(uuid)
        if isTestCall {
            testCallUUIDs.insert(uuid)
            if isAudioTest { audioTestCallUUIDs.insert(uuid) }
        } else {
            testCallUUIDs.remove(uuid)
        }
        if !isTestCall || isAudioTest {
            // CallKit can deliver an answer before report completion reaches main.
            if let credential = loadCredential() {
                _ = installAudioSession(uuid: uuid, callID: callID, credential: credential)
            }
        }
        configureCallHistory(enabled: !booleanValue(call["test_call"]))
        let remoteNumber = update.remoteHandle?.value
        let callerName = update.localizedCallerName
        callProvider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
            DispatchQueue.main.async {
                guard let self else {
                    completion()
                    return
                }
                guard self.callIDsByUUID[uuid] == callID,
                      !self.endedCallUUIDs.contains(uuid) else {
                    completion()
                    return
                }
                if let error {
                    ModemDeckDiagnostics.shared.record(.callkit, "report_incoming_failed", error: error)
                    if isAudioTest { self.sendEndCallAction(verb: "hangup", callUUID: uuid) }
                    self.cleanupCall(uuid, failureMessage: isAudioTest ? error.localizedDescription : nil)
                } else if isTestCall {
                    self.scheduleTestCallTimeout(uuid, after: self.answeredCallUUIDs.contains(uuid) ? 60 : 30)
                    self.publishCallState()
                } else if self.callAudioSessions[uuid] != nil {
                    if let number = remoteNumber {
                        self.donateCall(number: number, displayName: callerName ?? number, outgoing: false)
                    }
                    self.startRuntimeCallStream(forceRestart: true)
                    self.scheduleRingTimeout(uuid)
                    self.scheduleCallStatePoll(uuid)
                    self.publishCallState()
                } else {
                    self.reportCallEnded(
                        with: uuid,
                        endedAt: Date(),
                        reason: .failed
                    )
                    self.cleanupCall(uuid)
                }
                completion()
            }
        }
    }

    private func reportTerminalCall(
        from call: [AnyHashable: Any],
        mustReport: Bool,
        completion: @escaping @MainActor () -> Void
    ) {
        guard let uuidText = stringValue(call["uuid"]),
              let uuid = UUID(uuidString: uuidText) else {
            ModemDeckDiagnostics.shared.record(.push, "invalid_terminal_identity")
            reportUnpresentedPush(uuid: nil, call: call, mustReport: mustReport, completion: completion)
            return
        }
        let callExists = callIDsByUUID[uuid] != nil ||
            callController.callObserver.calls.contains(where: { $0.uuid == uuid })
        if endedCallUUIDs.contains(uuid) && !callExists {
            reportUnpresentedPush(uuid: uuid, call: call, mustReport: mustReport, completion: completion)
            return
        }

        let reason = callEndedReason(from: call, uuid: uuid)
        if callExists {
            // CallKit rejects the duplicate report for a live UUID; making it
            // still satisfies PushKit before the call is ended normally.
            satisfyPushReport(uuid: uuid, call: call, mustReport: mustReport) {
                self.reportCallEnded(with: uuid, endedAt: Date(), reason: reason)
                self.cleanupCall(uuid)
                completion()
            }
            return
        }

        rememberEndedCall(uuid)
        guard mustReport else {
            completion()
            return
        }

        let update = callUpdate(from: call)
        configureCallHistory(enabled: !booleanValue(call["test_call"]))
        callProvider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
            DispatchQueue.main.async {
                guard let self else {
                    completion()
                    return
                }
                if let error {
                    ModemDeckDiagnostics.shared.record(.callkit, "reconcile_terminal_failed", error: error)
                } else {
                    self.reportCallEnded(
                        with: uuid,
                        endedAt: Date(),
                        reason: reason
                    )
                }
                completion()
            }
        }
    }

    /// Reports the second call, as PushKit requires, then ends it at once as missed. The
    /// server is not told to reject it: a reject ends the modem call on every device that
    /// rings for it, and another device may still answer it.
    private func declineConcurrentCall(
        uuid: UUID,
        callID: String,
        update: CXCallUpdate,
        testCall: Bool,
        mustReport: Bool,
        completion: @escaping @MainActor () -> Void
    ) {
        ModemDeckDiagnostics.shared.record(.callkit, "concurrent_call_declined", callID: callID)
        rememberEndedCall(uuid)
        guard mustReport else {
            completion()
            return
        }
        let previousRecents = callProvider.configuration.includesCallsInRecents
        configureCallHistory(enabled: !testCall)
        callProvider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
            DispatchQueue.main.async {
                guard let self else {
                    completion()
                    return
                }
                if let error {
                    ModemDeckDiagnostics.shared.record(.callkit, "report_incoming_failed", error: error)
                } else {
                    self.callProvider.reportCall(with: uuid, endedAt: Date(), reason: .unanswered)
                }
                self.configureCallHistory(enabled: previousRecents)
                completion()
            }
        }
    }

    /// PushKit terminates apps that finish a VoIP push without reporting a call,
    /// and repeated misses stop VoIP delivery. For a push that presents no new
    /// call, report a placeholder outside Recents and end it at once. A UUID
    /// CallKit already shows is re-reported instead, which CallKit rejects.
    private func reportUnpresentedPush(
        uuid: UUID?,
        call: [AnyHashable: Any],
        mustReport: Bool,
        completion: @escaping @MainActor () -> Void
    ) {
        guard mustReport else {
            completion()
            return
        }
        if let uuid, callIDsByUUID[uuid] != nil ||
            callController.callObserver.calls.contains(where: { $0.uuid == uuid }) {
            satisfyPushReport(uuid: uuid, call: call, mustReport: true, completion: completion)
            return
        }
        // A fresh UUID keeps the placeholder apart from the ended call's state.
        let reportUUID = UUID()
        let previousRecents = callProvider.configuration.includesCallsInRecents
        configureCallHistory(enabled: false)
        callProvider.reportNewIncomingCall(with: reportUUID, update: callUpdate(from: call)) { [weak self] error in
            DispatchQueue.main.async {
                guard let self else {
                    completion()
                    return
                }
                if error == nil {
                    self.callProvider.reportCall(with: reportUUID, endedAt: Date(), reason: .remoteEnded)
                }
                self.configureCallHistory(enabled: previousRecents)
                ModemDeckDiagnostics.shared.record(.push, "voip_placeholder_reported")
                completion()
            }
        }
    }

    /// Reports a UUID CallKit already shows. CallKit answers with
    /// callUUIDAlreadyExists and keeps the call; the report satisfies PushKit.
    private func satisfyPushReport(
        uuid: UUID,
        call: [AnyHashable: Any],
        mustReport: Bool,
        completion: @escaping @MainActor () -> Void
    ) {
        guard mustReport else {
            completion()
            return
        }
        callProvider.reportNewIncomingCall(with: uuid, update: callUpdate(from: call)) { [weak self] error in
            DispatchQueue.main.async {
                // If the original report already failed and was cleaned up,
                // this report created an untracked call: end it at once.
                if error == nil, let self, self.callIDsByUUID[uuid] == nil {
                    self.callProvider.reportCall(with: uuid, endedAt: Date(), reason: .remoteEnded)
                }
                completion()
            }
        }
    }

    private func callUpdate(from call: [AnyHashable: Any]) -> CXCallUpdate {
        let number = stringValue(call["remote_number"]) ??
            stringValue(call["number"]) ??
            ModemDeckErrorLanguage.text("未知号码", "Unknown number")
        let displayName = stringValue(call["display_name"]) ?? number
        return Self.callUpdate(
            number: number, displayName: displayName, testCall: booleanValue(call["test_call"])
        )
    }

    /// What every call shows and allows in the system call screen, however it started: one
    /// audio call that cannot be held or merged; a test call has no keypad and no phone number.
    private static func callUpdate(number: String, displayName: String, testCall: Bool) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: testCall ? .generic : .phoneNumber, value: number)
        update.localizedCallerName = displayName
        update.hasVideo = false
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = !testCall
        return update
    }

    private func callEndedReason(
        from call: [AnyHashable: Any],
        uuid: UUID
    ) -> CXCallEndedReason {
        let observedCall = callController.callObserver.calls.first(where: { $0.uuid == uuid })
        if answeredCallUUIDs.contains(uuid) || answerRequestedCallUUIDs.contains(uuid) ||
            observedCall?.hasConnected == true {
            // A call this device answered was not taken elsewhere, but it can still have failed.
            let failed = stringValue(call["reason"])?.lowercased() == "failed" ||
                stringValue(call["phase"])?.lowercased() == "failed"
            return failed ? .failed : .remoteEnded
        }
        switch stringValue(call["reason"])?.lowercased() {
        case "answered_elsewhere":
            return .answeredElsewhere
        case "declined_elsewhere":
            return .declinedElsewhere
        case "unanswered", "timeout", "timed_out", "no_answer":
            return .unanswered
        case "failed":
            return .failed
        default:
            break
        }
        let endReason = stringValue(call["end_reason"])?.lowercased()
        let failureCode = stringValue(call["failure_code"])?.lowercased()
        if endReason == "rejected" || failureCode == "rejected" {
            return .declinedElsewhere
        }
        if booleanValue(call["was_answered"]) {
            return .answeredElsewhere
        }
        if stringValue(call["phase"])?.lowercased() == "failed" || failureCode != nil {
            return .failed
        }
        return .remoteEnded
    }

    private func callEndedReason(
        from call: ModemDeckRuntimeCallState,
        uuid: UUID
    ) -> CXCallEndedReason {
        let observedCall = callController.callObserver.calls.first(where: { $0.uuid == uuid })
        if answeredCallUUIDs.contains(uuid) || answerRequestedCallUUIDs.contains(uuid) ||
            observedCall?.hasConnected == true {
            // A call this device answered was not taken elsewhere, but it can still have failed.
            return call.phase.lowercased() == "failed" ? .failed : .remoteEnded
        }
        let endReason = call.endReason?.lowercased() ?? ""
        let failureCode = call.failureCode?.lowercased() ?? ""
        if endReason.contains("answered_elsewhere") ||
            failureCode.contains("answered_elsewhere") {
            return .answeredElsewhere
        }
        if endReason.contains("reject") || endReason.contains("declin") ||
            failureCode.contains("reject") || failureCode.contains("declin") {
            return .declinedElsewhere
        }
        if call.wasAnswered {
            return .answeredElsewhere
        }
        if call.phase.lowercased() == "failed" || !failureCode.isEmpty {
            return .failed
        }
        if presentedCalls[uuid]?.direction == "incoming" {
            return .unanswered
        }
        return .remoteEnded
    }

    private func sendCallAction(
        verb: String,
        callUUID: UUID,
        digits: String = "",
        recordingEnabled: Bool? = nil,
        operationID: String? = nil,
        target: CallControlTarget? = nil,
        completion: @escaping @MainActor (Result<Void, Error>) -> Void
    ) {
        guard let callID = target?.callID ?? callIDsByUUID[callUUID] else {
            completion(.failure(ModemDeckNativeError.noActiveCall))
            return
        }
        guard let credential = target?.credential ?? loadCredential() else {
            completion(.failure(ModemDeckNativeError.notConfigured))
            return
        }

        let encodedCallID = modemDeckPathSegment(callID)
        let requestID = operationID ?? [
            "ios-callkit",
            verb,
            callUUID.uuidString.lowercased()
        ].joined(separator: "-")
        var payload: [String: Any] = ["request_id": requestID]
        if !digits.isEmpty {
            payload["digits"] = digits
        }
        if verb == "answer", let recordingEnabled {
            payload["recording_enabled"] = recordingEnabled
        }
        guard !encodedCallID.isEmpty,
              let body = try? JSONSerialization.data(withJSONObject: payload),
              let request = try? authorizedRequest(
                  credential: credential,
                  path: "\(audioTestCallUUIDs.contains(callUUID) ? "/api/v1/mobile/call-tests" : "/api/v1/calls")/\(encodedCallID)/\(verb)",
                  method: "POST",
                  headers: [
                      "Accept": "application/json",
                      "Content-Type": "application/json",
                      "Idempotency-Key": requestID
                  ],
                  body: body,
                  timeout: 15
              ) else {
            completion(.failure(ModemDeckNativeError.invalidResponse))
            return
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        let session = URLSession(configuration: configuration)
        session.diagnosticDataTask(with: request) { _, response, error in
            session.finishTasksAndInvalidate()
            DispatchQueue.main.async {
                if let error {
                    completion(.failure(error))
                    return
                }
                guard let status = (response as? HTTPURLResponse)?.statusCode,
                      (200..<300).contains(status) else {
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    completion(.failure(NSError(
                        domain: "ModemDeckCallKit",
                        code: status,
                        userInfo: [
                            NSLocalizedDescriptionKey: ModemDeckErrorLanguage.text(
                                "ModemDeck 通话操作返回了 HTTP \(status)。",
                                "ModemDeck call action returned HTTP \(status)."
                            )
                        ]
                    )))
                    return
                }
                completion(.success(()))
            }
        }.resume()
    }

    func providerDidReset(_ provider: CXProvider) {
        ModemDeckDiagnostics.shared.record(.callkit, "provider_reset")
        failRequestedCallActions(ModemDeckCallAudioError.callEnded)
        failPendingOutgoingCalls(ModemDeckCallAudioError.callEnded)
        for uuid in Array(callIDsByUUID.keys) {
            if !isLocalTestCall(uuid) {
                sendEndCallAction(verb: endCallVerb(uuid), callUUID: uuid)
            }
            cleanupCall(uuid)
        }
        if let activeAudioSession { ModemDeckCallAudioSession.didDeactivate(activeAudioSession) }
        activeAudioSession = nil
        testCallTone.stop()
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        ModemDeckDiagnostics.shared.record(.callkit, "answer_requested")
        let uuid = action.callUUID
        let answerInProgress = providerCallActions.values.contains {
            $0 is CXAnswerCallAction && $0.callUUID == uuid
        }
        trackProviderCallAction(action)
        guard callIDsByUUID[uuid] != nil else {
            finishProviderCallAction(
                action,
                result: .failure(ModemDeckNativeError.noActiveCall)
            )
            return
        }
        // Repeated system/app actions share the first answer's permission,
        // server and media result instead of starting a second media connection.
        if answerInProgress { return }
        if presentedCalls[uuid]?.activeAt != nil {
            finishProviderCallAction(action, result: .success(()))
            return
        }
        if isLocalTestCall(uuid) {
            answeredCallUUIDs.insert(uuid)
            finishProviderCallAction(action, result: .success(()))
            markCallActive(uuid)
            if let activeAudioSession {
                testCallTone.start(audioSession: activeAudioSession)
            }
            return
        }
        requestMicrophoneAccess { [weak self] granted in
            guard let self else {
                action.fail()
                return
            }
            guard self.providerCallActions[action.uuid] != nil else { return }
            guard granted else {
                self.finishProviderCallAction(
                    action,
                    result: .failure(ModemDeckNativeError.microphoneDenied)
                )
                return
            }
            ModemDeckCallAudioSession.prepareAudioSession()
            self.performAnswer(action, uuid: uuid)
        }
    }

    private func performAnswer(_ action: CXAnswerCallAction, uuid: UUID) {
        guard providerCallActions[action.uuid] != nil else { return }
        answerRequestedCallUUIDs.insert(uuid)
        answerRequestsInFlight.insert(uuid)
        callAudioSessions[uuid]?.startControlHeartbeat()
        publishCallState()
        sendCallAction(
            verb: "answer",
            callUUID: uuid,
            recordingEnabled: preferredRecordingByUUID[uuid]
        ) { [weak self] result in
            guard let self else {
                action.fail()
                return
            }
            self.answerRequestsInFlight.remove(uuid)
            self.pendingCallEnds[uuid]?.answerFinished()
            guard self.providerCallActions[action.uuid] != nil else { return }
            switch result {
            case .failure(let error):
                ModemDeckDiagnostics.shared.record(.callkit, "answer_failed", error: error)
                self.sendEndCallAction(verb: ModemDeckCallEndOperation.releaseVerb, callUUID: uuid, reconcileFirst: true)
                self.answerRequestedCallUUIDs.remove(uuid)
                self.finishProviderCallAction(action, result: .failure(error))
                self.reportCallEnded(with: uuid, endedAt: Date(), reason: .failed)
                self.cleanupCall(uuid, failureMessage: error.localizedDescription)
            case .success:
                guard self.callIDsByUUID[uuid] != nil,
                      let audioSession = self.callAudioSessions[uuid] else {
                    self.sendEndCallAction(verb: "hangup", callUUID: uuid, reconcileFirst: true)
                    self.finishProviderCallAction(
                        action,
                        result: .failure(ModemDeckNativeError.noActiveCall)
                    )
                    self.reportCallEnded(with: uuid, endedAt: Date(), reason: .failed)
                    self.cleanupCall(uuid)
                    return
                }
                self.answeredCallUUIDs.insert(uuid)
                if self.audioTestCallUUIDs.contains(uuid) {
                    self.scheduleTestCallTimeout(uuid, after: 60)
                }
                audioSession.connect { [weak self, weak audioSession] mediaResult in
                    guard let self,
                          let audioSession,
                          self.callAudioSessions[uuid] === audioSession,
                          self.providerCallActions[action.uuid] != nil else { return }
                    self.answerRequestedCallUUIDs.remove(uuid)
                    switch mediaResult {
                    case .success:
                        self.finishProviderCallAction(action, result: .success(()))
                        self.markCallActive(uuid)
                    case .failure(let error):
                        ModemDeckDiagnostics.shared.record(.callkit, "audio_connect_failed", error: error)
                        self.finishProviderCallAction(action, result: .failure(error))
                        self.sendEndCallAction(verb: "hangup", callUUID: uuid)
                        self.reportCallEnded(
                            with: uuid,
                            endedAt: Date(),
                            reason: .failed
                        )
                        self.cleanupCall(uuid, failureMessage: error.localizedDescription)
                    }
                }
            }
        }
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        ModemDeckDiagnostics.shared.record(.callkit, "end_requested")
        let uuid = action.callUUID
        trackProviderCallAction(action)
        guard callIDsByUUID[uuid] != nil else {
            finishProviderCallAction(action, result: .success(()))
            return
        }
        if testCallUUIDs.contains(uuid) {
            if audioTestCallUUIDs.contains(uuid) {
                sendEndCallAction(verb: "hangup", callUUID: uuid)
            }
            finishProviderCallAction(action, result: .success(()))
            cleanupCall(uuid)
            return
        }
        let verb = endCallVerb(uuid)
        // Snapshot and dispatch the server command before cleanup removes its identity.
        // CallKit must not keep ringing (or keep audio alive) while HTTP completes.
        sendEndCallAction(verb: verb, callUUID: uuid)
        finishProviderCallAction(action, result: .success(()))
        cleanupCall(uuid)
    }

    private func endCallVerb(_ uuid: UUID) -> String {
        outgoingCallUUIDs.contains(uuid) || answeredCallUUIDs.contains(uuid) ||
            answerRequestedCallUUIDs.contains(uuid) ? "hangup" : "reject"
    }

    private func sendEndCallAction(verb: String, callUUID: UUID, reconcileFirst: Bool = false) {
        if preparationCallUUIDs.contains(callUUID) {
            callAudioSessions[callUUID]?.stop()
            return
        }
        if audioTestCallUUIDs.contains(callUUID) {
            // It rings on this device only, so there is nobody to leave it to.
            sendCallAction(verb: "hangup", callUUID: callUUID) { result in
                if case .failure(let error) = result {
                    ModemDeckDiagnostics.shared.record(.callkit, "test_cleanup_failed", error: error)
                }
            }
            return
        }
        guard !testCallUUIDs.contains(callUUID), pendingCallEnds[callUUID] == nil,
              let callID = callIDsByUUID[callUUID], let credential = loadCredential() else { return }
        let intent = ModemDeckCallEndIntent(uuid: callUUID, callID: callID,
                                           verb: verb, scope: credential.callControlScope,
                                           createdAt: Date().timeIntervalSince1970)
        pendingEndIntents[callUUID] = intent
        savePendingEndIntents()
        installPendingCallEnd(intent, credential: credential, reconcileFirst: reconcileFirst)
    }

    private func installPendingCallEnd(
        _ intent: ModemDeckCallEndIntent,
        credential: ModemDeckCredential,
        reconcileFirst: Bool
    ) {
        let uuid = intent.uuid
        let target = CallControlTarget(callID: intent.callID, credential: credential)
        let operation = ModemDeckCallEndOperation(
            verb: intent.verb,
            waitingForAnswer: answerRequestsInFlight.contains(uuid),
            send: { [weak self] verb, requestID, completion in
                guard let self else { completion(.failure(ModemDeckNativeError.noActiveCall)); return }
                self.sendCallAction(verb: verb, callUUID: uuid, operationID: requestID,
                                    target: target, completion: completion)
            },
            read: { [weak self] completion in
                guard let self else { completion(.failure(ModemDeckNativeError.noActiveCall)); return }
                self.readCallEndState(target: target, completion: completion)
            },
            onComplete: { [weak self] outcome in
                guard let self else { return }
                self.pendingCallEnds.removeValue(forKey: uuid)
                self.pendingEndIntents.removeValue(forKey: uuid)
                self.savePendingEndIntents()
                self.finishCallEndBackgroundTask(uuid)
                self.publishCallTermination(intent.callID,
                    status: outcome == .ended ? "ended" : "handled_elsewhere", scope: intent.scope)
            },
            onDeferred: { [weak self] error in
                ModemDeckDiagnostics.shared.record(.callkit, "end_pending", error: error)
                self?.finishCallEndBackgroundTask(uuid)
            }
        )
        pendingCallEnds[uuid] = operation
        beginCallEndBackgroundTask(uuid)
        if reconcileFirst { operation.resume() } else { operation.start() }
    }

    private func publishCallTermination(_ callID: String, status: String, scope: String) {
        guard let credential = loadCredential(), credential.callControlScope == scope else { return }
        callStateObserver?.callTerminationDidChange(callID, status: status)
    }

    private func readCallEndState(
        target: CallControlTarget,
        completion: @escaping @MainActor (Result<ModemDeckCallEndOperation.Observation, Error>) -> Void
    ) {
        guard let request = try? authorizedRequest(credential: target.credential,
            path: "/api/v1/calls/active", method: "GET", headers: ["Accept": "application/json"],
            timeout: 8) else {
            completion(.failure(ModemDeckNativeError.invalidResponse))
            return
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration)
        session.diagnosticDataTask(with: request) { data, response, error in
            session.finishTasksAndInvalidate()
            DispatchQueue.main.async {
                if let error { completion(.failure(error)); return }
                guard let status = (response as? HTTPURLResponse)?.statusCode,
                      (200..<300).contains(status), let data,
                      let snapshot = try? JSONDecoder().decode(ModemDeckActiveCallsResponse.self, from: data) else {
                    completion(.failure(ModemDeckNativeError.invalidResponse))
                    return
                }
                guard let call = snapshot.calls.first(where: { $0.id == target.callID }) else {
                    completion(.success(.ended))
                    return
                }
                switch call.controlState {
                case "owned": completion(.success(.owned))
                case "occupied": completion(.success(.occupied))
                case "available" where call.phase == "ringing": completion(.success(.ringing))
                default: completion(.success(.unknown))
                }
            }
        }.resume()
    }

    private func beginCallEndBackgroundTask(_ uuid: UUID) {
        guard callEndBackgroundTasks[uuid] == nil else { return }
        let task = UIApplication.shared.beginBackgroundTask(withName: "ModemDeck end call") { [weak self] in
            self?.pendingCallEnds[uuid]?.pause()
            self?.finishCallEndBackgroundTask(uuid)
        }
        if task != .invalid { callEndBackgroundTasks[uuid] = task }
    }

    private func finishCallEndBackgroundTask(_ uuid: UUID) {
        if let task = callEndBackgroundTasks.removeValue(forKey: uuid) {
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    private func savePendingEndIntents() {
        do {
            let data = try JSONEncoder().encode(Array(pendingEndIntents.values))
            UserDefaults.standard.set(data, forKey: Self.pendingCallEndsKey)
        } catch {
            ModemDeckDiagnostics.shared.record(.storage, "pending_call_ends_unsaved", error: error)
        }
    }

    private func resumePendingCallEnds() {
        guard let credential = loadCredential() else { return }
        let scope = credential.callControlScope
        for (uuid, operation) in Array(pendingCallEnds) where pendingEndIntents[uuid]?.scope != scope {
            operation.cancel()
            finishCallEndBackgroundTask(uuid)
            pendingCallEnds.removeValue(forKey: uuid)
        }
        for intent in Array(pendingEndIntents.values) where intent.scope == scope {
            rememberEndedCall(intent.uuid)
            if let operation = pendingCallEnds[intent.uuid] {
                beginCallEndBackgroundTask(intent.uuid)
                operation.resume()
            } else {
                installPendingCallEnd(intent, credential: credential, reconcileFirst: true)
            }
        }
    }

    private func cancelPendingCallEnds() {
        for (uuid, operation) in pendingCallEnds {
            operation.cancel()
            finishCallEndBackgroundTask(uuid)
        }
        pendingCallEnds.removeAll()
        // Retain scoped intents for recovery only with the same credential.
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        ModemDeckDiagnostics.shared.record(.callkit, "start_requested")
        let uuid = action.callUUID
        guard let pending = pendingOutgoingCalls.removeValue(forKey: uuid) else {
            action.fail()
            return
        }
        guard let credential = loadCredential() else {
            action.fail()
            pending.completion(.failure(ModemDeckNativeError.notConfigured))
            return
        }
        callIDsByUUID[uuid] = pending.callID
        presentedCalls[uuid] = PresentedCall(
            callID: pending.callID,
            lineID: pending.lineID,
            remoteNumber: pending.remoteNumber,
            displayName: pending.displayName,
            direction: "outgoing",
            testCall: false,
            createdAt: Date(),
            activeAt: nil
        )
        outgoingCallUUIDs.insert(uuid)
        answeredCallUUIDs.remove(uuid)
        answerRequestedCallUUIDs.remove(uuid)
        testCallUUIDs.remove(uuid)
        mutedCallUUIDs.remove(uuid)

        let update = Self.callUpdate(
            number: pending.remoteNumber, displayName: pending.displayName, testCall: false
        )
        callProvider.reportCall(with: uuid, updated: update)

        let audioSession = installAudioSession(
            uuid: uuid,
            callID: pending.callID,
            credential: credential
        )
        audioSession.onBecameActive = { [weak self, weak audioSession] in
            guard let self, let audioSession, self.callAudioSessions[uuid] === audioSession else { return }
            self.answeredCallUUIDs.insert(uuid)
            self.callProvider.reportOutgoingCall(with: uuid, connectedAt: Date())
            self.markCallActive(uuid)
        }
        let connected: ModemDeckCallAudioSession.ConnectionCompletion = { [weak self, weak audioSession] result in
            guard let self, let audioSession, self.callAudioSessions[uuid] === audioSession else { return }
            if case .failure(let error) = result {
                ModemDeckDiagnostics.shared.record(.callkit, "outgoing_audio_failed", error: error)
                self.sendEndCallAction(verb: "hangup", callUUID: uuid)
                self.reportCallEnded(with: uuid, endedAt: Date(), reason: .failed)
                self.cleanupCall(uuid, failureMessage: error.localizedDescription)
            }
        }
        preparationCallUUIDs.insert(uuid)
        audioSession.onPreparedCallCommitted = { [weak self, weak audioSession] call in
            guard let self, let audioSession, self.callAudioSessions[uuid] === audioSession else { return }
            self.preparationCallUUIDs.remove(uuid)
            self.callIDsByUUID[uuid] = call.id
            self.presentedCalls[uuid]?.callID = call.id
            self.callProvider.reportOutgoingCall(with: uuid, startedConnectingAt: Date())
            self.startRuntimeCallStream(forceRestart: true)
            self.publishCallState()
        }
        audioSession.connectPreparation(pending.preparation, completion: connected)
        action.fulfill()
        publishCallState()
        pending.completion(.success(uuid))
    }

    func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
        ModemDeckDiagnostics.shared.record(.callkit, "hold_requested")
        action.fail()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        ModemDeckDiagnostics.shared.record(.callkit, "mute_requested")
        trackProviderCallAction(action)
        guard callIDsByUUID[action.callUUID] != nil else {
            finishProviderCallAction(
                action,
                result: .failure(ModemDeckNativeError.noActiveCall)
            )
            return
        }
        if action.isMuted {
            mutedCallUUIDs.insert(action.callUUID)
        } else {
            mutedCallUUIDs.remove(action.callUUID)
        }
        if isLocalTestCall(action.callUUID) {
            testCallTone.setMuted(action.isMuted)
        } else {
            callAudioSessions[action.callUUID]?.setMuted(action.isMuted)
        }
        finishProviderCallAction(action, result: .success(()))
        publishCallState()
    }

    func provider(_ provider: CXProvider, perform action: CXSetGroupCallAction) {
        action.fail()
    }

    func provider(_ provider: CXProvider, perform action: CXPlayDTMFCallAction) {
        ModemDeckDiagnostics.shared.record(.callkit, "dtmf_requested")
        let uuid = action.callUUID
        trackProviderCallAction(action)
        guard answeredCallUUIDs.contains(uuid),
              !testCallUUIDs.contains(uuid) else {
            finishProviderCallAction(
                action,
                result: .failure(ModemDeckNativeError.noActiveCall)
            )
            return
        }
        sendCallAction(
            verb: "dtmf",
            callUUID: uuid,
            digits: action.digits,
            operationID: "ios-callkit-dtmf-\(action.uuid.uuidString.lowercased())"
        ) { [weak self] result in
            guard let self,
                  self.providerCallActions[action.uuid] != nil else { return }
            switch result {
            case .success:
                self.finishProviderCallAction(action, result: .success(()))
            case .failure(let error):
                ModemDeckDiagnostics.shared.record(.callkit, "dtmf_failed", error: error)
                self.finishProviderCallAction(action, result: .failure(error))
            }
        }
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        activeAudioSession = audioSession
        ModemDeckCallAudioSession.didActivate(audioSession)
        if answeredCallUUIDs.contains(where: { isLocalTestCall($0) }) {
            testCallTone.start(audioSession: audioSession)
        }
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        ModemDeckCallAudioSession.didDeactivate(audioSession)
        activeAudioSession = nil
        testCallTone.stop()
    }

    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        ModemDeckDiagnostics.shared.record(.callkit, "action_timed_out")
        guard let callAction = action as? CXCallAction else { return }
        let uuid = callAction.callUUID
        let timeoutError = NSError(
            domain: "ModemDeckCallKit",
            code: NSURLErrorTimedOut,
            userInfo: [NSLocalizedDescriptionKey: ModemDeckErrorLanguage.text("CallKit 操作超时。", "CallKit action timed out.")]
        )
        providerCallActions.removeValue(forKey: action.uuid)
        finishRequestedCallAction(action.uuid, result: .failure(timeoutError))
        if let pending = pendingOutgoingCalls.removeValue(forKey: uuid) {
            pending.completion(.failure(timeoutError))
        }
        // A DTMF or mute timeout does not terminate the call itself.
        let endsCall = action is CXAnswerCallAction || action is CXStartCallAction ||
            action is CXEndCallAction
        if endsCall, callIDsByUUID[uuid] != nil {
            let answering = action is CXAnswerCallAction
            if !isLocalTestCall(uuid) {
                sendEndCallAction(verb: answering ? ModemDeckCallEndOperation.releaseVerb : endCallVerb(uuid),
                                  callUUID: uuid, reconcileFirst: answering)
            }
            reportCallEnded(with: uuid, endedAt: Date(), reason: .failed)
            cleanupCall(uuid, failureMessage: answering ? timeoutError.localizedDescription : nil)
        }
    }

    /// The call the app shows and its stream follows: the earliest one presented. A second
    /// call is declined while one exists, so this only decides a race between the two.
    /// `realOnly` leaves out test calls and a call that is still being prepared, which the
    /// server has no record of.
    private func primaryCallUUID(realOnly: Bool = false) -> UUID? {
        callIDsByUUID.keys.filter {
            !realOnly || !(testCallUUIDs.contains($0) || preparationCallUUIDs.contains($0))
        }.min { lhs, rhs in
            let left = presentedCalls[lhs]?.createdAt ?? .distantFuture
            let right = presentedCalls[rhs]?.createdAt ?? .distantFuture
            return left != right ? left < right : lhs.uuidString < rhs.uuidString
        }
    }

    private func currentCallStatePayload() -> [String: Any] {
        guard let uuid = primaryCallUUID(),
              let call = presentedCalls[uuid] else {
            return ["state": "idle"]
        }
        let state: String
        if answerRequestedCallUUIDs.contains(uuid) {
            state = "connecting"
        } else if answeredCallUUIDs.contains(uuid) {
            state = "active"
        } else if outgoingCallUUIDs.contains(uuid) {
            state = call.outgoingPhase == "ringing-out" ? "ringing-out" : "connecting"
        } else {
            state = "ringing"
        }
        return callStatePayload(uuid: uuid, call: call, state: state)
    }

    private func callStatePayload(
        uuid: UUID,
        call: PresentedCall,
        state: String
    ) -> [String: Any] {
        var payload: [String: Any] = [
            "callID": call.callID,
            "lineID": call.lineID,
            "remoteNumber": call.remoteNumber,
            "displayName": call.displayName,
            "direction": call.direction,
            "state": state,
            "testCall": call.testCall,
            "testAudio": audioTestCallUUIDs.contains(uuid),
            "testPhase": call.testPhase,
            "testRemainingMS": call.testRemainingMS,
            "mediaState": call.mediaState,
            "localCapturedFrames": call.localCapturedFrames,
            "localSentPackets": call.localSentPackets,
            "serverInputDBFS": call.serverInputDBFS,
            "capturedPeakDBFS": call.capturedPeakDBFS,
            "serverReceivedPackets": call.serverReceivedPackets,
            "muted": mutedCallUUIDs.contains(uuid),
            "createdAt": ModemDeckDateText.timestamp(call.createdAt, fractionalSeconds: true)
        ]
        if let activeAt = call.activeAt {
            payload["activeAt"] = ModemDeckDateText.timestamp(activeAt, fractionalSeconds: true)
        }
        if let level = call.microphoneDBFS { payload["microphoneDBFS"] = level }
        return payload
    }

    private func markCallActive(_ uuid: UUID) {
        guard var call = presentedCalls[uuid] else { return }
        if call.activeAt == nil {
            call.activeAt = Date()
            presentedCalls[uuid] = call
        }
        publishCallState()
    }

    private func publishCallState() {
        dispatchPrecondition(condition: .onQueue(.main))
        callStateObserver?.callStateDidChange(currentCallStatePayload())
    }

    private func loadCredential() -> ModemDeckCredential? {
        do {
            guard let credentialStore else { return nil }
            return try credentialStore.load()
        } catch {
            ModemDeckDiagnostics.shared.record(.storage, "credential_load_failed", error: error)
            return nil
        }
    }

    private func requestCallKitAction(
        callID: String,
        completion: @escaping @MainActor (Result<Void, Error>) -> Void,
        action: @escaping (UUID) -> CXAction
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let uuid = self.callIDsByUUID.first(where: {
                      $0.value == callID
                  })?.key else {
                completion(.failure(ModemDeckNativeError.noActiveCall))
                return
            }
            let requestedAction = action(uuid)
            let requestedActionUUID = requestedAction.uuid
            self.requestedCallActions[requestedActionUUID] = RequestedCallAction(
                callUUID: uuid,
                completion: completion
            )
            self.callController.request(
                CXTransaction(action: requestedAction)
            ) { error in
                DispatchQueue.main.async {
                    if let error {
                        self.finishRequestedCallAction(
                            requestedActionUUID,
                            result: .failure(error)
                        )
                    }
                }
            }
        }
    }

    private func finishRequestedCallAction(
        _ actionUUID: UUID,
        result: Result<Void, Error>
    ) {
        requestedCallActions.removeValue(forKey: actionUUID)?.completion(result)
    }

    private func trackProviderCallAction(_ action: CXCallAction) {
        providerCallActions[action.uuid] = action
    }

    @discardableResult
    private func finishProviderCallAction(
        _ action: CXCallAction,
        result: Result<Void, Error>
    ) -> Bool {
        guard providerCallActions.removeValue(forKey: action.uuid) != nil else {
            return false
        }
        let joinedAnswers = action is CXAnswerCallAction
            ? providerCallActions.values.filter {
                $0 is CXAnswerCallAction && $0.callUUID == action.callUUID
            } : []
        // Remove the whole group before invoking completions, which may re-enter.
        for joined in joinedAnswers {
            providerCallActions.removeValue(forKey: joined.uuid)
        }
        configureCallHistory(enabled: !testCallUUIDs.contains(action.callUUID))
        for completed in [action] + joinedAnswers {
            switch result {
            case .success:
                completed.fulfill()
            case .failure:
                completed.fail()
            }
            finishRequestedCallAction(completed.uuid, result: result)
        }
        return true
    }

    private func settleProviderCallActions(for callUUID: UUID) {
        let actions = providerCallActions.values.filter { $0.callUUID == callUUID }
        for action in actions {
            if action is CXEndCallAction {
                finishProviderCallAction(action, result: .success(()))
            } else {
                finishProviderCallAction(
                    action,
                    result: .failure(ModemDeckCallAudioError.callEnded)
                )
            }
        }
    }

    private func failRequestedCallActions(
        _ error: Error,
        for callUUID: UUID? = nil
    ) {
        let actionIDs = requestedCallActions.compactMap { actionID, request in
            callUUID == nil || request.callUUID == callUUID ? actionID : nil
        }
        for actionID in actionIDs {
            requestedCallActions.removeValue(forKey: actionID)?.completion(.failure(error))
        }
    }

    private func installAudioSession(
        uuid: UUID,
        callID: String,
        credential: ModemDeckCredential
    ) -> ModemDeckCallAudioSession {
        if let existing = callAudioSessions[uuid] {
            return existing
        }
        let audioSession = ModemDeckCallAudioSession(
            callID: callID,
            credential: credential,
            testCall: audioTestCallUUIDs.contains(uuid)
        )
        audioSession.onTestPhaseChanged = { [weak self] phase in
            guard let self, self.presentedCalls[uuid] != nil else { return }
            self.presentedCalls[uuid]?.testPhase = phase
            self.publishCallState()
        }
        audioSession.onTestAudioChanged = { [weak self] status in
            guard let self, self.presentedCalls[uuid] != nil else { return }
            self.presentedCalls[uuid]?.testRemainingMS = status.remainingMS
            self.presentedCalls[uuid]?.serverInputDBFS = status.inputDBFS
            self.presentedCalls[uuid]?.capturedPeakDBFS = status.capturedPeakDBFS
            self.presentedCalls[uuid]?.serverReceivedPackets = status.receivedPackets
            self.publishCallState()
        }
        audioSession.onMediaStateChanged = { [weak self] state in
            guard let self, self.presentedCalls[uuid] != nil else { return }
            self.presentedCalls[uuid]?.mediaState = state
            self.publishCallState()
        }
        audioSession.onLocalAudioCountsChanged = { [weak self] captured, sent in
            guard let self, self.presentedCalls[uuid] != nil else { return }
            self.presentedCalls[uuid]?.localCapturedFrames = captured
            self.presentedCalls[uuid]?.localSentPackets = sent
        }
        audioSession.onMicrophoneLevelChanged = { [weak self] level in
            guard let self, self.presentedCalls[uuid] != nil else { return }
            self.presentedCalls[uuid]?.microphoneDBFS = level
            self.publishCallState()
        }
        audioSession.onFailed = { [weak self, weak audioSession] error in
            guard let self,
                  let audioSession,
                  self.callAudioSessions[uuid] === audioSession else {
                return
            }
            self.sendEndCallAction(verb: "hangup", callUUID: uuid)
            self.reportCallEnded(with: uuid, endedAt: Date(), reason: .failed)
            self.cleanupCall(uuid, failureMessage: error.localizedDescription)
        }
        audioSession.onRemoteEnded = { [weak self, weak audioSession] in
            guard let self,
                  let audioSession,
                  self.callAudioSessions[uuid] === audioSession else {
                return
            }
            self.sendEndCallAction(verb: "hangup", callUUID: uuid)
            self.reportCallEnded(
                with: uuid,
                endedAt: Date(),
                reason: .remoteEnded
            )
            self.cleanupCall(uuid)
        }
        callAudioSessions[uuid] = audioSession
        return audioSession
    }

    private func configureCallHistory(enabled: Bool) {
        // CallKit exposes Recents on the provider, so set it before reporting
        // each call and before ending it. Keep one shared provider/audio owner.
        let configuration = callProvider.configuration
        guard configuration.includesCallsInRecents != enabled else { return }
        configuration.includesCallsInRecents = enabled
        callProvider.configuration = configuration
    }

    private func reportCallEnded(with uuid: UUID, endedAt: Date, reason: CXCallEndedReason) {
        configureCallHistory(enabled: !testCallUUIDs.contains(uuid))
        callProvider.reportCall(with: uuid, endedAt: endedAt, reason: reason)
    }

    private func isLocalTestCall(_ uuid: UUID) -> Bool {
        testCallUUIDs.contains(uuid) && !audioTestCallUUIDs.contains(uuid)
    }

    private func scheduleTestCallTimeout(_ uuid: UUID, after delay: TimeInterval = 30) {
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.testCallUUIDs.contains(uuid) else { return }
            let reason: CXCallEndedReason = self.answeredCallUUIDs.contains(uuid)
                ? .remoteEnded
                : .unanswered
            self.sendEndCallAction(verb: "hangup", callUUID: uuid)
            self.reportCallEnded(with: uuid, endedAt: Date(), reason: reason)
            self.cleanupCall(uuid)
        }
        testCallTimeouts[uuid]?.cancel()
        testCallTimeouts[uuid] = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: timeout)
    }

    /// A real incoming call nobody here has started to answer.
    private func isRingingIncomingCall(_ uuid: UUID) -> Bool {
        callIDsByUUID[uuid] != nil && !testCallUUIDs.contains(uuid) &&
            !outgoingCallUUIDs.contains(uuid) && !answeredCallUUIDs.contains(uuid) &&
            !answerRequestedCallUUIDs.contains(uuid) &&
            !providerCallActions.values.contains { $0 is CXAnswerCallAction && $0.callUUID == uuid }
    }

    /// Ends the ringing locally once the bound passes. The server is not told: a reject
    /// would end the call on every other device that still rings for it.
    private func scheduleRingTimeout(_ uuid: UUID) {
        let timeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.ringTimeouts[uuid] = nil
            guard self.isRingingIncomingCall(uuid) else { return }
            ModemDeckDiagnostics.shared.record(.callkit, "ring_timed_out", callID: self.callIDsByUUID[uuid])
            self.reportCallEnded(with: uuid, endedAt: Date(), reason: .unanswered)
            self.cleanupCall(uuid)
        }
        ringTimeouts[uuid]?.cancel()
        ringTimeouts[uuid] = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.incomingRingTimeout, execute: timeout)
    }

    /// A real call's server state is read while it rings and while its stream is down,
    /// so an end the push and the stream both missed still closes CallKit.
    private func needsCallStatePoll(_ uuid: UUID) -> Bool {
        guard let callID = callIDsByUUID[uuid], !testCallUUIDs.contains(uuid),
              !preparationCallUUIDs.contains(uuid) else { return false }
        let ringing = !outgoingCallUUIDs.contains(uuid) && !answeredCallUUIDs.contains(uuid)
        let followed = runtimeCallStream != nil && runtimeCallReported && runtimeCallTargetID == callID
        return ringing || !followed
    }

    private func scheduleCallStatePoll(_ uuid: UUID) {
        guard callStatePolls[uuid] == nil, needsCallStatePoll(uuid) else { return }
        let poll = DispatchWorkItem { [weak self] in self?.pollCallState(uuid) }
        callStatePolls[uuid] = poll
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.callStatePollInterval, execute: poll)
    }

    private func pollCallState(_ uuid: UUID) {
        // The entry stays until the read completes, so no second poll overlaps it.
        guard let poll = callStatePolls[uuid] else { return }
        guard needsCallStatePoll(uuid), let callID = callIDsByUUID[uuid],
              let credential = loadCredential() else {
            callStatePolls[uuid] = nil
            return
        }
        readCallEndState(target: CallControlTarget(callID: callID, credential: credential)) { [weak self] result in
            guard let self, self.callStatePolls[uuid] === poll else { return }
            self.callStatePolls[uuid] = nil
            guard self.callIDsByUUID[uuid] == callID else { return }
            switch result {
            case .success(.ended):
                let reason: CXCallEndedReason = self.isRingingIncomingCall(uuid) ? .unanswered : .remoteEnded
                self.reportCallEnded(with: uuid, endedAt: Date(), reason: reason)
                self.cleanupCall(uuid)
                return
            case .success(.occupied):
                self.reportCallEnded(with: uuid, endedAt: Date(), reason: .answeredElsewhere)
                self.cleanupCall(uuid, terminationState: "handled_elsewhere")
                return
            case .success:
                break
            case .failure(let error):
                ModemDeckDiagnostics.shared.record(.network, "call_state_poll_failed", callID: callID, error: error)
            }
            self.scheduleCallStatePoll(uuid)
        }
    }

    private func rememberEndedCall(_ uuid: UUID) {
        guard endedCallUUIDs.insert(uuid).inserted else { return }
        endedCallOrder.append(uuid)
        while endedCallOrder.count > Self.maximumRememberedEndedCalls {
            let oldest = endedCallOrder.removeFirst()
            endedCallUUIDs.remove(oldest)
        }
    }

    private func cleanupCall(_ uuid: UUID, failureMessage: String? = nil, terminationState: String? = nil) {
        let endedCallID = callIDsByUUID[uuid]
        let wasAudioTest = audioTestCallUUIDs.contains(uuid)
        let testConnected = presentedCalls[uuid]?.activeAt != nil
        settleProviderCallActions(for: uuid)
        failRequestedCallActions(ModemDeckCallAudioError.callEnded, for: uuid)
        rememberEndedCall(uuid)
        preparationCallUUIDs.remove(uuid)
        callAudioSessions.removeValue(forKey: uuid)?.stop()
        testCallTimeouts.removeValue(forKey: uuid)?.cancel()
        ringTimeouts.removeValue(forKey: uuid)?.cancel()
        callStatePolls.removeValue(forKey: uuid)?.cancel()
        callIDsByUUID.removeValue(forKey: uuid)
        presentedCalls.removeValue(forKey: uuid)
        answeredCallUUIDs.remove(uuid)
        answerRequestedCallUUIDs.remove(uuid)
        outgoingCallUUIDs.remove(uuid)
        mutedCallUUIDs.remove(uuid)
        preferredRecordingByUUID.removeValue(forKey: uuid)
        let wasTestCall = testCallUUIDs.remove(uuid) != nil
        audioTestCallUUIDs.remove(uuid)
        if wasTestCall && !answeredCallUUIDs.contains(where: { testCallUUIDs.contains($0) }) {
            testCallTone.stop()
        }
        if !callIDsByUUID.contains(where: { !testCallUUIDs.contains($0.key) }) {
            stopRuntimeCallStream()
        } else if endedCallID != nil, endedCallID == runtimeCallTargetID {
            // The stream followed the ended call; a remaining real call needs its own.
            startRuntimeCallStream()
        }
        if callIDsByUUID.isEmpty {
            var payload = currentCallStatePayload()
            if let endedCallID {
                payload["endedCallID"] = endedCallID
                payload["terminationState"] = terminationState ?? (failureMessage != nil ? "failed" :
                    (pendingEndIntents[uuid] != nil ? "pending" : "ended"))
            }
            if let failureMessage { payload["failureMessage"] = failureMessage }
            if wasAudioTest {
                payload["testResult"] = failureMessage != nil ? "failed" : (testConnected ? "connected" : "cancelled")
            }
            callStateObserver?.callStateDidChange(payload)
        } else {
            publishCallState()
        }
    }

    private func endAllCalls(reason: CXCallEndedReason) {
        failPendingOutgoingCalls(ModemDeckCallAudioError.callEnded)
        for uuid in Array(callIDsByUUID.keys) {
            reportCallEnded(with: uuid, endedAt: Date(), reason: reason)
            cleanupCall(uuid)
        }
    }

    private func failPendingOutgoingCalls(_ error: Error) {
        let pending = Array(pendingOutgoingCalls.values)
        pendingOutgoingCalls.removeAll()
        for call in pending {
            call.completion(.failure(error))
        }
    }

    private func stringValue(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func booleanValue(_ value: Any?) -> Bool {
        if let bool = value as? Bool {
            return bool
        }
        if let number = value as? NSNumber {
            return number.boolValue
        }
        return false
    }
}

private extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

func validatedCredential(serverURL rawServerURL: String, token rawToken: String) throws -> ModemDeckCredential {
    let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
    let prefix = "md_ios_"
    let encoded = String(token.dropFirst(prefix.count))
    let tokenCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
    guard token.hasPrefix(prefix), encoded.count == 43,
          encoded.unicodeScalars.allSatisfy({ tokenCharacters.contains($0) }) else {
        throw ModemDeckNativeError.invalidToken
    }

    let candidate = rawServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard var components = URLComponents(string: candidate),
          components.scheme?.lowercased() == "https",
          components.host?.isEmpty == false,
          components.user == nil,
          components.password == nil,
          components.query == nil,
          components.fragment == nil,
          components.path.isEmpty || components.path == "/" else {
        throw ModemDeckNativeError.invalidServerURL
    }
    components.scheme = "https"
    components.path = ""
    guard let normalizedURL = components.url?.absoluteString else {
        throw ModemDeckNativeError.invalidServerURL
    }
    return ModemDeckCredential(
        serverURL: normalizedURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
        token: token
    )
}

#if DEBUG
func installModemDeckUATCredentialFromEnvironment(in store: ModemDeckCredentialStore) {
    let environment = ProcessInfo.processInfo.environment
    guard environment["MODEMDECK_UAT_MODE"] == "1",
          let serverURL = environment["MODEMDECK_UAT_SERVER_URL"],
          let token = environment["MODEMDECK_UAT_TOKEN"] else {
        return
    }
    do {
        let credential = try validatedCredential(serverURL: serverURL, token: token)
        store.installUATCredential(credential)
    } catch {
        assertionFailure("Unable to install the simulator UAT credential: \(error.localizedDescription)")
    }
}
#endif

private func endpointURL(for path: String, credential: ModemDeckCredential) throws -> URL {
    guard path.hasPrefix("/api/v1/"),
          !path.contains("\\"),
          !path.contains("\u{0000}"),
          let base = URL(string: credential.serverURL),
          let endpoint = URL(string: path, relativeTo: base)?.absoluteURL,
          endpoint.scheme?.lowercased() == "https",
          endpoint.host?.lowercased() == base.host?.lowercased(),
          endpoint.port == base.port,
          endpoint.path.hasPrefix("/api/v1/") else {
        throw ModemDeckNativeError.invalidPath
    }
    return endpoint
}

func authorizedRequest(
    credential: ModemDeckCredential,
    path: String,
    method: String,
    headers: [String: String] = [:],
    body: Data? = nil,
    timeout: TimeInterval = 60
) throws -> URLRequest {
    let normalizedMethod = method.uppercased()
    guard ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"].contains(normalizedMethod) else {
        throw ModemDeckNativeError.invalidMethod
    }
    var request = URLRequest(url: try endpointURL(for: path, credential: credential))
    request.httpMethod = normalizedMethod
    request.timeoutInterval = max(1, min(timeout, 180))
    request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    request.httpBody = body
    for (name, value) in headers {
        let normalizedName = name.lowercased()
        if ["authorization", "cookie", "host", "content-length", "connection"].contains(normalizedName) {
            continue
        }
        request.setValue(value, forHTTPHeaderField: name)
    }
    if ["/api/v1/mobile/session", "/api/v1/mobile/pairing/redeem"].contains(path) {
        for (name, value) in deviceInformationHeaders() {
            request.setValue(value, forHTTPHeaderField: name)
        }
    }
    request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    return request
}

private func deviceInformationHeaders() -> [String: String] {
    let device = UIDevice.current
    let bundle = Bundle.main
    return [
        "X-ModemDeck-Device-Name": encodedDeviceHeader(device.name, maximumCharacters: 128),
        "X-ModemDeck-Device-Model": encodedDeviceHeader(device.model, maximumCharacters: 64),
        "X-ModemDeck-Device-Model-Identifier": encodedDeviceHeader(
            deviceModelIdentifier(),
            maximumCharacters: 64
        ),
        "X-ModemDeck-OS-Name": encodedDeviceHeader(device.systemName, maximumCharacters: 64),
        "X-ModemDeck-OS-Version": encodedDeviceHeader(device.systemVersion, maximumCharacters: 64),
        "X-ModemDeck-App-Version": encodedDeviceHeader(
            bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            maximumCharacters: 64
        ),
        "X-ModemDeck-App-Build": encodedDeviceHeader(
            bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            maximumCharacters: 64
        )
    ].filter { !$0.value.isEmpty }
}

private func encodedDeviceHeader(_ rawValue: String, maximumCharacters: Int) -> String {
    let sanitized = rawValue
        .unicodeScalars
        .filter { !CharacterSet.controlCharacters.contains($0) }
        .prefix(maximumCharacters)
        .map(String.init)
        .joined()
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sanitized.isEmpty, let data = sanitized.data(using: .utf8) else {
        return ""
    }
    return "b64:\(data.base64EncodedString())"
}

private func deviceModelIdentifier() -> String {
    var systemInformation = utsname()
    guard uname(&systemInformation) == 0 else { return "" }
    let capacity = MemoryLayout.size(ofValue: systemInformation.machine)
    return withUnsafePointer(to: &systemInformation.machine) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: capacity) {
            String(cString: $0)
        }
    }
}

private enum ModemDeckQRScannerSetupError: LocalizedError {
    case cameraUnavailable
    case inputUnavailable
    case outputUnavailable

    var errorDescription: String? {
        switch self {
        case .cameraUnavailable:
            return ModemDeckErrorLanguage.text("此设备上没有可用的相机。", "No camera is available on this device.")
        case .inputUnavailable:
            return ModemDeckErrorLanguage.text("无法打开相机。", "The camera could not be opened.")
        case .outputUnavailable:
            return ModemDeckErrorLanguage.text("无法启动二维码扫描。", "The QR code scanner could not be started.")
        }
    }
}

enum ModemDeckQRScanResult {
    case value(String)
    case cancelled
    case failed(Error)
}

/// `@preconcurrency`: the metadata output's delegate queue is `.main` (see `configureAndStartCapture`),
/// so callbacks already run on the main actor; the runtime check traps if that changes.
final class ModemDeckQRScannerViewController: UIViewController,
    @preconcurrency AVCaptureMetadataOutputObjectsDelegate {
    var completion: ((ModemDeckQRScanResult) -> Void)?

    private let captureSession = AVCaptureSession()
    private let captureQueue = DispatchQueue(label: "modemdeck.qr-scanner")
    private lazy var previewLayer = AVCaptureVideoPreviewLayer(session: captureSession)
    private let dimmingLayer = CAShapeLayer()
    private let scanFrameView = UIView()
    private var completed = false

    override var preferredStatusBarStyle: UIStatusBarStyle {
        .lightContent
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        .allButUpsideDown
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        previewLayer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(previewLayer)

        dimmingLayer.fillColor = UIColor.black.withAlphaComponent(0.42).cgColor
        dimmingLayer.fillRule = .evenOdd
        view.layer.addSublayer(dimmingLayer)

        scanFrameView.translatesAutoresizingMaskIntoConstraints = false
        scanFrameView.isUserInteractionEnabled = false
        scanFrameView.layer.borderColor = UIColor.white.cgColor
        scanFrameView.layer.borderWidth = 2.5
        scanFrameView.layer.cornerRadius = 22
        view.addSubview(scanFrameView)

        let closeButton = UIButton(type: .system)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.tintColor = .white
        closeButton.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        closeButton.layer.cornerRadius = 22
        closeButton.setImage(UIImage(systemName: "xmark"), for: .normal)
        closeButton.accessibilityLabel = ModemDeckErrorLanguage.text("关闭扫码", "Close scanner")
        closeButton.addTarget(self, action: #selector(cancelScan), for: .touchUpInside)
        view.addSubview(closeButton)

        let titleLabel = UILabel()
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.text = ModemDeckErrorLanguage.text("扫描配对二维码", "Scan Pairing QR Code")
        titleLabel.textColor = .white
        titleLabel.textAlignment = .center
        titleLabel.font = .systemFont(ofSize: 24, weight: .bold)
        view.addSubview(titleLabel)

        let instructionLabel = UILabel()
        instructionLabel.translatesAutoresizingMaskIntoConstraints = false
        instructionLabel.text = ModemDeckErrorLanguage.text("将 Web 设置中的二维码放入框内", "Place the QR code from Web settings inside the frame")
        instructionLabel.textColor = UIColor.white.withAlphaComponent(0.82)
        instructionLabel.textAlignment = .center
        instructionLabel.font = .systemFont(ofSize: 15, weight: .regular)
        instructionLabel.numberOfLines = 0
        view.addSubview(instructionLabel)

        let privacyLabel = UILabel()
        privacyLabel.translatesAutoresizingMaskIntoConstraints = false
        privacyLabel.text = ModemDeckErrorLanguage.text("二维码仅在此设备上读取", "The QR code is read only on this device")
        privacyLabel.textColor = UIColor.white.withAlphaComponent(0.72)
        privacyLabel.textAlignment = .center
        privacyLabel.font = .systemFont(ofSize: 13, weight: .medium)
        privacyLabel.numberOfLines = 0
        view.addSubview(privacyLabel)

        let proportionalWidth = scanFrameView.widthAnchor.constraint(
            equalTo: view.widthAnchor,
            multiplier: 0.72
        )
        proportionalWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            closeButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            closeButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -18),
            closeButton.widthAnchor.constraint(equalToConstant: 44),
            closeButton.heightAnchor.constraint(equalToConstant: 44),

            titleLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 70),
            titleLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            titleLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
            instructionLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),
            instructionLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 32),
            instructionLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -32),

            scanFrameView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            scanFrameView.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -12),
            proportionalWidth,
            scanFrameView.widthAnchor.constraint(lessThanOrEqualToConstant: 300),
            scanFrameView.heightAnchor.constraint(equalTo: scanFrameView.widthAnchor),

            privacyLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            privacyLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
            privacyLabel.bottomAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.bottomAnchor,
                constant: -28
            )
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        captureQueue.async { [weak self] in
            self?.configureAndStartCapture()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopCapture()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer.frame = view.bounds
        if let connection = previewLayer.connection {
            let orientation = view.window?.windowScene?.interfaceOrientation ?? .portrait
            if #available(iOS 17.0, *) {
                let angle: CGFloat
                switch orientation {
                case .landscapeLeft:
                    angle = 0
                case .landscapeRight:
                    angle = 180
                case .portraitUpsideDown:
                    angle = 270
                default:
                    angle = 90
                }
                if connection.isVideoRotationAngleSupported(angle) {
                    connection.videoRotationAngle = angle
                }
            } else if connection.isVideoOrientationSupported {
                switch orientation {
                case .landscapeLeft:
                    connection.videoOrientation = .landscapeRight
                case .landscapeRight:
                    connection.videoOrientation = .landscapeLeft
                case .portraitUpsideDown:
                    connection.videoOrientation = .portraitUpsideDown
                default:
                    connection.videoOrientation = .portrait
                }
            }
        }
        let path = UIBezierPath(rect: view.bounds)
        path.append(
            UIBezierPath(
                roundedRect: scanFrameView.frame,
                cornerRadius: scanFrameView.layer.cornerRadius
            )
        )
        dimmingLayer.frame = view.bounds
        dimmingLayer.path = path.cgPath
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard let code = metadataObjects
            .compactMap({ $0 as? AVMetadataMachineReadableCodeObject })
            .first(where: { $0.type == .qr })?
            .stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !code.isEmpty else {
            return
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        finish(with: .value(code))
    }

    @objc private func cancelScan() {
        finish(with: .cancelled)
    }

    private func configureAndStartCapture() {
        do {
            guard let device = AVCaptureDevice.default(for: .video) else {
                throw ModemDeckQRScannerSetupError.cameraUnavailable
            }
            let input = try AVCaptureDeviceInput(device: device)
            let output = AVCaptureMetadataOutput()

            captureSession.beginConfiguration()
            captureSession.sessionPreset = .high
            guard captureSession.canAddInput(input) else {
                captureSession.commitConfiguration()
                throw ModemDeckQRScannerSetupError.inputUnavailable
            }
            captureSession.addInput(input)
            guard captureSession.canAddOutput(output) else {
                captureSession.removeInput(input)
                captureSession.commitConfiguration()
                throw ModemDeckQRScannerSetupError.outputUnavailable
            }
            captureSession.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            captureSession.commitConfiguration()
            captureSession.startRunning()
        } catch {
            DispatchQueue.main.async { [weak self] in
                self?.finish(with: .failed(error))
            }
        }
    }

    private func stopCapture() {
        captureQueue.async { [weak self] in
            guard let self, self.captureSession.isRunning else {
                return
            }
            self.captureSession.stopRunning()
        }
    }

    private func finish(with result: ModemDeckQRScanResult) {
        guard !completed else {
            return
        }
        completed = true
        stopCapture()
        let completion = completion
        dismiss(animated: true) {
            completion?(result)
        }
    }
}

/// The contacts of a system call request, from either call intent. Phone Recents
/// still sends the deprecated audio-call intent; its conformance lives in a
/// deprecated extension so reading it is not a deprecation warning.
private protocol CallIntentContacts {
    var contacts: [INPerson]? { get }
}

extension INStartCallIntent: CallIntentContacts {}

@available(iOS, deprecated: 13.0, message: "Phone Recents still sends this intent.")
extension INStartAudioCallIntent: CallIntentContacts {}
