import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

// MARK: - Agent Session Data Error

enum AgentSessionDataError: Error {
    case invalidFilename(String)
    case decodingFailed(Error)
    case loadFailed(Error)
    case saveFailed(Error)
    case sessionDeleted(UUID)
    case noActiveWorkspace
}

// MARK: - Agent Session Data Service

/// An actor that reads/writes AgentSessions from each workspace's "AgentSessions" folder.
actor AgentSessionDataService {
    /// The session file is the durable authority. Existing index rows may lag by one
    /// fixed window; new membership and removals remain immediately discoverable.
    static let shared = AgentSessionDataService(metadataIndexUpdateDelay: {
        try await Task.sleep(nanoseconds: 5_000_000_000)
    })

    private nonisolated let restorePerfRecorderSlot = WorkspaceRestorePerfRecorderBox()
    private nonisolated let perfRecorderSlot = AgentModePerfRecorderBox()

    nonisolated func installPerfRecorder(_ recorder: any AgentModePerfRecording) {
        perfRecorderSlot.install(recorder)
    }

    var perfRecorder: any AgentModePerfRecording {
        perfRecorderSlot.snapshot()
    }

    nonisolated func installRestorePerfRecorder(_ recorder: any WorkspaceRestorePerfRecording) {
        restorePerfRecorderSlot.install(recorder)
    }

    var restorePerfRecorder: any WorkspaceRestorePerfRecording {
        restorePerfRecorderSlot.snapshot()
    }

    static func defaultWorkspaceRootURL() -> URL {
        AppProfileLocations.current.workspaceRoot
    }

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let diskWriter = AgentSessionDiskWriter()
    private static let sidebarStreamMetadataIndexReconciliationDelaySeconds: TimeInterval = 2.0

    private struct MetadataIndexReconciliationTaskState {
        let id: UUID
        let task: Task<Void, Never>
        let delaySeconds: TimeInterval
    }

    private let metadataIndexUpdateDelay: (@Sendable () async throws -> Void)?
    private struct MetadataIndexUpdateTask {
        let id: UUID
        let task: Task<Void, Never>
    }

    private var metadataIndexUpdateTasksByFolder: [URL: MetadataIndexUpdateTask] = [:]
    private var metadataIndexCacheByFolder: [URL: AgentSessionMetadataIndex] = [:]

    /// A nil delay retains synchronous index publication for standalone service consumers.
    /// App composition supplies the bounded coalescing window; tests can gate that same path.
    init(metadataIndexUpdateDelay: (@Sendable () async throws -> Void)? = nil) {
        self.metadataIndexUpdateDelay = metadataIndexUpdateDelay
    }

    private struct MetadataPublication {
        var activeCount = 0
        var latestSequence: UInt64 = 0
    }

    /// Retain ordering only while callbacks can overlap; settled session URLs leave no receipt state.
    private var metadataPublicationsByURL: [URL: MetadataPublication] = [:]
    /// Blocks new writes and attachment moves/copies during reversible admission as well as after
    /// committed deletion. Internal: shared with the attachment-retention extension.
    var deletedSessionFileURLs: Set<URL> = []
    /// Admitted moves/copies share the save/deletion tombstone. Deletion drains their I/O before
    /// removing images; workers wait only on handles captured before their own registration.
    var attachmentFileTasksByFileURL: [URL: [UUID: Task<Void, Never>]] = [:]
    /// Only an irreversible deletion may withdraw an already-admitted write and its metadata.
    private var committedSessionDeletionFileURLs: Set<URL> = []
    private var pendingOwnedSubagentIndexPrunes: Set<URL> = []
    /// Overlapping reversible deletions share the local save fence; one failure cannot clear another.
    var deletionAttemptsByFileURL: [URL: DeletionAttempts] = [:]
    #if DEBUG
        private var metadataIndexWriteCountsByFolder: [URL: Int] = [:]
        private var deletionTombstoneWaitersByURL: [URL: [CheckedContinuation<Void, Never>]] = [:]
        private var workspaceRootOverrideForTesting: URL?
        private var testMetadataPublicationWaitersByURL: [URL: [CheckedContinuation<Void, Never>]] = [:]
        private var testWorktreeMergeReconciliationHooks: AgentSessionWorktreeMergeReconciliationHooks?
        private var testBeforeLoadRepairWriteHook: (@Sendable (URL) async -> Void)?
        private var testAfterSessionWriteHook: (@Sendable (URL) async -> Void)?
        private var testBeforeDeletionAdmissionHook: (@Sendable (URL) async -> Void)?
        var testBeforeAttachmentRetentionHook: (@Sendable (URL) async -> Void)?
        var testBeforeHandoffAttachmentCopyHook: (@Sendable (UUID) async -> Void)?
        /// Passive gate run inside `preparePersistedHydration` once the load result is known.
        private var testAfterHydrationPrepareHook: (@Sendable (UUID) async throws -> Void)?
    #endif
    private var metadataIndexReconciliationTasksByFolder: [URL: MetadataIndexReconciliationTaskState] = [:]
    private var metadataIndexReconciledThisProcess: Set<URL> = []

    private enum AgentSessionMetadataIndexLoadMode {
        case fast
        case backfillIfMissing
        case forceReconcile
    }

    enum FastMetadataRecordsSource: String {
        case memoryIndex
        case diskIndex
    }

    struct FastMetadataRecordsResult {
        let records: [AgentSessionMetadataRecord]
        let source: FastMetadataRecordsSource
    }

    // MARK: - Lightweight decode helpers

    private struct LenientContextWindowCapacity: Decodable {
        let value: AgentContextWindowCapacity?

        init(from decoder: Decoder) throws {
            value = try? AgentContextWindowCapacity(from: decoder)
        }
    }

    /// Unknown or malformed modes decode as nil so one bad value cannot fail the header.
    private struct LenientCodexInstructionMode: Decodable {
        let value: CodexThreadInstructionMode?

        init(from decoder: Decoder) throws {
            value = (try? String(from: decoder)).flatMap(CodexThreadInstructionMode.init(rawValue:))
        }
    }

    private struct AgentSessionHeader: Decodable {
        let id: UUID
        let serializationVersion: Int?
        let workspaceID: UUID?
        let composeTabID: UUID?
        let name: String
        let savedAt: Date
        let itemCount: Int?
        let transcriptProjectionCounts: AgentTranscriptProjectionCounts?
        let lastUserMessageAt: Date?
        let agentKind: String?
        let agentModel: String?
        let agentReasoningEffort: String?
        let acpModelParameterSelections: [ACPModelParameterSelection]?
        let lastRunState: String?
        let originWorkflowID: String?
        let originWorkflowDisplayName: String?
        let lastRunStartedAt: Date?
        let providerSessionID: String?
        let providerCleanupHandle: ProviderConversationCleanupHandle?
        let subscriptionAccountBinding: AgentSessionSubscriptionBinding
        let autoEditEnabled: Bool
        /// Optional because synthesized `Decodable` ignores property defaults: a pre-version-8 file
        /// carries no key at all, and a non-optional would fail the whole header decode.
        let autoWakeOnOversightUpdates: Bool?
        let agentSessionLinkAutoWakeTargetSessionIDs: Set<UUID>?
        let routineWakeIntervalEnabled: Bool?
        let routineWakeIntervalSeconds: Int?
        let periodicIdleWakeEnabled: Bool?
        let periodicIdleWakeIntervalSeconds: Int?
        let codexConversationID: String?
        let codexRolloutPath: String?
        let codexInstructionMode: LenientCodexInstructionMode?
        let codexModel: String?
        let codexReasoningEffort: String?
        let codexContextWindow: Int?
        let codexLastTotalTokens: Int?
        let codexTotalTotalTokens: Int?
        let codexMcpSessionKey: String?
        /// Decoded leniently: one malformed capacity must not fail the header of an otherwise valid file.
        let contextWindowCapacity: LenientContextWindowCapacity?
        let claudeWakeCompactionSpentConversation: String?
        let parentSessionID: UUID?
        let createdByOverseerSessionID: UUID?
        let ownedSubagentOf: UUID?
        let organizationalParentID: UUID?
        let delegationScopeID: UUID?
        let worktreeBindings: [AgentSessionWorktreeBinding]?
        let worktreeMergeOperations: [AgentSessionWorktreeMergeOperation]?
        let pendingHandoffProviderSwitchDelivery: AgentProviderSwitchDelivery?
        let pendingHandoffPayload: String?
        let pendingHandoffAwaitsLocalClaudeOverflowInput: Bool?
        let pendingHandoffCreatedAt: Date?
        let pendingHandoffSourceItemID: UUID?
        let pendingHandoffDefersProviderLockUntilSend: Bool?
        let isMCPOriginated: Bool?
    }

    private func computeLastUserMessageAt(in items: [AgentChatItemPersist]) -> Date? {
        AgentTranscriptIO.lastUserInteractionDate(in: items.map { $0.toItem() })
    }

    private func computeLastUserMessageAt(in transcript: AgentTranscript) -> Date? {
        AgentTranscriptIO.lastUserInteractionDate(in: transcript)
    }

    private func computeProjectionCounts(in transcript: AgentTranscript) -> AgentTranscriptProjectionCounts {
        AgentTranscriptProjectionBuilder.projectionCounts(for: transcript)
    }

    private struct NormalizedLoadedSession {
        let runtimeSession: AgentSession
        let persistedSessionToRewrite: AgentSession?
    }

    enum SavePreparation {
        case canonicalize
        case alreadyCanonicalTranscript
    }

    private struct PreparedSessionMetadata {
        let itemCount: Int?
        let transcriptProjectionCounts: AgentTranscriptProjectionCounts?
        let lastUserMessageAt: Date?
    }

    private func preparedSessionMetadata(
        transcript: AgentTranscript?,
        workingItems: [AgentChatItem],
        existingItemCount: Int?,
        existingProjectionCounts: AgentTranscriptProjectionCounts?,
        existingLastUserMessageAt: Date?,
        trustedCanonicalItemCount: Int? = nil,
        preserveProvidedValues: Bool
    ) -> PreparedSessionMetadata {
        if let transcript {
            let computedProjectionCounts = computeProjectionCounts(in: transcript)
            return PreparedSessionMetadata(
                itemCount: trustedCanonicalItemCount ?? computedProjectionCounts.canonicalVisibleRowCount,
                transcriptProjectionCounts: computedProjectionCounts,
                lastUserMessageAt: preserveProvidedValues ? (existingLastUserMessageAt ?? computeLastUserMessageAt(in: transcript)) : computeLastUserMessageAt(in: transcript)
            )
        }
        guard !workingItems.isEmpty else {
            return PreparedSessionMetadata(
                itemCount: preserveProvidedValues ? existingItemCount : nil,
                transcriptProjectionCounts: preserveProvidedValues ? existingProjectionCounts : nil,
                lastUserMessageAt: preserveProvidedValues ? existingLastUserMessageAt : nil
            )
        }
        let fallbackItemCount = preserveProvidedValues ? (existingItemCount ?? workingItems.count) : workingItems.count
        let fallbackProjectionCounts = preserveProvidedValues
            ? (existingProjectionCounts ?? .init(
                canonicalVisibleRowCount: fallbackItemCount,
                defaultPresentedRowCount: fallbackItemCount
            ))
            : .init(
                canonicalVisibleRowCount: fallbackItemCount,
                defaultPresentedRowCount: fallbackItemCount
            )
        return PreparedSessionMetadata(
            itemCount: fallbackItemCount,
            transcriptProjectionCounts: fallbackProjectionCounts,
            lastUserMessageAt: preserveProvidedValues ? (existingLastUserMessageAt ?? AgentTranscriptIO.lastUserInteractionDate(in: workingItems)) : AgentTranscriptIO.lastUserInteractionDate(in: workingItems)
        )
    }

    private func sessionPreparedForStorage(
        _ session: AgentSession,
        fileURL: URL? = nil,
        savedAt: Date? = nil,
        preparation: SavePreparation = .canonicalize,
        trustedCanonicalItemCount: Int? = nil
    ) -> AgentSession {
        var stored = session
        let lastRunState = stored.lastRunState.flatMap(AgentSessionRunState.init(rawValue:))
        var workingItemsCache: [AgentChatItem]?
        func workingItems() -> [AgentChatItem] {
            if let workingItemsCache {
                return workingItemsCache
            }
            let items = stored.items.map { $0.toItem() }
            workingItemsCache = items
            return items
        }

        switch preparation {
        case .alreadyCanonicalTranscript, .canonicalize:
            if stored.transcript == nil {
                let canonicalWorkingItems = workingItems()
                if !canonicalWorkingItems.isEmpty {
                    let nextSequenceIndex = max((canonicalWorkingItems.map(\.sequenceIndex).max() ?? -1) + 1, 0)
                    stored.transcript = AgentTranscriptIO.buildTranscript(
                        from: canonicalWorkingItems,
                        terminalState: lastRunState,
                        nextSequenceIndex: nextSequenceIndex,
                        policy: .canonical
                    )
                }
            }
            if let transcript = stored.transcript {
                stored.transcript = AgentTranscriptIO.persistedTranscript(transcript)
            }
        }
        stored.items = []
        stored.serializationVersion = AgentSession.currentSerializationVersion
        if let fileURL {
            stored.fileURL = fileURL
        }
        if let savedAt {
            stored.savedAt = savedAt
        }
        let metadata = preparedSessionMetadata(
            transcript: stored.transcript,
            workingItems: workingItemsCache ?? [],
            existingItemCount: stored.itemCount,
            existingProjectionCounts: stored.transcriptProjectionCounts,
            existingLastUserMessageAt: stored.lastUserMessageAt,
            trustedCanonicalItemCount: trustedCanonicalItemCount,
            preserveProvidedValues: preparation == .alreadyCanonicalTranscript
        )
        stored.itemCount = metadata.itemCount
        stored.transcriptProjectionCounts = metadata.transcriptProjectionCounts
        stored.lastUserMessageAt = metadata.lastUserMessageAt
        return stored
    }

    private func normalizeLoadedSession(
        _ session: AgentSession,
        fileURL: URL
    ) -> NormalizedLoadedSession {
        let policy = AgentTranscriptImportPolicy.canonical
        let persistedLastRunState = session.lastRunState.flatMap(AgentSessionRunState.init(rawValue:))
        let restoredLastRunStateRaw = AgentSessionRestoreSupport.coldRestoredLastRunStateRaw(session.lastRunState)
        let repairTerminalState = (persistedLastRunState?.isActive == true) ? nil : persistedLastRunState
        let importTerminalState = persistedLastRunState
        let repairContext = AgentTranscriptQualityRepair.Context.coldRestore(agentKindRaw: session.agentKind)
        let storedTranscript = session.transcript
        var workingItems: [AgentChatItem] = {
            if session.items.isEmpty, let storedTranscript {
                return AgentTranscriptIO.workingSourceItems(from: storedTranscript)
            }
            return session.items.map { $0.toItem() }
        }()
        let repairedWorkingCount: Int = if let repairTerminalState {
            AgentTranscriptQualityRepair.finalizePendingTerminalTools(
                in: &workingItems,
                terminalState: repairTerminalState,
                context: repairContext,
                nonToolBoundary: 200
            )
        } else {
            0
        }
        let nextSequenceIndex = max(
            storedTranscript?.nextSequenceIndex ?? 0,
            (workingItems.map(\.sequenceIndex).max() ?? -1) + 1
        )
        let normalizedTranscript: AgentTranscript?
        if let storedTranscript {
            let shouldRebuildFromWorkingItems = repairedWorkingCount > 0
                || AgentTranscriptIO.containsRowsExcludedByPolicy(in: storedTranscript, policy: policy)
                || (repairTerminalState != nil && AgentTranscriptQualityRepair.terminalMetadataRepairNeeded(in: storedTranscript))
            if shouldRebuildFromWorkingItems {
                normalizedTranscript = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
                    existingTranscript: storedTranscript,
                    workingItems: workingItems,
                    terminalState: importTerminalState,
                    nextSequenceIndex: nextSequenceIndex,
                    policy: policy
                )
            } else {
                normalizedTranscript = AgentTranscriptIO.runtimeNormalizedTranscript(storedTranscript)
            }
        } else if !workingItems.isEmpty {
            normalizedTranscript = AgentTranscriptIO.buildTranscript(
                from: workingItems,
                terminalState: importTerminalState,
                nextSequenceIndex: nextSequenceIndex,
                policy: policy
            )
        } else {
            normalizedTranscript = nil
        }
        let runtimeTranscript = normalizedTranscript.map {
            let runtimeNormalized = AgentTranscriptPolicyPipeline.runtimeTranscript($0).transcript
            return AgentSessionRestoreSupport.sanitizeColdRestoredTranscript(runtimeNormalized)
        }
        let runtimeWorkingItems = runtimeTranscript.map(AgentTranscriptIO.workingSourceItems(from:)) ?? workingItems
        var runtimeSession = session
        runtimeSession.serializationVersion = AgentSession.currentSerializationVersion
        runtimeSession.fileURL = fileURL
        runtimeSession.lastRunState = restoredLastRunStateRaw
        runtimeSession.transcript = runtimeTranscript
        runtimeSession.items = runtimeWorkingItems.map {
            AgentChatItemPersist(from: $0, sanitizeToolResults: false)
        }
        if let runtimeTranscript {
            let projectionCounts = computeProjectionCounts(in: runtimeTranscript)
            runtimeSession.itemCount = projectionCounts.canonicalVisibleRowCount
            runtimeSession.transcriptProjectionCounts = projectionCounts
            runtimeSession.lastUserMessageAt = computeLastUserMessageAt(in: runtimeTranscript)
        } else if !runtimeWorkingItems.isEmpty {
            runtimeSession.itemCount = runtimeWorkingItems.count
            runtimeSession.transcriptProjectionCounts = .init(
                canonicalVisibleRowCount: runtimeWorkingItems.count,
                defaultPresentedRowCount: runtimeWorkingItems.count
            )
            runtimeSession.lastUserMessageAt = computeLastUserMessageAt(in: runtimeSession.items)
        }
        let persistedSession = sessionPreparedForStorage(
            runtimeSession,
            fileURL: fileURL,
            savedAt: session.savedAt,
            preparation: .alreadyCanonicalTranscript,
            trustedCanonicalItemCount: runtimeSession.itemCount
        )
        let needsRewrite = session.serializationVersion < AgentSession.currentSerializationVersion
            || !session.items.isEmpty
            || session.lastRunState != persistedSession.lastRunState
            || session.transcript != persistedSession.transcript
            || session.itemCount != persistedSession.itemCount
            || session.transcriptProjectionCounts != persistedSession.transcriptProjectionCounts
            || session.lastUserMessageAt != persistedSession.lastUserMessageAt
            || session.selfCompactNeedsRecoveryRewrite
        return NormalizedLoadedSession(
            runtimeSession: runtimeSession,
            persistedSessionToRewrite: needsRewrite ? persistedSession : nil
        )
    }

    private func writeDataAtomically(_ data: Data, to fileURL: URL) async throws -> AgentSessionDiskWriter.Receipt? {
        try await diskWriter.enqueueAndWait(data: data, url: fileURL.standardizedFileURL, protectsSubscriptionBinding: true)
    }

    private func finishMetadataPublication(for fileURL: URL) {
        guard var publication = metadataPublicationsByURL[fileURL] else { return }
        publication.activeCount -= 1
        metadataPublicationsByURL[fileURL] = publication.activeCount == 0 ? nil : publication
        #if DEBUG
            if publication.activeCount == 0 {
                testMetadataPublicationWaitersByURL.removeValue(forKey: fileURL)?.forEach { $0.resume() }
            }
        #endif
    }

    private func acceptMetadataReceipt(_ receipt: AgentSessionDiskWriter.Receipt, fileURL: URL) -> Bool {
        guard var publication = metadataPublicationsByURL[fileURL],
              receipt.sequence >= publication.latestSequence
        else { return false }
        publication.latestSequence = receipt.sequence
        metadataPublicationsByURL[fileURL] = publication
        return true
    }

    /// Keep the original bytes before a load repair drops an invalid optional record.
    /// Failure aborts the load rather than silently destroying the only recovery copy.
    private func preserveMalformedSelfCompactRecord(_ data: Data, from fileURL: URL) throws {
        let directory = fileURL.deletingLastPathComponent().appendingPathComponent(".self-compact-recovery", isDirectory: true)
        try AppProfileLocations.current.validateMetadataFile(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let backupURL = directory.appendingPathComponent("\(fileURL.lastPathComponent).\(UUID().uuidString).original")
        try data.write(to: backupURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
    }

    private func reconcileLoadedWorktreeMergeOperations(
        _ operations: [AgentSessionWorktreeMergeOperation]
    ) async -> [AgentSessionWorktreeMergeOperation] {
        #if DEBUG
            let hooks = testWorktreeMergeReconciliationHooks ?? .live()
        #else
            let hooks = AgentSessionWorktreeMergeReconciliationHooks.live()
        #endif
        return await AgentSessionWorktreeMergeReconciler.reconcile(operations, hooks: hooks)
    }

    private func ensureSessionWriteAllowed(_ sessionID: UUID, fileURL: URL) throws {
        let fileURL = fileURL.standardizedFileURL
        guard !deletedSessionFileURLs.contains(fileURL) else {
            throw AgentSessionDataError.sessionDeleted(sessionID)
        }
    }

    /// The ordinary save and load/recovery writebacks share this session-file/metadata fence.
    /// The preflight is repeated after the DEBUG gate because deletion can complete while a
    /// suspended load is waiting to resume; the post-write checks withdraw any write that crossed
    /// the deletion boundary and remove its derived metadata.
    private func persistSessionAndMetadata(
        _ session: AgentSession,
        encodedData: Data,
        fileURL: URL,
        folder: URL,
        isLoadRepair: Bool,
        durability: SaveDurability = .allowCoalescing
    ) async throws {
        let fileURL = fileURL.standardizedFileURL
        try ensureSessionWriteAllowed(session.id, fileURL: fileURL)
        metadataPublicationsByURL[fileURL, default: MetadataPublication()].activeCount += 1
        defer { finishMetadataPublication(for: fileURL) }
        #if DEBUG
            if isLoadRepair, let testBeforeLoadRepairWriteHook {
                await testBeforeLoadRepairWriteHook(fileURL)
            }
        #endif
        try ensureSessionWriteAllowed(session.id, fileURL: fileURL)
        let receipt = try await writeDataAtomically(encodedData, to: fileURL)
        #if DEBUG
            if let testAfterSessionWriteHook {
                await testAfterSessionWriteHook(fileURL)
            }
        #endif
        try await discardSaveIfSessionWasDeleted(session.id, fileURL: fileURL, folder: folder)
        if durability == .requireOwnCommit, receipt == nil { throw StrictSaveError.superseded }
        if let receipt {
            let record = AgentSessionMetadataRecord.record(
                from: session, fileURL: fileURL,
                observedFileSize: receipt.observedFileSize,
                observedFileModificationDate: receipt.observedFileModificationDate
            )
            await upsertMetadataRecord(record, folder: folder, fileURL: fileURL, receipt: receipt)
        }
        try await discardSaveIfSessionWasDeleted(session.id, fileURL: fileURL, folder: folder)
    }

    private func persistLoadedMetadataIfIndexPresent(
        _ session: AgentSession,
        fileURL: URL,
        observedData: Data
    ) async throws {
        let fileURL = fileURL.standardizedFileURL
        let folder = fileURL.deletingLastPathComponent()
        try ensureSessionWriteAllowed(session.id, fileURL: fileURL)
        metadataPublicationsByURL[fileURL, default: MetadataPublication()].activeCount += 1
        defer { finishMetadataPublication(for: fileURL) }
        #if DEBUG
            if let testBeforeLoadRepairWriteHook {
                await testBeforeLoadRepairWriteHook(fileURL)
            }
        #endif
        try ensureSessionWriteAllowed(session.id, fileURL: fileURL)
        if let receipt = await diskWriter.metadataReceiptIfUnchanged(data: observedData, url: fileURL) {
            await upsertMetadataRecordIfIndexPresent(session, fileURL: fileURL, receipt: receipt)
        }
        try await discardSaveIfSessionWasDeleted(session.id, fileURL: fileURL, folder: folder)
    }

    // MARK: - Metadata Index Helpers

    private func canonicalMetadataFolderKey(_ folder: URL) -> URL {
        folder.standardizedFileURL
    }

    private func metadataIndexFileURL(forAgentSessionsFolder folder: URL) -> URL {
        folder.appendingPathComponent("AgentSessionIndex.json")
    }

    private func agentSessionFileURL(id: UUID, in folder: URL) -> URL {
        folder.appendingPathComponent(agentSessionFilename(for: id))
    }

    private func agentSessionID(fromFilename filename: String) -> UUID? {
        guard filename.hasPrefix("AgentSession-"), filename.hasSuffix(".json") else { return nil }
        let prefixLength = "AgentSession-".count
        let suffixLength = ".json".count
        guard filename.count > prefixLength + suffixLength else { return nil }
        let start = filename.index(filename.startIndex, offsetBy: prefixLength)
        let end = filename.index(filename.endIndex, offsetBy: -suffixLength)
        return UUID(uuidString: String(filename[start ..< end]))
    }

    /// Returns only a canonical, real session file directly under `folder`.
    /// The metadata index is not an authority for this path: callers must discover the URL from the
    /// folder scan, then validate the filename, filesystem object, canonical parent, and decoded ID.
    private func canonicalAgentSessionFile(
        _ fileURL: URL,
        in folder: URL
    ) -> (fileURL: URL, sessionID: UUID)? {
        let standardizedFolder = folder.standardizedFileURL
        let standardizedFile = fileURL.standardizedFileURL
        guard standardizedFile.deletingLastPathComponent().path == standardizedFolder.path,
              let sessionID = agentSessionID(fromFilename: standardizedFile.lastPathComponent),
              standardizedFile.lastPathComponent == agentSessionFilename(for: sessionID),
              isRealDirectory(at: standardizedFolder),
              isRegularFileWithoutSymlinks(at: standardizedFile)
        else {
            return nil
        }

        let canonicalFolder = standardizedFolder.resolvingSymlinksInPath().standardizedFileURL
        let canonicalFile = standardizedFile.resolvingSymlinksInPath().standardizedFileURL
        guard canonicalFile.deletingLastPathComponent().path == canonicalFolder.path,
              canonicalFile.lastPathComponent == standardizedFile.lastPathComponent
        else {
            return nil
        }
        return (standardizedFile, sessionID)
    }

    private func isRealDirectory(at url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFDIR
    }

    private func isRegularFileWithoutSymlinks(at url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFREG
    }

    private func metadataResourceValues(for fileURL: URL) -> (size: Int64?, modified: Date?) {
        let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize.map(Int64.init)
        return (size, values?.contentModificationDate)
    }

    private func metadataRecord(from session: AgentSession, fileURL: URL) -> AgentSessionMetadataRecord {
        let values = metadataResourceValues(for: fileURL)
        return AgentSessionMetadataRecord.record(
            from: session,
            fileURL: fileURL,
            observedFileSize: values.size,
            observedFileModificationDate: values.modified
        )
    }

    private func invalidateMetadataIndexCache(forFolderKey key: URL) {
        metadataIndexUpdateTasksByFolder.removeValue(forKey: key)?.task.cancel()
        metadataIndexCacheByFolder.removeValue(forKey: key)
    }

    private func readMetadataIndexIfAvailable(folder: URL, preferCache: Bool = true) async -> AgentSessionMetadataIndex? {
        #if DEBUG
            let readStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let key = canonicalMetadataFolderKey(folder)
        if preferCache, let cached = metadataIndexCacheByFolder[key] {
            guard cached.schemaVersion == AgentSessionMetadataIndex.currentSchemaVersion else {
                invalidateMetadataIndexCache(forFolderKey: key)
                return nil
            }
            #if DEBUG
                if let readStartMS {
                    restorePerfRecorder.log(
                        "agentSessionIndex.memoryRead status=hit entries=\(cached.entries.count) quarantined=\(cached.quarantinedFiles.count) duration=\(restorePerfRecorder.formatElapsedMS(since: readStartMS))"
                    )
                }
            #endif
            return cached
        }
        #if DEBUG
            return readMetadataIndexFromDisk(folder: folder, key: key, readStartMS: readStartMS)
        #else
            return readMetadataIndexFromDisk(folder: folder, key: key)
        #endif
    }

    private func readMetadataIndexFromDisk(folder: URL, key: URL, readStartMS: Double? = nil) -> AgentSessionMetadataIndex? {
        let fileURL = metadataIndexFileURL(forAgentSessionsFolder: folder)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            invalidateMetadataIndexCache(forFolderKey: key)
            #if DEBUG
                if let readStartMS {
                    restorePerfRecorder.log(
                        "agentSessionIndex.diskRead status=missing duration=\(restorePerfRecorder.formatElapsedMS(since: readStartMS))"
                    )
                }
            #endif
            return nil
        }
        do {
            let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            let index = try decoder.decode(AgentSessionMetadataIndex.self, from: data)
            guard index.schemaVersion == AgentSessionMetadataIndex.currentSchemaVersion else {
                invalidateMetadataIndexCache(forFolderKey: key)
                #if DEBUG
                    if let readStartMS {
                        restorePerfRecorder.log(
                            "agentSessionIndex.diskRead status=schemaMismatch entries=\(index.entries.count) duration=\(restorePerfRecorder.formatElapsedMS(since: readStartMS))"
                        )
                    }
                #endif
                return nil
            }
            metadataIndexCacheByFolder[key] = index
            #if DEBUG
                if let readStartMS {
                    restorePerfRecorder.log(
                        "agentSessionIndex.diskRead status=hit entries=\(index.entries.count) quarantined=\(index.quarantinedFiles.count) bytes=\(data.count) duration=\(restorePerfRecorder.formatElapsedMS(since: readStartMS))"
                    )
                }
            #endif
            return index
        } catch {
            invalidateMetadataIndexCache(forFolderKey: key)
            #if DEBUG
                if let readStartMS {
                    restorePerfRecorder.log(
                        "agentSessionIndex.diskRead status=error duration=\(restorePerfRecorder.formatElapsedMS(since: readStartMS)) error=\(String(describing: error))"
                    )
                }
            #endif
            return nil
        }
    }

    /// Do not reset the deadline when another session saves: a busy folder must still flush.
    /// Capture only the folder and request identity, never a stale index or deleted record.
    private func scheduleMetadataIndexUpdate(folder: URL) {
        let key = canonicalMetadataFolderKey(folder)
        guard metadataIndexUpdateTasksByFolder[key] == nil,
              let delay = metadataIndexUpdateDelay else { return }
        let id = UUID()
        let task = Task(priority: .utility) { [weak self] in
            do { try await delay() } catch { return }
            guard !Task.isCancelled else { return }
            await self?.flushMetadataIndexUpdate(folder: key, requestID: id)
        }
        metadataIndexUpdateTasksByFolder[key] = MetadataIndexUpdateTask(id: id, task: task)
    }

    private func flushMetadataIndexUpdate(folder: URL, requestID: UUID) async {
        guard metadataIndexUpdateTasksByFolder[folder]?.id == requestID else { return }
        metadataIndexUpdateTasksByFolder.removeValue(forKey: folder)
        guard let index = metadataIndexCacheByFolder[folder] else { return }
        // A failed derived-index write never invalidates the durable session file. A later
        // update or first-process reconciliation retries it, without an unbounded retry loop.
        try? await writeMetadataIndex(index, folder: folder)
    }

    private func writeMetadataIndex(_ index: AgentSessionMetadataIndex, folder: URL) async throws {
        #if DEBUG
            let writeStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let key = canonicalMetadataFolderKey(folder)
        // Membership changes, deletion and reconciliation supersede a pending update.
        metadataIndexUpdateTasksByFolder.removeValue(forKey: key)?.task.cancel()
        var normalized = index
        normalized.schemaVersion = AgentSessionMetadataIndex.currentSchemaVersion
        normalized.entries = normalized.entries.sortedForAgentSessionMetadataIndex()
        let data = try encoder.encode(normalized)
        let fileURL = metadataIndexFileURL(forAgentSessionsFolder: folder)
        try AppProfileLocations.current.validateMetadataFile(fileURL)
        metadataIndexCacheByFolder[key] = normalized
        try data.write(to: fileURL, options: .atomic)
        #if DEBUG
            metadataIndexWriteCountsByFolder[key, default: 0] += 1
            perfRecorder.increment("cleanup.metadata.writeIndex.bytes", by: data.count)
            perfRecorder.durationEvent(
                "cleanup.metadata.writeIndex",
                startMS: writeStartMS,
                fields: [
                    "bytes": String(data.count),
                    "entries": String(normalized.entries.count),
                    "quarantined": String(normalized.quarantinedFiles.count)
                ]
            )
        #endif
    }

    private func upsertMetadataRecord(
        _ record: AgentSessionMetadataRecord, folder: URL, fileURL: URL,
        receipt: AgentSessionDiskWriter.Receipt
    ) async {
        do {
            let key = canonicalMetadataFolderKey(folder)
            var index: AgentSessionMetadataIndex = if let cached = metadataIndexCacheByFolder[key] {
                cached
            } else if let existing = await readMetadataIndexIfAvailable(folder: folder) {
                existing
            } else {
                AgentSessionMetadataIndex()
            }
            guard acceptMetadataReceipt(receipt, fileURL: fileURL) else { return }
            let existing = index.entries.first { $0.id == record.id && $0.filename == record.filename }
            if existing?.matchesIndexedSessionMetadata(record) == true { return }
            index.entries.removeAll { existing in
                existing.id == record.id || existing.filename == record.filename
            }
            index.entries.append(record)
            index.generatedAt = Date()
            metadataIndexCacheByFolder[key] = index
            if existing != nil, metadataIndexUpdateDelay != nil {
                scheduleMetadataIndexUpdate(folder: folder)
            } else {
                try await writeMetadataIndex(index, folder: folder)
            }
        } catch {
            // Session files remain authoritative; a later backfill/reconcile can repair the index.
        }
    }

    private func upsertMetadataRecordIfIndexPresent(
        _ session: AgentSession, fileURL: URL, receipt: AgentSessionDiskWriter.Receipt
    ) async {
        let folder = fileURL.deletingLastPathComponent()
        guard var index = await readMetadataIndexIfAvailable(folder: folder) else { return }
        guard acceptMetadataReceipt(receipt, fileURL: fileURL) else { return }
        let record = AgentSessionMetadataRecord.record(
            from: session, fileURL: fileURL,
            observedFileSize: receipt.observedFileSize,
            observedFileModificationDate: receipt.observedFileModificationDate
        )
        let existing = index.entries.first { $0.id == record.id && $0.filename == record.filename }
        if existing?.matchesIndexedSessionMetadata(record) == true {
            return
        }
        index.entries.removeAll { existing in
            existing.id == record.id || existing.filename == record.filename
        }
        index.entries.append(record)
        index.generatedAt = Date()
        metadataIndexCacheByFolder[canonicalMetadataFolderKey(folder)] = index
        if existing != nil, metadataIndexUpdateDelay != nil {
            scheduleMetadataIndexUpdate(folder: folder)
        } else {
            try? await writeMetadataIndex(index, folder: folder)
        }
    }

    private func removeMetadataRecords(
        matching shouldRemove: (AgentSessionMetadataRecord) -> Bool,
        folder: URL
    ) async {
        try? await pruneMetadataRecords(matching: shouldRemove, folder: folder)
    }

    private func pruneMetadataRecords(
        matching shouldRemove: (AgentSessionMetadataRecord) -> Bool,
        folder: URL
    ) async throws {
        #if DEBUG
            let removeStartMS = perfRecorder.timestampMSIfEnabled()
            var debugEntriesBefore = 0
            var debugEntriesAfter = 0
            var debugChanged = false
            defer {
                perfRecorder.durationEvent(
                    "cleanup.metadata.removeRecords",
                    startMS: removeStartMS,
                    fields: [
                        "entriesBefore": String(debugEntriesBefore),
                        "entriesAfter": String(debugEntriesAfter),
                        "changed": String(debugChanged)
                    ]
                )
            }
        #endif
        guard var index = await readMetadataIndexIfAvailable(folder: folder) else { return }
        let originalCount = index.entries.count
        #if DEBUG
            debugEntriesBefore = originalCount
            debugEntriesAfter = originalCount
        #endif
        index.entries.removeAll(where: shouldRemove)
        #if DEBUG
            debugEntriesAfter = index.entries.count
            debugChanged = index.entries.count != originalCount
        #endif
        guard index.entries.count != originalCount else { return }
        index.generatedAt = Date()
        try await writeMetadataIndex(index, folder: folder)
    }

    private func agentSessionFiles(in folder: URL) throws -> [URL] {
        #if DEBUG
            let scanStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let contents = try FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )
        let jsonFiles = contents.filter {
            $0.pathExtension.lowercased() == "json"
                && $0.lastPathComponent.hasPrefix("AgentSession-")
        }
        let sorted = jsonFiles.sorted { lhs, rhs in
            let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return lhsDate > rhsDate
        }
        #if DEBUG
            if let scanStartMS {
                restorePerfRecorder.log(
                    "agentSessionIndex.fileScan scannedSessionFiles=\(sorted.count) directoryEntries=\(contents.count) duration=\(restorePerfRecorder.formatElapsedMS(since: scanStartMS))"
                )
            }
        #endif
        return sorted
    }

    /// Complete disk lineage for retirement. Read raw run state: list stubs normalize active
    /// states to idle on restore and cannot prove that a descendant's work has settled.
    func persistedChildRetirementRecords(workspace: WorkspaceModel) throws -> [AgentSessionLaneChildRetirementRecord] {
        let folder = resolvedWorkspaceFolderURL(for: workspace).appendingPathComponent("AgentSessions")
        let files: [URL]
        do {
            files = try agentSessionFiles(in: folder)
        } catch {
            guard Self.isMissingDirectoryError(error), try Self.isConfirmedAbsentDirectory(at: folder)
            else { throw error }
            return []
        }
        return try files.map { file in
            let header = try decoder.decode(AgentSessionHeader.self, from: Data(contentsOf: file, options: .mappedIfSafe))
            return AgentSessionLaneChildRetirementRecord(
                sessionID: header.id, parentSessionID: header.parentSessionID,
                blocksRetirement: header.lastRunState.flatMap(AgentSessionRunState.init(rawValue:))?.isActive ?? true
            )
        }
    }

    private static func isMissingDirectoryError(_ error: Error) -> Bool {
        let error = error as NSError
        return (
            error.domain == NSCocoaErrorDomain
                && (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError)
        )
            || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
    }

    /// An ENOENT from the leaf is insufficient: an unreadable ancestor may hide a real child.
    /// Confirm absence by enumerating the nearest readable parent, propagating access errors.
    private static func isConfirmedAbsentDirectory(at folder: URL) throws -> Bool {
        let parent = folder.deletingLastPathComponent()
        guard parent.path != folder.path else { return false }
        let siblings: [URL]
        do {
            siblings = try FileManager.default.contentsOfDirectory(
                at: parent, includingPropertiesForKeys: nil
            )
        } catch {
            guard isMissingDirectoryError(error) else { throw error }
            return try isConfirmedAbsentDirectory(at: parent)
        }
        return !siblings.contains { $0.lastPathComponent == folder.lastPathComponent }
    }

    private func metadataIndexNeedsFilenameReconciliation(_ index: AgentSessionMetadataIndex, folder: URL) throws -> Bool {
        #if DEBUG
            let reconcileCheckStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let fileNames = try Set(agentSessionFiles(in: folder).map(\.lastPathComponent))
        let indexedNames = Set(index.entries.map(\.filename))
        let needsReconciliation = fileNames != indexedNames
        #if DEBUG
            if let reconcileCheckStartMS {
                restorePerfRecorder.log(
                    "agentSessionIndex.reconcileCheck needsRebuild=\(needsReconciliation) scannedSessionFiles=\(fileNames.count) indexedEntries=\(indexedNames.count) duration=\(restorePerfRecorder.formatElapsedMS(since: reconcileCheckStartMS))"
                )
            }
        #endif
        return needsReconciliation
    }

    private func rebuildMetadataIndex(folder: URL) async throws -> AgentSessionMetadataIndex {
        let key = canonicalMetadataFolderKey(folder)
        #if DEBUG
            let rebuildStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let now = Date()
        let files = try agentSessionFiles(in: folder)
        var records: [AgentSessionMetadataRecord] = []
        var quarantinedFiles: [AgentSessionMetadataQuarantineRecord] = []
        records.reserveCapacity(files.count)

        for fileURL in files {
            let values = metadataResourceValues(for: fileURL)
            do {
                // Load a lightweight stub (transcript=nil). Transcript-derived v5 fields
                // (duration primitives, keyPaths, toolCount, activity bounds) are left empty
                // here and computed on demand by the `history` tool — see
                // `AgentSessionMetadataRecord.enrichingTranscriptDerivedFields(from:)`. This
                // keeps the shared index rebuild — which feeds the agent-mode sidebar and
                // workspace restore — from decoding every full session transcript just to
                // precompute fields only history consumes. The save/load path still populates
                // these fields for free for sessions touched through normal app use.
                let stub = try await loadAgentSessionStub(
                    from: fileURL,
                    recoverMissingMetadata: false,
                    persistRecoveredMetadata: false
                )
                records.append(
                    AgentSessionMetadataRecord.record(
                        from: stub,
                        fileURL: fileURL,
                        observedFileSize: values.size,
                        observedFileModificationDate: values.modified,
                        lastIndexedAt: now
                    )
                )
            } catch {
                quarantinedFiles.append(
                    AgentSessionMetadataQuarantineRecord(
                        filename: fileURL.lastPathComponent,
                        observedFileSize: values.size,
                        observedFileModificationDate: values.modified,
                        errorDescription: String(describing: error),
                        lastAttemptedAt: now
                    )
                )
            }
        }

        let index = AgentSessionMetadataIndex(
            generatedAt: now,
            lastReconciledAt: now,
            entries: records.sortedForAgentSessionMetadataIndex(),
            quarantinedFiles: quarantinedFiles
        )
        try? await writeMetadataIndex(index, folder: folder)
        metadataIndexReconciledThisProcess.insert(key)
        #if DEBUG
            if let rebuildStartMS {
                restorePerfRecorder.log(
                    "agentSessionIndex.rebuild scannedSessionFiles=\(files.count) records=\(records.count) quarantined=\(quarantinedFiles.count) duration=\(restorePerfRecorder.formatElapsedMS(since: rebuildStartMS))"
                )
            }
        #endif
        return index
    }

    private func reconcileMetadataIndex(folder: URL) async throws -> AgentSessionMetadataIndex {
        try await rebuildMetadataIndex(folder: folder)
    }

    private func scheduleMetadataIndexReconciliationIfNeeded(
        folder: URL,
        delaySeconds: TimeInterval = 0,
        reason: String = "metadataIndexBackfill",
        workspaceID: UUID? = nil
    ) {
        let key = canonicalMetadataFolderKey(folder)
        let alreadyReconciled = metadataIndexReconciledThisProcess.contains(key)
        let existingTaskState = metadataIndexReconciliationTasksByFolder[key]
        let alreadyScheduled = existingTaskState != nil
        let effectiveDelaySeconds = max(delaySeconds, 0)
        let promotesDelayedReconciliation = existingTaskState.map {
            $0.delaySeconds > 0 && effectiveDelaySeconds == 0
        } ?? false
        let willSchedule = !alreadyReconciled && (!alreadyScheduled || promotesDelayedReconciliation)
        #if DEBUG
            restorePerfRecorder.event(
                "agentSessionIndex.reconcileScheduled",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(workspaceID),
                    "delayMS": "\(Int((effectiveDelaySeconds * 1000).rounded()))",
                    "reason": reason,
                    "alreadyScheduled": "\(alreadyScheduled)",
                    "alreadyReconciled": "\(alreadyReconciled)",
                    "scheduled": "\(willSchedule)"
                ]
            )
        #endif
        guard willSchedule else { return }
        if promotesDelayedReconciliation {
            existingTaskState?.task.cancel()
        }
        let taskID = UUID()
        let task = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await reconcileMetadataIndexInBackground(
                folder: folder,
                delaySeconds: effectiveDelaySeconds,
                taskID: taskID
            )
        }
        metadataIndexReconciliationTasksByFolder[key] = MetadataIndexReconciliationTaskState(
            id: taskID,
            task: task,
            delaySeconds: effectiveDelaySeconds
        )
    }

    private func reconcileMetadataIndexInBackground(
        folder: URL,
        delaySeconds: TimeInterval = 0,
        taskID: UUID
    ) async {
        let key = canonicalMetadataFolderKey(folder)
        defer {
            if metadataIndexReconciliationTasksByFolder[key]?.id == taskID {
                metadataIndexReconciliationTasksByFolder.removeValue(forKey: key)
            }
        }
        if delaySeconds > 0 {
            let nanoseconds = UInt64(min(delaySeconds, Double(UInt64.max) / 1_000_000_000) * 1_000_000_000)
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
                try Task.checkCancellation()
            } catch {
                return
            }
        }
        do {
            _ = try await reconcileMetadataIndex(folder: folder)
        } catch {
            // Best-effort: session files remain authoritative, and explicit force-reconcile can repair later.
        }
    }

    private func metadataIndex(
        for workspace: WorkspaceModel,
        mode: AgentSessionMetadataIndexLoadMode
    ) async throws -> AgentSessionMetadataIndex? {
        guard let folder = try existingAgentSessionsFolder(for: workspace) else { return nil }
        switch mode {
        case .fast:
            return await readMetadataIndexIfAvailable(folder: folder)
        case .backfillIfMissing:
            if let index = await readMetadataIndexIfAvailable(folder: folder) {
                scheduleMetadataIndexReconciliationIfNeeded(folder: folder)
                return index
            }
            return try await rebuildMetadataIndex(folder: folder)
        case .forceReconcile:
            return try await reconcileMetadataIndex(folder: folder)
        }
    }

    func fastMetadataRecordsIfAvailable(for workspace: WorkspaceModel) async throws -> FastMetadataRecordsResult? {
        guard let folder = try existingAgentSessionsFolder(for: workspace) else { return nil }
        let key = canonicalMetadataFolderKey(folder)
        if let cached = metadataIndexCacheByFolder[key] {
            guard cached.schemaVersion == AgentSessionMetadataIndex.currentSchemaVersion else {
                invalidateMetadataIndexCache(forFolderKey: key)
                return nil
            }
            return FastMetadataRecordsResult(
                records: cached.entries.sortedForAgentSessionMetadataIndex(),
                source: .memoryIndex
            )
        }

        guard let index = readMetadataIndexFromDisk(folder: folder, key: key) else { return nil }
        return FastMetadataRecordsResult(
            records: index.entries.sortedForAgentSessionMetadataIndex(), source: .diskIndex
        )
    }

    /// Freezes a read-only candidate set. Index membership does not authorize a mutation;
    /// an actionable candidate must still pass `ownedSubagentHeader` at admission.
    func ownedSubagentCensus(
        ownerID: UUID, workspace: WorkspaceModel, checkBudget: @Sendable () throws -> Void
    ) async throws -> [UUID] {
        try checkBudget()
        guard let folder = try existingAgentSessionsFolder(for: workspace) else { return [] }
        var candidates = Set<UUID>()
        var indexedFilenames = Set<String>()
        if let index = try await fastMetadataRecordsIfAvailable(for: workspace) {
            for record in index.records {
                try checkBudget()
                guard record.workspaceID == workspace.id, record.filename == agentSessionFilename(for: record.id) else { continue }
                indexedFilenames.insert(record.filename)
                if record.id != ownerID, record.ownedSubagentOf == ownerID,
                   canonicalAgentSessionFile(folder.appendingPathComponent(record.filename), in: folder) != nil
                {
                    candidates.insert(record.id)
                }
            }
        }
        // A payload may reach disk before its index row. Verify coverage without hydrating
        // transcripts or rebuilding the index; only uncovered canonical files need a header read.
        let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        for entry in entries {
            try checkBudget()
            guard !indexedFilenames.contains(entry.lastPathComponent),
                  let candidate = canonicalAgentSessionFile(entry, in: folder), candidate.sessionID != ownerID else { continue }
            let header = try await loadAgentSessionStub(from: candidate.fileURL, recoverMissingMetadata: false, persistRecoveredMetadata: false)
            if header.id == candidate.sessionID, header.workspaceID == workspace.id, header.ownedSubagentOf == ownerID {
                candidates.insert(candidate.sessionID)
            }
        }
        let ordered = candidates.sorted { $0.uuidString < $1.uuidString }
        try checkBudget()
        return ordered
    }

    func ownedSubagentHeader(
        sessionID: UUID, ownerID: UUID, workspace: WorkspaceModel
    ) async throws -> AgentSession? {
        guard sessionID != ownerID, let folder = try existingAgentSessionsFolder(for: workspace),
              let candidate = canonicalAgentSessionFile(agentSessionFileURL(id: sessionID, in: folder), in: folder)
        else { return nil }
        let header = try await loadAgentSessionStub(from: candidate.fileURL, recoverMissingMetadata: false, persistRecoveredMetadata: false)
        guard header.id == sessionID, header.workspaceID == workspace.id, header.ownedSubagentOf == ownerID else { return nil }
        return header
    }

    func metadataRecordForSessionID(_ id: UUID, for workspace: WorkspaceModel) async throws -> AgentSessionMetadataRecord? {
        // Exact metadata lookup is a read, including for a workspace with no sessions directory.
        // Oversight uses it before consent; it must not create folders or normalize saved state.
        let folder = resolvedWorkspaceFolderURL(for: workspace).appendingPathComponent("AgentSessions")
        let fileURL = agentSessionFileURL(id: id, in: folder)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        let stub = try await loadAgentSessionStub(
            from: fileURL,
            recoverMissingMetadata: false,
            persistRecoveredMetadata: false
        )
        return metadataRecord(from: stub, fileURL: fileURL)
    }

    private func metadataRecords(
        for workspace: WorkspaceModel,
        limit: Int? = nil,
        verifyInventory: Bool = false
    ) async throws -> [AgentSessionMetadataRecord] {
        var index = try await metadataIndex(for: workspace, mode: .backfillIfMissing)
        if verifyInventory, let current = index, let folder = try existingAgentSessionsFolder(for: workspace),
           try metadataIndexNeedsFilenameReconciliation(current, folder: folder)
        {
            index = try await reconcileMetadataIndex(folder: folder)
        }
        let records = index?.entries.sortedForAgentSessionMetadataIndex() ?? []
        guard let limit else { return records }
        return Array(records.prefix(max(limit, 0)))
    }

    func indexedAgentSessionMetadataRecords(
        for workspace: WorkspaceModel,
        verifyInventory: Bool = false
    ) async throws -> [AgentSessionMetadataRecord] {
        try await metadataRecords(for: workspace, verifyInventory: verifyInventory)
    }

    func sidebarStreamMetadataRecords(for workspace: WorkspaceModel) async throws -> [AgentSessionMetadataRecord] {
        guard let folder = try existingAgentSessionsFolder(for: workspace) else { return [] }
        if let index = await readMetadataIndexIfAvailable(folder: folder) {
            scheduleMetadataIndexReconciliationIfNeeded(
                folder: folder,
                delaySeconds: Self.sidebarStreamMetadataIndexReconciliationDelaySeconds,
                reason: "sidebarStreamHotIndex",
                workspaceID: workspace.id
            )
            return index.entries.sortedForAgentSessionMetadataIndex()
        }
        let index = try await rebuildMetadataIndex(folder: folder)
        return index.entries.sortedForAgentSessionMetadataIndex()
    }

    /// Prepares a retired workspace's session copies without changing either storage tree.
    /// The coordinator prepares Chat sidecars too before allowing either family to write.
    func prepareWorkspaceSessionRehome(
        from sourceWorkspace: WorkspaceModel,
        to destinationWorkspace: WorkspaceModel
    ) async throws -> WorkspaceSessionSidecarPreparedBatch? {
        let sourceWorkspaceDirectory = resolvedWorkspaceFolderURL(for: sourceWorkspace)
        let destinationWorkspaceDirectory = resolvedWorkspaceFolderURL(for: destinationWorkspace)
        let sourceFolder = sourceWorkspaceDirectory
            .appendingPathComponent("AgentSessions", isDirectory: true)
            .standardizedFileURL
        let destinationFolder = destinationWorkspaceDirectory
            .appendingPathComponent("AgentSessions", isDirectory: true)
            .standardizedFileURL
        try WorkspaceSessionSidecarMigration.validateDistinctSessionFolders(
            source: sourceFolder,
            destination: destinationFolder
        )
        let sourceFiles = try WorkspaceSessionSidecarMigration.sessionFileURLs(
            in: sourceFolder,
            prefix: "AgentSession-"
        )

        for sourceURL in sourceFiles {
            await diskWriter.waitUntilIdle(for: sourceURL.standardizedFileURL)
            let destinationURL = destinationFolder
                .appendingPathComponent(sourceURL.lastPathComponent)
                .standardizedFileURL
            await diskWriter.waitUntilIdle(for: destinationURL)
        }
        try WorkspaceSessionSidecarMigration.validateDistinctSessionFolders(
            source: sourceFolder,
            destination: destinationFolder
        )
        let prepared = try WorkspaceSessionSidecarMigration.prepareCopies(
            from: sourceFolder,
            to: destinationFolder,
            filenamePrefix: "AgentSession-",
            canonicalWorkspaceID: destinationWorkspace.id
        )

        return WorkspaceSessionSidecarPreparedBatch(
            sourceFolder: sourceFolder,
            destinationFolder: destinationFolder,
            filenamePrefix: "AgentSession-",
            copies: prepared
        )
    }

    /// Commits one already-preflighted Agent batch. Source files remain untouched, and the metadata
    /// index is rebuilt only after every prepared destination write succeeds.
    func commitWorkspaceSessionRehome(
        _ batch: WorkspaceSessionSidecarPreparedBatch
    ) async throws {
        for copy in batch.copies {
            let destinationURL = copy.destinationURL.standardizedFileURL
            guard !deletedSessionFileURLs.contains(destinationURL) else {
                let rawID = destinationURL.deletingPathExtension().lastPathComponent
                    .replacingOccurrences(of: "AgentSession-", with: "")
                guard let sessionID = UUID(uuidString: rawID) else {
                    throw WorkspaceSessionSidecarMigrationError.invalidSessionFile(destinationURL)
                }
                throw AgentSessionDataError.sessionDeleted(sessionID)
            }
        }
        try await diskWriter.commitPreparedWorkspaceSessionSidecarBatch(batch)
        guard !batch.copies.isEmpty else { return }
        do {
            for copy in batch.copies {
                let destinationURL = copy.destinationURL.standardizedFileURL
                let rawID = destinationURL.deletingPathExtension().lastPathComponent
                    .replacingOccurrences(of: "AgentSession-", with: "")
                guard let sessionID = UUID(uuidString: rawID) else {
                    throw WorkspaceSessionSidecarMigrationError.invalidSessionFile(destinationURL)
                }
                try await discardSaveIfSessionWasDeleted(
                    sessionID,
                    fileURL: destinationURL,
                    folder: batch.destinationFolder
                )
            }
            _ = try await reconcileMetadataIndex(folder: batch.destinationFolder)
        } catch {
            // The files are already published here, so failing without withdrawing them would leave
            // exactly the half-merged canonical workspace that a later family's rejection would.
            await rollbackWorkspaceSessionRehome(batch)
            throw error
        }
    }

    /// Withdraws an Agent batch this service already committed, after a later step of the same
    /// consolidation failed.
    ///
    /// Returns the destinations that could not be returned to their pre-commit state, so the
    /// coordinator can disclose the residue instead of reporting a clean skip.
    @discardableResult
    func rollbackWorkspaceSessionRehome(
        _ batch: WorkspaceSessionSidecarPreparedBatch
    ) async -> [URL] {
        let unresolved = await diskWriter.rollbackPreparedWorkspaceSessionSidecarBatch(batch)
        guard batch.copies.contains(where: \.destinationState.requiresWrite) else {
            return unresolved
        }
        // The metadata index is derived from the destination folder, so it keeps advertising the
        // withdrawn sessions until it is rebuilt.
        _ = try? await reconcileMetadataIndex(folder: batch.destinationFolder)
        return unresolved
    }

    // MARK: - Public API

    enum SaveDurability {
        case allowCoalescing
        case requireOwnCommit
    }

    enum StrictSaveError: Error {
        case superseded
        case accountBindingNotWritable
    }

    /// Strict success proves this submission received a writer receipt, not that its data
    /// remains current. The caller must still revalidate admission before use.
    /// Save an AgentSession for a given workspace, returning the file URL on success.
    func saveAgentSession(
        _ session: AgentSession,
        for workspace: WorkspaceModel,
        preparation: SavePreparation = .canonicalize,
        trustedCanonicalItemCount: Int? = nil,
        durability: SaveDurability = .allowCoalescing
    ) async throws -> URL {
        guard !session.subscriptionAccountBinding.blocksProviderOperations else {
            throw StrictSaveError.accountBindingNotWritable
        }
        if durability == .requireOwnCommit { try Task.checkCancellation() }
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
        let freshEncoder = JSONEncoder()
        let data = try freshEncoder.encode(sessionToSave)
        try await persistSessionAndMetadata(
            sessionToSave,
            encodedData: data,
            fileURL: fileURL,
            folder: agentSessionsFolder,
            isLoadRepair: false,
            durability: durability
        )
        if durability == .requireOwnCommit { try Task.checkCancellation() }
        return fileURL
    }

    func renameAgentSession(
        id: UUID,
        to newName: String,
        for workspace: WorkspaceModel
    ) async throws {
        let validatedName = AgentSession.validatedName(newName)
        guard !validatedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard var session = try await loadAgentSession(id: id, for: workspace) else { return }
        guard session.name != validatedName else { return }
        session.name = validatedName
        _ = try await saveAgentSession(session, for: workspace)
    }

    /// Filename refusal stays outside the load-failure wrapper; physical reads retain it.
    private func validatedSessionData(from fileURL: URL) throws -> Data {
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

    /// Read-only history presentation. Unlike runtime restoration this must not repair the
    /// payload/index, reconcile worktrees, allocate a writer, or create missing storage.
    func readSavedConversation(id: UUID, workspaceID: UUID, directory: URL) throws -> AgentSession? {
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
        return session
    }

    /// Load an AgentSession from disk.
    func loadAgentSession(from fileURL: URL) async throws -> AgentSession {
        let data = try validatedSessionData(from: fileURL)
        do {
            let session = try decoder.decode(AgentSession.self, from: data)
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
            if let persistedSession = persistedSessionToRewrite {
                let encoded = try encoder.encode(persistedSession)
                try await persistSessionAndMetadata(
                    persistedSession,
                    encodedData: encoded,
                    fileURL: fileURL,
                    folder: fileURL.deletingLastPathComponent(),
                    isLoadRepair: true
                )
            } else {
                try await persistLoadedMetadataIfIndexPresent(runtimeSession, fileURL: fileURL, observedData: data)
            }
            return runtimeSession
        } catch {
            throw AgentSessionDataError.loadFailed(error)
        }
    }

    /// Load a lightweight AgentSession suitable for session lists without decoding full items.
    func loadAgentSessionStub(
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
                        let encoded = try encoder.encode(persistedSession)
                        try await persistSessionAndMetadata(
                            persistedSession,
                            encodedData: encoded,
                            fileURL: fileURL,
                            folder: fileURL.deletingLastPathComponent(),
                            isLoadRepair: true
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
    func listAgentSessions(for workspace: WorkspaceModel) async throws -> [URL] {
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
    func listAgentSessionsMeta(
        for workspace: WorkspaceModel,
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
    func resolveAgentSessionID(
        reference: String,
        for workspace: WorkspaceModel
    ) async throws -> UUID? {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let uuid = UUID(uuidString: trimmed) else { return nil }
        return try await loadAgentSession(id: uuid, for: workspace) != nil ? uuid : nil
    }

    func loadAgentSession(
        reference: String,
        for workspace: WorkspaceModel
    ) async throws -> AgentSession? {
        guard let sessionID = try await resolveAgentSessionID(reference: reference, for: workspace) else {
            return nil
        }
        return try await loadAgentSession(id: sessionID, for: workspace)
    }

    /// Load an agent session by ID without scanning the session directory.
    func loadAgentSession(id: UUID, for workspace: WorkspaceModel) async throws -> AgentSession? {
        guard let agentSessionsFolder = try existingAgentSessionsFolder(for: workspace) else { return nil }
        let filename = "AgentSession-\(id.uuidString).json"
        let fileURL = agentSessionsFolder.appendingPathComponent(filename)

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }

        return try await loadAgentSession(from: fileURL)
    }

    /// Delete a particular agent session file.
    ///
    /// The file must be attributable to a session UUID before anything irreversible happens: the
    /// deletion fence is keyed by session, and deleting a transcript we cannot name would leave
    /// oversight unable to revoke grants or clear saved intent for it.
    func deleteAgentSessionFile(_ fileURL: URL) async throws {
        let fileURL = fileURL.standardizedFileURL
        let folder = fileURL.deletingLastPathComponent()
        let filename = fileURL.lastPathComponent
        guard let parsedID = agentSessionID(fromFilename: filename) else {
            throw AgentSessionDataError.invalidFilename(filename)
        }
        try await deleteSessionFileDurably(sessionID: parsedID, fileURL: fileURL)
        await removeMetadataRecords(
            matching: { record in
                record.filename == filename || record.id == parsedID
            },
            folder: folder
        )
    }

    /// Delete an agent session by ID.
    func deleteAgentSession(id: UUID, for workspace: WorkspaceModel) async throws {
        // An absent file still needs the durable deletion fence against a concurrent first save.
        // Resolve its identity without creating a folder merely to admit that tombstone.
        let agentSessionsFolder = resolvedWorkspaceFolderURL(for: workspace).appendingPathComponent("AgentSessions")
        let filename = agentSessionFilename(for: id)
        let fileURL = agentSessionsFolder.appendingPathComponent(filename).standardizedFileURL

        try await deleteSessionFileDurably(sessionID: id, fileURL: fileURL)
        await removeMetadataRecords(matching: { $0.id == id || $0.filename == filename }, folder: agentSessionsFolder)
    }

    func deleteAgentSessions(forComposeTabID tabID: UUID, for workspace: WorkspaceModel) async throws {
        let failures = await deleteAgentSessions(forComposeTabIDs: [tabID], for: workspace)
        if let failure = failures[tabID] {
            throw failure
        }
    }

    func deleteAgentSessions(
        forComposeTabIDs tabIDs: Set<UUID>,
        for workspace: WorkspaceModel
    ) async -> [UUID: Error] {
        guard !tabIDs.isEmpty else { return [:] }
        let agentSessionsFolder: URL
        do {
            guard let existingFolder = try existingAgentSessionsFolder(for: workspace) else { return [:] }
            agentSessionsFolder = existingFolder
        } catch {
            return Dictionary(uniqueKeysWithValues: tabIDs.map { ($0, error) })
        }

        // Standardized path → exact session identity and owning compose tab. Every candidate is
        // identity-checked before any file for that tab is deleted, so a malformed record cannot
        // leave oversight unable to fence the session that actually owned the transcript.
        var candidateByPath: [String: (sessionID: UUID, fileURL: URL, tabID: UUID)] = [:]
        var validationFailures: [UUID: Error] = [:]
        func note(sessionID: UUID, fileURL: URL, tabID: UUID) {
            let standardized = fileURL.standardizedFileURL
            let invalidFilename = AgentSessionDataError.invalidFilename(standardized.lastPathComponent)
            guard let filenameSessionID = agentSessionID(fromFilename: standardized.lastPathComponent),
                  filenameSessionID == sessionID
            else {
                validationFailures[tabID] = invalidFilename
                return
            }
            if let existing = candidateByPath[standardized.path],
               existing.sessionID != sessionID || existing.tabID != tabID
            {
                validationFailures[existing.tabID] = invalidFilename
                validationFailures[tabID] = invalidFilename
                return
            }
            candidateByPath[standardized.path] = (sessionID, standardized, tabID)
        }

        let files: [URL]
        do {
            files = try await listAgentSessions(for: workspace)
        } catch {
            return Dictionary(uniqueKeysWithValues: tabIDs.map { ($0, error) })
        }
        for fileURL in files {
            guard
                let canonicalFile = canonicalAgentSessionFile(fileURL, in: agentSessionsFolder),
                let stub = try? await loadAgentSessionStub(
                    from: canonicalFile.fileURL,
                    recoverMissingMetadata: false,
                    persistRecoveredMetadata: false
                ),
                stub.id == canonicalFile.sessionID,
                let tabID = stub.composeTabID,
                tabIDs.contains(tabID)
            else { continue }
            note(sessionID: stub.id, fileURL: canonicalFile.fileURL, tabID: tabID)
        }

        var failures = validationFailures
        for candidate in candidateByPath.values.sorted(by: { $0.fileURL.path < $1.fileURL.path }) {
            // A tab with any identity ambiguity is left wholly untouched. Other tabs in the same
            // upstream batch remain independently deletable and independently report failures.
            guard validationFailures[candidate.tabID] == nil else { continue }
            do {
                try await deleteSessionFileDurably(
                    sessionID: candidate.sessionID,
                    fileURL: candidate.fileURL,
                    origin: .current
                )
            } catch {
                failures[candidate.tabID] = error
            }
        }
        let successfulTabIDs = tabIDs.subtracting(failures.keys)
        await removeMetadataRecords(
            matching: { record in
                record.composeTabID.map { successfulTabIDs.contains($0) } == true
            },
            folder: agentSessionsFolder
        )
        return failures
    }

    struct OwnedSubagentBecameActive: Error {}

    struct OwnedSubagentDeletionResult {
        var deleted: [UUID] = []
        var skippedActive = 0
        var failedSessionID: UUID?
        var indexWriteFailed = false
        var stoppedEarly = false
    }

    /// The caller supplies the frozen admission order and rechecks its runtime/carrier proof
    /// at the destructive fence. Only confirmed unlinks are published to the index.
    func deleteOwnedSubagents(
        _ sessionIDs: [UUID], ownerID: UUID, workspace: WorkspaceModel,
        deadline: ContinuousClock.Instant,
        commitIsCurrent: @escaping @MainActor @Sendable (UUID) throws -> Bool = { _ in true },
        canUnlink: @escaping @Sendable (UUID) async throws -> Bool
    ) async throws -> OwnedSubagentDeletionResult {
        var result = OwnedSubagentDeletionResult()
        guard let first = sessionIDs.first else { return result }
        let clock = ContinuousClock()
        guard clock.now < deadline, !Task.isCancelled else {
            result.stoppedEarly = true
            return result
        }
        guard let folder = try existingAgentSessionsFolder(for: workspace) else {
            result.failedSessionID = first
            return result
        }
        for id in sessionIDs {
            guard !Task.isCancelled, clock.now < deadline else {
                result.stoppedEarly = true
                break
            }
            do {
                guard let header = try await ownedSubagentHeader(sessionID: id, ownerID: ownerID, workspace: workspace),
                      let fileURL = header.fileURL
                else { throw AgentSessionDestructiveCommitRefused() }
                try await deleteSessionFileDurably(sessionID: id, fileURL: fileURL, origin: .agentCleanup(ownerID), exactOwner: (ownerID, workspace.id), deadline: deadline, commitIsCurrent: { try commitIsCurrent(id) }, idleOnly: {
                    guard try await canUnlink(id) else { return false }
                    return clock.now < deadline
                })
                result.deleted.append(id)
            } catch is OwnedSubagentBecameActive {
                result.skippedActive += 1
            } catch {
                if clock.now >= deadline || Task.isCancelled {
                    result.stoppedEarly = true
                } else {
                    result.failedSessionID = id
                }
                break
            }
        }
        if !result.deleted.isEmpty {
            let ids = Set(result.deleted)
            let filenames = Set(ids.map { agentSessionFilename(for: $0) })
            defer {
                for filename in filenames {
                    pendingOwnedSubagentIndexPrunes.remove(folder.appendingPathComponent(filename).standardizedFileURL)
                }
            }
            do {
                try await pruneMetadataRecords(matching: { ids.contains($0.id) || filenames.contains($0.filename) }, folder: folder)
            } catch {
                result.indexWriteFailed = true
            }
        }
        return result
    }

    /// Admission precedes writer draining and irreversible removal. Failure clears only its own
    /// attempt; successful removal or an already-absent file commits the permanent fence before
    /// metadata cleanup or view-model teardown (see AgentSessionDeletionRegistry).
    private func deleteSessionFileDurably(
        sessionID: UUID, fileURL: URL, origin: AgentSessionDeletionOrigin = .current,
        exactOwner: (sessionID: UUID, workspaceID: UUID)? = nil,
        deadline: ContinuousClock.Instant? = nil,
        commitIsCurrent: (@MainActor @Sendable () throws -> Bool)? = nil,
        idleOnly: (@Sendable () async throws -> Bool)? = nil
    ) async throws {
        #if DEBUG
            if let testBeforeDeletionAdmissionHook {
                await testBeforeDeletionAdmissionHook(fileURL)
            }
        #endif
        // Admission must precede the local save fence. Already-admitted writes are drained, but
        // must remain durable while the destructive fence can still refuse this deletion.
        try AppProfileLocations.current.validateMetadataFile(fileURL)
        if let idleOnly, try await !idleOnly() { throw AgentSessionDestructiveCommitRefused() }
        let attempt = try await AgentSessionDurableDeletionReporter.beginDurableDeletion(
            sessionID: sessionID, origin: origin, admissionIsCurrent: commitIsCurrent
        )
        deletedSessionFileURLs.insert(fileURL)
        deletionAttemptsByFileURL[fileURL, default: DeletionAttempts()].activeCount += 1
        #if DEBUG
            let tombstoneWaiters = deletionTombstoneWaitersByURL.removeValue(forKey: fileURL) ?? []
            for waiter in tombstoneWaiters {
                waiter.resume()
            }
        #endif
        var fileRemoved = false
        do {
            if let idleOnly {
                guard try await idleOnly(),
                      await !diskWriter.hasPendingWrite(for: fileURL),
                      attachmentFileTasksByFileURL[fileURL]?.isEmpty != false
                else { throw AgentSessionDestructiveCommitRefused() }
                guard await MainActor.run(body: { OracleBackgroundInvocationRegistry.shared.isIdleForDeletion(sessionID) }) else {
                    throw OwnedSubagentBecameActive()
                }
            } else {
                await diskWriter.waitUntilIdle(for: fileURL)
                // Tombstone admission is closed, so this covers all source/destination image operations.
                let attachmentOperations = Array(attachmentFileTasksByFileURL[fileURL]?.values ?? [:].values)
                for operation in attachmentOperations {
                    await operation.value
                }
                let oracleDrain = await MainActor.run {
                    OracleBackgroundInvocationRegistry.shared.closeAll(sessionID: sessionID)
                }
                await oracleDrain.value
            }
            try Task.checkCancellation()
            if let fence = Self.destructiveCommitFence.get(), await !fence() {
                throw AgentSessionDestructiveCommitRefused()
            }
            if let exactOwner, let idleOnly {
                guard try await idleOnly(),
                      canonicalAgentSessionFile(fileURL, in: fileURL.deletingLastPathComponent())?.sessionID == sessionID
                else { throw AgentSessionDestructiveCommitRefused() }
                let header = try decoder.decode(AgentSessionHeader.self, from: validatedSessionData(from: fileURL))
                guard header.id == sessionID, header.workspaceID == exactOwner.workspaceID,
                      header.ownedSubagentOf == exactOwner.sessionID,
                      let deadline, let commitIsCurrent
                else { throw AgentSessionDestructiveCommitRefused() }
                try await MainActor.run {
                    try Task.checkCancellation()
                    guard try commitIsCurrent(), ContinuousClock().now < deadline else {
                        throw AgentSessionDestructiveCommitRefused()
                    }
                    try AppProfileLocations.current.validateMetadataFile(fileURL)
                    try FileManager.default.removeItem(at: fileURL)
                }
                fileRemoved = true
            } else if FileManager.default.fileExists(atPath: fileURL.path) {
                try AppProfileLocations.current.validateMetadataFile(fileURL)
                try FileManager.default.removeItem(at: fileURL)
                fileRemoved = true
            }
        } catch {
            finishDeletionAttempt(for: fileURL, committed: false)
            await AgentSessionDurableDeletionReporter.didFailDurableDeletion(attempt)
            throw error
        }
        // Publish the irreversible fact before the reporter hop: a late admitted write must be
        // withdrawn even while committed cleanup is suspended. A refused attempt never sets this.
        committedSessionDeletionFileURLs.insert(fileURL)
        if exactOwner != nil { pendingOwnedSubagentIndexPrunes.insert(fileURL) }
        await AgentSessionDurableDeletionReporter.didCommitDurableDeletion(attempt, fileRemoved: fileRemoved)
        let idleOnlyDeletion = exactOwner != nil
        await MainActor.run {
            if idleOnlyDeletion {
                OracleBackgroundInvocationRegistry.shared.removeIdleDeletedSession(sessionID)
            } else {
                OracleBackgroundInvocationRegistry.shared.removeSettledSession(sessionID)
            }
        }
        // Retained images belong to the committed session; a refused attempt never reaches here.
        AgentSessionAttachmentStore.removeSessionFolder(sessionID: sessionID, agentSessionsFolder: fileURL.deletingLastPathComponent())
        finishDeletionAttempt(for: fileURL, committed: true)
    }

    private func discardSaveIfSessionWasDeleted(
        _ sessionID: UUID,
        fileURL: URL,
        folder: URL
    ) async throws {
        guard committedSessionDeletionFileURLs.contains(fileURL) else { return }
        try AppProfileLocations.current.validateMetadataFile(fileURL)
        try? FileManager.default.removeItem(at: fileURL)
        if !pendingOwnedSubagentIndexPrunes.contains(fileURL) {
            await removeMetadataRecords(
                matching: { $0.id == sessionID || $0.filename == fileURL.lastPathComponent },
                folder: folder
            )
        }
        throw AgentSessionDataError.sessionDeleted(sessionID)
    }

    #if DEBUG
        func test_setWorkspaceRootOverride(_ root: URL?) {
            workspaceRootOverrideForTesting = root?.standardizedFileURL
        }

        func test_workspaceRootURL() -> URL {
            workspaceRootURL()
        }

        func test_setBeforeSessionWriteHook(_ hook: (@Sendable (URL) async -> Void)?) async {
            await diskWriter.test_setBeforeWriteHook(hook)
        }

        /// Holds a completed real write before its deletion/metadata completion checks.
        func test_setAfterSessionWriteHook(_ hook: (@Sendable (URL) async -> Void)?) {
            testAfterSessionWriteHook = hook
        }

        func test_pendingSessionWriteCount(for fileURL: URL) async -> Int {
            await diskWriter.test_pendingWriteCount(for: fileURL)
        }

        func test_pendingMetadataPublicationCount() -> Int {
            metadataPublicationsByURL.count
        }

        func test_setBeforeDeletionAdmissionHook(_ hook: (@Sendable (URL) async -> Void)?) {
            testBeforeDeletionAdmissionHook = hook
        }

        func test_setWorktreeMergeReconciliationHooks(
            _ hooks: AgentSessionWorktreeMergeReconciliationHooks?
        ) {
            testWorktreeMergeReconciliationHooks = hooks
        }

        func test_setBeforeLoadRepairWriteHook(_ hook: (@Sendable (URL) async -> Void)?) {
            testBeforeLoadRepairWriteHook = hook
        }

        /// Holds or fails real hydration preparation after its disk result is known (nil or payload);
        /// it never alters the prepared result. Fixtures must reset it to nil.
        func test_setAfterHydrationPrepareHook(_ hook: (@Sendable (UUID) async throws -> Void)?) {
            testAfterHydrationPrepareHook = hook
        }

        func runAfterHydrationPrepareHookForTesting(sessionID: UUID) async throws {
            try await testAfterHydrationPrepareHook?(sessionID)
        }

        func test_waitUntilDeletionTombstone(for fileURL: URL) async {
            let fileURL = fileURL.standardizedFileURL
            guard !deletedSessionFileURLs.contains(fileURL) else { return }
            await withCheckedContinuation { continuation in
                deletionTombstoneWaitersByURL[fileURL, default: []].append(continuation)
            }
        }

        /// Fixture producers must be retired first. Join complete session+metadata publications,
        /// attachment retention and any already-running reconciliation before removing sidecars.
        func test_drainWorkspaceSidecarIO(forAgentSessionsFolder folder: URL) async {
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

        func test_clearMetadataIndexCache(forAgentSessionsFolder folder: URL) {
            let key = canonicalMetadataFolderKey(folder)
            invalidateMetadataIndexCache(forFolderKey: key)
            metadataIndexReconciliationTasksByFolder[key]?.task.cancel()
            metadataIndexReconciliationTasksByFolder.removeValue(forKey: key)
            metadataIndexReconciledThisProcess.remove(key)
        }

        func test_metadataIndexWriteCount(forAgentSessionsFolder folder: URL) -> Int {
            metadataIndexWriteCountsByFolder[canonicalMetadataFolderKey(folder), default: 0]
        }

        func test_waitForMetadataIndexReconciliation(forAgentSessionsFolder folder: URL) async {
            let task = metadataIndexReconciliationTasksByFolder[canonicalMetadataFolderKey(folder)]?.task
            await task?.value
        }

        func test_pendingMetadataIndexUpdate(forAgentSessionsFolder folder: URL) -> Task<Void, Never>? {
            metadataIndexUpdateTasksByFolder[canonicalMetadataFolderKey(folder)]?.task
        }

        func test_markMetadataIndexReconciledThisProcess(forAgentSessionsFolder folder: URL) {
            metadataIndexReconciledThisProcess.insert(canonicalMetadataFolderKey(folder))
        }

        func test_cachedMetadataIndexEntryCount(forAgentSessionsFolder folder: URL) -> Int? {
            metadataIndexCacheByFolder[canonicalMetadataFolderKey(folder)]?.entries.count
        }

        func test_isMetadataIndexReconciliationScheduled(forAgentSessionsFolder folder: URL) -> Bool {
            metadataIndexReconciliationTasksByFolder[canonicalMetadataFolderKey(folder)] != nil
        }
    #endif

    // MARK: - Folder Helpers

    /// Reads and deletion of an absent history must not create folders or an empty index.
    private func existingAgentSessionsFolder(for workspace: WorkspaceModel) throws -> URL? {
        let folder = resolvedWorkspaceFolderURL(for: workspace).appendingPathComponent("AgentSessions")
        try AppProfileLocations.current.validateMetadataFile(folder)
        return FileManager.default.fileExists(atPath: folder.path) ? folder : nil
    }

    /// Creates (if needed) and returns the "AgentSessions" subfolder for an actual save.
    private func ensureAgentSessionsFolder(for workspace: WorkspaceModel) throws -> URL {
        let baseFolder = try workspaceFolderURL(for: workspace)
        let agentSessionsFolder = baseFolder.appendingPathComponent("AgentSessions")
        try AppProfileLocations.current.validateMetadataFile(agentSessionsFolder)

        if !FileManager.default.fileExists(atPath: agentSessionsFolder.path) {
            try FileManager.default.createDirectory(at: agentSessionsFolder, withIntermediateDirectories: true)
        }
        return agentSessionsFolder
    }

    private func workspaceRootURL() -> URL {
        #if DEBUG
            if let workspaceRootOverrideForTesting {
                return workspaceRootOverrideForTesting
            }
        #endif
        return Self.defaultWorkspaceRootURL()
    }

    private func resolvedWorkspaceFolderURL(for workspace: WorkspaceModel) -> URL {
        WorkspaceSessionSidecarMigration.workspaceDirectory(
            for: workspace,
            root: workspaceRootURL()
        )
    }

    /// Return the main folder for the workspace.
    private func workspaceFolderURL(for workspace: WorkspaceModel) throws -> URL {
        let workspaceDir = resolvedWorkspaceFolderURL(for: workspace)
        try AppProfileLocations.current.validateMetadataFile(workspaceDir)
        if !FileManager.default.fileExists(atPath: workspaceDir.path) {
            try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
        }
        return workspaceDir
    }
}
