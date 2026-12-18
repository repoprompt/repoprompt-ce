import CryptoKit
import Foundation
import os
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

package enum AgentConversationReplayMode: String, Equatable {
    case equivalent
    case bounded
}

package struct AgentConversationReplayBudget: Equatable {
    package let maxOutputUTF8Bytes: Int
    package let maxToolArgumentCharacters: Int

    package init(maxOutputUTF8Bytes: Int, maxToolArgumentCharacters: Int) {
        self.maxOutputUTF8Bytes = max(0, maxOutputUTF8Bytes)
        self.maxToolArgumentCharacters = max(0, maxToolArgumentCharacters)
    }
}

package enum AgentConversationReplayPolicy: Equatable {
    case equivalent
    case bounded(AgentConversationReplayBudget)
}

package enum AgentConversationReplayCategory: String, CaseIterable, Hashable {
    case user
    case assistant
    case toolCall
    case toolResult
    case system
    case error
}

package struct AgentConversationReplayCategoryMetrics: Equatable {
    package var examinedCount: Int = 0
    package var emittedCount: Int = 0
    package var omittedCount: Int = 0
    package var unboundedUTF8Bytes: Int = 0
    package var emittedUTF8Bytes: Int = 0

    package init(
        examinedCount: Int = 0,
        emittedCount: Int = 0,
        omittedCount: Int = 0,
        unboundedUTF8Bytes: Int = 0,
        emittedUTF8Bytes: Int = 0
    ) {
        self.examinedCount = examinedCount
        self.emittedCount = emittedCount
        self.omittedCount = omittedCount
        self.unboundedUTF8Bytes = unboundedUTF8Bytes
        self.emittedUTF8Bytes = emittedUTF8Bytes
    }
}

package struct AgentConversationReplayMetrics: Equatable {
    package let mode: AgentConversationReplayMode
    package let turnCount: Int
    package let examinedRowCount: Int
    package let unboundedOutputUTF8Bytes: Int
    package let outputUTF8Bytes: Int
    package let userAuthoredUTF8Bytes: Int
    package let originalToolArgumentCharacters: Int
    package let emittedToolArgumentCharacters: Int
    package let truncatedToolCallCount: Int
    package let omittedRowCount: Int
    package let essentialOverflowUTF8Bytes: Int
    package let finalOverBudgetUTF8Bytes: Int
    package let categories: [AgentConversationReplayCategory: AgentConversationReplayCategoryMetrics]

    package init(
        mode: AgentConversationReplayMode,
        turnCount: Int,
        examinedRowCount: Int,
        unboundedOutputUTF8Bytes: Int,
        outputUTF8Bytes: Int,
        userAuthoredUTF8Bytes: Int,
        originalToolArgumentCharacters: Int,
        emittedToolArgumentCharacters: Int,
        truncatedToolCallCount: Int,
        omittedRowCount: Int,
        essentialOverflowUTF8Bytes: Int,
        finalOverBudgetUTF8Bytes: Int,
        categories: [AgentConversationReplayCategory: AgentConversationReplayCategoryMetrics]
    ) {
        self.mode = mode
        self.turnCount = turnCount
        self.examinedRowCount = examinedRowCount
        self.unboundedOutputUTF8Bytes = unboundedOutputUTF8Bytes
        self.outputUTF8Bytes = outputUTF8Bytes
        self.userAuthoredUTF8Bytes = userAuthoredUTF8Bytes
        self.originalToolArgumentCharacters = originalToolArgumentCharacters
        self.emittedToolArgumentCharacters = emittedToolArgumentCharacters
        self.truncatedToolCallCount = truncatedToolCallCount
        self.omittedRowCount = omittedRowCount
        self.essentialOverflowUTF8Bytes = essentialOverflowUTF8Bytes
        self.finalOverBudgetUTF8Bytes = finalOverBudgetUTF8Bytes
        self.categories = categories
    }
}

package struct AgentConversationReplaySerialization: Equatable {
    package let text: String
    package let metrics: AgentConversationReplayMetrics

    package init(
        text: String,
        metrics: AgentConversationReplayMetrics
    ) {
        self.text = text
        self.metrics = metrics
    }
}

#if DEBUG
    package struct AgentTranscriptProtectedTailScanMetrics: Equatable {
        package let transcriptTurnCount: Int
        package let limit: Int
        package let turnsVisited: Int
        package let spansInspected: Int
        package let activitiesInspected: Int
        package let alreadyOrderedSpanCount: Int
        package let sortedSpanCount: Int
        package let summarizedToolSignalUseCount: Int
        package let summarizedToolSignalCount: Int
        package let countedToolExecutionCount: Int
        package let protectedTurnCount: Int
        package let durationMS: Double

        package init(
            transcriptTurnCount: Int,
            limit: Int,
            turnsVisited: Int,
            spansInspected: Int,
            activitiesInspected: Int,
            alreadyOrderedSpanCount: Int,
            sortedSpanCount: Int,
            summarizedToolSignalUseCount: Int,
            summarizedToolSignalCount: Int,
            countedToolExecutionCount: Int,
            protectedTurnCount: Int,
            durationMS: Double
        ) {
            self.transcriptTurnCount = transcriptTurnCount
            self.limit = limit
            self.turnsVisited = turnsVisited
            self.spansInspected = spansInspected
            self.activitiesInspected = activitiesInspected
            self.alreadyOrderedSpanCount = alreadyOrderedSpanCount
            self.sortedSpanCount = sortedSpanCount
            self.summarizedToolSignalUseCount = summarizedToolSignalUseCount
            self.summarizedToolSignalCount = summarizedToolSignalCount
            self.countedToolExecutionCount = countedToolExecutionCount
            self.protectedTurnCount = protectedTurnCount
            self.durationMS = durationMS
        }
    }

    package struct AgentTranscriptCompactionMetrics: Equatable {
        package let mode: AgentTranscriptCompactionMode
        package let initialWorkingUnitCount: Int
        package let finalWorkingUnitCount: Int
        package let softGuardSkippedScan: Bool
        package let downshiftIterationCount: Int
        /// Number of archive loop passes. A pass may archive more than one summary turn.
        package let archiveIterationCount: Int
        package let archivedTurnCount: Int
        package let protectedToolTailTurnCount: Int
        package let durationMS: Double

        package init(
            mode: AgentTranscriptCompactionMode,
            initialWorkingUnitCount: Int,
            finalWorkingUnitCount: Int,
            softGuardSkippedScan: Bool,
            downshiftIterationCount: Int,
            archiveIterationCount: Int,
            archivedTurnCount: Int,
            protectedToolTailTurnCount: Int,
            durationMS: Double
        ) {
            self.mode = mode
            self.initialWorkingUnitCount = initialWorkingUnitCount
            self.finalWorkingUnitCount = finalWorkingUnitCount
            self.softGuardSkippedScan = softGuardSkippedScan
            self.downshiftIterationCount = downshiftIterationCount
            self.archiveIterationCount = archiveIterationCount
            self.archivedTurnCount = archivedTurnCount
            self.protectedToolTailTurnCount = protectedToolTailTurnCount
            self.durationMS = durationMS
        }
    }

    package struct AgentTranscriptWorkingSourceItemsMetrics: Equatable {
        package let transcriptTurnCount: Int
        package let fullTurnCount: Int
        package let itemCount: Int
        package let durationMS: Double

        package init(
            transcriptTurnCount: Int,
            fullTurnCount: Int,
            itemCount: Int,
            durationMS: Double
        ) {
            self.transcriptTurnCount = transcriptTurnCount
            self.fullTurnCount = fullTurnCount
            self.itemCount = itemCount
            self.durationMS = durationMS
        }
    }

    package struct AgentTranscriptSummaryTraversalMetrics {
        package let phase: String
        package let turnID: UUID
        package let activityCount: Int

        package init(
            phase: String,
            turnID: UUID,
            activityCount: Int
        ) {
            self.phase = phase
            self.turnID = turnID
            self.activityCount = activityCount
        }
    }

    package struct AgentTranscriptRebuildMetrics: Equatable {
        package let existingTurnCount: Int
        package let workingItemsCount: Int
        package let existingWorkingItemCount: Int
        package let appendedRowDelta: Int
        package let usedIncrementalFinalTurnUpdate: Bool
        package let reusableFrozenPrefixTurnCount: Int?
        package let requestedCompactionMode: AgentTranscriptCompactionMode
        package let tierWorseningCount: Int
        package let legacyNonFullTierWorseningCount: Int
        package let rebuiltTurnCount: Int
        package let durationMS: Double

        package init(
            existingTurnCount: Int,
            workingItemsCount: Int,
            existingWorkingItemCount: Int,
            appendedRowDelta: Int,
            usedIncrementalFinalTurnUpdate: Bool,
            reusableFrozenPrefixTurnCount: Int?,
            requestedCompactionMode: AgentTranscriptCompactionMode,
            tierWorseningCount: Int,
            legacyNonFullTierWorseningCount: Int,
            rebuiltTurnCount: Int,
            durationMS: Double
        ) {
            self.existingTurnCount = existingTurnCount
            self.workingItemsCount = workingItemsCount
            self.existingWorkingItemCount = existingWorkingItemCount
            self.appendedRowDelta = appendedRowDelta
            self.usedIncrementalFinalTurnUpdate = usedIncrementalFinalTurnUpdate
            self.reusableFrozenPrefixTurnCount = reusableFrozenPrefixTurnCount
            self.requestedCompactionMode = requestedCompactionMode
            self.tierWorseningCount = tierWorseningCount
            self.legacyNonFullTierWorseningCount = legacyNonFullTierWorseningCount
            self.rebuiltTurnCount = rebuiltTurnCount
            self.durationMS = durationMS
        }
    }

    package struct AgentTranscriptProjectionBuildMetrics: Equatable {
        package let turnCount: Int
        package let reusedPrefixTurnCount: Int
        package let cacheHitCount: Int
        package let workingBlockCount: Int
        package let archivedBlockCount: Int
        package let workingRowCount: Int
        package let archivedRowCount: Int
        package let workingUnitCount: Int
        package let durationMS: Double

        package init(
            turnCount: Int,
            reusedPrefixTurnCount: Int,
            cacheHitCount: Int,
            workingBlockCount: Int,
            archivedBlockCount: Int,
            workingRowCount: Int,
            archivedRowCount: Int,
            workingUnitCount: Int,
            durationMS: Double
        ) {
            self.turnCount = turnCount
            self.reusedPrefixTurnCount = reusedPrefixTurnCount
            self.cacheHitCount = cacheHitCount
            self.workingBlockCount = workingBlockCount
            self.archivedBlockCount = archivedBlockCount
            self.workingRowCount = workingRowCount
            self.archivedRowCount = archivedRowCount
            self.workingUnitCount = workingUnitCount
            self.durationMS = durationMS
        }
    }

    package struct AgentTranscriptRefreshAttemptMetrics: Equatable {
        package let tabID: UUID
        package let reason: String
        package let sourceItemsRevision: Int
        package let itemCount: Int
        package let nextSequenceIndex: Int
        package let runState: String
        package let selectedAgent: String
        package let projectionProtection: String
        package let pendingMutationSummary: String
        package let incrementalPath: String
        package let inputSignature: String
        package let previousInputSignature: String?
        package let isConsecutiveDuplicateInput: Bool

        package init(
            tabID: UUID,
            reason: String,
            sourceItemsRevision: Int,
            itemCount: Int,
            nextSequenceIndex: Int,
            runState: String,
            selectedAgent: String,
            projectionProtection: String,
            pendingMutationSummary: String,
            incrementalPath: String,
            inputSignature: String,
            previousInputSignature: String?,
            isConsecutiveDuplicateInput: Bool
        ) {
            self.tabID = tabID
            self.reason = reason
            self.sourceItemsRevision = sourceItemsRevision
            self.itemCount = itemCount
            self.nextSequenceIndex = nextSequenceIndex
            self.runState = runState
            self.selectedAgent = selectedAgent
            self.projectionProtection = projectionProtection
            self.pendingMutationSummary = pendingMutationSummary
            self.incrementalPath = incrementalPath
            self.inputSignature = inputSignature
            self.previousInputSignature = previousInputSignature
            self.isConsecutiveDuplicateInput = isConsecutiveDuplicateInput
        }
    }

    package struct AgentTranscriptPresentationPublishMetrics: Equatable {
        package let visibleRowCount: Int
        package let workingRowCount: Int
        package let visibleBlockCount: Int
        package let workingBlockCount: Int
        package let contentChanged: Bool
        package let performanceChanged: Bool
        package let forceRevision: Bool
        package let willAssignSnapshot: Bool
        package let willIncrementRevision: Bool
        package let semanticDigest: String
        package let previousSemanticDigest: String
        package let identityDigest: String
        package let previousIdentityDigest: String
        package let rowSemanticDigest: String
        package let previousRowSemanticDigest: String
        package let rowIdentityDigest: String
        package let previousRowIdentityDigest: String
        package let blockSemanticDigest: String
        package let previousBlockSemanticDigest: String
        package let blockIdentityDigest: String
        package let previousBlockIdentityDigest: String
        package let semanticNoOpPublishOpportunity: Bool
        package let rowIdentityDrift: Bool
        package let blockIdentityDrift: Bool

        package init(
            visibleRowCount: Int,
            workingRowCount: Int,
            visibleBlockCount: Int,
            workingBlockCount: Int,
            contentChanged: Bool,
            performanceChanged: Bool,
            forceRevision: Bool,
            willAssignSnapshot: Bool,
            willIncrementRevision: Bool,
            semanticDigest: String,
            previousSemanticDigest: String,
            identityDigest: String,
            previousIdentityDigest: String,
            rowSemanticDigest: String,
            previousRowSemanticDigest: String,
            rowIdentityDigest: String,
            previousRowIdentityDigest: String,
            blockSemanticDigest: String,
            previousBlockSemanticDigest: String,
            blockIdentityDigest: String,
            previousBlockIdentityDigest: String,
            semanticNoOpPublishOpportunity: Bool,
            rowIdentityDrift: Bool,
            blockIdentityDrift: Bool
        ) {
            self.visibleRowCount = visibleRowCount
            self.workingRowCount = workingRowCount
            self.visibleBlockCount = visibleBlockCount
            self.workingBlockCount = workingBlockCount
            self.contentChanged = contentChanged
            self.performanceChanged = performanceChanged
            self.forceRevision = forceRevision
            self.willAssignSnapshot = willAssignSnapshot
            self.willIncrementRevision = willIncrementRevision
            self.semanticDigest = semanticDigest
            self.previousSemanticDigest = previousSemanticDigest
            self.identityDigest = identityDigest
            self.previousIdentityDigest = previousIdentityDigest
            self.rowSemanticDigest = rowSemanticDigest
            self.previousRowSemanticDigest = previousRowSemanticDigest
            self.rowIdentityDigest = rowIdentityDigest
            self.previousRowIdentityDigest = previousRowIdentityDigest
            self.blockSemanticDigest = blockSemanticDigest
            self.previousBlockSemanticDigest = previousBlockSemanticDigest
            self.blockIdentityDigest = blockIdentityDigest
            self.previousBlockIdentityDigest = previousBlockIdentityDigest
            self.semanticNoOpPublishOpportunity = semanticNoOpPublishOpportunity
            self.rowIdentityDrift = rowIdentityDrift
            self.blockIdentityDrift = blockIdentityDrift
        }
    }

    package struct AgentTranscriptSessionItemsReplacementMetrics: Equatable {
        package let reason: String
        package let previousItemCount: Int
        package let newItemCount: Int
        package let isEqual: Bool
        package let previousSignature: String
        package let newSignature: String

        package init(
            reason: String,
            previousItemCount: Int,
            newItemCount: Int,
            isEqual: Bool,
            previousSignature: String,
            newSignature: String
        ) {
            self.reason = reason
            self.previousItemCount = previousItemCount
            self.newItemCount = newItemCount
            self.isEqual = isEqual
            self.previousSignature = previousSignature
            self.newSignature = newSignature
        }
    }

    package struct AgentTranscriptProjectionIdentityMetrics: Equatable {
        package let previousRowCount: Int
        package let newRowCount: Int
        package let previousBlockCount: Int
        package let newBlockCount: Int
        package let rowSemanticDigest: String
        package let previousRowSemanticDigest: String
        package let rowIdentityDigest: String
        package let previousRowIdentityDigest: String
        package let blockSemanticDigest: String
        package let previousBlockSemanticDigest: String
        package let blockIdentityDigest: String
        package let previousBlockIdentityDigest: String
        package let rowIdentityDrift: Bool
        package let blockIdentityDrift: Bool

        package init(
            previousRowCount: Int,
            newRowCount: Int,
            previousBlockCount: Int,
            newBlockCount: Int,
            rowSemanticDigest: String,
            previousRowSemanticDigest: String,
            rowIdentityDigest: String,
            previousRowIdentityDigest: String,
            blockSemanticDigest: String,
            previousBlockSemanticDigest: String,
            blockIdentityDigest: String,
            previousBlockIdentityDigest: String,
            rowIdentityDrift: Bool,
            blockIdentityDrift: Bool
        ) {
            self.previousRowCount = previousRowCount
            self.newRowCount = newRowCount
            self.previousBlockCount = previousBlockCount
            self.newBlockCount = newBlockCount
            self.rowSemanticDigest = rowSemanticDigest
            self.previousRowSemanticDigest = previousRowSemanticDigest
            self.rowIdentityDigest = rowIdentityDigest
            self.previousRowIdentityDigest = previousRowIdentityDigest
            self.blockSemanticDigest = blockSemanticDigest
            self.previousBlockSemanticDigest = previousBlockSemanticDigest
            self.blockIdentityDigest = blockIdentityDigest
            self.previousBlockIdentityDigest = previousBlockIdentityDigest
            self.rowIdentityDrift = rowIdentityDrift
            self.blockIdentityDrift = blockIdentityDrift
        }
    }

    package struct AgentTranscriptDebugEventKind: OptionSet {
        package let rawValue: UInt16

        package init(rawValue: UInt16) {
            self.rawValue = rawValue
        }

        package static let protectedTailScan = Self(rawValue: 1 << 0)
        package static let compaction = Self(rawValue: 1 << 1)
        package static let workingSourceItems = Self(rawValue: 1 << 2)
        package static let rebuild = Self(rawValue: 1 << 3)
        package static let summaryTraversal = Self(rawValue: 1 << 4)
        package static let projectionBuild = Self(rawValue: 1 << 5)
        package static let refreshAttempt = Self(rawValue: 1 << 6)
        package static let presentationPublish = Self(rawValue: 1 << 7)
        package static let sessionItemsReplacement = Self(rawValue: 1 << 8)
        package static let projectionIdentity = Self(rawValue: 1 << 9)
    }

    package protocol AgentTranscriptDebugEventSink: AnyObject {
        var observedEvents: AgentTranscriptDebugEventKind { get }
        func handleProtectedTailScan(_ metrics: AgentTranscriptProtectedTailScanMetrics)
        func handleCompaction(_ metrics: AgentTranscriptCompactionMetrics)
        func handleWorkingSourceItems(_ metrics: AgentTranscriptWorkingSourceItemsMetrics)
        func handleRebuild(_ metrics: AgentTranscriptRebuildMetrics)
        func handleSummaryTraversal(_ metrics: AgentTranscriptSummaryTraversalMetrics)
        func handleProjectionBuild(_ metrics: AgentTranscriptProjectionBuildMetrics)
        func handleRefreshAttempt(_ metrics: AgentTranscriptRefreshAttemptMetrics)
        func handlePresentationPublish(_ metrics: AgentTranscriptPresentationPublishMetrics)
        func handleSessionItemsReplacement(_ metrics: AgentTranscriptSessionItemsReplacementMetrics)
        func handleProjectionIdentity(_ metrics: AgentTranscriptProjectionIdentityMetrics)
    }

    package extension AgentTranscriptDebugEventSink {
        var observedEvents: AgentTranscriptDebugEventKind {
            []
        }

        func handleProtectedTailScan(_: AgentTranscriptProtectedTailScanMetrics) {}
        func handleCompaction(_: AgentTranscriptCompactionMetrics) {}
        func handleWorkingSourceItems(_: AgentTranscriptWorkingSourceItemsMetrics) {}
        func handleRebuild(_: AgentTranscriptRebuildMetrics) {}
        func handleSummaryTraversal(_: AgentTranscriptSummaryTraversalMetrics) {}
        func handleProjectionBuild(_: AgentTranscriptProjectionBuildMetrics) {}
        func handleRefreshAttempt(_: AgentTranscriptRefreshAttemptMetrics) {}
        func handlePresentationPublish(_: AgentTranscriptPresentationPublishMetrics) {}
        func handleSessionItemsReplacement(_: AgentTranscriptSessionItemsReplacementMetrics) {}
        func handleProjectionIdentity(_: AgentTranscriptProjectionIdentityMetrics) {}
    }

    package enum AgentTranscriptDebugInstrumentation {
        private struct State {
            var isEnabled = false
            var sink: (any AgentTranscriptDebugEventSink)?
            var lastRefreshInputSignatureByTabID: [UUID: String] = [:]
        }

        private static let state = OSAllocatedUnfairLock(uncheckedState: State())

        package static var isEnabled: Bool {
            state.withLockUnchecked { $0.isEnabled }
        }

        package static func configure(_ sink: (any AgentTranscriptDebugEventSink)? = nil) {
            replaceState(State(isEnabled: true, sink: sink))
        }

        package static func reset() {
            replaceState(State())
        }

        private static func replaceState(_ next: State) {
            // Sink getters, callbacks and deinitializers can read instrumentation state.
            let previous = state.withLockUnchecked { current in
                let previous = current.sink
                current = next
                return previous
            }
            withExtendedLifetime(previous) {}
        }

        package static func removeRefreshInputSignatures(for tabIDs: Set<UUID>) {
            guard !tabIDs.isEmpty else { return }
            state.withLockUnchecked { state in
                for tabID in tabIDs {
                    state.lastRefreshInputSignatureByTabID.removeValue(forKey: tabID)
                }
            }
        }

        package static func durationMS(since start: TimeInterval) -> Double {
            max(0, (Date.timeIntervalSinceReferenceDate - start) * 1000)
        }

        package static func emitRefreshAttempt(
            tabID: UUID,
            reason: String,
            sourceItemsRevision: Int,
            itemCount: Int,
            nextSequenceIndex: Int,
            runState: String,
            selectedAgent: String,
            projectionProtection: String,
            pendingMutationSummary: String,
            incrementalPath: String,
            inputSignature: String
        ) {
            let emission: ((any AgentTranscriptDebugEventSink)?, String?)? = state.withLockUnchecked {
                guard $0.isEnabled else { return nil }
                let previous = $0.lastRefreshInputSignatureByTabID[tabID]
                $0.lastRefreshInputSignatureByTabID[tabID] = inputSignature
                return ($0.sink, previous)
            }
            guard let emission, let sink = emission.0, sink.observedEvents.contains(.refreshAttempt) else { return }
            sink.handleRefreshAttempt(.init(
                tabID: tabID,
                reason: reason,
                sourceItemsRevision: sourceItemsRevision,
                itemCount: itemCount,
                nextSequenceIndex: nextSequenceIndex,
                runState: runState,
                selectedAgent: selectedAgent,
                projectionProtection: projectionProtection,
                pendingMutationSummary: pendingMutationSummary,
                incrementalPath: incrementalPath,
                inputSignature: inputSignature,
                previousInputSignature: emission.1,
                isConsecutiveDuplicateInput: emission.1 == inputSignature
            ))
        }

        package static func emitProtectedTailScan(_ metrics: @autoclosure () -> AgentTranscriptProtectedTailScanMetrics) {
            emit(.protectedTailScan, metrics) { $0.handleProtectedTailScan($1) }
        }

        package static func emitCompaction(_ metrics: @autoclosure () -> AgentTranscriptCompactionMetrics) {
            emit(.compaction, metrics) { $0.handleCompaction($1) }
        }

        package static func emitWorkingSourceItems(_ metrics: @autoclosure () -> AgentTranscriptWorkingSourceItemsMetrics) {
            emit(.workingSourceItems, metrics) { $0.handleWorkingSourceItems($1) }
        }

        package static func emitSummaryTraversal(_ metrics: @autoclosure () -> AgentTranscriptSummaryTraversalMetrics) {
            emit(.summaryTraversal, metrics) { $0.handleSummaryTraversal($1) }
        }

        package static func emitRebuild(_ metrics: @autoclosure () -> AgentTranscriptRebuildMetrics) {
            emit(.rebuild, metrics) { $0.handleRebuild($1) }
        }

        package static func emitProjectionBuild(_ metrics: @autoclosure () -> AgentTranscriptProjectionBuildMetrics) {
            emit(.projectionBuild, metrics) { $0.handleProjectionBuild($1) }
        }

        package static func emitPresentationPublish(_ metrics: @autoclosure () -> AgentTranscriptPresentationPublishMetrics) {
            emit(.presentationPublish, metrics) { $0.handlePresentationPublish($1) }
        }

        package static func emitSessionItemsReplacement(
            _ metrics: @autoclosure () -> AgentTranscriptSessionItemsReplacementMetrics
        ) {
            emit(.sessionItemsReplacement, metrics) { $0.handleSessionItemsReplacement($1) }
        }

        package static func emitProjectionIdentity(_ metrics: @autoclosure () -> AgentTranscriptProjectionIdentityMetrics) {
            emit(.projectionIdentity, metrics) { $0.handleProjectionIdentity($1) }
        }

        private static func emit<Metrics>(
            _ kind: AgentTranscriptDebugEventKind,
            _ metrics: () -> Metrics,
            deliver: (any AgentTranscriptDebugEventSink, Metrics) -> Void
        ) {
            let sink = state.withLockUnchecked { $0.isEnabled ? $0.sink : nil }
            guard let sink, sink.observedEvents.contains(kind) else { return }
            deliver(sink, metrics())
        }

        package static func stableDigest(_ values: [String]) -> String {
            var hasher = SHA256()
            for value in values {
                hasher.update(data: Data(value.utf8))
                hasher.update(data: Data([0]))
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }

        package static func hashedText(_ value: String?) -> String {
            guard let value else { return "nil" }
            return stableDigest(["text", String(value.count), value])
        }

        package static func itemIdentitySignature(_ items: [AgentChatItem]) -> String {
            stableDigest(items.map(itemIdentityComponent))
        }

        package static func itemSemanticSignature(_ items: [AgentChatItem]) -> String {
            stableDigest(items.map(itemSemanticComponent))
        }

        package static func blockIdentitySignature(_ blocks: [AgentTranscriptRenderBlock]) -> String {
            stableDigest(blocks.map(blockIdentityComponent))
        }

        package static func blockSemanticSignature(_ blocks: [AgentTranscriptRenderBlock]) -> String {
            stableDigest(blocks.map(blockSemanticComponent))
        }

        private static func itemIdentityComponent(_ item: AgentChatItem) -> String {
            [
                "id=\(item.id.uuidString)",
                itemSemanticComponent(item)
            ].joined(separator: "|")
        }

        private static func itemSemanticComponent(_ item: AgentChatItem) -> String {
            [
                "seq=\(item.sequenceIndex)",
                "kind=\(item.kind.rawValue)",
                "stream=\(item.isStreaming)",
                "tool=\(item.toolName ?? "nil")",
                "invocation=\(item.toolInvocationID?.uuidString ?? "nil")",
                "isError=\(item.toolIsError.map(String.init) ?? "nil")",
                "textHash=\(hashedText(item.text))",
                "argsHash=\(hashedText(item.toolArgsJSON))",
                "resultHash=\(hashedText(item.toolResultJSON))",
                "reasoningHash=\(hashedText(item.reasoning))",
                "attachments=\(item.attachments.count)",
                "tagged=\(item.taggedFileAttachments.count)",
                "workflow=\(item.workflow?.id ?? "nil")"
            ].joined(separator: "|")
        }

        private static func blockIdentityComponent(_ block: AgentTranscriptRenderBlock) -> String {
            [
                "id=\(block.id)",
                blockSemanticComponent(block)
            ].joined(separator: "|")
        }

        private static func blockSemanticComponent(_ block: AgentTranscriptRenderBlock) -> String {
            [
                "kind=\(block.kind.rawValue)",
                "turn=\(block.turnID.uuidString)",
                "span=\(block.spanID?.uuidString ?? "nil")",
                "tier=\(block.retentionTier.rawValue)",
                "archived=\(block.isArchived)",
                "primaryAnchor=\(block.primaryAnchor.map { String(describing: $0) } ?? "nil")",
                "anchorActivity=\(block.anchorActivityID?.uuidString ?? "nil")",
                "activityIDs=\(block.activityIDs.map(\.uuidString).joined(separator: ","))",
                "presentation=\(block.defaultPresentation.rawValue)",
                "rowSemantic=\(itemSemanticSignature(block.rows))",
                "cluster=\(block.clusterSummary == nil ? "nil" : "present")",
                "grouped=\(block.groupedHistory.map(groupedHistorySemanticComponent) ?? "nil")"
            ].joined(separator: "|")
        }

        private static func groupedHistorySemanticComponent(_ groupedHistory: AgentTranscriptGroupedHistory) -> String {
            [
                "summary=\(String(describing: groupedHistory.summary))",
                "sections=\(groupedHistory.sections.map(groupedSectionSemanticComponent).joined(separator: ";"))"
            ].joined(separator: "|")
        }

        private static func groupedSectionSemanticComponent(_ section: AgentTranscriptGroupedSection) -> String {
            [
                "kind=\(section.kind.rawValue)",
                "titleHash=\(hashedText(section.title))",
                "icon=\(section.icon ?? "nil")",
                "children=\(blockSemanticSignature(section.childBlocks))",
                "cluster=\(section.clusterSummary == nil ? "nil" : "present")"
            ].joined(separator: "|")
        }
    }
#endif
