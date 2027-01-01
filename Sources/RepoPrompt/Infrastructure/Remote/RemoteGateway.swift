import AppKit
import Foundation
import Observation
import OSLog
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptRemoteProtocol

/// Opt-in Iroh gateway for the Remote control surface. The gateway is
/// intentionally independent from the Unix-socket MCP server and talks to
/// typed application services through the snapshot and command boundaries.
@MainActor
@Observable
final class RemoteGatewayController: NSObject {
    private static let unpairLogger = Logger(subsystem: "com.pvncher.repoprompt.ce", category: "RemoteUnpair")

    private(set) var isRunning = false
    private(set) var pairingCode: String?
    private(set) var irohDiagnostics = RemoteIrohGatewayDiagnostics()
    private(set) var lastError: String?
    private(set) var lastRequestAt: Date?
    private(set) var lastSuccessfulRequestAt: Date?
    private(set) var lastSnapshotAt: Date?
    private(set) var pairingStatus: RemoteDesktopPairingStatus = .idle

    private(set) var pairedDevices: [RemotePairedDevice] = []

    var isPaired: Bool {
        pairedDevices.contains { !$0.isExpired }
    }

    var phoneReadiness: RemoteIrohPhoneReadiness {
        isRunning && isPaired ? irohDiagnostics.phoneReadiness : .offline
    }

    var isPhoneConnected: Bool {
        phoneReadiness == .connected
    }

    var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Self.enabledKey) }
    }

    /// Consent follows the credential across renames, never a nickname or a replacement pairing.
    private var workspaceVoiceConsents: Set<Data> {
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
            if let ownerID = UUID(uuidString: deviceID) { workspaceVoice.forgetRecovery(ownerID: ownerID) }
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

    @ObservationIgnored private weak var windowStatesManager: WindowStatesManager?
    // Each service owns its device's staged uploads, including quota and expiry.
    @ObservationIgnored private var controlServices: [String: WindowRemoteAgentControlService] = [:]
    private let workspaceVoice = RemoteWorkspaceVoiceService(recovery: .init(deletionDefaults: .standard))
    private let workspacePresentation = RemoteWorkspacePresentationController()
    private let defaults: UserDefaults
    private let pairingManager: RemotePairingManager
    private let irohIdentityStore: RemoteIrohIdentityStore
    let availabilityController = RemoteAvailabilityController()
    private let replayBuffer = RemoteEventReplayBuffer(capacity: 512)
    private let transcriptRevisionTracker = RemoteTranscriptRevisionTracker()
    /// Changes only when the CE process restarts. Gateway stop/start preserves it.
    private let transcriptRevisionEpoch = UUID()

    @ObservationIgnored private var irohGeneration: UInt64 = 0
    @ObservationIgnored private var commandGeneration: UInt64 = 0
    @ObservationIgnored private var isStarting = false
    @ObservationIgnored private var eventPollTask: Task<Void, Never>?
    @ObservationIgnored private var detachedObservationPublishTask: Task<Void, Never>?
    @ObservationIgnored private var detachedSessionObservations: [ObjectIdentifier: AgentRuntimeSubscription] = [:]
    @ObservationIgnored private var liveStatePublisherGeneration: UInt64?
    @ObservationIgnored private var baselineReaders: [CheckedContinuation<Void, Never>] = []
    /// Snapshot attempts, and the latest one that became `lastPublishedSnapshot`.
    @ObservationIgnored private var publicationPass: UInt64 = 0
    @ObservationIgnored private var committedPass: UInt64 = 0
    @ObservationIgnored private var lastOutdatedPass: UInt64?
    @ObservationIgnored private var pairingExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var lastPublishedSnapshot: RemoteSnapshot?
    @ObservationIgnored private var lastIdleInputs: IdlePollInputs?
    @ObservationIgnored private var cachedIndexedOwners: (
        generation: UInt64,
        stamps: [IndexedWindowStamp],
        owners: [UUID: IdlePollInputs.IndexedOwner]
    )?
    @ObservationIgnored private var indexedOwnersGeneration: UInt64 = 0
    @ObservationIgnored private var deferredIdleRefresh = false
    @ObservationIgnored private var detachedChangeDuringPublication = false
    #if DEBUG
        @ObservationIgnored private(set) var test_snapshotBuildCount = 0
        @ObservationIgnored private(set) var test_indexedOwnersBuildCount = 0
        @ObservationIgnored var test_beforeLiveSnapshot: (() async -> Void)?
        @ObservationIgnored var test_afterLiveSnapshot: (() -> Void)?
        @ObservationIgnored var test_baselineReaderWaiting: (() -> Void)?

        var test_hasCurrentIndexedGeneration: Bool {
            lastIdleInputs != nil && lastIdleInputs?.indexedGeneration == cachedIndexedOwners?.generation
        }
    #endif

    @ObservationIgnored private lazy var requestRouter = RemoteGatewayRequestRouter(services: makeRoutingServices())
    @ObservationIgnored private lazy var irohAdapter = RemoteIrohGatewayAdapter(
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
            access(keyPath: \.defaultAuthority)
            return RemoteAuthorityLevel(
                rawValue: defaults.integer(forKey: Self.defaultAuthorityKey)
            ) ?? .observe
        }
        set {
            let previous = defaultAuthority
            if newValue < previous {
                commandGeneration &+= 1
            }
            if !RemoteAuthorizationState(defaultLevel: newValue).allows(.control) {
                retainControlServices(for: [])
                workspaceVoice.invalidate()
            }
            guard newValue != previous else { return }
            withMutation(keyPath: \.defaultAuthority) {
                defaults.set(newValue.rawValue, forKey: Self.defaultAuthorityKey)
            }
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
        finishLivePublication()
        lastPublishedSnapshot = nil
        lastIdleInputs = nil
        cachedIndexedOwners = nil
        deferredIdleRefresh = false
        detachedChangeDuringPublication = false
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
            if let ownerID = UUID(uuidString: id) { workspaceVoice.forgetRecovery(ownerID: ownerID) }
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
                guard await refreshBeforeRemoteRead() else { return nil }
                return await snapshot()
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
                guard await refreshBeforeRemoteRead() else { return .snapshotRequired }
                return await replayBuffer.replay(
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
                guard await refreshBeforeRemoteRead() else { return nil }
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
                        && (!request.requiresVoiceConsent || allowsWorkspaceVoiceDataSharing(deviceID: context.deviceID))
                }
                return try workspaceVoice.handle(
                    request, peerEndpointID: context.endpointID, ownerID: UUID(uuidString: context.deviceID),
                    isAuthorized: isAuthorized
                ) { [weak self] authorizeCall in
                    guard let self, authorizeCall() else { throw RemoteWorkspaceVoiceError.unavailable }
                    if voiceWindows(request.workspaceID).isEmpty {
                        try await setWorkspacePresentation(.init(workspaceID: request.workspaceID, isOpen: true), source: .voice) {
                            guard authorizeCall() else { throw RemoteWorkspaceVoiceError.unavailable }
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
                        let message = request.operation == .configureTools
                            ? "Changing Mac-wide tools requires Danger permission on the Mac."
                            : "The paired device is not authorized to answer this request."
                        throw RemoteAgentControlServiceError.commandRejected(message)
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
            writer: { sessionID in
                guard isAuthorized(), case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                    workspaceID: workspaceID, sessionID: sessionID
                ), writer.isCurrent else { return nil }
                return writer
            },
            refreshedChatStates: { [weak self] ids in
                guard !ids.isEmpty, let self, isAuthorized() else { return [:] }
                let current = await snapshot(deviceID: deviceID)
                guard isAuthorized() else { return [:] }
                return current.sessions.reduce(into: [:]) { states, session in
                    if UUID(uuidString: session.workspaceID) == workspaceID, ids.contains(session.sessionID) {
                        states[session.sessionID] = session.runState
                    }
                }
            },
            canConfigureTools: { [weak self] in
                self?.authorizationState.allows(.danger) == true
            }
        )
    }

    /// While no phone is connected, only a change that can alter the sleep
    /// decision needs a new snapshot; everything else waits for the refresh that
    /// precedes a remote read. Preserve every input to run-state selection,
    /// including persisted owners. Saves advance an entry's timestamps throughout
    /// a run, so compare the window those timestamps select, not the timestamps.
    private struct IdlePollInputs: Equatable {
        struct Run: Equatable {
            let owner: ObjectIdentifier
            let sessionID: UUID?
            let canSupplyIndexedState: Bool
            let state: AgentSessionRunState
            let startedAt: Date?

            @MainActor
            init(_ session: AgentTabSession) {
                owner = ObjectIdentifier(session)
                sessionID = session.activeAgentSessionID
                // Binding and deletion can change independently of run state and index revisions.
                canSupplyIndexedState = sessionID.map {
                    AgentModeRemoteSessionQueryService.canSupplyIndexedState(session, sessionID: $0)
                } ?? false
                state = session.runState
                startedAt = session.activeAgentRunStartedAt
            }
        }

        struct Window: Equatable {
            let windowID: Int
            let workspaceID: UUID?
            let live: [UUID: Run]
        }

        struct IndexedOwner: Equatable {
            let windowID: Int
            let tabID: UUID
            let runState: RemoteRunState
        }

        let authorization: RemoteAuthorizationState
        let windows: [Window]
        let indexed: [UUID: IndexedOwner]
        let indexedGeneration: UInt64
        let detached: [UUID: Run]

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.authorization == rhs.authorization
                && lhs.windows == rhs.windows
                && lhs.detached == rhs.detached
                && (lhs.indexedGeneration == rhs.indexedGeneration || lhs.indexed == rhs.indexed)
        }

        /// A different owner may have won during the asynchronous query even if the
        /// same window won before and after it. Only cache a matching projection.
        @MainActor
        func matchesRunStates(in snapshot: RemoteSnapshot) -> Bool {
            let count = detached.keys.reduce(indexed.count) { $0 + (indexed[$1] == nil ? 1 : 0) }
            guard snapshot.sessions.count == count else { return false }
            return snapshot.sessions.allSatisfy { session in
                if let writer = detached[session.sessionID] {
                    return session.runState == AgentModeRemoteSessionQueryService.mapRunState(writer.state)
                }
                return session.runState == indexed[session.sessionID]?.runState
            }
        }
    }

    private struct IndexedWindowStamp: Equatable {
        let windowID: Int
        let workspaceID: UUID?
        let revisionScope: UUID
        let sessionIndexRevision: UInt64
        let live: [UUID: IdlePollInputs.Run]
    }

    private var mayDeferIdlePoll: Bool {
        irohDiagnostics.peers.isEmpty && pairingCode == nil
    }

    private func idlePollInputs(
        windows: [WindowState]? = nil,
        detached: [RemoteDetachedCanonicalHostResolver.ResolvedWriter]? = nil
    ) -> IdlePollInputs {
        let windows = windows ?? (windowStatesManager?.allWindows ?? []).filter { !$0.isClosing }
        let writers = detached ?? RemoteDetachedCanonicalHostResolver.resolvedWriters(windows: windows)
        var windowModels: [IdlePollInputs.Window] = []
        windowModels.reserveCapacity(windows.count)
        var windowStamps: [IndexedWindowStamp] = []
        windowStamps.reserveCapacity(windows.count)
        for window in windows {
            let agent = window.agentModeViewModel
            let workspaceID = agent.sessionIndexOwner?.workspaceID ?? window.workspaceManager.activeWorkspaceID
            let live = agent.sessions.mapValues { IdlePollInputs.Run($0) }
            windowModels.append(IdlePollInputs.Window(
                windowID: window.windowID,
                workspaceID: workspaceID,
                live: live
            ))
            windowStamps.append(IndexedWindowStamp(
                windowID: window.windowID,
                workspaceID: workspaceID,
                revisionScope: agent.sessionIndexStore.revisionScope,
                sessionIndexRevision: agent.sessionIndexStore.rawSessionIndexRevision,
                live: live
            ))
        }
        let indexed: [UUID: IdlePollInputs.IndexedOwner]
        let indexedGeneration: UInt64
        if let cached = cachedIndexedOwners, cached.stamps == windowStamps {
            indexed = cached.owners
            indexedGeneration = cached.generation
        } else {
            let rebuilt = indexedOwners(in: windows)
            indexedOwnersGeneration &+= 1
            let generation = indexedOwnersGeneration
            cachedIndexedOwners = (generation, windowStamps, rebuilt)
            #if DEBUG
                test_indexedOwnersBuildCount += 1
            #endif
            indexed = rebuilt
            indexedGeneration = generation
        }
        return IdlePollInputs(
            authorization: authorizationState,
            windows: windowModels,
            indexed: indexed,
            indexedGeneration: indexedGeneration,
            detached: Dictionary(uniqueKeysWithValues: writers.map { ($0.sessionID, IdlePollInputs.Run($0.session)) })
        )
    }

    /// Selects the same window per session as `AgentModeRemoteSessionQueryService`:
    /// the latest save or active-run start wins, and the earlier window wins a tie.
    private func indexedOwners(in windows: [WindowState]) -> [UUID: IdlePollInputs.IndexedOwner] {
        let activeWindows = windows.filter { window in
            window.agentModeViewModel.sessionIndexOwner?.workspaceID ?? window.workspaceManager.activeWorkspaceID != nil
        }
        guard !activeWindows.isEmpty else { return [:] }
        if activeWindows.count == 1, let window = activeWindows.first {
            let agent = window.agentModeViewModel
            let live = agent.sessions
            var owners: [UUID: IdlePollInputs.IndexedOwner] = [:]
            owners.reserveCapacity(agent.sessionIndex.count)
            for entry in agent.sessionIndex.values {
                let session = AgentModeRemoteSessionQueryService.matchingLiveSession(
                    entryID: entry.id,
                    tabID: entry.tabID,
                    liveByTabID: live
                )
                owners[entry.id] = IdlePollInputs.IndexedOwner(
                    windowID: window.windowID,
                    tabID: entry.tabID,
                    runState: AgentModeRemoteSessionQueryService.indexedRunState(for: entry, live: session)
                )
            }
            return owners
        }

        let estimatedCapacity = activeWindows.reduce(0) { max($0, $1.agentModeViewModel.sessionIndex.count) }
        var owners: [UUID: IdlePollInputs.IndexedOwner] = [:]
        owners.reserveCapacity(estimatedCapacity)
        var updatedAt: [UUID: Date] = [:]
        updatedAt.reserveCapacity(estimatedCapacity)
        for window in activeWindows {
            let agent = window.agentModeViewModel
            let live = agent.sessions
            for entry in agent.sessionIndex.values {
                let session = AgentModeRemoteSessionQueryService.matchingLiveSession(
                    entryID: entry.id,
                    tabID: entry.tabID,
                    liveByTabID: live
                )
                let candidate = AgentModeRemoteSessionQueryService.indexedUpdateTime(for: entry, live: session)
                if let existing = updatedAt[entry.id], existing >= candidate { continue }
                updatedAt[entry.id] = candidate
                owners[entry.id] = IdlePollInputs.IndexedOwner(
                    windowID: window.windowID,
                    tabID: entry.tabID,
                    runState: AgentModeRemoteSessionQueryService.indexedRunState(for: entry, live: session)
                )
            }
        }
        return owners
    }

    /// A peer can bootstrap or replay before the timer notices the connection.
    /// Establish a full baseline first, and include changes deferred while offline.
    private func refreshBeforeRemoteRead(bypassRunningCheck: Bool = false) async -> Bool {
        let generation = irohGeneration
        if lastPublishedSnapshot == nil || deferredIdleRefresh || detachedChangeDuringPublication {
            let pass = publicationPass
            if liveStatePublisherGeneration == generation {
                await waitForBaselinePublication()
                guard generation == irohGeneration, !Task.isCancelled, committedPass >= pass else { return false }
                // Only a change during the pass we joined can require one more capture.
                // A capture started after this read arrived always satisfies it.
                if committedPass == pass, lastOutdatedPass == pass {
                    await refreshBaseline(bypassRunningCheck: bypassRunningCheck)
                    guard committedPass > pass else { return false }
                }
            } else {
                await publishLiveStateChanges(bypassRunningCheck: bypassRunningCheck)
                guard committedPass > pass else { return false }
            }
        }
        return generation == irohGeneration && (bypassRunningCheck || isRunning)
            && !Task.isCancelled && lastPublishedSnapshot != nil
    }

    private func refreshBaseline(bypassRunningCheck: Bool) async {
        if liveStatePublisherGeneration == irohGeneration {
            await waitForBaselinePublication()
        } else {
            await publishLiveStateChanges(bypassRunningCheck: bypassRunningCheck)
        }
    }

    private func waitForBaselinePublication() async {
        await withCheckedContinuation { continuation in
            baselineReaders.append(continuation)
            #if DEBUG
                test_baselineReaderWaiting?()
            #endif
        }
    }

    private func finishLivePublication() {
        liveStatePublisherGeneration = nil
        let readers = baselineReaders
        baselineReaders.removeAll()
        for reader in readers {
            reader.resume()
        }
    }

    private func startEventPolling() {
        eventPollTask?.cancel()
        eventPollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let pollIntervalNanoseconds: UInt64 = mayDeferIdlePoll ? 3_000_000_000 : 1_000_000_000
                try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
                guard !Task.isCancelled else { return }
                refreshPairingStatus()
                irohAdapter.refreshLiveness()
                await publishLiveStateChanges(timerPoll: true)
            }
        }
    }

    /// The gateway publishes bounded, sanitized coarse events from the same
    /// authoritative snapshot used by GET /snapshot. This keeps the gateway
    /// independent of individual Agent Mode runners while still making live
    /// state changes observable to a reconnecting phone.
    private func publishLiveStateChanges(bypassRunningCheck: Bool = false, timerPoll: Bool = false) async {
        guard bypassRunningCheck || isRunning else { return }
        let generation = irohGeneration
        guard liveStatePublisherGeneration != generation else { return }
        liveStatePublisherGeneration = generation
        publicationPass &+= 1
        await publishLiveStateChangesPass(bypassRunningCheck: bypassRunningCheck, timerPoll: timerPoll)
        guard generation == irohGeneration else { return }
        if detachedChangeDuringPublication {
            detachedChangeDuringPublication = false
            lastOutdatedPass = publicationPass
            deferredIdleRefresh = true
            // Finish this pass even under continuous output. Peers that joined it can
            // request one fresh baseline. Live push uses the normal coalescing delay.
            if !mayDeferIdlePoll { scheduleDetachedObservationPublish() }
        }
        finishLivePublication()
    }

    private func publishLiveStateChangesPass(bypassRunningCheck: Bool, timerPoll: Bool) async {
        guard bypassRunningCheck || isRunning else { return }
        let generation = irohGeneration
        let windows = (windowStatesManager?.allWindows ?? []).filter { !$0.isClosing }
        let detached = RemoteDetachedCanonicalHostResolver.resolvedWriters(windows: windows)
        syncDetachedSessionObservations(detached: detached, bypassRunningCheck: bypassRunningCheck)
        let inputs = timerPoll && mayDeferIdlePoll
            ? idlePollInputs(windows: windows, detached: detached)
            : nil
        if let inputs, inputs == lastIdleInputs, let previous = lastPublishedSnapshot {
            // A live tab is not necessarily the indexed owner. Reuse the same
            // authoritative sleep decision that the preceding projection made.
            // A save can advance the generation without changing the selected owners.
            // Adopt it so subsequent polls can skip the full dictionary comparison.
            lastIdleInputs = inputs
            availabilityController.update(snapshot: previous)
            deferredIdleRefresh = true
            return
        }
        #if DEBUG
            await test_beforeLiveSnapshot?()
        #endif
        let current = await snapshot()
        #if DEBUG
            test_afterLiveSnapshot?()
        #endif
        guard generation == irohGeneration, !Task.isCancelled else { return }
        availabilityController.update(snapshot: current)
        // Building the snapshot suspends. Reuse its sleep decision only if the inputs
        // it was keyed by still held when it finished.
        let settledInputs = inputs.flatMap { captured in
            let latest = idlePollInputs()
            return captured == latest && latest.matchesRunStates(in: current) ? latest : nil
        }
        guard let previous = lastPublishedSnapshot else {
            lastPublishedSnapshot = current
            workspaceVoice.sessionsDidPublish(current.sessions)
            committedPass = publicationPass
            lastIdleInputs = settledInputs
            deferredIdleRefresh = false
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
        workspaceVoice.sessionsDidPublish(current.sessions)
        committedPass = publicationPass
        lastIdleInputs = settledInputs
        deferredIdleRefresh = false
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

    private func syncDetachedSessionObservations(
        detached: [RemoteDetachedCanonicalHostResolver.ResolvedWriter],
        bypassRunningCheck: Bool = false
    ) {
        guard bypassRunningCheck || isRunning else {
            detachedSessionObservations.removeAll()
            return
        }
        let activeIDs = Set(detached.map { ObjectIdentifier($0.session) })
        detachedSessionObservations = detachedSessionObservations.filter { activeIDs.contains($0.key) }
        for resolved in detached {
            let session = resolved.session
            let key = ObjectIdentifier(session)
            guard detachedSessionObservations[key] == nil else { continue }
            detachedSessionObservations[key] = session.observeStateAndMonitorReadinessChanges { [weak self] in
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
            await publishDetachedObservation()
        }
    }

    /// Streaming output notifies continuously. With no phone connected, leave the
    /// sleep decision to the timer tick instead of rebuilding for every notification.
    private func publishDetachedObservation(bypassRunningCheck: Bool = false) async {
        if liveStatePublisherGeneration == irohGeneration {
            detachedChangeDuringPublication = true
        } else if mayDeferIdlePoll, lastPublishedSnapshot != nil {
            deferredIdleRefresh = true
        } else {
            await publishLiveStateChanges(bypassRunningCheck: bypassRunningCheck)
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

        func test_publishLiveStateChanges(timerPoll: Bool = false) async {
            await publishLiveStateChanges(bypassRunningCheck: true, timerPoll: timerPoll)
        }

        func test_setIrohDiagnostics(_ diagnostics: RemoteIrohGatewayDiagnostics) {
            irohDiagnostics = diagnostics
        }

        func test_publishDetachedObservation() async {
            await publishDetachedObservation(bypassRunningCheck: true)
        }

        @discardableResult
        func test_refreshBeforeRemoteRead() async -> Bool {
            await refreshBeforeRemoteRead(bypassRunningCheck: true)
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
