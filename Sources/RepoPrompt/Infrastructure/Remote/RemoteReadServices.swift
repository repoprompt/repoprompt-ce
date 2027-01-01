import CryptoKit
import Darwin
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptRemoteProtocol

struct RemoteTranscriptPageRecord {
    let sessionID: UUID
    let items: [RemoteTranscriptItem]
    let nextSequenceIndex: Int?
    let hasMore: Bool
    let pagingMode: RemoteTranscriptPagingMode?
    let olderCursor: RemoteTranscriptCursor?
    let hasOlder: Bool?
    var transcriptRevision: UInt64?
    let chatConfiguration: RemoteChatConfiguration?

    init(
        sessionID: UUID,
        items: [RemoteTranscriptItem],
        nextSequenceIndex: Int? = nil,
        hasMore: Bool = false,
        pagingMode: RemoteTranscriptPagingMode? = nil,
        olderCursor: RemoteTranscriptCursor? = nil,
        hasOlder: Bool? = nil,
        transcriptRevision: UInt64? = nil,
        chatConfiguration: RemoteChatConfiguration? = nil
    ) {
        self.sessionID = sessionID
        self.items = items
        self.nextSequenceIndex = nextSequenceIndex
        self.hasMore = hasMore
        self.pagingMode = pagingMode
        self.olderCursor = olderCursor
        self.hasOlder = hasOlder
        self.transcriptRevision = transcriptRevision
        self.chatConfiguration = chatConfiguration
    }
}

enum RemoteTranscriptPageRequest: Equatable {
    case legacyForward(afterSequenceIndex: Int?)
    case recentBackward(before: RemoteTranscriptCursor?)
    case exactItem(UUID)
}

enum RemoteTranscriptCursorCodec {
    static func encode(_ cursor: RemoteTranscriptCursor) throws -> String {
        try JSONEncoder().encode(cursor)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    static func decode(_ encoded: String) throws -> RemoteTranscriptCursor {
        var base64 = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = (4 - base64.count % 4) % 4
        base64.append(String(repeating: "=", count: padding))
        guard let data = Data(base64Encoded: base64) else {
            throw RemoteReadServiceError.invalidCursor
        }
        do {
            return try JSONDecoder().decode(RemoteTranscriptCursor.self, from: data)
        } catch {
            throw RemoteReadServiceError.invalidCursor
        }
    }
}

@MainActor
protocol RemoteTranscriptReadService: AnyObject {
    func transcript(
        sessionID: UUID,
        paging: RemoteTranscriptPageRequest,
        limit: Int,
        includeDetails: Bool
    ) async throws -> RemoteTranscriptPageRecord
}

@MainActor
protocol RemoteHistoryReadService: AnyObject {
    func history(_ request: RemoteHistoryRPCRequest) async throws -> RemoteHistoryPage
}

/// Read-only adapters for the mobile conversation surfaces. They prefer the
/// authoritative live TabSession and fall back to the persisted AgentSession
/// store for closed or unloaded sessions.
@MainActor
final class WindowRemoteReadService: RemoteTranscriptReadService, RemoteHistoryReadService {
    private let contexts: [(agentMode: AgentModeViewModel, workspaceManager: WorkspaceManagerViewModel)]
    private let windows: [WindowState]?
    private let revisionTracker: RemoteTranscriptRevisionTracker?
    private let workspaceScope: UUID?
    #if DEBUG
        var test_beforePageCommit: (@MainActor () async -> Void)?
    #endif

    init(
        contexts: [(agentMode: AgentModeViewModel, workspaceManager: WorkspaceManagerViewModel)],
        windows: [WindowState]? = nil,
        revisionTracker: RemoteTranscriptRevisionTracker? = nil,
        workspaceScope: UUID? = nil
    ) {
        self.contexts = contexts
        self.windows = windows
        self.revisionTracker = revisionTracker
        self.workspaceScope = workspaceScope
    }

    func transcript(
        sessionID: UUID,
        paging: RemoteTranscriptPageRequest,
        limit: Int,
        includeDetails: Bool
    ) async throws -> RemoteTranscriptPageRecord {
        let boundedLimit = min(max(limit, 1), 200)
        let ticket = revisionTracker?.beginObservation(sessionID: sessionID)
        var ownerIsCurrent: (@MainActor () -> Bool)?
        var detachedPlacement: DetachedWorkspaceRead?
        var transcript: AgentTranscript?
        var persistedSavedAt: Date?
        var liveSnapshot: AgentSessionRuntimeStore.LiveTranscriptState?
        var liveToolResults: [UUID: String] = [:]
        var chatConfiguration: RemoteChatConfiguration?
        let includesChatConfiguration = switch paging {
        case .recentBackward(before: nil), .legacyForward(afterSequenceIndex: nil): true
        default: false
        }

        switch RemoteDetachedCanonicalHostResolver.resolveWriter(
            sessionID: sessionID,
            expectedWorkspaceID: workspaceScope,
            windows: windows
        ) {
        case .conflicting:
            throw RemoteReadServiceError.sessionNotFound
        case .absent:
            for context in contexts where workspaceScope == nil || context.workspaceManager.activeWorkspaceID == workspaceScope {
                if let liveSession = context.agentMode.sessions.values.first(where: {
                    $0.activeAgentSessionID == sessionID && matchesWorkspaceScope($0)
                }) {
                    guard !liveSession.bindingTransitionInProgress,
                          let stillOwned = Self.attachedReadCheck(for: liveSession, in: context.agentMode, sessionID: sessionID)
                    else { throw RemoteReadServiceError.sessionNotFound }
                    let workspaceID = context.workspaceManager.activeWorkspaceID
                    ownerIsCurrent = {
                        !context.workspaceManager.isPreparingForWindowClose
                            && context.workspaceManager.activeWorkspaceID == workspaceID && stillOwned()
                    }
                    let liveState = AgentSessionRuntimeStore.readLiveTranscriptState(for: liveSession)
                    transcript = liveState.transcript
                    liveSnapshot = liveState
                    liveToolResults = liveState.ephemeralToolResultPayloads
                    if includesChatConfiguration {
                        let capabilities = context.agentMode.mcpSessionSelectionCapabilities(
                            tabID: liveState.tabID, sessionID: sessionID,
                            discoveryAgents: context.agentMode.remoteDiscoveryAgents()
                        )
                        chatConfiguration = Self.chatConfiguration(
                            agent: liveState.selectedAgent.rawValue,
                            model: liveState.selectedModelRaw,
                            reasoningEffort: liveState.selectedReasoningEffortRaw,
                            capabilities: capabilities
                        )
                    }
                    break
                }
            }
        case let .found(detached):
            guard let liveState = detached.writer.readLiveTranscriptState() else {
                throw RemoteReadServiceError.sessionNotFound
            }
            let stillOwned = detached.readCheck()
            ownerIsCurrent = { [windows, workspaceScope] in
                guard stillOwned(),
                      case let .found(current) = RemoteDetachedCanonicalHostResolver.resolveWriter(
                          sessionID: sessionID, expectedWorkspaceID: workspaceScope, windows: windows
                      )
                else { return false }
                return current.writer.identity == detached.writer.identity && current.host === detached.host
            }
            transcript = liveState.transcript
            liveSnapshot = liveState
            liveToolResults = liveState.ephemeralToolResultPayloads
            if includesChatConfiguration {
                let availability = detached.host.workspaceActivation?.modelAvailability ?? .current
                let discoveryAgents = AgentModeViewModel.remoteDiscoveryAgents(
                    availability: availability,
                    codexCoordinator: detached.host.codexCoordinator
                )
                let capabilities = AgentModeViewModel.remoteSessionSelectionCapabilities(
                    for: detached.session,
                    availability: availability,
                    discoveryAgents: discoveryAgents
                )
                let rawEffort = liveState.selectedAgent.usesClaudeNativeRuntime
                    ? liveState.selectedClaudeEffortRaw
                    : liveState.selectedReasoningEffortRaw
                chatConfiguration = Self.chatConfiguration(
                    agent: liveState.selectedAgent.rawValue,
                    model: liveState.selectedModelRaw,
                    reasoningEffort: rawEffort,
                    capabilities: capabilities
                )
            }
        }

        if transcript == nil {
            persistedSearch: for context in contexts {
                for workspace in context.workspaceManager.workspaces
                    where !workspace.isEphemeral && (workspaceScope == nil || workspace.id == workspaceScope)
                {
                    try Task.checkCancellation()
                    let indexDate = context.agentMode.sessionIndex[sessionID]?.savedAt
                    guard let persisted = try? await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace),
                          persisted.id == sessionID, persisted.workspaceID == nil || persisted.workspaceID == workspace.id
                    else { continue }
                    ownerIsCurrent = {
                        guard !context.workspaceManager.isPreparingForWindowClose,
                              let current = context.workspaceManager.workspace(withID: workspace.id), !current.isEphemeral,
                              current.customStoragePath == workspace.customStoragePath,
                              current.registeredStorageRoot == workspace.registeredStorageRoot,
                              context.agentMode.sessionIndex[sessionID]?.savedAt == indexDate
                        else { return false }
                        return Self.canReadUnloadedSession(sessionID)
                    }
                    transcript = persisted.transcript ?? .empty
                    persistedSavedAt = persisted.savedAt
                    if includesChatConfiguration {
                        let selection = AgentModelCatalog.normalizePersistedSelection(
                            agentRaw: persisted.agentKind, modelRaw: persisted.agentModel
                        )
                        let capabilities = context.agentMode.mcpPersistedSessionSelectionCapabilities(
                            agentRaw: selection.agent.rawValue, modelRaw: selection.modelRaw,
                            reasoningEffortRaw: persisted.agentReasoningEffort,
                            isMutable: AgentModeRemoteSessionQueryService.isConfigurationMutable(
                                runState: AgentModeRemoteSessionQueryService.mapPersistedRunState(persisted.lastRunState)
                            ),
                            discoveryAgents: context.agentMode.remoteDiscoveryAgents()
                        )
                        chatConfiguration = Self.chatConfiguration(
                            agent: selection.agent.rawValue, model: selection.modelRaw,
                            reasoningEffort: persisted.agentReasoningEffort, capabilities: capabilities
                        )
                    }
                    break persistedSearch
                }
            }
        }

        if transcript == nil, let saved = try await detachedSavedSession(sessionID) {
            detachedPlacement = saved.workspace
            ownerIsCurrent = { Self.canReadUnloadedSession(sessionID) }
            transcript = saved.session.transcript ?? .empty
            persistedSavedAt = saved.session.savedAt
            if includesChatConfiguration {
                let selection = AgentModelCatalog.normalizePersistedSelection(
                    agentRaw: saved.session.agentKind, modelRaw: saved.session.agentModel
                )
                chatConfiguration = Self.chatConfiguration(
                    agent: selection.agent.rawValue,
                    model: selection.modelRaw,
                    reasoningEffort: saved.session.agentReasoningEffort,
                    capabilities: nil
                )
            }
        }

        try Task.checkCancellation()
        guard let transcript, let ownerIsCurrent, ownerIsCurrent() else {
            throw RemoteReadServiceError.sessionNotFound
        }

        var prepared: RemoteTranscriptRevisionTracker.Observation?
        if let revisionTracker, let ticket {
            let observation: RemoteTranscriptRevisionTracker.Observation
            if let liveSnapshot {
                observation = revisionTracker.captureLive(ticket, live: liveSnapshot)
            } else if let persistedSavedAt {
                observation = revisionTracker.capturePersisted(ticket, savedAt: persistedSavedAt, transcript: transcript)
            } else {
                throw RemoteReadServiceError.sessionNotFound
            }
            prepared = await revisionTracker.prepare([sessionID: observation])[sessionID]
        }
        try Task.checkCancellation()

        let capturedTranscript = transcript
        let capturedLiveToolResults = liveToolResults
        let capturedChatConfiguration = chatConfiguration
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return Self.page(
                sessionID: sessionID,
                rows: Self.transcriptRows(
                    transcript: capturedTranscript,
                    includeDetails: includeDetails,
                    liveToolResults: capturedLiveToolResults
                ),
                paging: paging,
                limit: boundedLimit,
                transcriptRevision: nil,
                chatConfiguration: capturedChatConfiguration
            )
        }
        var page = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        #if DEBUG
            await test_beforePageCommit?()
        #endif
        try Task.checkCancellation()
        if let detachedPlacement, await !detachedPlacement.placementIsCurrent() {
            throw RemoteReadServiceError.sessionNotFound
        }
        guard ownerIsCurrent(), AgentSessionRuntimeStore.shared.deletionStatus(sessionID) == .live else {
            throw RemoteReadServiceError.sessionNotFound
        }
        if let revisionTracker {
            guard let prepared, let revision = revisionTracker.commit(prepared) else {
                throw RemoteReadServiceError.transcriptSuperseded
            }
            page.transcriptRevision = revision
        }
        if case .exactItem = paging, page.items.isEmpty {
            throw RemoteReadServiceError.transcriptItemNotFound
        }
        return page
    }

    static func chatConfiguration(
        agent: String?, model: String?, reasoningEffort: String?,
        capabilities: AgentSessionSelectionCapabilities?
    ) -> RemoteChatConfiguration? {
        guard let agent, let model, !agent.isEmpty, !model.isEmpty else { return nil }
        return RemoteChatConfiguration(
            selection: RemoteAgentSelection(
                agentID: agent,
                modelID: capabilities?.resolvedModelRaw ?? model,
                reasoningEffort: capabilities.map(\.resolvedReasoningEffortRaw) ?? reasoningEffort
            ),
            controls: capabilities.map(AgentModeRemoteSessionQueryService.remoteConfigurationControls)
        )
    }

    private static func imageAttachments(in transcript: AgentTranscript, itemID: UUID) -> [AgentFileAttachment] {
        for turn in transcript.turns {
            if let request = turn.request, request.id == itemID {
                return request.attachments
            }
            if let activity = turn.allActivities.first(where: { $0.id == itemID }) {
                return activity.attachments
            }
        }
        return []
    }

    private struct ImageReadTarget {
        let url: URL
        var canRead: (@MainActor () async -> Bool)?
    }

    func imageAttachment(_ request: RemoteImageAttachmentRequest) async throws -> RemoteImageAttachmentChunk {
        guard request.isValid else { throw RemoteImageReadError.invalidImage }
        let target = try await imageTarget(for: request)
        let url = target.url
        let worker = Task.detached(priority: .userInitiated) {
            try Self.readImage(at: url, request: request)
        }
        let chunk = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        if let canRead = target.canRead, await !canRead() { throw RemoteImageReadError.unavailable }
        guard AgentSessionRuntimeStore.shared.deletionStatus(request.sessionID) == .live else {
            throw RemoteImageReadError.unavailable
        }
        return chunk
    }

    /// A session can leave and rejoin the same tab, or be rebound on the very
    /// same object. Validate the original claim after reads leave the main actor.
    static func attachedReadCheck(
        for live: AgentTabSession, in agentMode: AgentModeViewModel, sessionID: UUID
    ) -> (@MainActor () -> Bool)? {
        let host = agentMode.runtimeHost
        let activation = host.workspaceActivation
        let indexOwner = agentMode.sessionIndexOwner
        guard let identity = host.scope.membership(of: live)?.identity else { return nil }
        let generation = live.bindingTransitionGeneration
        return { [weak agentMode, weak live] in
            guard let live, agentMode?.runtimeHost === host, host.workspaceActivation === activation,
                  agentMode?.sessionIndexOwner == indexOwner, activation?.isCurrent != false,
                  !host.route.isClosing, !host.scope.isRetiring,
                  !live.bindingTransitionInProgress, live.bindingTransitionGeneration == generation,
                  live.activeAgentSessionID == sessionID, host.scope.holds(identity, for: live)
            else { return false }
            return host.scope.store.deletionStatus(sessionID) == .live && host.scope.permitsBinding(sessionID, on: live)
        }
    }

    static func attachedImageReadCheck(
        for live: AgentTabSession, in agentMode: AgentModeViewModel, sessionID: UUID
    ) throws -> @MainActor () -> Bool {
        guard let check = attachedReadCheck(for: live, in: agentMode, sessionID: sessionID) else {
            throw RemoteImageReadError.unavailable
        }
        return check
    }

    private func imageTarget(for request: RemoteImageAttachmentRequest) async throws -> ImageReadTarget {
        switch RemoteDetachedCanonicalHostResolver.resolveWriter(
            sessionID: request.sessionID,
            expectedWorkspaceID: workspaceScope,
            windows: windows
        ) {
        case .conflicting:
            throw RemoteImageReadError.unavailable
        case .absent:
            for context in contexts {
                guard let live = context.agentMode.sessions.values.first(where: {
                    $0.activeAgentSessionID == request.sessionID && matchesWorkspaceScope($0)
                })
                else { continue }

                guard !live.bindingTransitionInProgress else { throw RemoteImageReadError.unavailable }
                if let attachment = Self.imageAttachment(
                    in: AgentSessionRuntimeStore.readLiveTranscriptState(for: live).transcript,
                    request: request
                ) {
                    let location = context.agentMode.attachmentLocation(for: live)
                    let retainedRoot = location?.retainedRoot ?? context.workspaceManager
                        .workspace(withID: live.persistentSessionBindingIdentity?.workspaceID)
                        .flatMap { context.agentMode.sessionAttachmentsRootURL(for: $0) }
                    if let url = Self.ownedImageURL(
                        attachment: attachment,
                        sessionID: request.sessionID,
                        retainedRoot: retainedRoot,
                        workspaceDirectory: location?.workspaceDirectory
                    ) {
                        let stillOwned = try Self.attachedImageReadCheck(
                            for: live, in: context.agentMode, sessionID: request.sessionID
                        )
                        return ImageReadTarget(url: url, canRead: { stillOwned() })
                    }
                }
                if live.hasLoadedPersistedState { throw RemoteImageReadError.unavailable }
            }
        case let .found(detached):
            let live = detached.session
            guard let snapshot = detached.writer.readLiveTranscriptState() else { throw RemoteImageReadError.unavailable }
            if let attachment = Self.imageAttachment(in: snapshot.transcript, request: request) {
                guard let configuration = detached.writer.scope.attachments.configuration,
                      let location = configuration.location(live)
                else { throw RemoteImageReadError.unavailable }
                let canRead: @MainActor () async -> Bool = {
                    guard await configuration.locationIsCurrent(location, live),
                          AgentMCPCanonicalSessionResolver.isCurrentCanonicalHost(detached.writer, host: detached.host)
                    else { return false }
                    return !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: request.sessionID)
                        && !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: request.sessionID)
                }
                guard await canRead() else { throw RemoteImageReadError.unavailable }
                if let url = Self.ownedImageURL(
                    attachment: attachment,
                    sessionID: request.sessionID,
                    retainedRoot: location.retainedRoot,
                    workspaceDirectory: location.workspaceDirectory
                ) { return ImageReadTarget(url: url, canRead: canRead) }
            }
            if snapshot.hasLoadedPersistedState { throw RemoteImageReadError.unavailable }
        }

        var visited: Set<UUID> = []
        for context in contexts {
            for workspace in context.workspaceManager.workspaces
                where !workspace.isEphemeral && (workspaceScope == nil || workspace.id == workspaceScope) && visited.insert(workspace.id).inserted
            {
                try Task.checkCancellation()
                guard let saved = try? await AgentSessionDataService.shared.loadAgentSession(id: request.sessionID, for: workspace)
                else { continue }
                guard let transcript = saved.transcript,
                      let attachment = Self.imageAttachment(in: transcript, request: request),
                      let url = Self.ownedImageURL(
                          attachment: attachment, sessionID: request.sessionID,
                          retainedRoot: context.agentMode.sessionAttachmentsRootURL(for: workspace),
                          workspaceDirectory: nil
                      )
                else { throw RemoteImageReadError.unavailable }
                return ImageReadTarget(url: url)
            }
        }
        if let saved = try await detachedSavedSession(request.sessionID),
           let transcript = saved.session.transcript,
           let attachment = Self.imageAttachment(in: transcript, request: request),
           let configuration = saved.workspace.source.writer.scope.attachments.configuration,
           let location = configuration.location(saved.workspace.source.session)
        {
            let canRead: @MainActor () async -> Bool = {
                guard await configuration.locationIsCurrent(location, saved.workspace.source.session),
                      await saved.workspace.placementIsCurrent()
                else { return false }
                return Self.canReadUnloadedSession(request.sessionID)
            }
            guard await canRead() else { throw RemoteImageReadError.unavailable }
            if let url = Self.ownedImageURL(
                attachment: attachment, sessionID: request.sessionID, retainedRoot: location.retainedRoot, workspaceDirectory: nil
            ) { return ImageReadTarget(url: url, canRead: canRead) }
        }
        throw RemoteImageReadError.unavailable
    }

    static func imageAttachment(in transcript: AgentTranscript, request: RemoteImageAttachmentRequest) -> AgentFileAttachment? {
        imageAttachments(in: transcript, itemID: request.itemID)
            .prefix(RemoteAttachmentLimits.maxCount)
            .first { $0.kind == .image && $0.id == request.attachmentID }
    }

    static func ownedImageURL(
        attachment: AgentFileAttachment, sessionID: UUID, retainedRoot: URL?, workspaceDirectory: URL?
    ) -> URL? {
        guard attachment.kind == .image else { return nil }
        if let retainedRoot, let retained = AgentSessionAttachmentStore(rootURL: retainedRoot)
            .locateRetainedFile(attachmentID: attachment.id, sessionID: sessionID)
        {
            return retained
        }
        // Live uploads may still be in the app-managed import directory. A transcript's arbitrary
        // local path or URL is never used as authority to read a file.
        guard let workspaceDirectory, case let .localFile(path) = attachment.source else { return nil }
        let root = AgentAttachmentStore.managedStorageRootURL(for: workspaceDirectory)
        let candidate = URL(fileURLWithPath: path).standardizedFileURL
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard candidate.deletingLastPathComponent().path == root.path,
              UUID(uuidString: candidate.deletingPathExtension().lastPathComponent) != nil,
              let values = try? candidate.resourceValues(forKeys: keys),
              values.isRegularFile == true, values.isSymbolicLink == false,
              (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false
        else { return nil }
        return candidate
    }

    nonisolated static func readImage(at url: URL, request: RemoteImageAttachmentRequest) throws -> RemoteImageAttachmentChunk {
        try Task.checkCancellation()
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw RemoteImageReadError.unavailable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        let before = try imageRevision(descriptor)
        if request.variant == .thumbnail {
            guard let original = try handle.read(upToCount: before.size), original.count == before.size,
                  try imageRevision(descriptor) == before
            else { throw RemoteImageReadError.changed }
            guard let bytes = try AttachmentPreviewRenderer.jpegData(fromRetainedPhoto: original),
                  bytes.count <= RemoteImageAttachmentRequest.maxThumbnailBytes
            else { throw RemoteImageReadError.invalidImage }
            return RemoteImageAttachmentChunk(offset: 0, totalBytes: bytes.count, bytes: bytes)
        }

        guard request.revision == nil || request.revision == before.revision else { throw RemoteImageReadError.changed }
        guard request.offset >= 0, request.offset < before.size else { throw RemoteImageReadError.invalidImage }
        let count = min(RemoteImageAttachmentRequest.chunkBytes, before.size - request.offset)
        try handle.seek(toOffset: UInt64(request.offset))
        guard let bytes = try handle.read(upToCount: count), bytes.count == count,
              try imageRevision(descriptor) == before
        else { throw RemoteImageReadError.changed }
        return RemoteImageAttachmentChunk(offset: request.offset, totalBytes: before.size, revision: before.revision, bytes: bytes)
    }

    private nonisolated static func imageRevision(_ descriptor: Int32) throws -> (size: Int, revision: String) {
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0,
              attributes.st_mode & S_IFMT == S_IFREG,
              attributes.st_size > 0, attributes.st_size <= RemoteAttachmentLimits.maxFileBytes
        else { throw RemoteImageReadError.invalidImage }

        let metadata = "\(attributes.st_dev):\(attributes.st_ino):\(attributes.st_size):\(attributes.st_mtimespec):\(attributes.st_ctimespec)"
        let revision = Data(SHA256.hash(data: Data(metadata.utf8))).base64EncodedString()
        return (Int(attributes.st_size), revision)
    }

    private func matchesWorkspaceScope(_ session: AgentTabSession) -> Bool {
        guard let workspaceScope else { return true }
        return session.persistentSessionBindingIdentity?.workspaceID == workspaceScope
    }

    @MainActor
    private struct DetachedWorkspaceRead {
        let source: RemoteDetachedCanonicalHostResolver.ResolvedWriter
        let activation: AgentSessionHostWorkspaceActivation
        let baseline: DomainWorkspaceSnapshot
        let workspace: WorkspaceModel

        private var ownerIsCurrent: Bool {
            source.host.workspaceActivation === activation
                && AgentMCPCanonicalSessionResolver.isCurrentCanonicalHost(source.writer, host: source.host)
        }

        func placementIsCurrent() async -> Bool {
            guard ownerIsCurrent, !Task.isCancelled,
                  let current = await activation.authority.canonicalWorkspaceSnapshot(workspace.id),
                  current.health != .removed, current.hasSamePlacement(as: baseline)
            else { return false }
            return ownerIsCurrent && !Task.isCancelled
        }
    }

    private func detachedWorkspace(for source: RemoteDetachedCanonicalHostResolver.ResolvedWriter) async -> DetachedWorkspaceRead? {
        let workspaceID = source.workspaceID
        guard let activation = source.host.workspaceActivation,
              let snapshot = await activation.authority.canonicalWorkspaceSnapshot(workspaceID),
              snapshot.health != .removed,
              let workspace = try? WorkspaceModel.sessionWorkspace(from: snapshot.document),
              workspace.id == workspaceID, snapshot.document.workspaceID == workspaceID, !workspace.isEphemeral,
              source.host.workspaceActivation === activation,
              AgentMCPCanonicalSessionResolver.isCurrentCanonicalHost(source.writer, host: source.host),
              !Task.isCancelled
        else { return nil }
        return DetachedWorkspaceRead(source: source, activation: activation, baseline: snapshot, workspace: workspace)
    }

    /// The zero-window workspace history and saved chat reads share the same retained
    /// workspace owner. A newly adopted writer or conflicting saved placement wins neither route.
    private func detachedSavedSession(_ sessionID: UUID) async throws -> (session: AgentSession, workspace: DetachedWorkspaceRead)? {
        guard Self.canReadUnloadedSession(sessionID) else { return nil }
        var visited = Set(contexts.flatMap { $0.workspaceManager.workspaces.map(\.id) })
        var match: (session: AgentSession, workspace: DetachedWorkspaceRead)?
        for source in RemoteDetachedCanonicalHostResolver.resolvedWriters(windows: windows)
            where workspaceScope == nil || source.workspaceID == workspaceScope
        {
            try Task.checkCancellation()
            guard !visited.contains(source.workspaceID), let target = await detachedWorkspace(for: source) else { continue }
            visited.insert(source.workspaceID)
            guard let persisted = try? await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: target.workspace),
                  persisted.id == sessionID, persisted.workspaceID == nil || persisted.workspaceID == target.workspace.id
            else { continue }
            guard match == nil else { return nil }
            match = (persisted, target)
        }
        guard let match, await match.workspace.placementIsCurrent(), Self.canReadUnloadedSession(sessionID) else { return nil }
        return match
    }

    static func canReadUnloadedSession(_ sessionID: UUID) -> Bool {
        guard !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID),
              !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID),
              case .unavailable(.absent) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID)
        else { return false }
        return true
    }

    func history(_ request: RemoteHistoryRPCRequest) async throws -> RemoteHistoryPage {
        try await history(request, including: [])
    }

    func history(_ request: RemoteHistoryRPCRequest, including liveEntries: [RemoteHistoryEntry]) async throws -> RemoteHistoryPage {
        if let workspaceScope, request.workspaceID != workspaceScope {
            throw RemoteReadServiceError.workspaceNotFound
        }
        let workspaceID = request.workspaceID
        let candidates = contexts.flatMap(\.workspaceManager.workspaces)
        var visited: Set<UUID> = []
        var entries: [RemoteHistoryEntry] = []

        for workspace in candidates where workspaceID == nil || workspace.id == workspaceID {
            guard !workspace.isEphemeral, visited.insert(workspace.id).inserted else { continue }
            try Task.checkCancellation()
            let records: [AgentSessionMetadataRecord] = if workspaceID != nil {
                try await AgentSessionDataService.shared.indexedAgentSessionMetadataRecords(
                    for: workspace, verifyInventory: request.before == nil
                )
            } else {
                await (try? AgentSessionDataService.shared.indexedAgentSessionMetadataRecords(for: workspace)) ?? []
            }
            entries += records.map { record in
                RemoteHistoryEntry(
                    id: record.id,
                    workspaceID: (workspaceID ?? record.workspaceID ?? workspace.id).uuidString,
                    sessionName: record.name,
                    lastActivityAt: record.lastActivityAt ?? record.lastUserMessageAt ?? record.savedAt,
                    turnCount: record.transcriptProjectionCounts?.canonicalVisibleRowCount ?? record.itemCount,
                    runState: AgentModeRemoteSessionQueryService.mapPersistedRunState(record.lastRunStateRaw)
                )
            }
        }
        let detachedWriters = RemoteDetachedCanonicalHostResolver.resolvedWriters(windows: windows)
        let detachedLiveEntries: [RemoteHistoryEntry] = detachedWriters.compactMap { detached in
            if let workspaceScope, detached.workspaceID != workspaceScope { return nil }
            if let workspaceID, detached.workspaceID != workspaceID { return nil }
            guard let summary = detached.writer.readConversationTailSnapshot() else { return nil }
            return RemoteHistoryEntry(
                id: detached.sessionID,
                workspaceID: detached.workspaceID.uuidString,
                sessionName: RemoteDetachedCanonicalHostResolver.displayName(for: detached),
                lastActivityAt: max(summary.lastActivityAt, summary.activeAgentRunStartedAt ?? .distantPast),
                turnCount: summary.canonicalVisibleRowCount,
                runState: AgentModeRemoteSessionQueryService.mapRunState(summary.runState)
            )
        }
        if let workspaceID, !visited.contains(workspaceID),
           let source = detachedWriters.first(where: { $0.workspaceID == workspaceID }),
           let target = await detachedWorkspace(for: source)
        {
            let records = try await AgentSessionDataService.shared.indexedAgentSessionMetadataRecords(
                for: target.workspace, verifyInventory: request.before == nil
            )
            guard await target.placementIsCurrent() else { throw RemoteReadServiceError.workspaceNotFound }
            visited.insert(workspaceID)
            entries += records.compactMap { record in
                guard record.workspaceID == nil || record.workspaceID == workspaceID else { return nil }
                return RemoteHistoryEntry(
                    id: record.id,
                    workspaceID: workspaceID.uuidString,
                    sessionName: record.name,
                    lastActivityAt: record.lastActivityAt ?? record.lastUserMessageAt ?? record.savedAt,
                    turnCount: record.transcriptProjectionCounts?.canonicalVisibleRowCount ?? record.itemCount,
                    runState: AgentModeRemoteSessionQueryService.mapPersistedRunState(record.lastRunStateRaw)
                )
            }
        }
        if let workspaceID, !visited.contains(workspaceID) {
            throw RemoteReadServiceError.workspaceNotFound
        }
        return Self.historyPage(entries: entries + liveEntries + detachedLiveEntries, request: request)
    }

    nonisolated static func historyPage(entries: [RemoteHistoryEntry], request: RemoteHistoryRPCRequest) -> RemoteHistoryPage {
        let limit = min(max(request.limit, 1), 100)
        let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var deduplicated: [UUID: RemoteHistoryEntry] = [:]
        for entry in entries {
            if let workspaceID = request.workspaceID, UUID(uuidString: entry.workspaceID) != workspaceID { continue }
            if let query, !query.isEmpty,
               !("\(entry.sessionName) \(entry.id.uuidString)".lowercased().contains(query))
            { continue }
            if let existing = deduplicated[entry.id], existing.lastActivityAt >= entry.lastActivityAt { continue }
            deduplicated[entry.id] = entry
        }

        let sorted = deduplicated.values
            .filter { entry in request.before.map { historyCursor(for: entry) < $0 } ?? true }
            .sorted { historyCursor(for: $0) > historyCursor(for: $1) }
        let page = Array(sorted.prefix(limit))
        let hasMore = sorted.count > page.count
        return RemoteHistoryPage(
            entries: page,
            hasMore: hasMore,
            workspaceID: request.workspaceID,
            olderCursor: hasMore && request.workspaceID != nil ? page.last.map(historyCursor(for:)) : nil
        )
    }

    private nonisolated static func historyCursor(for entry: RemoteHistoryEntry) -> RemoteHistoryCursor {
        RemoteHistoryCursor(lastActivityAt: entry.lastActivityAt, sessionID: entry.id)
    }

    nonisolated static func page(
        sessionID: UUID,
        allItems: [RemoteTranscriptItem],
        paging: RemoteTranscriptPageRequest,
        limit: Int,
        transcriptRevision: UInt64? = nil,
        chatConfiguration: RemoteChatConfiguration? = nil
    ) -> RemoteTranscriptPageRecord {
        page(
            sessionID: sessionID,
            rows: allItems.map { item in TranscriptRow(cursor: cursor(for: item), render: { item }) },
            paging: paging,
            limit: limit,
            transcriptRevision: transcriptRevision,
            chatConfiguration: chatConfiguration
        )
    }

    private struct TranscriptRow {
        let cursor: RemoteTranscriptCursor
        let render: () -> RemoteTranscriptItem
    }

    private nonisolated static func page(
        sessionID: UUID,
        rows: [TranscriptRow],
        paging: RemoteTranscriptPageRequest,
        limit: Int,
        transcriptRevision: UInt64?,
        chatConfiguration: RemoteChatConfiguration?
    ) -> RemoteTranscriptPageRecord {
        switch paging {
        case let .exactItem(itemID):
            guard let row = rows.first(where: { $0.cursor.itemID == itemID }) else {
                return RemoteTranscriptPageRecord(
                    sessionID: sessionID,
                    items: [],
                    transcriptRevision: transcriptRevision
                )
            }
            return RemoteTranscriptPageRecord(
                sessionID: sessionID,
                items: [row.render()],
                transcriptRevision: transcriptRevision
            )

        case let .legacyForward(afterSequenceIndex):
            let start = afterSequenceIndex.map { index in
                rows.firstIndex(where: { $0.cursor.sequenceIndex > index }) ?? rows.count
            } ?? 0
            let end = min(start + limit, rows.count)
            let items = rows[start ..< end].map { $0.render() }
            let hasMore = end < rows.count
            return RemoteTranscriptPageRecord(
                sessionID: sessionID,
                items: items,
                nextSequenceIndex: hasMore ? items.last?.sequenceIndex : nil,
                hasMore: hasMore,
                transcriptRevision: transcriptRevision,
                chatConfiguration: chatConfiguration
            )

        case let .recentBackward(before):
            let candidates = before.map { cursor in
                rows.filter { $0.cursor < cursor }
            } ?? rows
            let pageCount = min(limit, candidates.count)
            let items = candidates.suffix(pageCount).map { $0.render() }
            let hasOlder = candidates.count > pageCount
            return RemoteTranscriptPageRecord(
                sessionID: sessionID,
                items: items,
                pagingMode: .recentBackward,
                olderCursor: hasOlder ? items.first.map(Self.cursor(for:)) : nil,
                hasOlder: hasOlder,
                transcriptRevision: transcriptRevision,
                chatConfiguration: chatConfiguration
            )
        }
    }

    nonisolated static func project(transcript: AgentTranscript, includeDetails: Bool) -> [RemoteTranscriptItem] {
        transcriptRows(transcript: transcript, includeDetails: includeDetails).map { $0.render() }
    }

    nonisolated static func projectTurn(
        _ turn: AgentTranscriptTurn,
        includeDetails: Bool,
        liveToolResults: [UUID: String] = [:]
    ) -> [RemoteTranscriptItem] {
        var rows: [TranscriptRow] = []
        appendTranscriptRows(for: turn, includeDetails: includeDetails, liveToolResults: liveToolResults, into: &rows)
        if rows.count > 1 {
            rows.sort { $0.cursor < $1.cursor }
        }
        return rows.map { $0.render() }
    }

    private nonisolated static func transcriptRows(
        transcript: AgentTranscript, includeDetails: Bool, liveToolResults: [UUID: String] = [:]
    ) -> [TranscriptRow] {
        var rows: [TranscriptRow] = []
        rows.reserveCapacity(transcript.turns.count * 2)
        for turn in transcript.turns {
            appendTranscriptRows(for: turn, includeDetails: includeDetails, liveToolResults: liveToolResults, into: &rows)
        }
        if rows.count > 1 {
            rows.sort { $0.cursor < $1.cursor }
        }
        return rows
    }

    private nonisolated static func appendTranscriptRows(
        for turn: AgentTranscriptTurn,
        includeDetails: Bool,
        liveToolResults: [UUID: String],
        into rows: inout [TranscriptRow]
    ) {
        let turnID = turn.id
        let summaryOnly = turn.retentionTier != .full
        if let request = turn.request {
            let cursor = RemoteTranscriptCursor(
                sequenceIndex: request.sequenceIndex, timestamp: request.timestamp, itemID: request.id
            )
            rows.append(TranscriptRow(cursor: cursor) {
                let displayText = AgentMCPResidentTaskEnvelope.displayText(
                    request.text, origin: request.userInputOrigin, attribution: request.crossSessionAttribution
                )
                return RemoteTranscriptItem(
                    id: request.id,
                    turnID: turnID,
                    timestamp: request.timestamp,
                    sequenceIndex: request.sequenceIndex,
                    kind: .request,
                    semanticKind: .userRequest,
                    role: "user",
                    text: sanitizeVisibleText(displayText),
                    summaryOnly: summaryOnly,
                    detailAvailable: false,
                    attachments: projectAttachments(request.attachments)
                )
            })
        }

        let activities = turn.allActivities
        let conclusionActivityID = turn.conclusionActivityID
        for activity in activities {
            let cursor = RemoteTranscriptCursor(
                sequenceIndex: activity.sequenceIndex, timestamp: activity.timestamp, itemID: activity.id
            )
            rows.append(TranscriptRow(cursor: cursor) {
                projectActivity(
                    activity, turnID: turnID, conclusionActivityID: conclusionActivityID,
                    summaryOnly: summaryOnly, includeDetails: includeDetails,
                    liveToolResult: liveToolResults[activity.id]
                )
            })
        }

        if summaryOnly,
           let summary = turn.summary,
           let text = summary.conclusionText
           ?? summary.compactConclusionText
           ?? summary.middleSummaryText
           ?? summary.requestText
        {
            let lastSequenceIndex = activities.map(\.sequenceIndex).max() ?? turn.request?.sequenceIndex ?? 0
            let cursor = RemoteTranscriptCursor(
                sequenceIndex: lastSequenceIndex + 1,
                timestamp: turn.lastActivityAt ?? turn.startedAt,
                itemID: summary.middleSummaryItemID
            )
            rows.append(TranscriptRow(cursor: cursor) {
                RemoteTranscriptItem(
                    id: cursor.itemID,
                    turnID: turnID,
                    timestamp: cursor.timestamp,
                    sequenceIndex: cursor.sequenceIndex,
                    kind: .summary,
                    semanticKind: .summary,
                    role: "summary",
                    text: sanitizeVisibleText(text),
                    summaryOnly: true,
                    detailAvailable: false
                )
            })
        }
    }

    private nonisolated static func projectActivity(
        _ activity: AgentTranscriptActivity,
        turnID: UUID,
        conclusionActivityID: UUID?,
        summaryOnly: Bool,
        includeDetails: Bool,
        liveToolResult: String?
    ) -> RemoteTranscriptItem {
        let normalizedToolName = activity.toolExecution.flatMap { normalizedToolCardName($0.toolName)?.lowercased() }
        let questionExchange = activity.toolExecution.flatMap {
            recordedQuestionExchange(for: $0, normalizedToolName: normalizedToolName)
        }
        // Desktop cards also use the session's retained result after the live transcript compacts.
        let diff = activity.toolExecution.flatMap {
            recordedDiff(
                for: $0,
                normalizedToolName: normalizedToolName,
                resultJSON: liveToolResult ?? $0.resultJSON,
                includeDetails: includeDetails
            )
        }
        let semanticKind: RemoteTranscriptSemanticKind = if questionExchange != nil {
            .question
        } else if diff != nil {
            .compactActivity
        } else {
            semanticKind(
                for: activity,
                conclusionActivityID: conclusionActivityID,
                normalizedToolName: normalizedToolName
            )
        }
        let detail = includeDetails ? remoteDetail(for: activity, questionExchange: questionExchange, diffPreview: diff?.preview) : nil
        let visibleText: String? = if let questionExchange {
            recordedQuestionPreview(questionExchange)
        } else if let execution = activity.toolExecution,
                  let summary = compactToolSummary(execution, prenormalizedName: normalizedToolName)
        {
            sanitizeText(summary, characterLimit: 512)
        } else if let summary = activity.toolExecution?.summaryText,
                  !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            sanitizeVisibleText(summary)
        } else if activity.toolExecution == nil, !activity.text.isEmpty {
            sanitizeVisibleText(activity.text)
        } else {
            nil
        }
        return RemoteTranscriptItem(
            id: activity.id,
            turnID: turnID,
            timestamp: activity.timestamp,
            sequenceIndex: activity.sequenceIndex,
            kind: semanticKind == .assistantAnswer ? .conclusion : .activity,
            semanticKind: semanticKind,
            role: activity.role.rawValue,
            text: visibleText,
            toolName: activity.toolExecution?.toolName,
            toolStatus: activity.toolExecution.map {
                $0.toolIsError == true ? AgentTranscriptToolStatus.failed.rawValue : $0.status.rawValue
            },
            summaryOnly: summaryOnly || activity.toolExecution?.summaryOnly == true,
            detailAvailable: hasDetail(for: activity),
            detailText: questionExchange == nil && diff == nil ? detail.map(renderDetail) : nil,
            detail: detail,
            attachments: projectAttachments(activity.attachments),
            diffSummary: diff?.summary
        )
    }

    private nonisolated static func isAskUserTool(normalizedLowercasedName: String?) -> Bool {
        let legacyPrefix = "mcp__repoprompt__"
        guard var normalized = normalizedLowercasedName else { return false }
        if normalized.hasPrefix(legacyPrefix) {
            normalized.removeFirst(legacyPrefix.count)
        }
        return switch normalized {
        case "ask_user", "ask_user_question", "askuserquestion": true
        default: false
        }
    }

    private nonisolated static func recordedQuestionExchange(
        for execution: AgentTranscriptToolExecution,
        normalizedToolName: String?
    ) -> RemoteRecordedQuestionExchange? {
        // Provider input can include secret fields. Only project the transcript's ask_user record.
        guard isAskUserTool(normalizedLowercasedName: normalizedToolName),
              let resultJSON = execution.resultJSON,
              let exchange = AgentAskUserTranscriptExchange.decode(
                  argsJSON: execution.argsJSON, resultJSON: resultJSON
              )
        else { return nil }

        let questions = exchange.questions.map { question in
            let answer = exchange.answers[question.id]
            let skipped = exchange.skipped || answer?.skipped == true
            return RemoteRecordedQuestionExchange.Question(
                header: question.header.map { sanitizeText($0, characterLimit: 120) },
                prompt: sanitizeText(question.question, characterLimit: 1200),
                answer: skipped ? nil : answer?.text.map { sanitizeText($0, characterLimit: 1200) },
                skipped: skipped
            )
        }
        let outcome: RemoteRecordedQuestionExchange.Outcome
        if exchange.timedOut {
            outcome = .timedOut
        } else if questions.allSatisfy(\.skipped) {
            outcome = .skipped
        } else {
            guard questions.contains(where: { $0.answer != nil || $0.skipped }) else { return nil }
            outcome = .answered
        }
        return RemoteRecordedQuestionExchange(
            title: exchange.title.map { sanitizeText($0, characterLimit: 240) },
            questions: questions,
            outcome: outcome
        )
    }

    private nonisolated static func recordedQuestionPreview(_ exchange: RemoteRecordedQuestionExchange) -> String {
        switch exchange.outcome {
        case .skipped: return "Skipped"
        case .timedOut: return "Timed out"
        case .answered:
            let previews = exchange.questions.enumerated().compactMap { index, question -> String? in
                guard let answer = question.skipped ? "Skipped" : question.answer else { return nil }
                let preview = answer.split(whereSeparator: \.isNewline).joined(separator: " ")
                let label = question.header ?? (exchange.questions.count > 1 ? "Q\(index + 1)" : nil)
                return label.map { "\($0): \(preview)" } ?? preview
            }
            return sanitizeText(previews.joined(separator: " · "), characterLimit: 240)
        }
    }

    private nonisolated static func recordedQuestionDetails(_ exchange: RemoteRecordedQuestionExchange) -> String {
        var sections = [exchange.title].compactMap(\.self)
        sections += exchange.questions.enumerated().map { index, question in
            let answer = if question.skipped {
                "Skipped"
            } else if let answer = question.answer {
                answer
            } else {
                exchange.outcome == .timedOut ? "Timed out" : "No answer recorded"
            }
            let prompt = sanitizeText(question.prompt, characterLimit: 320)
            let response = sanitizeText(answer, characterLimit: 320)
            return "Question \(index + 1)\n\(prompt)\nAnswer\n\(response)"
        }
        return sanitizeDetailText(sections.joined(separator: "\n\n"))
    }

    private typealias RecordedDiff = (summary: RemoteTranscriptDiffSummary, preview: RemoteTranscriptDiffPreview?)
    private nonisolated static let diffPreviewFileLimit = 12

    private nonisolated static func recordedDiff(
        for execution: AgentTranscriptToolExecution,
        normalizedToolName: String?,
        resultJSON: String?,
        includeDetails: Bool
    ) -> RecordedDiff? {
        guard execution.status != .failed, execution.toolIsError != true,
              let name = normalizedToolName?.components(separatedBy: "__").last,
              name == "git" || name == "apply_edits",
              let resultJSON = sizeLimitedToolPayload(resultJSON)
        else { return nil }

        switch name {
        case "apply_edits":
            return recordedEditDiff(for: execution, resultJSON: resultJSON, includeDetails: includeDetails)
        case "git":
            guard let result = ToolJSON.decodeResult(ToolResultDTOs.GitToolReplyDTO.self, from: resultJSON),
                  result.op == "diff", result.error == nil
            else { return nil }
            return recordedGitDiff(result, includeDetails: includeDetails)
        default:
            return nil
        }
    }

    private nonisolated static func recordedEditDiff(
        for execution: AgentTranscriptToolExecution, resultJSON: String?, includeDetails: Bool
    ) -> RecordedDiff? {
        guard let edit = ToolJSON.decodeResult(ToolResultDTOs.EditSummary.self, from: resultJSON),
              let patch = edit.displayUnifiedDiff
        else { return nil }
        let args = ToolJSON.decodeArgs(ToolArgsDTOs.ApplyEditsArgs.self, from: sizeLimitedToolPayload(execution.argsJSON))
        let path = (args?.path ?? execution.keyPaths.first).map(diffDisplayPath)
        let summary = RemoteTranscriptDiffSummary(
            fileCount: 1, singleFilePath: path, additions: edit.addedLines, deletions: edit.deletedLines
        )
        let preview = includeDetails ? boundedDiffPreview([
            .init(path: path ?? "Diff", additions: edit.addedLines, deletions: edit.deletedLines, patch: patch)
        ], isTruncated: false) : nil
        return (summary, preview)
    }

    private nonisolated static func recordedGitDiff(
        _ result: ToolResultDTOs.GitToolReplyDTO, includeDetails: Bool
    ) -> RecordedDiff? {
        let repoDiffs = result.repos?.compactMap { repo in repo.diff.map { (repo.repoName, $0) } } ?? []
        let diffs = result.diff.map { [(nil as String?, $0)] } ?? repoDiffs
        let totals = result.aggregate?.totals ?? result.diff?.totals
        guard let fileCount = totals?.files ?? result.summary?.files else { return nil }
        let recordedFileCount = diffs.reduce(0) { $0 + ($1.1.files?.count ?? 0) }
        let isTruncated = recordedFileCount > diffPreviewFileLimit || diffs.contains { $0.1.truncated == true }
        let files = diffs.lazy.flatMap { repoName, diff in
            (diff.files ?? []).lazy.map { file in (repoName, file) }
        }
        let summary = RemoteTranscriptDiffSummary(
            fileCount: fileCount,
            singleFilePath: fileCount == 1 ? files.first.map { diffDisplayPath($0.1.path) } : nil,
            additions: totals?.insertions ?? result.summary?.insertions,
            deletions: totals?.deletions ?? result.summary?.deletions,
            isTruncated: isTruncated
        )
        let preview = includeDetails ? boundedDiffPreview(files.prefix(diffPreviewFileLimit).map { repoName, file in
            let path = diffDisplayPath(file.path)
            return .init(
                path: repoName.map { sanitizeText($0, characterLimit: 120) + "/" + path } ?? path,
                additions: file.insertions,
                deletions: file.deletions,
                patch: file.hunks?.map { "\($0.header)\n\($0.patch)" }.joined(separator: "\n")
            )
        }, isTruncated: isTruncated) : nil
        return (summary, preview)
    }

    private nonisolated static func diffDisplayPath(_ path: String) -> String {
        let displayPath = path.hasPrefix("/") ? (path as NSString).lastPathComponent : path
        return sanitizeText(displayPath, characterLimit: 240)
    }

    private nonisolated static func boundedDiffPreview(
        _ files: [RemoteTranscriptDiffPreview.File], isTruncated: Bool
    ) -> RemoteTranscriptDiffPreview {
        var remainingBytes = 12000
        var isTruncated = isTruncated
        let boundedFiles = files.map { file in
            guard let patch = file.patch, !patch.isEmpty else { return file }
            let lines = patch.split(separator: "\n", maxSplits: 400, omittingEmptySubsequences: false)
            var redactedLines: [String] = []
            for line in lines.prefix(400) {
                guard line.utf8.prefix(remainingBytes + 1).count <= remainingBytes else { break }
                let redacted = sanitizeText(String(line), characterLimit: 12000)
                let size = redacted.utf8.count + 1
                guard size <= remainingBytes else { break }
                remainingBytes -= size
                redactedLines.append(redacted)
            }
            if redactedLines.count < lines.count { isTruncated = true }
            return RemoteTranscriptDiffPreview.File(
                path: file.path, additions: file.additions, deletions: file.deletions,
                patch: redactedLines.isEmpty ? nil : redactedLines.joined(separator: "\n")
            )
        }
        return RemoteTranscriptDiffPreview(files: boundedFiles, isTruncated: isTruncated)
    }

    nonisolated static func compactToolSummary(_ execution: AgentTranscriptToolExecution) -> String? {
        compactToolSummary(
            execution,
            prenormalizedName: normalizedToolCardName(execution.toolName)?.lowercased()
        )
    }

    private nonisolated static func compactToolSummary(
        _ execution: AgentTranscriptToolExecution,
        prenormalizedName: String?
    ) -> String? {
        guard let name = prenormalizedName else { return nil }
        if name == "git" || name.hasSuffix("__git") {
            guard execution.summaryOnly else { return nil }
            let result = ToolJSON.structuredResultObject(from: boundedToolPayload(execution.resultJSON))
            return result.flatMap { AgentToolCardRenderSummary(summaryOnlyObject: $0)?.inlineSummaryText }
        }
        if name == "bash" {
            let exitCode = execution.exitCode ?? BashToolResultParser.parse(
                raw: boundedToolPayload(execution.resultJSON), argsJSON: nil
            ).exitCode
            return exitCode.map { "Shell command • Exit \($0)" } ?? "Shell command"
        }
        guard [
            "read",
            "read_file",
            "file_search",
            "grep",
            "glob",
            "list_files",
            "apply_edits",
            "apply_patch",
            "edit",
            "edit_file",
            "write_file"
        ].contains(name)
        else { return nil }

        // Large payloads still have their original summary and expandable, size-limited detail.
        let args = boundedToolPayload(execution.argsJSON)
        let rawResult = boundedToolPayload(execution.resultJSON)
        var subject = ToolCardRouter.callSubtitle(for: name, argsJSON: args) ?? execution.keyPaths.first
        var outcome: String?
        switch name {
        case "read", "read_file":
            if let read = ToolJSON.decodeResult(ToolResultDTOs.ReadFileReply.self, from: rawResult) {
                subject = read.displayPath ?? subject
                if read.firstLine > 0, read.lastLine >= read.firstLine {
                    outcome = read.firstLine == read.lastLine ? "Line \(read.firstLine)" : "Lines \(read.firstLine)–\(read.lastLine)"
                }
            }
        case "file_search", "grep", "glob", "list_files":
            if subject == nil {
                let arguments = ToolJSON.rawObject(from: args)
                subject = (arguments?["pattern"] ?? arguments?["query"]) as? String
            }
            let result = ToolJSON.structuredResultObject(from: rawResult)
            if let count = result?["total_matches"] as? Int {
                outcome = "\(count) \(count == 1 ? "match" : "matches")"
            }
        default:
            let result = ToolJSON.structuredResultObject(from: rawResult)
            if let patch = ToolJSON.decodeResult(ToolResultDTOs.ApplyPatchSummary.self, from: rawResult) {
                let paths = patch.changes.map(\.path)
                if let first = paths.first {
                    let count = max(paths.count, patch.changeCount)
                    subject = count == 1 ? first : "\(first) (+\(count - 1) more)"
                }
                if patch.summaryOnly != true {
                    outcome = diffLineSummary(patch.changes.map(\.diff))
                }
            } else if let added = result?["added_lines"] as? Int, let deleted = result?["deleted_lines"] as? Int {
                outcome = "+\(added) −\(deleted) lines"
            } else if let total = result?["total_lines_changed"] as? Int {
                outcome = "\(total) \(total == 1 ? "line" : "lines") changed"
            }
        }
        let summary = [subject, outcome].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " • ")
        return summary.isEmpty ? nil : summary
    }

    private nonisolated static let maxToolPayloadBytes = 65536

    /// Reject oversized JSON before decoding; clipping it would produce an invalid payload.
    private nonisolated static func sizeLimitedToolPayload(_ raw: String?) -> String? {
        guard let raw, raw.utf8.prefix(maxToolPayloadBytes + 1).count <= maxToolPayloadBytes else { return nil }
        return raw
    }

    private nonisolated static func boundedToolPayload(_ raw: String?) -> String? {
        sizeLimitedToolPayload(raw).map { sanitizeText($0, characterLimit: maxToolPayloadBytes) }
    }

    private nonisolated static func diffLineSummary(_ diffs: [String]) -> String? {
        var additions = 0
        var deletions = 0
        for diff in diffs {
            var inHunk = false
            for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
                if line.hasPrefix("@@") { inHunk = true }
                if line.hasPrefix("diff --git ") { inHunk = false }
                if inHunk, line.hasPrefix("+") { additions += 1 }
                if inHunk, line.hasPrefix("-") { deletions += 1 }
            }
        }
        guard additions + deletions > 0 else { return nil }
        return "+\(additions) −\(deletions) lines"
    }

    private nonisolated static func projectAttachments(_ attachments: [AgentFileAttachment]) -> [RemoteTranscriptAttachment]? {
        guard !attachments.isEmpty else { return nil }
        return attachments.prefix(RemoteAttachmentLimits.maxCount).map { attachment in
            let name = attachment.facts.fileName
            return RemoteTranscriptAttachment(
                id: attachment.id,
                name: name.isEmpty ? "Attachment" : sanitizeDetailText(String(name.prefix(200))),
                isImage: attachment.kind == .image
            )
        }
    }

    nonisolated static func cursor(for item: RemoteTranscriptItem) -> RemoteTranscriptCursor {
        RemoteTranscriptCursor(
            sequenceIndex: item.sequenceIndex,
            timestamp: item.timestamp,
            itemID: item.id
        )
    }

    private nonisolated static func semanticKind(
        for activity: AgentTranscriptActivity,
        conclusionActivityID: UUID?,
        normalizedToolName: String?
    ) -> RemoteTranscriptSemanticKind {
        if activity.id == conclusionActivityID || activity.sealsAssistantBoundary {
            return .assistantAnswer
        }
        if activity.role == .assistant,
           AgentDisplayableText.hasDisplayableBody(activity.text)
        {
            return activity.isSubstantiveAssistant ? .assistantAnswer : .assistantPreamble
        }
        if activity.role == .error
            || activity.itemKind == .error
            || activity.toolExecution?.status == .failed
            || activity.toolExecution?.toolIsError == true
        {
            return .error
        }
        if isAskUserTool(normalizedLowercasedName: normalizedToolName) { return .question }
        switch activity.toolExecution?.toolName?.lowercased() {
        case "request_user_input":
            return .question
        case "request_permission", "request_permissions":
            return .permission
        case "request_approval", "approval":
            return .approval
        default:
            return .compactActivity
        }
    }

    private nonisolated static func hasDetail(for activity: AgentTranscriptActivity) -> Bool {
        guard let execution = activity.toolExecution else {
            return activity.reasoning?.isEmpty == false
        }
        return execution.argsJSON != nil
            || execution.resultJSON != nil
            || activity.reasoning?.isEmpty == false
            || !execution.keyPaths.isEmpty
            || execution.processID != nil
            || execution.exitCode != nil
            || execution.summaryText != nil
    }

    private nonisolated static func remoteDetail(
        for activity: AgentTranscriptActivity,
        questionExchange: RemoteRecordedQuestionExchange?,
        diffPreview: RemoteTranscriptDiffPreview?
    ) -> RemoteTranscriptDetail? {
        guard hasDetail(for: activity) else { return nil }
        let execution = activity.toolExecution
        if let questionExchange {
            return RemoteTranscriptDetail(
                resultJSON: recordedQuestionDetails(questionExchange),
                toolIsError: execution?.toolIsError,
                questionExchange: questionExchange
            )
        }
        return RemoteTranscriptDetail(
            argumentsJSON: execution?.argsJSON.map(sanitizeDetailText),
            resultJSON: execution?.resultJSON.map(sanitizeDetailText),
            reasoning: activity.reasoning.map(sanitizeDetailText),
            keyPaths: Array(execution?.keyPaths.prefix(100) ?? []),
            processID: execution?.processID,
            exitCode: execution?.exitCode,
            summaryText: execution?.summaryText.map(sanitizeDetailText),
            toolIsError: execution?.toolIsError,
            diffPreview: diffPreview
        )
    }

    private nonisolated static func renderDetail(_ detail: RemoteTranscriptDetail) -> String {
        var sections: [String] = []
        if let args = detail.argumentsJSON, !args.isEmpty {
            sections.append("Arguments:\n\(args)")
        }
        if let result = detail.resultJSON, !result.isEmpty {
            sections.append("Result:\n\(result)")
        }
        if let reasoning = detail.reasoning, !reasoning.isEmpty {
            sections.append("Reasoning:\n\(reasoning)")
        }
        if !detail.keyPaths.isEmpty {
            sections.append("Files/worktree:\n\(detail.keyPaths.joined(separator: "\n"))")
        }
        if let summary = detail.summaryText, !summary.isEmpty {
            sections.append("Summary:\n\(summary)")
        }
        if let processID = detail.processID {
            sections.append("Process: \(processID)")
        }
        if let exitCode = detail.exitCode {
            sections.append("Exit code: \(exitCode)")
        }
        guard !sections.isEmpty else { return "No additional detail." }
        let rendered = sections.joined(separator: "\n\n")
        return rendered.count > 16000 ? String(rendered.prefix(16000)) + "\n…" : rendered
    }

    private nonisolated static let secretFieldRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)("(?:api[_-]?key|token|password|secret|authorization)"\s*:\s*")([^"]*)(")"#
    )

    private nonisolated static let bearerTokenRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)Bearer\s+[A-Za-z0-9._~+/=-]+"#
    )

    private nonisolated static func sanitizeVisibleText(_ raw: String) -> String {
        sanitizeText(raw, characterLimit: 32000)
    }

    private nonisolated static func sanitizeDetailText(_ raw: String) -> String {
        sanitizeText(raw, characterLimit: 8000)
    }

    private nonisolated static func containsJSONSecretCandidate(_ text: String) -> Bool {
        var hasQuote = false
        var hasColon = false
        for byte in text.utf8 {
            if byte == UInt8(ascii: "\"") {
                hasQuote = true
                if hasColon { return true }
            } else if byte == UInt8(ascii: ":") {
                hasColon = true
                if hasQuote { return true }
            }
        }
        return false
    }

    private nonisolated static func containsASCIIFoldedBearer(_ text: String) -> Bool {
        // Matches ASCII case-insensitive "bearer" (b, e, a, r have no non-ASCII Unicode case foldings).
        var matched = 0
        for byte in text.utf8 {
            let lowered = (byte >= 65 && byte <= 90) ? (byte + 32) : byte
            switch matched {
            case 0: matched = (lowered == 98) ? 1 : 0 // b
            case 1: matched = (lowered == 101) ? 2 : (lowered == 98 ? 1 : 0) // e
            case 2: matched = (lowered == 97) ? 3 : (lowered == 98 ? 1 : 0) // a
            case 3: matched = (lowered == 114) ? 4 : (lowered == 98 ? 1 : 0) // r
            case 4: matched = (lowered == 101) ? 5 : (lowered == 98 ? 1 : 0) // e
            case 5:
                if lowered == 114 { return true } // r
                matched = (lowered == 98) ? 1 : 0
            default:
                matched = 0
            }
        }
        return false
    }

    private nonisolated static func sanitizeText(_ raw: String, characterLimit: Int) -> String {
        var text = raw
        if let regex = secretFieldRegex, containsJSONSecretCandidate(text) {
            let range = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(
                in: text,
                range: range,
                withTemplate: "$1[REDACTED]$3"
            )
        }
        if let regex = bearerTokenRegex, containsASCIIFoldedBearer(text) {
            let range = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(
                in: text,
                range: range,
                withTemplate: "Bearer [REDACTED]"
            )
        }
        if text.utf8.count > characterLimit, text.count > characterLimit {
            text = String(text.prefix(characterLimit)) + "\n…"
        }
        return text
    }
}

enum RemoteReadServiceError: LocalizedError {
    case workspaceNotFound
    case sessionNotFound
    case transcriptItemNotFound
    case transcriptSuperseded
    case invalidCursor

    var errorDescription: String? {
        switch self {
        case .workspaceNotFound: "The requested workspace was not found."
        case .sessionNotFound: "The requested session could not be found."
        case .transcriptItemNotFound: "The requested transcript item is no longer available."
        case .transcriptSuperseded: "The transcript changed during the read."
        case .invalidCursor: "The transcript cursor is invalid."
        }
    }
}

enum RemoteImageReadError: Error {
    case unavailable
    case invalidImage
    case changed
}
