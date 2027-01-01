import Foundation
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared

package extension AgentSessionDataService {
    // MARK: - Lightweight decode helpers

    internal struct LenientContextWindowCapacity: Decodable {
        let value: AgentContextWindowCapacity?

        init(from decoder: Decoder) throws {
            value = try? AgentContextWindowCapacity(from: decoder)
        }
    }

    /// Unknown or malformed modes decode as nil so one bad value cannot fail the header.
    internal struct LenientCodexInstructionMode: Decodable {
        let value: CodexThreadInstructionMode?

        init(from decoder: Decoder) throws {
            value = (try? String(from: decoder)).flatMap(CodexThreadInstructionMode.init(rawValue:))
        }
    }

    /// Match full-session decoding and retain unknown preset strings in lightweight loads.
    internal struct LenientCodexWindowString: Decodable {
        let value: String?

        init(from decoder: Decoder) throws {
            value = try? String(from: decoder)
        }
    }

    internal struct AgentSessionHeader: Decodable {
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
        let codexContextWindowSelection: LenientCodexWindowString?
        let codexWindowResumeThreadID: LenientCodexWindowString?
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

    func computeLastUserMessageAt(in items: [AgentChatItemPersist]) -> Date? {
        AgentTranscriptIO.lastUserInteractionDate(in: items.map { $0.toItem() })
    }

    func computeLastUserMessageAt(in transcript: AgentTranscript) -> Date? {
        AgentTranscriptIO.lastUserInteractionDate(in: transcript)
    }

    func computeProjectionCounts(in transcript: AgentTranscript) -> AgentTranscriptProjectionCounts {
        AgentTranscriptProjectionBuilder.projectionCounts(for: transcript)
    }

    struct NormalizedLoadedSession {
        package let runtimeSession: AgentSession
        package let persistedSessionToRewrite: AgentSession?

        package init(runtimeSession: AgentSession, persistedSessionToRewrite: AgentSession?) {
            self.runtimeSession = runtimeSession
            self.persistedSessionToRewrite = persistedSessionToRewrite
        }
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
        preserveProvidedValues: Bool,
        loadedProjectionCounts: AgentTranscriptProjectionCounts?
    ) -> PreparedSessionMetadata {
        if let transcript {
            let computedProjectionCounts = loadedProjectionCounts ?? computeProjectionCounts(in: transcript)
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

    func sessionPreparedForStorage(
        _ session: AgentSession,
        fileURL: URL? = nil,
        savedAt: Date? = nil,
        preparation: SavePreparation = .canonicalize,
        trustedCanonicalItemCount: Int? = nil
    ) -> AgentSession {
        // Live saves may carry reply-presentation counts, even for canonical transcripts.
        sessionPreparedForStorage(
            session, fileURL: fileURL, savedAt: savedAt, preparation: preparation,
            trustedCanonicalItemCount: trustedCanonicalItemCount, loadedProjectionCounts: nil
        )
    }

    private func sessionPreparedForStorage(
        _ session: AgentSession,
        fileURL: URL?,
        savedAt: Date?,
        preparation: SavePreparation,
        trustedCanonicalItemCount: Int?,
        loadedProjectionCounts: AgentTranscriptProjectionCounts?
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
            preserveProvidedValues: preparation == .alreadyCanonicalTranscript,
            loadedProjectionCounts: loadedProjectionCounts.flatMap { stored.transcript == session.transcript ? $0 : nil }
        )
        stored.itemCount = metadata.itemCount
        stored.transcriptProjectionCounts = metadata.transcriptProjectionCounts
        stored.lastUserMessageAt = metadata.lastUserMessageAt
        return stored
    }

    /// Pure cold-restore projection shared by read-only exports and runtime hydration.
    func normalizedRuntimeSession(_ session: AgentSession, fileURL: URL) -> AgentSession {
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
        let runtimeResult = normalizedTranscript.map(AgentTranscriptPolicyPipeline.runtimeTranscript)
        let runtimeTranscript = runtimeResult.map { AgentSessionRestoreSupport.sanitizeColdRestoredTranscript($0.transcript) }
        let runtimeWorkingItems = runtimeTranscript.map(AgentTranscriptIO.workingSourceItems(from:)) ?? workingItems
        var runtimeSession = session
        runtimeSession.serializationVersion = AgentSession.currentSerializationVersion
        runtimeSession.fileURL = fileURL
        runtimeSession.lastRunState = restoredLastRunStateRaw
        runtimeSession.transcript = runtimeTranscript
        runtimeSession.items = runtimeWorkingItems.map {
            AgentChatItemPersist(from: $0, sanitizeToolResults: false)
        }
        if let runtimeTranscript, let runtimeResult {
            let projectionCounts = runtimeTranscript == runtimeResult.transcript
                ? AgentTranscriptProjectionBuilder.projectionCounts(for: runtimeResult.projection)
                : computeProjectionCounts(in: runtimeTranscript)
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
        return runtimeSession
    }

    func normalizeLoadedSession(
        _ session: AgentSession,
        fileURL: URL
    ) -> NormalizedLoadedSession {
        let runtimeSession = normalizedRuntimeSession(session, fileURL: fileURL)
        let persistedSession = sessionPreparedForStorage(
            runtimeSession,
            fileURL: fileURL,
            savedAt: session.savedAt,
            preparation: .alreadyCanonicalTranscript,
            trustedCanonicalItemCount: runtimeSession.itemCount,
            loadedProjectionCounts: runtimeSession.transcriptProjectionCounts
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

    func finishMetadataPublication(for fileURL: URL) {
        guard var publication = metadataPublicationsByURL[fileURL] else { return }
        publication.activeCount -= 1
        metadataPublicationsByURL[fileURL] = publication.activeCount == 0 ? nil : publication
        #if DEBUG
            if publication.activeCount == 0 {
                testMetadataPublicationWaitersByURL.removeValue(forKey: fileURL)?.forEach { $0.resume() }
            }
        #endif
    }

    func acceptMetadataReceipt(_ receipt: AgentSessionDiskWriter.Receipt, fileURL: URL) -> Bool {
        guard var publication = metadataPublicationsByURL[fileURL],
              receipt.sequence >= publication.latestSequence
        else { return false }
        publication.latestSequence = receipt.sequence
        metadataPublicationsByURL[fileURL] = publication
        return true
    }

    /// Keep the original bytes before a load repair drops an invalid optional record.
    /// Failure aborts the load rather than silently destroying the only recovery copy.
    func preserveMalformedSelfCompactRecord(_ data: Data, from fileURL: URL) throws {
        let directory = fileURL.deletingLastPathComponent().appendingPathComponent(".self-compact-recovery", isDirectory: true)
        try AppProfileLocations.current.validateMetadataFile(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let backupURL = directory.appendingPathComponent("\(fileURL.lastPathComponent).\(UUID().uuidString).original")
        try data.write(to: backupURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
    }

    func reconcileLoadedWorktreeMergeOperations(
        _ operations: [AgentSessionWorktreeMergeOperation]
    ) async -> [AgentSessionWorktreeMergeOperation] {
        #if DEBUG
            let hooks = testWorktreeMergeReconciliationHooks ?? resolvedRuntimeDelegate.defaultWorktreeMergeReconciliationHooks()
        #else
            let hooks = resolvedRuntimeDelegate.defaultWorktreeMergeReconciliationHooks()
        #endif
        return await AgentSessionWorktreeMergeReconciler.reconcile(operations, hooks: hooks)
    }

    func ensureSessionWriteAllowed(_ sessionID: UUID, fileURL: URL) throws {
        let fileURL = fileURL.standardizedFileURL
        guard !deletedSessionFileURLs.contains(fileURL) else {
            throw AgentSessionDataError.sessionDeleted(sessionID)
        }
    }

    /// The ordinary save and load/recovery writebacks share this session-file/metadata fence.
    /// The preflight is repeated after the DEBUG gate because deletion can complete while a
    /// suspended load is waiting to resume; the post-write checks withdraw any write that crossed
    /// the deletion boundary and remove its derived metadata.
    func persistSessionAndMetadata(
        _ session: AgentSession,
        fileURL: URL,
        folder: URL,
        isLoadRepair: Bool,
        location: WorkspaceSessionLocation? = nil,
        repairSource: Data? = nil,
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
        let sessionID = session.id
        let receipt = try await diskWriter.enqueueAndWait(
            encode: { try JSONEncoder().encode(session) },
            url: fileURL, protectsSubscriptionBinding: true, location: location, isLoadRepair: isLoadRepair,
            queuedFiles: session.pendingComposerQueueRecovery?.flatMap(\.attachments) ?? []
        ) {
            try location?.validateAgent(sessionID)
            if let repairSource, try Data(contentsOf: fileURL, options: .mappedIfSafe) != repairSource {
                throw WorkspaceSessionLocation.Failure.unavailable
            }
        }
        #if DEBUG
            if let testAfterSessionWriteHook {
                await testAfterSessionWriteHook(fileURL)
            }
        #endif
        try await discardSaveIfSessionWasDeleted(session.id, fileURL: fileURL, folder: folder, location: location, receipt: receipt)
        try location?.validateAgent(sessionID)
        if let location { bindMetadataLocation(location, folder: folder) }
        if durability == .requireOwnCommit, receipt == nil { throw StrictSaveError.superseded }
        if let receipt {
            let record = AgentSessionMetadataRecord.record(
                from: session, fileURL: fileURL,
                observedFileSize: receipt.observedFileSize,
                observedFileModificationDate: receipt.observedFileModificationDate
            )
            await upsertMetadataRecord(record, folder: folder, fileURL: fileURL, receipt: receipt)
        }
        try await discardSaveIfSessionWasDeleted(session.id, fileURL: fileURL, folder: folder, location: location, receipt: receipt)
    }

    func persistLoadedMetadataIfIndexPresent(
        _ session: AgentSession,
        fileURL: URL,
        observedData: Data,
        location: WorkspaceSessionLocation?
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
            try location?.validateAgent(session.id)
            if let location { bindMetadataLocation(location, folder: folder) }
            await upsertMetadataRecordIfIndexPresent(session, fileURL: fileURL, receipt: receipt)
        }
        try await discardSaveIfSessionWasDeleted(session.id, fileURL: fileURL, folder: folder, location: location)
    }
}
