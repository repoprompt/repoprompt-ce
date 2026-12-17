import AppKit
import Combine
import Foundation
import OSLog
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptRemoteProtocol
import RepoPromptSettingsCore

/// Opt-in Iroh gateway for the Remote control surface. The gateway is
/// intentionally independent from the Unix-socket MCP server and talks to
/// typed application services through the snapshot and command boundaries.
@MainActor
final class RemoteGatewayController: NSObject, ObservableObject {
    private static let unpairLogger = Logger(subsystem: "com.pvncher.repoprompt.ce", category: "RemoteUnpair")

    @Published private(set) var isRunning = false
    @Published private(set) var pairingCode: String?
    @Published private(set) var irohDiagnostics = RemoteIrohGatewayDiagnostics()
    @Published private(set) var lastError: String?
    @Published private(set) var lastRequestAt: Date?
    @Published private(set) var lastSuccessfulRequestAt: Date?
    @Published private(set) var lastSnapshotAt: Date?
    @Published private(set) var pairingStatus: RemoteDesktopPairingStatus = .idle

    @Published private(set) var pairedDevices: [RemotePairedDevice] = []

    var isPaired: Bool {
        pairedDevices.contains { !$0.isExpired }
    }

    var phoneReadiness: RemoteIrohPhoneReadiness {
        isRunning && isPaired ? irohDiagnostics.phoneReadiness : .offline
    }

    var isPhoneConnected: Bool {
        phoneReadiness == .connected
    }

    @Published var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Self.enabledKey) }
    }

    /// Consent follows the credential across renames, never a nickname or a replacement pairing.
    @Published private var workspaceVoiceConsents: Set<Data> {
        didSet {
            defaults.set(Array(workspaceVoiceConsents), forKey: Self.workspaceVoiceConsentKey)
        }
    }

    func allowsWorkspaceVoiceDataSharing(deviceID: String) -> Bool {
        guard let fingerprint = pairingManager.credentialFingerprint(deviceID: deviceID) else { return false }
        return workspaceVoiceConsents.contains(fingerprint)
    }

    func setWorkspaceVoiceDataSharing(_ allowed: Bool, deviceID: String) {
        guard let fingerprint = pairingManager.credentialFingerprint(deviceID: deviceID) else { return }
        if allowed {
            workspaceVoiceConsents.insert(fingerprint)
        } else {
            workspaceVoiceConsents.remove(fingerprint)
            workspaceVoice.invalidateIfUnauthorized()
        }
    }

    private static let workspaceVoiceConsentKey = "RepoPrompt.remote.workspaceVoiceOpenAIDataSharing"
    private static let enabledKey = "RepoPrompt.remote.gatewayEnabled"
    private static let defaultAuthorityKey = "RepoPrompt.remote.defaultAuthority"

    /// Lightweight opt-in check that avoids instantiating Keychain or ServiceManagement
    /// state on cold launch when Remote is disabled.
    static func isEnabledInDefaults(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    private weak var windowStatesManager: WindowStatesManager?
    // Each service owns its device's staged uploads, including quota and expiry.
    private var controlServices: [String: WindowRemoteAgentControlService] = [:]
    private let workspaceVoice = RemoteWorkspaceVoiceService()
    private let workspacePresentation = RemoteWorkspacePresentationController()
    private let defaults: UserDefaults
    private let pairingManager: RemotePairingManager
    private let irohIdentityStore: RemoteIrohIdentityStore
    let availabilityController = RemoteAvailabilityController()
    private let replayBuffer = RemoteEventReplayBuffer(capacity: 512)
    private let transcriptRevisionTracker = RemoteTranscriptRevisionTracker()
    /// Changes only when the CE process restarts. Gateway stop/start preserves it.
    private let transcriptRevisionEpoch = UUID()

    private var irohGeneration: UInt64 = 0
    private var commandGeneration: UInt64 = 0
    private var isStarting = false
    private var eventPollTask: Task<Void, Never>?
    private var detachedObservationPublishTask: Task<Void, Never>?
    private var detachedSessionObservations: [ObjectIdentifier: AnyCancellable] = [:]
    private var liveStatePublisherGeneration: UInt64?
    private var needsLiveStateRepublish = false
    private var pairingExpiryTask: Task<Void, Never>?
    private var lastPublishedSnapshot: RemoteSnapshot?
    private var lastPublishedFingerprint: RemoteLiveStateFingerprint?
    #if DEBUG
        private(set) var test_snapshotBuildCount = 0
    #endif

    private lazy var requestRouter = RemoteGatewayRequestRouter(services: makeRoutingServices())
    private lazy var irohAdapter = RemoteIrohGatewayAdapter(
        router: requestRouter,
        authenticationUnavailable: { [unowned self] in pairingManager.storageError != nil },
        stateChanged: { [weak self] diagnostics in
            self?.irohDiagnostics = diagnostics
        },
        requestReceived: { [weak self] in
            self?.lastRequestAt = Date()
        },
        successfulResponseSent: { [weak self] in
            self?.lastSuccessfulRequestAt = Date()
        }
    )

    override convenience init() {
        self.init(pairingManager: RemotePairingManager(), defaults: .standard)
    }

    init(
        pairingManager: RemotePairingManager,
        defaults: UserDefaults,
        irohIdentityStore: RemoteIrohIdentityStore = RemoteIrohIdentityStore()
    ) {
        self.irohIdentityStore = irohIdentityStore
        self.pairingManager = pairingManager
        self.defaults = defaults
        isEnabled = defaults.bool(forKey: Self.enabledKey)
        if let legacy = defaults.data(forKey: Self.workspaceVoiceConsentKey) {
            workspaceVoiceConsents = [legacy]
        } else {
            workspaceVoiceConsents = Set(defaults.array(forKey: Self.workspaceVoiceConsentKey) as? [Data] ?? [])
        }
        super.init()
        refreshPairingStatus()
    }

    @discardableResult
    func configure(windowStatesManager: WindowStatesManager) -> Task<Void, Never>? {
        guard !windowStatesManager.isTerminating else { return nil }
        if self.windowStatesManager !== windowStatesManager {
            retainControlServices(for: [])
            self.windowStatesManager = windowStatesManager
        }
        guard isEnabled, !isRunning, !isStarting else { return nil }
        // A stop keeps the user's opt-in, but invalidates even a start which hasn't run yet.
        let generation = irohGeneration
        return Task { [weak self, weak windowStatesManager] in
            guard let self, let windowStatesManager, !windowStatesManager.isTerminating,
                  self.windowStatesManager === windowStatesManager, irohGeneration == generation,
                  !Task.isCancelled
            else { return }
            try? await start()
        }
    }

    private static func makePairingCode(for advertisement: some Encodable) -> String? {
        guard let data = try? JSONEncoder().encode(advertisement) else { return nil }
        let payload = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
        return "rpremote://pair?payload=\(payload)"
    }

    private func retainControlServices(for deviceIDs: Set<String>) {
        // Commands can retain a service across an await. Discard its drafts immediately.
        for id in controlServices.keys where !deviceIDs.contains(id) {
            controlServices.removeValue(forKey: id)?.clearAttachmentUploads()
        }
    }

    private func controlService(for deviceID: String) -> WindowRemoteAgentControlService? {
        if let service = controlServices[deviceID] { return service }
        guard let windowStatesManager else { return nil }
        let service = WindowRemoteAgentControlService(windowStatesManager: windowStatesManager)
        controlServices[deviceID] = service
        return service
    }

    func renameDevice(id: String, nickname: String) throws {
        try pairingManager.renameDevice(id: id, nickname: nickname)
        refreshPairingStatus()
    }

    func refreshPairingAdvertisement() {
        guard isEnabled, isRunning,
              let server = irohAdapter.currentAddress else { return }
        do {
            let advertisement = try pairingManager.issueAdvertisement(server: server)
            pairingCode = Self.makePairingCode(for: advertisement)
            refreshPairingStatus()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            SentryTelemetryBootstrap.recordRemotePairingFailure(.issueAdvertisement)
        }
    }

    func cancelPairing() {
        do {
            try pairingManager.cancelPairing()
            refreshPairingStatus()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    var defaultAuthority: RemoteAuthorityLevel {
        get {
            RemoteAuthorityLevel(
                rawValue: defaults.integer(forKey: Self.defaultAuthorityKey)
            ) ?? .observe
        }
        set {
            if newValue < defaultAuthority {
                commandGeneration &+= 1
            }
            if !RemoteAuthorizationState(defaultLevel: newValue).allows(.control) {
                retainControlServices(for: [])
                workspaceVoice.invalidate()
            }
            defaults.set(newValue.rawValue, forKey: Self.defaultAuthorityKey)
        }
    }

    var authorizationState: RemoteAuthorizationState {
        RemoteAuthorizationState(defaultLevel: defaultAuthority)
    }

    func start() async throws {
        guard isEnabled, !isRunning, !isStarting else { return }
        guard windowStatesManager?.isTerminating == false else { throw RemoteGatewayError.configurationUnavailable }

        isStarting = true
        irohGeneration &+= 1
        let generation = irohGeneration
        defer {
            if irohGeneration == generation {
                isStarting = false
            }
        }
        do {
            let identity = try irohIdentityStore.loadOrCreate()
            if identity.origin != .loaded, pairingManager.hasStoredPairing {
                try pairingManager.revokeAllDevices()
                refreshPairingStatus()
            }
            let server = try await irohAdapter.start(
                secret: identity.secret,
                desktopInstanceID: pairingManager.desktopInstanceID,
                generation: generation
            )
            guard irohGeneration == generation, isEnabled else { return }
            isRunning = true
            if let advertisement = pairingManager.restoreAdvertisement(server: server) {
                pairingCode = Self.makePairingCode(for: advertisement)
            }
            lastError = nil
            refreshPairingStatus()
            startEventPolling()
        } catch {
            guard irohGeneration == generation else { return }
            if !(error is CancellationError) {
                SentryTelemetryBootstrap.recordRemotePairingFailure(.startGateway)
            }
            stop()
            lastError = error.localizedDescription
            throw error
        }
    }

    func stop() {
        commandGeneration &+= 1
        workspaceVoice.invalidate()
        retainControlServices(for: [])
        eventPollTask?.cancel()
        eventPollTask = nil
        detachedObservationPublishTask?.cancel()
        detachedObservationPublishTask = nil
        detachedSessionObservations.removeAll()
        liveStatePublisherGeneration = nil
        needsLiveStateRepublish = false
        lastPublishedSnapshot = nil
        lastPublishedFingerprint = nil
        irohGeneration &+= 1
        isStarting = false
        irohAdapter.stop()
        pairingCode = nil
        refreshPairingStatus()
        isRunning = false
        availabilityController.releaseSleepAssertion()
    }

    func diagnostics(deviceID: String) async -> RemoteDiagnostics {
        await RemoteDiagnostics(
            gatewayState: isRunning ? "running" : "stopped",
            lastRequestAt: lastRequestAt,
            lastSuccessfulRequestAt: lastSuccessfulRequestAt,
            lastSnapshotAt: lastSnapshotAt,
            lastEventCursor: replayBuffer.latestCursor(),
            pairedDevice: pairingManager.isPaired,
            notificationRegistration: false,
            irohState: irohDiagnostics.state,
            irohEndpointID: irohDiagnostics.endpointID,
            irohPath: irohDiagnostics.peers[deviceID]?.path ?? .unknown,
            irohActivePeerCount: irohDiagnostics.peers.count,
            irohLastTransitionAt: irohDiagnostics.lastTransitionAt,
            irohLastError: irohDiagnostics.lastError
        )
    }

    func setEnabled(_ enabled: Bool) async {
        isEnabled = enabled
        if enabled {
            do { try await start() } catch { lastError = error.localizedDescription }
        } else {
            stop()
        }
    }

    @discardableResult
    func revokePairedDevice(id: String) -> RemoteGatewayRevocationResult {
        do {
            try pairingManager.revokeDevice(id: id)
            refreshPairingStatus()
            lastError = nil
            return .success
        } catch {
            refreshPairingStatus()
            lastError = error.localizedDescription
            Self.unpairLogger.error("Durable credential revocation failed")
            return .failed
        }
    }

    func resetUnreadablePairingStorage() {
        do {
            try pairingManager.resetUnreadableStorage()
            pairingCode = nil
            refreshPairingStatus()
            lastError = nil
        } catch {
            refreshPairingStatus()
            lastError = error.localizedDescription
        }
    }

    func retryPairingStorage() {
        pairingManager.retryStorageRead()
        if isRunning, let server = irohAdapter.currentAddress,
           let advertisement = pairingManager.restoreAdvertisement(server: server)
        {
            pairingCode = Self.makePairingCode(for: advertisement)
        }
        lastError = pairingManager.storageError?.localizedDescription
        refreshPairingStatus()
    }

    private func refreshPairingStatus() {
        let updated = pairingManager.status
        let devices = pairingManager.pairedDevices
        guard pairingStatus != updated || pairedDevices != devices else { return }
        if pairedDevices != devices {
            let activeIDs = Set(devices.filter { !$0.isExpired }.map(\.id))
            retainControlServices(for: activeIDs)
            if !pairedDevices.isEmpty {
                irohAdapter.retainSessions(for: activeIDs)
                workspaceVoice.invalidateIfUnauthorized()
            }
            pairedDevices = devices
        }
        if pairingManager.storageError == nil, !workspaceVoiceConsents.isEmpty {
            let current = devices.compactMap { pairingManager.credentialFingerprint(deviceID: $0.id) }
            if !workspaceVoiceConsents.isSubset(of: current) {
                workspaceVoiceConsents.formIntersection(current)
            }
        }
        pairingStatus = updated
        pairingExpiryTask?.cancel()
        pairingExpiryTask = nil
        var deadlines = devices.filter { !$0.isExpired }.map(\.expiresAt)
        switch updated {
        case let .codeReady(expiresAt):
            deadlines.append(expiresAt)
        case let .pending(_, expiresAt):
            pairingCode = nil
            deadlines.append(expiresAt)
        default:
            pairingCode = nil
        }
        guard let expiry = deadlines.min() else { return }
        pairingExpiryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow) + 0.05))
                self?.refreshPairingStatus()
            } catch {
                return
            }
        }
    }

    func publish(_ event: RemoteEvent) async -> RemoteEvent {
        await replayBuffer.append(event)
    }

    private func makeRoutingServices() -> RemoteGatewayRoutingServices {
        RemoteGatewayRoutingServices(
            authorize: { [unowned self] context in
                isEnabled && isRunning && pairingManager.isAuthorizedIroh(
                    authorizationHeader: context.authorizationHeader,
                    deviceID: context.deviceID,
                    authenticatedPeerEndpointID: context.endpointID
                )
            },
            unpair: { [unowned self] deviceID in
                revokePairedDevice(id: deviceID)
            },
            snapshot: { [unowned self] in
                await snapshot()
            },
            diagnostics: { [unowned self] deviceID in
                await diagnostics(deviceID: deviceID)
            },
            history: { [unowned self] request in
                guard let readService = makeReadService() else { return nil }
                return try await readService.history(request)
            },
            transcript: { [unowned self] request in
                guard let readService = makeReadService() else { return .unavailable }
                do {
                    let page = try await readService.transcript(
                        sessionID: request.sessionID,
                        paging: request.paging,
                        limit: request.limit,
                        includeDetails: request.includeDetails
                    )
                    return await .success(RemoteTranscriptPage(
                        sessionID: page.sessionID,
                        items: page.items,
                        nextSequenceIndex: page.nextSequenceIndex,
                        hasMore: page.hasMore,
                        eventCursor: replayBuffer.latestCursor(),
                        pagingMode: page.pagingMode,
                        olderCursor: page.olderCursor,
                        hasOlder: page.hasOlder,
                        transcriptRevision: page.transcriptRevision,
                        transcriptRevisionEpoch: transcriptRevisionEpoch,
                        chatConfiguration: page.chatConfiguration
                    ))
                } catch let error as RemoteReadServiceError {
                    switch error {
                    case .workspaceNotFound:
                        return .failed
                    case .sessionNotFound:
                        return .sessionNotFound(error.localizedDescription)
                    case .transcriptItemNotFound:
                        return .itemNotFound(error.localizedDescription)
                    case .invalidCursor:
                        return .invalidCursor(error.localizedDescription)
                    }
                } catch {
                    return .failed
                }
            },
            replay: { [unowned self] cursor in
                await replayBuffer.replay(
                    after: cursor,
                    desktopInstanceID: pairingManager.desktopInstanceID
                )
            },
            authorizationState: { [unowned self] in
                authorizationState
            },
            commandGeneration: { [unowned self] in commandGeneration },
            execute: { [unowned self] command, deviceID, authorizeDispatch in
                guard let controlService = controlService(for: deviceID) else { return .unavailable }
                do {
                    return try await .success(controlService.execute(command, authorizeDispatch: authorizeDispatch))
                } catch let error as RemoteAgentControlServiceError {
                    return .rejected(error.localizedDescription)
                } catch {
                    return .failed
                }
            },
            eventCursor: { [unowned self] in
                await replayBuffer.latestCursor()
            },
            imageAttachment: { [unowned self] request in
                guard let readService = makeReadService() else { return nil }
                return try await readService.imageAttachment(request)
            },
            pairIroh: { [unowned self] request, peerEndpointID in
                guard isEnabled, isRunning else {
                    return .failure(RemoteGatewaySecurityError.gatewayUnavailable)
                }
                do {
                    let response = try pairingManager.pairIroh(
                        request: request,
                        authenticatedPeerEndpointID: peerEndpointID,
                        serverEndpointID: irohAdapter.currentAddress?.endpointID ?? "",
                        desktop: desktopSummary
                    )
                    refreshPairingStatus()
                    pairingCode = nil
                    lastError = nil
                    return .success(response)
                } catch {
                    refreshPairingStatus()
                    return .failure(error)
                }
            },
            confirmIroh: { [unowned self] confirmation, peerEndpointID in
                guard isEnabled, isRunning else { throw RemoteGatewaySecurityError.gatewayUnavailable }
                defer { refreshPairingStatus() }
                let promoted = try pairingManager.confirmIroh(
                    confirmation,
                    authenticatedPeerEndpointID: peerEndpointID,
                    serverEndpointID: irohAdapter.currentAddress?.endpointID ?? ""
                )
                if promoted {
                    pairingCode = nil
                    lastError = nil
                }
            },
            bootstrapSnapshot: { [unowned self] deviceID in
                let result = await snapshot(bootstrap: true, deviceID: deviceID)
                lastSnapshotAt = Date()
                return result
            },
            workspaceVoiceConsent: { [unowned self] in allowsWorkspaceVoiceDataSharing(deviceID: $0) },
            workspaceVoice: { [unowned self] request, context in
                let generation = commandGeneration
                let isAuthorized: @MainActor () -> Bool = { [weak self] in
                    guard let self else { return false }
                    return commandGeneration == generation && authorizationState.allows(.control)
                        && requestRouter.isAuthorized(context)
                        && (request.action != .start || allowsWorkspaceVoiceDataSharing(deviceID: context.deviceID))
                }
                return try workspaceVoice.handle(request, peerEndpointID: context.endpointID, isAuthorized: isAuthorized) { [weak self] in
                    guard let self else { throw RemoteWorkspaceVoiceError.unavailable }
                    if voiceWindows(request.workspaceID).isEmpty {
                        try await setWorkspacePresentation(.init(workspaceID: request.workspaceID, isOpen: true), source: .voice) {
                            guard isAuthorized() else { throw RemoteWorkspaceVoiceError.unavailable }
                        }
                    }
                    return try makeWorkspaceVoiceAccess(workspaceID: request.workspaceID, deviceID: context.deviceID, isCallAuthorized: isAuthorized)
                }
            },
            workspacePresentation: { [unowned self] request, authorizeDispatch in
                try await setWorkspacePresentation(request, authorizeDispatch: authorizeDispatch)
            }
        )
    }

    private func voiceWindows(_ workspaceID: UUID) -> [WindowState] {
        guard let manager = windowStatesManager else { return [] }
        return RemoteWorkspacePresentationController.windows(showing: workspaceID, in: manager).filter {
            $0.workspaceManager.activeWorkspace?.isEphemeral == false
        }
    }

    private func setWorkspacePresentation(
        _ request: RemoteWorkspacePresentation,
        source: RemoteWorkspacePresentationController.OpenSource = .picker,
        authorizeDispatch: RemoteDispatchAuthorization
    ) async throws {
        guard let manager = windowStatesManager else { throw RemoteWorkspaceVoiceError.unavailable }
        try await workspacePresentation.set(
            request,
            source: source,
            in: manager,
            isVoiceActive: workspaceVoice.isUsingWorkspace,
            authorizeDispatch: authorizeDispatch
        )
    }

    private func makeWorkspaceVoiceAccess(
        workspaceID: UUID,
        deviceID: String,
        isCallAuthorized: @escaping @MainActor () -> Bool
    ) throws -> RemoteWorkspaceVoiceAccess {
        guard let workspace = voiceWindows(workspaceID).first?.workspaceManager.activeWorkspace else {
            throw RemoteWorkspaceVoiceError.workspaceClosed
        }
        let isAuthorized = { [weak self] in
            isCallAuthorized() && self?.voiceWindows(workspaceID).isEmpty == false
        }
        let readService = { [weak self] () throws -> WindowRemoteReadService in
            guard let self, isAuthorized() else { throw RemoteWorkspaceVoiceError.unavailable }
            return WindowRemoteReadService(
                contexts: voiceWindows(workspaceID).map { ($0.agentModeViewModel, $0.workspaceManager) },
                revisionTracker: transcriptRevisionTracker,
                workspaceScope: workspaceID
            )
        }
        let liveSessions = { [weak self] in
            self?.lastPublishedSnapshot?.sessions.filter {
                $0.isLive && UUID(uuidString: $0.workspaceID) == workspaceID
            } ?? []
        }
        return RemoteWorkspaceVoiceAccess(
            workspaceID: workspaceID,
            name: workspace.name,
            isAuthorized: isAuthorized,
            liveSessions: liveSessions,
            history: { request in
                try await readService().history(
                    request,
                    including: liveSessions().map(RemoteWorkspaceVoiceChatTools.historyEntry(for:))
                )
            },
            transcript: { sessionID, before in
                try await readService().transcript(
                    sessionID: sessionID, paging: .recentBackward(before: before),
                    limit: 12, includeDetails: false
                )
            },
            dispatch: { [weak self] request, leaseIsValid in
                guard let self, isAuthorized(), leaseIsValid(), let controlService = controlService(for: deviceID) else {
                    throw RemoteWorkspaceVoiceError.unavailable
                }
                let required = RemoteGatewayRequestRouter.requiredAuthority(for: request.operation)
                return try await controlService.dispatchWorkspaceVoiceCommand(request, workspaceID: workspaceID) {
                    try Task.checkCancellation()
                    guard isAuthorized(), leaseIsValid() else { throw RemoteWorkspaceVoiceError.unavailable }
                    guard self.authorizationState.allows(required) else {
                        throw RemoteAgentControlServiceError.commandRejected("Changing Mac-wide tools requires Danger permission on the Mac.")
                    }
                }
            },
            catalog: { [weak self] in
                guard let self, isAuthorized(), let primary = voiceWindows(workspaceID).first else {
                    throw RemoteWorkspaceVoiceError.unavailable
                }
                let windows = windowStatesManager?.allWindows.filter { !$0.isClosing && $0 !== primary } ?? []
                return await DesktopRemoteCatalogService(
                    agentModes: ([primary] + windows).map(\.agentModeViewModel)
                ).remoteCatalog()
            },
            browse: { [weak self] operation, path in
                guard let self, isAuthorized(), let window = voiceWindows(workspaceID).first else {
                    throw RemoteWorkspaceVoiceError.unavailable
                }
                return try await RemoteWorkspaceVoiceFiles(window: window, workspaceID: workspaceID).execute(operation, path: path)
            },
            canConfigureTools: { [weak self] in
                self?.authorizationState.allows(.danger) == true
            }
        )
    }

    private struct RemoteLiveStateFingerprint: Equatable {
        struct WindowFingerprint: Equatable {
            struct WorkspaceEntry: Equatable {
                let id: UUID
                let name: String
                let lastUsed: Date?
                let primaryRoot: String?
                let isEphemeral: Bool
                let activeAgentSessionIDs: [UUID]
            }

            struct SessionIndexEntry: Equatable {
                let id: UUID
                let tabID: UUID?
                let parentSessionID: UUID?
                let name: String
                let savedAt: Date
                let lastRunStateRaw: String?
                let lastRunStartedAt: Date?
                let agentKindRaw: String?
                let agentModelRaw: String?
                let agentReasoningEffortRaw: String?
                let originWorkflowID: String?
                let originWorkflowDisplayName: String?
                let worktreeCount: Int
                let mergeCount: Int
            }

            struct LiveSessionEntry: Equatable {
                let tabID: UUID
                let activeAgentSessionID: UUID?
                let runState: AgentSessionRunState
                let activeAgentRunStartedAt: Date?
                let runningStatusText: String?
                let waitingPrompt: String?
                let pendingInteraction: RemoteInteractionSummary?
                let selectedAgent: AgentProviderKind
                let selectedModelRaw: String
                let selectedReasoningEffortRaw: String?
                let selectedClaudeEffortRaw: String?
                let originWorkflowID: String?
                let originWorkflowDisplayName: String?
                let lastRunStartedAt: Date?
                let transcriptRevision: UInt64
                let pendingHandoffProviderSwitchActive: Bool
            }

            let windowID: Int
            let activeWorkspaceID: UUID?
            let sessionIndexWorkspaceID: UUID?
            let availableAgents: [AgentProviderKind]
            let availability: AgentModelCatalog.AvailabilityContext
            let codexDynamicModelIDs: [String]
            let codexToolBindingRevision: Int
            let workspaces: [WorkspaceEntry]
            let sessionIndex: [SessionIndexEntry]
            let liveSessions: [LiveSessionEntry]
        }

        struct DetachedWriterFingerprint: Equatable {
            let sessionID: UUID
            let workspaceID: UUID
            let tabID: UUID
            let runState: AgentSessionRunState
            let activeAgentRunStartedAt: Date?
            let lastActivityAt: Date
            let runningStatusText: String?
            let waitingPrompt: String?
            let pendingInteraction: RemoteInteractionSummary?
            let selectedAgent: AgentProviderKind
            let selectedModelRaw: String
            let selectedReasoningEffortRaw: String?
            let selectedClaudeEffortRaw: String?
            let transcriptRevision: UInt64
            let worktreeCount: Int
            let mergeCount: Int
        }

        let authorization: RemoteAuthorizationState
        let workflows: [AgentWorkflowDefinition]
        let featuredWorkflowIDs: [String]
        let codexDynamicStoreRevision: UInt64
        let modelRouterSettingsRevision: UInt64
        let autoEffortSettingsRevision: UInt64
        let autoWorkflowSettingsRevision: UInt64
        let windows: [WindowFingerprint]
        let detachedWriters: [DetachedWriterFingerprint]
        let hasActiveRun: Bool
    }

    private func captureLiveStateFingerprint(windows: [WindowState]) -> RemoteLiveStateFingerprint {
        var hasActiveRun = false
        let windowFingerprints: [RemoteLiveStateFingerprint.WindowFingerprint] = windows.map { window in
            let wm = window.workspaceManager
            let am = window.agentModeViewModel
            let workspaceEntries = wm.workspaces.map { ws in
                RemoteLiveStateFingerprint.WindowFingerprint.WorkspaceEntry(
                    id: ws.id,
                    name: ws.name,
                    lastUsed: ws.lastUsed,
                    primaryRoot: ws.repoPaths.first,
                    isEphemeral: ws.isEphemeral,
                    activeAgentSessionIDs: ws.composeTabs.compactMap(\.activeAgentSessionID)
                )
            }
            let indexEntries = am.sessionIndex.values
                .sorted { $0.id.uuidString < $1.id.uuidString }
                .map { entry in
                    RemoteLiveStateFingerprint.WindowFingerprint.SessionIndexEntry(
                        id: entry.id,
                        tabID: entry.tabID,
                        parentSessionID: entry.parentSessionID,
                        name: entry.name,
                        savedAt: entry.savedAt,
                        lastRunStateRaw: entry.lastRunStateRaw,
                        lastRunStartedAt: entry.lastRunStartedAt,
                        agentKindRaw: entry.agentKindRaw,
                        agentModelRaw: entry.agentModelRaw,
                        agentReasoningEffortRaw: entry.agentReasoningEffortRaw,
                        originWorkflowID: entry.originWorkflowID,
                        originWorkflowDisplayName: entry.originWorkflowDisplayName,
                        worktreeCount: entry.worktreeBindingSummaries.count,
                        mergeCount: entry.activeWorktreeMergeSummaries.count
                    )
                }
            let liveEntries = am.sessions.values
                .sorted { $0.tabID.uuidString < $1.tabID.uuidString }
                .map { session in
                    let runState = session.runState
                    if RemoteAvailabilityController.requiresSleepAssertion(AgentModeRemoteSessionQueryService.mapRunState(runState)) {
                        hasActiveRun = true
                    }
                    let rev = session.remoteTranscriptMutationRevision
                        &+ UInt64(bitPattern: Int64(session.sourceItemsRevision))
                    return RemoteLiveStateFingerprint.WindowFingerprint.LiveSessionEntry(
                        tabID: session.tabID,
                        activeAgentSessionID: session.activeAgentSessionID,
                        runState: runState,
                        activeAgentRunStartedAt: session.activeAgentRunStartedAt,
                        runningStatusText: session.runningStatusText,
                        waitingPrompt: session.waitingPrompt,
                        pendingInteraction: AgentModeRemoteSessionQueryService.pendingInteraction(for: session, mcpRuntime: am.mcpRuntime),
                        selectedAgent: session.selectedAgent,
                        selectedModelRaw: session.selectedModelRaw,
                        selectedReasoningEffortRaw: session.selectedReasoningEffortRaw,
                        selectedClaudeEffortRaw: session.selectedClaudeEffortRaw,
                        originWorkflowID: session.originWorkflowID,
                        originWorkflowDisplayName: session.originWorkflowDisplayName,
                        lastRunStartedAt: session.lastRunStartedAt,
                        transcriptRevision: rev,
                        pendingHandoffProviderSwitchActive: session.pendingHandoff.providerSwitchDelivery != nil
                    )
                }
            return RemoteLiveStateFingerprint.WindowFingerprint(
                windowID: window.windowID,
                activeWorkspaceID: wm.activeWorkspaceID,
                sessionIndexWorkspaceID: am.sessionIndexOwner?.workspaceID,
                availableAgents: am.availableAgents,
                availability: am.agentAvailabilityContext,
                codexDynamicModelIDs: am.codexDynamicModels.map(\.id),
                codexToolBindingRevision: am.providerBindingService.topLevelSettingsControlsBinding(providerID: .codex).revision,
                workspaces: workspaceEntries,
                sessionIndex: indexEntries,
                liveSessions: liveEntries
            )
        }

        let detached = RemoteDetachedCanonicalHostResolver.resolvedWriters(windows: windows)
            .sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
            .map { resolved in
                let session = resolved.session
                let runState = session.runState
                if RemoteAvailabilityController.requiresSleepAssertion(AgentModeRemoteSessionQueryService.mapRunState(runState)) {
                    hasActiveRun = true
                }
                let rev = session.remoteTranscriptMutationRevision
                    &+ UInt64(bitPattern: Int64(session.sourceItemsRevision))
                return RemoteLiveStateFingerprint.DetachedWriterFingerprint(
                    sessionID: resolved.sessionID,
                    workspaceID: resolved.workspaceID,
                    tabID: session.tabID,
                    runState: runState,
                    activeAgentRunStartedAt: session.activeAgentRunStartedAt,
                    lastActivityAt: session.lastActivityAt,
                    runningStatusText: session.runningStatusText,
                    waitingPrompt: session.waitingPrompt,
                    pendingInteraction: AgentModeRemoteSessionQueryService.pendingInteraction(for: session, mcpRuntime: resolved.host.scope.mcp),
                    selectedAgent: session.selectedAgent,
                    selectedModelRaw: session.selectedModelRaw,
                    selectedReasoningEffortRaw: session.selectedReasoningEffortRaw,
                    selectedClaudeEffortRaw: session.selectedClaudeEffortRaw,
                    transcriptRevision: rev,
                    worktreeCount: session.worktreeBindings.count,
                    mergeCount: session.worktreeMergeOperations.activeWorktreeMergeSummaries.count
                )
            }

        let workflowStore = AgentWorkflowStore.shared
        let settings = GlobalSettingsStore.shared
        return RemoteLiveStateFingerprint(
            authorization: authorizationState,
            workflows: workflowStore.allWorkflows,
            featuredWorkflowIDs: workflowStore.featuredWorkflowIDs,
            codexDynamicStoreRevision: CodexDynamicModelStore.standardCacheRevision,
            modelRouterSettingsRevision: settings.modelRouterSettingsRevision,
            autoEffortSettingsRevision: settings.autoEffortSettingsRevision,
            autoWorkflowSettingsRevision: settings.autoWorkflowSettingsRevision,
            windows: windowFingerprints,
            detachedWriters: detached,
            hasActiveRun: hasActiveRun
        )
    }

    private func startEventPolling() {
        eventPollTask?.cancel()
        eventPollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let pollIntervalNanoseconds: UInt64 = (isPhoneConnected || availabilityController.preventsIdleSleepForActiveRun || pairingCode != nil)
                    ? 1_000_000_000
                    : 3_000_000_000
                try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
                guard !Task.isCancelled else { return }
                refreshPairingStatus()
                irohAdapter.refreshLiveness()
                await publishLiveStateChanges()
            }
        }
    }

    /// The gateway publishes bounded, sanitized coarse events from the same
    /// authoritative snapshot used by GET /snapshot. This keeps the gateway
    /// independent of individual Agent Mode runners while still making live
    /// state changes observable to a reconnecting phone.
    private func publishLiveStateChanges(bypassRunningCheck: Bool = false) async {
        guard bypassRunningCheck || isRunning else { return }
        let generation = irohGeneration
        if liveStatePublisherGeneration == generation {
            needsLiveStateRepublish = true
            return
        }
        liveStatePublisherGeneration = generation
        defer {
            if liveStatePublisherGeneration == generation {
                liveStatePublisherGeneration = nil
            }
        }
        repeat {
            needsLiveStateRepublish = false
            await publishLiveStateChangesPass(bypassRunningCheck: bypassRunningCheck)
        } while generation == irohGeneration && needsLiveStateRepublish
            && (bypassRunningCheck || isRunning) && !Task.isCancelled
    }

    private func publishLiveStateChangesPass(bypassRunningCheck: Bool) async {
        guard bypassRunningCheck || isRunning else { return }
        let generation = irohGeneration
        syncDetachedSessionObservations(bypassRunningCheck: bypassRunningCheck)
        let windows = (windowStatesManager?.allWindows ?? []).filter { !$0.isClosing }
        let currentFingerprint = captureLiveStateFingerprint(windows: windows)
        if lastPublishedSnapshot != nil, lastPublishedFingerprint == currentFingerprint {
            availabilityController.update(hasActiveRun: currentFingerprint.hasActiveRun)
            return
        }
        let current = await snapshot()
        guard generation == irohGeneration, !Task.isCancelled else { return }
        availabilityController.update(snapshot: current)
        guard let previous = lastPublishedSnapshot else {
            lastPublishedSnapshot = current
            lastPublishedFingerprint = currentFingerprint
            return
        }

        var pendingEvents: [RemoteEvent] = []

        if previous.authorization != current.authorization {
            pendingEvents.append(RemoteEvent(
                desktopInstanceID: pairingManager.desktopInstanceID,
                type: .authorizationChanged,
                payload: .authorization(current.authorization)
            ))
        }

        if previous.workflowCatalog != current.workflowCatalog
            || previous.agentCatalog != current.agentCatalog
            || previous.agentCatalogMetadata != current.agentCatalogMetadata
        {
            pendingEvents.append(RemoteEvent(
                desktopInstanceID: pairingManager.desktopInstanceID,
                type: .catalogChanged,
                payload: .catalog(
                    RemoteCatalogPayload(
                        workflows: current.workflowCatalog,
                        agents: current.agentCatalog,
                        metadata: current.agentCatalogMetadata
                    )
                )
            ))
        }

        let oldWorkspaces = Dictionary(uniqueKeysWithValues: previous.workspaces.map { ($0.workspaceID, $0) })
        for workspace in current.workspaces where oldWorkspaces[workspace.workspaceID] != workspace {
            let type: RemoteEventType = workspace.isOpen ? .workspaceReady : .workspaceOpening
            pendingEvents.append(RemoteEvent(
                desktopInstanceID: pairingManager.desktopInstanceID,
                type: type,
                workspaceID: workspace.workspaceID,
                payload: .workspace(workspace)
            ))
        }

        let oldSessions = Dictionary(uniqueKeysWithValues: previous.sessions.map { ($0.sessionID, $0) })
        for session in current.sessions {
            guard let old = oldSessions[session.sessionID] else {
                pendingEvents.append(RemoteEvent(
                    desktopInstanceID: pairingManager.desktopInstanceID,
                    type: .sessionCreated,
                    workspaceID: session.workspaceID,
                    sessionID: session.sessionID,
                    payload: .session(session)
                ))
                continue
            }
            guard old != session else { continue }
            if let event = Self.transcriptRevisionEvent(
                old: old,
                current: session,
                desktopInstanceID: pairingManager.desktopInstanceID
            ) {
                pendingEvents.append(event)
            }
            guard Self.hasSessionChangeExcludingTranscriptRevision(old: old, current: session) else {
                continue
            }
            let type: RemoteEventType = if old.runState != session.runState {
                switch session.runState {
                case .working: .runStarted
                case .waitingForInput: .runWaitingForInput
                case .completed: .runCompleted
                case .failed: .runFailed
                case .cancelled: .runCancelled
                default: .sessionUpdated
                }
            } else if old.latestMeaningfulActivity != session.latestMeaningfulActivity {
                .runProgressed
            } else if old.pendingInteraction == nil, session.pendingInteraction != nil {
                .interactionCreated
            } else if old.pendingInteraction != nil, session.pendingInteraction == nil {
                .interactionResolved
            } else {
                .sessionUpdated
            }
            pendingEvents.append(RemoteEvent(
                desktopInstanceID: pairingManager.desktopInstanceID,
                type: type,
                workspaceID: session.workspaceID,
                sessionID: session.sessionID,
                payload: .session(session)
            ))
        }

        let oldAttention = Dictionary(uniqueKeysWithValues: previous.attentionItems.map { ($0.id, $0) })
        let currentAttention = Dictionary(uniqueKeysWithValues: current.attentionItems.map { ($0.id, $0) })
        for item in current.attentionItems where oldAttention[item.id] != item {
            pendingEvents.append(RemoteEvent(
                desktopInstanceID: pairingManager.desktopInstanceID,
                type: .interactionCreated,
                sessionID: item.sessionID,
                payload: .attention(item)
            ))
        }
        for id in oldAttention.keys where currentAttention[id] == nil {
            pendingEvents.append(RemoteEvent(
                desktopInstanceID: pairingManager.desktopInstanceID,
                type: .interactionResolved,
                payload: .attentionRemoved(id)
            ))
        }

        for event in RemoteEventCoalescer.coalesce(pendingEvents) {
            guard generation == irohGeneration, !Task.isCancelled else { return }
            _ = await publish(event)
        }

        guard generation == irohGeneration, !Task.isCancelled else { return }
        lastPublishedSnapshot = current
        lastPublishedFingerprint = currentFingerprint
    }

    static func transcriptRevisionEvent(
        old: RemoteSessionSummary,
        current: RemoteSessionSummary,
        desktopInstanceID: String
    ) -> RemoteEvent? {
        guard old.transcriptRevision != current.transcriptRevision,
              let revision = current.transcriptRevision
        else { return nil }
        return RemoteEvent(
            desktopInstanceID: desktopInstanceID,
            type: .transcriptItemsAppended,
            workspaceID: current.workspaceID,
            sessionID: current.sessionID,
            payload: .text(String(revision))
        )
    }

    static func hasSessionChangeExcludingTranscriptRevision(
        old: RemoteSessionSummary,
        current: RemoteSessionSummary
    ) -> Bool {
        old.sessionID != current.sessionID
            || old.workspaceID != current.workspaceID
            || old.composeTabID != current.composeTabID
            || old.parentSessionID != current.parentSessionID
            || old.sessionName != current.sessionName
            || old.workflow != current.workflow
            || old.workflowID != current.workflowID
            || old.runStartedAt != current.runStartedAt
            || old.agent != current.agent
            || old.model != current.model
            || old.reasoningEffort != current.reasoningEffort
            || old.configurationControls != current.configurationControls
            || old.runState != current.runState
            || old.lifecycleStage != current.lifecycleStage
            || old.latestMeaningfulActivity != current.latestMeaningfulActivity
            || old.pendingInteraction != current.pendingInteraction
            || old.childSessionIDs != current.childSessionIDs
            || old.worktreeSummary != current.worktreeSummary
            || old.mergeAttention != current.mergeAttention
            || old.failureSummary != current.failureSummary
            || old.lastUpdatedAt != current.lastUpdatedAt
            || old.isLive != current.isLive
    }

    private static func notificationCategory(
        old: RemoteSessionSummary,
        current: RemoteSessionSummary
    ) -> RemoteNotificationCategory? {
        if old.pendingInteraction == nil, let interaction = current.pendingInteraction {
            return interaction.kind == .approval ? .approvalRequired : .agentNeedsInput
        }
        guard old.runState != current.runState else { return nil }
        switch current.runState {
        case .completed: return .completed
        case .failed: return .failed
        default: return nil
        }
    }

    private func syncDetachedSessionObservations(bypassRunningCheck: Bool = false) {
        guard bypassRunningCheck || isRunning else {
            detachedSessionObservations.removeAll()
            return
        }
        let windows = (windowStatesManager?.allWindows ?? []).filter { !$0.isClosing }
        let detached = RemoteDetachedCanonicalHostResolver.resolvedWriters(windows: windows)
        let activeIDs = Set(detached.map { ObjectIdentifier($0.session) })
        detachedSessionObservations = detachedSessionObservations.filter { activeIDs.contains($0.key) }
        for resolved in detached {
            let session = resolved.session
            let key = ObjectIdentifier(session)
            guard detachedSessionObservations[key] == nil else { continue }
            detachedSessionObservations[key] = session.objectWillChange
                .map { _ in () }
                .merge(with: session.monitorReadinessChangePublisher)
                .sink { [weak self] _ in
                    self?.scheduleDetachedObservationPublish()
                }
        }
    }

    private func scheduleDetachedObservationPublish() {
        guard isRunning, detachedObservationPublishTask == nil else { return }
        let generation = irohGeneration
        detachedObservationPublishTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard let self, !Task.isCancelled else { return }
            detachedObservationPublishTask = nil
            guard isRunning, irohGeneration == generation else { return }
            await publishLiveStateChanges()
        }
    }

    private func makeReadService() -> WindowRemoteReadService? {
        guard let windowStatesManager else { return nil }
        let windows = windowStatesManager.allWindows.filter { !$0.isClosing }
        let contexts = windows
            .map { (agentMode: $0.agentModeViewModel, workspaceManager: $0.workspaceManager) }
        return WindowRemoteReadService(
            contexts: contexts,
            windows: windows,
            revisionTracker: transcriptRevisionTracker
        )
    }

    private var desktopSummary: RemoteDesktopSummary {
        RemoteDesktopSummary(
            instanceID: pairingManager.desktopInstanceID,
            displayName: Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "RepoPrompt CE",
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development",
            isAvailable: true,
            lastSeenAt: Date()
        )
    }

    private func snapshot(bootstrap: Bool = false, deviceID: String? = nil) async -> RemoteSnapshot {
        #if DEBUG
            test_snapshotBuildCount += 1
        #endif
        let authorization = authorizationState
        let windows = (windowStatesManager?.allWindows ?? []).filter { !$0.isClosing }
        if windows.isEmpty, !RemoteDetachedCanonicalHostResolver.hasDetachedHosts(windows: []) {
            return await RemoteSnapshot(
                desktop: desktopSummary,
                connection: irohDiagnostics.connectionSummary(deviceID: deviceID),
                authorization: authorization,
                eventCursor: replayBuffer.latestCursor(),
                transcriptRevisionEpoch: transcriptRevisionEpoch
            )
        }
        let contexts = windows.map {
            (agentMode: $0.agentModeViewModel, workspaceManager: $0.workspaceManager)
        }
        let sharedDiscoveryAgents = contexts.first?.agentMode.remoteDiscoveryAgents()
        let builder = RemoteSnapshotBuilder(
            workspaceCatalog: WorkspaceManagerRemoteCatalogService(windows: windows),
            sessionQuery: AgentModeRemoteSessionQueryService(
                contexts: contexts,
                revisionTracker: transcriptRevisionTracker,
                precomputedDiscoveryAgents: sharedDiscoveryAgents
            ),
            workflowCatalog: DesktopRemoteCatalogService(
                agentModes: contexts.map(\.agentMode),
                precomputedDiscoveryAgents: sharedDiscoveryAgents
            )
        )
        return await builder.build(
            desktop: desktopSummary,
            connection: irohDiagnostics.connectionSummary(deviceID: deviceID),
            authorization: authorization,
            eventCursor: replayBuffer.latestCursor(),
            transcriptRevisionEpoch: transcriptRevisionEpoch,
            bootstrap: bootstrap
        )
    }

    #if DEBUG
        func test_snapshot(bootstrap: Bool = false) async -> RemoteSnapshot {
            await snapshot(bootstrap: bootstrap)
        }

        func test_publishLiveStateChanges() async {
            await publishLiveStateChanges(bypassRunningCheck: true)
        }

        func test_replayEvents(after cursor: UInt64) async -> [RemoteEvent] {
            switch await replayBuffer.replay(
                after: cursor,
                desktopInstanceID: pairingManager.desktopInstanceID
            ) {
            case let .events(events): events
            case .snapshotRequired: []
            }
        }
    #endif
}

enum RemoteGatewayError: LocalizedError {
    case configurationUnavailable

    var errorDescription: String? {
        switch self {
        case .configurationUnavailable: "Remote gateway configuration is unavailable."
        }
    }
}
