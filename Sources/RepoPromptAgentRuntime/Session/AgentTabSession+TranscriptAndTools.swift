import Foundation
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

package extension AgentTabSession {
    typealias ToolCorrelationScanResult = AgentToolCorrelationScanResult
    typealias ToolCorrelationIndexes = AgentToolCorrelationIndexes

    static func normalizedToolCorrelationName(_ toolName: String?) -> String {
        AgentToolCorrelationIndexes.normalizedToolName(toolName)
    }

    static func canonicalToolInvocationSignature(toolName: String?, argsJSON: String?) -> String {
        AgentToolCorrelationIndexes.canonicalInvocationSignature(toolName: toolName, argsJSON: argsJSON)
    }

    func indexedToolItemIndices(invocationID: UUID) -> [Int] {
        toolCorrelationIndexes.indexedItemIndices(invocationID: invocationID, in: items)
    }

    func indexedToolItemIndices(signature: String, pendingCallsOnly: Bool = false) -> [Int] {
        toolCorrelationIndexes.indexedItemIndices(signature: signature, pendingCallsOnly: pendingCallsOnly, in: items)
    }

    func indexedNilInvocationToolItemIndices(normalizedToolName: String) -> [Int] {
        toolCorrelationIndexes.indexedNilInvocationItemIndices(normalizedToolName: normalizedToolName, in: items)
    }

    func activeTurnToolItemIndices(
        where predicate: (AgentChatItem) -> Bool
    ) -> ToolCorrelationScanResult {
        toolCorrelationIndexes.activeTurnToolItemIndices(in: items, where: predicate)
    }

    private func syncNextSequenceIndexFromItems() {
        let maxSequenceIndex = items.map(\.sequenceIndex).max() ?? -1
        nextSequenceIndex = max(nextSequenceIndex, maxSequenceIndex + 1)
    }

    private enum SourceItemsDispatch {
        case silent
        case notify(AgentSourceItemsMutation)
    }

    typealias SourceItemPayloadUpdate = AgentSourceItemPayloadUpdate

    /// How a committed source-items change treats the retained local-input index's identity.
    private enum LocalInputIdentityDisposition {
        /// A genuine structural replacement: rotate the epoch; the canonical reseed owns all
        /// reconciliation and observers re-baseline rather than re-disclose history.
        case invalidate
        /// Working-suffix pruning is not canonical deletion: tracked identities survive and only
        /// their positions reconcile.
        case positionsOnly
        /// A bounded working-list batch, diffed against the current `items` (the pre-commit
        /// array): tracked items the batch removed mark their record deleted and retire any
        /// unsettled candidate, still-present tracked items reconcile content and position.
        /// Both reconciling dispositions invalidate instead when source-ID repair rekeys.
        case batchDiff
    }

    private func commitSourceItems(
        _ newItems: [AgentChatItem],
        dispatch: SourceItemsDispatch,
        payloadUpdate: SourceItemPayloadUpdate = .rebuildFromSource,
        localInputIdentity: LocalInputIdentityDisposition = .invalidate,
        diagnosticContext: String
    ) {
        let repair = repairedSourceItems(newItems, diagnosticContext: diagnosticContext)
        let repairedItems = repair.items
        let previousItemsByID: [UUID: AgentChatItem]? = if case .preserveUnchangedRows = payloadUpdate {
            Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        } else {
            nil
        }
        switch localInputIdentity {
        case .invalidate:
            invalidateLocalInputStructure()
        case .positionsOnly:
            if repair.didRepair {
                // Rekeyed item IDs are a genuine identity change; positions cannot be trusted.
                invalidateLocalInputStructure()
            } else {
                reconcileLocalInputWorkingPositions(repairedItems)
            }
        case .batchDiff:
            if repair.didRepair {
                // Rekeyed item IDs are a genuine identity change, not an in-place batch edit.
                invalidateLocalInputStructure()
            } else {
                reconcileLocalInputBatchDiff(from: items, to: repairedItems)
            }
        }
        suppressSourceItemsChanged = true
        items = repairedItems
        suppressSourceItemsChanged = false
        rebuildSourceItemDerivedState(payloadUpdate: payloadUpdate)
        if let previousItemsByID {
            // Unchanged summary rows cannot reconstruct their retained raw result. Re-inspect
            // only changed/new rows, after ID repair and live-ID pruning, before notifying.
            for item in items where previousItemsByID[item.id] != item {
                refreshEphemeralPayload(for: item)
            }
        }
        sourceItemsRevision &+= 1
        derivedTranscriptSyncState = nil
        if case let .notify(mutation) = dispatch {
            onSourceItemsChanged?(self, mutation)
        }
        notifySourceItemsCommitted()
    }

    private func repairedSourceItems(
        _ candidateItems: [AgentChatItem],
        diagnosticContext: String
    ) -> AgentSourceItemIDRepair.Result {
        let repair = AgentSourceItemIDRepair.repairDuplicateIDs(in: candidateItems)
        assert(repair.didRepair == (repair.items != candidateItems))
        if repair.didRepair {
            AgentSourceItemIDRepair.logDiagnostics(
                repair.diagnostics,
                context: "tab_session tab_id=\(tabID.uuidString) \(diagnosticContext)"
            )
        }
        return repair
    }

    @discardableResult
    func repairStoredSourceItemsIfNeeded(diagnosticContext: String) -> Bool {
        let repair = repairedSourceItems(items, diagnosticContext: diagnosticContext)
        guard repair.didRepair else { return false }
        suppressSourceItemsChanged = true
        items = repair.items
        suppressSourceItemsChanged = false
        return true
    }

    @discardableResult
    private func commitRepairedSourceItemsIfNeeded(
        _ candidateItems: [AgentChatItem],
        diagnosticContext: String
    ) -> Bool {
        let repair = AgentSourceItemIDRepair.repairDuplicateIDs(in: candidateItems)
        guard repair.didRepair else { return false }
        AgentSourceItemIDRepair.logDiagnostics(
            repair.diagnostics,
            context: "tab_session tab_id=\(tabID.uuidString) \(diagnosticContext)"
        )
        commitSourceItems(
            repair.items,
            dispatch: .notify(.structural),
            payloadUpdate: .preserveUnchangedRows,
            diagnosticContext: "\(diagnosticContext).commit"
        )
        return true
    }

    func rebuildSourceItemDerivedState(payloadUpdate: SourceItemPayloadUpdate = .rebuildFromSource) {
        // Direct items.didSet rebuilds without advancing sourceItemsRevision.
        uiState.codexAssistantCache = nil
        repairStoredSourceItemsIfNeeded(diagnosticContext: "rebuildSourceItemDerivedState")
        syncNextSequenceIndexFromItems()
        liveItemIDs = Set(items.map(\.id))
        switch payloadUpdate {
        case .rebuildFromSource:
            #if DEBUG
                test_fullRetentionPayloadMapScannedItemCount += items.count
            #endif
            replaceEphemeralToolResultPayloadMap(
                AgentSessionTranscriptBuilder.rebuildEphemeralToolResultPayloadMap(
                    from: items,
                    diagnosticContext: "tab_session tab_id=\(tabID.uuidString) rebuildSourceItemDerivedState"
                ),
                liveItemIDs: liveItemIDs
            )
        case .preserveSurvivingPayloads, .preserveUnchangedRows:
            replaceEphemeralToolResultPayloadMap(ephemeralToolResultPayloadByItemID, liveItemIDs: liveItemIDs)
        }
        rebuildToolCorrelationIndexes()
        assertSourceItemDerivedStateIsConsistent()
    }

    private func rebuildToolCorrelationIndexes() {
        toolCorrelationIndexes.rebuild(for: items, isRunActive: runState.isActive)
    }

    private func updateToolCorrelationIndexes(
        previousItem: AgentChatItem,
        updatedItem: AgentChatItem,
        at index: Int
    ) {
        toolCorrelationIndexes.update(
            previousItem: previousItem,
            updatedItem: updatedItem,
            at: index,
            items: items,
            isRunActive: runState.isActive
        )
    }

    private func appendToolCorrelationIndexes(for item: AgentChatItem, at index: Int) {
        toolCorrelationIndexes.append(item, at: index, isRunActive: runState.isActive)
    }

    private func reconcileIncrementalEphemeralPayload(
        previousItem: AgentChatItem?,
        updatedItem: AgentChatItem?
    ) {
        if let previousItem, previousItem.id != updatedItem?.id {
            liveItemIDs.remove(previousItem.id)
            ephemeralToolResultPayloads.setPayload(nil, for: previousItem.id)
        }
        guard let updatedItem else { return }
        liveItemIDs.insert(updatedItem.id)
        ephemeralToolResultPayloads.refresh(for: updatedItem)
    }

    private func refreshEphemeralPayload(for item: AgentChatItem) {
        ephemeralToolResultPayloads.refresh(for: item)
    }

    func replaceEphemeralToolResultPayloadMap(_ payloadByItemID: [UUID: String], liveItemIDs: Set<UUID>) {
        ephemeralToolResultPayloads.replaceMap(payloadByItemID, liveItemIDs: liveItemIDs)
    }

    func finishIncrementalSourceItemsMutation(
        _ mutation: AgentSourceItemsMutation
    ) {
        switch mutation {
        case let .replace(index, _, _), let .mutate(index, _):
            if items.indices.contains(index) { localInputIndex.replace(items[index], at: index) }
        default: break
        }
        sourceItemsRevision &+= 1
        derivedTranscriptSyncState = nil
        onSourceItemsChanged?(self, mutation)
        notifySourceItemsCommitted()
    }

    #if DEBUG
        func testAssertSourceItemDerivedStateIsConsistent() {
            assertSourceItemDerivedStateIsConsistent()
        }
    #endif

    private func assertSourceItemDerivedStateIsConsistent(
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
        #if DEBUG
            assert(liveItemIDs == Set(items.map(\.id)), "live item ID index desynchronized", file: file, line: line)
            assert(items.count == liveItemIDs.count, "duplicate live item IDs detected", file: file, line: line)
            assert(
                ephemeralToolResultPayloadByItemID.keys.allSatisfy { liveItemIDs.contains($0) },
                "ephemeral payload map contains non-live item IDs",
                file: file,
                line: line
            )
            assert(
                toolCorrelationIndexes == AgentToolCorrelationIndexes.make(
                    for: items,
                    activeTurnBoundaryOverride: runState.isActive ? toolCorrelationIndexes.activeTurnBoundary : nil
                ),
                "tool correlation index desynchronized",
                file: file,
                line: line
            )
        #endif
    }

    @discardableResult
    func mutateItemsBatch(
        mutation: AgentSourceItemsMutation = .structural,
        touchActivity: Bool = true,
        _ body: (inout [AgentChatItem]) -> Void
    ) -> Bool {
        let previousItems = items
        var updatedItems = previousItems
        body(&updatedItems)
        guard updatedItems != previousItems else { return false }
        commitSourceItems(
            updatedItems,
            dispatch: .notify(mutation),
            payloadUpdate: .preserveUnchangedRows,
            localInputIdentity: .batchDiff,
            diagnosticContext: "mutateItemsBatch"
        )
        if touchActivity {
            lastActivityAt = Date()
        }
        isDirty = true
        return true
    }

    typealias SilentItemReplacementReason = AgentSilentItemReplacementReason

    func setItemsSilently(_ items: [AgentChatItem], reason: SilentItemReplacementReason) {
        let payloadUpdate: SourceItemPayloadUpdate = switch reason {
        case .retentionCompaction:
            .preserveSurvivingPayloads
        case .pendingToolFinalizationRepair, .codexCommandStatusReconciliation:
            .preserveUnchangedRows
        case .persistedSessionHydration, .routeActivation, .clearedChat, .stressHarnessReset, .testOverride:
            .rebuildFromSource
        }
        setItemsSilently(items, reason: reason, payloadUpdate: payloadUpdate)
    }

    /// Reconcile compacted source items without re-inspecting payloads that the session already owns.
    /// Unlike hydration or ordinary replacement, surviving payloads and their revisions stay intact.
    /// Pruning uses repaired live IDs; a rekeyed duplicate never inherits another item's raw payload.
    func setItemsSilentlyForRetentionCompaction(_ items: [AgentChatItem]) {
        setItemsSilently(items, reason: .retentionCompaction)
    }

    /// Repair pending rows without discarding payloads owned by unchanged completed cards.
    /// Changed results are re-inspected so a terminal fallback cannot retain stale running output.
    func setItemsSilentlyForPendingToolFinalizationRepair(_ items: [AgentChatItem]) {
        setItemsSilently(items, reason: .pendingToolFinalizationRepair)
    }

    private func setItemsSilently(
        _ items: [AgentChatItem],
        reason: SilentItemReplacementReason,
        payloadUpdate: SourceItemPayloadUpdate
    ) {
        if reason == .persistedSessionHydration || reason == .routeActivation || reason == .clearedChat || reason == .stressHarnessReset {
            hostMarkerSequenceGeneration &+= 1
        }
        #if DEBUG
            if AgentTranscriptDebugInstrumentation.isEnabled {
                AgentTranscriptDebugInstrumentation.emitSessionItemsReplacement(.init(
                    reason: reason.rawValue,
                    previousItemCount: self.items.count,
                    newItemCount: items.count,
                    isEqual: self.items == items,
                    previousSignature: AgentTranscriptDebugInstrumentation.itemIdentitySignature(self.items),
                    newSignature: AgentTranscriptDebugInstrumentation.itemIdentitySignature(items)
                ))
            }
        #endif
        // `pendingToolFinalizationRepair` and `codexCommandStatusReconciliation` commit a mutated
        // copy of the working list — in-place repairs that must not cost tracked inputs their
        // epoch. Hydration, activation, clears and test overrides stay structural.
        let localInputIdentity: LocalInputIdentityDisposition = switch reason {
        case .retentionCompaction:
            .positionsOnly
        case .pendingToolFinalizationRepair, .codexCommandStatusReconciliation:
            .batchDiff
        case .persistedSessionHydration, .routeActivation, .clearedChat, .stressHarnessReset, .testOverride:
            .invalidate
        }
        // Retire superseded work before notifying observers. A finishing off-main refresh
        // already cleared its own task and must still publish the compacted result.
        pendingSourceItemsMutationSummary = nil
        pendingDerivedTranscriptRefreshReason = nil
        if reason != .retentionCompaction || derivedTranscriptRefreshTask != nil {
            derivedTranscriptRefreshGeneration &+= 1
        }
        derivedTranscriptRefreshTask?.cancel()
        derivedTranscriptRefreshTask = nil
        commitSourceItems(
            items,
            dispatch: .silent,
            payloadUpdate: payloadUpdate,
            localInputIdentity: localInputIdentity,
            diagnosticContext: "setItemsSilently reason=\(reason.rawValue)"
        )
    }

    @discardableResult
    func replaceItemSilentlyForRetentionCompaction(
        at index: Int,
        with compactedItem: AgentChatItem,
        retainedRawPayload: String
    ) -> Bool {
        guard items.indices.contains(index) else { return false }
        let previousItem = items[index]
        guard previousItem.id == compactedItem.id,
              previousItem != compactedItem,
              ephemeralToolResultPayloadByItemID[previousItem.id] == retainedRawPayload
        else {
            return false
        }

        suppressSourceItemsChanged = true
        items[index] = compactedItem
        suppressSourceItemsChanged = false
        nextSequenceIndex = max(nextSequenceIndex, compactedItem.sequenceIndex + 1)
        updateToolCorrelationIndexes(
            previousItem: previousItem,
            updatedItem: compactedItem,
            at: index
        )
        sourceItemsRevision &+= 1
        derivedTranscriptSyncState = nil
        #if DEBUG
            test_incrementalRetentionCompactionCount += 1
        #endif
        assertSourceItemDerivedStateIsConsistent()
        notifySourceItemsCommitted()
        return true
    }

    /// Compact any summary-only tool-result items in place and align
    /// `ephemeralToolResultPayloadByItemID` with the resulting live items.
    ///
    /// Used by captured-transcript apply paths so that when a stale captured
    /// presentation cannot be layered on top of newer live source items the
    /// live `toolResultJSON` is still reduced to its sanitized form (where
    /// policy requires it), the payload map only contains entries keyed by
    /// live item IDs, and stale payload entries for removed items are
    /// pruned. Mirrors the ephemeral-payload invariants that normal
    /// `AgentTabSession` mutation helpers preserve via `reconcileEphemeralPayloadMap`.
    func compactSummaryOnlyToolResultsAndAlignEphemeralPayloadMap() {
        if repairStoredSourceItemsIfNeeded(diagnosticContext: "compactSummaryOnlyToolResultsAndAlignEphemeralPayloadMap") {
            rebuildSourceItemDerivedState()
        }
        var alignedItems: [AgentChatItem] = []
        alignedItems.reserveCapacity(items.count)
        var alignedMap: [UUID: String] = [:]
        var itemsDidMutate = false
        for item in items {
            guard
                item.kind == .toolResult,
                let sanitized = AgentToolResultPersistencePolicy.sanitizedToolResult(for: item),
                sanitized.shouldRetainEphemeralRawPayload
            else {
                alignedItems.append(item)
                continue
            }
            let freshRetainedPayload: String? = {
                let raw = item.toolResultJSON?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let persisted = sanitized.resultJSON?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !raw.isEmpty,
                      raw != persisted,
                      !AgentTranscriptToolNormalizer.isSummaryOnly(raw: raw)
                else {
                    return nil
                }
                return raw
            }()
            let existingRetainedPayload: String? = {
                let payload = ephemeralToolResultPayloadByItemID[item.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !payload.isEmpty else { return nil }
                return payload
            }()
            var compactedItem = item
            if compactedItem.toolResultJSON != sanitized.resultJSON {
                compactedItem.toolResultJSON = sanitized.resultJSON
                itemsDidMutate = true
            }
            if compactedItem.text != sanitized.text {
                compactedItem.text = sanitized.text
                itemsDidMutate = true
            }
            if compactedItem.toolIsError != sanitized.toolIsError {
                compactedItem.toolIsError = sanitized.toolIsError
                itemsDidMutate = true
            }
            alignedItems.append(compactedItem)
            if let retainedPayload = freshRetainedPayload ?? existingRetainedPayload {
                alignedMap[compactedItem.id] = retainedPayload
            }
        }
        if itemsDidMutate {
            sourceItemsRevision &+= 1
            derivedTranscriptSyncState = nil
            suppressSourceItemsChanged = true
            items = alignedItems
            suppressSourceItemsChanged = false
            syncNextSequenceIndexFromItems()
            liveItemIDs = Set(alignedItems.map(\.id))
            rebuildToolCorrelationIndexes()
        }
        replaceEphemeralToolResultPayloadMap(alignedMap, liveItemIDs: liveItemIDs)
        assertSourceItemDerivedStateIsConsistent()
        if itemsDidMutate { notifySourceItemsCommitted() }
    }

    func clearDerivedTranscriptCaches() {
        transcript = .empty
        baseTranscriptProjection = .empty
        fullTranscriptProjection = .empty
        workingTranscriptProjection = .empty
        transcriptProjection = .empty
        turnProjectionCaches = [:]
        archivedTranscriptSnapshot = .empty
        isCompressedHistoryRevealed = false
        transcriptProjectionProtection = .none
        transcriptCanonicalVisibleRowCount = 0
        transcriptProjectionCounts = .zero
        transcriptAnalyticsSnapshot = .init()
        transcriptPerformanceSnapshot = .empty
        rawToolResultPayloadRenderRevisionByItemID = [:]
        derivedTranscriptSyncState = nil
        displayProjectionSyncState = nil
        displayProjectionTranscriptRevision = nil
    }

    /// Releases display-only projection caches for an inactive tab while keeping canonical
    /// `transcript`, `items`, `transcriptProjectionCounts`, and `transcriptAnalyticsSnapshot`
    /// intact. Reopening the tab transparently rebuilds display projections off-main.
    func evictDisplayProjections() {
        baseTranscriptProjection = .empty
        fullTranscriptProjection = .empty
        workingTranscriptProjection = .empty
        transcriptProjection = .empty
        turnProjectionCaches.removeAll(keepingCapacity: false)
        archivedTranscriptSnapshot = .empty
        displayProjectionSyncState = nil
        displayProjectionTranscriptRevision = nil
    }

    func replaceItems(_ items: [AgentChatItem]) {
        setItemsSilently(items, reason: .testOverride)
        pendingTurnRuntimeAnchors.removeAll()
        agentMessageRuntimeFootersByItemID.removeAll()
        deferredActiveAgentRunTimerRollback = nil
        pendingSourceItemsMutationSummary = nil
        onSourceItemsChanged?(self, .replaceAll)
        lastActivityAt = Date()
        isDirty = true
    }

    func reserveHostMarkerPlacement() -> AgentSessionLinkHostMarkerPlacement {
        defer { nextSequenceIndex += 1 }
        return .init(sequenceIndex: nextSequenceIndex, generation: hostMarkerSequenceGeneration)
    }

    /// A late acceptance can arrive after a marker moves from the live suffix into history.
    /// Let the transcript retire its identity with the last retained anchor.
    func containsHostMarkerID(_ id: UUID) -> Bool {
        if liveItemIDs.contains(id) { return true }
        if displayProjectionMatchesTranscript {
            return fullTranscriptProjection.rowAnchorIndex[id] != nil
        }
        return transcript.turns.contains { turn in
            turn.request?.id == id || turn.responseSpans.contains { span in
                span.activities.contains { $0.id == id }
            }
        }
    }

    @discardableResult
    func appendAcceptedHostMarker(_ marker: AgentChatItem, placement: AgentSessionLinkHostMarkerPlacement? = nil) -> Bool {
        guard marker.kind == .system, marker.text == AgentLaneUpdateDisplayAttribution.canonicalSystemText,
              !containsHostMarkerID(marker.id) else { return false }
        if let placement,
           placement.generation == hostMarkerSequenceGeneration,
           placement.sequenceIndex < nextSequenceIndex
        {
            let index = items.firstIndex { $0.sequenceIndex >= placement.sequenceIndex } ?? items.endIndex
            if index == items.endIndex || items[index].sequenceIndex != placement.sequenceIndex {
                var placed = marker
                placed.sequenceIndex = placement.sequenceIndex
                var ordered = items
                ordered.insert(placed, at: index)
                // A confirmed marker fills its original key without rekeying any already published row.
                commitSourceItems(
                    ordered, dispatch: .notify(.structural), payloadUpdate: .preserveUnchangedRows,
                    localInputIdentity: .positionsOnly, diagnosticContext: "acceptedACPHostMarker"
                )
                lastActivityAt = Date()
                isDirty = true
                return true
            }
        }
        // An accepted marker still belongs to this transcript after its reserved key is lost.
        appendItem(marker)
        return true
    }

    func appendItem(_ item: AgentChatItem) {
        if item.kind == .user, let owner = activeRunOwnership, claudeTerminalAnchor?.0 == owner {
            claudeTerminalAnchor = (owner, .exact(item.id))
        }
        var newItem = item
        newItem.sequenceIndex = nextSequenceIndex
        nextSequenceIndex += 1
        let candidateItems = items + [newItem]
        if commitRepairedSourceItemsIfNeeded(candidateItems, diagnosticContext: "appendItem") {
            if newItem.kind == .user, liveItemIDs.contains(newItem.id) {
                hasSentFirstMessage = true
                lastUserMessageAt = newItem.timestamp
            }
            lastActivityAt = Date()
            isDirty = true
            return
        }
        let appendedIndex = items.count
        suppressSourceItemsChanged = true
        items.append(newItem)
        suppressSourceItemsChanged = false
        reconcileIncrementalEphemeralPayload(previousItem: nil, updatedItem: newItem)
        appendToolCorrelationIndexes(for: newItem, at: appendedIndex)
        finishIncrementalSourceItemsMutation(.append(index: appendedIndex, itemKind: newItem.kind))
        // An observer can synchronously withdraw this optimistic input during append.
        if newItem.kind == .user, liveItemIDs.contains(newItem.id) {
            hasSentFirstMessage = true
            lastUserMessageAt = newItem.timestamp
        }
        lastActivityAt = Date()
        isDirty = true
    }

    func replaceItem(at index: Int, with updatedItem: AgentChatItem) {
        guard items.indices.contains(index) else { return }
        let previousItem = items[index]
        commitUpdatedItem(
            at: index,
            previous: previousItem,
            updated: updatedItem,
            mutation: .replace(index: index, previousKind: previousItem.kind, currentKind: updatedItem.kind),
            diagnosticContext: "replaceItem"
        )
    }

    private func commitUpdatedItem(
        at index: Int,
        previous previousItem: AgentChatItem,
        updated updatedItem: AgentChatItem,
        mutation: AgentSourceItemsMutation,
        diagnosticContext: String
    ) {
        guard updatedItem != previousItem else { return }
        if updatedItem.id != previousItem.id {
            var candidateItems = items
            candidateItems[index] = updatedItem
            if commitRepairedSourceItemsIfNeeded(candidateItems, diagnosticContext: diagnosticContext) {
                lastActivityAt = Date()
                isDirty = true
                return
            }
        }
        suppressSourceItemsChanged = true
        items[index] = updatedItem
        suppressSourceItemsChanged = false
        nextSequenceIndex = max(nextSequenceIndex, updatedItem.sequenceIndex + 1)
        reconcileIncrementalEphemeralPayload(previousItem: previousItem, updatedItem: updatedItem)
        updateToolCorrelationIndexes(previousItem: previousItem, updatedItem: updatedItem, at: index)
        finishIncrementalSourceItemsMutation(previousItem.id == updatedItem.id ? mutation : .structural)
        lastActivityAt = Date()
        isDirty = true
    }

    func mutateItem(at index: Int, _ mutate: (inout AgentChatItem) -> Void) {
        guard items.indices.contains(index) else { return }
        let previousItem = items[index]
        var updatedItem = previousItem
        mutate(&updatedItem)
        commitUpdatedItem(
            at: index,
            previous: previousItem,
            updated: updatedItem,
            mutation: .mutate(index: index, itemKind: updatedItem.kind),
            diagnosticContext: "mutateItem"
        )
    }

    /// Fast-path streaming append for an active assistant bubble. Avoids retaining a pre-mutation
    /// copy for O(N) string equality or re-scanning duplicate IDs when only `.text` grows.
    @discardableResult
    func appendAssistantText(_ delta: String, at index: Int) -> Bool {
        guard !delta.isEmpty,
              items.indices.contains(index),
              items[index].kind == .assistant,
              items[index].isStreaming
        else {
            return false
        }
        suppressSourceItemsChanged = true
        items[index].text += delta
        suppressSourceItemsChanged = false
        nextSequenceIndex = max(nextSequenceIndex, items[index].sequenceIndex + 1)
        finishIncrementalSourceItemsMutation(.mutate(index: index, itemKind: .assistant))
        lastActivityAt = Date()
        isDirty = true
        return true
    }

    /// A rebuilt working transcript preserves unmatched full turns. Only discard an exact
    /// request that still has the empty response created during optimistic import.
    func hasUnansweredTail(matching item: AgentChatItem) -> Bool {
        guard item.kind == .user, let tail = transcript.turns.last, tail.retentionTier == .full,
              tail.conclusionActivityID == nil, tail.request == AgentTranscriptRequestAnchor(from: item)
        else { return false }
        guard let span = tail.responseSpans.first else { return true }
        return tail.responseSpans.count == 1 && span.activities.isEmpty && span.providerTurnID == nil
            && span.collapsedSummary == nil
    }

    @discardableResult
    func removeItem(at index: Int, unwrittenRunID: UUID? = nil) -> AgentChatItem? {
        guard items.indices.contains(index) else { return nil }
        let removed = items[index]
        localInputIndex.remove(at: index, itemID: removed.id)
        for token in Array(localComposerCandidates.keys) {
            guard var candidate = localComposerCandidates[token] else { continue }
            if candidate.itemID == removed.id { localComposerCandidates.removeValue(forKey: token) }
            else if let position = candidate.position, position > index {
                candidate.position = position - 1
                localComposerCandidates[token] = candidate
            }
        }
        suppressSourceItemsChanged = true
        items.remove(at: index)
        suppressSourceItemsChanged = false
        // A rolled-back optimistic user turn never became a retained local submission.
        // Keep provider-accepted evidence if a later UI cleanup removes its bubble.
        automationTurnAudit.removeAll { $0.turnID == removed.id && !$0.providerTurnAccepted }
        let tailRunID = transcript.turns.last?.responseSpans.first?.runID
        let matchesUnwrittenTail = tailRunID == nil || (unwrittenRunID != nil && tailRunID == unwrittenRunID)
        if index == items.count, removed.kind == .user, removed.userInputOrigin == nil, !removed.hasNonLocalProvenance,
           !automationTurnAudit.contains(where: { $0.turnID == removed.id && $0.providerTurnAccepted }),
           transcript.turns.last?.recordedRequestReply != true, transcript.turns.last?.terminalState != .completed,
           matchesUnwrittenTail, hasUnansweredTail(matching: removed)
        {
            transcript.turns.removeLast()
        }
        reconcileIncrementalEphemeralPayload(previousItem: removed, updatedItem: nil)
        rebuildToolCorrelationIndexes()
        finishIncrementalSourceItemsMutation(.remove(index: index, itemKind: removed.kind))
        lastActivityAt = Date()
        isDirty = true
        return removed
    }

    func updateLastItem(_ mutate: (inout AgentChatItem) -> Void) {
        guard !items.isEmpty else { return }
        let index = items.count - 1
        let previousItem = items[index]
        var updatedItem = previousItem
        mutate(&updatedItem)
        commitUpdatedItem(
            at: index,
            previous: previousItem,
            updated: updatedItem,
            mutation: .replace(index: index, previousKind: previousItem.kind, currentKind: updatedItem.kind),
            diagnosticContext: "updateLastItem"
        )
    }
}
