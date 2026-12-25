import AVFoundation
import Combine
@preconcurrency import Contacts
import Foundation
import Network
import UIKit
import UserNotifications

extension Notification.Name {
    static let modemDeckRemoteNotification = Notification.Name("ModemDeckRemoteNotification")
    static let modemDeckNotificationResponse = Notification.Name("ModemDeckNotificationResponse")
    static let modemDeckAuthenticationFailed = Notification.Name("ModemDeckAuthenticationFailed")
    static let modemDeckRequestConnectivity = Notification.Name("ModemDeckRequestConnectivity")
}

enum ModemDeckSessionPhase: Equatable {
    case launching
    case unpaired
    case loading
    case paired
    case unavailable
}

enum ModemDeckConnectionState: Equatable {
    case checking
    case online
    case offline
}

// Durable revisions invalidate REST collections; active-call snapshots are not history.
struct ModemDeckRuntimeDataWatermark {
    struct Event: Decodable {
        /// The lines and what they can do now, present when either has changed.
        struct Communication: Decodable {
            let capabilities: ModemDeckCapabilities
            let lines: [ModemDeckLine]
            let lineCatalog: [ModemDeckLine]
        }
        let epoch: String
        let revision: UInt64
        let dataRevision: UInt64
        let communication: Communication?
    }
    private var current: Event?

    /// The event and whether it changes durable data; nil for one that is out of date.
    mutating func accept(_ data: Data) throws -> (event: Event, dataChanged: Bool)? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let next = try decoder.decode(Event.self, from: data)
        guard !next.epoch.isEmpty else { return nil }
        if let current, current.epoch == next.epoch {
            guard next.revision > current.revision,
                  next.dataRevision >= current.dataRevision else { return nil }
        }
        let changed = current?.epoch != next.epoch || current?.dataRevision != next.dataRevision
        current = next
        return (next, changed)
    }
}

@MainActor
final class ModemDeckSessionController: ObservableObject {
    @Published private(set) var phase: ModemDeckSessionPhase = .launching {
        didSet { if phase != oldValue { ModemDeckDiagnostics.shared.record(.app, "session_phase_changed", fields: ["status": String(describing: phase)]) } }
    }
    @Published private(set) var session: ModemDeckMobileSession? {
        // Errors are described outside view code; keep their language in step with the UI.
        didSet { ModemDeckErrorLanguage.setChinese(usesChinese) }
    }
    @Published private(set) var bootstrap: ModemDeckBootstrap?
    @Published private(set) var notificationStatus = "unknown" {
        didSet { if notificationStatus != oldValue { ModemDeckDiagnostics.shared.record(.permissions, "notification_permission", fields: ["status": notificationStatus]) } }
    }
    @Published private(set) var microphoneStatus = "unknown" {
        didSet { if microphoneStatus != oldValue { ModemDeckDiagnostics.shared.record(.permissions, "microphone_permission", fields: ["status": microphoneStatus]) } }
    }
    @Published var errorMessage = ""
    @Published var pairingInProgress = false
    @Published var selectedSection: ModemDeckSection
    /// The kind of calls that a card on Home asked for; Calls shows its list once for it.
    @Published private(set) var requestedCallsKind: String?
    @Published private(set) var requestedMessageThreadKey: String?
    /// A number the system asked this app to write to; Messages opens New Message once for it.
    @Published private(set) var requestedComposeRecipient: String?
    /// Changes each time the system asks for the dialer; the shell opens it once per change.
    @Published private(set) var dialRequestRevision = 0
    @Published private(set) var connectionState: ModemDeckConnectionState = .checking {
        didSet { if connectionState != oldValue { ModemDeckDiagnostics.shared.record(.network, "connection_state_changed", fields: ["status": String(describing: connectionState)]) } }
    }
    @Published private(set) var reconnecting = false

    let credentialStore: ModemDeckCredentialStore
    let api: ModemDeckAPIClient
    let callController: ModemDeckCallController
    let dialDraft = ModemDeckDialDraft()
    let contactsStore: ModemDeckContactsStore
    let messagesStore: ModemDeckMessagesStore
    let callsStore: ModemDeckCallsStore
    let incomingCallMode: ModemDeckIncomingCallModeStore
    private var refreshGeneration = 0
    private var transportFailureRevision = 0
    private let networkMonitor = NWPathMonitor()
    private var networkAvailable: Bool?
    private var connectivityObserver: AnyCancellable?
    private var protectedDataObserver: AnyCancellable?
    /// The Keychain could not be read, which happens before the first unlock after a
    /// restart. The pairing is kept and `start()` runs again once it can be read.
    private var credentialUnreadable = false
    /// A sign-out could not delete the Keychain item. Until it is deleted the app must
    /// not return to that account, so the next `start()` finishes the deletion first.
    private var credentialRemovalPending: Bool {
        get { UserDefaults.standard.bool(forKey: Self.credentialRemovalPendingKey) }
        set {
            if newValue {
                UserDefaults.standard.set(true, forKey: Self.credentialRemovalPendingKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.credentialRemovalPendingKey)
            }
        }
    }
    private static let credentialRemovalPendingKey = "modemdeck.credential-removal-pending"
    private var runtimeForeground = true
    private var runtimeEventStream: ModemDeckRuntimeCallStream?
    /// Incoming-SMS stream; keeps the message list live without relying on push delivery.
    private var messageEventStream: ModemDeckRuntimeCallStream?
    private var messageEventGeneration = 0
    private var messageReconnectAttempts = 0
    private var messageReconnectWorkItem: DispatchWorkItem?
    private var messageRefreshTask: Task<Void, Never>?
    private var messageStreamResync = ModemDeckMessageStreamResync()
    private var runtimeEventGeneration = 0
    // Main-actor state; `nonisolated(unsafe)` only so the nonisolated `deinit` can cancel it,
    // which runs after the last reference is gone and so cannot race another access.
    nonisolated(unsafe) private var runtimeReconnectWorkItem: DispatchWorkItem?
    private var runtimeReconnectAttempts = 0
    private var runtimeWatermark = ModemDeckRuntimeDataWatermark()
    private var runtimeCollectionsTask: Task<Void, Never>?
    private var runtimeCollectionsGeneration = 0
    private var runtimeReloadRequested = false
    private lazy var recovery = ModemDeckConnectionRecovery { [weak self] in
        guard let self else { return .stop }
        return await self.checkConnection()
    }

    init(credentialStore: ModemDeckCredentialStore) {
        self.credentialStore = credentialStore
        let initialSection = ModemDeckSection.initialSection
        selectedSection = initialSection == .dial ? .home : (initialSection == .recordings ? .calls : initialSection)
        requestedCallsKind = initialSection == .recordings ? "recorded" : nil
        let api = ModemDeckAPIClient(credentialStore: credentialStore)
        self.api = api
        callController = ModemDeckCallController(api: api)
        let contactsStore = ModemDeckContactsStore(api: api)
        self.contactsStore = contactsStore
        messagesStore = ModemDeckMessagesStore(
            api: api,
            contactsStore: contactsStore,
            onDelivered: ModemDeckPushCoordinator.donateSentMessage(to:)
        )
        callsStore = ModemDeckCallsStore(api: api, contactsStore: contactsStore)
        incomingCallMode = ModemDeckIncomingCallModeStore(api: api)
        protectedDataObserver = NotificationCenter.default
            .publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in await self?.retryUnreadableCredential() }
            }
        connectivityObserver = NotificationCenter.default.publisher(for: .modemDeckRequestConnectivity)
            .sink { [weak self] notification in
                guard let self, notification.object as? ModemDeckAPIClient === self.api,
                      self.phase == .paired,
                      let reachable = notification.userInfo?["reachable"] as? Bool else { return }
                if reachable {
                    if self.connectionState == .offline {
                        self.recovery.connectionMayBeAvailable()
                        ModemDeckPushCoordinator.shared.connectionMayBeAvailable()
                    }
                } else {
                    self.transportFailureRevision += 1
                    self.connectionState = .offline
                    self.recovery.requestFailed()
                }
            }
        networkMonitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self, self.networkAvailable != available else { return }
                self.networkAvailable = available
                guard self.phase == .paired else { return }
                if available {
                    self.recovery.connectionMayBeAvailable()
                    ModemDeckPushCoordinator.shared.connectionMayBeAvailable()
                } else {
                    self.transportFailureRevision += 1
                    self.connectionState = .offline
                    self.recovery.requestFailed()
                }
            }
        }
        networkMonitor.start(queue: DispatchQueue(label: "modemdeck.connectivity"))
    }

    deinit {
        networkMonitor.cancel()
        runtimeReconnectWorkItem?.cancel()
        runtimeCollectionsTask?.cancel()
        let stream = runtimeEventStream
        DispatchQueue.main.async { stream?.cancel() }
    }

    var serverDisplayName: String {
        guard let credential = try? credentialStore.load(),
              let url = URL(string: credential.serverURL) else {
            return ""
        }
        return url.host ?? credential.serverURL
    }

    var isOnline: Bool {
        connectionState == .online
    }

    var voiceDialLines: [ModemDeckLine] {
        guard let bootstrap,
              bootstrap.capabilities.dial,
              bootstrap.capabilities.wssAudio else {
            return []
        }
        return bootstrap.lines.filter {
            $0.capabilities?.dial == true && $0.capabilities?.media == true
        }
    }

    /// The line to propose for a call: the preferred one, the default one, or any that can call now.
    func voiceDialLine(preferredID: String?) -> ModemDeckLine? {
        voiceDialLines.preferring(preferredID, bootstrap?.lineSettings.defaultLineId)
    }

    /// Calls from the line that a call, a conversation or a contact belongs to, or from the default line.
    /// If that line cannot call now, the dialer opens instead: the call would go out from another SIM.
    func startCall(lineID: String?, number: String, displayName: String) async {
        guard isOnline else { return }
        let own = lineID ?? ""
        let wanted = own.isEmpty ? bootstrap?.lineSettings.defaultLineId ?? "" : own
        guard let line = voiceDialLines.first(where: { wanted.isEmpty || $0.id == wanted }) else {
            requestDial(number: number, lineID: own)
            return
        }
        await callController.start(lineID: line.id, number: number, displayName: displayName, recording: nil)
    }

    func start() async {
        if credentialRemovalPending {
            // An earlier sign-out left the Keychain item behind. Finish removing it
            // before anything reads it, so the app never returns to that account.
            do {
                try credentialStore.clear()
                credentialRemovalPending = false
            } catch {
                ModemDeckDiagnostics.shared.record(.app, "credential_removal_failed", error: error)
                phase = .unpaired
                connectionState = .offline
                return
            }
        }
        do {
            guard let credential = try credentialStore.load() else {
                phase = .unpaired
                connectionState = .offline
                return
            }
            ModemDeckPushCoordinator.shared.configure(store: credentialStore)
            phase = .paired
            connectionState = .checking
            let cached = await api.cachedStartupData()
            guard phase == .paired, let current = try credentialStore.load(),
                  current.serverURL == credential.serverURL, current.token == credential.token else { return }
            session = cached.session
            bootstrap = cached.bootstrap
            contactsStore.restore(cached.contacts)
            messagesStore.restore(threads: cached.threads, unread: cached.unread)
            callsStore.restore(calls: cached.calls, recordings: cached.recordings)
            recovery.enable()
            await refresh()
        } catch {
            if let status = ModemDeckCredentialStore.keychainFailureStatus(error) {
                // The Keychain is unreadable right now, for example when a call push
                // wakes the app before the first unlock. That says nothing about the
                // pairing: keep it and try again when protected data is available or
                // the app returns to the foreground. Deleting it would unpair the device.
                credentialUnreadable = true
                connectionState = .offline
                ModemDeckDiagnostics.shared.record(
                    .app,
                    "credential_unreadable",
                    fields: ["error_code": String(status)]
                )
            } else {
                // A stored pairing that cannot be decoded was already removed by the store.
                phase = .unpaired
                connectionState = .offline
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
                errorMessage = error.localizedDescription
            }
        }
    }

    private func retryUnreadableCredential() async {
        guard credentialUnreadable else { return }
        credentialUnreadable = false
        await start()
    }

    func refresh() async {
        await recovery.refresh()
    }

    func resume() async {
        runtimeForeground = true
        ModemDeckDiagnostics.shared.record(.app, "foreground")
        ModemDeckDiagnostics.shared.flush()
        recovery.setForeground(true)
        guard phase == .paired else {
            await retryUnreadableCredential()
            return
        }
        startRuntimeEvents()
        startMessageEvents()
        if runtimeReloadRequested { requestRuntimeCollectionsRefresh() }
        await refresh()
    }

    func suspend() {
        runtimeForeground = false
        stopRuntimeEvents()
        stopMessageEvents()
        ModemDeckDiagnostics.shared.record(.app, "background")
        ModemDeckDiagnostics.shared.flush()
        refreshGeneration &+= 1
        reconnecting = false
        recovery.setForeground(false)
    }

    func refreshCollections() async {
        async let contacts: () = contactsStore.load()
        async let messages: () = messagesStore.load()
        async let calls: () = callsStore.load()
        async let callMode: () = loadIncomingCallMode()
        _ = await (contacts, messages, calls, callMode)
    }

    func loadIncomingCallMode() async {
        await incomingCallMode.refresh(
            account: session?.role == "admin", lineIDs: bootstrap?.lines.map(\.id) ?? []
        )
    }

    private func startRuntimeEvents() {
        guard runtimeForeground, phase == .paired,
              runtimeEventStream == nil, runtimeReconnectWorkItem == nil,
              let credential = try? credentialStore.load(),
              let request = try? authorizedRequest(
                  credential: credential, path: "/api/v1/runtime/events", method: "GET",
                  headers: ["Accept": "text/event-stream"], timeout: 90
              ) else { return }
        runtimeEventGeneration &+= 1
        let generation = runtimeEventGeneration
        let stream = ModemDeckRuntimeCallStream(
            request: request,
            onEvent: { [weak self] event, data in
                if event == "state" {
                    self?.acceptRuntimeEvent(data, generation: generation)
                } else if event == "heartbeat" {
                    self?.acceptRuntimeHeartbeat(generation: generation)
                }
            },
            onCompletion: { [weak self] status, _ in
                guard let self, generation == self.runtimeEventGeneration else { return }
                self.runtimeEventStream = nil
                if status == 401 {
                    self.stopRuntimeEvents(resetWatermark: true)
                    let endedGeneration = self.runtimeEventGeneration
                    Task { @MainActor [weak self] in
                        guard let self, endedGeneration == self.runtimeEventGeneration else { return }
                        await self.handleAuthenticationFailure()
                    }
                    return
                }
                // A forbidden stream does not authorize a different data source.
                guard status != 403 else { return }
                self.scheduleRuntimeEventsReconnect()
            }
        )
        runtimeEventStream = stream
        stream.start()
    }

    private func startMessageEvents() {
        guard runtimeForeground, phase == .paired,
              messageEventStream == nil, messageReconnectWorkItem == nil,
              let credential = try? credentialStore.load(),
              let request = try? authorizedRequest(
                  credential: credential, path: "/api/v1/messages/events", method: "GET",
                  headers: ["Accept": "text/event-stream"], timeout: 90
              ) else { return }
        messageEventGeneration &+= 1
        let generation = messageEventGeneration
        let stream = ModemDeckRuntimeCallStream(
            request: request,
            onEvent: { [weak self] event, _ in
                guard let self, generation == self.messageEventGeneration else { return }
                self.messageReconnectAttempts = 0
                if event == "sms" { self.requestLiveMessageRefresh() }
            },
            onOpen: { [weak self] in
                guard let self, generation == self.messageEventGeneration else { return }
                // The server does not replay SMS that arrived while the stream was down.
                if self.messageStreamResync.streamEstablished() { self.requestLiveMessageRefresh() }
            },
            onCompletion: { [weak self] status, _ in
                guard let self, generation == self.messageEventGeneration else { return }
                self.messageEventStream = nil
                // Authentication failures are handled by the runtime stream; a forbidden
                // stream does not authorize polling instead.
                guard status != 401, status != 403 else { return }
                self.messageStreamResync.streamDropped()
                self.scheduleMessageEventsReconnect()
            }
        )
        messageEventStream = stream
        stream.start()
    }

    private func scheduleMessageEventsReconnect() {
        guard runtimeForeground, phase == .paired, messageReconnectWorkItem == nil else { return }
        let generation = messageEventGeneration
        let delay = ModemDeckBackoff.eventStreamDelay(attempt: messageReconnectAttempts)
        messageReconnectAttempts = min(messageReconnectAttempts + 1, 5)
        let item = DispatchWorkItem { [weak self] in
            guard let self, generation == self.messageEventGeneration else { return }
            self.messageReconnectWorkItem = nil
            self.startMessageEvents()
        }
        messageReconnectWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func stopMessageEvents() {
        messageEventGeneration &+= 1
        messageReconnectWorkItem?.cancel()
        messageReconnectWorkItem = nil
        messageEventStream?.cancel()
        messageEventStream = nil
        messageReconnectAttempts = 0
        messageRefreshTask?.cancel()
        messageRefreshTask = nil
        // Stopping is deliberate (background, sign-out); resume runs a full refresh.
        messageStreamResync.reset()
    }

    /// Coalesces bursts of incoming SMS into one list reload; an open conversation reloads
    /// through the same notification push delivery uses.
    private func requestLiveMessageRefresh() {
        guard messageRefreshTask == nil else { return }
        messageRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, !Task.isCancelled else { return }
            self.messageRefreshTask = nil
            await self.messagesStore.load()
            NotificationCenter.default.post(name: .modemDeckRemoteNotification, object: self)
        }
    }

    private func scheduleRuntimeEventsReconnect() {
        guard runtimeForeground, phase == .paired, runtimeReconnectWorkItem == nil else { return }
        let generation = runtimeEventGeneration
        let delay = ModemDeckBackoff.eventStreamDelay(attempt: runtimeReconnectAttempts)
        runtimeReconnectAttempts = min(runtimeReconnectAttempts + 1, 5)
        let item = DispatchWorkItem { [weak self] in
            guard let self, generation == self.runtimeEventGeneration else { return }
            self.runtimeReconnectWorkItem = nil
            self.startRuntimeEvents()
        }
        runtimeReconnectWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func stopRuntimeEvents(resetWatermark: Bool = false) {
        runtimeEventGeneration &+= 1
        runtimeReconnectWorkItem?.cancel()
        runtimeReconnectWorkItem = nil
        runtimeEventStream?.cancel()
        runtimeEventStream = nil
        runtimeReconnectAttempts = 0
        runtimeCollectionsGeneration &+= 1
        if runtimeCollectionsTask != nil { runtimeReloadRequested = true }
        runtimeCollectionsTask?.cancel()
        runtimeCollectionsTask = nil
        if resetWatermark {
            runtimeReloadRequested = false
            runtimeWatermark = ModemDeckRuntimeDataWatermark()
        }
    }

    private func acceptRuntimeHeartbeat(generation: Int) {
        guard generation == runtimeEventGeneration, runtimeForeground, phase == .paired,
              runtimeReloadRequested, runtimeCollectionsTask == nil else { return }
        // The existing server heartbeat retries only an unresolved durable read.
        // A healthy stream never causes history polling.
        requestRuntimeCollectionsRefresh()
    }

    private func acceptRuntimeEvent(_ data: Data, generation: Int) {
        guard generation == runtimeEventGeneration, runtimeForeground, phase == .paired else { return }
        do {
            let news = try runtimeWatermark.accept(data)
            var linesChanged = false
            runtimeReconnectAttempts = 0
            // While the server cannot read the modems it reports every line as unable to do anything.
            // What was known before is the better answer, above all during a call.
            if let communication = news?.event.communication, communication.capabilities.agentConnected,
               let current = bootstrap {
                let next = ModemDeckBootstrap(
                    capabilities: communication.capabilities, lines: communication.lines,
                    lineCatalog: communication.lineCatalog,
                    lineSettings: current.lineSettings, systemSettings: current.systemSettings
                )
                linesChanged = next.lines.map(\.id) != current.lines.map(\.id)
                if next != current { bootstrap = next }
            }
            if news?.dataChanged == true || linesChanged || runtimeReloadRequested { requestRuntimeCollectionsRefresh() }
        } catch {
            // Reconnect to obtain an authoritative snapshot after malformed framing/data.
            runtimeEventGeneration &+= 1
            runtimeEventStream?.cancel()
            runtimeEventStream = nil
            scheduleRuntimeEventsReconnect()
        }
    }

    private func requestRuntimeCollectionsRefresh() {
        runtimeReloadRequested = true
        guard runtimeCollectionsTask == nil else { return }
        let generation = runtimeCollectionsGeneration
        runtimeCollectionsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while generation == self.runtimeCollectionsGeneration,
                  self.runtimeForeground, self.phase == .paired,
                  self.runtimeReloadRequested, !Task.isCancelled {
                self.runtimeReloadRequested = false
                await self.callsStore.load()
                guard generation == self.runtimeCollectionsGeneration, !Task.isCancelled else { return }
                guard self.callsStore.lastLoadSucceeded else {
                    // Keep the invalidation for the next heartbeat/snapshot/foreground recovery;
                    // failure must neither acknowledge it nor start a collection polling loop.
                    self.runtimeReloadRequested = true
                    break
                }
                await self.loadIncomingCallMode()
            }
            if generation == self.runtimeCollectionsGeneration { self.runtimeCollectionsTask = nil }
        }
    }

    private func checkConnection() async -> ModemDeckConnectionRecovery.Result {
        guard phase == .paired else { return .stop }
        refreshGeneration &+= 1
        let generation = refreshGeneration
        let failuresBeforeCheck = transportFailureRevision
        reconnecting = true
        defer {
            if generation == refreshGeneration { reconnecting = false }
        }
        do {
            async let nextSession = api.mobileSession()
            async let nextBootstrap = api.bootstrap()
            let values = try await (nextSession, nextBootstrap)
            guard generation == refreshGeneration, !Task.isCancelled else { return .stop }
            guard values.0.authenticated else {
                await resetAfterRevocation()
                return .stop
            }
            session = values.0
            bootstrap = values.1
            errorMessage = ""
            phase = .paired
            startRuntimeEvents()
            startMessageEvents()
            // Session and capabilities authorize controls. History pagination is
            // background work, not a prerequisite for interacting with the app.
            if transportFailureRevision == failuresBeforeCheck { connectionState = .online }
            await refreshCollections()
            guard generation == refreshGeneration, !Task.isCancelled else { return .stop }
            if transportFailureRevision == failuresBeforeCheck { connectionState = .online }
            NotificationCenter.default.post(name: .modemDeckRemoteNotification, object: self)
            return connectionState == .online ? .online : .retry
        } catch let error as ModemDeckAPIError where error.isAuthenticationFailure {
            guard generation == refreshGeneration, !Task.isCancelled else { return .stop }
            await resetAfterRevocation()
            return .stop
        } catch {
            guard generation == refreshGeneration, !Task.isCancelled else { return .stop }
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
            connectionState = .offline
            phase = .paired
            return .retry
        }
    }

    func pair(using payloadText: String) async {
        ModemDeckDiagnostics.shared.record(.pairing, "pairing_started")
        guard !pairingInProgress else { return }
        pairingInProgress = true
        errorMessage = ""
        defer { pairingInProgress = false }
        do {
            let payloadData = Data(payloadText.utf8)
            let decoder = JSONDecoder()
            let payload = try decoder.decode(ModemDeckPairingPayload.self, from: payloadData)
            guard payload.version == 1, payload.type == "modemdeck.ios.pairing" else {
                throw ModemDeckAPIError.server(status: 400, code: "invalid_pairing")
            }
            let code = try validatedCredential(
                serverURL: payload.serverURL,
                token: payload.token
            )
            let pairing = try await api.pair(with: code)
            guard pairing.session.authenticated else {
                throw ModemDeckAPIError.server(status: 401, code: "pairing_rejected")
            }
            stopRuntimeEvents(resetWatermark: true)
            stopMessageEvents()
            callsStore.clear()
            incomingCallMode.clear()
            api.clearCachedData()
            try credentialStore.save(pairing.credential)
            ModemDeckPushCoordinator.shared.configure(store: credentialStore)
            ModemDeckDiagnostics.shared.record(.pairing, "pairing_completed")
            session = pairing.session
            phase = .paired
            recovery.enable()
            await refresh()
        } catch {
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
            connectionState = .offline
            phase = .unpaired
        }
    }

    func openCalls(filter: String = "all") {
        requestedCallsKind = ["all", "missed", "recorded"].contains(filter) ? filter : "all"
        selectedSection = .calls
    }

    func acceptRequestedCalls() {
        requestedCallsKind = nil
    }

    func disconnect() async {
        do {
            try await api.revokePairing()
            await resetAfterRevocation()
        } catch {
            errorMessage = text(
                "服务器尚未确认撤销配对，请联网后重试。",
                "The server has not confirmed the disconnect. Reconnect and try again."
            )
            connectionState = .offline
            phase = .paired
            recovery.requestFailed()
        }
    }

    /// Clears this device's credential without server confirmation, for a server that can no
    /// longer be reached (moved, reinstalled, certificate changed). The server-side credential
    /// stays valid until it is revoked from Web settings, which the confirmation says.
    func removeLocalPairing() async {
        ModemDeckDiagnostics.shared.record(.pairing, "pairing_removed_locally")
        await resetAfterRevocation()
    }

    /// Puts a number into the dialer and asks the shell to show it: for a call that the system asked
    /// this app to make, which names no line, or one whose own line cannot call now. The user still
    /// picks the line and starts the call. Ignored while a call is in progress.
    func requestDial(number: String, lineID: String = "") {
        let number = String(number.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        guard !number.isEmpty, callController.call == nil else { return }
        dialDraft.number = number
        dialDraft.lineSelectionOverridden = !lineID.isEmpty
        if !lineID.isEmpty { dialDraft.selectedLineID = lineID }
        dialRequestRevision &+= 1
    }

    func openMessage(threadKey: String) {
        let normalized = threadKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        requestedMessageThreadKey = normalized
        selectedSection = .messages
    }

    func acceptRequestedMessage(threadKey: String) {
        guard requestedMessageThreadKey == threadKey else { return }
        requestedMessageThreadKey = nil
    }

    /// Opens New Message for a number the system asked this app to write to. The
    /// user still picks the line and sends, because the system request names no line.
    func requestMessage(number: String) {
        let number = String(number.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        guard !number.isEmpty else { return }
        requestedComposeRecipient = number
        selectedSection = .messages
    }

    func acceptRequestedCompose() {
        requestedComposeRecipient = nil
    }

    /// The server ends every pairing of the account when its password changes, this one included.
    func passwordChanged() async {
        await resetAfterRevocation()
    }

    func handleAuthenticationFailure() async {
        await resetAfterRevocation()
    }

    func requestNotificationPermission() async {
        do {
            _ = try await UNUserNotificationCenter.current().requestAuthorization(
                options: [.alert, .badge, .sound]
            )
            UIApplication.shared.registerForRemoteNotifications()
        } catch {
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
        }
        await refreshNotificationStatus()
    }

    func refreshNotificationStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized:
            notificationStatus = "authorized"
        case .provisional:
            notificationStatus = "provisional"
        case .ephemeral:
            notificationStatus = "ephemeral"
        case .denied:
            notificationStatus = "denied"
        case .notDetermined:
            notificationStatus = "not_determined"
        @unknown default:
            notificationStatus = "unknown"
        }
    }

    func openNotificationSettings() {
        guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    func scheduleLocalTestNotification() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            break
        case .denied, .notDetermined:
            errorMessage = text(
                "请先在系统设置中允许 ModemDeck 通知。",
                "Allow ModemDeck notifications in System Settings first."
            )
            return false
        @unknown default:
            errorMessage = text("无法确认通知权限。", "Notification permission is unavailable.")
            return false
        }
        let content = UNMutableNotificationContent()
        content.title = "ModemDeck"
        content.body = text("这是一条本机测试通知。", "This is a local test notification.")
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "modemdeck-local-test-\(UUID().uuidString)",
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        )
        do {
            try await UNUserNotificationCenter.current().add(request)
            errorMessage = ""
            return true
        } catch {
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
            return false
        }
    }

    func refreshMicrophoneStatus() {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: microphoneStatus = "authorized"
        case .denied: microphoneStatus = "denied"
        case .undetermined: microphoneStatus = "not_determined"
        @unknown default: microphoneStatus = "unknown"
        }
    }

    func requestMicrophonePermission() async {
        _ = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            ModemDeckPushCoordinator.shared.requestMicrophoneAccess { granted in
                continuation.resume(returning: granted)
            }
        }
        refreshMicrophoneStatus()
    }

    private func resetAfterRevocation() async {
        stopRuntimeEvents(resetWatermark: true)
        stopMessageEvents()
        refreshGeneration &+= 1
        dialDraft.clear()
        requestedCallsKind = nil
        recovery.stop()
        reconnecting = false
        contactsStore.clear()
        messagesStore.clear()
        callsStore.clear()
        incomingCallMode.clear()
        ModemDeckPushCoordinator.shared.clearConfiguration()
        api.clearCachedData()
        do {
            try credentialStore.clear()
        } catch {
            credentialRemovalPending = true
            ModemDeckDiagnostics.shared.record(.app, "credential_removal_failed", error: error)
        }
        try? await UNUserNotificationCenter.current().setBadgeCount(0)
        session = nil
        bootstrap = nil
        errorMessage = ""
        connectionState = .offline
        phase = .unpaired
    }
}

struct ModemDeckPresentedCall: Identifiable, Equatable {
    let callID: String
    let lineID: String
    let remoteNumber: String
    let displayName: String
    let direction: String
    let state: String
    let testCall: Bool
    let muted: Bool
    let createdAt: String
    let activeAt: String?
    var testAudio = false
    var testPhase = ""
    var testRemainingMS = 0
    var serverInputDBFS = -96
    var capturedPeakDBFS = -96
    /// Uplink packets the server reports having received from this device during an audio test.
    var serverReceivedPackets = 0
    var microphoneDBFS: Int?
    var mediaState = "connecting"
    var localCapturedFrames = 0
    var localSentPackets = 0

    var id: String { callID }
}

struct ModemDeckEndedCall: Identifiable, Equatable {
    let call: ModemDeckPresentedCall
    let endedAt: Date
    let elapsedSeconds: Int?
    let locallyEnded: Bool
    var status: String
    let failureMessage: String
    let testResult: String

    var id: String { call.callID }
    var message: (chinese: String, english: String) {
        if status == "pending" { return ("本机音频已停止，正在确认挂断…", "Audio stopped on this device · Confirming call end…") }
        if status == "failed" || !failureMessage.isEmpty { return ("通话连接中断", "Call connection interrupted") }
        if status == "handled_elsewhere" { return ("已由其他设备处理", "Handled on another device") }
        if call.testCall { return testResult == "connected" ? ("音频测试已结束", "Audio test finished") : ("测试已取消", "Test cancelled") }
        if elapsedSeconds != nil { return ("通话已结束", "Call ended") }
        let unansweredIncoming = call.direction == "incoming" && call.state == "ringing"
        if locallyEnded { return unansweredIncoming ? ("已拒绝来电", "Call declined") : ("已取消呼叫", "Call cancelled") }
        return unansweredIncoming ? ("未接来电", "Missed call") : ("未能接通", "Call not connected")
    }
    var requiresAcknowledgement: Bool {
        call.testCall || !failureMessage.isEmpty || status == "failed" || status == "pending"
    }
}

struct ModemDeckCallStartFailure: Equatable {
    let id = UUID()
    let message: String
    let microphoneDenied: Bool
}

@MainActor
final class ModemDeckCallController: NSObject, ObservableObject, ModemDeckCallStateObserver {
    private struct DTMFRequest: Equatable {
        let callID: String
        let digits: String
    }

    @Published private(set) var call: ModemDeckPresentedCall?
    @Published private(set) var endedCall: ModemDeckEndedCall?
    @Published private(set) var endedCallClosing = false
    var visibleCall: ModemDeckPresentedCall? { call ?? endedCall?.call }
    /// Whether the call covers the app; collapsed, every page carries it as a bar.
    @Published var expanded = true
    var collapsedCall: ModemDeckPresentedCall? { expanded ? nil : visibleCall }
    private var endedCallGeneration = 0
    private var endedCallDismissWorkItem: DispatchWorkItem?
    private var localEndRequestedCallID: String?
    private var lastTerminationStatus: (callID: String, status: String)?
    #if DEBUG
    private var uatCallFixtureStopped = false
    #endif
    @Published private(set) var busy = false
    @Published private(set) var ending = false
    @Published private(set) var muteBusy = false
    @Published private(set) var recordingEnabled = false
    @Published private(set) var recordingStatus = "off"
    @Published private(set) var recordingReady = false
    @Published private(set) var recordingBusy = false
    @Published private(set) var dtmfBusy = false
    @Published var errorMessage = ""
    @Published var connectionFailureMessage = ""
    @Published var startFailure: ModemDeckCallStartFailure?
    @Published var testCallResult = ""

    private let api: ModemDeckAPIClient
    private var recordingGeneration = 0
    private var recordingSnapshotCallID = ""
    private var outgoingRecordingSnapshots: [String: Bool] = [:]
    /// A recording choice made while the outgoing call was still a reservation, which the
    /// server cannot set recording on; it is applied as soon as the call exists.
    private var pendingOutgoingRecording: Bool?
    private var dtmfQueue: [DTMFRequest] = []

    init(api: ModemDeckAPIClient) {
        self.api = api
        super.init()
        #if DEBUG
        // The coordinator's deferred initial idle payload would otherwise replace a static fixture.
        if installUATCallStateFromEnvironment() { return }
        #endif
        ModemDeckPushCoordinator.shared.observeCallState(self)
    }

    func callStateDidChange(_ state: [String: Any]) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard (state["state"] as? String) != "idle",
                  let callID = state["callID"] as? String else {
                if let endedCallID = state["endedCallID"] as? String,
                   let currentCallID = self.call?.callID, endedCallID != currentCallID {
                    if let status = state["terminationState"] as? String {
                        self.applyCallTermination(endedCallID, status: status)
                    }
                    return
                }
                let previous = self.call
                let locallyEnded = self.localEndRequestedCallID == previous?.callID
                self.resetCallState()
                if let previous {
                    let status: String
                    if let termination = self.lastTerminationStatus, termination.callID == previous.callID {
                        status = termination.status
                    } else {
                        status = state["terminationState"] as? String ?? "ended"
                    }
                    self.presentEndedCall(previous, status: status, locallyEnded: locallyEnded,
                        failureMessage: state["failureMessage"] as? String ?? "",
                        testResult: state["testResult"] as? String ?? "")
                } else if let endedCallID = state["endedCallID"] as? String,
                          let status = state["terminationState"] as? String {
                    self.applyCallTermination(endedCallID, status: status)
                }
                if let message = state["failureMessage"] as? String {
                    self.connectionFailureMessage = message
                }
                if let result = state["testResult"] as? String { self.testCallResult = result }
                return
            }
            let previousCall = self.call
            let presentedCall = ModemDeckPresentedCall(
                callID: callID,
                lineID: state["lineID"] as? String ?? "",
                remoteNumber: state["remoteNumber"] as? String ?? "",
                displayName: state["displayName"] as? String ?? "",
                direction: state["direction"] as? String ?? "incoming",
                state: state["state"] as? String ?? "ringing",
                testCall: state["testCall"] as? Bool ?? false,
                muted: state["muted"] as? Bool ?? false,
                createdAt: state["createdAt"] as? String ?? "",
                activeAt: state["activeAt"] as? String,
                testAudio: state["testAudio"] as? Bool ?? false,
                testPhase: state["testPhase"] as? String ?? "",
                testRemainingMS: state["testRemainingMS"] as? Int ?? 0,
                serverInputDBFS: state["serverInputDBFS"] as? Int ?? -96,
                capturedPeakDBFS: state["capturedPeakDBFS"] as? Int ?? -96,
                serverReceivedPackets: state["serverReceivedPackets"] as? Int ?? 0,
                microphoneDBFS: state["microphoneDBFS"] as? Int,
                mediaState: state["mediaState"] as? String ?? "connecting",
                localCapturedFrames: state["localCapturedFrames"] as? Int ?? 0,
                localSentPackets: state["localSentPackets"] as? Int ?? 0
            )
            self.call = presentedCall
            if previousCall?.callID != callID {
                self.dismissEndedCall()
                self.localEndRequestedCallID = nil
                self.lastTerminationStatus = nil
                self.connectionFailureMessage = ""
                if presentedCall.testAudio { self.testCallResult = "" }
                self.prepareForNewCall(presentedCall)
            } else if previousCall?.state != presentedCall.state {
                self.reconcileRecording(for: presentedCall)
            }
        }
    }

    func callTerminationDidChange(_ callID: String, status: String) {
        Task { @MainActor [weak self] in self?.applyCallTermination(callID, status: status) }
    }

    private func applyCallTermination(_ callID: String, status: String) {
        guard ["pending", "ended", "handled_elsewhere", "failed"].contains(status) else { return }
        if call?.callID == callID { lastTerminationStatus = (callID, status) }
        guard endedCall?.id == callID, endedCall?.status != status else { return }
        // Duplicate idle snapshots cannot downgrade an authoritative completion.
        if endedCall?.status != "pending", status == "pending" { return }
        endedCall?.status = status
        scheduleEndedCallDismissal()
    }

    private func presentEndedCall(_ call: ModemDeckPresentedCall, status: String,
                                  locallyEnded: Bool, failureMessage: String, testResult: String) {
        dismissEndedCall()
        let now = Date()
        let elapsed = call.activeAt.flatMap(ModemDeckDateText.date).map { max(0, Int(now.timeIntervalSince($0))) }
        endedCall = ModemDeckEndedCall(call: call, endedAt: now, elapsedSeconds: elapsed,
            locallyEnded: locallyEnded, status: status, failureMessage: failureMessage, testResult: testResult)
        scheduleEndedCallDismissal()
    }

    private func scheduleEndedCallDismissal() {
        endedCallDismissWorkItem?.cancel()
        endedCallDismissWorkItem = nil
        guard let endedCall, !endedCall.requiresAcknowledgement, !UIAccessibility.isVoiceOverRunning else { return }
        let generation = endedCallGeneration
        let callID = endedCall.id
        let item = DispatchWorkItem { [weak self] in
            guard let self, generation == self.endedCallGeneration,
                  self.call == nil, self.endedCall?.id == callID else { return }
            self.closeEndedCall()
        }
        endedCallDismissWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: item)
    }

    func closeEndedCall() {
        guard endedCall != nil, !endedCallClosing else { return }
        if UIAccessibility.isReduceMotionEnabled { dismissEndedCall(); return }
        endedCallGeneration &+= 1
        endedCallDismissWorkItem?.cancel()
        endedCallClosing = true
        let generation = endedCallGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self, generation == self.endedCallGeneration, self.call == nil else { return }
            self.dismissEndedCall()
        }
        endedCallDismissWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: item)
    }

    func dismissEndedCall() {
        endedCallGeneration &+= 1
        endedCallDismissWorkItem?.cancel()
        endedCallDismissWorkItem = nil
        endedCallClosing = false
        endedCall = nil
    }

    /// There is one call at a time, so nothing offers to call somebody else meanwhile.
    var canStart: Bool { !busy && call == nil }

    func start(
        lineID: String,
        number: String,
        displayName: String,
        recording: Bool?,
        reportsFailureInline: Bool = false
    ) async {
        guard canStart else { return }
        busy = true
        errorMessage = ""
        startFailure = nil
        defer { busy = false }
        var preparationID: String?
        do {
            let microphoneGranted = await withCheckedContinuation {
                (continuation: CheckedContinuation<Bool, Never>) in
                ModemDeckPushCoordinator.shared.requestMicrophoneAccess { granted in
                    continuation.resume(returning: granted)
                }
            }
            guard microphoneGranted else {
                throw ModemDeckAPIError.server(status: 403, code: "microphone_permission_denied")
            }
            try ModemDeckPushCoordinator.shared.validateOutgoingCallStart()
            let preparation = try await api.prepareCall(
                lineID: lineID,
                number: number,
                recordingEnabled: recording
            )
            preparationID = preparation.preparationId
            outgoingRecordingSnapshots = [preparation.preparationId: preparation.recordingEnabled]
            pendingOutgoingRecording = nil
            try await withCheckedThrowingContinuation { continuation in
                ModemDeckPushCoordinator.shared.startOutgoingCall(
                    callID: preparation.preparationId,
                    lineID: lineID,
                    remoteNumber: number,
                    displayName: displayName,
                    preparation: preparation
                ) { result in
                    continuation.resume(with: result.map { _ in () })
                }
            }
        } catch {
            if let preparationID {
                try? await api.cancelCallPreparation(preparationID)
            }
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
            // The dialer renders errorMessage inline; other call buttons rely on the root alert.
            if !reportsFailureInline {
                startFailure = ModemDeckCallStartFailure(
                    message: error.localizedDescription,
                    microphoneDenied: (error as? ModemDeckAPIError)?.code == "microphone_permission_denied"
                )
            }
        }
    }

    func answer() async {
        guard let call else { return }
        await perform { completion in
            ModemDeckPushCoordinator.shared.answerCall(callID: call.callID, completion: completion)
        }
    }

    func refreshFromCallKit() {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if environment["MODEMDECK_UAT_MODE"] == "1",
           environment["MODEMDECK_UAT_CALL_STATE"] != nil {
            return
        }
        #endif
        ModemDeckPushCoordinator.shared.currentCallState { [weak self] state in
            self?.callStateDidChange(state)
        }
    }

    func end() async {
        guard let call, !ending else { return }
        let callID = call.callID
        localEndRequestedCallID = callID
        ending = true
        errorMessage = ""
        defer { if self.call?.callID == callID { ending = false } }
        #if DEBUG
        if ProcessInfo.processInfo.environment["MODEMDECK_UAT_MODE"] == "1", callID == "uat-call-surface" {
            uatCallFixtureStopped = true
            let environment = ProcessInfo.processInfo.environment
            var state: [String: Any] = ["state": "idle", "endedCallID": callID,
                "terminationState": environment["MODEMDECK_UAT_END_PENDING"] == "1" ? "pending" : "ended"]
            if call.testAudio { state["testResult"] = "connected" }
            if environment["MODEMDECK_UAT_END_FAILED"] == "1" {
                state["failureMessage"] = "UAT audio connection failed"
                state["terminationState"] = "failed"
            }
            callStateDidChange(state)
            return
        }
        #endif
        do {
            try await withCheckedThrowingContinuation { continuation in
                ModemDeckPushCoordinator.shared.endCall(callID: callID) { result in
                    continuation.resume(with: result)
                }
            }
        } catch {
            if self.call?.callID == callID {
                localEndRequestedCallID = nil
                errorMessage = error.localizedDescription
            }
        }
    }

    func setMuted(_ muted: Bool) async {
        guard let callID = call?.callID, !muteBusy else { return }
        muteBusy = true
        errorMessage = ""
        defer { if call?.callID == callID { muteBusy = false } }
        do {
            try await withCheckedThrowingContinuation { continuation in
                ModemDeckPushCoordinator.shared.setCurrentCallMuted(muted, callID: callID) { result in
                    continuation.resume(with: result)
                }
            }
        } catch {
            guard call?.callID == callID else { return }
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func enqueueDTMF(_ digits: String) -> Bool {
        guard let call,
              call.state == "active",
              !call.testCall,
              !digits.isEmpty else {
            return false
        }
        dtmfQueue.append(DTMFRequest(callID: call.callID, digits: digits))
        drainDTMFQueue()
        return true
    }

    func toggleRecording() async {
        guard let call,
              !call.testCall,
              recordingReady,
              !recordingBusy else {
            return
        }
        if call.direction == "incoming", call.state == "ringing" {
            recordingEnabled.toggle()
            recordingStatus = recordingEnabled ? "pending" : "off"
            ModemDeckPushCoordinator.shared.setPreferredCallRecording(
                callID: call.callID,
                enabled: recordingEnabled
            )
            return
        }
        if call.direction == "outgoing", outgoingRecordingSnapshots[call.callID] != nil {
            // Still a reservation: there is no call on the server to change yet.
            recordingEnabled.toggle()
            recordingStatus = recordingEnabled ? "pending" : "off"
            outgoingRecordingSnapshots[call.callID] = recordingEnabled
            pendingOutgoingRecording = recordingEnabled
            return
        }
        guard call.state == "active" || call.direction == "outgoing" else { return }
        let generation = recordingGeneration
        recordingBusy = true
        errorMessage = ""
        defer { if call.callID == self.call?.callID, generation == recordingGeneration { recordingBusy = false } }
        do {
            let state = try await api.setCallRecording(
                callID: call.callID,
                enabled: !recordingEnabled
            )
            guard call.callID == self.call?.callID, generation == recordingGeneration else { return }
            acceptRecordingState(state, for: call.callID)
        } catch {
            guard call.callID == self.call?.callID, generation == recordingGeneration else { return }
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
            await refreshRecordingState(callID: call.callID)
        }
    }

    func refreshRecordingState() async {
        guard let call, !call.testCall else { return }
        await refreshRecordingState(callID: call.callID)
    }

    private func perform(
        _ operation: (@escaping @MainActor (Result<Void, Error>) -> Void) -> Void
    ) async {
        guard !busy, !ending else { return }
        let callID = call?.callID
        busy = true
        errorMessage = ""
        defer { if call?.callID == callID { busy = false } }
        do {
            try await withCheckedThrowingContinuation { continuation in
                operation { result in continuation.resume(with: result) }
            }
        } catch {
            if call?.callID == callID { errorMessage = error.localizedDescription }
        }
    }

    private func prepareForNewCall(_ call: ModemDeckPresentedCall) {
        // Native may switch directly between UUIDs without an intervening idle.
        // Interaction ownership changes here; old completions must not unlock it.
        busy = false
        ending = false
        muteBusy = false
        recordingGeneration += 1
        recordingSnapshotCallID = ""
        recordingEnabled = false
        recordingStatus = "off"
        recordingReady = call.testCall
        recordingBusy = false
        dtmfQueue.removeAll()
        dtmfBusy = false
        errorMessage = ""
        reconcileRecording(for: call)
    }

    private func reconcileRecording(for call: ModemDeckPresentedCall) {
        guard !call.testCall else { return }
        if let snapshot = outgoingRecordingSnapshots[call.callID] {
            recordingEnabled = snapshot
            recordingStatus = snapshot ? "pending" : "off"
            recordingReady = true
            return
        }
        if call.direction == "incoming", call.state == "ringing" {
            guard !recordingReady else { return }
            let generation = recordingGeneration
            Task { [weak self] in
                guard let self else { return }
                do {
                    let settings = try await self.api.recordingSettings()
                    guard generation == self.recordingGeneration,
                          self.call?.callID == call.callID,
                          self.call?.state == "ringing" else {
                        return
                    }
                    self.recordingEnabled = settings.defaultEnabled
                    self.recordingStatus = settings.defaultEnabled ? "pending" : "off"
                    self.recordingReady = true
                } catch {
                    guard generation == self.recordingGeneration,
                          self.call?.callID == call.callID else {
                        return
                    }
                    self.recordingReady = false
                    ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
                    self.errorMessage = error.localizedDescription
                }
            }
            return
        }
        guard call.direction == "outgoing" || call.state == "active",
              recordingSnapshotCallID != call.callID else {
            return
        }
        recordingSnapshotCallID = call.callID
        let choice = call.direction == "outgoing" ? pendingOutgoingRecording : nil
        pendingOutgoingRecording = nil
        Task { [weak self] in
            if let choice {
                await self?.applyOutgoingRecordingChoice(choice, callID: call.callID)
            } else {
                await self?.refreshRecordingState(callID: call.callID)
            }
        }
    }

    private func applyOutgoingRecordingChoice(_ enabled: Bool, callID: String) async {
        let generation = recordingGeneration
        do {
            let state = try await api.setCallRecording(callID: callID, enabled: enabled)
            guard generation == recordingGeneration else { return }
            acceptRecordingState(state, for: callID)
        } catch {
            guard generation == recordingGeneration, call?.callID == callID else { return }
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
            await refreshRecordingState(callID: callID)
        }
    }

    private func refreshRecordingState(callID: String) async {
        let generation = recordingGeneration
        do {
            let state = try await api.callRecording(callID: callID)
            guard generation == recordingGeneration,
                  call?.callID == callID else {
                return
            }
            acceptRecordingState(state, for: callID)
        } catch {
            guard generation == recordingGeneration,
                  call?.callID == callID else {
                return
            }
            recordingReady = false
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
        }
    }

    private func acceptRecordingState(
        _ state: ModemDeckCallRecordingState,
        for callID: String
    ) {
        guard call?.callID == callID else { return }
        guard state.callId == callID else {
            errorMessage = ModemDeckAPIError.invalidResponse.localizedDescription
            return
        }
        recordingEnabled = state.enabled
        recordingStatus = state.status
        recordingReady = true
    }

    private func drainDTMFQueue() {
        guard !dtmfBusy, let request = dtmfQueue.first else { return }
        guard call?.callID == request.callID, call?.state == "active" else {
            dtmfQueue.removeAll()
            return
        }
        dtmfBusy = true
        ModemDeckPushCoordinator.shared.playDTMF(
            callID: request.callID,
            digits: request.digits
        ) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.call?.callID == request.callID else { return }
                if self.dtmfQueue.first == request {
                    self.dtmfQueue.removeFirst()
                }
                self.dtmfBusy = false
                if case .failure(let error) = result {
                    ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
                    self.errorMessage = error.localizedDescription
                    self.dtmfQueue.removeAll()
                    return
                }
                self.drainDTMFQueue()
            }
        }
    }

    private func resetCallState() {
        recordingGeneration += 1
        call = nil
        busy = false
        ending = false
        muteBusy = false
        recordingEnabled = false
        recordingStatus = "off"
        recordingReady = false
        recordingBusy = false
        recordingSnapshotCallID = ""
        dtmfQueue.removeAll()
        dtmfBusy = false
        errorMessage = ""
    }

    #if DEBUG
    private func installUATCallStateFromEnvironment() -> Bool {
        let environment = ProcessInfo.processInfo.environment
        guard environment["MODEMDECK_UAT_MODE"] == "1",
              let state = environment["MODEMDECK_UAT_CALL_STATE"],
              ["ringing", "ringing-out", "connecting", "active"].contains(state) else {
            return false
        }
        let dynamic = environment["MODEMDECK_UAT_TEST_AUDIO_DYNAMIC"] == "1"
        publishUATCallState(state: state, audioTest: environment["MODEMDECK_UAT_TEST_AUDIO"] == "1",
                            dynamic: dynamic, startedAt: ProcessInfo.processInfo.systemUptime)
        return true
    }

    /// Visual fixture only. No audio engine, microphone, CallKit, or WSS is started.
    private func publishUATCallState(state: String, audioTest: Bool, dynamic: Bool, startedAt: Double) {
        guard !uatCallFixtureStopped else { return }
        let elapsed = (ProcessInfo.processInfo.systemUptime - startedAt).truncatingRemainder(dividingBy: 10)
        let phase = !dynamic || elapsed < 6 ? "speak" : (elapsed < 9 ? "playback" : "pause")
        let remaining = dynamic ? Int(max(0, (elapsed < 6 ? 6 - elapsed : (elapsed < 9 ? 9 - elapsed : 10 - elapsed)) * 1000)) : 3000
        let level = dynamic ? (elapsed < 2 ? -70 : (elapsed < 4 ? Int(-24 + sin(elapsed * 12) * 12) : -96)) : -24
        var fixture: [String: Any] = [
            "callID": "uat-call-surface", "lineID": "uat-line-a", "remoteNumber": "+1 202 555 0102",
            "displayName": "UAT Call", "direction": state == "ringing" ? "incoming" : "outgoing",
            "state": state, "testCall": audioTest, "testAudio": audioTest,
            "testPhase": audioTest ? phase : "", "testRemainingMS": remaining,
            "microphoneDBFS": level, "serverInputDBFS": -26, "capturedPeakDBFS": -18,
            "serverReceivedPackets": 120, "localCapturedFrames": 160, "localSentPackets": 150,
            "mediaState": "active", "muted": false,
            "createdAt": ModemDeckDateText.timestamp(Date().addingTimeInterval(startedAt - ProcessInfo.processInfo.systemUptime), fractionalSeconds: false)
        ]
        if state == "active" {
            fixture["activeAt"] = ModemDeckDateText.timestamp(Date().addingTimeInterval(startedAt - ProcessInfo.processInfo.systemUptime), fractionalSeconds: false)
        }
        if state != "active", state != "ringing", !audioTest {
            outgoingRecordingSnapshots = ["uat-call-surface": ProcessInfo.processInfo.environment["MODEMDECK_UAT_RECORDING_ENABLED"] == "1"]
        }
        callStateDidChange(fixture)
        if dynamic {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.publishUATCallState(state: state, audioTest: audioTest, dynamic: dynamic, startedAt: startedAt)
            }
        }
    }
    #endif
}

/// The account-wide incoming-call mode: ring, or do not disturb. One owner, so the
/// home bar and Settings show and change the same value. The server lets only an
/// administrator read or change it.
@MainActor
final class ModemDeckIncomingCallModeStore: ObservableObject {
    @Published private(set) var settings: ModemDeckGlobalCallSettings?
    @Published private(set) var saving = false

    /// Each line's own policy, by line ID. A line whose policy could never be read
    /// has no entry; `linePoliciesLoaded` tells that apart from not read yet.
    @Published private(set) var linePolicies: [String: ModemDeckLineIncomingCalls] = [:]
    @Published private(set) var linePoliciesLoaded = false
    @Published private(set) var savingLineID: String?

    private let api: ModemDeckAPIClient
    private var scope = 0

    init(api: ModemDeckAPIClient) {
        self.api = api
    }

    /// Whether the account-wide do-not-disturb is on; nil until known. Only administrators may read
    /// the setting itself, but every line carries it.
    var doNotDisturb: Bool? {
        settings.map { !$0.receiveCalls } ?? linePolicies.values.first.map(accountDoNotDisturb)
    }

    /// Whether the account-wide do-not-disturb is on, as the server reported with the line.
    func accountDoNotDisturb(_ line: ModemDeckLineIncomingCalls) -> Bool {
        !line.globalReceiveCalls
    }

    /// Whether do-not-disturb applies to a line right now. The server resolves this;
    /// the app does not work it out from the two settings.
    func doNotDisturb(_ line: ModemDeckLineIncomingCalls) -> Bool {
        line.effectivePolicy == "do_not_disturb"
    }

    func loadLinePolicies(lineIDs: [String]) async {
        let scope = scope
        var read: [String: ModemDeckLineIncomingCalls] = [:]
        for lineID in lineIDs {
            do { read[lineID] = try await api.lineIncomingCalls(lineID: lineID) } catch {
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            }
        }
        guard scope == self.scope, !Task.isCancelled else { return }
        // A line that could not be read keeps what is known, and so does one that was changed since it was read.
        linePolicies = lineIDs.reduce(into: [:]) { policies, lineID in
            let known = linePolicies[lineID], read = read[lineID]
            policies[lineID] = (known?.revision ?? 0) > (read?.revision ?? 0) ? known : read
        }
        linePoliciesLoaded = true
    }

    /// If the server refuses the change, its own value is read again, because a
    /// refusal usually means another client changed the policy first.
    func setLinePolicy(_ policy: String, lineID: String) async throws {
        guard let current = linePolicies[lineID], savingLineID == nil,
              ModemDeckIncomingCallPolicyText.choice(current.policy) != policy else { return }
        let scope = scope
        savingLineID = lineID
        defer { if scope == self.scope { savingLineID = nil } }
        do {
            let saved = try await api.updateLineIncomingCallPolicy(lineID: lineID, policy: policy, revision: current.revision)
            guard scope == self.scope else { return }
            linePolicies[lineID] = saved
        } catch {
            if scope == self.scope, let latest = try? await api.lineIncomingCalls(lineID: lineID), scope == self.scope {
                linePolicies[lineID] = latest
            }
            throw error
        }
    }

    func load() async throws {
        let scope = scope
        let loaded = try await api.callSettings()
        // A save in flight already shows the user's choice, and one that ended since is newer than this read.
        guard scope == self.scope, !saving, loaded.revision >= (settings?.revision ?? 0) else { return }
        settings = loaded
    }

    /// Reads what the account and its lines do with incoming calls. Only an administrator may read the former.
    func refresh(account: Bool, lineIDs: [String]) async {
        if account {
            do { try await load() } catch {
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            }
        }
        if !lineIDs.isEmpty { await loadLinePolicies(lineIDs: lineIDs) }
    }

    /// Changes the account-wide mode and returns what went wrong, if anything did.
    func choose(doNotDisturb enabled: Bool) async -> String {
        do {
            try await setDoNotDisturb(enabled)
            return ""
        } catch {
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            return error.localizedDescription
        }
    }

    /// Shows the choice at once. If the server refuses it, the server's own value
    /// is read again, because a refusal usually means another client changed it.
    func setDoNotDisturb(_ enabled: Bool) async throws {
        guard let current = settings, !saving, current.receiveCalls == enabled else { return }
        let scope = scope
        settings = ModemDeckGlobalCallSettings(receiveCalls: !enabled, revision: current.revision)
        saving = true
        defer { if scope == self.scope { saving = false } }
        do {
            let saved = try await api.updateCallSettings(receiveCalls: !enabled, revision: current.revision)
            guard scope == self.scope else { return }
            settings = saved
            // The account-wide mode changes what every line resolves to.
            if !linePolicies.isEmpty { await loadLinePolicies(lineIDs: Array(linePolicies.keys)) }
        } catch {
            guard scope == self.scope else { throw error }
            settings = (try? await api.callSettings()) ?? current
            throw error
        }
    }

    func clear() {
        scope += 1
        settings = nil
        saving = false
        linePolicies = [:]
        linePoliciesLoaded = false
        savingLineID = nil
    }
}

/// A line's own incoming-call choice and its words, the same wherever one is shown
/// or chosen. The server also stores `follow_global`, the default for a line never
/// changed; it means the same as `receive` and is never offered or written.
enum ModemDeckIncomingCallPolicyText {
    static let choices = ["receive", "do_not_disturb"]

    static func choice(_ policy: String) -> String {
        policy == "do_not_disturb" ? "do_not_disturb" : "receive"
    }

    static func title(_ policy: String, _ text: (String, String) -> String) -> String {
        choice(policy) == "do_not_disturb" ? text("免打扰", "Do Not Disturb") : text("接听来电", "Receive Calls")
    }

    /// What applies to a line while the account-wide mode overrides its own choice.
    static func accountSummary(_ text: (String, String) -> String) -> String {
        text("全局免打扰", "Do Not Disturb for All")
    }

    /// Heads the line's own choice while the account-wide mode overrides it, so
    /// the checked item reads as what returns later, not what applies now.
    static func afterAccountOff(_ text: (String, String) -> String) -> String {
        text("关闭全局免打扰后", "When Do Not Disturb for All Is Off")
    }

    static func turnOffAccount(_ text: (String, String) -> String) -> String {
        text("关闭全局免打扰", "Turn Off Do Not Disturb for All")
    }

    /// The row value and spoken value: what applies now, then the line's own
    /// choice when the account-wide mode is overriding it.
    static func summary(
        _ incoming: ModemDeckLineIncomingCalls,
        _ text: (String, String) -> String
    ) -> String {
        guard !incoming.globalReceiveCalls else { return title(incoming.policy, text) }
        return accountSummary(text)
    }

    static func spokenSummary(
        _ incoming: ModemDeckLineIncomingCalls,
        _ text: (String, String) -> String
    ) -> String {
        guard !incoming.globalReceiveCalls else { return title(incoming.policy, text) }
        return accountSummary(text) + ". " + afterAccountOff(text) + ": " + title(incoming.policy, text)
    }
}

@MainActor
final class ModemDeckContactsStore: ObservableObject {
    @Published private(set) var contacts: [ModemDeckContact] = []
    @Published private(set) var loading = false
    @Published var errorMessage = ""

    private let api: ModemDeckAPIClient
    private var reloadRequested = false
    private var revision = 0
    private var scope = 0
    private var reloadWaiters: [CheckedContinuation<Void, Never>] = []

    init(api: ModemDeckAPIClient) {
        self.api = api
    }

    func restore(_ cached: [ModemDeckContact]) {
        guard revision == 0 else { return }
        contacts = cached
    }

    func load() async {
        if loading {
            reloadRequested = true
            await withCheckedContinuation { reloadWaiters.append($0) }
            return
        }
        loading = true
        let scope = scope
        defer {
            if scope == self.scope {
                loading = false
                finishWaitingLoads()
            }
        }
        repeat {
            reloadRequested = false
            let revision = revision
            do {
                let next = try await api.contacts()
                guard scope == self.scope else { return }
                guard revision == self.revision else {
                    api.cacheContacts(contacts)
                    reloadRequested = true
                    continue
                }
                self.revision += 1
                contacts = next
                errorMessage = ""
            } catch {
                guard scope == self.scope else { return }
                errorMessage = contacts.isEmpty ? error.localizedDescription : ""
            }
        } while reloadRequested
    }

    func upsert(_ contact: ModemDeckContact) {
        revision += 1
        if let index = contacts.firstIndex(where: { $0.id == contact.id }) {
            contacts[index] = contact
        } else {
            contacts.insert(contact, at: 0)
        }
        api.cacheContacts(contacts)
    }

    func remove<S: Sequence>(ids: S) where S.Element == String {
        revision += 1
        let removed = Set(ids)
        contacts.removeAll { removed.contains($0.id) }
        api.cacheContacts(contacts)
    }

    private func finishWaitingLoads() {
        let waiting = reloadWaiters
        reloadWaiters.removeAll()
        waiting.forEach { $0.resume() }
    }

    func clear() {
        finishWaitingLoads()
        scope += 1
        revision += 1
        loading = false
        reloadRequested = false
        contacts = []
        errorMessage = ""
    }
}

@MainActor
/// The incoming-SMS stream only forwards live events, so a stream that dropped and
/// reconnected must catch up once; a healthy stream's heartbeats never refresh.
struct ModemDeckMessageStreamResync {
    private(set) var pending = false

    /// The stream ended unexpectedly and will reconnect.
    mutating func streamDropped() { pending = true }

    /// A stream was accepted; true exactly once after a drop.
    mutating func streamEstablished() -> Bool {
        defer { pending = false }
        return pending
    }

    mutating func reset() { pending = false }
}

/// After a direct send succeeds and the conversation is found, text typed while the
/// list refreshed moves to that conversation's draft instead of being dropped.
func modemDeckHandOffDirectDraft(typed: String, conversationDraft: String) -> String {
    let pending = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !pending.isEmpty else { return conversationDraft }
    let existing = conversationDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    if existing.isEmpty { return typed }
    if existing == pending { return conversationDraft }
    return conversationDraft + "\n" + typed
}

final class ModemDeckMessageDraft: ObservableObject {
    @Published var text = "" {
        // Bindings can rewrite the same text; only a real edit is a new SMS.
        didSet { if text != oldValue { sendAttempt = ModemDeckOutgoingMessage.newAttempt() } }
    }
    /// What the app wrote itself, for the field that shows the draft.
    let written = PassthroughSubject<String, Never>()
    /// Stays the same until the text changes, so resending an unedited draft
    /// retries the same SMS instead of sending another one.
    private(set) var sendAttempt = ModemDeckOutgoingMessage.newAttempt()

    /// Every change that is not typed.
    func write(_ value: String) {
        // The field first: it takes in a letter that was still on its way, which would come back into the text.
        written.send(value)
        text = value
    }

    /// A message that did not go out is written again here, before what was typed since.
    func takeBack(_ content: String) {
        write(modemDeckHandOffDirectDraft(typed: text, conversationDraft: content))
    }
}

/// What is being written in New Message.
@MainActor
final class ModemDeckNewMessageDraft: ObservableObject {
    /// One of the numbers of somebody in the contacts, as it is there now: it may change while the form is closed.
    struct Contact { let id: String, phoneID: String? }

    /// The number of the recipient, or a name to choose somebody by.
    @Published var typed: String { didSet { if typed != oldValue { attempt = ModemDeckOutgoingMessage.newAttempt() } } }
    /// Who was chosen from the contacts. What is typed does not count then.
    @Published var contact: Contact? { didSet { attempt = ModemDeckOutgoingMessage.newAttempt() } }
    @Published var lineID = "" { didSet { if lineID != oldValue { attempt = ModemDeckOutgoingMessage.newAttempt() } } }
    /// The line was picked by hand, and does not follow whom the message goes to.
    var linePicked = false
    @Published var content = "" { didSet { if content != oldValue { attempt = ModemDeckOutgoingMessage.newAttempt() } } }
    /// Another line, recipient or text is another SMS; sending an unchanged form again is a retry.
    private(set) var attempt = ModemDeckOutgoingMessage.newAttempt()

    init(recipient: String) { typed = recipient }

    /// Who was chosen. If that number is gone by now, nobody is.
    func chosen(in contacts: [ModemDeckContact]) -> ModemDeckDialSuggestion? {
        guard let contact, let person = contacts.first(where: { $0.id == contact.id }),
              let phone = person.phones.first(where: { $0.id == contact.phoneID }) else { return nil }
        return .init(contact: person, phone: phone)
    }

    /// The number to send to. A name has none until somebody is chosen.
    func recipient(in contacts: [ModemDeckContact], threads: [ModemDeckMessageThread]) -> String? {
        if let phone = chosen(in: contacts)?.phone {
            return threads.modemDeckThread(lineID: lineID, phone: phone)?.peer ?? phone.destination
        }
        let number = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return number.isEmpty || number.contains(where: \.isLetter) ? nil : number
    }
}

/// The drafts of New Message. They stay while the form is closed, until their message is sent. The form
/// opened for somebody in particular has a draft of its own, so it never shows what was meant for another.
@MainActor
final class ModemDeckNewMessageDrafts {
    private var drafts: [String: ModemDeckNewMessageDraft] = [:]

    func draft(for recipient: String) -> ModemDeckNewMessageDraft {
        if let draft = drafts[recipient], recipient.isEmpty || draft.contact == nil && draft.typed == recipient { return draft }
        let draft = ModemDeckNewMessageDraft(recipient: recipient)
        drafts[recipient] = draft
        return draft
    }

    /// Nothing is left to do about the message, wherever that was done: the form does not offer it again.
    func settled(_ attempt: String) {
        drafts = drafts.filter { $0.value.attempt != attempt }
    }

    func clear() { drafts.removeAll() }
}

@MainActor
final class ModemDeckMessagesStore: ObservableObject {
    @Published private(set) var threads: [ModemDeckMessageThread] = []
    @Published private(set) var contacts: [ModemDeckContact] = []
    @Published private(set) var unreadSummary: ModemDeckUnreadSummary = .empty
    @Published private(set) var loading = false
    @Published var errorMessage = ""

    let api: ModemDeckAPIClient
    private let contactsStore: ModemDeckContactsStore
    private var reloadRequested = false
    private var revision = 0
    private var scope = 0
    private var reloadWaiters: [CheckedContinuation<Void, Never>] = []
    private var drafts: [String: ModemDeckMessageDraft] = [:]
    let newMessages = ModemDeckNewMessageDrafts()
    /// Unconfirmed sends belong to the pairing, not to a screen or a thread's draft.
    let pendingSends: ModemDeckMessageOutbox
    /// The threads as lists show them: one ends with the message this app is still sending or could not send.
    @Published private(set) var conversations: [ModemDeckMessageThread] = []

    func draft(for threadID: String) -> ModemDeckMessageDraft {
        if let existing = drafts[threadID] { return existing }
        let draft = ModemDeckMessageDraft()
        drafts[threadID] = draft
        return draft
    }

    init(
        api: ModemDeckAPIClient,
        contactsStore: ModemDeckContactsStore,
        onDelivered: @escaping (String) -> Void = { _ in }
    ) {
        self.api = api
        self.contactsStore = contactsStore
        pendingSends = ModemDeckMessageOutbox(api: api, onDelivered: onDelivered)
        contactsStore.$contacts.assign(to: &$contacts)
        $threads.combineLatest(pendingSends.$messages)
            .map { threads, outbox in threads.ending(with: outbox) }
            .assign(to: &$conversations)
        pendingSends.newestMessageID = { [weak self] in self?.threads.map(\.lastMessageId).max() ?? 0 }
        pendingSends.onSettled = newMessages.settled
    }

    func restore(threads: [ModemDeckMessageThread], unread: ModemDeckUnreadSummary) {
        pendingSends.restore()
        guard revision == 0 else { return }
        self.threads = threads
        unreadSummary = unread
        updateSystemBadge(unreadSummary.badgeCount)
    }

    func load() async {
        if loading {
            reloadRequested = true
            await withCheckedContinuation { reloadWaiters.append($0) }
            return
        }
        loading = true
        pendingSends.restore()
        let scope = scope
        defer {
            if scope == self.scope {
                loading = false
                finishWaitingLoads()
            }
        }
        repeat {
            reloadRequested = false
            let revision = revision
            do {
                let next = try await api.messageThreads()
                let summary = try? await api.unreadSummary()
                guard scope == self.scope else { return }
                guard revision == self.revision else {
                    api.cacheMessageThreads(threads)
                    reloadRequested = true
                    continue
                }
                self.revision += 1
                threads = next
                if let summary { apply(summary) }
                errorMessage = ""
            } catch {
                guard scope == self.scope else { return }
                errorMessage = threads.isEmpty ? error.localizedDescription : ""
            }
        } while reloadRequested
    }

    func mutate(_ action: ModemDeckMessageThreadAction, threads: [ModemDeckMessageThread]) async throws {
        let summary = try await api.updateMessageThreads(action: action, threads: threads)
        apply(action, to: Set(threads.map(\.id)))
        apply(summary)
        errorMessage = ""
    }

    func markAllRead(lineID: String = "") async throws {
        let summary = try await api.markAllMessageThreadsRead(lineID: lineID)
        revision += 1
        threads = threads.map { thread in
            guard lineID.isEmpty || thread.lineId == lineID else { return thread }
            return thread.applying(.read)
        }
        api.cacheMessageThreads(threads)
        apply(summary)
        errorMessage = ""
    }

    func apply(_ action: ModemDeckMessageThreadAction, to ids: Set<String>) {
        revision += 1
        threads = threads.compactMap { thread in
            guard ids.contains(thread.id) else { return thread }
            if action == .delete {
                drafts.removeValue(forKey: thread.id)
                api.cacheMessages([], lineID: thread.lineId, peer: thread.peer)
                pendingSends.messages(lineID: thread.lineId, peer: thread.peer).forEach { pendingSends.discard($0.id) }
                return nil
            }
            return thread.applying(action)
        }
        api.cacheMessageThreads(threads)
    }

    func apply(_ summary: ModemDeckUnreadSummary) {
        unreadSummary = summary
        api.cacheUnreadSummary(summary)
        updateSystemBadge(summary.badgeCount)
    }

    private func updateSystemBadge(_ count: Int) {
        // The SDK block is not @Sendable and UserNotifications may call it off-main.
        UNUserNotificationCenter.current().setBadgeCount(max(0, count)) { @Sendable error in
            if let error {
                ModemDeckDiagnostics.shared.record(.push, "badge_update_failed", error: error)
            }
        }
    }

    private func finishWaitingLoads() {
        let waiting = reloadWaiters
        reloadWaiters.removeAll()
        waiting.forEach { $0.resume() }
    }

    func clear() {
        finishWaitingLoads()
        scope += 1
        revision += 1
        loading = false
        reloadRequested = false
        threads = []
        drafts.removeAll()
        newMessages.clear()
        pendingSends.reset()
        unreadSummary = .empty
        updateSystemBadge(0)
        errorMessage = ""
    }
}

/// An SMS the user has sent that the server has not confirmed yet. `id` is the send attempt and
/// never changes; `requestID` is what the server deduplicates on, and is kept for as long as the
/// server may already hold the SMS, so retrying resends the same SMS rather than a second copy.
struct ModemDeckOutgoingMessage: Identifiable, Equatable, Codable {
    enum State: Equatable, Codable {
        case sending
        /// It certainly did not go out.
        case failed(reason: String)
        /// No answer has settled what became of it; the SMS may or may not have gone out.
        case unconfirmed
        /// The server cannot find out whether the SMS went out, so sending it again is up to the user.
        case possiblySent
    }

    let id: String
    var requestID: String
    let lineID: String
    let peer: String
    let content: String
    var state: State
    /// An attempt under this request may have reached the modem. nil if the app did not note it yet.
    var mayHaveBeenSent: Bool?
    /// When it was last tried, and the newest message the app knew then: it stands right after that
    /// one, or last if the app knew none.
    var triedAt: Date?
    var after: Int64?

    var delivery: ModemDeckDelivery {
        switch state {
        case .sending: return .sending
        case .failed: return .failed
        case .unconfirmed: return .unconfirmed
        case .possiblySent: return .possiblySent
        }
    }

    static func newAttempt() -> String { "ios-\(UUID().uuidString.lowercased())" }

    func belongs(toLine lineID: String, peer: String) -> Bool {
        self.lineID == lineID && ModemDeckPhoneIdentity.sameThreadPeer(self.peer, peer)
    }

    /// Whether the server's message with this ID was there before the last attempt.
    func follows(_ messageID: Int64) -> Bool { after.map { messageID <= $0 } ?? true }

    /// A send that was in flight when the app stopped can no longer be waited for. Before the app
    /// noted `mayHaveBeenSent`, it called a message that may have gone out failed as well, but it already
    /// gave one that the server had given up on a new request for the next try.
    var afterRelaunch: ModemDeckOutgoingMessage {
        var copy = self
        switch state {
        case .failed where mayHaveBeenSent == nil: copy.state = .unconfirmed
        case .possiblySent: copy.mayHaveBeenSent = false
        case .sending:
            copy.state = .unconfirmed
            copy.mayHaveBeenSent = true
        default: break
        }
        return copy
    }
}

extension [ModemDeckMessageThread] {
    /// The latest conversation first, each ending with its last message, whether or not that went out. The
    /// server lists a conversation only once a message was sent in it, so until then it stands for itself.
    func ending(with outbox: [ModemDeckOutgoingMessage]) -> [ModemDeckMessageThread] {
        guard !outbox.isEmpty else { return self }
        var threads = self
        for outgoing in outbox where !threads.contains(where: { outgoing.belongs(toLine: $0.lineId, peer: $0.peer) }) {
            threads.append(ModemDeckMessageThread(
                key: "\(outgoing.lineID):\(outgoing.peer)", lineId: outgoing.lineID, peer: outgoing.peer, contactId: nil,
                contactName: nil, lastMessageId: 0, lastTimestamp: "", lastContent: nil, lastDeliveryStatus: nil,
                unreadCount: 0, firstUnreadMessageId: nil, markedUnread: false, favorite: false
            ))
        }
        return threads.map { thread in
            guard let last = outbox.last(where: {
                $0.belongs(toLine: thread.lineId, peer: thread.peer) && $0.follows(thread.lastMessageId)
            }) else { return thread }
            var thread = thread
            thread.lastContent = last.content
            thread.lastDeliveryStatus = last.delivery.rawValue
            if let triedAt = last.triedAt { thread.lastTimestamp = ModemDeckDateText.timestamp(triedAt, fractionalSeconds: false) }
            return thread
        }
        .map { (thread: $0, date: ModemDeckDateText.date($0.lastTimestamp) ?? .distantPast) }
        .sorted { $0.date > $1.date }
        .map(\.thread)
    }
}

/// One message of a conversation as it reads: from the server's list, or one that this app is still
/// sending or could not send.
struct ModemDeckConversationEntry: Identifiable, Equatable {
    enum ID: Hashable { case listed(Int64), outgoing(String) }

    let id: ID
    let incoming: Bool
    let content: String
    let timestamp: String
    let delivery: ModemDeckDelivery?
    var code: String?
    var links: [ModemDeckMessageLink] = []
    /// The same text was tried again later, so nothing is left to do about this one.
    var repeated = false

    /// While a message is on its way, nothing can be done about it.
    var canBeTakenBack: Bool { delivery?.unsettled == true }
    var canBeSentAgain: Bool { canBeTakenBack && !repeated }

    /// Where the links lead, each once: a text may repeat an address.
    var destinations: [ModemDeckMessageLink] {
        links.reduce(into: []) { known, link in
            if !known.contains(where: { $0.url == link.url }) { known.append(link) }
        }
    }
    /// The text with its web addresses as links.
    var linkedContent: AttributedString {
        var text = AttributedString(), rest = content[...]
        for link in links {
            guard let place = rest.range(of: link.text), let url = URL(string: link.url) else { continue }
            var address = AttributedString(rest[place])
            address.link = url
            text += AttributedString(rest[..<place.lowerBound]) + address
            rest = rest[place.upperBound...]
        }
        return text + AttributedString(rest)
    }

    /// The entry's message in the outbox, unless the server lists it.
    func outgoing(in outbox: [ModemDeckOutgoingMessage]) -> ModemDeckOutgoingMessage? {
        outbox.first { .outgoing($0.id) == id }
    }

    /// What is on its way stands last. What stopped stays where it was tried, and newer messages follow it.
    static func conversation(_ messages: [ModemDeckMessage], outbox: [ModemDeckOutgoingMessage]) -> [Self] {
        var entries = messages.map {
            Self(id: .listed($0.id), incoming: $0.incoming, content: $0.content, timestamp: $0.timestamp, delivery: $0.delivery,
                 code: $0.code, links: $0.links ?? [])
        }
        for outgoing in outbox {
            let place = outgoing.state == .sending ? entries.endIndex : entries.lastIndex { entry in
                guard case .listed(let id) = entry.id else { return true }
                return outgoing.follows(id)
            }.map { $0 + 1 } ?? entries.startIndex
            entries.insert(Self(
                id: .outgoing(outgoing.id), incoming: false, content: outgoing.content,
                timestamp: outgoing.triedAt.map { ModemDeckDateText.timestamp($0, fractionalSeconds: false) } ?? messages.last?.timestamp ?? "",
                delivery: outgoing.delivery
            ), at: place)
        }
        // Asking again about a message that may have gone out is safe, so a later try that certainly did
        // not go out leaves it to be asked about; it only stands in for one that did not go out either.
        var gone = Set<String>(), failed = Set<String>()
        for index in entries.indices.reversed() where !entries[index].incoming {
            let entry = entries[index], unsent = entry.delivery == .failed
            entries[index].repeated = gone.contains(entry.content) || (unsent && failed.contains(entry.content))
            if unsent { failed.insert(entry.content) } else { gone.insert(entry.content) }
        }
        return entries
    }
}

/// Every SMS the user sent that the server has not confirmed, whichever screen sent it, and the
/// one way an SMS leaves the app. It is stored with the pairing's data, so a send interrupted
/// by the app being killed comes back as a bubble to retry under its original request instead
/// of being retyped as a second SMS.
@MainActor
final class ModemDeckMessageOutbox: ObservableObject {
    @Published private(set) var messages: [ModemDeckOutgoingMessage] = []
    private let api: ModemDeckAPIClient
    private var restored = false
    private var scope = 0
    /// Called with the peer of each SMS the server confirms, so the system can
    /// offer this app for that contact.
    private let onDelivered: (String) -> Void
    var newestMessageID: () -> Int64 = { 0 }
    /// Called with the attempt of each SMS that needs nothing more: the server confirmed it, or the user
    /// deleted it or took it back to write it again.
    var onSettled: (String) -> Void = { _ in }

    init(api: ModemDeckAPIClient, onDelivered: @escaping (String) -> Void = { _ in }) {
        self.api = api
        self.onDelivered = onDelivered
        restore()
    }

    /// Reads the stored messages once per pairing.
    func restore() {
        guard !restored else { return }
        restored = true
        messages = api.cachedOutbox().map(\.afterRelaunch)
    }

    /// The pairing ended; its stored copy goes with the rest of its cached data.
    func reset() {
        scope += 1
        restored = false
        messages = []
    }

    func messages(lineID: String, peer: String) -> [ModemDeckOutgoingMessage] {
        messages.filter { $0.belongs(toLine: lineID, peer: peer) }
    }

    /// The unconfirmed message is recorded before the request starts and removed only when
    /// the server confirms it. `newest` is the newest message the user sees, which the list may not know yet.
    func deliver(
        lineID: String, to peer: String, content: String, attempt: String, after newest: Int64? = nil
    ) async throws -> ModemDeckMessage {
        restore()
        let scope = scope
        var outgoing = ModemDeckOutgoingMessage(
            id: attempt, requestID: attempt, lineID: lineID, peer: peer, content: content, state: .sending,
            mayHaveBeenSent: false, triedAt: Date(), after: max(newest ?? 0, newestMessageID())
        )
        if let known = messages.first(where: { $0.id == attempt }) {
            // A request ID stands for one exact SMS; anything else under it is a different one.
            let sameMessage = known.lineID == lineID && known.peer == peer && known.content == content
            outgoing.requestID = sameMessage ? known.requestID : ModemDeckOutgoingMessage.newAttempt()
            outgoing.mayHaveBeenSent = sameMessage && known.mayHaveBeenSent != false
            messages.removeAll { $0.id == attempt }
        }
        store(outgoing)
        do {
            let message: ModemDeckMessage
            do {
                message = try await api.sendMessage(
                    lineID: lineID, to: peer, content: content, requestID: outgoing.requestID
                )
            } catch let error as ModemDeckAPIError where error.code == "request_failed" {
                // An earlier attempt never left the server and its request stays refused, so
                // this one sends the SMS under a new request.
                outgoing.requestID = ModemDeckOutgoingMessage.newAttempt()
                outgoing.mayHaveBeenSent = false
                if scope == self.scope { store(outgoing) }
                message = try await api.sendMessage(
                    lineID: lineID, to: peer, content: content, requestID: outgoing.requestID
                )
            }
            if scope == self.scope { discard(attempt) }
            onDelivered(peer)
            return message
        } catch {
            if scope == self.scope {
                if (error as? ModemDeckAPIError)?.code == "request_indeterminate" {
                    outgoing.state = .possiblySent
                    outgoing.requestID = ModemDeckOutgoingMessage.newAttempt()
                    outgoing.mayHaveBeenSent = false
                } else if outgoing.mayHaveBeenSent == true || api.sendOutcomeUnknown(error) {
                    // Refusing this attempt says nothing about the one before it, so the request stays
                    // the same until the server says what became of it.
                    outgoing.state = .unconfirmed
                    outgoing.mayHaveBeenSent = true
                } else {
                    outgoing.state = .failed(reason: error.localizedDescription)
                    // The server answers a request it has already refused with the same refusal.
                    outgoing.requestID = ModemDeckOutgoingMessage.newAttempt()
                }
                store(outgoing)
            }
            throw error
        }
    }

    func discard(_ attempt: String) {
        remove(attempt)
        onSettled(attempt)
    }

    /// For a form that keeps the message itself.
    func remove(_ attempt: String) {
        messages.removeAll { $0.id == attempt }
        api.cacheOutbox(messages)
    }

    private func store(_ outgoing: ModemDeckOutgoingMessage) {
        if let index = messages.firstIndex(where: { $0.id == outgoing.id }) {
            messages[index] = outgoing
        } else {
            messages.append(outgoing)
        }
        api.cacheOutbox(messages)
    }
}

/// Looks for a text in every message. What was found stays until the next answer is there, so that the list does not
/// flash with every letter.
@MainActor
final class ModemDeckMessageSearch: ObservableObject {
    struct Request: Equatable {
        let text: String
        /// Empty for all lines.
        let lineID: String
    }

    @Published private(set) var found: [ModemDeckFoundMessage] = []
    @Published private(set) var searching = false
    /// There was no answer, so nobody knows what there is.
    @Published private(set) var failed = false
    /// What was found goes on, but the rest of it did not come.
    @Published private(set) var moreFailed = false
    private let api: ModemDeckAPIClient
    private var request: Request?
    /// What was found belongs to the request.
    private var answered = false
    private var nextCursor = ""
    private var loadingMore = false
    /// Counts the searches: the answer to an earlier one may come after that to a later one, and does not count any more.
    private var searches = 0
    var hasMore: Bool { !nextCursor.isEmpty }

    init(api: ModemDeckAPIClient) { self.api = api }

    /// Runs in a task that ends when something else is typed or the page goes away. Nil ends the search. If the page is
    /// only back, what was found is still there.
    func find(_ next: Request?, after pause: Duration = .milliseconds(300)) async {
        if next != request || searching || !answered { await ask(next, after: pause) }
    }

    func again() async { await ask(request, after: .zero) }

    private func ask(_ next: Request?, after pause: Duration) async {
        searches += 1
        let search = searches
        if next != request { answered = false }
        request = next
        searching = next != nil
        failed = false
        moreFailed = false
        loadingMore = false
        guard let next else {
            clear()
            return
        }
        do {
            try await Task.sleep(for: pause)
            let page = try await api.searchMessages(next.text, lineID: next.lineID)
            guard search == searches else { return }
            answered = true
            searching = false
            show(page, after: [])
        } catch {
            guard search == searches, !Task.isCancelled else { return }
            searching = false
            // What was found for the same text is still worth more than nothing.
            guard !answered else { return }
            clear()
            failed = true
        }
    }

    func more() async {
        guard let request, hasMore, !searching, !loadingMore else { return }
        let search = searches
        loadingMore = true
        moreFailed = false
        do {
            let page = try await api.searchMessages(request.text, lineID: request.lineID, cursor: nextCursor)
            guard search == searches else { return }
            loadingMore = false
            show(page, after: found)
        } catch {
            guard search == searches else { return }
            loadingMore = false
            moreFailed = true
        }
    }

    private func show(_ page: ModemDeckFoundMessagesResponse, after previous: [ModemDeckFoundMessage]) {
        found = previous + page.messages
        nextCursor = page.meta.hasMore ? page.meta.nextCursor : ""
    }

    private func clear() {
        found = []
        nextCursor = ""
    }
}

@MainActor
final class ModemDeckConversationStore: ObservableObject {
    @Published private(set) var messages: [ModemDeckMessage] = []
    /// Unconfirmed sends, shown as bubbles in the conversation until they land or are discarded.
    @Published private(set) var outbox: [ModemDeckOutgoingMessage] = []
    var entries: [ModemDeckConversationEntry] { ModemDeckConversationEntry.conversation(messages, outbox: outbox) }
    @Published private(set) var loading = false
    @Published private(set) var sending = false
    @Published private(set) var loadingOlder = false
    @Published private(set) var hasMore = false
    @Published private(set) var authoritativeLoadCompleted = false
    @Published var errorMessage = ""

    let thread: ModemDeckMessageThread
    /// The message somebody looked for and opened the conversation at.
    let openedAt: Int64?
    /// That message is not here yet, and what is cached is another part of the conversation.
    var lacksFound: Bool {
        !authoritativeLoadCompleted && openedAt.map { id in !messages.contains { $0.id == id } } ?? false
    }
    private let api: ModemDeckAPIClient
    private let messagesStore: ModemDeckMessagesStore
    private var reloadRequested = false
    private var nextCursor = ""
    private var revision = 0

    init(api: ModemDeckAPIClient, thread: ModemDeckMessageThread, messagesStore: ModemDeckMessagesStore, openedAt: Int64? = nil) {
        self.api = api
        self.thread = thread
        self.openedAt = openedAt
        self.messagesStore = messagesStore
        messages = api.cachedMessages(lineID: thread.lineId, peer: thread.peer)
        outbox = messagesStore.pendingSends.messages(lineID: thread.lineId, peer: thread.peer)
        messagesStore.pendingSends.$messages
            .map { $0.filter { $0.belongs(toLine: thread.lineId, peer: thread.peer) } }
            .assign(to: &$outbox)
    }

    func load() async {
        if loading {
            reloadRequested = true
            return
        }
        loading = true
        revision += 1
        defer { loading = false }
        repeat {
            reloadRequested = false
            let revision = revision
            do {
                // Everything shown is asked for again and replaced by the answer. Added to what is cached, it would
                // bring back what was deleted.
                let first = messages.first?.id
                let latest: (messages: [ModemDeckMessage], older: String)
                if authoritativeLoadCompleted {
                    do {
                        latest = try await self.latest(through: first, reaching: [first])
                    } catch let error as ModemDeckAPIError where error.code == "message_not_found" {
                        // What stood at the top is deleted, and with it all that was read here: it begins at its end again.
                        latest = try await self.latest(through: nil, reaching: [])
                    }
                } else {
                    latest = try await self.latest(through: openedAt, reaching: [openedAt, thread.firstUnreadMessageId])
                }
                guard revision == self.revision else {
                    reloadRequested = true
                    continue
                }
                if authoritativeLoadCompleted, hasMore, let top = latest.messages.firstIndex(where: { $0.id == first }) {
                    // An answer goes back further. What is older than the top of the page still comes when it is asked
                    // for: put there now, it would push down what somebody reads.
                    messages = Array(latest.messages[top...])
                } else {
                    messages = latest.messages
                    nextCursor = latest.older
                    hasMore = !latest.older.isEmpty
                }
                authoritativeLoadCompleted = true
                api.cacheMessages(messages, lineID: thread.lineId, peer: thread.peer)
                errorMessage = ""
            } catch {
                errorMessage = messages.isEmpty || lacksFound ? error.localizedDescription : ""
            }
        } while reloadRequested
    }

    /// The latest messages, back to the ones that have to be there, and where the older ones continue. A server up to
    /// v1.28.0 does not go back to a message at once, but page by page.
    private func latest(through message: Int64?, reaching needed: [Int64?]) async throws -> (messages: [ModemDeckMessage], older: String) {
        let needed = needed.compactMap { $0 }.filter { $0 > 0 }
        var loaded: [ModemDeckMessage] = []
        let cursor = try await modemDeckFollowPages(
            emptyCursorEnds: true,
            wantsMore: { needed.contains { id in !loaded.contains { $0.id == id } } }
        ) { cursor in
            let response = try await api.messagePage(lineID: thread.lineId, peer: thread.peer, cursor: cursor, through: message)
            loaded = cursor.isEmpty ? response.messages : merge(response.messages, with: loaded)
            return response.meta
        }
        return (merge([], with: loaded), cursor)
    }

    /// Whether a message that was notified of comes in here soon, while the page can be seen. The page loads it on its
    /// own; a notification comes from Apple, also while this server cannot be reached.
    func receives(_ messageID: String, within limit: Duration = .seconds(2), visible: () -> Bool) async -> Bool {
        let id = Int64(messageID), deadline = ContinuousClock.now + limit
        while visible() {
            if messages.contains(where: { $0.id == id }) { return true }
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    func loadOlder() async -> Int64? {
        guard !loading, !loadingOlder, !nextCursor.isEmpty else { return nil }
        loadingOlder = true
        defer { loadingOlder = false }
        let anchor = messages.first?.id
        let revision = revision
        do {
            let response = try await api.messagePage(
                lineID: thread.lineId,
                peer: thread.peer,
                cursor: nextCursor
            )
            guard revision == self.revision else { return nil }
            messages = merge(response.messages, with: messages)
            nextCursor = response.meta.hasMore ? response.meta.nextCursor : ""
            hasMore = !nextCursor.isEmpty
            api.cacheMessages(messages, lineID: thread.lineId, peer: thread.peer)
            errorMessage = ""
            return anchor
        } catch {
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func markRead(throughMessageID: Int64) async -> Bool {
        do {
            let summary = try await api.markThreadRead(
                lineID: thread.lineId,
                peer: thread.peer,
                throughMessageID: throughMessageID
            )
            messagesStore.apply(.read, to: [thread.id])
            messagesStore.apply(summary)
            errorMessage = ""
            return true
        } catch {
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func merge(
        _ olderOrExisting: [ModemDeckMessage],
        with newerOrUpdated: [ModemDeckMessage]
    ) -> [ModemDeckMessage] {
        var byID: [Int64: ModemDeckMessage] = [:]
        for message in olderOrExisting { byID[message.id] = message }
        for message in newerOrUpdated { byID[message.id] = message }
        // Each time is read once: a conversation opened far back holds thousands of messages.
        let dated: [(message: ModemDeckMessage, date: Date)] = byID.values.map { ($0, ModemDeckDateText.date($0.timestamp) ?? .distantPast) }
        return dated.sorted { $0.date == $1.date ? $0.message.id < $1.message.id : $0.date < $1.date }.map(\.message)
    }

    func send(_ content: String, attempt: String) async -> Bool {
        let normalized = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, !sending else { return false }
        sending = true
        defer { sending = false }
        do {
            let message = try await messagesStore.pendingSends.deliver(
                lineID: thread.lineId,
                to: thread.peer,
                content: normalized,
                attempt: attempt,
                after: messages.map(\.id).max()
            )
            revision += 1
            // A retry can confirm an SMS a refresh has already listed.
            messages = merge(messages, with: [message])
            api.cacheMessages(messages, lineID: thread.lineId, peer: thread.peer)
            // A confirmed send must not wait for a separate history refresh.
            Task { await messagesStore.load() }
            errorMessage = ""
            return true
        } catch {
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            // The failed bubble carries the failure and its retry; no separate banner.
            return false
        }
    }

    /// Resends a failed SMS under its original attempt, so the server deduplicates it.
    func retry(_ outgoing: ModemDeckOutgoingMessage) async -> Bool {
        await send(outgoing.content, attempt: outgoing.id)
    }

    func discard(_ outgoing: ModemDeckOutgoingMessage) {
        messagesStore.pendingSends.discard(outgoing.id)
    }
}

@MainActor
final class ModemDeckCallsStore: ObservableObject {
    @Published private(set) var calls: [ModemDeckCallRecord] = []
    @Published private(set) var recordings: [ModemDeckRecording] = []
    @Published private(set) var contacts: [ModemDeckContact] = []
    @Published private(set) var loading = false
    @Published var errorMessage = ""

    private let api: ModemDeckAPIClient
    private let contactsStore: ModemDeckContactsStore
    private(set) var lastLoadSucceeded = false
    private var reloadRequested = false
    private var revision = 0
    private var scope = 0
    private var reloadWaiters: [CheckedContinuation<Void, Never>] = []

    /// The missed calls nobody saw yet: what the badge of Calls says, and Home.
    var unseenCount: Int { calls.lazy.filter(\.unseen).count }

    init(api: ModemDeckAPIClient, contactsStore: ModemDeckContactsStore) {
        self.api = api
        self.contactsStore = contactsStore
        contactsStore.$contacts.assign(to: &$contacts)
    }

    func restore(calls: [ModemDeckCallRecord], recordings: [ModemDeckRecording]) {
        guard revision == 0 else { return }
        self.calls = calls
        self.recordings = recordings
    }

    func load() async {
        if loading {
            reloadRequested = true
            await withCheckedContinuation { reloadWaiters.append($0) }
            return
        }
        loading = true
        lastLoadSucceeded = false
        let scope = scope
        defer {
            if scope == self.scope {
                loading = false
                finishWaitingLoads()
            }
        }
        repeat {
            reloadRequested = false
            let revision = revision
            do {
                async let nextCalls = api.calls()
                async let nextRecordings = api.recordings()
                let values = try await (nextCalls, nextRecordings)
                guard scope == self.scope else { return }
                guard revision == self.revision else {
                    api.cacheCalls(calls)
                    api.cacheRecordings(recordings)
                    reloadRequested = true
                    continue
                }
                self.revision += 1
                calls = values.0
                recordings = values.1
                errorMessage = ""
                lastLoadSucceeded = true
            } catch {
                guard scope == self.scope else { return }
                lastLoadSucceeded = false
                errorMessage = calls.isEmpty && recordings.isEmpty
                    ? error.localizedDescription
                    : ""
            }
        } while reloadRequested
    }

    func apply(_ action: ModemDeckCallBatchAction, to ids: Set<String>) {
        revision += 1
        calls = calls.compactMap { call in
            guard ids.contains(call.id) else { return call }
            if action == .delete { return nil }
            return call.applying(action)
        }
        api.cacheCalls(calls)
        if action == .delete {
            recordings.removeAll { ids.contains($0.call.id) }
            api.cacheRecordings(recordings)
        }
    }

    func apply(_ action: ModemDeckRecordingBatchAction, to ids: Set<String>) {
        revision += 1
        recordings = recordings.compactMap { recording in
            guard ids.contains(recording.id) else { return recording }
            if action == .delete { return nil }
            return recording.applying(action)
        }
        api.cacheRecordings(recordings)
    }

    func mutate(_ action: ModemDeckCallBatchAction, calls: [ModemDeckCallRecord]) async throws {
        let targets = (action == .read || action == .unread) ? calls.filter(\.missed) : calls
        guard !targets.isEmpty else { return }
        let ids = Set(targets.map(\.id))
        try await api.updateCalls(action: action, ids: Array(ids))
        apply(action, to: ids)
        errorMessage = ""
    }

    func mutate(_ action: ModemDeckRecordingBatchAction, recordings: [ModemDeckRecording]) async throws {
        try await api.updateRecordings(action: action, recordings: recordings)
        apply(action, to: Set(recordings.map(\.id)))
        errorMessage = ""
    }

    private func finishWaitingLoads() {
        let waiting = reloadWaiters
        reloadWaiters.removeAll()
        waiting.forEach { $0.resume() }
    }

    func clear() {
        lastLoadSucceeded = false
        finishWaitingLoads()
        scope += 1
        revision += 1
        loading = false
        reloadRequested = false
        calls = []
        recordings = []
        errorMessage = ""
    }
}

@MainActor
final class ModemDeckContactImporter: ObservableObject {
    @Published private(set) var pendingCount = 0
    @Published private(set) var importing = false
    @Published var resultMessage = ""
    @Published var errorMessage = ""

    private var pendingContacts: [ModemDeckContactDraft] = []

    func prepare() async {
        guard !importing else { return }
        errorMessage = ""
        resultMessage = ""
        do {
            let store = CNContactStore()
            let granted = try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Bool, Error>) in
                // Contacts calls this on an arbitrary queue and the SDK block is not @Sendable.
                store.requestAccess(for: .contacts) { @Sendable granted, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: granted)
                    }
                }
            }
            guard granted else {
                throw ModemDeckAPIError.server(status: 403, code: "contacts_permission_denied")
            }
            pendingContacts = try await readContacts(from: store)
            pendingCount = pendingContacts.count
            if pendingContacts.isEmpty {
                resultMessage = ModemDeckErrorLanguage.text("没有找到含电话号码的联系人。", "No contacts with phone numbers were found.")
            }
        } catch {
            pendingContacts = []
            pendingCount = 0
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
        }
    }

    func cancelPreparedImport() {
        pendingContacts = []
        pendingCount = 0
    }

    func importPrepared(using api: ModemDeckAPIClient) async {
        guard !pendingContacts.isEmpty, !importing else { return }
        importing = true
        errorMessage = ""
        resultMessage = ""
        let contacts = pendingContacts
        pendingContacts = []
        pendingCount = 0
        defer { importing = false }

        var imported = 0
        var skipped = 0
        var failed = 0
        for contact in contacts {
            do {
                _ = try await api.createContact(contact)
                imported += 1
            } catch let error as ModemDeckAPIError where error.code == "phone_conflict" {
                skipped += 1
            } catch {
                failed += 1
            }
        }
        resultMessage = ModemDeckErrorLanguage.text(
            "已导入 \(imported) 位，跳过 \(skipped) 位，失败 \(failed) 位。",
            "Imported \(imported), skipped \(skipped), failed \(failed)."
        )
        if failed > 0 {
            errorMessage = resultMessage
        }
    }

    private func readContacts(from store: CNContactStore) async throws -> [ModemDeckContactDraft] {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<[ModemDeckContactDraft], Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let nameKeys = CNContactFormatter.descriptorForRequiredKeys(for: .fullName)
                    let request = CNContactFetchRequest(keysToFetch: [
                        CNContactIdentifierKey as CNKeyDescriptor,
                        CNContactOrganizationNameKey as CNKeyDescriptor,
                        CNContactPhoneNumbersKey as CNKeyDescriptor,
                        nameKeys
                    ])
                    request.sortOrder = .userDefault
                    request.unifyResults = true
                    let region = Locale.current.region?.identifier ?? ""
                    var drafts: [ModemDeckContactDraft] = []
                    try store.enumerateContacts(with: request) { contact, _ in
                        var seen = Set<String>()
                        let phones = contact.phoneNumbers.compactMap { value -> ModemDeckContactDraft.Phone? in
                            let number = value.value.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            let identity = ModemDeckPhoneIdentity.importKey(number)
                            guard !identity.isEmpty, seen.insert(identity).inserted else { return nil }
                            let label = value.label.map {
                                CNLabeledValue<NSString>.localizedString(forLabel: $0)
                            } ?? "phone"
                            return ModemDeckContactDraft.Phone(
                                label: String(label.prefix(64)),
                                number: number,
                                region: region.isEmpty ? nil : region,
                                primary: false
                            )
                        }
                        guard !phones.isEmpty else { return }
                        let formattedName = CNContactFormatter.string(
                            from: contact,
                            style: .fullName
                        )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let organization = contact.organizationName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let name = !formattedName.isEmpty
                            ? formattedName
                            : (!organization.isEmpty ? organization : phones[0].number)
                        let normalizedPhones = phones.enumerated().map { index, phone in
                            ModemDeckContactDraft.Phone(
                                label: phone.label,
                                number: phone.number,
                                region: phone.region,
                                primary: index == 0
                            )
                        }
                        drafts.append(ModemDeckContactDraft(
                            displayName: String(name.prefix(128)),
                            favorite: false,
                            phones: normalizedPhones
                        ))
                    }
                    continuation.resume(returning: drafts)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
