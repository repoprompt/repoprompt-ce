import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

// MARK: - Agent Session Data Error

package enum AgentSessionDataError: Error {
    case invalidFilename(String)
    case decodingFailed(Error)
    case loadFailed(Error)
    case saveFailed(Error)
    case sessionDeleted(UUID)
    case noActiveWorkspace
}

// MARK: - Agent Session Data Service

/// An actor that reads/writes AgentSessions from each workspace's "AgentSessions" folder.
package actor AgentSessionDataService {
    /// Bounded coalescing delay for existing-row metadata index updates, scaled by entry count so
    /// small workspaces flush promptly (5s) while multi-megabyte indexes avoid multi-gigabyte SSD
    /// write amplification during active streaming runs. Individual session files remain durable,
    /// and new membership / deletions still flush immediately.
    package static func defaultMetadataIndexUpdateDelayNanoseconds(entryCount: Int) -> UInt64 {
        switch entryCount {
        case ..<250: 5_000_000_000
        case 250 ..< 1000: 15_000_000_000
        case 1000 ..< 2500: 30_000_000_000
        default: 45_000_000_000
        }
    }

    /// The session file is the durable authority. Existing index rows may lag by one
    /// fixed window; new membership and removals remain immediately discoverable.
    package static let shared = AgentSessionDataService(metadataIndexUpdateDelayForEntryCount: { entryCount in
        try await Task.sleep(
            nanoseconds: AgentSessionDataService.defaultMetadataIndexUpdateDelayNanoseconds(entryCount: entryCount)
        )
    })

    /// Caller-supplied authority fence evaluated at the destructive commit point, after admission
    /// and writer draining and immediately before the file is removed. A delete authorized earlier
    /// (for example under Overseer full access) must not proceed if that authority ended meanwhile.
    package nonisolated static let destructiveCommitFence = BoxedTaskLocal<(@Sendable () async -> Bool)?>(nil)

    private nonisolated let restorePerfRecorderSlot = WorkspaceRestorePerfRecorderBox()
    private nonisolated let perfRecorderSlot = AgentModePerfRecorderBox()
    private let runtimeDelegateOverride: (any AgentSessionDataServiceRuntimeDelegate)?

    var resolvedRuntimeDelegate: any AgentSessionDataServiceRuntimeDelegate {
        runtimeDelegateOverride ?? AgentSessionDataServiceRuntimeRegistry.current
    }

    package nonisolated func installPerfRecorder(_ recorder: any AgentModePerfRecording) {
        perfRecorderSlot.install(recorder)
    }

    var perfRecorder: any AgentModePerfRecording {
        perfRecorderSlot.snapshot()
    }

    package nonisolated func installRestorePerfRecorder(_ recorder: any WorkspaceRestorePerfRecording) {
        restorePerfRecorderSlot.install(recorder)
    }

    var restorePerfRecorder: any WorkspaceRestorePerfRecording {
        restorePerfRecorderSlot.snapshot()
    }

    package static func defaultWorkspaceRootURL() -> URL {
        AppProfileLocations.current.workspaceRoot
    }

    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    let diskWriter = AgentSessionDiskWriter()
    static let sidebarStreamMetadataIndexReconciliationDelaySeconds: TimeInterval = 2.0

    struct MetadataIndexReconciliationTaskState {
        let id: UUID
        let task: Task<Void, Never>
        let delaySeconds: TimeInterval
    }

    let metadataIndexUpdateDelay: (@Sendable (Int) async throws -> Void)?
    struct MetadataIndexUpdateTask {
        let id: UUID
        let location: WorkspaceSessionLocation?
        let task: Task<Void, Never>
    }

    enum MetadataIndexDiskReadOutcome {
        case missing
        case schemaMismatch(entryCount: Int)
        case decoded(AgentSessionMetadataIndex, byteCount: Int, stamp: AgentSessionDiskWriter.FileStamp)
        case failed(String)
    }

    struct CachedEncodedMetadataEntry {
        let record: AgentSessionMetadataRecord
        let jsonBytes: Data
    }

    /// Owned exclusively by this actor. Discarding the state also revokes suspended work,
    /// even if the same folder is later bound to the original workspace again.
    final class MetadataIndexState {
        private let device: dev_t
        private let inode: ino_t

        init(directory: stat) {
            device = directory.st_dev
            inode = directory.st_ino
        }

        func matches(_ directory: stat) -> Bool {
            device == directory.st_dev && inode == directory.st_ino
        }

        var index: AgentSessionMetadataIndex?
        // Only a decoded or successfully published snapshot can suppress a rebuild write.
        // Newer rows in memory can outlive a failed or deferred publication.
        var persistedStamp: AgentSessionDiskWriter.FileStamp?
        var encodedEntriesByID: [UUID: CachedEncodedMetadataEntry] = [:]
        var read: Task<MetadataIndexDiskReadOutcome, Never>?
        var writing: Task<Void, Error>?
        var pending: Task<Void, Error>?
    }

    var metadataIndexUpdateTasksByFolder: [URL: MetadataIndexUpdateTask] = [:]
    var metadataIndexStates: [URL: MetadataIndexState] = [:]
    var metadataLocationsByFolder: [URL: WorkspaceSessionLocation] = [:]

    /// A nil delay retains synchronous index publication for standalone service consumers.
    /// App composition supplies the bounded coalescing window; tests can gate that same path.
    package init(
        metadataIndexUpdateDelay: (@Sendable () async throws -> Void)? = nil,
        runtimeDelegate: (any AgentSessionDataServiceRuntimeDelegate)? = nil
    ) {
        if let metadataIndexUpdateDelay {
            self.metadataIndexUpdateDelay = { _ in try await metadataIndexUpdateDelay() }
        } else {
            self.metadataIndexUpdateDelay = nil
        }
        runtimeDelegateOverride = runtimeDelegate
    }

    package init(
        metadataIndexUpdateDelayForEntryCount: (@Sendable (Int) async throws -> Void)?,
        runtimeDelegate: (any AgentSessionDataServiceRuntimeDelegate)? = nil
    ) {
        metadataIndexUpdateDelay = metadataIndexUpdateDelayForEntryCount
        runtimeDelegateOverride = runtimeDelegate
    }

    struct MetadataPublication {
        var activeCount = 0
        var latestSequence: UInt64 = 0
    }

    /// Retain ordering only while callbacks can overlap; settled session URLs leave no receipt state.
    var metadataPublicationsByURL: [URL: MetadataPublication] = [:]
    /// Blocks new writes and attachment moves/copies during reversible admission as well as after
    /// committed deletion. Internal: shared with the attachment-retention extension.
    package internal(set) var deletedSessionFileURLs: Set<URL> = []
    /// Admitted moves/copies share the save/deletion tombstone. Deletion drains their I/O before
    /// removing images; workers wait only on handles captured before their own registration.
    var attachmentFileTasksByFileURL: [URL: [UUID: Task<Void, Never>]] = [:]
    /// Only an irreversible deletion may withdraw an already-admitted write and its metadata.
    var committedSessionDeletionFileURLs: Set<URL> = []
    var pendingOwnedSubagentIndexPrunes: Set<URL> = []
    /// Overlapping reversible deletions share the local save fence; one failure cannot clear another.
    var deletionAttemptsByFileURL: [URL: DeletionAttempts] = [:]
    #if DEBUG
        var testBeforeMetadataIndexRead: (@Sendable () async -> Void)?
        var testBeforeMetadataIndexCommit: (@Sendable () async -> Void)?
        var metadataIndexWriteCountsByFolder: [URL: Int] = [:]
        var metadataIndexRecordEncodeCountForTesting = 0
        var deletionTombstoneWaitersByURL: [URL: [CheckedContinuation<Void, Never>]] = [:]
        var workspaceRootOverrideForTesting: URL?
        var testMetadataPublicationWaitersByURL: [URL: [CheckedContinuation<Void, Never>]] = [:]
        var testWorktreeMergeReconciliationHooks: AgentSessionWorktreeMergeReconciliationHooks?
        var testBeforeLoadRepairWriteHook: (@Sendable (URL) async -> Void)?
        var testAfterSessionWriteHook: (@Sendable (URL) async -> Void)?
        var testBeforeDeletionAdmissionHook: (@Sendable (URL) async -> Void)?
        var testBeforeAttachmentRetentionHook: (@Sendable (URL) async -> Void)?
        var testBeforeHandoffAttachmentCopyHook: (@Sendable (UUID) async -> Void)?
        /// Passive gate run inside `preparePersistedHydration` once the load result is known.
        var testAfterHydrationPrepareHook: (@Sendable (UUID) async throws -> Void)?
    #endif
    var metadataIndexReconciliationTasksByFolder: [URL: MetadataIndexReconciliationTaskState] = [:]
    var metadataIndexReconciledThisProcess: Set<URL> = []

    package enum AgentSessionMetadataIndexLoadMode {
        case fast
        case backfillIfMissing
        case forceReconcile
    }

    package enum FastMetadataRecordsSource: String {
        case memoryIndex
        case diskIndex
    }

    package struct FastMetadataRecordsResult {
        package let records: [AgentSessionMetadataRecord]
        package let source: FastMetadataRecordsSource

        package init(records: [AgentSessionMetadataRecord], source: FastMetadataRecordsSource) {
            self.records = records
            self.source = source
        }
    }

    // MARK: - Public API

    package enum SaveDurability {
        case allowCoalescing
        case requireOwnCommit
    }

    package enum StrictSaveError: Error {
        case superseded
        case accountBindingNotWritable
    }

    /// Strict success proves this submission received a writer receipt, not that its data
    /// remains current. The caller must still revalidate admission before use.
    /// Save an AgentSession for a given workspace, returning the file URL on success.
    package func saveAgentSession(
        _ session: AgentSession,
        for workspace: some AgentSessionWorkspaceTarget,
        preparation: SavePreparation = .canonicalize,
        trustedCanonicalItemCount: Int? = nil,
        durability: SaveDurability = .allowCoalescing
    ) async throws -> URL {
        guard !session.subscriptionAccountBinding.blocksProviderOperations else {
            throw StrictSaveError.accountBindingNotWritable
        }
        if durability == .requireOwnCommit { try Task.checkCancellation() }
        let location = WorkspaceSessionLocation(workspace, root: workspaceRootURL())
        guard session.workspaceID == nil || session.workspaceID == workspace.id else { throw WorkspaceSessionLocation.Failure.unavailable }
        try location.validateAgent(session.id)
        let agentSessionsFolder = try ensureAgentSessionsFolder(for: workspace)

        let filename = "AgentSession-\(session.id.uuidString).json"
        let fileURL = agentSessionsFolder.appendingPathComponent(filename).standardizedFileURL
        guard !deletedSessionFileURLs.contains(fileURL) else {
            throw AgentSessionDataError.sessionDeleted(session.id)
        }

        let sessionToSave = sessionPreparedForStorage(
            session,
            fileURL: fileURL,
            savedAt: Date(),
            preparation: preparation,
            trustedCanonicalItemCount: trustedCanonicalItemCount
        )
        try await persistSessionAndMetadata(
            sessionToSave,
            fileURL: fileURL,
            folder: agentSessionsFolder,
            isLoadRepair: false,
            location: location,
            durability: durability
        )
        if durability == .requireOwnCommit { try Task.checkCancellation() }
        return fileURL
    }

    package func renameAgentSession(
        id: UUID,
        to newName: String,
        for workspace: some AgentSessionWorkspaceTarget
    ) async throws {
        let validatedName = AgentSession.validatedName(newName)
        guard !validatedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard var session = try await loadAgentSession(id: id, for: workspace) else { return }
        guard session.name != validatedName else { return }
        session.name = validatedName
        _ = try await saveAgentSession(session, for: workspace)
    }

    /// Filename refusal stays outside the load-failure wrapper; physical reads retain it.
    package func validatedSessionData(from fileURL: URL) throws -> Data {
        let filename = fileURL.lastPathComponent
        guard filename.starts(with: "AgentSession-"), filename.hasSuffix(".json") else {
            throw AgentSessionDataError.invalidFilename(filename)
        }
        do {
            return try Data(contentsOf: fileURL, options: .mappedIfSafe)
        } catch {
            throw AgentSessionDataError.loadFailed(error)
        }
    }

    /// Point read for explicit removal classification, using the same qualified sidecar location.
    package func readSavedConversation(id: UUID, for workspace: some AgentSessionWorkspaceTarget) throws -> AgentSession? {
        try savedConversationRecord(id: id, for: workspace)?.session
    }

    private func savedConversationRecord(id: UUID, for workspace: some AgentSessionWorkspaceTarget) throws -> (session: AgentSession, fileURL: URL)? {
        let location = WorkspaceSessionLocation(workspace, root: workspaceRootURL())
        try location.validateAgent(id)
        return try savedConversationRecord(id: id, workspaceID: workspace.id, directory: location.directory)
    }

    /// Export the same cold transcript as hydration, without running any repair or metadata writes.
    package func readSavedConversationProjection(id: UUID, for workspace: some AgentSessionWorkspaceTarget) throws -> AgentSession? {
        guard let record = try savedConversationRecord(id: id, for: workspace) else { return nil }
        return normalizedRuntimeSession(record.session, fileURL: record.fileURL)
    }

    /// Recheck both the registered file and any newly appeared historical conflict at removal.
    package nonisolated func confirmsMissingSavedConversation(id: UUID, location: WorkspaceSessionLocation) -> Bool {
        guard location.directory.isFileURL else { return false }
        let folder = location.directory.appendingPathComponent("AgentSessions", isDirectory: true).standardizedFileURL
        let fileURL = folder.appendingPathComponent(agentSessionFilename(for: id))
        do {
            try location.validateAgent(id)
            try AppProfileLocations.current.validateMetadataFile(fileURL)
        } catch {
            return false
        }
        var status = stat()
        guard lstat(folder.path, &status) == 0 else { return errno == ENOENT }
        guard status.st_mode & S_IFMT == S_IFDIR else { return false }
        return lstat(fileURL.path, &status) != 0 && errno == ENOENT
    }

    /// Read-only history presentation. Unlike runtime restoration this must not repair the
    /// payload/index, reconcile worktrees, allocate a writer, or create missing storage.
    package func readSavedConversation(id: UUID, workspaceID: UUID, directory: URL) throws -> AgentSession? {
        try savedConversationRecord(id: id, workspaceID: workspaceID, directory: directory)?.session
    }

    private func savedConversationRecord(id: UUID, workspaceID: UUID, directory: URL) throws -> (session: AgentSession, fileURL: URL)? {
        try Task.checkCancellation()
        let folder = directory.appendingPathComponent("AgentSessions")
        let fileURL = folder.appendingPathComponent(agentSessionFilename(for: id)).standardizedFileURL
        try AppProfileLocations.current.validateMetadataFile(fileURL)
        guard !deletedSessionFileURLs.contains(fileURL) else { return nil }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        guard canonicalAgentSessionFile(fileURL, in: folder)?.sessionID == id else {
            throw AgentSessionDataError.invalidFilename(fileURL.lastPathComponent)
        }
        let session = try decoder.decode(AgentSession.self, from: validatedSessionData(from: fileURL))
        guard session.id == id, session.workspaceID == nil || session.workspaceID == workspaceID else {
            throw AgentSessionDataError.invalidFilename(fileURL.lastPathComponent)
        }
        try Task.checkCancellation()
        return (session, fileURL)
    }

    /// Load an AgentSession from disk.
    package func loadAgentSession(from fileURL: URL) async throws -> AgentSession {
        try await loadAgentSession(from: fileURL, location: nil)
    }

    private func loadAgentSession(from fileURL: URL, location: WorkspaceSessionLocation?) async throws -> AgentSession {
        let data = try validatedSessionData(from: fileURL)
        do {
            let session = try decoder.decode(AgentSession.self, from: data)
            if let location {
                guard session.workspaceID == nil || session.workspaceID == location.workspaceID,
                      agentSessionFilename(for: session.id) == fileURL.lastPathComponent else { throw WorkspaceSessionLocation.Failure.unavailable }
            }
            // Keep managed and unsupported envelopes byte-preserved while the adapter is dark.
            if session.subscriptionAccountBinding.blocksProviderOperations {
                return normalizeLoadedSession(session, fileURL: fileURL).runtimeSession
            }
            if session.selfCompactPersistenceWarning {
                try preserveMalformedSelfCompactRecord(data, from: fileURL)
            }
            let normalized = normalizeLoadedSession(session, fileURL: fileURL)
            var runtimeSession = normalized.runtimeSession
            var persistedSessionToRewrite = normalized.persistedSessionToRewrite
            let reconciledMergeOperations = await reconcileLoadedWorktreeMergeOperations(
                runtimeSession.worktreeMergeOperations
            )
            if reconciledMergeOperations != runtimeSession.worktreeMergeOperations {
                runtimeSession.worktreeMergeOperations = reconciledMergeOperations
                persistedSessionToRewrite = sessionPreparedForStorage(
                    runtimeSession,
                    fileURL: fileURL,
                    savedAt: session.savedAt,
                    preparation: .alreadyCanonicalTranscript,
                    trustedCanonicalItemCount: runtimeSession.itemCount
                )
            }
            try location?.validateAgent(session.id)
            if let persistedSession = persistedSessionToRewrite {
                try await persistSessionAndMetadata(
                    persistedSession,
                    fileURL: fileURL,
                    folder: fileURL.deletingLastPathComponent(),
                    isLoadRepair: true,
                    location: location,
                    repairSource: data
                )
            } else {
                try await persistLoadedMetadataIfIndexPresent(runtimeSession, fileURL: fileURL, observedData: data, location: location)
            }
            try location?.validateAgent(session.id)
            return runtimeSession
        } catch {
            throw AgentSessionDataError.loadFailed(error)
        }
    }

    /// Load a lightweight AgentSession suitable for session lists without decoding full items.
    package func loadAgentSessionStub(
        from fileURL: URL,
        recoverMissingMetadata: Bool = false,
        persistRecoveredMetadata: Bool = false
    ) async throws -> AgentSession {
        let data = try validatedSessionData(from: fileURL)
        do {
            let header = try decoder.decode(AgentSessionHeader.self, from: data)
            var recoveredLastUserMessageAt = header.lastUserMessageAt
            var recoveredProjectionCounts = header.transcriptProjectionCounts
            var count = recoveredProjectionCounts?.canonicalVisibleRowCount ?? header.itemCount ?? 0

            if recoverMissingMetadata,
               header.lastUserMessageAt == nil || header.itemCount == nil || header.transcriptProjectionCounts == nil,
               let fullSession = try? decoder.decode(AgentSession.self, from: data)
            {
                if fullSession.selfCompactPersistenceWarning {
                    try preserveMalformedSelfCompactRecord(data, from: fileURL)
                }
                let normalized = normalizeLoadedSession(fullSession, fileURL: fileURL)
                if let transcript = normalized.runtimeSession.transcript {
                    recoveredLastUserMessageAt = recoveredLastUserMessageAt ?? computeLastUserMessageAt(in: transcript)
                    let projectionCounts = computeProjectionCounts(in: transcript)
                    recoveredProjectionCounts = recoveredProjectionCounts ?? projectionCounts
                    if header.itemCount == nil {
                        count = projectionCounts.canonicalVisibleRowCount
                    }
                } else {
                    recoveredLastUserMessageAt = recoveredLastUserMessageAt ?? computeLastUserMessageAt(in: normalized.runtimeSession.items)
                    recoveredProjectionCounts = recoveredProjectionCounts ?? .init(
                        canonicalVisibleRowCount: normalized.runtimeSession.items.count,
                        defaultPresentedRowCount: normalized.runtimeSession.items.count
                    )
                    if header.itemCount == nil {
                        count = normalized.runtimeSession.items.count
                    }
                }
                count = recoveredProjectionCounts?.canonicalVisibleRowCount ?? count
                if persistRecoveredMetadata, !header.subscriptionAccountBinding.blocksProviderOperations,
                   let persistedSession = normalized.persistedSessionToRewrite
                {
                    do {
                        try await persistSessionAndMetadata(
                            persistedSession,
                            fileURL: fileURL,
                            folder: fileURL.deletingLastPathComponent(),
                            isLoadRepair: true,
                            repairSource: data
                        )
                    } catch {
                        // Best-effort migration only; continue serving recovered values in-memory.
                    }
                }
            }
            return AgentSession(
                id: header.id,
                serializationVersion: header.serializationVersion ?? AgentSession.legacyUnversionedSerializationVersion,
                workspaceID: header.workspaceID,
                composeTabID: header.composeTabID,
                name: header.name,
                savedAt: header.savedAt,
                fileURL: fileURL,
                items: [],
                transcript: nil,
                itemCount: count,
                transcriptProjectionCounts: recoveredProjectionCounts,
                lastUserMessageAt: recoveredLastUserMessageAt,
                agentKind: header.agentKind,
                agentModel: header.agentModel,
                agentReasoningEffort: header.agentReasoningEffort,
                acpModelParameterSelections: header.acpModelParameterSelections ?? [],
                lastRunState: AgentSessionRestoreSupport.coldRestoredLastRunStateRaw(header.lastRunState),
                originWorkflowID: header.originWorkflowID,
                originWorkflowDisplayName: header.originWorkflowDisplayName,
                lastRunStartedAt: header.lastRunStartedAt,
                providerSessionID: header.providerSessionID,
                providerCleanupHandle: header.providerCleanupHandle,
                subscriptionAccountBinding: header.subscriptionAccountBinding,
                autoEditEnabled: header.autoEditEnabled,
                autoWakeOnOversightUpdates: header.autoWakeOnOversightUpdates ?? false,
                agentSessionLinkAutoWakeTargetSessionIDs: header.agentSessionLinkAutoWakeTargetSessionIDs ?? [],
                routineWakeIntervalEnabled: header.routineWakeIntervalEnabled ?? false,
                routineWakeIntervalSeconds: header.routineWakeIntervalSeconds ?? AgentSessionLinkRoutineWakeInterval.defaultSeconds,
                periodicIdleWakeEnabled: header.periodicIdleWakeEnabled ?? false,
                periodicIdleWakeIntervalSeconds: header.periodicIdleWakeIntervalSeconds ?? AgentSessionLinkPeriodicWakeInterval.defaultSeconds,
                codexConversationID: header.codexConversationID,
                codexRolloutPath: header.codexRolloutPath,
                codexInstructionMode: header.codexInstructionMode?.value,
                codexModel: header.codexModel,
                codexReasoningEffort: header.codexReasoningEffort,
                codexContextWindowSelection: header.codexContextWindowSelection?.value,
                codexWindowResumeThreadID: header.codexWindowResumeThreadID?.value,
                codexContextWindow: header.codexContextWindow,
                codexLastTotalTokens: header.codexLastTotalTokens,
                codexTotalTotalTokens: header.codexTotalTotalTokens,
                codexMcpSessionKey: header.codexMcpSessionKey,
                contextWindowCapacity: header.contextWindowCapacity?.value,
                claudeWakeCompactionSpentConversation: header.claudeWakeCompactionSpentConversation,
                parentSessionID: header.parentSessionID,
                createdByOverseerSessionID: header.createdByOverseerSessionID,
                ownedSubagentOf: header.ownedSubagentOf,
                organizationalParentID: header.organizationalParentID,
                delegationScopeID: header.delegationScopeID,
                pendingHandoffProviderSwitchDelivery: header.pendingHandoffProviderSwitchDelivery,
                pendingHandoffPayload: header.pendingHandoffPayload,
                pendingHandoffAwaitsLocalClaudeOverflowInput: header.pendingHandoffAwaitsLocalClaudeOverflowInput,
                pendingHandoffCreatedAt: header.pendingHandoffCreatedAt,
                pendingHandoffSourceItemID: header.pendingHandoffSourceItemID,
                pendingHandoffDefersProviderLockUntilSend: header.pendingHandoffDefersProviderLockUntilSend ?? false,
                isMCPOriginated: header.isMCPOriginated ?? false,
                worktreeBindings: header.worktreeBindings ?? [],
                worktreeMergeOperations: header.worktreeMergeOperations ?? []
            )
        } catch {
            throw AgentSessionDataError.loadFailed(error)
        }
    }

    /// Returns a list of AgentSession files in the workspace's AgentSessions folder, sorted by mod date desc.
    package func listAgentSessions(for workspace: some AgentSessionWorkspaceTarget) async throws -> [URL] {
        guard let agentSessionsFolder = try existingAgentSessionsFolder(for: workspace) else { return [] }

        let contents = try FileManager.default.contentsOfDirectory(
            at: agentSessionsFolder,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )

        let jsonFiles = contents.filter {
            agentSessionID(fromFilename: $0.lastPathComponent) != nil
        }

        let datedFiles = jsonFiles.map { url in
            let modificationDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return (url: url, modificationDate: modificationDate)
        }
        return datedFiles.sorted { lhs, rhs in
            lhs.modificationDate > rhs.modificationDate
        }.map(\.url)
    }

    /// Get lightweight metadata for agent sessions without loading full transcript content.
    package func listAgentSessionsMeta(
        for workspace: some AgentSessionWorkspaceTarget,
        limit: Int? = nil
    ) async throws -> [AgentSessionMeta] {
        do {
            return try await metadataRecords(for: workspace, limit: limit).map {
                $0.agentSessionMeta()
            }
        } catch {
            let files = try await listAgentSessions(for: workspace)
            let boundedFiles: ArraySlice<URL> = if let limit {
                files.prefix(max(limit, 0))
            } else {
                files[...]
            }

            var metadataList: [AgentSessionMeta] = []
            metadataList.reserveCapacity(boundedFiles.count)

            for fileURL in boundedFiles {
                do {
                    let session = try await loadAgentSessionStub(
                        from: fileURL,
                        recoverMissingMetadata: false,
                        persistRecoveredMetadata: false
                    )
                    let lastModified = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                        ?? session.savedAt
                    metadataList.append(
                        AgentSessionMeta(
                            id: session.id,
                            composeTabID: session.composeTabID,
                            name: session.name,
                            lastModified: lastModified,
                            itemCount: session.effectiveItemCount,
                            agentKind: session.agentKind,
                            agentModel: session.agentModel,
                            lastRunState: session.lastRunState,
                            acpModelParameterSelections: session.acpModelParameterSelections,
                            parentSessionID: session.parentSessionID,
                            createdByOverseerSessionID: session.createdByOverseerSessionID,
                            isMCPOriginated: session.isMCPOriginated,
                            worktreeBindingSummaries: session.worktreeBindings.worktreeBindingSummaries,
                            activeWorktreeMergeSummaries: session.worktreeMergeOperations.activeWorktreeMergeSummaries
                        )
                    )
                } catch {
                    continue
                }
            }

            return metadataList
        }
    }

    /// Resolves a session reference (UUID string only) to a session ID.
    package func resolveAgentSessionID(
        reference: String,
        for workspace: some AgentSessionWorkspaceTarget
    ) async throws -> UUID? {
        guard let id = UUID(uuidString: reference.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return try readSavedConversation(id: id, for: workspace)?.id
    }

    /// Load an agent session by ID without scanning the session directory.
    package func loadAgentSession(id: UUID, for workspace: some AgentSessionWorkspaceTarget) async throws -> AgentSession? {
        let location = WorkspaceSessionLocation(workspace, root: workspaceRootURL())
        try location.validateAgent(id)
        guard let agentSessionsFolder = try existingAgentSessionsFolder(for: workspace) else { return nil }
        let filename = "AgentSession-\(id.uuidString).json"
        let fileURL = agentSessionsFolder.appendingPathComponent(filename)

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }

        return try await loadAgentSession(from: fileURL, location: location)
    }

    // Delete a particular agent session file.
    //
    // The file must be attributable to a session UUID before anything irreversible happens: the
    // deletion fence is keyed by session, and deleting a transcript we cannot name would leave
    // oversight unable to revoke grants or clear saved intent for it.
    #if DEBUG
        package func test_setWorkspaceRootOverride(_ root: URL?) {
            workspaceRootOverrideForTesting = root?.standardizedFileURL
        }

        package func test_workspaceRootURL() -> URL {
            workspaceRootURL()
        }

        package func test_setBeforeSessionWriteHook(_ hook: (@Sendable (URL) async -> Void)?) async {
            await diskWriter.test_setBeforeWriteHook(hook)
        }

        /// Holds a completed real write before its deletion/metadata completion checks.
        package func test_setAfterSessionWriteHook(_ hook: (@Sendable (URL) async -> Void)?) {
            testAfterSessionWriteHook = hook
        }

        package func test_pendingSessionWriteCount(for fileURL: URL) async -> Int {
            await diskWriter.test_pendingWriteCount(for: fileURL)
        }

        package func test_pendingMetadataPublicationCount() -> Int {
            metadataPublicationsByURL.count
        }

        package func test_setBeforeDeletionAdmissionHook(_ hook: (@Sendable (URL) async -> Void)?) {
            testBeforeDeletionAdmissionHook = hook
        }

        package func test_setWorktreeMergeReconciliationHooks(
            _ hooks: AgentSessionWorktreeMergeReconciliationHooks?
        ) {
            testWorktreeMergeReconciliationHooks = hooks
        }

        package func test_setBeforeLoadRepairWriteHook(_ hook: (@Sendable (URL) async -> Void)?) {
            testBeforeLoadRepairWriteHook = hook
        }

        /// Holds or fails real hydration preparation after its disk result is known (nil or payload);
        /// it never alters the prepared result. Fixtures must reset it to nil.
        package func test_setAfterHydrationPrepareHook(_ hook: (@Sendable (UUID) async throws -> Void)?) {
            testAfterHydrationPrepareHook = hook
        }

        package func runAfterHydrationPrepareHookForTesting(sessionID: UUID) async throws {
            try await testAfterHydrationPrepareHook?(sessionID)
        }

        package func test_waitUntilDeletionTombstone(for fileURL: URL) async {
            let fileURL = fileURL.standardizedFileURL
            guard !deletedSessionFileURLs.contains(fileURL) else { return }
            await withCheckedContinuation { continuation in
                deletionTombstoneWaitersByURL[fileURL, default: []].append(continuation)
            }
        }

        /// Fixture producers must be retired first. Join complete session+metadata publications,
        /// attachment retention and any already-running reconciliation before removing sidecars.
        package func test_drainWorkspaceSidecarIO(forAgentSessionsFolder folder: URL) async {
            let key = canonicalMetadataFolderKey(folder)
            if let reconciliation = metadataIndexReconciliationTasksByFolder.removeValue(forKey: key) {
                reconciliation.task.cancel()
                await reconciliation.task.value
            }
            let attachmentTasks = attachmentFileTasksByFileURL
                .filter { $0.key.deletingLastPathComponent().standardizedFileURL == key }
                .flatMap(\.value.values)
            for task in attachmentTasks {
                await task.value
            }
            let publications = metadataPublicationsByURL.keys.filter {
                $0.deletingLastPathComponent().standardizedFileURL == key
            }
            for url in publications where metadataPublicationsByURL[url] != nil {
                await withCheckedContinuation { continuation in
                    testMetadataPublicationWaitersByURL[url, default: []].append(continuation)
                }
            }
            test_clearMetadataIndexCache(forAgentSessionsFolder: folder)
        }

        package func test_clearMetadataIndexCache(forAgentSessionsFolder folder: URL) {
            let key = canonicalMetadataFolderKey(folder)
            invalidateMetadataIndexCache(forFolderKey: key)
        }

        package func test_metadataIndexWriteCount(forAgentSessionsFolder folder: URL) -> Int {
            metadataIndexWriteCountsByFolder[canonicalMetadataFolderKey(folder), default: 0]
        }

        package func test_waitForMetadataIndexReconciliation(forAgentSessionsFolder folder: URL) async {
            let task = metadataIndexReconciliationTasksByFolder[canonicalMetadataFolderKey(folder)]?.task
            await task?.value
        }

        package func test_pendingMetadataIndexUpdate(forAgentSessionsFolder folder: URL) -> Task<Void, Never>? {
            metadataIndexUpdateTasksByFolder[canonicalMetadataFolderKey(folder)]?.task
        }

        package func test_cachedMetadataIndexEntryCount(forAgentSessionsFolder folder: URL) -> Int? {
            metadataIndexStates[canonicalMetadataFolderKey(folder)]?.index?.entries.count
        }

    #endif

    // MARK: - Folder Helpers

    /// Reads and deletion of an absent history must not create folders or an empty index.
    package func existingAgentSessionsFolder(for workspace: some AgentSessionWorkspaceTarget) throws -> URL? {
        let location = WorkspaceSessionLocation(workspace, root: workspaceRootURL())
        try location.validate(folder: "AgentSessions")
        let folder = resolvedWorkspaceFolderURL(for: workspace).appendingPathComponent("AgentSessions")
        try AppProfileLocations.current.validateMetadataFile(folder)
        bindMetadataLocation(location, folder: folder)
        return FileManager.default.fileExists(atPath: folder.path) ? folder : nil
    }

    /// Creates (if needed) and returns the "AgentSessions" subfolder for an actual save.
    package func ensureAgentSessionsFolder(for workspace: some AgentSessionWorkspaceTarget) throws -> URL {
        let baseFolder = try workspaceFolderURL(for: workspace)
        let agentSessionsFolder = baseFolder.appendingPathComponent("AgentSessions")
        try AppProfileLocations.current.validateMetadataFile(agentSessionsFolder)

        if !FileManager.default.fileExists(atPath: agentSessionsFolder.path) {
            try FileManager.default.createDirectory(at: agentSessionsFolder, withIntermediateDirectories: true)
        }
        return agentSessionsFolder
    }

    package func workspaceRootURL() -> URL {
        #if DEBUG
            if let workspaceRootOverrideForTesting {
                return workspaceRootOverrideForTesting
            }
        #endif
        return Self.defaultWorkspaceRootURL()
    }

    package func resolvedWorkspaceFolderURL(for workspace: some AgentSessionWorkspaceTarget) -> URL {
        WorkspaceSessionSidecarMigration.workspaceDirectory(
            for: workspace,
            root: workspaceRootURL()
        )
    }

    /// Return the main folder for the workspace.
    package func workspaceFolderURL(for workspace: some AgentSessionWorkspaceTarget) throws -> URL {
        try WorkspaceSessionLocation(workspace, root: workspaceRootURL()).validate(folder: "AgentSessions")
        let workspaceDir = resolvedWorkspaceFolderURL(for: workspace)
        try AppProfileLocations.current.validateMetadataFile(workspaceDir)
        if !FileManager.default.fileExists(atPath: workspaceDir.path) {
            try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
        }
        return workspaceDir
    }
}
