import CryptoKit
import Foundation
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

    package enum AgentTranscriptDebugInstrumentation {
        package struct Handlers {
            package let protectedTailScanHandler: ((AgentTranscriptProtectedTailScanMetrics) -> Void)?
            package let compactionHandler: ((AgentTranscriptCompactionMetrics) -> Void)?
            package let workingSourceItemsHandler: ((AgentTranscriptWorkingSourceItemsMetrics) -> Void)?
            package let rebuildHandler: ((AgentTranscriptRebuildMetrics) -> Void)?
            package let summaryTraversalHandler: ((AgentTranscriptSummaryTraversalMetrics) -> Void)?
            package let projectionBuildHandler: ((AgentTranscriptProjectionBuildMetrics) -> Void)?
            package let refreshAttemptHandler: ((AgentTranscriptRefreshAttemptMetrics) -> Void)?
            package let presentationPublishHandler: ((AgentTranscriptPresentationPublishMetrics) -> Void)?
            package let sessionItemsReplacementHandler: ((AgentTranscriptSessionItemsReplacementMetrics) -> Void)?
            package let projectionIdentityHandler: ((AgentTranscriptProjectionIdentityMetrics) -> Void)?

            package init(
                protectedTailScanHandler: ((AgentTranscriptProtectedTailScanMetrics) -> Void)? = nil,
                compactionHandler: ((AgentTranscriptCompactionMetrics) -> Void)? = nil,
                workingSourceItemsHandler: ((AgentTranscriptWorkingSourceItemsMetrics) -> Void)? = nil,
                rebuildHandler: ((AgentTranscriptRebuildMetrics) -> Void)? = nil,
                summaryTraversalHandler: ((AgentTranscriptSummaryTraversalMetrics) -> Void)? = nil,
                projectionBuildHandler: ((AgentTranscriptProjectionBuildMetrics) -> Void)? = nil,
                refreshAttemptHandler: ((AgentTranscriptRefreshAttemptMetrics) -> Void)? = nil,
                presentationPublishHandler: ((AgentTranscriptPresentationPublishMetrics) -> Void)? = nil,
                sessionItemsReplacementHandler: ((AgentTranscriptSessionItemsReplacementMetrics) -> Void)? = nil,
                projectionIdentityHandler: ((AgentTranscriptProjectionIdentityMetrics) -> Void)? = nil
            ) {
                self.protectedTailScanHandler = protectedTailScanHandler
                self.compactionHandler = compactionHandler
                self.workingSourceItemsHandler = workingSourceItemsHandler
                self.rebuildHandler = rebuildHandler
                self.summaryTraversalHandler = summaryTraversalHandler
                self.projectionBuildHandler = projectionBuildHandler
                self.refreshAttemptHandler = refreshAttemptHandler
                self.presentationPublishHandler = presentationPublishHandler
                self.sessionItemsReplacementHandler = sessionItemsReplacementHandler
                self.projectionIdentityHandler = projectionIdentityHandler
            }
        }

        private struct State {
            var isEnabled = false
            var handlers = Handlers()
            var lastRefreshInputSignatureByTabID: [UUID: String] = [:]
        }

        private final class LockedState: @unchecked Sendable {
            private let lock = NSLock()
            private var value = State()

            func withLock<T>(_ body: (inout State) -> T) -> T {
                lock.lock()
                defer { lock.unlock() }
                return body(&value)
            }
        }

        private static let state = LockedState()

        package static var isEnabled: Bool {
            state.withLock { $0.isEnabled }
        }

        package static func configure(_ handlers: Handlers) {
            state.withLock { $0 = State(isEnabled: true, handlers: handlers) }
        }

        package static func reset() {
            state.withLock { $0 = State() }
        }

        package static func removeRefreshInputSignatures(for tabIDs: Set<UUID>) {
            guard !tabIDs.isEmpty else { return }
            state.withLock { state in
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
            let emission: (((AgentTranscriptRefreshAttemptMetrics) -> Void)?, String?)? = state.withLock {
                guard $0.isEnabled else { return nil }
                let previous = $0.lastRefreshInputSignatureByTabID[tabID]
                $0.lastRefreshInputSignatureByTabID[tabID] = inputSignature
                return ($0.handlers.refreshAttemptHandler, previous)
            }
            guard let emission else { return }
            emission.0?(.init(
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
            emit(\.protectedTailScanHandler, metrics)
        }

        package static func emitCompaction(_ metrics: @autoclosure () -> AgentTranscriptCompactionMetrics) {
            emit(\.compactionHandler, metrics)
        }

        package static func emitWorkingSourceItems(_ metrics: @autoclosure () -> AgentTranscriptWorkingSourceItemsMetrics) {
            emit(\.workingSourceItemsHandler, metrics)
        }

        package static func emitSummaryTraversal(_ metrics: @autoclosure () -> AgentTranscriptSummaryTraversalMetrics) {
            emit(\.summaryTraversalHandler, metrics)
        }

        package static func emitRebuild(_ metrics: @autoclosure () -> AgentTranscriptRebuildMetrics) {
            emit(\.rebuildHandler, metrics)
        }

        package static func emitProjectionBuild(_ metrics: @autoclosure () -> AgentTranscriptProjectionBuildMetrics) {
            emit(\.projectionBuildHandler, metrics)
        }

        package static func emitPresentationPublish(_ metrics: @autoclosure () -> AgentTranscriptPresentationPublishMetrics) {
            emit(\.presentationPublishHandler, metrics)
        }

        package static func emitSessionItemsReplacement(
            _ metrics: @autoclosure () -> AgentTranscriptSessionItemsReplacementMetrics
        ) {
            emit(\.sessionItemsReplacementHandler, metrics)
        }

        package static func emitProjectionIdentity(_ metrics: @autoclosure () -> AgentTranscriptProjectionIdentityMetrics) {
            emit(\.projectionIdentityHandler, metrics)
        }

        private static func emit<Metrics>(
            _ handlerKeyPath: KeyPath<Handlers, ((Metrics) -> Void)?>,
            _ metrics: () -> Metrics
        ) {
            let handler: ((Metrics) -> Void)? = state.withLock {
                guard $0.isEnabled else { return nil }
                return $0.handlers[keyPath: handlerKeyPath]
            }
            guard let handler else { return }
            handler(metrics())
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

package enum ToolRawJSON {
    private static let explicitEnvelopeKeys = [
        "Ok",
        "ok",
        "Err",
        "err",
        "structuredContent",
        "structured_content",
        "structuredResult",
        "structured_result",
        "toolResult",
        "tool_result"
    ]

    private static let explicitContentEnvelopeKeys = [
        "json",
        "structuredContent",
        "structured_content"
    ]

    package static func object(from raw: String?) -> [String: Any]? {
        guard let data = ToolJSON.data(from: raw),
              let json = try? JSONSerialization.jsonObject(with: data)
        else {
            return nil
        }
        if let unwrapped = explicitlyUnwrappedObject(from: json) {
            return unwrapped
        }
        return json as? [String: Any]
    }

    private static func explicitlyUnwrappedObject(from value: Any, depth: Int = 0) -> [String: Any]? {
        guard depth < 4 else { return nil }
        if let object = value as? [String: Any] {
            for key in explicitEnvelopeKeys {
                guard let nested = object[key] else { continue }
                if let unwrapped = explicitlyUnwrappedObject(from: nested, depth: depth + 1) {
                    return unwrapped
                }
                if let nestedObject = nested as? [String: Any] {
                    return nestedObject
                }
            }
            if let content = object["content"] as? [Any] {
                for element in content {
                    guard let block = element as? [String: Any] else { continue }
                    for key in explicitContentEnvelopeKeys {
                        guard let nested = block[key] else { continue }
                        if let unwrapped = explicitlyUnwrappedObject(from: nested, depth: depth + 1) {
                            return unwrapped
                        }
                        if let nestedObject = nested as? [String: Any] {
                            return nestedObject
                        }
                    }
                }
            }
        } else if let array = value as? [Any] {
            for element in array {
                if let unwrapped = explicitlyUnwrappedObject(from: element, depth: depth + 1) {
                    return unwrapped
                }
            }
        }
        return nil
    }

    package static func string(_ object: [String: Any], key: String) -> String? {
        if let value = object[key] as? String {
            return value
        }
        if let number = object[key] as? NSNumber {
            return number.stringValue
        }
        return nil
    }

    package static func bool(_ object: [String: Any], key: String) -> Bool? {
        if let value = object[key] as? Bool {
            return value
        }
        if let number = object[key] as? NSNumber {
            return number.boolValue
        }
        return nil
    }

    package static func int(_ object: [String: Any], key: String) -> Int? {
        if let value = object[key] as? Int {
            return value
        }
        if let number = object[key] as? NSNumber {
            return number.intValue
        }
        if let string = object[key] as? String {
            return Int(string.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }
}

package enum AgentTranscriptToolStatusSemantics {
    package static func mergePrecedence(_ status: AgentTranscriptToolStatus) -> Int {
        switch status {
        case .pending:
            0
        case .running:
            1
        case .unknown:
            2
        case .success:
            3
        case .warning:
            4
        case .failed:
            5
        case .cancelled:
            6
        }
    }

    private static let runningStatusWords: Set<String> = ["running", "in_progress", "inprogress", "in-progress", "pending"]
    private static let terminalStatusWords: Set<String> = [
        "completed", "complete", "success", "succeeded", "ok", "failed", "failure", "error",
        "cancelled", "canceled", "terminated", "stopped", "done", "exited", "finished",
        "timeout", "timed_out", "killed", "interrupted"
    ]

    package static func isBackgroundOracleResult(_ object: [String: Any]?) -> Bool {
        guard let object else { return false }
        if let code = object["code"] as? String, code.hasPrefix("oracle_background_") {
            return true
        }
        if object["scope"] as? String == "current_process", object["turns"] is [Any] {
            return true
        }
        guard let group = object["oracle_group_id"] as? String, let turn = object["oracle_turn_id"] as? String else { return false }
        return UUID(uuidString: group) != nil && UUID(uuidString: turn) != nil
    }

    package static func normalizedStatusWord(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty
        else {
            return nil
        }
        switch raw {
        case "ok", "success", "succeeded", "complete", "completed", "done", "exited", "finished":
            return "success"
        case "partial", "warning", "warn", "limited":
            return "warning"
        case "error", "failed", "failure", "rejected", "denied", "timeout", "timed_out", "killed":
            return "failed"
        case "cancelled", "canceled", "terminated", "stopped", "interrupted":
            return "cancelled"
        case "pending":
            return "pending"
        case "running", "in_progress", "inprogress", "in-progress":
            return "running"
        default:
            return raw
        }
    }

    package static func transcriptStatus(fromNormalizedStatusWord word: String?) -> AgentTranscriptToolStatus {
        switch word {
        case "pending":
            .pending
        case "running":
            .running
        case "success":
            .success
        case "warning":
            .warning
        case "failed":
            .failed
        case "cancelled":
            .cancelled
        default:
            .unknown
        }
    }

    package static func persistedStatusWord(from status: AgentTranscriptToolStatus) -> String {
        switch status {
        case .pending:
            "pending"
        case .running:
            "running"
        case .success:
            "success"
        case .warning:
            "warning"
        case .failed:
            "failed"
        case .cancelled:
            "cancelled"
        case .unknown:
            "unknown"
        }
    }

    package static func isRunningStatusWord(_ raw: String?) -> Bool {
        guard let normalized = normalizedStatusWord(raw) else { return false }
        return runningStatusWords.contains(normalized)
    }

    package static func isTerminalStatusWord(_ raw: String?) -> Bool {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return false
        }
        return terminalStatusWords.contains(raw) || terminalStatusWords.contains(normalizedStatusWord(raw) ?? "")
    }

    package static func normalizedCommandExecutionStatusOverride(from object: [String: Any]?) -> String? {
        guard let object else { return nil }
        let typeWord = ToolRawJSON.string(object, key: "type")?.lowercased() ?? ""
        let processID = ToolRawJSON.string(object, key: "processId")
            ?? ToolRawJSON.string(object, key: "process_id")
        let hasCommandHints = typeWord.contains("command")
            || processID != nil
            || ToolRawJSON.string(object, key: "command") != nil
            || ToolRawJSON.string(object, key: "cmd") != nil
        guard hasCommandHints else { return nil }

        let hasCompletionTimingHint = BashToolResultParser.hasCommandCompletionTimingHint(object)
        let exitCode = ToolRawJSON.int(object, key: "exitCode")
            ?? ToolRawJSON.int(object, key: "exit_code")
            ?? ToolRawJSON.int(object, key: "code")
        let statusWord = normalizedStatusWord(ToolRawJSON.string(object, key: "status"))

        if statusWord == "running" {
            return "running"
        }
        if let statusWord, isTerminalStatusWord(statusWord), hasCompletionTimingHint {
            return statusWord
        }
        if let exitCode, exitCode < 0, processID?.isEmpty == false {
            if hasCompletionTimingHint {
                if let statusWord, isTerminalStatusWord(statusWord) {
                    return statusWord
                }
                return "failed"
            }
            return "running"
        }
        if statusWord == nil, exitCode == nil, processID?.isEmpty == false {
            return "running"
        }
        if let statusWord, isTerminalStatusWord(statusWord) {
            return statusWord
        }
        return nil
    }

    package static func normalizedBashStatusWord(
        metadata: BashToolResultParser.Metadata,
        rawObject: [String: Any]?
    ) -> String? {
        if metadata.isRunning {
            return "running"
        }
        if let statusWord = normalizedStatusWord(metadata.statusWord) {
            return statusWord
        }
        if let override = normalizedCommandExecutionStatusOverride(from: rawObject) {
            return override
        }
        return nil
    }
}

package enum BashToolResultParser {
    package struct Metadata: Equatable {
        package let isRunning: Bool
        package let statusWord: String?
        package let exitCode: Int?
        package let processID: String?
        package let isSummaryOnly: Bool

        package init(
            isRunning: Bool,
            statusWord: String?,
            exitCode: Int?,
            processID: String?,
            isSummaryOnly: Bool
        ) {
            self.isRunning = isRunning
            self.statusWord = statusWord
            self.exitCode = exitCode
            self.processID = processID
            self.isSummaryOnly = isSummaryOnly
        }
    }

    package struct ParsedResult: Equatable {
        package let isRunning: Bool
        package let command: String?
        package let statusWord: String?
        package let exitCode: Int?
        package let output: String?
        package let processID: String?
        package let isSummaryOnly: Bool

        package init(
            isRunning: Bool,
            command: String?,
            statusWord: String?,
            exitCode: Int?,
            output: String?,
            processID: String?,
            isSummaryOnly: Bool
        ) {
            self.isRunning = isRunning
            self.command = command
            self.statusWord = statusWord
            self.exitCode = exitCode
            self.output = output
            self.processID = processID
            self.isSummaryOnly = isSummaryOnly
        }
    }

    private struct Analysis {
        let object: [String: Any]?
        let metadata: Metadata
        let rawFallbackOutput: String?
    }

    private struct ParsedCacheKey: Hashable {
        let raw: String
        let argsJSON: String
    }

    private enum CacheEntry<Value> {
        case value(Value)
        case missing
    }

    private final class Cache {
        private let lock = NSLock()
        private var metadataByRaw: [String: CacheEntry<Metadata>] = [:]
        private var parsedByKey: [ParsedCacheKey: CacheEntry<ParsedResult>] = [:]

        func metadata(raw: String, compute: () -> Metadata) -> Metadata {
            lock.lock()
            if let cached = metadataByRaw[raw] {
                lock.unlock()
                switch cached {
                case let .value(value):
                    return value
                case .missing:
                    return compute()
                }
            }
            lock.unlock()

            let value = compute()

            lock.lock()
            if metadataByRaw.count > 255 {
                metadataByRaw.removeAll(keepingCapacity: true)
            }
            metadataByRaw[raw] = .value(value)
            lock.unlock()
            return value
        }

        func parsed(raw: String, argsJSON: String, compute: () -> ParsedResult) -> ParsedResult {
            let key = ParsedCacheKey(raw: raw, argsJSON: argsJSON)
            lock.lock()
            if let cached = parsedByKey[key] {
                lock.unlock()
                switch cached {
                case let .value(value):
                    return value
                case .missing:
                    return compute()
                }
            }
            lock.unlock()

            let value = compute()

            lock.lock()
            if parsedByKey.count > 255 {
                parsedByKey.removeAll(keepingCapacity: true)
            }
            parsedByKey[key] = .value(value)
            lock.unlock()
            return value
        }
    }

    private static let cache = Cache()
    private static let commandKeys: [String] = [
        "command", "cmd", "input", "text", "value", "argv", "args",
        "commandLine", "command_line", "cmdline", "cmd_line", "parsedCommand", "parsed_command",
        "parsedCmd", "parsed_cmd"
    ]
    private static let shellCommandWrapperRegex = try! NSRegularExpression(
        pattern: #"^(?:\/\S+\/)?(?:bash|zsh|sh|fish)(?:\.exe)?\s+-lc\s+(?:(['"])([\s\S]+)\1|([\s\S]+))$"#
    )
    private static let leadingDirectoryCommandRegex = try! NSRegularExpression(
        pattern: #"^\s*cd\s+[^&;]+(?:\s*&&\s*|\s*;\s*)([\s\S]+)$"#,
        options: [.caseInsensitive]
    )
    private static let plainTextRunningSessionIDRegex = try! NSRegularExpression(
        pattern: #"process\s+running\s+with\s+session\s+id\s+([0-9]+)"#,
        options: [.caseInsensitive]
    )
    private static let plainTextExitCodeRegex = try! NSRegularExpression(
        pattern: #"process\s+completed\s+with\s+exit\s+code\s+(-?[0-9]+)"#,
        options: [.caseInsensitive]
    )
    private static let jsonStatusRegex = try! NSRegularExpression(
        pattern: #"[\"']status[\"']\s*:\s*[\"']([^\"']+)[\"']"#,
        options: [.caseInsensitive]
    )
    private static let jsonProcessIDRegex = try! NSRegularExpression(
        pattern: #"[\"']process_?id[\"']\s*:\s*[\"']?([^\"',}\s]+)"#,
        options: [.caseInsensitive]
    )
    private static let jsonExitCodeRegex = try! NSRegularExpression(
        pattern: #"[\"'](?:exitCode|exit_code|code)[\"']\s*:\s*(-?[0-9]+)"#,
        options: [.caseInsensitive]
    )
    private static let jsonDurationRegex = try! NSRegularExpression(
        pattern: #"[\"'](?:durationMs|duration_ms|duration)[\"']\s*:"#,
        options: [.caseInsensitive]
    )
    private static let jsonSuccessFlagRegex = try! NSRegularExpression(
        pattern: #"[\"'](?:success|ok)[\"']\s*:\s*true"#,
        options: [.caseInsensitive]
    )
    private static let jsonErrorTextRegex = try! NSRegularExpression(
        pattern: #"[\"']error[\"']\s*:\s*[\"'][^\"']+[\"']"#,
        options: [.caseInsensitive]
    )
    private static let livenessScanCharacterLimit = 32768

    package static func parseMetadata(raw: String?) -> Metadata {
        parseMetadata(raw: raw, context: nil)
    }

    package static func parseMetadata(raw: String?, context: AgentToolResultProcessingContext?) -> Metadata {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            return Metadata(isRunning: false, statusWord: nil, exitCode: nil, processID: nil, isSummaryOnly: false)
        }
        if let context {
            return context.bashMetadata(raw: trimmed) {
                cache.metadata(raw: trimmed) {
                    parseLivenessMetadata(raw: trimmed)
                }
            }
        }
        return cache.metadata(raw: trimmed) {
            parseLivenessMetadata(raw: trimmed)
        }
    }

    package static func parseLivenessMetadata(raw: String?) -> Metadata {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            return Metadata(isRunning: false, statusWord: nil, exitCode: nil, processID: nil, isSummaryOnly: false)
        }
        let scanText = livenessScanText(from: trimmed)
        let plainTextHint = plainTextCommandExecutionHint(raw: scanText)
        let capturedStatusWord = captureFirstGroup(in: scanText, regex: jsonStatusRegex, group: 1)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let statusWord = capturedStatusWord ?? plainTextHint.statusWord
        let capturedExitCode = captureFirstGroup(in: scanText, regex: jsonExitCodeRegex, group: 1).flatMap(Int.init)
        let exitCode = capturedExitCode ?? plainTextHint.exitCode
        let processID = captureFirstGroup(in: scanText, regex: jsonProcessIDRegex, group: 1) ?? plainTextHint.processID
        let scanRange = NSRange(scanText.startIndex ..< scanText.endIndex, in: scanText)
        let hasDurationHint = jsonDurationRegex.firstMatch(
            in: scanText,
            options: [],
            range: scanRange
        ) != nil
        let hasSuccessFlag = jsonSuccessFlagRegex.firstMatch(in: scanText, options: [], range: scanRange) != nil
        let hasErrorText = jsonErrorTextRegex.firstMatch(in: scanText, options: [], range: scanRange) != nil
        let isSummaryOnly = scanText.range(of: #""summary_only"\s*:\s*true"#, options: [.regularExpression, .caseInsensitive]) != nil
            || scanText.range(of: #""summaryOnly"\s*:\s*true"#, options: [.regularExpression, .caseInsensitive]) != nil
        let isRunning: Bool = {
            if plainTextHint.isRunning {
                return true
            }
            if AgentTranscriptToolStatusSemantics.isRunningStatusWord(statusWord) {
                return true
            }
            if hasSuccessFlag || hasErrorText {
                return false
            }
            if let exitCode, exitCode >= 0 {
                return false
            }
            if let statusWord, AgentTranscriptToolStatusSemantics.isTerminalStatusWord(statusWord) {
                if exitCode != nil, exitCode ?? 0 < 0, processID?.isEmpty == false, !hasDurationHint {
                    return true
                }
                return false
            }
            if exitCode != nil {
                return false
            }
            return processID?.isEmpty == false
        }()
        return Metadata(
            isRunning: isRunning,
            statusWord: statusWord,
            exitCode: exitCode,
            processID: processID,
            isSummaryOnly: isSummaryOnly
        )
    }

    private static func livenessScanText(from raw: String) -> String {
        let limit = livenessScanCharacterLimit
        guard raw.count > limit * 2 else { return raw }
        return String(raw.prefix(limit)) + "\n" + String(raw.suffix(limit))
    }

    package static func parse(raw: String?, argsJSON: String?) -> ParsedResult {
        parse(raw: raw, argsJSON: argsJSON, context: nil)
    }

    package static func parse(raw: String?, argsJSON: String?, context: AgentToolResultProcessingContext?) -> ParsedResult {
        let rawValue = raw ?? ""
        let normalizedRaw = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArgs = argsJSON?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if normalizedRaw.isEmpty {
            return ParsedResult(
                isRunning: false,
                command: command(from: trimmedArgs).map(cleanCommandText),
                statusWord: nil,
                exitCode: nil,
                output: nil,
                processID: nil,
                isSummaryOnly: false
            )
        }
        return cache.parsed(raw: rawValue, argsJSON: trimmedArgs) {
            let analysis = analyze(raw: rawValue)
            let metadata = analysis.metadata
            if let object = analysis.object {
                let commandText = command(from: object) ?? command(from: trimmedArgs)
                return ParsedResult(
                    isRunning: metadata.isRunning,
                    command: commandText.map(cleanCommandText),
                    statusWord: metadata.statusWord,
                    exitCode: metadata.exitCode,
                    output: outputText(from: object),
                    processID: metadata.processID,
                    isSummaryOnly: metadata.isSummaryOnly
                )
            }

            return ParsedResult(
                isRunning: metadata.isRunning,
                command: command(from: trimmedArgs).map(cleanCommandText),
                statusWord: metadata.statusWord,
                exitCode: metadata.exitCode,
                output: analysis.rawFallbackOutput,
                processID: metadata.processID,
                isSummaryOnly: metadata.isSummaryOnly
            )
        }
    }

    package static func command(from rawJSON: String?) -> String? {
        guard let rawJSON else { return nil }
        let trimmed = rawJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let data = trimmed.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data, options: [])
        {
            return command(fromAny: json)
        }
        return trimmed
    }

    package static func resultJSON(
        statusWord: String,
        command: String?,
        processID: String?,
        output: String?,
        exitCode: Int?,
        summaryOnly: Bool = false
    ) -> String {
        var object: [String: Any] = [
            "type": "commandExecution",
            "status": statusWord
        ]
        if let command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            object["command"] = command
        }
        if let processID, !processID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            object["processId"] = processID
        }
        if let output, !output.isEmpty {
            object["aggregatedOutput"] = output
        }
        if let exitCode {
            object["exitCode"] = exitCode
        }
        if summaryOnly {
            object["summary_only"] = true
        }
        if let data = try? JSONSerialization.data(withJSONObject: object, options: []),
           let json = String(data: data, encoding: .utf8)
        {
            return json
        }
        return #"{\"type\":\"commandExecution\",\"status\":\"\#(statusWord)\"}"#
    }

    package static func hasCommandCompletionTimingHint(_ object: [String: Any]) -> Bool {
        if ToolRawJSON.int(object, key: "durationMs") != nil
            || ToolRawJSON.int(object, key: "duration_ms") != nil
        {
            return true
        }
        if object["duration"] != nil {
            return true
        }
        return false
    }

    private static func analyze(raw: String) -> Analysis {
        if let object = ToolRawJSON.object(from: raw) {
            let statusWord = ToolRawJSON.string(object, key: "status")?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let exitCode = commandExitCode(from: object)
            let hasNegativeExitCode = (exitCode != nil && (exitCode ?? 0) < 0)
            let hasTerminalExitCode = (exitCode != nil && (exitCode ?? 0) >= 0)
            let isCommandLike = isCommandType(object) || hasAnyCommandValue(object)
            let processID = commandProcessID(from: object)
            let hasCompletionTimingHint = hasCommandCompletionTimingHint(object)
            let hasSuccessFlag = ToolRawJSON.bool(object, key: "success") == true
                || ToolRawJSON.bool(object, key: "ok") == true
            let hasErrorText = ToolRawJSON.string(object, key: "error")?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty == false

            let isRunning = if AgentTranscriptToolStatusSemantics.isRunningStatusWord(statusWord) {
                true
            } else if hasTerminalExitCode {
                false
            } else if hasSuccessFlag || hasErrorText {
                false
            } else if AgentTranscriptToolStatusSemantics.isTerminalStatusWord(statusWord) {
                if hasNegativeExitCode,
                   isCommandLike,
                   processID != nil,
                   !hasCompletionTimingHint
                {
                    true
                } else {
                    false
                }
            } else if isCommandLike, processID != nil {
                true
            } else if isCommandLike {
                false
            } else {
                false
            }

            let isSummaryOnly = ToolRawJSON.bool(object, key: "summary_only") == true
                || ToolRawJSON.bool(object, key: "summaryOnly") == true
            return Analysis(
                object: object,
                metadata: Metadata(
                    isRunning: isRunning,
                    statusWord: statusWord,
                    exitCode: exitCode,
                    processID: processID,
                    isSummaryOnly: isSummaryOnly
                ),
                rawFallbackOutput: nil
            )
        }

        let outputFallback = raw.isEmpty ? nil : raw
        let plainTextHint = plainTextCommandExecutionHint(raw: raw)

        return Analysis(
            object: nil,
            metadata: Metadata(
                isRunning: plainTextHint.isRunning,
                statusWord: plainTextHint.statusWord,
                exitCode: plainTextHint.exitCode,
                processID: plainTextHint.processID,
                isSummaryOnly: false
            ),
            rawFallbackOutput: outputFallback
        )
    }

    private static func isCommandType(_ object: [String: Any]) -> Bool {
        let type = ToolRawJSON.string(object, key: "type")?.lowercased() ?? ""
        return type.contains("command")
    }

    private static func hasAnyCommandValue(_ object: [String: Any]) -> Bool {
        for key in commandKeys {
            if let value = stringValue(object, key: key),
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return true
            }
        }
        return false
    }

    private static func commandExitCode(from object: [String: Any]) -> Int? {
        ToolRawJSON.int(object, key: "exitCode")
            ?? ToolRawJSON.int(object, key: "exit_code")
            ?? ToolRawJSON.int(object, key: "code")
    }

    private static func commandProcessID(from object: [String: Any]) -> String? {
        stringValue(object, key: "processId")
            ?? stringValue(object, key: "process_id")
    }

    private static func command(from object: [String: Any]) -> String? {
        for key in commandKeys {
            if let command = stringValue(object, key: key),
               !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return command
            }
        }
        if let invocation = object["invocation"] as? [String: Any],
           let nested = command(from: invocation)
        {
            return nested
        }
        if let arguments = object["arguments"],
           let nested = command(fromAny: arguments)
        {
            return nested
        }
        if let payload = object["payload"] as? [String: Any],
           let nested = command(from: payload)
        {
            return nested
        }
        return nil
    }

    private static func command(fromAny value: Any) -> String? {
        if let object = value as? [String: Any] {
            return command(from: object)
        }
        if let array = value as? [Any] {
            return AgentToolResultProcessingContext.joinedStringArrayValue(from: array)
        }
        return AgentToolResultProcessingContext.scalarCommandText(from: value, parseNested: command(fromAny:))
    }

    private static func outputText(from object: [String: Any]) -> String? {
        for key in [
            "delta",
            "outputDelta",
            "output_delta",
            "aggregatedOutput",
            "aggregated_output",
            "formattedOutput",
            "formatted_output",
            "recentOutput",
            "recent_output",
            "combinedOutput",
            "combined_output",
            "output",
            "stdout",
            "stderr",
            "text",
            "message",
            "content",
            "result",
            "log",
            "logs"
        ] {
            if let value = stringValue(object, key: key) {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return value
                }
            }
        }
        return nil
    }

    private static func stringValue(_ object: [String: Any], key: String) -> String? {
        if let value = AgentToolResultProcessingContext.stringValue(object, keys: [key]) {
            return value
        }
        // This output parser intentionally accepts only strings within arrays.
        if let array = object[key] as? [Any] {
            let parts = array
                .compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        }
        return nil
    }

    private static func cleanCommandText(_ raw: String) -> String {
        var command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return command }

        if let unwrapped = captureFirstGroup(in: command, regex: shellCommandWrapperRegex, group: 2)
            ?? captureFirstGroup(in: command, regex: shellCommandWrapperRegex, group: 3)
        {
            command = unwrapped.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let stripped = captureFirstGroup(
            in: command,
            regex: leadingDirectoryCommandRegex,
            group: 1
        ) {
            command = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return command
    }

    private static func plainTextCommandExecutionHint(
        raw: String?
    ) -> (isRunning: Bool, statusWord: String?, exitCode: Int?, processID: String?) {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return (false, nil, nil, nil)
        }
        let lowered = raw.lowercased()

        if let sessionID = captureFirstGroup(
            in: raw,
            regex: plainTextRunningSessionIDRegex,
            group: 1
        ) {
            return (true, "running", nil, "session:\(sessionID)")
        }
        if lowered.contains("process running with session id")
            || lowered.contains(#""status":"running""#)
            || lowered.contains(#""status": "running""#)
        {
            return (true, "running", nil, nil)
        }
        if let exitCodeText = captureFirstGroup(
            in: raw,
            regex: plainTextExitCodeRegex,
            group: 1
        ),
            let exitCode = Int(exitCodeText)
        {
            return (false, exitCode == 0 ? "completed" : "failed", exitCode, nil)
        }
        if lowered.contains("stdin is closed for this session") {
            return (false, "failed", nil, nil)
        }
        return (false, nil, nil, nil)
    }

    private static func captureFirstGroup(
        in text: String,
        regex: NSRegularExpression,
        group: Int
    ) -> String? {
        let range = NSRange(text.startIndex ..< text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else { return nil }
        guard match.numberOfRanges > group else { return nil }
        let groupRange = match.range(at: group)
        guard groupRange.location != NSNotFound,
              let swiftRange = Range(groupRange, in: text)
        else { return nil }
        let captured = String(text[swiftRange])
        return captured.isEmpty ? nil : captured
    }
}

package final class AgentToolResultProcessingContext: @unchecked Sendable {
    package static func scalarCommandText(from value: Any, parseNested: (Any) -> String?) -> String? {
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") || trimmed.hasPrefix("\""),
               let data = trimmed.data(using: .utf8),
               let nested = try? JSONSerialization.jsonObject(with: data, options: []),
               let nestedCommand = parseNested(nested)
            {
                return nestedCommand
            }
            if let unquoted = unquotedCommandText(trimmed) {
                return unquoted
            }
            return trimmed
        }
        if let number = value as? NSNumber {
            let text = number.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        return nil
    }

    package static func unquotedCommandText(_ raw: String) -> String? {
        guard raw.count >= 2 else { return nil }
        guard let first = raw.first, let last = raw.last, first == last, first == "\"" || first == "'" else {
            return nil
        }
        let inner = String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        return inner.isEmpty ? nil : inner
    }

    package static func joinedStringArrayValue(from value: Any) -> String? {
        guard let array = value as? [Any] else { return nil }
        let parts = array.compactMap { element -> String? in
            if let string = element as? String {
                let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            if let number = element as? NSNumber {
                let trimmed = number.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    package static func toolResultObject(from raw: String?) -> [String: Any]? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data),
              let object = json as? [String: Any]
        else {
            return nil
        }
        return object
    }

    package static func stringValue(_ object: [String: Any]?, keys: [String]) -> String? {
        guard let object else { return nil }
        for key in keys {
            if let value = object[key] as? String { return value }
            if let value = object[key] as? NSNumber { return value.stringValue }
        }
        return nil
    }

    package static func boolValue(_ object: [String: Any]?, keys: [String]) -> Bool? {
        guard let object else { return nil }
        for key in keys {
            if let value = object[key] as? Bool { return value }
            if let value = object[key] as? NSNumber { return value.boolValue }
        }
        return nil
    }

    package static func intValue(_ object: [String: Any]?, keys: [String]) -> Int? {
        guard let object else { return nil }
        for key in keys {
            if let value = object[key] as? Int { return value }
            if let value = object[key] as? NSNumber { return value.intValue }
            if let value = object[key] as? String,
               let intValue = Int(value.trimmingCharacters(in: .whitespacesAndNewlines))
            {
                return intValue
            }
        }
        return nil
    }

    package static let maxCachedJSONEntryCount = 128
    package static let maxCachedJSONBytes = 16384

    package enum JSONCacheValue {
        case parsed([String: Any])
        case missing
    }

    package enum ToolExecutionLookup {
        case hit(AgentTranscriptToolExecution?)
        case miss
    }

    private let lock = NSLock()
    private var jsonObjectByRaw: [String: JSONCacheValue] = [:]
    private var toolExecutionByItemID: [UUID: AgentTranscriptToolExecution] = [:]
    private var missingToolExecutionItemIDs: Set<UUID> = []
    private var bashMetadataByRaw: [String: BashToolResultParser.Metadata] = [:]
    private struct ToolNameFacts {
        let normalized: String?
        let pathSignal: String?
    }

    private var toolNameFactsByRaw: [String: ToolNameFacts] = [:]
    /// When false, item-ID-keyed execution lookups always miss and stores are dropped.
    /// Content-addressed caches (JSON parses, bash metadata) are unaffected. Used by
    /// passes that must not let one activity's execution be reused for another activity
    /// that happens to share its item ID.
    private let cachesToolExecutions: Bool
    #if DEBUG || EDIT_FLOW_PERF
        private var metrics: AgentToolResultProcessingMetrics = .zero
    #endif

    package init(cachesToolExecutions: Bool = true) {
        self.cachesToolExecutions = cachesToolExecutions
    }

    package func jsonObject(from raw: String?) -> [String: Any]? {
        guard let normalizedRaw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalizedRaw.isEmpty
        else {
            return nil
        }
        let byteCount = normalizedRaw.utf8.count
        lock.lock()
        #if DEBUG || EDIT_FLOW_PERF
            metrics.jsonParseAttemptCount += 1
            metrics.jsonParseByteCount += byteCount
        #endif
        if let cached = jsonObjectByRaw[normalizedRaw] {
            #if DEBUG || EDIT_FLOW_PERF
                metrics.jsonParseCacheHitCount += 1
            #endif
            lock.unlock()
            switch cached {
            case let .parsed(object):
                return object
            case .missing:
                return nil
            }
        }
        #if DEBUG || EDIT_FLOW_PERF
            metrics.jsonParseCacheMissCount += 1
        #endif
        let shouldCache = byteCount <= Self.maxCachedJSONBytes
            && jsonObjectByRaw.count < Self.maxCachedJSONEntryCount
        lock.unlock()

        guard let data = normalizedRaw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            lock.lock()
            #if DEBUG || EDIT_FLOW_PERF
                metrics.jsonParseFailureCount += 1
            #endif
            if shouldCache {
                jsonObjectByRaw[normalizedRaw] = .missing
            }
            lock.unlock()
            return nil
        }

        lock.lock()
        #if DEBUG || EDIT_FLOW_PERF
            metrics.jsonParseSuccessCount += 1
        #endif
        if shouldCache {
            jsonObjectByRaw[normalizedRaw] = .parsed(json)
        }
        lock.unlock()
        return json
    }

    /// Content-keyed and bounded like the JSON cache; independent of item-ID reuse.
    private func toolNameFacts(_ raw: String?) -> ToolNameFacts? {
        guard let raw else { return nil }
        // Swift String keys equate NFC/NFD spellings. Keep non-ASCII names on
        // the uncached path so normalized names and path signals preserve bytes.
        let cacheable = raw.utf8.count <= 256 && raw.utf8.allSatisfy { $0 < 0x80 }
        if cacheable {
            lock.lock()
            let cached = toolNameFactsByRaw[raw]
            lock.unlock()
            if let cached { return cached }
        }
        let facts = ToolNameFacts(
            normalized: AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(raw),
            pathSignal: AgentTranscriptToolVisibilityPolicy.pathSignal(fromPathLikeToolName: raw)
        )
        if cacheable {
            lock.lock()
            if toolNameFactsByRaw.count < 128 { toolNameFactsByRaw[raw] = facts }
            lock.unlock()
        }
        return facts
    }

    package func normalizedToolName(_ raw: String?) -> String? {
        toolNameFacts(raw)?.normalized
    }

    package func pathSignal(fromToolName raw: String?) -> String? {
        toolNameFacts(raw)?.pathSignal
    }

    package func lookupToolExecution(for itemID: UUID) -> ToolExecutionLookup {
        guard cachesToolExecutions else { return .miss }
        lock.lock()
        if let cached = toolExecutionByItemID[itemID] {
            #if DEBUG || EDIT_FLOW_PERF
                metrics.toolExecutionCacheHitCount += 1
            #endif
            lock.unlock()
            return .hit(cached)
        }
        if missingToolExecutionItemIDs.contains(itemID) {
            #if DEBUG || EDIT_FLOW_PERF
                metrics.toolExecutionCacheHitCount += 1
            #endif
            lock.unlock()
            return .hit(nil)
        }
        #if DEBUG || EDIT_FLOW_PERF
            metrics.toolExecutionCacheMissCount += 1
        #endif
        lock.unlock()
        return .miss
    }

    package func storeToolExecution(_ execution: AgentTranscriptToolExecution, for itemID: UUID) {
        guard cachesToolExecutions else { return }
        lock.lock()
        toolExecutionByItemID[itemID] = execution
        missingToolExecutionItemIDs.remove(itemID)
        lock.unlock()
    }

    package func markMissingToolExecution(for itemID: UUID) {
        guard cachesToolExecutions else { return }
        lock.lock()
        missingToolExecutionItemIDs.insert(itemID)
        toolExecutionByItemID.removeValue(forKey: itemID)
        lock.unlock()
    }

    package func bashMetadata(raw: String?, compute: () -> BashToolResultParser.Metadata) -> BashToolResultParser.Metadata {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return compute() }
        lock.lock()
        if let cached = bashMetadataByRaw[trimmed] {
            #if DEBUG || EDIT_FLOW_PERF
                metrics.bashMetadataCacheHitCount += 1
            #endif
            lock.unlock()
            return cached
        }
        #if DEBUG || EDIT_FLOW_PERF
            metrics.bashMetadataCacheMissCount += 1
        #endif
        lock.unlock()

        let value = compute()
        lock.lock()
        if bashMetadataByRaw.count > 255 {
            bashMetadataByRaw.removeAll(keepingCapacity: true)
        }
        bashMetadataByRaw[trimmed] = value
        lock.unlock()
        return value
    }

    package func recordRegexCapture() {
        #if DEBUG || EDIT_FLOW_PERF
            lock.lock()
            metrics.regexCaptureCallCount += 1
            lock.unlock()
        #endif
    }

    package func snapshotMetrics() -> AgentToolResultProcessingMetrics {
        #if DEBUG || EDIT_FLOW_PERF
            lock.lock()
            let snapshot = metrics
            lock.unlock()
            return snapshot
        #else
            return .zero
        #endif
    }
}

private struct ClusterSummaryCacheKey: Hashable {
    let rowIDs: [UUID]
    let isComputerUseCompanionRun: Bool
    let narrationUTF8: [UInt8]?
}

private final class AgentTranscriptProjectionBuildContext {
    let processingContext: AgentToolResultProcessingContext
    let excludingQuiet: Bool
    let replyPresentation: Bool
    var replyState: AgentTranscriptReplyClassifier.State = .inactive
    var spanReplyIDs = Set<UUID>()
    var spanReplyIndices: [Int] = []
    var spanConclusionCuts: [(index: Int, block: AgentTranscriptRenderBlock)] = []
    var activityReplyBuckets: [UUID: Int] = [:]
    var activityToolSlots: [UUID: Int] = [:]
    var clusterSummaryByRowIDs: [ClusterSummaryCacheKey: AgentTranscriptClusterSummary] = [:]

    init(processingContext: AgentToolResultProcessingContext = AgentToolResultProcessingContext(), excludingQuiet: Bool = false, replyPresentation: Bool = false) {
        self.processingContext = processingContext
        self.excludingQuiet = excludingQuiet
        self.replyPresentation = replyPresentation
    }
}

/// Internal for tests; production code treats it as an implementation detail.
package struct CollapsibleLeafDescriptor {
    package let kind: AgentTranscriptRenderBlockKind
    package let rowCount: Int
    package let containsProgressNote: Bool
    package let isReply: Bool
    package let replyBucket: Int
    package let toolSlot: Int?
    package let activityID: UUID?

    package init(
        kind: AgentTranscriptRenderBlockKind,
        rowCount: Int,
        containsProgressNote: Bool = false,
        isReply: Bool = false,
        replyBucket: Int = 0,
        toolSlot: Int? = nil,
        activityID: UUID? = nil
    ) {
        self.kind = kind
        self.rowCount = rowCount
        self.containsProgressNote = containsProgressNote
        self.isReply = isReply
        self.replyBucket = replyBucket
        self.toolSlot = toolSlot
        self.activityID = activityID
    }
}

package enum AgentTranscriptToolNormalizer {
    package static func stableExecutionID(for item: AgentChatItem) -> String {
        if let invocationID = item.toolInvocationID {
            return invocationID.uuidString.lowercased()
        }
        let toolName = normalizedToolName(item.toolName) ?? ""
        let signature = [toolName, item.toolArgsJSON ?? item.toolResultJSON ?? "", String(item.sequenceIndex)].joined(separator: "|")
        let digest = SHA256.hash(data: Data(signature.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    package static func normalizedToolName(_ raw: String?, context: AgentToolResultProcessingContext? = nil) -> String? {
        if let context { return context.normalizedToolName(raw) }
        return AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(raw)
    }

    package static func toolExecution(for item: AgentChatItem) -> AgentTranscriptToolExecution? {
        toolExecution(for: item, context: nil)
    }

    package static func toolExecution(
        for item: AgentChatItem,
        context: AgentToolResultProcessingContext?
    ) -> AgentTranscriptToolExecution? {
        if let context {
            switch context.lookupToolExecution(for: item.id) {
            case let .hit(execution):
                return execution
            case .miss:
                break
            }
        }
        guard item.kind == .toolCall || item.kind == .toolResult else {
            context?.markMissingToolExecution(for: item.id)
            return nil
        }
        let normalizedToolName = AgentTranscriptToolNormalizer.normalizedToolName(item.toolName, context: context) ?? ""
        let argsObject = jsonObject(from: item.toolArgsJSON, context: context)
        let resultObject = item.kind == .toolResult && normalizedToolName != "bash"
            ? jsonObject(from: item.toolResultJSON, context: context)
            : nil
        let status = status(for: item, resultObject: resultObject, context: context)
        let bashMetadata = normalizedToolName == "bash"
            ? BashToolResultParser.parseMetadata(raw: item.toolResultJSON, context: context)
            : nil
        let summaryOnly = bashMetadata?.isSummaryOnly ?? isSummaryOnly(resultObject: resultObject)
        let processID = bashMetadata?.processID ?? AgentToolResultProcessingContext.stringValue(resultObject, keys: ["processId", "process_id"])
        let exitCode = bashMetadata?.exitCode ?? AgentToolResultProcessingContext.intValue(resultObject, keys: ["exitCode", "exit_code", "code"])
        var keyPaths = extractKeyPaths(argsObject: argsObject, resultObject: resultObject)
        let pathSignal = if let context {
            context.pathSignal(fromToolName: item.toolName)
        } else {
            AgentTranscriptToolVisibilityPolicy.pathSignal(fromPathLikeToolName: item.toolName)
        }
        if let pathSignal, !keyPaths.contains(pathSignal) {
            keyPaths.insert(pathSignal, at: 0)
        }
        let execution = AgentTranscriptToolExecution(
            stableExecutionID: stableExecutionID(for: item),
            toolName: normalizedToolName.isEmpty ? item.toolName : normalizedToolName,
            invocationID: item.toolInvocationID,
            argsJSON: item.toolArgsJSON,
            resultJSON: item.toolResultJSON,
            toolIsError: item.toolIsError,
            status: status,
            summaryOnly: summaryOnly,
            processID: processID,
            exitCode: exitCode,
            summaryText: summaryText(for: item, keyPaths: keyPaths, status: status, context: context),
            keyPaths: keyPaths
        )
        context?.storeToolExecution(execution, for: item.id)
        return execution
    }

    package static func status(for item: AgentChatItem) -> AgentTranscriptToolStatus {
        status(for: item, context: nil)
    }

    package static func status(
        for item: AgentChatItem,
        context: AgentToolResultProcessingContext?
    ) -> AgentTranscriptToolStatus {
        let normalizedToolName = normalizedToolName(item.toolName, context: context) ?? ""
        let resultObject = normalizedToolName == "bash"
            ? nil
            : jsonObject(from: item.toolResultJSON, context: context)
        return status(for: item, resultObject: resultObject, context: context)
    }

    private static func status(
        for item: AgentChatItem,
        resultObject: [String: Any]?,
        context: AgentToolResultProcessingContext? = nil
    ) -> AgentTranscriptToolStatus {
        guard item.kind == .toolCall || item.kind == .toolResult else { return .unknown }
        if item.kind == .toolCall {
            return .pending
        }
        let normalizedToolName = normalizedToolName(item.toolName, context: context) ?? ""
        if ["ask_oracle", "oracle_chat_log"].contains(normalizedToolName),
           AgentTranscriptToolStatusSemantics.isBackgroundOracleResult(resultObject), resultObject?["oracle_results"] == nil
        {
            return item.toolIsError == true ? .failed : .success
        }
        if normalizedToolName == "agent_run" || normalizedToolName == "agent_explore" {
            if let status = transcriptStatusForAgentRunStatusWord(
                AgentToolResultProcessingContext.stringValue(resultObject, keys: ["status"])
            ) {
                return status
            }
            if let toolIsError = item.toolIsError {
                return toolIsError ? .failed : .success
            }
            if let isError = AgentToolResultProcessingContext.boolValue(resultObject, keys: ["is_error", "isError"]) {
                return isError ? .failed : .success
            }
            return .unknown
        }
        if normalizedToolName == "ask_oracle" || normalizedToolName == "oracle_send" || normalizedToolName == "context_builder" {
            // A settled group can have completed lanes even when its transport reports an error.
            if normalizedToolName != "context_builder", AgentToolResultProcessingContext.stringValue(resultObject, keys: ["status"]) == "partial_failure" {
                return .warning
            }
            if item.toolIsError == true {
                let nativeStatus = AgentTranscriptToolStatusSemantics.normalizedStatusWord(AgentToolResultProcessingContext.stringValue(resultObject, keys: ["status", "result", "outcome", "state"]))
                return nativeStatus == "cancelled" ? .cancelled : .failed
            }
            if normalizedToolName == "context_builder" {
                // The existing transcript status owns the effective operation outcome,
                // even when optional lane detail cannot fit the persisted summary.
                let outerStatus = AgentTranscriptToolStatusSemantics.normalizedStatusWord(AgentToolResultProcessingContext.stringValue(resultObject, keys: ["status"]))
                if outerStatus == "success",
                   let branch = ContextBuilderFollowUpBranch.select(responseType: AgentToolResultProcessingContext.stringValue(resultObject, keys: ["response_type", "responseType"])),
                   let reply = resultObject?[branch.rawValue] as? [String: Any],
                   let count = AgentToolResultProcessingContext.intValue(reply, keys: ["oracle_count"]), count > 1
                {
                    switch AgentToolResultProcessingContext.stringValue(reply, keys: ["status"]) {
                    case "partial_failure": return .warning
                    case "failed": return .failed
                    default: break
                    }
                }
            }
        }
        if normalizedToolName == "bash" {
            let metadata = BashToolResultParser.parseMetadata(raw: item.toolResultJSON, context: context)
            let statusWord = AgentTranscriptToolStatusSemantics.normalizedBashStatusWord(
                metadata: metadata,
                rawObject: resultObject
            )
            let status = AgentTranscriptToolStatusSemantics.transcriptStatus(fromNormalizedStatusWord: statusWord)
            if status != .unknown {
                return status
            }
            if let exitCode = metadata.exitCode {
                return exitCode == 0 ? .success : .failed
            }
        }
        if let object = resultObject {
            if let rawStatus = AgentTranscriptToolStatusSemantics.normalizedStatusWord(
                AgentToolResultProcessingContext.stringValue(object, keys: ["status", "result", "outcome", "state"])
            ) {
                let status = AgentTranscriptToolStatusSemantics.transcriptStatus(fromNormalizedStatusWord: rawStatus)
                if status != .unknown {
                    return status
                }
            }
            if let isError = AgentToolResultProcessingContext.boolValue(object, keys: ["is_error", "isError"]) {
                return isError ? .failed : .success
            }
            if let exitCode = AgentToolResultProcessingContext.intValue(object, keys: ["exitCode", "exit_code", "code"]) {
                return exitCode == 0 ? .success : .failed
            }
        }
        if let toolIsError = item.toolIsError {
            return toolIsError ? .failed : .success
        }
        return .unknown
    }

    package static func isSummaryOnly(raw: String?) -> Bool {
        isSummaryOnly(raw: raw, context: nil)
    }

    package static func isSummaryOnly(raw: String?, context: AgentToolResultProcessingContext?) -> Bool {
        BashToolResultParser.parseMetadata(raw: raw, context: context).isSummaryOnly || isSummaryOnly(resultObject: jsonObject(from: raw, context: context))
    }

    private static func isSummaryOnly(resultObject: [String: Any]?) -> Bool {
        AgentToolResultProcessingContext.boolValue(resultObject, keys: ["summary_only", "summaryOnly"]) ?? false
    }

    private static func summaryText(for item: AgentChatItem, keyPaths: [String], status: AgentTranscriptToolStatus, context: AgentToolResultProcessingContext?) -> String? {
        if !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           item.kind != .toolResult
        {
            return item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let toolName = normalizedToolName(item.toolName, context: context) ?? item.toolName ?? "tool"
        let pathSummary = keyPaths.prefix(3).joined(separator: ", ")
        if !pathSummary.isEmpty {
            return "\(toolName) • \(status.rawValue) • \(pathSummary)"
        }
        return "\(toolName) • \(status.rawValue)"
    }

    private static func extractKeyPaths(
        argsObject: [String: Any]?,
        resultObject: [String: Any]?
    ) -> [String] {
        let object = argsObject ?? resultObject
        guard let object, !object.isEmpty else { return [] }
        var collected: [String] = []
        for key in ["path", "file_path", "filePath", "new_path", "newPath"] {
            if let value = AgentToolResultProcessingContext.stringValue(object, keys: [key]), !value.isEmpty {
                collected.append(value)
            }
        }
        if let paths = object["paths"] as? [String] {
            collected.append(contentsOf: paths.filter { !$0.isEmpty })
        }
        return Array(NSOrderedSet(array: collected)) as? [String] ?? collected
    }

    package static func jsonObject(
        from raw: String?,
        context: AgentToolResultProcessingContext? = nil
    ) -> [String: Any]? {
        if let context {
            return context.jsonObject(from: raw)
        }
        guard let normalizedRaw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalizedRaw.isEmpty,
              let data = normalizedRaw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return json
    }

    private static func transcriptStatusForAgentRunStatusWord(_ raw: String?) -> AgentTranscriptToolStatus? {
        guard let normalized = AgentTranscriptToolStatusSemantics.normalizedStatusWord(raw) else {
            return nil
        }
        switch normalized {
        case "running":
            return .running
        case "waiting_for_input":
            return .warning
        case "completed":
            return .success
        case "failed":
            return .failed
        case "cancelled":
            return .cancelled
        case "expired":
            return .warning
        default:
            return nil
        }
    }
}

private func mergedToolExecutionMetadata(
    _ preferred: AgentTranscriptToolExecution,
    with fallback: AgentTranscriptToolExecution
) -> AgentTranscriptToolExecution {
    var merged = preferred
    if merged.toolName == nil {
        merged.toolName = fallback.toolName
    }
    if merged.invocationID == nil {
        merged.invocationID = fallback.invocationID
    }
    if merged.argsJSON == nil {
        merged.argsJSON = fallback.argsJSON
    }
    if merged.resultJSON == nil {
        merged.resultJSON = fallback.resultJSON
    }
    if merged.toolIsError == nil {
        merged.toolIsError = fallback.toolIsError
    }
    if merged.processID == nil {
        merged.processID = fallback.processID
    }
    if merged.exitCode == nil {
        merged.exitCode = fallback.exitCode
    }
    if merged.summaryText?.isEmpty ?? true {
        merged.summaryText = fallback.summaryText
    }
    if !fallback.keyPaths.isEmpty || !merged.keyPaths.isEmpty {
        merged.keyPaths = Array(NSOrderedSet(array: fallback.keyPaths + merged.keyPaths)) as? [String]
            ?? (fallback.keyPaths + merged.keyPaths)
    }
    merged.summaryOnly = merged.summaryOnly || fallback.summaryOnly
    return merged
}

package struct AgentTranscriptImportPolicy: Equatable {
    package var hideAlwaysHiddenTools: Bool
    package var hidePendingQuestionToolCall: Bool

    package init(
        hideAlwaysHiddenTools: Bool = true,
        hidePendingQuestionToolCall: Bool = false
    ) {
        self.hideAlwaysHiddenTools = hideAlwaysHiddenTools
        self.hidePendingQuestionToolCall = hidePendingQuestionToolCall
    }

    package static let canonical = AgentTranscriptImportPolicy()

    package static func liveSession(hidePendingQuestionToolCall: Bool) -> AgentTranscriptImportPolicy {
        AgentTranscriptImportPolicy(
            hideAlwaysHiddenTools: true,
            hidePendingQuestionToolCall: hidePendingQuestionToolCall
        )
    }
}

package enum AgentTranscriptSummaryTextFormatter {
    package static func clusterSummary(
        executions: [AgentTranscriptToolExecution], shortNarration: String?,
        semanticOverride: ClusterToolCategory.SummaryTitleSemantic? = nil,
        processingContext: AgentToolResultProcessingContext? = nil
    ) -> AgentTranscriptClusterSummary {
        let normalizedNames = executions.compactMap { execution -> String? in
            let name = AgentTranscriptToolNormalizer.normalizedToolName(execution.toolName, context: processingContext) ?? ""
            return name.isEmpty ? nil : name
        }
        let toolNames = Array(NSOrderedSet(array: normalizedNames)) as? [String] ?? normalizedNames
        let counts = normalizedNames.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        let keyPaths = Array(NSOrderedSet(array: executions.flatMap(\.keyPaths))) as? [String] ?? []
        let summary = AgentTranscriptClusterSummary(
            toolCount: executions.count, toolNames: Array(toolNames.prefix(6)), toolNameCounts: counts,
            toolGroups: ClusterToolCategory.buildGroups(toolNames: counts.isEmpty ? toolNames : Array(counts.keys.sorted()), counts: counts),
            keyPaths: Array(keyPaths.prefix(6)),
            containsRunningWork: executions.contains { $0.status == .running || $0.status == .pending },
            containsFailure: executions.contains { $0.status == .failed || $0.status == .cancelled },
            containsWarning: executions.contains { $0.status == .warning }, shortNarration: shortNarration
        )
        return AgentTranscriptClusterSummary(
            toolCount: summary.toolCount, toolNames: summary.toolNames, toolNameCounts: summary.toolNameCounts,
            toolGroups: summary.toolGroups, keyPaths: summary.keyPaths,
            containsRunningWork: summary.containsRunningWork, containsFailure: summary.containsFailure,
            containsWarning: summary.containsWarning, shortNarration: summary.shortNarration,
            collapsedDisplay: collapsedDisplay(for: summary, fallbackCount: summary.toolCount, semanticOverride: semanticOverride)
        )
    }

    package static func displayNarration(_ text: String) -> String? {
        let sanitized = text.sanitizedForDisplay
        guard !sanitized.isEmpty else { return nil }
        return sanitized.count > 120 ? String(sanitized.prefix(120)) + "…" : sanitized
    }

    package static func summaryTitle(
        for summary: AgentTranscriptClusterSummary?,
        fallbackCount: Int,
        semanticOverride: ClusterToolCategory.SummaryTitleSemantic? = nil,
        fallbackTitle: String? = nil
    ) -> String {
        let fallbackTitle = fallbackTitle ?? (fallbackCount == 1 ? "Update" : "Updates")
        guard let summary else { return fallbackTitle }
        switch semanticOverride ?? ClusterToolCategory.summaryTitleSemantic(
            toolNames: summary.toolNames,
            toolNameCounts: summary.toolNameCounts,
            containsRunningWork: summary.containsRunningWork
        ) {
        case .computerUse:
            return "Computer Use · \(summary.toolCount) actions"
        case .running:
            return "Running"
        case .exploredAndEdited:
            return "Explored & edited"
        case .madeChanges:
            return "Made changes"
        case .ranCommands:
            return "Ran commands"
        case .agentActivity:
            return "Agent activity"
        case .exploredCodebase:
            return "Explored codebase"
        case .toolActivity:
            return "Tool activity"
        case .none:
            return fallbackTitle
        }
    }

    package static func groupedSummarySubtitle(summary: AgentTranscriptGroupedHistorySummary) -> String {
        var parts: [String] = []
        if summary.hiddenAssistantCount > 0 {
            parts.append("\(summary.hiddenAssistantCount) assistant")
        }
        if summary.hiddenProgressCount > 0 {
            parts.append("\(summary.hiddenProgressCount) progress")
        }
        if summary.hiddenNoteCount > 0 {
            parts.append("\(summary.hiddenNoteCount) notes")
        }
        return parts.joined(separator: " • ")
    }

    package static func collapsedDisplay(
        for summary: AgentTranscriptClusterSummary?,
        fallbackCount: Int,
        fallbackText: String? = nil,
        semanticOverride: ClusterToolCategory.SummaryTitleSemantic? = nil
    ) -> AgentTranscriptCollapsedSummaryDisplay {
        let narration = summary?.shortNarration?.trimmingCharacters(in: .whitespacesAndNewlines)
        let toolGroupText = collapsedToolGroupText(summary?.toolGroups ?? [])
        // The companion label already carries "N actions"; a second count badge would repeat it.
        let isComputerUseCluster = semanticOverride == .computerUse
        return AgentTranscriptCollapsedSummaryDisplay(
            title: summaryTitle(for: summary, fallbackCount: fallbackCount, semanticOverride: semanticOverride),
            count: isComputerUseCluster ? nil : (fallbackCount > 0 ? fallbackCount : nil),
            detailText: collapsedDetailText(
                narration: summary?.shortNarration,
                toolGroups: summary?.toolGroups ?? [],
                fallbackText: fallbackText
            ),
            narrationText: (narration?.isEmpty == false) ? narration : nil,
            toolGroupText: (toolGroupText?.isEmpty == false) ? toolGroupText : nil,
            status: collapsedStatus(for: summary)
        )
    }

    package static func collapsedDisplay(summary: AgentTranscriptGroupedHistorySummary) -> AgentTranscriptCollapsedSummaryDisplay {
        collapsedDisplay(
            for: summary.toolSummary,
            fallbackCount: summary.hiddenToolCardCount,
            fallbackText: groupedSummarySubtitle(summary: summary)
        )
    }

    package static func groupedHistorySystemText(summary: AgentTranscriptGroupedHistorySummary) -> String {
        var parts: [String] = []
        parts.append(summaryTitle(for: summary.toolSummary, fallbackCount: summary.hiddenToolCardCount))
        if summary.hiddenToolCardCount > 0 {
            let noun = summary.hiddenToolCardCount == 1 ? "tool call" : "tool calls"
            parts.append("\(summary.hiddenToolCardCount) hidden \(noun)")
        }
        let subtitle = groupedSummarySubtitle(summary: summary)
        if !subtitle.isEmpty {
            parts.append(subtitle)
        }
        if let narration = summary.toolSummary?.shortNarration?.trimmingCharacters(in: .whitespacesAndNewlines),
           !narration.isEmpty
        {
            parts.append(narration)
        }
        let chipSummary = toolChipSummaryText(summary: summary.toolSummary)
        if !chipSummary.isEmpty {
            parts.append(chipSummary)
        }
        return parts.joined(separator: " • ")
    }

    /// Handoff-optimized version: title + narration + tool names only (no counts, no folder paths).
    package static func groupedHistoryHandoffText(summary: AgentTranscriptGroupedHistorySummary) -> String {
        var parts: [String] = []
        parts.append(summaryTitle(for: summary.toolSummary, fallbackCount: summary.hiddenToolCardCount))
        if let narration = summary.toolSummary?.shortNarration?.trimmingCharacters(in: .whitespacesAndNewlines),
           !narration.isEmpty
        {
            parts.append(wordBoundaryTruncate(narration, maxLength: 150))
        }
        let toolNames = handoffToolChipText(summary: summary.toolSummary)
        if !toolNames.isEmpty {
            parts.append(toolNames)
        }
        return parts.joined(separator: " • ")
    }

    /// Truncates at a word boundary instead of mid-word.
    fileprivate static func wordBoundaryTruncate(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength else { return text }
        let trimmed = text.prefix(maxLength)
        if let lastSpace = trimmed.lastIndex(of: " ") {
            return String(trimmed[..<lastSpace]) + "…"
        }
        return String(trimmed) + "…"
    }

    private static func toolNameTokens(_ summary: AgentTranscriptClusterSummary) -> [String] {
        var tokens: [String] = []
        var seenTools = Set<String>()
        let uniqueTools = summary.toolNames.filter { toolName in
            let key = toolName.lowercased()
            if seenTools.contains(key) {
                return false
            }
            seenTools.insert(key)
            return true
        }
        for toolName in uniqueTools.prefix(4) {
            let count = summary.toolNameCounts[toolName] ?? summary.toolNameCounts[toolName.lowercased()] ?? 1
            tokens.append(count > 1 ? "\(toolName) ×\(count)" : toolName)
        }
        return tokens
    }

    /// Tool names only — excludes keyPaths (folder/file names) that leak into the UI chip list.
    private static func handoffToolChipText(summary: AgentTranscriptClusterSummary?) -> String {
        guard let summary else { return "" }
        let tokens = toolNameTokens(summary)
        return tokens.joined(separator: ", ")
    }

    private static func toolChipSummaryText(summary: AgentTranscriptClusterSummary?) -> String {
        guard let summary else { return "" }
        var tokens = toolNameTokens(summary)
        for path in summary.keyPaths.prefix(3) {
            let fileName = URL(fileURLWithPath: path).lastPathComponent
            tokens.append(fileName.isEmpty ? path : fileName)
        }
        if tokens.count < summary.toolNames.count {
            tokens.append("+\(summary.toolNames.count - tokens.count)")
        }
        return tokens.joined(separator: ", ")
    }

    private static func collapsedStatus(for summary: AgentTranscriptClusterSummary?) -> AgentTranscriptCollapsedSummaryStatus {
        guard let summary else { return .neutral }
        if summary.containsFailure {
            return .failure
        }
        if summary.containsWarning {
            return .warning
        }
        if summary.containsRunningWork {
            return .running
        }
        return .neutral
    }

    private static func collapsedDetailText(
        narration: String?,
        toolGroups: [ClusterToolGroup],
        fallbackText: String?
    ) -> String? {
        let parts = [
            narration?.trimmingCharacters(in: .whitespacesAndNewlines),
            collapsedToolGroupText(toolGroups),
            fallbackText?.trimmingCharacters(in: .whitespacesAndNewlines)
        ]
        .compactMap(\.self)
        .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        return Array(parts.prefix(2)).joined(separator: " • ")
    }

    private static func collapsedToolGroupText(_ toolGroups: [ClusterToolGroup]) -> String? {
        let labels = toolGroups.map(\.label).filter { !$0.isEmpty }
        guard !labels.isEmpty else { return nil }
        return labels.joined(separator: ", ")
    }
}

package enum AgentSourceItemIDRepair {
    package struct Result: Equatable {
        package let items: [AgentChatItem]
        package let diagnostics: [DuplicateDiagnostic]

        package var didRepair: Bool {
            !diagnostics.isEmpty
        }

        package init(
            items: [AgentChatItem],
            diagnostics: [DuplicateDiagnostic]
        ) {
            self.items = items
            self.diagnostics = diagnostics
        }
    }

    package enum RepairAction: Equatable {
        case droppedExactDuplicate
        case rekeyedNonIdenticalDuplicate(newID: UUID)

        package var logValue: String {
            switch self {
            case .droppedExactDuplicate:
                "dropped_exact_duplicate"
            case .rekeyedNonIdenticalDuplicate:
                "rekeyed_non_identical_duplicate"
            }
        }

        package var newID: UUID? {
            switch self {
            case .droppedExactDuplicate:
                nil
            case let .rekeyedNonIdenticalDuplicate(newID):
                newID
            }
        }
    }

    package enum RetainedPayloadRelationship: String, Equatable {
        case neitherRetained = "neither_retained"
        case firstOnly = "first_only"
        case duplicateOnly = "duplicate_only"
        case equal
        case different
    }

    package struct ItemSummary: Equatable {
        package let kind: AgentChatItemKind
        package let sequenceIndex: Int
        package let toolName: String?
        package let invocationID: UUID?
        package let summaryOnly: Bool?
        package let preservesRawPayload: Bool?
        package let retainsEphemeralRawPayload: Bool
        package let rawPayloadByteCount: Int
        package let persistedPayloadByteCount: Int?

        package var logValue: String {
            let toolValue = toolName ?? "nil"
            let invocationValue = invocationID?.uuidString ?? "nil"
            let summaryOnlyValue = summaryOnly.map { String($0) } ?? "nil"
            let preservesRawPayloadValue = preservesRawPayload.map { String($0) } ?? "nil"
            let persistedPayloadByteCountValue = persistedPayloadByteCount.map { String($0) } ?? "nil"
            return [
                "kind=\(kind.rawValue)",
                "sequence_index=\(sequenceIndex)",
                "tool=\(toolValue)",
                "invocation=\(invocationValue)",
                "summary_only=\(summaryOnlyValue)",
                "preserves_raw=\(preservesRawPayloadValue)",
                "retains_raw=\(retainsEphemeralRawPayload)",
                "raw_bytes=\(rawPayloadByteCount)",
                "persisted_bytes=\(persistedPayloadByteCountValue)"
            ].joined(separator: ",")
        }

        package init(
            kind: AgentChatItemKind,
            sequenceIndex: Int,
            toolName: String?,
            invocationID: UUID?,
            summaryOnly: Bool?,
            preservesRawPayload: Bool?,
            retainsEphemeralRawPayload: Bool,
            rawPayloadByteCount: Int,
            persistedPayloadByteCount: Int?
        ) {
            self.kind = kind
            self.sequenceIndex = sequenceIndex
            self.toolName = toolName
            self.invocationID = invocationID
            self.summaryOnly = summaryOnly
            self.preservesRawPayload = preservesRawPayload
            self.retainsEphemeralRawPayload = retainsEphemeralRawPayload
            self.rawPayloadByteCount = rawPayloadByteCount
            self.persistedPayloadByteCount = persistedPayloadByteCount
        }
    }

    package struct DuplicateDiagnostic: Equatable {
        package let duplicateID: UUID
        package let firstIndex: Int
        package let duplicateIndex: Int
        package let action: RepairAction
        package let firstSummary: ItemSummary
        package let duplicateSummary: ItemSummary
        package let retainedPayloadRelationship: RetainedPayloadRelationship

        package init(
            duplicateID: UUID,
            firstIndex: Int,
            duplicateIndex: Int,
            action: RepairAction,
            firstSummary: ItemSummary,
            duplicateSummary: ItemSummary,
            retainedPayloadRelationship: RetainedPayloadRelationship
        ) {
            self.duplicateID = duplicateID
            self.firstIndex = firstIndex
            self.duplicateIndex = duplicateIndex
            self.action = action
            self.firstSummary = firstSummary
            self.duplicateSummary = duplicateSummary
            self.retainedPayloadRelationship = retainedPayloadRelationship
        }
    }

    private static let logger = Logger(
        subsystem: "com.repoprompt.agents",
        category: "AgentModeSourceItemIntegrity"
    )

    package static func repairDuplicateIDs(
        in items: [AgentChatItem],
        context: AgentToolResultProcessingContext? = nil
    ) -> Result {
        guard !items.isEmpty else { return Result(items: items, diagnostics: []) }
        var acceptedItems: [AgentChatItem] = []
        acceptedItems.reserveCapacity(items.count)
        var firstItemByID: [UUID: (index: Int, item: AgentChatItem)] = [:]
        let originalIDs = Set(items.map(\.id))
        var reservedIDs = originalIDs
        var diagnostics: [DuplicateDiagnostic] = []

        for (index, item) in items.enumerated() {
            guard let first = firstItemByID[item.id] else {
                firstItemByID[item.id] = (index, item)
                acceptedItems.append(item)
                continue
            }

            if item == first.item {
                diagnostics.append(makeDiagnostic(
                    duplicateID: item.id,
                    firstIndex: first.index,
                    duplicateIndex: index,
                    action: .droppedExactDuplicate,
                    firstItem: first.item,
                    duplicateItem: item,
                    context: context
                ))
                continue
            }

            let newID = uniqueReplacementID(reservedIDs: &reservedIDs)
            let repairedItem = item.replacingID(newID)
            firstItemByID[newID] = (index, repairedItem)
            acceptedItems.append(repairedItem)
            diagnostics.append(makeDiagnostic(
                duplicateID: item.id,
                firstIndex: first.index,
                duplicateIndex: index,
                action: .rekeyedNonIdenticalDuplicate(newID: newID),
                firstItem: first.item,
                duplicateItem: item,
                context: context
            ))
        }

        return Result(items: acceptedItems, diagnostics: diagnostics)
    }

    package static func logDiagnostics(_ diagnostics: [DuplicateDiagnostic], context: String?) {
        let contextValue = context ?? "unknown"
        for diagnostic in diagnostics {
            let newIDValue = diagnostic.action.newID?.uuidString ?? "nil"
            logger.error(
                "Agent source item duplicate ID repaired context=\(contextValue, privacy: .public) duplicate_id=\(diagnostic.duplicateID.uuidString, privacy: .public) first_index=\(diagnostic.firstIndex, privacy: .public) duplicate_index=\(diagnostic.duplicateIndex, privacy: .public) action=\(diagnostic.action.logValue, privacy: .public) new_id=\(newIDValue, privacy: .public) retained_payload=\(diagnostic.retainedPayloadRelationship.rawValue, privacy: .public) first=\(diagnostic.firstSummary.logValue, privacy: .public) duplicate=\(diagnostic.duplicateSummary.logValue, privacy: .public)"
            )
        }
    }

    package static func logDuplicateRetainedToolResultPayload(
        duplicateID: UUID,
        firstIndex: Int,
        duplicateIndex: Int,
        firstItem: AgentChatItem,
        duplicateItem: AgentChatItem,
        firstPayload: String,
        duplicatePayload: String,
        context: String?,
        toolResultContext: AgentToolResultProcessingContext? = nil
    ) {
        let contextValue = context ?? "unknown"
        let firstSummary = itemSummary(for: firstItem, context: toolResultContext)
        let duplicateSummary = itemSummary(for: duplicateItem, context: toolResultContext)
        logger.error(
            "Duplicate retained tool-result payload item ID ignored context=\(contextValue, privacy: .public) duplicate_id=\(duplicateID.uuidString, privacy: .public) first_index=\(firstIndex, privacy: .public) duplicate_index=\(duplicateIndex, privacy: .public) payload_equal=\(firstPayload == duplicatePayload, privacy: .public) first_payload_bytes=\(firstPayload.utf8.count, privacy: .public) duplicate_payload_bytes=\(duplicatePayload.utf8.count, privacy: .public) first=\(firstSummary.logValue, privacy: .public) duplicate=\(duplicateSummary.logValue, privacy: .public)"
        )
    }

    private static func makeDiagnostic(
        duplicateID: UUID,
        firstIndex: Int,
        duplicateIndex: Int,
        action: RepairAction,
        firstItem: AgentChatItem,
        duplicateItem: AgentChatItem,
        context: AgentToolResultProcessingContext?
    ) -> DuplicateDiagnostic {
        DuplicateDiagnostic(
            duplicateID: duplicateID,
            firstIndex: firstIndex,
            duplicateIndex: duplicateIndex,
            action: action,
            firstSummary: itemSummary(for: firstItem, context: context),
            duplicateSummary: itemSummary(for: duplicateItem, context: context),
            retainedPayloadRelationship: retainedPayloadRelationship(firstItem: firstItem, duplicateItem: duplicateItem, context: context)
        )
    }

    private static func itemSummary(
        for item: AgentChatItem,
        context: AgentToolResultProcessingContext?
    ) -> ItemSummary {
        let inspection = AgentToolResultPersistencePolicy.inspectRetention(for: item, context: context)
        return ItemSummary(
            kind: item.kind,
            sequenceIndex: item.sequenceIndex,
            toolName: item.toolName,
            invocationID: item.toolInvocationID,
            summaryOnly: inspection.summaryOnly,
            preservesRawPayload: inspection.preservesRawPayload,
            retainsEphemeralRawPayload: inspection.retainsEphemeralRawPayload,
            rawPayloadByteCount: inspection.rawPayloadByteCount,
            persistedPayloadByteCount: inspection.persistedPayloadByteCount
        )
    }

    private static func retainedPayloadRelationship(
        firstItem: AgentChatItem,
        duplicateItem: AgentChatItem,
        context: AgentToolResultProcessingContext?
    ) -> RetainedPayloadRelationship {
        let firstPayload = AgentToolResultPersistencePolicy.inspectRetention(for: firstItem, context: context).retainedPayload
        let duplicatePayload = AgentToolResultPersistencePolicy.inspectRetention(for: duplicateItem, context: context).retainedPayload
        switch (firstPayload, duplicatePayload) {
        case (nil, nil):
            return .neitherRetained
        case (.some, nil):
            return .firstOnly
        case (nil, .some):
            return .duplicateOnly
        case let (.some(firstPayload), .some(duplicatePayload)):
            return firstPayload == duplicatePayload ? .equal : .different
        }
    }

    private static func uniqueReplacementID(reservedIDs: inout Set<UUID>) -> UUID {
        var candidate = UUID()
        while reservedIDs.contains(candidate) {
            candidate = UUID()
        }
        reservedIDs.insert(candidate)
        return candidate
    }
}

package enum AgentTranscriptIO {
    private static let hiddenTranscriptToolNames: Set<String> = [
        "wait_for_next_user_instruction",
        "share_thoughts",
        "set_status"
    ]

    private static func logHandoffDebug(_ message: @autoclosure () -> String) {
        #if DEBUG
            print("[HandoffExport] \(message())")
        #endif
    }

    package static func shouldHideToolFromTranscript(_ name: String?) -> Bool {
        guard let name else { return false }
        return hiddenTranscriptToolNames.contains(AgentTranscriptToolNormalizer.normalizedToolName(name) ?? "")
    }

    private static func repairedSourceItems(
        _ items: [AgentChatItem],
        diagnosticContext: String
    ) -> [AgentChatItem] {
        let repair = AgentSourceItemIDRepair.repairDuplicateIDs(in: items)
        if repair.didRepair {
            AgentSourceItemIDRepair.logDiagnostics(repair.diagnostics, context: diagnosticContext)
        }
        return repair.items
    }

    package static func shouldIncludeLegacyItem(
        _ item: AgentChatItem,
        policy: AgentTranscriptImportPolicy = .canonical
    ) -> Bool {
        if policy.hideAlwaysHiddenTools,
           item.kind == .toolCall || item.kind == .toolResult,
           shouldHideToolFromTranscript(item.toolName)
        {
            return false
        }
        if policy.hidePendingQuestionToolCall,
           item.kind == .toolCall,
           RepoPromptToolNameResolver.isRepoPromptAskUserToolName(item.toolName)
        {
            return false
        }
        return true
    }

    package static func filteredLegacyItems(
        _ items: [AgentChatItem],
        policy: AgentTranscriptImportPolicy = .canonical
    ) -> [AgentChatItem] {
        items.filter { shouldIncludeLegacyItem($0, policy: policy) }
    }

    package static func containsExcludedLegacyItems(
        _ items: [AgentChatItem],
        policy: AgentTranscriptImportPolicy = .canonical
    ) -> Bool {
        items.contains { !shouldIncludeLegacyItem($0, policy: policy) }
    }

    package static func containsRowsExcludedByPolicy(
        in transcript: AgentTranscript,
        policy: AgentTranscriptImportPolicy = .canonical
    ) -> Bool {
        flattenFullTranscript(transcript).contains { !shouldIncludeLegacyItem($0, policy: policy) }
    }

    package static func buildTranscript(
        from items: [AgentChatItem],
        terminalState: AgentSessionRunState? = nil,
        nextSequenceIndex: Int? = nil,
        policy: AgentTranscriptImportPolicy = .canonical,
        compact: Bool = true,
        protection: AgentTranscriptProjectionProtection = .none,
        quietLocalBaselines: [UUID: AgentTranscriptQuietLocalTurn] = [:]
    ) -> AgentTranscript {
        let transcript = importLegacyItems(
            filteredLegacyItems(items, policy: policy),
            terminalState: terminalState,
            nextSequenceIndex: nextSequenceIndex,
            quietLocalBaselines: quietLocalBaselines
        )
        return compact ? AgentTranscriptCompactor.compact(transcript, protection: protection) : transcript
    }

    /// Stage only the current final source unit, before any grouping/counting/anchor work.
    /// The returned value is display input only; the caller retains the canonical transcript.
    package static func stagingQuietCandidate(
        _ candidate: AgentRunQuietDisplayCandidate?, in transcript: AgentTranscript
    ) -> AgentTranscript {
        guard let candidate, let index = transcript.turns.indices.last,
              transcript.turns[index].id == candidate.turnID,
              transcript.turns[index].retentionTier == .full else { return transcript }
        var local = transcript
        for spanIndex in local.turns[index].responseSpans.indices {
            local.turns[index].responseSpans[spanIndex].activities.removeAll {
                $0.sequenceIndex >= candidate.startKey && ($0.itemKind != .system || $0.id == candidate.wakeID)
            }
            local.turns[index].responseSpans[spanIndex].fullRenderGroupedHistoryCache = nil
        }
        local.turns[index].summary = candidate.local.summary
        local.turns[index].quietLocal = candidate.local
        local.turns[index].conclusionActivityID = candidate.local.conclusionActivityID
        local.turns[index].completedAt = candidate.local.completedAt
        local.turns[index].terminalState = .completed
        return local
    }

    /// A shallow view at the existing projection boundary. Activities stay canonical; the
    /// leaf/descriptor passes exclude certified members while doing their normal work.
    fileprivate static func quietLocalProjectionTurn(_ turn: AgentTranscriptTurn) -> AgentTranscriptTurn {
        guard let baseline = turn.quietLocal else { return turn }
        // Retention keeps the canonical conclusion. If it differs from the local anchor,
        // its own certificate must still be present; damaged metadata cannot hide that row.
        // Full source is handled in the existing leaf passes, without another history scan.
        var retainedConclusionIsCertified = turn.retentionTier == .full || turn.conclusionActivityID == nil
            || turn.conclusionActivityID == baseline.conclusionActivityID
        var localConclusionIsRenderable = turn.retentionTier == .full || baseline.conclusionActivityID == nil
            || AgentDisplayableText.hasDisplayableBody(baseline.summary?.conclusionText ?? "")
            || AgentDisplayableText.hasDisplayableBody(baseline.summary?.compactConclusionText ?? "")
        // Use the same retained-activity inspection for both the canonical witness and
        // an ordinary conclusion whose text is still retained. Full turns do not scan.
        if !retainedConclusionIsCertified || !localConclusionIsRenderable {
            activityInspection: for span in turn.responseSpans {
                for activity in span.activities {
                    if activity.id == turn.conclusionActivityID, activity.quietCheckInWakeID != nil {
                        retainedConclusionIsCertified = true
                    }
                    if activity.id == baseline.conclusionActivityID, AgentDisplayableText.hasDisplayableBody(activity.text) {
                        localConclusionIsRenderable = true
                    }
                    if retainedConclusionIsCertified, localConclusionIsRenderable {
                        break activityInspection
                    }
                }
            }
        }
        let complete = retainedConclusionIsCertified && localConclusionIsRenderable && baseline.completedAt != nil && (
            turn.retentionTier == .full ||
                (baseline.summary != nil && (turn.retentionTier == .archived || turn.responseSpans.allSatisfy { $0.quietLocal != nil }))
        )
        guard complete else {
            var ordinary = turn
            ordinary.quietLocal = nil
            return ordinary
        }
        var local = turn
        // Saved certification excludes the canonical quiet conclusion even while a
        // successor is active or not yet qualified. Do not complete that active turn.
        local.conclusionActivityID = baseline.conclusionActivityID
        if turn.isCompleted {
            local.completedAt = baseline.completedAt
        }
        local.summary = baseline.summary
        return local
    }

    #if DEBUG
        /// Inject only the already-established ordinary baseline. No classification/lifecycle is faked.
        package static func test_installQuietLocalBaseline(
            _ ordinaryTurn: AgentTranscriptTurn, in transcript: inout AgentTranscript
        ) {
            guard let index = transcript.turns.firstIndex(where: { $0.id == ordinaryTurn.id }) else {
                preconditionFailure("The exact ordinary turn must still be retained")
            }
            transcript.turns[index].quietLocal = AgentTranscriptQuietLocalTurn(
                summary: nil,
                conclusionActivityID: ordinaryTurn.conclusionActivityID,
                completedAt: ordinaryTurn.completedAt
            )
        }
    #endif

    private static func quietLocalBaselines(in transcript: AgentTranscript) -> [UUID: AgentTranscriptQuietLocalTurn] {
        Dictionary(transcript.turns.compactMap { turn in
            guard turn.retentionTier == .full, let baseline = turn.quietLocal,
                  baseline.completedAt != nil else { return nil }
            return (turn.id, baseline)
        }, uniquingKeysWith: { _, _ in AgentTranscriptQuietLocalTurn(summary: nil, conclusionActivityID: nil, completedAt: nil) })
    }

    package static func runtimeNormalizedTranscript(
        _ transcript: AgentTranscript,
        protection: AgentTranscriptProjectionProtection = .none
    ) -> AgentTranscript {
        AgentTranscriptCompactor.compact(transcript, protection: protection)
    }

    package static func persistedTranscript(
        _ transcript: AgentTranscript,
        protection: AgentTranscriptProjectionProtection = .none
    ) -> AgentTranscript {
        AgentTranscriptPolicyPipeline.persistedTranscript(
            from: transcript,
            protection: protection
        ).transcript
    }

    package static func normalizedTranscript(_ transcript: AgentTranscript) -> AgentTranscript {
        AgentTranscriptDurableFrontierSupport.normalizedTranscript(transcript)
    }

    package static func workingSourceItems(from transcript: AgentTranscript) -> [AgentChatItem] {
        workingSourceItems(from: transcript, preservingLiveInputFrom: [])
    }

    package static func workingSourceItems(
        from transcript: AgentTranscript, preservingLiveInputFrom liveItems: [AgentChatItem]
    ) -> [AgentChatItem] {
        #if DEBUG
            let startedAt = Date.timeIntervalSinceReferenceDate
        #endif
        let rows = transcript.turns
            .filter { $0.retentionTier == .full }
            .flatMap(fullRows)
            .sorted { lhs, rhs in
                if lhs.sequenceIndex == rhs.sequenceIndex {
                    return lhs.timestamp < rhs.timestamp
                }
                return lhs.sequenceIndex < rhs.sequenceIndex
            }
        // A derived request anchor deliberately omits execution text. Rebuilding the live
        // suffix must preserve that text for the exact request (including ACP interrupt replay).
        // The value is never sourced from the archive or copied to a rekeyed or edited request.
        let liveRequests = Dictionary(
            liveItems.lazy.filter { $0.kind == .user && $0.dispatchedProviderText != nil }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var repairedRows = repairedSourceItems(rows, diagnosticContext: "working_source_items")
        if !liveRequests.isEmpty {
            for index in repairedRows.indices {
                let row = repairedRows[index]
                guard let live = liveRequests[row.id],
                      AgentTranscriptRequestAnchor(from: row) == AgentTranscriptRequestAnchor(from: live)
                else { continue }
                repairedRows[index].dispatchedProviderText = live.dispatchedProviderText
            }
        }
        #if DEBUG
            if AgentTranscriptDebugInstrumentation.isEnabled {
                AgentTranscriptDebugInstrumentation.emitWorkingSourceItems(.init(
                    transcriptTurnCount: transcript.turns.count,
                    fullTurnCount: transcript.turns.count(where: { $0.retentionTier == .full }),
                    itemCount: repairedRows.count,
                    durationMS: AgentTranscriptDebugInstrumentation.durationMS(since: startedAt)
                ))
            }
        #endif
        return repairedRows
    }

    #if DEBUG
        private static func workingSourceItemCountWithoutProjection(from transcript: AgentTranscript) -> Int {
            transcript.turns.reduce(into: 0) { partial, turn in
                guard turn.retentionTier == .full else { return }
                if turn.request != nil {
                    partial += 1
                }
                partial += turn.allActivities.count
            }
        }

        private static func retentionTierWorseningCounts(
            from oldTranscript: AgentTranscript,
            to newTranscript: AgentTranscript
        ) -> (all: Int, legacyNonFull: Int) {
            // Use uniquingKeysWith to tolerate duplicate turn IDs without crashing; keep first.
            let newTierByTurnID = Dictionary(newTranscript.turns.map { ($0.id, $0.retentionTier) }, uniquingKeysWith: { first, _ in first })
            var all = 0
            var legacyNonFull = 0
            for turn in oldTranscript.turns {
                guard let newTier = newTierByTurnID[turn.id],
                      retentionWorseningRank(newTier) > retentionWorseningRank(turn.retentionTier)
                else {
                    continue
                }
                all += 1
                if turn.retentionTier != .full {
                    legacyNonFull += 1
                }
            }
            return (all, legacyNonFull)
        }

        private static func retentionWorseningRank(_ tier: AgentTranscriptRetentionTier) -> Int {
            switch tier {
            case .full:
                0
            case .condensed:
                1
            case .summary:
                2
            case .archived:
                3
            }
        }
    #endif

    package static func fullDetailTurnEnvelopeChanged(
        from oldTranscript: AgentTranscript,
        to newTranscript: AgentTranscript
    ) -> Bool {
        let oldFullTurnIDs = oldTranscript.turns.lazy
            .filter { $0.retentionTier == .full }
            .map(\.id)
        let newFullTurnIDs = newTranscript.turns.lazy
            .filter { $0.retentionTier == .full }
            .map(\.id)
        return !oldFullTurnIDs.elementsEqual(newFullTurnIDs)
    }

    private static func compactedPrefixTurns(in transcript: AgentTranscript) -> [AgentTranscriptTurn] {
        Array(transcript.turns.prefix { $0.retentionTier != .full })
    }

    private static func workingDetailTranscript(from transcript: AgentTranscript) -> AgentTranscript {
        AgentTranscript(
            version: transcript.version,
            turns: transcript.turns.filter { $0.retentionTier == .full },
            nextSequenceIndex: transcript.nextSequenceIndex,
            compactionFrontier: nil
        )
    }

    private static func transcriptByReplacingWorkingTurns(
        in transcript: AgentTranscript,
        with workingTranscript: AgentTranscript,
        nextSequenceIndex: Int? = nil
    ) -> AgentTranscript {
        var remainingWorkingTurns = workingTranscript.turns
        var mergedTurns: [AgentTranscriptTurn] = []
        mergedTurns.reserveCapacity(max(transcript.turns.count, workingTranscript.turns.count))

        for turn in transcript.turns {
            guard turn.retentionTier == .full else {
                mergedTurns.append(turn)
                continue
            }
            if let matchedIndex = remainingWorkingTurns.firstIndex(where: { $0.id == turn.id }) {
                let replacement = remainingWorkingTurns.remove(at: matchedIndex)
                mergedTurns.append(replacement)
            } else if !remainingWorkingTurns.isEmpty {
                mergedTurns.append(remainingWorkingTurns.removeFirst())
            } else {
                mergedTurns.append(turn)
            }
        }
        mergedTurns.append(contentsOf: remainingWorkingTurns)
        return AgentTranscript(
            version: max(transcript.version, workingTranscript.version),
            turns: mergedTurns,
            nextSequenceIndex: nextSequenceIndex ?? workingTranscript.nextSequenceIndex,
            compactionFrontier: nil
        )
    }

    package static func rebuiltTranscriptPreservingCompactedPrefix(
        existingTranscript: AgentTranscript,
        workingItems: [AgentChatItem],
        earliestChangedIndex: Int? = nil,
        terminalState: AgentSessionRunState? = nil,
        nextSequenceIndex: Int? = nil,
        policy: AgentTranscriptImportPolicy = .canonical,
        protection: AgentTranscriptProjectionProtection = .none
    ) -> AgentTranscript {
        #if DEBUG
            let startedAt = Date.timeIntervalSinceReferenceDate
            let existingWorkingItemCount = workingSourceItemCountWithoutProjection(from: existingTranscript)
            var usedIncrementalFinalTurnUpdate = false
        #endif
        let existingWorkingTranscript = workingDetailTranscript(from: existingTranscript)
        let rebuiltWorkingTranscript: AgentTranscript
        if let earliestChangedIndex,
           !workingItems.isEmpty,
           let incrementallyUpdatedTranscript = incrementallyUpdatedTranscriptForFinalTurn(
               existingTranscript: existingWorkingTranscript,
               items: workingItems,
               earliestChangedIndex: earliestChangedIndex,
               terminalState: terminalState,
               nextSequenceIndex: nextSequenceIndex,
               policy: policy,
               protection: protection
           )
        {
            #if DEBUG
                usedIncrementalFinalTurnUpdate = true
            #endif
            rebuiltWorkingTranscript = incrementallyUpdatedTranscript
        } else {
            rebuiltWorkingTranscript = buildTranscript(
                from: workingItems,
                terminalState: terminalState,
                nextSequenceIndex: nextSequenceIndex,
                policy: policy,
                compact: false,
                protection: protection,
                quietLocalBaselines: quietLocalBaselines(in: existingWorkingTranscript)
            )
        }
        var mergedTranscript = transcriptByReplacingWorkingTurns(
            in: existingTranscript,
            with: rebuiltWorkingTranscript,
            nextSequenceIndex: nextSequenceIndex ?? rebuiltWorkingTranscript.nextSequenceIndex
        )
        let reusableFrozenPrefixTurnCount = AgentTranscriptDurableFrontierSupport.validatedFrozenPrefixTurnCountForIncrementalReuse(
            in: existingTranscript
        )
        if reusableFrozenPrefixTurnCount != nil {
            mergedTranscript.compactionFrontier = existingTranscript.compactionFrontier
        }
        let requestedCompactionMode: AgentTranscriptCompactionMode = reusableFrozenPrefixTurnCount != nil ? .preserveDurableFrontier : .recomputeAll
        let compacted = AgentTranscriptCompactor.compact(
            mergedTranscript,
            mode: requestedCompactionMode,
            protection: protection
        )
        #if DEBUG
            if AgentTranscriptDebugInstrumentation.isEnabled {
                let worsening = retentionTierWorseningCounts(from: existingTranscript, to: compacted)
                AgentTranscriptDebugInstrumentation.emitRebuild(.init(
                    existingTurnCount: existingTranscript.turns.count,
                    workingItemsCount: workingItems.count,
                    existingWorkingItemCount: existingWorkingItemCount,
                    appendedRowDelta: workingItems.count - existingWorkingItemCount,
                    usedIncrementalFinalTurnUpdate: usedIncrementalFinalTurnUpdate,
                    reusableFrozenPrefixTurnCount: reusableFrozenPrefixTurnCount,
                    requestedCompactionMode: requestedCompactionMode,
                    tierWorseningCount: worsening.all,
                    legacyNonFullTierWorseningCount: worsening.legacyNonFull,
                    rebuiltTurnCount: compacted.turns.count,
                    durationMS: AgentTranscriptDebugInstrumentation.durationMS(since: startedAt)
                ))
            }
        #endif
        return compacted
    }

    package static func validatedReusableFrozenPrefixTurnCount(in transcript: AgentTranscript) -> Int? {
        AgentTranscriptDurableFrontierSupport.validatedFrozenPrefixTurnCountForIncrementalReuse(in: transcript)
    }

    package static func incrementallyUpdatedTranscriptForFinalTurn(
        existingTranscript: AgentTranscript,
        items: [AgentChatItem],
        earliestChangedIndex: Int,
        terminalState: AgentSessionRunState? = nil,
        nextSequenceIndex: Int? = nil,
        policy: AgentTranscriptImportPolicy = .canonical,
        protection: AgentTranscriptProjectionProtection = .none
    ) -> AgentTranscript? {
        guard !items.isEmpty,
              !existingTranscript.turns.isEmpty,
              let frozenPrefixTurnCount = AgentTranscriptDurableFrontierSupport.validatedFrozenPrefixTurnCountForIncrementalReuse(
                  in: existingTranscript
              ),
              let finalTurnStartIndex = finalTurnStartIndex(in: items),
              earliestChangedIndex >= finalTurnStartIndex
        else {
            return nil
        }
        let suffixItems = Array(items[finalTurnStartIndex...])
        let rebuiltSuffixTranscript = buildTranscript(
            from: suffixItems,
            terminalState: terminalState,
            nextSequenceIndex: nextSequenceIndex,
            policy: policy,
            compact: false,
            protection: protection,
            quietLocalBaselines: existingTranscript.turns.last.map { quietLocalBaselines(in: .init(turns: [$0])) } ?? [:]
        )
        guard rebuiltSuffixTranscript.turns.count == 1,
              let rebuiltFinalTurn = rebuiltSuffixTranscript.turns.first,
              let existingFinalTurn = existingTranscript.turns.last,
              existingFinalTurn.request?.id == rebuiltFinalTurn.request?.id
        else {
            return nil
        }
        var updatedTranscript = existingTranscript
        updatedTranscript.turns[updatedTranscript.turns.count - 1] = rebuiltFinalTurn
        updatedTranscript.nextSequenceIndex = nextSequenceIndex ?? updatedTranscript.nextSequenceIndex
        return AgentTranscriptCompactor.compact(
            updatedTranscript,
            mode: frozenPrefixTurnCount > 0 ? .preserveDurableFrontier : .recomputeAll,
            protection: protection
        )
    }

    package static func lastUserInteractionDate(in items: [AgentChatItem]) -> Date? {
        let userInteraction = items.last(where: isUserInteractionItem(_:))
        return userInteraction?.timestamp
    }

    package static func lastUserInteractionDate(in transcript: AgentTranscript) -> Date? {
        for turn in transcript.turns.reversed() {
            if let interactionDate = lastUserInteractionDate(in: turn) {
                return interactionDate
            }
        }
        return nil
    }

    private static func isUserInteractionItem(_ item: AgentChatItem) -> Bool {
        if item.kind == .user {
            return true
        }
        guard item.kind == .toolResult,
              RepoPromptToolNameResolver.isRepoPromptAskUserToolName(item.toolName),
              let result = item.toolResultJSON,
              let data = result.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return false
        }
        return json["response"] != nil
            || json["skipped"] as? Bool == true
            || json["timed_out"] as? Bool == true
    }

    private static func lastUserInteractionDate(in turn: AgentTranscriptTurn) -> Date? {
        var latest = turn.summary?.lastUserInteractionAt
        if let requestTimestamp = turn.request?.timestamp {
            latest = max(latest ?? requestTimestamp, requestTimestamp)
        }
        for activity in turn.allActivities {
            guard isUserInteractionItem(activity.toItem()) else { continue }
            let timestamp = activity.timestamp
            latest = max(latest ?? timestamp, timestamp)
        }
        return latest
    }

    @discardableResult
    package static func finalizePendingToolCalls(
        in items: inout [AgentChatItem],
        terminalState: AgentSessionRunState,
        includeExplicitRepoPromptToolCalls: Bool,
        maxSequenceIndexExclusive: Int? = nil,
        nonToolBoundary: Int
    ) -> Int {
        guard !items.isEmpty else { return 0 }
        var finalizedCount = 0
        var consecutiveNonToolItems = 0
        for index in items.indices.reversed() {
            if let maxSequenceIndexExclusive,
               items[index].sequenceIndex >= maxSequenceIndexExclusive
            {
                continue
            }
            switch items[index].kind {
            case .toolCall, .toolResult:
                // Completed results are never force-finalized. Pending calls do not need this check.
                if items[index].kind == .toolResult,
                   runningToolResultStatusWord(from: items[index].toolResultJSON) == nil
                {
                    consecutiveNonToolItems = 0
                    continue
                }
                // Preserve the explicit RepoPrompt exclusion for both pending calls and results.
                if let toolName = items[index].toolName,
                   RepoPromptToolNameResolver.isRepoPromptToolNameAfterNormalization(toolName),
                   !includeExplicitRepoPromptToolCalls
                {
                    consecutiveNonToolItems = 0
                    continue
                }
                let fallback = terminalFallbackToolResult(for: terminalState, item: items[index])
                var updated = items[index]
                if updated.kind == .toolCall { updated.kind = .toolResult }
                updated.toolResultJSON = fallback.json
                updated.text = fallback.json
                updated.toolIsError = fallback.isError
                items[index] = updated
                finalizedCount += 1
                consecutiveNonToolItems = 0
            default:
                consecutiveNonToolItems += 1
                if consecutiveNonToolItems >= nonToolBoundary {
                    return finalizedCount
                }
            }
        }
        return finalizedCount
    }

    package static func isAgentControlToolName(_ raw: String?) -> Bool {
        let normalized = RepoPromptToolNameResolver.normalizedRepoPromptToolName(raw ?? "")
        return normalized == "agent_run" || normalized == "agent_explore"
    }

    package static func terminalFallbackToolResult(
        for terminalState: AgentSessionRunState,
        item: AgentChatItem
    ) -> (json: String, isError: Bool) {
        guard isAgentControlToolName(item.toolName) else {
            return (fallbackToolResultJSON(for: terminalState), true)
        }

        let op = agentControlOperation(from: item.toolArgsJSON)
        let status: String
        let reason: String
        let note: String
        let isError: Bool
        switch terminalState {
        case .completed:
            if op == "wait" {
                status = "cancelled"
                reason = "wait_interrupted"
                note = "The agent-run wait was interrupted before a tool result payload was received. If the child run is still active, call agent_run.wait again."
                isError = false
            } else {
                status = "completed"
                reason = "result_missing_after_turn_completed"
                note = "No tool result payload was received before the agent turn completed."
                isError = false
            }
        case .cancelled:
            status = "cancelled"
            reason = op == "wait" ? "wait_interrupted" : "run_cancelled"
            note = "The agent-run control call was interrupted before a tool result payload was received."
            isError = false
        case .failed:
            status = "failed"
            reason = "run_failed"
            note = "No tool result payload was received before the agent run failed."
            isError = true
        default:
            status = "cancelled"
            reason = "run_ended"
            note = "No tool result payload was received before the agent run ended."
            isError = false
        }
        var payload: [String: Any] = [
            "status": status,
            "reason": reason,
            "note": note
        ]
        if let op {
            payload["op"] = op
        }
        if let toolName = item.toolName?.trimmingCharacters(in: .whitespacesAndNewlines), !toolName.isEmpty {
            payload["tool"] = RepoPromptToolNameResolver.normalizedRepoPromptToolName(toolName)
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]),
           let json = String(data: data, encoding: .utf8)
        {
            return (json, isError)
        }
        return ("{\"status\":\"\(status)\",\"reason\":\"\(reason)\"}", isError)
    }

    private static func agentControlOperation(from argsJSON: String?) -> String? {
        guard let raw = argsJSON?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let op = object["op"] as? String
        else {
            return nil
        }
        let trimmed = op.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func runningToolResultStatusWord(from raw: String?) -> String? {
        guard let object = AgentToolResultProcessingContext.toolResultObject(from: raw),
              let rawStatus = toolResultString(object: object, key: "status")?
              .trimmingCharacters(in: .whitespacesAndNewlines)
              .lowercased()
        else {
            return nil
        }
        if AgentTranscriptToolStatusSemantics.isBackgroundOracleResult(object) {
            return nil
        }
        switch rawStatus {
        case "running", "in_progress", "pending":
            return rawStatus
        default:
            return nil
        }
    }

    private static func toolResultString(object: [String: Any], key: String) -> String? {
        if let string = object[key] as? String {
            return string
        }
        if let number = object[key] as? NSNumber {
            return number.stringValue
        }
        return nil
    }

    private static func fallbackToolResultJSON(for terminalState: AgentSessionRunState) -> String {
        let status: String
        let reason: String
        switch terminalState {
        case .cancelled:
            status = "failed"
            reason = "run_cancelled"
        case .failed:
            status = "failed"
            reason = "run_failed"
        case .completed:
            status = "failed"
            reason = "result_missing"
        default:
            status = "failed"
            reason = "run_ended"
        }
        let payload: [String: Any] = [
            "status": status,
            "reason": reason,
            "note": "No tool result payload was received before the run ended."
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]),
           let json = String(data: data, encoding: .utf8)
        {
            return json
        }
        return "{\"status\":\"\(status)\",\"reason\":\"\(reason)\"}"
    }

    private static func finalTurnStartIndex(in items: [AgentChatItem]) -> Int? {
        items.lastIndex(where: { $0.kind == .user })
    }

    package static func importLegacyItems(
        _ items: [AgentChatItem],
        terminalState: AgentSessionRunState? = nil,
        nextSequenceIndex: Int? = nil,
        quietLocalBaselines: [UUID: AgentTranscriptQuietLocalTurn] = [:]
    ) -> AgentTranscript {
        guard !items.isEmpty else {
            return AgentTranscript(version: 3, turns: [], nextSequenceIndex: nextSequenceIndex ?? 0)
        }
        let orderedItems = items.sorted { lhs, rhs in
            if lhs.sequenceIndex == rhs.sequenceIndex {
                return lhs.timestamp < rhs.timestamp
            }
            return lhs.sequenceIndex < rhs.sequenceIndex
        }
        var turns: [AgentTranscriptTurn] = []
        var currentTurn: AgentTranscriptTurn?
        var currentSpan: AgentTranscriptProviderResponseSpan?
        // The observed span array is not read until flush. Accumulate locally to avoid
        // copying its growing activity prefix on every observed-property append.
        var currentSpanActivities: [AgentTranscriptActivity] = []
        var pendingStableExecutionIDsByToolName: [String: [String]] = [:]
        let processingContext = AgentToolResultProcessingContext()

        func finalizeSpan(
            _ span: inout AgentTranscriptProviderResponseSpan,
            isCompleted: Bool
        ) {
            if isCompleted {
                span.lifecycle = .completed
                span.completedAt = span.completedAt ?? span.lastActivityAt ?? span.startedAt
            } else {
                span.lifecycle = .open
                span.completedAt = nil
            }
        }

        func flushCurrentTurn(isCompleted: Bool, terminalState: AgentSessionRunState?) {
            guard var turn = currentTurn else { return }
            if var span = currentSpan {
                if !currentSpanActivities.isEmpty {
                    span.activities = currentSpanActivities
                }
                currentSpanActivities = []
                finalizeSpan(&span, isCompleted: isCompleted)
                turn.responseSpans.append(span)
            }
            finalizeTurn(
                &turn,
                priorTurns: turns,
                terminalState: terminalState,
                isCompleted: isCompleted
            )
            if turn.request != nil || !turn.responseSpans.isEmpty {
                turns.append(turn)
            }
            currentTurn = nil
            currentSpan = nil
            pendingStableExecutionIDsByToolName.removeAll(keepingCapacity: false)
        }

        func ensureCurrentTurn(for item: AgentChatItem) {
            if currentTurn == nil {
                currentTurn = AgentTranscriptTurn(
                    id: item.id,
                    request: nil,
                    startedAt: item.timestamp,
                    lastActivityAt: item.timestamp,
                    completedAt: nil
                )
            }
            if let turnID = currentTurn?.id, currentTurn?.quietLocal == nil,
               let baseline = quietLocalBaselines[turnID], baseline.completedAt != nil
            {
                currentTurn?.quietLocal = baseline
            }
            if currentSpan == nil, let turnID = currentTurn?.id {
                currentSpan = AgentTranscriptProviderResponseSpan(
                    id: deterministicSpanID(turnID: turnID, ordinal: currentTurn?.responseSpans.count ?? 0),
                    startedAt: item.timestamp,
                    lastActivityAt: item.timestamp
                )
            }
        }

        for item in orderedItems {
            if item.kind == .user {
                flushCurrentTurn(isCompleted: true, terminalState: nil)
                currentTurn = AgentTranscriptTurn(
                    id: item.id,
                    request: AgentTranscriptRequestAnchor(from: item),
                    startedAt: item.timestamp,
                    lastActivityAt: nil,
                    completedAt: nil
                )
                currentSpan = AgentTranscriptProviderResponseSpan(
                    id: deterministicSpanID(turnID: item.id, ordinal: 0),
                    startedAt: item.timestamp
                )
                if let baseline = quietLocalBaselines[item.id], baseline.completedAt != nil {
                    currentTurn?.quietLocal = baseline
                }
                continue
            }
            ensureCurrentTurn(for: item)
            guard currentSpan != nil else { continue }
            var toolExecution = AgentTranscriptToolNormalizer.toolExecution(for: item, context: processingContext)
            if var resolvedToolExecution = toolExecution {
                let normalizedToolName = AgentTranscriptToolNormalizer.normalizedToolName(item.toolName) ?? ""
                if item.toolInvocationID == nil, !normalizedToolName.isEmpty {
                    switch item.kind {
                    case .toolCall:
                        pendingStableExecutionIDsByToolName[normalizedToolName, default: []].append(resolvedToolExecution.stableExecutionID)
                    case .toolResult:
                        if var pendingIDs = pendingStableExecutionIDsByToolName[normalizedToolName], let matchedStableID = pendingIDs.popLast() {
                            resolvedToolExecution.stableExecutionID = matchedStableID
                            pendingStableExecutionIDsByToolName[normalizedToolName] = pendingIDs
                        }
                    default:
                        break
                    }
                }
                toolExecution = resolvedToolExecution
            }
            let activity = AgentTranscriptActivity(
                from: item,
                toolExecution: toolExecution,
                role: AgentTranscriptActivity.defaultRole(for: item),
                sealsAssistantBoundary: sealsAssistantBoundary(for: item, toolExecution: toolExecution)
            )
            currentSpanActivities.append(activity)
            currentSpan?.lastActivityAt = item.timestamp
            currentTurn?.lastActivityAt = item.timestamp
        }
        let shouldCloseTrailingTurn = !(terminalState?.isActive ?? false)
        flushCurrentTurn(
            isCompleted: shouldCloseTrailingTurn,
            terminalState: terminalState
        )

        let maxSequence = orderedItems.map(\.sequenceIndex).max() ?? -1
        return AgentTranscript(
            version: 3,
            turns: turns,
            nextSequenceIndex: nextSequenceIndex ?? (maxSequence + 1)
        )
    }

    private static func fullRows(for turn: AgentTranscriptTurn) -> [AgentChatItem] {
        var rows = turn.request.map { [$0.toItem()] } ?? []
        rows.append(contentsOf: turn.allActivities.map { $0.toItem() })
        return rows
    }

    package static func flattenFullTranscript(_ transcript: AgentTranscript) -> [AgentChatItem] {
        let rows = transcript.turns.flatMap(fullRows)
        return rows.sorted { lhs, rhs in
            if lhs.sequenceIndex == rhs.sequenceIndex {
                return lhs.timestamp < rhs.timestamp
            }
            return lhs.sequenceIndex < rhs.sequenceIndex
        }
    }

    package static func latestAssistantPreviewText(from transcript: AgentTranscript) -> String? {
        for turn in transcript.turns.reversed() {
            if let text = latestAssistantPreviewText(in: turn) {
                return text
            }
        }
        return nil
    }

    /// Extract assistant preview text from a single turn.
    package static func latestAssistantPreviewText(in turn: AgentTranscriptTurn) -> String? {
        if let activity = conclusionActivity(in: turn),
           AgentDisplayableText.hasDisplayableBody(activity.text)
        {
            return activity.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for activity in turn.allActivities.reversed() where (activity.itemKind == .assistant || activity.itemKind == .assistantInline) && AgentDisplayableText.hasDisplayableBody(activity.text) {
            return activity.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    /// Assemble the terminal MCP response from the contiguous trailing assistant run.
    ///
    /// This intentionally leaves historical activities and conclusion selection unchanged.
    package static func terminalAssistantResponseText(in turn: AgentTranscriptTurn) -> String? {
        contiguousTrailingAssistantText(
            turn.allActivities.map { (kind: $0.itemKind, text: $0.text) }
        )
    }

    /// Source-item fallback for terminal MCP snapshots whose derived transcript is missing or stale.
    package static func terminalAssistantResponseText(from items: [AgentChatItem]) -> String? {
        let orderedItems = items.sorted { lhs, rhs in
            if lhs.sequenceIndex == rhs.sequenceIndex {
                return lhs.timestamp < rhs.timestamp
            }
            return lhs.sequenceIndex < rhs.sequenceIndex
        }
        return contiguousTrailingAssistantText(
            orderedItems.map { (kind: $0.kind, text: $0.text) }
        )
    }

    private static func contiguousTrailingAssistantText(
        _ fragments: [(kind: AgentChatItemKind, text: String)]
    ) -> String? {
        var trailingFragments: [String] = []
        for fragment in fragments.reversed() {
            guard fragment.kind == .assistant || fragment.kind == .assistantInline else {
                break
            }
            trailingFragments.append(fragment.text)
        }
        guard !trailingFragments.isEmpty else { return nil }
        let text = trailingFragments.reversed().joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return AgentDisplayableText.hasDisplayableBody(text) ? text : nil
    }

    /// Extract the latest error text from the transcript.
    package static func latestErrorText(from transcript: AgentTranscript, latestTurnOnly: Bool) -> String? {
        let turns = latestTurnOnly ? transcript.turns.suffix(1) : transcript.turns[...]
        for turn in turns.reversed() {
            let liveErrors = turn.allActivities.reversed().filter { $0.itemKind == .error }
                .map { ($0.sequenceIndex, $0.text) }
            let retainedErrors = (turn.summary?.normalizedRecoveryDiagnostics ?? [])
                .filter { $0.itemKind == .error }.map { ($0.sequenceIndex, $0.text) }
            for (_, text) in (liveErrors + retainedErrors).sorted(by: { $0.0 > $1.0 }) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }

    private struct ConversationReplayWriter {
        private(set) var text = ""
        private(set) var utf8ByteCount = 0
        private var hasLine = false

        mutating func appendLine(_ line: String) {
            if hasLine {
                text.append("\n")
                utf8ByteCount += 1
            }
            text.append(line)
            utf8ByteCount += line.utf8.count
            hasLine = true
        }
    }

    private enum BoundedReplayOmissionPriority: Int {
        case conclusionAssistant = 1
        case context = 2
        case intermediateAssistant = 3
        case toolCall = 4
        case toolResult = 5
    }

    private struct BoundedReplayItem {
        let category: AgentConversationReplayCategory
        let line: String
        let unboundedLineUTF8Bytes: Int
        let omissionPriority: BoundedReplayOmissionPriority?
        let emittedToolArgumentCharacters: Int
        let toolArgumentsWereTruncated: Bool
    }

    package static func buildConversationHistory(
        from transcript: AgentTranscript,
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder(),
        renderUserMessage: ((AgentTranscriptRequestAnchor) -> String)? = nil
    ) -> String {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let serialization = serializeConversationHistory(
            from: transcript,
            renderUserMessage: renderUserMessage,
            policy: .equivalent
        )
        #if DEBUG
            if perfRecorder.isEnabled {
                let metrics = serialization.metrics
                var fields: [String: String] = [
                    "mode": metrics.mode.rawValue,
                    "turnCount": String(metrics.turnCount),
                    "examinedRowCount": String(metrics.examinedRowCount),
                    "unboundedOutputUTF8Bytes": String(metrics.unboundedOutputUTF8Bytes),
                    "outputUTF8Bytes": String(metrics.outputUTF8Bytes),
                    "userAuthoredUTF8Bytes": String(metrics.userAuthoredUTF8Bytes),
                    "originalToolArgumentCharacters": String(metrics.originalToolArgumentCharacters),
                    "emittedToolArgumentCharacters": String(metrics.emittedToolArgumentCharacters),
                    "truncatedToolCallCount": String(metrics.truncatedToolCallCount),
                    "omittedRowCount": String(metrics.omittedRowCount),
                    "essentialOverflowUTF8Bytes": String(metrics.essentialOverflowUTF8Bytes),
                    "finalOverBudgetUTF8Bytes": String(metrics.finalOverBudgetUTF8Bytes)
                ]
                for category in AgentConversationReplayCategory.allCases {
                    let categoryMetrics = metrics.categories[category] ?? .init()
                    fields["\(category.rawValue).examined"] = String(categoryMetrics.examinedCount)
                    fields["\(category.rawValue).emitted"] = String(categoryMetrics.emittedCount)
                    fields["\(category.rawValue).omitted"] = String(categoryMetrics.omittedCount)
                    fields["\(category.rawValue).unboundedUTF8Bytes"] = String(categoryMetrics.unboundedUTF8Bytes)
                    fields["\(category.rawValue).emittedUTF8Bytes"] = String(categoryMetrics.emittedUTF8Bytes)
                }
                perfRecorder.recordConversationReplay(.init(
                    mode: metrics.mode.rawValue,
                    fields: fields,
                    truncatedToolCallCount: metrics.truncatedToolCallCount,
                    omittedRowCount: metrics.omittedRowCount,
                    essentialOverflowUTF8Bytes: metrics.essentialOverflowUTF8Bytes
                ), startMS: startMS)
            }
        #endif
        return serialization.text
    }

    package static func serializeConversationHistory(
        from transcript: AgentTranscript,
        renderUserMessage: ((AgentTranscriptRequestAnchor) -> String)? = nil,
        policy: AgentConversationReplayPolicy = .equivalent
    ) -> AgentConversationReplaySerialization {
        switch policy {
        case .equivalent:
            serializeEquivalentConversationHistory(
                from: transcript,
                renderUserMessage: renderUserMessage
            )
        case let .bounded(budget):
            serializeBoundedConversationHistory(
                from: transcript,
                renderUserMessage: renderUserMessage,
                budget: budget
            )
        }
    }

    private static func serializeEquivalentConversationHistory(
        from transcript: AgentTranscript,
        renderUserMessage: ((AgentTranscriptRequestAnchor) -> String)?
    ) -> AgentConversationReplaySerialization {
        var writer = ConversationReplayWriter()
        var categories = emptyConversationReplayCategoryMetrics()
        var examinedRowCount = 0
        var userAuthoredUTF8Bytes = 0
        var toolArgumentCharacters = 0

        func recordLine(
            _ line: String,
            category: AgentConversationReplayCategory,
            writer: inout ConversationReplayWriter,
            categories: inout [AgentConversationReplayCategory: AgentConversationReplayCategoryMetrics]
        ) {
            writer.appendLine(line)
            var metrics = categories[category] ?? .init()
            metrics.emittedCount += 1
            metrics.unboundedUTF8Bytes += line.utf8.count
            metrics.emittedUTF8Bytes += line.utf8.count
            categories[category] = metrics
        }

        for turn in transcript.turns {
            if let request = turn.request {
                let line = replayUserLine(
                    request,
                    renderUserMessage: renderUserMessage,
                    examinedRowCount: &examinedRowCount,
                    userAuthoredUTF8Bytes: &userAuthoredUTF8Bytes,
                    categories: &categories
                )
                recordLine(
                    line,
                    category: .user,
                    writer: &writer,
                    categories: &categories
                )
            }
            for activity in renderableRows(for: turn, includeArchivedPresentation: true) {
                guard admitReplayActivity(activity, examinedRowCount: &examinedRowCount, categories: &categories) else { continue }
                switch activity.kind {
                case .assistant, .assistantInline:
                    if AgentDisplayableText.hasDisplayableBody(activity.text) {
                        let trimmed = activity.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        recordLine(
                            "<assistant>\(trimmed)</assistant>",
                            category: .assistant,
                            writer: &writer,
                            categories: &categories
                        )
                    }
                case .toolCall:
                    if let toolName = AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(activity.toolName) {
                        let args = activity.toolArgsJSON ?? ""
                        toolArgumentCharacters += args.count
                        let line = args.isEmpty
                            ? "<tool_call name=\"\(toolName)\"/>"
                            : "<tool_call name=\"\(toolName)\">\(args)</tool_call>"
                        recordLine(
                            line,
                            category: .toolCall,
                            writer: &writer,
                            categories: &categories
                        )
                    }
                case .toolResult:
                    if let toolName = AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(activity.toolName) {
                        recordLine(
                            "<tool_result name=\"\(toolName)\"/>",
                            category: .toolResult,
                            writer: &writer,
                            categories: &categories
                        )
                    }
                case .system:
                    recordLine(
                        "<system>\(activity.text)</system>",
                        category: .system,
                        writer: &writer,
                        categories: &categories
                    )
                case .error:
                    recordLine(
                        "<error>\(activity.text)</error>",
                        category: .error,
                        writer: &writer,
                        categories: &categories
                    )
                case .user, .thinking:
                    break
                }
            }
        }

        return AgentConversationReplaySerialization(
            text: writer.text,
            metrics: AgentConversationReplayMetrics(
                mode: .equivalent,
                turnCount: transcript.turns.count,
                examinedRowCount: examinedRowCount,
                unboundedOutputUTF8Bytes: writer.utf8ByteCount,
                outputUTF8Bytes: writer.utf8ByteCount,
                userAuthoredUTF8Bytes: userAuthoredUTF8Bytes,
                originalToolArgumentCharacters: toolArgumentCharacters,
                emittedToolArgumentCharacters: toolArgumentCharacters,
                truncatedToolCallCount: 0,
                omittedRowCount: 0,
                essentialOverflowUTF8Bytes: 0,
                finalOverBudgetUTF8Bytes: 0,
                categories: categories
            )
        )
    }

    private static func serializeBoundedConversationHistory(
        from transcript: AgentTranscript,
        renderUserMessage: ((AgentTranscriptRequestAnchor) -> String)?,
        budget: AgentConversationReplayBudget
    ) -> AgentConversationReplaySerialization {
        var items: [BoundedReplayItem] = []
        var categories = emptyConversationReplayCategoryMetrics()
        var examinedRowCount = 0
        var userAuthoredUTF8Bytes = 0
        var originalToolArgumentCharacters = 0
        var truncatedToolCallCount = 0

        func appendItem(_ item: BoundedReplayItem) {
            items.append(item)
            var metrics = categories[item.category] ?? .init()
            metrics.emittedCount += 1
            metrics.unboundedUTF8Bytes += item.unboundedLineUTF8Bytes
            categories[item.category] = metrics
        }

        for turn in transcript.turns {
            if let request = turn.request {
                let line = replayUserLine(
                    request,
                    renderUserMessage: renderUserMessage,
                    examinedRowCount: &examinedRowCount,
                    userAuthoredUTF8Bytes: &userAuthoredUTF8Bytes,
                    categories: &categories
                )
                appendItem(BoundedReplayItem(
                    category: .user,
                    line: line,
                    unboundedLineUTF8Bytes: line.utf8.count,
                    omissionPriority: nil,
                    emittedToolArgumentCharacters: 0,
                    toolArgumentsWereTruncated: false
                ))
            }

            let rows = renderableRows(for: turn, includeArchivedPresentation: true)
            let conclusionAssistantID = rows.last(where: { activity in
                !AgentTranscriptToolVisibilityPolicy.shouldSuppressRow(activity) &&
                    (activity.kind == .assistant || activity.kind == .assistantInline) &&
                    AgentDisplayableText.hasDisplayableBody(activity.text)
            })?.id

            for activity in rows {
                guard admitReplayActivity(activity, examinedRowCount: &examinedRowCount, categories: &categories) else { continue }

                switch activity.kind {
                case .assistant, .assistantInline:
                    guard AgentDisplayableText.hasDisplayableBody(activity.text) else { continue }
                    let trimmed = activity.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let line = "<assistant>\(trimmed)</assistant>"
                    appendItem(BoundedReplayItem(
                        category: .assistant,
                        line: line,
                        unboundedLineUTF8Bytes: line.utf8.count,
                        omissionPriority: activity.id == conclusionAssistantID ? .conclusionAssistant : .intermediateAssistant,
                        emittedToolArgumentCharacters: 0,
                        toolArgumentsWereTruncated: false
                    ))
                case .toolCall:
                    guard let toolName = AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(activity.toolName) else { continue }
                    let args = activity.toolArgsJSON ?? ""
                    let originalCharacterCount = args.count
                    originalToolArgumentCharacters += originalCharacterCount
                    let emittedPrefix = String(args.prefix(budget.maxToolArgumentCharacters))
                    let omittedCharacterCount = max(0, originalCharacterCount - emittedPrefix.count)
                    let emittedArgs: String = if omittedCharacterCount > 0 {
                        emittedPrefix + conversationReplayToolArgumentTruncationMarker(
                            omittedCharacterCount: omittedCharacterCount
                        )
                    } else {
                        args
                    }
                    let line = emittedArgs.isEmpty
                        ? "<tool_call name=\"\(toolName)\"/>"
                        : "<tool_call name=\"\(toolName)\">\(emittedArgs)</tool_call>"
                    let unboundedLine = args.isEmpty
                        ? "<tool_call name=\"\(toolName)\"/>"
                        : "<tool_call name=\"\(toolName)\">\(args)</tool_call>"
                    appendItem(BoundedReplayItem(
                        category: .toolCall,
                        line: line,
                        unboundedLineUTF8Bytes: unboundedLine.utf8.count,
                        omissionPriority: .toolCall,
                        emittedToolArgumentCharacters: emittedPrefix.count,
                        toolArgumentsWereTruncated: omittedCharacterCount > 0
                    ))
                case .toolResult:
                    guard let toolName = AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(activity.toolName) else { continue }
                    let line = "<tool_result name=\"\(toolName)\"/>"
                    appendItem(BoundedReplayItem(
                        category: .toolResult,
                        line: line,
                        unboundedLineUTF8Bytes: line.utf8.count,
                        omissionPriority: .toolResult,
                        emittedToolArgumentCharacters: 0,
                        toolArgumentsWereTruncated: false
                    ))
                case .system:
                    let line = "<system>\(activity.text)</system>"
                    appendItem(BoundedReplayItem(
                        category: .system,
                        line: line,
                        unboundedLineUTF8Bytes: line.utf8.count,
                        omissionPriority: .context,
                        emittedToolArgumentCharacters: 0,
                        toolArgumentsWereTruncated: false
                    ))
                case .error:
                    let line = "<error>\(activity.text)</error>"
                    appendItem(BoundedReplayItem(
                        category: .error,
                        line: line,
                        unboundedLineUTF8Bytes: line.utf8.count,
                        omissionPriority: .context,
                        emittedToolArgumentCharacters: 0,
                        toolArgumentsWereTruncated: false
                    ))
                case .user, .thinking:
                    break
                }
            }
        }

        let unboundedOutputUTF8Bytes = conversationReplayOutputUTF8Bytes(
            lineUTF8Bytes: items.map(\.unboundedLineUTF8Bytes)
        )
        let userLineUTF8Bytes = items
            .filter { $0.category == .user }
            .map(\.line.utf8.count)
        let essentialUserOutputUTF8Bytes = conversationReplayOutputUTF8Bytes(
            lineUTF8Bytes: userLineUTF8Bytes
        )
        let essentialOverflowUTF8Bytes = max(
            0,
            essentialUserOutputUTF8Bytes - budget.maxOutputUTF8Bytes
        )

        let omissionCandidates = items.indices
            .filter { items[$0].omissionPriority != nil }
            .sorted { lhs, rhs in
                let lhsPriority = items[lhs].omissionPriority?.rawValue ?? 0
                let rhsPriority = items[rhs].omissionPriority?.rawValue ?? 0
                if lhsPriority == rhsPriority {
                    return lhs < rhs
                }
                return lhsPriority > rhsPriority
            }

        var droppedIndices = Set<Int>()
        var retainedLineUTF8Bytes = items.reduce(0) { $0 + $1.line.utf8.count }
        var retainedLineCount = items.count

        func projectedOutputUTF8Bytes() -> Int {
            let omissionMarkerBytes = droppedIndices.isEmpty
                ? nil
                : conversationReplayOmissionMarker(omittedRowCount: droppedIndices.count).utf8.count
            let essentialMarkerBytes = essentialOverflowUTF8Bytes > 0
                ? conversationReplayEssentialOverflowMarker.utf8.count
                : nil
            let markerBytes = [omissionMarkerBytes, essentialMarkerBytes].compactMap(\.self)
            return conversationReplayOutputUTF8Bytes(
                totalLineUTF8Bytes: retainedLineUTF8Bytes + markerBytes.reduce(0, +),
                lineCount: retainedLineCount + markerBytes.count
            )
        }

        for index in omissionCandidates where projectedOutputUTF8Bytes() > budget.maxOutputUTF8Bytes {
            droppedIndices.insert(index)
            retainedLineUTF8Bytes -= items[index].line.utf8.count
            retainedLineCount -= 1
        }

        var writer = ConversationReplayWriter()
        var emittedToolArgumentCharacters = 0
        for (index, item) in items.enumerated() {
            var metrics = categories[item.category] ?? .init()
            if droppedIndices.contains(index) {
                metrics.emittedCount -= 1
                metrics.omittedCount += 1
            } else {
                writer.appendLine(item.line)
                metrics.emittedUTF8Bytes += item.line.utf8.count
                emittedToolArgumentCharacters += item.emittedToolArgumentCharacters
                if item.toolArgumentsWereTruncated {
                    truncatedToolCallCount += 1
                }
            }
            categories[item.category] = metrics
        }
        if !droppedIndices.isEmpty {
            writer.appendLine(conversationReplayOmissionMarker(omittedRowCount: droppedIndices.count))
        }
        if essentialOverflowUTF8Bytes > 0 {
            writer.appendLine(conversationReplayEssentialOverflowMarker)
        }

        return AgentConversationReplaySerialization(
            text: writer.text,
            metrics: AgentConversationReplayMetrics(
                mode: .bounded,
                turnCount: transcript.turns.count,
                examinedRowCount: examinedRowCount,
                unboundedOutputUTF8Bytes: unboundedOutputUTF8Bytes,
                outputUTF8Bytes: writer.utf8ByteCount,
                userAuthoredUTF8Bytes: userAuthoredUTF8Bytes,
                originalToolArgumentCharacters: originalToolArgumentCharacters,
                emittedToolArgumentCharacters: emittedToolArgumentCharacters,
                truncatedToolCallCount: truncatedToolCallCount,
                omittedRowCount: droppedIndices.count,
                essentialOverflowUTF8Bytes: essentialOverflowUTF8Bytes,
                finalOverBudgetUTF8Bytes: max(0, writer.utf8ByteCount - budget.maxOutputUTF8Bytes),
                categories: categories
            )
        )
    }

    private static func replayUserLine(
        _ request: AgentTranscriptRequestAnchor,
        renderUserMessage: ((AgentTranscriptRequestAnchor) -> String)?,
        examinedRowCount: inout Int,
        userAuthoredUTF8Bytes: inout Int,
        categories: inout [AgentConversationReplayCategory: AgentConversationReplayCategoryMetrics]
    ) -> String {
        examinedRowCount += 1
        var metrics = categories[.user] ?? .init()
        metrics.examinedCount += 1
        categories[.user] = metrics
        let rendered = renderUserMessage?(request) ?? request.text
        userAuthoredUTF8Bytes += rendered.utf8.count
        return "<user>\(rendered)</user>"
    }

    private static func admitReplayActivity(
        _ activity: AgentChatItem,
        examinedRowCount: inout Int,
        categories: inout [AgentConversationReplayCategory: AgentConversationReplayCategoryMetrics]
    ) -> Bool {
        guard activity.kind != .user else { return false }
        examinedRowCount += 1
        guard let category = conversationReplayCategory(for: activity.kind) else { return false }
        var metrics = categories[category] ?? .init()
        metrics.examinedCount += 1
        categories[category] = metrics
        return !AgentTranscriptToolVisibilityPolicy.shouldSuppressRow(activity)
    }

    private static func emptyConversationReplayCategoryMetrics() -> [AgentConversationReplayCategory: AgentConversationReplayCategoryMetrics] {
        Dictionary(uniqueKeysWithValues: AgentConversationReplayCategory.allCases.map { ($0, .init()) })
    }

    private static func conversationReplayCategory(
        for kind: AgentChatItemKind
    ) -> AgentConversationReplayCategory? {
        switch kind {
        case .user: .user
        case .assistant, .assistantInline: .assistant
        case .toolCall: .toolCall
        case .toolResult: .toolResult
        case .system: .system
        case .error: .error
        case .thinking: nil
        }
    }

    private static func conversationReplayOutputUTF8Bytes(lineUTF8Bytes: [Int]) -> Int {
        conversationReplayOutputUTF8Bytes(
            totalLineUTF8Bytes: lineUTF8Bytes.reduce(0, +),
            lineCount: lineUTF8Bytes.count
        )
    }

    private static func conversationReplayOutputUTF8Bytes(
        totalLineUTF8Bytes: Int,
        lineCount: Int
    ) -> Int {
        totalLineUTF8Bytes + max(0, lineCount - 1)
    }

    private static func conversationReplayToolArgumentTruncationMarker(
        omittedCharacterCount: Int
    ) -> String {
        "[replay_tool_arguments_truncated omitted_characters=\(omittedCharacterCount)]"
    }

    private static func conversationReplayOmissionMarker(omittedRowCount: Int) -> String {
        "<system>[replay_rows_omitted count=\(omittedRowCount)]</system>"
    }

    private static let conversationReplayEssentialOverflowMarker =
        "<system>[replay_budget_exceeded_by_user_text user_text_preserved=true]</system>"

    // MARK: - Fork Transcript XML (priority-based budget)

    /// Drop-priority tiers for fork transcript items (higher number = dropped first).
    private enum ForkItemDropPriority: Int, Comparable {
        /// User messages, conclusion assistant messages (last assistant per turn), and
        /// recovery diagnostics.
        case essential = 0
        /// System summaries and error messages.
        case context = 1
        /// Non-conclusion assistant messages (intermediate narration that survived earlier filtering).
        case supplemental = 2
        /// Tool call previews — lowest priority, dropped first.
        case toolCall = 3

        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    private struct ForkItem {
        enum Payload {
            case tagged(tag: String, text: String)
            case rawXML(String)
        }

        let pos: Int
        let payload: Payload
        let dropPriority: ForkItemDropPriority
        let turnID: UUID?
    }

    package static func buildForkTranscriptXML(
        from transcript: AgentTranscript,
        upToRowID: UUID? = nil,
        maxTranscriptItems: Int = 200,
        maxToolArgsCharacters: Int = 2000,
        preserveIntermediateAssistantNarration: Bool = false
    ) -> String {
        let entries = handoffExportEntries(
            from: transcript,
            upToRowID: upToRowID,
            preserveIntermediateAssistantNarration: preserveIntermediateAssistantNarration
        )
        logHandoffDebug("buildForkTranscriptXML entries=\(entries.count) transcriptTurns=\(transcript.turns.count) upToRowID=\(upToRowID?.uuidString ?? "nil") preserveIntermediateAssistantNarration=\(preserveIntermediateAssistantNarration)")

        // --- Phase 1: Flatten entries into prioritized fork items ---

        // First pass: identify conclusion assistant entries (last assistant per turn).
        var lastAssistantIndexByTurn: [UUID: Int] = [:]
        var flatIndex = 0
        for entry in entries {
            for row in entry.xmlItems {
                if row.hasDisplayableAssistantBody,
                   let turnID = entry.turnID
                {
                    lastAssistantIndexByTurn[turnID] = flatIndex
                }
                flatIndex += 1
            }
        }
        let conclusionIndices = Set(lastAssistantIndexByTurn.values)

        // Second pass: build fork items with priorities.
        var forkItems: [ForkItem] = []
        flatIndex = 0
        var pos = 0
        for entry in entries {
            let tid = entry.turnID
            for row in entry.xmlItems {
                defer { flatIndex += 1 }
                switch row.kind {
                case .user:
                    forkItems.append(ForkItem(pos: pos, payload: .tagged(tag: "user", text: row.text), dropPriority: .essential, turnID: tid))
                    pos += 1
                case .assistant, .assistantInline:
                    guard row.hasDisplayableAssistantBody else { continue }
                    let trimmed = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let isConclusion = conclusionIndices.contains(flatIndex)
                    forkItems.append(ForkItem(pos: pos, payload: .tagged(tag: "assistant", text: trimmed), dropPriority: isConclusion ? .essential : .supplemental, turnID: tid))
                    pos += 1
                case .system:
                    let trimmed = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    // Recovery diagnostics are the last survivors of per-item budget
                    // trimming (dropped only with their whole turn in step 2): they are
                    // the only durable record of a provider-thread transition.
                    let dropPriority: ForkItemDropPriority = row.recoveryDiagnostic == nil ? .context : .essential
                    forkItems.append(ForkItem(pos: pos, payload: .tagged(tag: "system", text: trimmed), dropPriority: dropPriority, turnID: tid))
                    pos += 1
                case .error:
                    let trimmed = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    forkItems.append(ForkItem(pos: pos, payload: .tagged(tag: "error", text: trimmed), dropPriority: .context, turnID: tid))
                    pos += 1
                case .toolCall:
                    guard !AgentTranscriptToolVisibilityPolicy.shouldSuppressRow(row),
                          let toolName = AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(row.toolName) else { continue }
                    let args = truncateArgs(row.toolArgsJSON, max: maxToolArgsCharacters)
                    let name = escapeTranscriptXML(toolName, attribute: true)
                    let xml = args.isEmpty
                        ? "<tool_call name=\"\(name)\"/>"
                        : "<tool_call name=\"\(name)\">\(escapeTranscriptXML(args))</tool_call>"
                    forkItems.append(ForkItem(pos: pos, payload: .rawXML(xml), dropPriority: .toolCall, turnID: tid))
                    pos += 1
                case .toolResult, .thinking:
                    break
                }
            }
        }

        /// --- Phase 2: Fit within budget by dropping lowest-importance items first ---
        ///
        /// Non-essential tiers (toolCall, supplemental, context) are dropped individually,
        /// oldest first. Essential items are dropped in turn-groups so a user prompt is
        /// never orphaned from its conclusion assistant (or vice versa).
        func renderedOutputCount(excluding dropIndices: Set<Int>) -> Int {
            var count = 0
            var lastWasSystem = false
            for (index, item) in forkItems.enumerated() where !dropIndices.contains(index) {
                switch item.payload {
                case let .tagged(tag, _):
                    if tag == "system", lastWasSystem {
                        continue
                    }
                    count += 1
                    lastWasSystem = (tag == "system")
                case .rawXML:
                    count += 1
                    lastWasSystem = false
                }
            }
            return count
        }

        var surviving = forkItems
        var droppedCount = 0
        let initialRenderedCount = renderedOutputCount(excluding: [])
        var survivingRenderedCount = initialRenderedCount
        if initialRenderedCount > maxTranscriptItems {
            // Step 1: Drop non-essential items oldest-first by tier.
            let nonEssentialSorted = forkItems.indices
                .filter { forkItems[$0].dropPriority != .essential }
                .sorted { a, b in
                    if forkItems[a].dropPriority != forkItems[b].dropPriority {
                        return forkItems[a].dropPriority > forkItems[b].dropPriority
                    }
                    return a < b
                }
            var dropIndices = Set<Int>()
            var currentRendered = initialRenderedCount
            for idx in nonEssentialSorted {
                dropIndices.insert(idx)
                currentRendered = renderedOutputCount(excluding: dropIndices)
                if currentRendered <= maxTranscriptItems {
                    break
                }
            }

            // Step 2: If still over budget, drop essential items in whole-turn groups
            // (oldest turns first) so user+conclusion pairs stay together.
            if currentRendered > maxTranscriptItems {
                // Group essential indices by turnID, ordered by first appearance.
                var turnOrder: [UUID] = []
                var essentialByTurn: [UUID: [Int]] = [:]
                for idx in forkItems.indices where forkItems[idx].dropPriority == .essential {
                    guard let turnID = forkItems[idx].turnID else { continue }
                    if essentialByTurn[turnID] == nil {
                        turnOrder.append(turnID)
                    }
                    essentialByTurn[turnID, default: []].append(idx)
                }
                for turnID in turnOrder {
                    guard currentRendered > maxTranscriptItems else { break }
                    for idx in essentialByTurn[turnID, default: []] {
                        dropIndices.insert(idx)
                    }
                    currentRendered = renderedOutputCount(excluding: dropIndices)
                }
            }

            droppedCount = dropIndices.count
            survivingRenderedCount = currentRendered
            surviving = forkItems.enumerated().compactMap { i, item in
                dropIndices.contains(i) ? nil : item
            }
        }

        logHandoffDebug("buildForkTranscriptXML items=\(forkItems.count) rendered=\(initialRenderedCount) surviving=\(surviving.count) survivingRendered=\(survivingRenderedCount) dropped=\(droppedCount)")

        // --- Phase 3: Render survivors in chronological order ---
        enum ForkTranscriptOutput {
            case tagged(tag: String, text: String)
            case rawXML(String)
        }
        var outputs: [ForkTranscriptOutput] = []
        func appendOutput(_ output: ForkTranscriptOutput) {
            switch output {
            case let .tagged(tag, text):
                if tag == "system",
                   case let .tagged(lastTag, lastText)? = outputs.last,
                   lastTag == "system"
                {
                    outputs[outputs.count - 1] = .tagged(tag: "system", text: lastText + "\n" + text)
                } else {
                    outputs.append(.tagged(tag: tag, text: text))
                }
            case .rawXML:
                outputs.append(output)
            }
        }

        for item in surviving {
            switch item.payload {
            case let .tagged(tag, text):
                appendOutput(.tagged(tag: tag, text: text))
            case let .rawXML(xml):
                appendOutput(.rawXML(xml))
            }
        }

        var lines = ["<transcript>"]
        for output in outputs {
            switch output {
            case let .tagged(tag, text):
                lines.append("<\(tag)>\(escapeTranscriptXML(text))</\(tag)>")
            case let .rawXML(xml):
                lines.append(xml)
            }
        }
        if droppedCount > 0 {
            lines.append("<note>\(droppedCount) item\(droppedCount == 1 ? "" : "s") omitted to fit \(maxTranscriptItems) item budget.</note>")
        }
        lines.append("</transcript>")
        return lines.joined(separator: "\n")
    }

    /// Encode dynamic XML fields. XML 1.0 cannot represent disallowed scalars
    /// even as numeric references, so substitute a visible replacement in the export.
    private static func escapeTranscriptXML(_ text: String, attribute: Bool = false) -> String {
        var escaped = String()
        escaped.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x26: escaped += "&amp;"
            case 0x3C: escaped += "&lt;"
            case 0x3E: escaped += "&gt;"
            case 0x22 where attribute: escaped += "&quot;"
            case 0x9 where attribute: escaped += "&#9;"
            case 0xA where attribute: escaped += "&#10;"
            case 0xD: escaped += "&#13;"
            case 0x9, 0xA, 0x20 ... 0xD7FF, 0xE000 ... 0xFFFD, 0x10000 ... 0x10FFFF:
                escaped.unicodeScalars.append(scalar)
            default:
                escaped += "\u{FFFD}"
            }
        }
        return escaped
    }

    /// Builds a spartan XML transcript for MCP log monitoring.
    ///
    /// This reuses the handoff export/projection pipeline for consistency and bounded
    /// output, but preserves intermediate assistant narration so `get_log` remains a
    /// faithful chronological monitor unless entries are explicitly dropped by budget.
    package static func buildSpartanLogXML(
        from transcript: AgentTranscript,
        maxTranscriptItems: Int = 200,
        maxToolArgsCharacters: Int = 2000
    ) -> String {
        buildForkTranscriptXML(
            from: transcript,
            maxTranscriptItems: maxTranscriptItems,
            maxToolArgsCharacters: maxToolArgsCharacters,
            preserveIntermediateAssistantNarration: true
        )
    }

    package static func buildHandoffTranscriptItems(from transcript: AgentTranscript, upToRowID: UUID) -> [AgentChatItem] {
        handoffExportEntries(from: transcript, upToRowID: upToRowID).compactMap(\.migratedItem).enumerated().map { index, item in
            var copy = item
            copy.isStreaming = false
            copy.sequenceIndex = index
            return copy
        }
    }

    /// Returns true when `rowID` belongs to the same projected row universe accepted
    /// by handoff export cutoff handling. This intentionally checks the materialized
    /// handoff projection (including hidden grouped-history activity IDs), rather
    /// than the raw/full transcript rows.
    package static func isValidHandoffExportCutoffRowID(_ rowID: UUID, in transcript: AgentTranscript) -> Bool {
        handoffExportCutoffRowIDs(from: transcript).contains(rowID)
    }

    private static func handoffExportCutoffRowIDs(from transcript: AgentTranscript) -> Set<UUID> {
        let materialized = AgentTranscriptPolicyPipeline.handoffTranscript(
            from: transcript,
            upToRowID: nil
        )
        let projection = materialized.projection
        let blocks = projection.archivedBlocks + projection.workingBlocks
        var rowIDs = Set<UUID>()
        for block in blocks {
            if block.kind == .groupedHistory {
                rowIDs.formUnion(block.activityIDs)
            } else if block.kind == .standaloneTool {
                rowIDs.formUnion(block.rows.map(\.id))
            } else {
                rowIDs.formUnion(block.rows.lazy.filter { $0.kind != .thinking }.map(\.id))
            }
        }
        return rowIDs
    }

    private struct HandoffExportEntry {
        let migratedItem: AgentChatItem?
        let sourceRowID: UUID?
        let xmlItems: [AgentChatItem]
        let turnID: UUID?
        /// True when this entry represents tool activity (raw tool call or grouped history summary).
        /// Used by the intermediate-assistant filter to detect tool boundaries.
        let isToolBoundary: Bool
    }

    /// Returns the turns included in a handoff export, sliced at the turn containing `upToRowID`.
    /// If `upToRowID` is nil, all turns are included.
    package static func turnsForExport(
        from transcript: AgentTranscript,
        upToRowID: UUID?
    ) -> [AgentTranscriptTurn] {
        guard let upToRowID else { return transcript.turns }
        // Find the turn that contains the target row and include it and all prior turns.
        // Check activity IDs, request IDs, and compacted summary IDs so we don't miss
        // synthetic rows from already-compacted turns.
        for (index, turn) in transcript.turns.enumerated() {
            var rowIDs = turn.allActivities.map(\.id)
            if let requestID = turn.request?.id {
                rowIDs.append(requestID)
            }
            if let summaryItemID = turn.summary?.middleSummaryItemID {
                rowIDs.append(summaryItemID)
            }
            if let diagnostics = turn.summary?.normalizedRecoveryDiagnostics {
                rowIDs.append(contentsOf: diagnostics.map(\.id))
            }
            if turn.conclusionActivityID == nil, turn.summary != nil {
                rowIDs.append(deterministicConclusionItemID(for: turn.id))
            }
            if rowIDs.contains(upToRowID) {
                return Array(transcript.turns.prefix(through: index))
            }
        }
        // Row not found — fall back to full transcript.
        return transcript.turns
    }

    private static func handoffExportEntries(
        from transcript: AgentTranscript,
        upToRowID: UUID?,
        preserveIntermediateAssistantNarration: Bool = false
    ) -> [HandoffExportEntry] {
        let materialized = AgentTranscriptPolicyPipeline.handoffTranscript(
            from: transcript,
            upToRowID: upToRowID
        )
        let projection = materialized.projection
        let blocks = projection.archivedBlocks + projection.workingBlocks
        // Build turn lookup for rewriting baked summary text in handoff.
        // Use uniquingKeysWith to tolerate duplicate turn IDs without crashing;
        // keep the first occurrence when duplicates are present.
        let turnsByID = Dictionary(materialized.transcript.turns.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Collect collapsedSummary structs by turnID so we can reformat baked system rows
        var collapsedSummaryByTurnID: [UUID: AgentTranscriptGroupedHistorySummary] = [:]
        for turn in materialized.transcript.turns {
            for span in turn.responseSpans {
                if let cs = span.collapsedSummary {
                    collapsedSummaryByTurnID[turn.id] = cs
                    break
                }
            }
        }
        logHandoffDebug("handoffExportEntries blocks=\(blocks.count) archived=\(projection.archivedBlocks.count) working=\(projection.workingBlocks.count)")
        var entries: [HandoffExportEntry] = []
        for block in blocks {
            logHandoffDebug("block kind=\(block.kind) rows=\(block.rows.count) groupedSections=\(block.groupedHistory?.sections.count ?? 0) activityIDs=\(block.activityIDs.count)")
            if block.kind == .groupedHistory {
                if let summary = block.groupedHistory?.summary,
                   let summaryItem = groupedHistorySummaryItem(for: block, summary: summary)
                {
                    logHandoffDebug("groupedHistory summary hiddenTools=\(summary.hiddenToolCardCount) hiddenAssistant=\(summary.hiddenAssistantCount) hiddenProgress=\(summary.hiddenProgressCount) hiddenNotes=\(summary.hiddenNoteCount)")
                    entries.append(HandoffExportEntry(
                        migratedItem: summaryItem,
                        sourceRowID: nil,
                        xmlItems: [summaryItem],
                        turnID: block.turnID,
                        isToolBoundary: true
                    ))
                }

                if let upToRowID,
                   block.activityIDs.contains(upToRowID)
                {
                    logHandoffDebug("cutoff matched hidden groupedHistory activity currentEntries=\(entries.count)")
                    return filterHandoffEntries(
                        entries,
                        preserveIntermediateAssistantNarration: preserveIntermediateAssistantNarration
                    )
                }
            }
            // Standalone tool blocks only have .toolResult rows (no .toolCall rows).
            // For XML export, synthesize a <tool_call> preview from the result metadata.
            // For transcript migration, preserve the completion/result state, but use the
            // same sanitized tool-result shape we persist rather than the full live payload.
            if block.kind == .standaloneTool {
                let migratedToolRow = handoffMigratedStandaloneToolItem(for: block)
                let toolPreviewItem = groupedHistoryToolPreviewItem(for: block)
                if let toolPreviewItem {
                    logHandoffDebug("standaloneTool synthesized toolCall tool=\(toolPreviewItem.toolName ?? "nil")")
                }
                if migratedToolRow != nil || toolPreviewItem != nil {
                    entries.append(HandoffExportEntry(
                        migratedItem: migratedToolRow,
                        sourceRowID: migratedToolRow?.id ?? block.rows.first?.id,
                        xmlItems: toolPreviewItem.map { [$0] } ?? [],
                        turnID: block.turnID,
                        isToolBoundary: true
                    ))
                }
                if let upToRowID, block.rows.contains(where: { $0.id == upToRowID }) {
                    logHandoffDebug("cutoff matched standaloneTool block currentEntries=\(entries.count)")
                    return filterHandoffEntries(
                        entries,
                        preserveIntermediateAssistantNarration: preserveIntermediateAssistantNarration
                    )
                }
                continue
            }
            for row in block.rows.sorted(by: { exportRowOrder(lhs: $0, rhs: $1) }) {
                if AgentTranscriptToolVisibilityPolicy.shouldSuppressRow(row) {
                    continue
                }
                if row.kind == .thinking {
                    continue
                }
                // Rewrite baked system summary rows with handoff-friendly text. Only the
                // generated middle-summary row is rewritten — genuine `.system` rows
                // (e.g. recovery notices) keep their text.
                let emittedRow: AgentChatItem
                let isSummaryRow: Bool
                if row.kind == .system,
                   row.id == turnsByID[block.turnID]?.summary?.middleSummaryItemID
                {
                    let handoffText: String? = {
                        // Prefer collapsedSummary with toolSummary (has tool names, narration)
                        if let cs = collapsedSummaryByTurnID[block.turnID],
                           cs.toolSummary != nil
                        {
                            return AgentTranscriptSummaryTextFormatter.groupedHistoryHandoffText(summary: cs)
                        }
                        // Fall back to turn summary if it has tool data
                        if let turn = turnsByID[block.turnID],
                           let summary = turn.summary,
                           !summary.notableToolNames.isEmpty
                        {
                            return handoffMiddleSummaryText(from: summary)
                        }
                        // No quality data — keep original text as-is
                        return nil
                    }()
                    if let handoffText {
                        var rewritten = row
                        rewritten.text = handoffText
                        emittedRow = rewritten
                        isSummaryRow = true
                    } else {
                        emittedRow = row
                        isSummaryRow = false
                    }
                } else {
                    emittedRow = row
                    isSummaryRow = false
                }
                entries.append(HandoffExportEntry(
                    migratedItem: emittedRow,
                    sourceRowID: row.id,
                    xmlItems: [emittedRow],
                    turnID: block.turnID,
                    isToolBoundary: row.kind == .toolCall || isSummaryRow
                ))
                if let upToRowID, row.id == upToRowID {
                    logHandoffDebug("cutoff matched row kind=\(row.kind) seq=\(row.sequenceIndex) currentEntries=\(entries.count)")
                    return filterHandoffEntries(
                        entries,
                        preserveIntermediateAssistantNarration: preserveIntermediateAssistantNarration
                    )
                }
            }
        }
        return filterHandoffEntries(
            entries,
            preserveIntermediateAssistantNarration: preserveIntermediateAssistantNarration
        )
    }

    // MARK: - Handoff Entry Filtering

    /// Post-processes handoff entries to reduce noise in the exported transcript.
    /// 1. Drops summary-only tool results (no actionable content)
    /// 2. Drops internal diagnostic error items ([ede_diagnostic] prefix)
    /// 3. Filters intermediate assistant narration within each turn unless log export requests faithful narration
    private static func filterHandoffEntries(
        _ entries: [HandoffExportEntry],
        preserveIntermediateAssistantNarration: Bool = false
    ) -> [HandoffExportEntry] {
        // Pass 1: Drop summary-only tool results and diagnostic errors
        let itemFiltered = entries.filter { entry in
            guard let item = entry.xmlItems.first else { return true }
            // Drop [ede_diagnostic] error items
            if item.kind == .error,
               item.text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[ede_diagnostic]")
            {
                return false
            }
            // Drop summary-only tool results
            if item.kind == .toolResult, isSummaryOnlyToolResult(item) {
                return false
            }
            return true
        }
        // Pass 2: Filter intermediate assistant narration per turn for compact handoff.
        guard !preserveIntermediateAssistantNarration else { return itemFiltered }
        return filterIntermediateAssistantNarration(itemFiltered)
    }

    private static func isSummaryOnlyToolResult(_ item: AgentChatItem) -> Bool {
        guard item.kind == .toolResult else { return false }
        guard let json = item.toolResultJSON ?? (item.text.isEmpty ? nil : item.text) else { return false }
        return json.contains("\"summary_only\":true") || json.contains("\"summary_only\": true")
    }

    /// Filters intermediate assistant narration within each turn.
    ///
    /// Within a turn's sequence, assistant messages are classified by position relative
    /// to tool call boundaries:
    /// - First assistant (before any tools): kept (sets intent)
    /// - Intermediate (tools before, not the last assistant): dropped
    /// - Last intermediate: truncated (~1 line)
    /// - Last assistant in turn: kept in full (conclusion)
    private static func filterIntermediateAssistantNarration(_ entries: [HandoffExportEntry]) -> [HandoffExportEntry] {
        // Group entry indices by turnID
        var turnSegments: [[Int]] = []
        var currentTurnID: UUID?
        var currentSegment: [Int] = []
        for (index, entry) in entries.enumerated() {
            if entry.turnID != currentTurnID {
                if !currentSegment.isEmpty {
                    turnSegments.append(currentSegment)
                }
                currentTurnID = entry.turnID
                currentSegment = [index]
            } else {
                currentSegment.append(index)
            }
        }
        if !currentSegment.isEmpty {
            turnSegments.append(currentSegment)
        }

        var dropIndices = Set<Int>()
        var truncateIndices = Set<Int>()

        for segment in turnSegments {
            // Identify assistant and tool-call positions within this turn
            var assistantIndices: [Int] = []
            var toolBeforeSeen = false
            var hasToolBefore = Set<Int>()

            for i in segment {
                let entry = entries[i]
                if isDisplayableAssistantEntry(entry) {
                    assistantIndices.append(i)
                    if toolBeforeSeen {
                        hasToolBefore.insert(i)
                    }
                } else if entry.isToolBoundary {
                    toolBeforeSeen = true
                }
            }

            // Scan backwards to find which assistants have tools after them
            var toolAfterSeen = false
            var hasToolAfter = Set<Int>()
            for i in segment.reversed() {
                let entry = entries[i]
                if isDisplayableAssistantEntry(entry) {
                    if toolAfterSeen {
                        hasToolAfter.insert(i)
                    }
                } else if entry.isToolBoundary {
                    toolAfterSeen = true
                }
            }

            // Intermediate = has tool before AND is not the last assistant in the turn.
            // The last assistant is always the conclusion (kept in full).
            guard let lastAssistant = assistantIndices.last else { continue }
            let intermediates = assistantIndices.filter {
                hasToolBefore.contains($0) && $0 != lastAssistant
            }
            guard !intermediates.isEmpty else { continue }

            // Last intermediate gets truncated; all others are dropped
            for (offset, idx) in intermediates.enumerated() {
                if offset == intermediates.count - 1 {
                    truncateIndices.insert(idx)
                } else {
                    dropIndices.insert(idx)
                }
            }
        }

        guard !dropIndices.isEmpty || !truncateIndices.isEmpty else { return entries }

        logHandoffDebug("filterIntermediateAssistant dropped=\(dropIndices.count) truncated=\(truncateIndices.count)")
        return entries.enumerated().compactMap { index, entry in
            if dropIndices.contains(index) {
                return nil
            }
            if truncateIndices.contains(index) {
                return truncateAssistantEntry(entry)
            }
            return entry
        }
    }

    #if DEBUG
        package static func debugFilterIntermediateAssistantNarrationForTesting(_ rows: [AgentChatItem], turnID: UUID = UUID()) -> [AgentChatItem] {
            let entries = rows.map { row in
                HandoffExportEntry(
                    migratedItem: row,
                    sourceRowID: row.id,
                    xmlItems: [row],
                    turnID: turnID,
                    isToolBoundary: row.kind == .toolCall
                )
            }
            return filterIntermediateAssistantNarration(entries).flatMap(\.xmlItems)
        }
    #endif

    private static func isDisplayableAssistantEntry(_ entry: HandoffExportEntry) -> Bool {
        guard let item = entry.xmlItems.first else { return false }
        return item.hasDisplayableAssistantBody
    }

    private static func truncateAssistantEntry(_ entry: HandoffExportEntry) -> HandoffExportEntry {
        let truncatedItems = entry.xmlItems.map { item -> AgentChatItem in
            guard item.kind == .assistant || item.kind == .assistantInline else { return item }
            var copy = item
            copy.text = compactConclusionText(from: item.text) ?? ""
            return copy
        }
        var truncatedMigrated = entry.migratedItem
        if let mi = entry.migratedItem,
           mi.kind == .assistant || mi.kind == .assistantInline
        {
            truncatedMigrated = mi
            truncatedMigrated?.text = compactConclusionText(from: mi.text) ?? ""
        }
        return HandoffExportEntry(
            migratedItem: truncatedMigrated,
            sourceRowID: entry.sourceRowID,
            xmlItems: truncatedItems,
            turnID: entry.turnID,
            isToolBoundary: entry.isToolBoundary
        )
    }

    private static func groupedHistorySummaryItem(
        for block: AgentTranscriptRenderBlock,
        summary: AgentTranscriptGroupedHistorySummary
    ) -> AgentChatItem? {
        let text = AgentTranscriptSummaryTextFormatter.groupedHistoryHandoffText(summary: summary)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let childRows = block.groupedHistory?.sections
            .flatMap(\.childBlocks)
            .flatMap(\.rows) ?? []
        let timestamp = childRows.map(\.timestamp).min() ?? Date()
        let sequenceIndex = childRows.map(\.sequenceIndex).min() ?? Int.max
        return AgentChatItem(
            timestamp: timestamp,
            kind: .system,
            text: text,
            sequenceIndex: sequenceIndex,
            isStreaming: false
        )
    }

    /// Builds handoff-friendly text from a compacted turn summary (for middleSummary blocks).
    /// Mirrors the format of `groupedHistoryHandoffText`: title + narration + tool names.
    private static func handoffMiddleSummaryText(from summary: AgentTranscriptTurnSummary) -> String {
        var parts: [String] = []
        // Title from tool semantic classification
        let semantic = ClusterToolCategory.summaryTitleSemantic(
            toolNames: summary.notableToolNames,
            toolNameCounts: [:],
            containsRunningWork: false
        )
        switch semantic {
        case .computerUse: parts.append("Computer Use · \(summary.toolCount) actions")
        case .running: parts.append("Running")
        case .exploredAndEdited: parts.append("Explored & edited")
        case .madeChanges: parts.append("Made changes")
        case .ranCommands: parts.append("Ran commands")
        case .agentActivity: parts.append("Agent activity")
        case .exploredCodebase: parts.append("Explored codebase")
        case .toolActivity: parts.append("Tool activity")
        case .none: parts.append(summary.toolCount == 1 ? "Update" : "Updates")
        }
        // Narration from conclusion
        if let narration = summary.compactConclusionText ?? summary.conclusionText {
            let trimmed = narration.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                parts.append(AgentTranscriptSummaryTextFormatter.wordBoundaryTruncate(trimmed, maxLength: 150))
            }
        }
        // Tool names only (no counts, no paths)
        if !summary.notableToolNames.isEmpty {
            parts.append(summary.notableToolNames.prefix(4).joined(separator: ", "))
        }
        return parts.joined(separator: " • ")
    }

    private static func exportRowOrder(lhs: AgentChatItem, rhs: AgentChatItem) -> Bool {
        if lhs.sequenceIndex == rhs.sequenceIndex {
            return lhs.timestamp < rhs.timestamp
        }
        return lhs.sequenceIndex < rhs.sequenceIndex
    }

    private static func groupedHistoryLocalizedExportEntries(
        for block: AgentTranscriptRenderBlock
    ) -> [HandoffExportEntry] {
        let childBlocks = block.groupedHistory?.sections
            .flatMap(\.childBlocks) ?? []
        logHandoffDebug("groupedHistoryLocalizedExportEntries childBlocks=\(childBlocks.count) childKinds=\(childBlocks.map(\.kind.rawValue).joined(separator: ","))")
        var entries: [HandoffExportEntry] = []
        for childBlock in childBlocks {
            logHandoffDebug("localized child kind=\(childBlock.kind) rows=\(childBlock.rows.count) rowKinds=\(childBlock.rows.map(\.kind.rawValue).joined(separator: ","))")
            switch childBlock.kind {
            case .standaloneAssistant:
                for row in childBlock.rows where row.kind == .assistant || row.kind == .assistantInline {
                    entries.append(HandoffExportEntry(
                        migratedItem: nil,
                        sourceRowID: nil,
                        xmlItems: [row],
                        turnID: block.turnID,
                        isToolBoundary: false
                    ))
                }
            case .standaloneTool:
                guard !childBlock.rows.allSatisfy({ AgentTranscriptToolVisibilityPolicy.shouldSuppressRow($0) }) else { break }
                if let toolPreviewItem = groupedHistoryToolPreviewItem(for: childBlock) {
                    entries.append(HandoffExportEntry(
                        migratedItem: nil,
                        sourceRowID: nil,
                        xmlItems: [toolPreviewItem],
                        turnID: block.turnID,
                        isToolBoundary: true
                    ))
                }
            case .standaloneNote:
                for localizedNote in groupedHistoryLocalizedNoteItems(from: childBlock.rows) {
                    entries.append(HandoffExportEntry(
                        migratedItem: nil,
                        sourceRowID: nil,
                        xmlItems: [localizedNote],
                        turnID: block.turnID,
                        isToolBoundary: false
                    ))
                }
            case .request, .activityCluster, .groupedHistory, .collapsedHistoryRange, .middleSummary, .conclusion:
                break
            }
        }
        return entries
    }

    private static func handoffMigratedStandaloneToolItem(
        for block: AgentTranscriptRenderBlock
    ) -> AgentChatItem? {
        let visibleRows = block.rows.filter { !AgentTranscriptToolVisibilityPolicy.shouldSuppressRow($0) }
        if let toolResultRow = visibleRows.last(where: { $0.kind == .toolResult }) {
            return AgentToolResultPersistencePolicy.sanitizeItem(toolResultRow)
        }
        return visibleRows.first(where: { $0.kind == .toolCall })
    }

    private static func groupedHistoryToolPreviewItem(
        for childBlock: AgentTranscriptRenderBlock
    ) -> AgentChatItem? {
        let visibleRows = childBlock.rows.filter { !AgentTranscriptToolVisibilityPolicy.shouldSuppressRow($0) }
        let toolCallRow = visibleRows.first(where: { $0.kind == .toolCall })
        let toolResultRow = visibleRows.last(where: { $0.kind == .toolResult })
        guard let sourceRow = toolCallRow ?? toolResultRow,
              let toolName = AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(sourceRow.toolName)
        else {
            logHandoffDebug("tool preview skipped: no toolCall/toolResult row")
            return nil
        }
        let toolExecution = childBlock.rows
            .compactMap { AgentTranscriptToolNormalizer.toolExecution(for: $0) }
            .last
        if let toolExecution,
           toolExecution.status == .failed || toolExecution.status == .cancelled
        {
            logHandoffDebug("tool preview pruned tool=\(toolName) status=\(toolExecution.status.rawValue)")
            return nil
        }
        let argsJSON = localizedGroupedHistoryPreviewArgsJSON(
            from: sourceRow,
            execution: toolExecution
        )
        logHandoffDebug("tool preview emit tool=\(toolName) args=\(argsJSON ?? "nil")")
        return AgentChatItem(
            timestamp: sourceRow.timestamp,
            kind: .toolCall,
            text: "",
            toolName: toolName,
            toolArgsJSON: argsJSON,
            sequenceIndex: sourceRow.sequenceIndex,
            isStreaming: false
        )
    }

    private static func groupedHistoryLocalizedNoteItems(from rows: [AgentChatItem]) -> [AgentChatItem] {
        rows.compactMap { row in
            switch row.kind {
            case .system, .error:
                return row
            case .thinking:
                let trimmed = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return AgentChatItem(
                    timestamp: row.timestamp,
                    kind: .system,
                    text: "Progress • \(trimmed)",
                    sequenceIndex: row.sequenceIndex,
                    isStreaming: false
                )
            default:
                return nil
            }
        }
    }

    private static func localizedGroupedHistoryPreviewArgsJSON(
        from sourceRow: AgentChatItem,
        execution: AgentTranscriptToolExecution?
    ) -> String? {
        var object = AgentTranscriptToolNormalizer.jsonObject(from: sourceRow.toolArgsJSON)
            ?? AgentTranscriptToolNormalizer.jsonObject(from: sourceRow.toolResultJSON)
            ?? [:]
        if let execution {
            if !execution.keyPaths.isEmpty, object["key_paths"] == nil {
                object["key_paths"] = Array(execution.keyPaths.prefix(4))
            }
        }
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        else {
            return sourceRow.toolArgsJSON ?? sourceRow.toolResultJSON
        }
        return String(data: data, encoding: .utf8) ?? sourceRow.toolArgsJSON ?? sourceRow.toolResultJSON
    }

    private static func renderableRows(for turn: AgentTranscriptTurn, includeArchivedPresentation: Bool) -> [AgentChatItem] {
        switch turn.retentionTier {
        case .full:
            fullRows(for: turn)
        case .condensed, .summary, .archived:
            AgentTranscriptProjectionBuilder.rows(for: turn, archived: turn.retentionTier == .archived)
        }
    }

    private static func sealsAssistantBoundary(
        for item: AgentChatItem,
        toolExecution: AgentTranscriptToolExecution? = nil
    ) -> Bool {
        guard item.kind == .toolCall || item.kind == .toolResult else { return false }
        let normalizedToolName = AgentTranscriptToolNormalizer.normalizedToolName(item.toolName) ?? ""
        switch normalizedToolName {
        case "set_status", "share_thoughts", "ask_user", "request_user_input", "apply_edits", "apply_patch":
            return true
        case "bash":
            let status = toolExecution?.status ?? AgentTranscriptToolNormalizer.status(for: item)
            switch status {
            case .pending, .running, .warning, .failed, .cancelled:
                return true
            case .success, .unknown:
                return false
            }
        default:
            return false
        }
    }

    private static func finalizeTurn(
        _ turn: inout AgentTranscriptTurn,
        priorTurns: [AgentTranscriptTurn],
        terminalState: AgentSessionRunState?,
        isCompleted: Bool
    ) {
        let activities = turn.allActivities
        turn.terminalState = terminalState ?? turn.terminalState
        turn.lastActivityAt = turn.lastActivityAt ?? activities.last?.timestamp
        if isCompleted {
            turn.completedAt = turn.completedAt ?? turn.lastActivityAt ?? turn.request?.timestamp ?? turn.startedAt
        } else {
            turn.completedAt = nil
        }
        // The same conclusion-selection pass serves canonical and certified local views.
        // A carrier must already exist unless every certified member is an independently
        // certified host marker. A late marker may land after a new user request; capture
        // that recipient's ordinary state here, never borrow the older wake's baseline.
        var canonicalConclusion = ConclusionInputs()
        var localConclusion = ConclusionInputs()
        var hasLocalInputs = turn.quietLocal != nil
        var hasCertifiedMember = false
        var allCertifiedMembersAreHostMarkers = true
        for activity in activities {
            if let wakeID = activity.quietCheckInWakeID {
                hasCertifiedMember = true
                let isHostMarker = activity.itemKind == .system && wakeID == activity.id
                allCertifiedMembersAreHostMarkers = allCertifiedMembersAreHostMarkers && isHostMarker
                if !hasLocalInputs, isHostMarker {
                    localConclusion = canonicalConclusion
                    hasLocalInputs = true
                }
            } else if hasLocalInputs {
                localConclusion.append(activity)
            }
            canonicalConclusion.append(activity)
        }
        turn.conclusionActivityID = canonicalConclusion.conclusionID
        if !hasCertifiedMember {
            turn.quietLocal = nil
        }
        if hasCertifiedMember, turn.quietLocal != nil || allCertifiedMembersAreHostMarkers {
            turn.quietLocal = AgentTranscriptQuietLocalTurn(
                summary: nil, conclusionActivityID: localConclusion.conclusionID,
                completedAt: localConclusion.lastActivityAt ?? turn.request?.timestamp ?? turn.startedAt
            )
        }
        for index in turn.responseSpans.indices {
            let summaries = buildCollapsedSummaries(for: turn.responseSpans[index], in: turn)
            turn.responseSpans[index].collapsedSummary = summaries.canonical
            if turn.quietLocal != nil {
                turn.responseSpans[index].quietLocal = AgentTranscriptQuietLocalSpan(collapsedSummary: summaries.local)
            }
        }
        if isCompleted, turn.retentionTier == .full {
            let toolCount = AgentTranscriptProjectionBuilder.standaloneToolBlockCount(for: turn)
            let transcriptForAllocation = AgentTranscript(
                turns: priorTurns + [turn],
                nextSequenceIndex: (turn.request?.sequenceIndex ?? turn.allActivities.last?.sequenceIndex ?? 0) + 1
            )
            let allocatedLimit =
                AgentTranscriptProjectionBuilder.detailedToolTailLimits(for: transcriptForAllocation)[turn.id]
                    ?? min(
                        toolCount,
                        AgentTranscriptProjectionBuilder.globalDetailedToolTailLimit
                    )
            turn.frozenDetailedToolTailLimit = AgentTranscriptProjectionBuilder.groupedHistoryWouldCollapse(
                in: turn,
                detailedToolTailLimit: allocatedLimit
            ) ? allocatedLimit : nil
        } else {
            turn.frozenDetailedToolTailLimit = nil
        }
        // Keep both outputs from the already-required passes: this same build may
        // downshift before a full-tier trim has cleared the canonical summary.
        let summaries = buildSummaries(for: turn)
        turn.summary = summaries.canonical
        turn.quietLocal?.summary = summaries.local
    }

    private struct ConclusionInputs {
        var lastMiddleSequenceIndex = Int.min
        var lastAssistant: AgentTranscriptActivity?
        var lastSubstantiveAssistant: AgentTranscriptActivity?
        var lastActivityAt: Date?

        var conclusionID: UUID? {
            lastSubstantiveAssistant?.id ?? lastAssistant?.id
        }

        mutating func append(_ activity: AgentTranscriptActivity) {
            lastActivityAt = activity.timestamp
            guard activity.itemKind == .assistant || activity.itemKind == .assistantInline else {
                lastMiddleSequenceIndex = activity.sequenceIndex
                lastAssistant = nil
                lastSubstantiveAssistant = nil
                return
            }
            guard activity.sequenceIndex > lastMiddleSequenceIndex,
                  AgentDisplayableText.hasDisplayableBody(activity.text) else { return }
            lastAssistant = activity
            if activity.isSubstantiveAssistant {
                lastSubstantiveAssistant = activity
            }
        }
    }

    /// Both views share the existing source pass. Only execution metadata and bounded
    /// summary contributions are accumulated, never another retained activity history.
    private struct SummaryInputs {
        var activityCount = 0
        var middleCount = 0
        var assistantCount = 0
        var progressCount = 0
        var noteCount = 0
        var hadError = false
        var conclusion: AgentTranscriptActivity?
        var lastUserInteractionAt: Date?
        var lastAssistantText: String?
        var lastThinkingText: String?
        var executionIDs: [String] = []
        var executionByID: [String: AgentTranscriptToolExecution] = [:]
        var recoveryDiagnostics: [AgentTranscriptRecoveryDiagnostic] = []

        var executions: [AgentTranscriptToolExecution] {
            executionIDs.compactMap { executionByID[$0] }
        }

        mutating func append(_ activity: AgentTranscriptActivity, conclusionID: UUID?) {
            activityCount += 1
            if activity.id == conclusionID, conclusion == nil {
                conclusion = activity
            }
            hadError = hadError || activity.itemKind == .error
            if activity.itemKind == .user || activity.itemKind == .toolResult,
               AgentTranscriptIO.isUserInteractionItem(activity.toItem())
            {
                lastUserInteractionAt = max(lastUserInteractionAt ?? activity.timestamp, activity.timestamp)
            }
            if var diagnostic = activity.recoveryDiagnostic {
                diagnostic.align(to: activity.id, timestamp: activity.timestamp, sequenceIndex: activity.sequenceIndex)
                recoveryDiagnostics.append(diagnostic)
            }
            guard !AgentTranscriptToolVisibilityPolicy.shouldSuppressActivity(activity) else { return }
            if activity.itemKind == .toolCall || activity.itemKind == .toolResult, let execution = activity.toolExecution {
                if let existing = executionByID[execution.stableExecutionID] {
                    executionByID[execution.stableExecutionID] = AgentTranscriptToolStatusSemantics.mergePrecedence(existing.status) <= AgentTranscriptToolStatusSemantics.mergePrecedence(execution.status)
                        ? mergedToolExecutionMetadata(execution, with: existing)
                        : mergedToolExecutionMetadata(existing, with: execution)
                } else {
                    executionIDs.append(execution.stableExecutionID)
                    executionByID[execution.stableExecutionID] = execution
                }
            }
            guard activity.id != conclusionID else { return }
            middleCount += 1
            if activity.itemKind == .assistant || activity.itemKind == .assistantInline, AgentDisplayableText.hasDisplayableBody(activity.text) {
                assistantCount += 1
                lastAssistantText = activity.text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if activity.itemKind == .thinking {
                progressCount += 1
                lastThinkingText = activity.text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if activity.itemKind == .system || activity.itemKind == .error {
                noteCount += 1
            }
        }
    }

    fileprivate static func buildSummaries(for turn: AgentTranscriptTurn) -> (canonical: AgentTranscriptTurnSummary?, local: AgentTranscriptTurnSummary?) {
        let activities = turn.allActivities
        #if DEBUG
            AgentTranscriptDebugInstrumentation.emitSummaryTraversal(.init(phase: "turn-summary", turnID: turn.id, activityCount: activities.count))
        #endif
        var canonical = SummaryInputs()
        var local = SummaryInputs()
        for activity in activities {
            canonical.append(activity, conclusionID: turn.conclusionActivityID)
            if let baseline = turn.quietLocal, activity.quietCheckInWakeID == nil {
                local.append(activity, conclusionID: baseline.conclusionActivityID)
            }
        }
        return (
            turnSummary(canonical, in: turn, previous: turn.summary),
            turn.quietLocal.map { turnSummary(local, in: turn, previous: $0.summary) } ?? nil
        )
    }

    fileprivate static func buildSummary(for turn: AgentTranscriptTurn) -> AgentTranscriptTurnSummary? {
        buildSummaries(for: turn).canonical
    }

    private static func turnSummary(_ inputs: SummaryInputs, in turn: AgentTranscriptTurn, previous: AgentTranscriptTurnSummary?) -> AgentTranscriptTurnSummary? {
        guard turn.request != nil || inputs.activityCount > 0 || turn.quietLocal != nil else { return nil }
        let toolExecutions = inputs.executions
        let notableTools = Array(NSOrderedSet(array: toolExecutions.compactMap { summarizedToolName($0.toolName) })) as? [String] ?? toolExecutions.compactMap { summarizedToolName($0.toolName) }
        let keyPaths = Array(NSOrderedSet(array: toolExecutions.flatMap(\.keyPaths))) as? [String] ?? []
        let hadWarning = toolExecutions.contains { $0.status == .warning }
        let hadError = inputs.hadError || toolExecutions.contains { $0.status == .failed || $0.status == .cancelled }
        let middleSummaryText = middleSummaryText(
            for: turn.request, activityCount: inputs.middleCount, assistantMessageCount: inputs.assistantCount,
            toolCount: toolExecutions.count, notableTools: notableTools, keyPaths: keyPaths, hadWarning: hadWarning, hadError: hadError
        )
        let conclusionText = inputs.conclusion?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let diagnostics = AgentTranscriptRecoveryDiagnostic.normalizedList((previous?.recoveryDiagnostics ?? []) + inputs.recoveryDiagnostics)
        let lastUserInteractionAt = [turn.request?.timestamp, inputs.lastUserInteractionAt].compactMap(\.self).max()
        return AgentTranscriptTurnSummary(
            middleSummaryItemID: deterministicSummaryItemID(for: turn.id), requestText: turn.request?.text,
            conclusionText: conclusionText, compactConclusionText: compactConclusionText(from: conclusionText), middleSummaryText: middleSummaryText,
            toolCount: toolExecutions.count, notableToolNames: Array(notableTools.prefix(6)), keyPaths: Array(keyPaths.prefix(8)),
            compactedActivityCount: inputs.middleCount, hadWarning: hadWarning, hadError: hadError,
            lastUserInteractionAt: lastUserInteractionAt,
            recoveryDiagnostics: diagnostics.isEmpty ? nil : diagnostics
        )
    }

    private static func summarizedToolName(_ rawToolName: String?) -> String? {
        guard let rawToolName else { return nil }
        let normalized = AgentTranscriptToolNormalizer.normalizedToolName(rawToolName) ?? ""
        guard !normalized.isEmpty else { return nil }
        return normalized
    }

    fileprivate static func buildCollapsedSummaries(
        for span: AgentTranscriptProviderResponseSpan, in turn: AgentTranscriptTurn
    ) -> (canonical: AgentTranscriptGroupedHistorySummary?, local: AgentTranscriptGroupedHistorySummary?) {
        #if DEBUG
            AgentTranscriptDebugInstrumentation.emitSummaryTraversal(.init(phase: "span-summary", turnID: turn.id, activityCount: span.activities.count))
        #endif
        var canonical = SummaryInputs()
        var local = SummaryInputs()
        for activity in span.activities {
            // Span tool statistics exclude the conclusion as well, matching the original owner.
            if activity.id != turn.conclusionActivityID {
                canonical.append(activity, conclusionID: turn.conclusionActivityID)
            }
            if let baseline = turn.quietLocal, activity.quietCheckInWakeID == nil, activity.id != baseline.conclusionActivityID {
                local.append(activity, conclusionID: baseline.conclusionActivityID)
            }
        }
        return (collapsedSummary(canonical), turn.quietLocal == nil ? nil : collapsedSummary(local))
    }

    fileprivate static func buildCollapsedSummary(
        for span: AgentTranscriptProviderResponseSpan, in turn: AgentTranscriptTurn
    ) -> AgentTranscriptGroupedHistorySummary? {
        buildCollapsedSummaries(for: span, in: turn).canonical
    }

    private static func collapsedSummary(_ inputs: SummaryInputs) -> AgentTranscriptGroupedHistorySummary? {
        guard inputs.middleCount > 0 else { return nil }
        return AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: inputs.executions.count, hiddenAssistantCount: inputs.assistantCount,
            hiddenProgressCount: inputs.progressCount, hiddenNoteCount: inputs.noteCount,
            toolSummary: collapsedToolSummary(from: inputs)
        )
    }

    private static func collapsedToolSummary(from inputs: SummaryInputs) -> AgentTranscriptClusterSummary? {
        let toolExecutions = inputs.executions
        guard !toolExecutions.isEmpty else { return nil }
        let narration = inputs.lastAssistantText ?? inputs.lastThinkingText.flatMap { $0.isEmpty ? nil : $0 }
        return AgentTranscriptSummaryTextFormatter.clusterSummary(
            executions: toolExecutions, shortNarration: narration.flatMap(AgentTranscriptSummaryTextFormatter.displayNarration)
        )
    }

    private static func middleSummaryText(
        for request: AgentTranscriptRequestAnchor?, activityCount: Int, assistantMessageCount: Int,
        toolCount: Int, notableTools: [String], keyPaths: [String], hadWarning: Bool, hadError: Bool
    ) -> String? {
        guard activityCount > 0 else { return nil }
        var parts: [String] = []
        if toolCount > 0 {
            parts.append("\(toolCount) tool\(toolCount == 1 ? "" : "s") called")
        }
        if assistantMessageCount > 0 {
            parts.append("\(assistantMessageCount) assistant message\(assistantMessageCount == 1 ? "" : "s")")
        }
        if !keyPaths.isEmpty {
            parts.append("\(keyPaths.count) file\(keyPaths.count == 1 ? "" : "s")")
        }
        if !notableTools.isEmpty {
            parts.append(notableTools.prefix(4).joined(separator: ", "))
        }
        if hadError {
            parts.append("error")
        } else if hadWarning {
            parts.append("warning")
        }
        if parts.isEmpty, let requestText = request?.text.trimmingCharacters(in: .whitespacesAndNewlines), !requestText.isEmpty {
            parts.append("Work completed for \(requestText.prefix(80))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " • ")
    }

    private static func deterministicSummaryItemID(for turnID: UUID) -> UUID {
        deterministicUUID(seed: turnID.uuidString + ":middle-summary")
    }

    fileprivate static func deterministicConclusionItemID(for turnID: UUID) -> UUID {
        deterministicUUID(seed: turnID.uuidString + ":compact-conclusion")
    }

    private static func deterministicSpanID(turnID: UUID, ordinal: Int) -> UUID {
        deterministicUUID(seed: turnID.uuidString + ":response-span:\(ordinal)")
    }

    private static func deterministicUUID(seed: String) -> UUID {
        let digest = SHA256.hash(data: Data(seed.utf8))
        let bytes = Array(digest.prefix(16))
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    fileprivate static func compactConclusionText(from text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if text.count <= 220 {
            return text
        }
        let endIndex = text.index(text.startIndex, offsetBy: 220)
        return String(text[..<endIndex]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private static func conclusionActivity(in turn: AgentTranscriptTurn) -> AgentTranscriptActivity? {
        guard let conclusionActivityID = turn.conclusionActivityID else { return nil }
        return turn.allActivities.first(where: { $0.id == conclusionActivityID })
    }

    private static func truncateArgs(_ rawArgs: String?, max limit: Int) -> String {
        guard let rawArgs, !rawArgs.isEmpty else { return "" }
        return rawArgs.count > limit ? String(rawArgs.prefix(limit)) + "…" : rawArgs
    }
}

private enum AgentTranscriptDurableFrontierSupport {
    static let supportedVersion = 1

    static func establishedFrontier(for transcript: AgentTranscript) -> AgentTranscriptCompactionFrontier? {
        let frozenPrefix = transcript.turns.prefix { $0.retentionTier != .full }
        guard let lastFrozenTurn = frozenPrefix.last else { return nil }
        return AgentTranscriptCompactionFrontier(
            version: supportedVersion,
            frozenPrefixTurnCount: frozenPrefix.count,
            lastFrozenTurnID: lastFrozenTurn.id
        )
    }

    static func normalizedTranscript(_ transcript: AgentTranscript) -> AgentTranscript {
        var normalized = transcript
        normalized.compactionFrontier = establishedFrontier(for: transcript)
        return normalized
    }

    static func validatedFrozenPrefixTurnCountForIncrementalReuse(in transcript: AgentTranscript) -> Int? {
        guard !transcript.turns.isEmpty else { return nil }
        guard let frontier = transcript.compactionFrontier else {
            return transcript.turns.dropLast().allSatisfy { $0.retentionTier == .full } ? 0 : nil
        }
        let frozenPrefixTurnCount = frontier.frozenPrefixTurnCount
        guard frontier.version == supportedVersion,
              frozenPrefixTurnCount > 0,
              frozenPrefixTurnCount < transcript.turns.count,
              transcript.turns.indices.contains(frozenPrefixTurnCount - 1),
              transcript.turns[frozenPrefixTurnCount - 1].id == frontier.lastFrozenTurnID,
              transcript.turns.prefix(frozenPrefixTurnCount).allSatisfy({ $0.retentionTier != .full }),
              transcript.turns.dropFirst(frozenPrefixTurnCount).dropLast().allSatisfy({ $0.retentionTier == .full })
        else {
            return nil
        }
        return frozenPrefixTurnCount
    }
}

package enum AgentTranscriptCompactionMode: Equatable {
    case recomputeAll
    case preserveDurableFrontier
}

package enum AgentTranscriptCompactor {
    package static let targetWorkingUnitCount = 55
    package static let softMaxWorkingUnitCount = 65
    package static let hardMaxWorkingUnitCount = 70
    /// Storage-retention invariant: preserve full detail for the transcript suffix anchored
    /// at the earliest of the last visible tool executions. This is intentionally separate
    /// from projection's visual detailed-tool budget even though both are currently 8.
    package static let protectedDetailedToolExecutionTailCount = 8

    private struct ProtectedToolTailRegion {
        let protectedTurnIDs: Set<UUID>
    }

    private struct CompactionPressure {
        let workingUnitCount: Int

        var exceedsSoftLimit: Bool {
            workingUnitCount > AgentTranscriptCompactor.softMaxWorkingUnitCount
        }

        var exceedsTargetLimit: Bool {
            workingUnitCount > AgentTranscriptCompactor.targetWorkingUnitCount
        }

        var exceedsHardLimit: Bool {
            workingUnitCount > AgentTranscriptCompactor.hardMaxWorkingUnitCount
        }

        init(transcript: AgentTranscript) {
            workingUnitCount = AgentTranscriptCompactor.estimatedWorkingUnitCount(for: transcript)
        }

        private init(workingUnitCount: Int) {
            self.workingUnitCount = workingUnitCount
        }

        func removingWorkingUnits(_ count: Int) -> CompactionPressure {
            CompactionPressure(workingUnitCount: max(0, workingUnitCount - max(0, count)))
        }
    }

    package static func compact(
        _ transcript: AgentTranscript,
        mode: AgentTranscriptCompactionMode = .recomputeAll,
        protection: AgentTranscriptProjectionProtection = .none,
        enforceActualByteBackstop: Bool = true
    ) -> AgentTranscript {
        switch mode {
        case .recomputeAll:
            return AgentTranscriptDurableFrontierSupport.normalizedTranscript(
                recomputedCompaction(
                    transcript,
                    mode: mode,
                    protection: protection
                )
            )
        case .preserveDurableFrontier:
            guard let frozenPrefixTurnCount = AgentTranscriptDurableFrontierSupport.validatedFrozenPrefixTurnCountForIncrementalReuse(
                in: transcript
            ),
                frozenPrefixTurnCount > 0
            else {
                return compact(
                    transcript,
                    mode: .recomputeAll,
                    protection: protection
                )
            }
            let frozenPrefix = Array(transcript.turns.prefix(frozenPrefixTurnCount))
            // This prevention fix does not promote legacy non-full prefix turns back to `.full`.
            // When the protected tool-tail region overlaps an already-frozen prefix, reusing the
            // full frozen prefix is therefore the least destructive no-worsening behavior: it
            // preserves whatever summary/archived/recoverable legacy detail remains, while new
            // full-detail suffix turns are still protected by the recomputed compaction pass.
            let safeReusablePrefixCount = frozenPrefixTurnCount
            var compacted = recomputedCompaction(
                transcript,
                mode: mode,
                protection: protection
            )
            guard compacted.turns.count >= frozenPrefixTurnCount else {
                return AgentTranscriptDurableFrontierSupport.normalizedTranscript(compacted)
            }
            if safeReusablePrefixCount > 0 {
                compacted.turns.replaceSubrange(0 ..< safeReusablePrefixCount, with: frozenPrefix.prefix(safeReusablePrefixCount))
            }
            return AgentTranscriptDurableFrontierSupport.normalizedTranscript(compacted)
        }
    }

    private static func recomputedCompaction(
        _ transcript: AgentTranscript,
        mode: AgentTranscriptCompactionMode,
        protection: AgentTranscriptProjectionProtection
    ) -> AgentTranscript {
        #if DEBUG
            let startedAt = Date.timeIntervalSinceReferenceDate
            var downshiftIterationCount = 0
            var archiveIterationCount = 0
            var archivedTurnCount = 0
        #endif
        var copy = transcript
        var pressure = CompactionPressure(transcript: copy)
        #if DEBUG
            let initialWorkingUnitCount = pressure.workingUnitCount
        #endif
        let protectedTurnID = protection.protectedTurnID
        guard pressure.exceedsSoftLimit else {
            let trimmed = structurallyTrimmedTranscript(copy)
            #if DEBUG
                if AgentTranscriptDebugInstrumentation.isEnabled {
                    AgentTranscriptDebugInstrumentation.emitCompaction(.init(
                        mode: mode,
                        initialWorkingUnitCount: initialWorkingUnitCount,
                        finalWorkingUnitCount: CompactionPressure(transcript: trimmed).workingUnitCount,
                        softGuardSkippedScan: true,
                        downshiftIterationCount: 0,
                        archiveIterationCount: 0,
                        archivedTurnCount: 0,
                        protectedToolTailTurnCount: 0,
                        durationMS: AgentTranscriptDebugInstrumentation.durationMS(since: startedAt)
                    ))
                }
            #endif
            return trimmed
        }
        let protectedToolTailTurnIDs = protectedToolTailRegion(in: copy).protectedTurnIDs
        while pressure.exceedsTargetLimit {
            if applyOldestTierDownshiftIfPossible(
                to: &copy,
                protectedTurnID: protectedTurnID,
                protectedToolTailTurnIDs: protectedToolTailTurnIDs
            ) {
                #if DEBUG
                    downshiftIterationCount += 1
                #endif
                pressure = CompactionPressure(transcript: copy)
                continue
            }
            guard pressure.exceedsHardLimit else {
                break
            }
            let archivedThisPass = archiveOldestEligibleSummariesIfNeeded(
                in: &copy,
                pressure: &pressure,
                protectedTurnID: protectedTurnID,
                protectedToolTailTurnIDs: protectedToolTailTurnIDs
            )
            guard archivedThisPass > 0 else {
                break
            }
            #if DEBUG
                archiveIterationCount += 1
                archivedTurnCount += archivedThisPass
            #endif
        }
        let trimmed = structurallyTrimmedTranscript(copy)
        #if DEBUG
            if AgentTranscriptDebugInstrumentation.isEnabled {
                AgentTranscriptDebugInstrumentation.emitCompaction(.init(
                    mode: mode,
                    initialWorkingUnitCount: initialWorkingUnitCount,
                    finalWorkingUnitCount: CompactionPressure(transcript: trimmed).workingUnitCount,
                    softGuardSkippedScan: false,
                    downshiftIterationCount: downshiftIterationCount,
                    archiveIterationCount: archiveIterationCount,
                    archivedTurnCount: archivedTurnCount,
                    protectedToolTailTurnCount: protectedToolTailTurnIDs.count,
                    durationMS: AgentTranscriptDebugInstrumentation.durationMS(since: startedAt)
                ))
            }
        #endif
        return trimmed
    }

    package static func estimatedWorkingUnitCount(for transcript: AgentTranscript) -> Int {
        AgentTranscriptProjectionBuilder.estimatedWorkingUnitCount(for: transcript)
    }

    private static func applyOldestTierDownshiftIfPossible(
        to transcript: inout AgentTranscript,
        protectedTurnID: UUID?,
        protectedToolTailTurnIDs: Set<UUID>
    ) -> Bool {
        guard let index = oldestTierDownshiftableTurnIndex(
            in: transcript.turns,
            protectedTurnID: protectedTurnID,
            protectedToolTailTurnIDs: protectedToolTailTurnIDs
        ) else {
            return false
        }
        switch transcript.turns[index].retentionTier {
        case .full:
            transcript.turns[index].retentionTier = .condensed
        case .condensed:
            transcript.turns[index].retentionTier = .summary
        case .summary, .archived:
            return false
        }
        return true
    }

    private static func archiveOldestEligibleSummariesIfNeeded(
        in transcript: inout AgentTranscript,
        pressure: inout CompactionPressure,
        protectedTurnID: UUID?,
        protectedToolTailTurnIDs: Set<UUID>
    ) -> Int {
        guard pressure.exceedsHardLimit, !transcript.turns.isEmpty else { return 0 }
        let lastTurnIndex = transcript.turns.count - 1
        var indicesToArchive: [Int] = []
        var releasedWorkingUnits = 0

        for index in transcript.turns.indices {
            let turn = transcript.turns[index]
            guard isArchivableSummaryTurn(
                turn,
                at: index,
                lastTurnIndex: lastTurnIndex,
                protectedTurnID: protectedTurnID,
                protectedToolTailTurnIDs: protectedToolTailTurnIDs
            ) else {
                continue
            }
            indicesToArchive.append(index)
            releasedWorkingUnits += AgentTranscriptProjectionBuilder.estimatedSummaryWorkingUnitContribution(for: turn)
            if pressure.workingUnitCount - releasedWorkingUnits <= hardMaxWorkingUnitCount {
                break
            }
        }

        guard !indicesToArchive.isEmpty else { return 0 }
        for index in indicesToArchive {
            transcript.turns[index].retentionTier = .archived
        }
        pressure = pressure.removingWorkingUnits(releasedWorkingUnits)
        return indicesToArchive.count
    }

    package static func retainedFullDetailBytes(for transcript: AgentTranscript) -> Int {
        transcript.turns.reduce(into: 0) { partial, turn in
            guard turn.retentionTier == .full else { return }
            partial += retainedDetailBytes(for: turn)
        }
    }

    private static func retainedDetailBytes(for turn: AgentTranscriptTurn) -> Int {
        turn.allActivities.reduce(into: 0) { partial, activity in
            partial += activity.text.lengthOfBytes(using: .utf8)
            partial += (activity.reasoning ?? "").lengthOfBytes(using: .utf8)
            guard let execution = activity.toolExecution else { return }
            partial += (execution.argsJSON ?? "").lengthOfBytes(using: .utf8)
            let resultJSON = execution.resultJSON ?? ""
            let resultBytes = resultJSON.lengthOfBytes(using: .utf8)
            if resultJSON != activity.text {
                partial += resultBytes
            }
            partial += (execution.summaryText ?? "").lengthOfBytes(using: .utf8)
        }
    }

    /// Returns the index of the oldest turn eligible for tier downshifting.
    /// The newest turn is always excluded — its inline activities must survive compaction.
    /// While the newest turn is active/pending, keep the latest full-detail continuation suffix
    /// intact so a restored response turn and subsequent steering/user rows do not collapse
    /// before the agent has a chance to answer.
    private static func oldestTierDownshiftableTurnIndex(
        in turns: [AgentTranscriptTurn],
        protectedTurnID: UUID?,
        protectedToolTailTurnIDs: Set<UUID>
    ) -> Int? {
        let lastTurnIndex = turns.count - 1
        let activeContinuationProtectedTurnIDs = activeContinuationProtectedTurnIDs(in: turns)
        return turns.enumerated().first(where: { index, turn in
            index != lastTurnIndex
                && turn.isCompleted
                && (turn.retentionTier == .full || turn.retentionTier == .condensed)
                && turn.id != protectedTurnID
                && !activeContinuationProtectedTurnIDs.contains(turn.id)
                && !protectedToolTailTurnIDs.contains(turn.id)
        })?.offset
    }

    private static func activeContinuationProtectedTurnIDs(in turns: [AgentTranscriptTurn]) -> Set<UUID> {
        guard turns.count >= 2 else { return [] }
        let newestIndex = turns.count - 1
        let newest = turns[newestIndex]
        guard shouldProtectActiveContinuationSuffix(for: newest) else { return [] }

        let precedingRange = turns.indices[..<newestIndex]
        let preferredAnchorIndex = precedingRange.reversed().first { index in
            let turn = turns[index]
            return turn.retentionTier == .full
                && turn.isCompleted
                && turn.hasStoredActivities
        }
        let fallbackAnchorIndex = preferredAnchorIndex ?? precedingRange.reversed().first { index in
            let turn = turns[index]
            return turn.retentionTier == .full
                && turn.isCompleted
        }
        guard let anchorIndex = fallbackAnchorIndex else { return [] }

        return Set(turns[anchorIndex ..< newestIndex].compactMap { turn in
            turn.retentionTier == .full ? turn.id : nil
        })
    }

    private static func shouldProtectActiveContinuationSuffix(for newest: AgentTranscriptTurn) -> Bool {
        guard newest.completedAt == nil else {
            return false
        }
        if let terminalState = newest.terminalState {
            return terminalState.isActive
        }
        if newest.responseSpans.contains(where: { $0.lifecycle == .open }) {
            return true
        }
        if newest.request != nil, newest.responseSpans.isEmpty {
            return true
        }
        return !newest.isCompleted
    }

    private static func isArchivableSummaryTurn(
        _ turn: AgentTranscriptTurn,
        at index: Int,
        lastTurnIndex: Int,
        protectedTurnID: UUID?,
        protectedToolTailTurnIDs: Set<UUID>
    ) -> Bool {
        index != lastTurnIndex
            && turn.isCompleted
            && turn.retentionTier == .summary
            && turn.id != protectedTurnID
            && !protectedToolTailTurnIDs.contains(turn.id)
    }

    private static func protectedToolTailRegion(
        in transcript: AgentTranscript,
        limit: Int = protectedDetailedToolExecutionTailCount
    ) -> ProtectedToolTailRegion {
        #if DEBUG
            let startedAt = Date.timeIntervalSinceReferenceDate
            var turnsVisited = 0
            var spansInspected = 0
            var activitiesInspected = 0
            var alreadyOrderedSpanCount = 0
            var sortedSpanCount = 0
            var summarizedToolSignalUseCount = 0
            var summarizedToolSignalCount = 0

            func emit(countedToolExecutionCount: Int, protectedTurnCount: Int) {
                guard AgentTranscriptDebugInstrumentation.isEnabled else { return }
                AgentTranscriptDebugInstrumentation.emitProtectedTailScan(.init(
                    transcriptTurnCount: transcript.turns.count,
                    limit: limit,
                    turnsVisited: turnsVisited,
                    spansInspected: spansInspected,
                    activitiesInspected: activitiesInspected,
                    alreadyOrderedSpanCount: alreadyOrderedSpanCount,
                    sortedSpanCount: sortedSpanCount,
                    summarizedToolSignalUseCount: summarizedToolSignalUseCount,
                    summarizedToolSignalCount: summarizedToolSignalCount,
                    countedToolExecutionCount: countedToolExecutionCount,
                    protectedTurnCount: protectedTurnCount,
                    durationMS: AgentTranscriptDebugInstrumentation.durationMS(since: startedAt)
                ))
            }
        #endif
        guard limit > 0, !transcript.turns.isEmpty else {
            #if DEBUG
                emit(countedToolExecutionCount: 0, protectedTurnCount: 0)
            #endif
            return ProtectedToolTailRegion(protectedTurnIDs: [])
        }

        var countedToolExecutionCount = 0
        var earliestProtectedTurnIndex: Int?

        for turnIndex in transcript.turns.indices.reversed() {
            #if DEBUG
                turnsVisited += 1
            #endif
            let turn = transcript.turns[turnIndex]
            let remaining = limit - countedToolExecutionCount
            guard remaining > 0 else { break }

            #if DEBUG
                let visibleToolSignalCount = AgentTranscriptDebugInstrumentation.isEnabled
                    ? debugVisibleToolSignalCount(
                        in: turn,
                        limit: remaining,
                        spansInspected: &spansInspected,
                        activitiesInspected: &activitiesInspected,
                        alreadyOrderedSpanCount: &alreadyOrderedSpanCount,
                        sortedSpanCount: &sortedSpanCount
                    )
                    : Self.visibleToolSignalCount(in: turn, limit: remaining)
            #else
                let visibleToolSignalCount = Self.visibleToolSignalCount(in: turn, limit: remaining)
            #endif
            if visibleToolSignalCount > 0 {
                countedToolExecutionCount += visibleToolSignalCount
                earliestProtectedTurnIndex = turnIndex
            } else {
                let summaryToolSignalCount = Self.summarizedToolSignalCount(in: turn)
                if summaryToolSignalCount > 0 {
                    #if DEBUG
                        summarizedToolSignalUseCount += 1
                        summarizedToolSignalCount += min(summaryToolSignalCount, remaining)
                    #endif
                    countedToolExecutionCount += min(summaryToolSignalCount, remaining)
                    earliestProtectedTurnIndex = turnIndex
                }
            }

            if countedToolExecutionCount >= limit {
                break
            }
        }

        guard let earliestProtectedTurnIndex else {
            #if DEBUG
                emit(countedToolExecutionCount: countedToolExecutionCount, protectedTurnCount: 0)
            #endif
            return ProtectedToolTailRegion(protectedTurnIDs: [])
        }

        let protectedTurnIDs = Set(transcript.turns[earliestProtectedTurnIndex...].map(\.id))
        #if DEBUG
            emit(countedToolExecutionCount: countedToolExecutionCount, protectedTurnCount: protectedTurnIDs.count)
        #endif
        return ProtectedToolTailRegion(protectedTurnIDs: protectedTurnIDs)
    }

    #if DEBUG
        private static func debugVisibleToolSignalCount(
            in turn: AgentTranscriptTurn,
            limit: Int,
            spansInspected: inout Int,
            activitiesInspected: inout Int,
            alreadyOrderedSpanCount: inout Int,
            sortedSpanCount: inout Int
        ) -> Int {
            visibleToolSignalCount(in: turn, limit: limit, orderedActivities: { span in
                spansInspected += 1
                if activitiesAreInTranscriptOrder(span.activities) {
                    alreadyOrderedSpanCount += 1
                    return span.activities
                }
                sortedSpanCount += 1
                return span.activities.sorted(by: transcriptActivityPrecedes)
            }, inspectActivity: { activitiesInspected += 1 })
        }
    #endif

    private static func visibleToolSignalCount(
        in turn: AgentTranscriptTurn,
        limit: Int,
        orderedActivities: (AgentTranscriptProviderResponseSpan) -> [AgentTranscriptActivity] = transcriptOrderedActivities,
        inspectActivity: () -> Void = {}
    ) -> Int {
        guard limit > 0 else { return 0 }
        var countedToolExecutionCount = 0
        var seenExecutionIDs: Set<String> = []
        for span in turn.responseSpans {
            for activity in orderedActivities(span) {
                inspectActivity()
                guard activity.itemKind == .toolCall || activity.itemKind == .toolResult else { continue }
                guard !AgentTranscriptToolVisibilityPolicy.shouldSuppressActivity(activity) else { continue }
                let stableExecutionID = activity.toolExecution?.stableExecutionID ?? activity.id.uuidString
                guard seenExecutionIDs.insert(stableExecutionID).inserted else { continue }
                countedToolExecutionCount += 1
                if countedToolExecutionCount >= limit {
                    return countedToolExecutionCount
                }
            }
        }
        return countedToolExecutionCount
    }

    private static func transcriptOrderedActivities(in span: AgentTranscriptProviderResponseSpan) -> [AgentTranscriptActivity] {
        guard !activitiesAreInTranscriptOrder(span.activities) else {
            return span.activities
        }
        return span.activities.sorted(by: transcriptActivityPrecedes)
    }

    private static func activitiesAreInTranscriptOrder(_ activities: [AgentTranscriptActivity]) -> Bool {
        guard activities.count > 1 else { return true }
        for index in activities.indices.dropFirst() {
            let previousIndex = activities.index(before: index)
            if transcriptActivityPrecedes(activities[index], activities[previousIndex]) {
                return false
            }
        }
        return true
    }

    private static func transcriptActivityPrecedes(_ lhs: AgentTranscriptActivity, _ rhs: AgentTranscriptActivity) -> Bool {
        if lhs.sequenceIndex == rhs.sequenceIndex {
            return lhs.timestamp < rhs.timestamp
        }
        return lhs.sequenceIndex < rhs.sequenceIndex
    }

    private static func summarizedToolSignalCount(in turn: AgentTranscriptTurn) -> Int {
        let summaryToolCount = turn.summary?.toolCount ?? 0
        let collapsedToolCount = turn.responseSpans.reduce(0) { partial, span in
            partial + (span.collapsedSummary?.hiddenToolCardCount ?? 0)
        }
        return max(summaryToolCount, collapsedToolCount)
    }

    private static func structurallyTrimmedTranscript(_ transcript: AgentTranscript) -> AgentTranscript {
        var copy = transcript
        for index in copy.turns.indices {
            trimTurnForRetention(&copy.turns[index])
        }
        return copy
    }

    private static func trimTurnForRetention(_ turn: inout AgentTranscriptTurn) {
        switch turn.retentionTier {
        case .full:
            turn.quietLocal?.summary = nil
            turn.summary = nil
            for index in turn.responseSpans.indices {
                turn.responseSpans[index].collapsedSummary = nil
                turn.responseSpans[index].quietLocal = nil
            }
        case .condensed, .summary, .archived:
            let snapshot = turn
            // Capture both views in the owner's already-required summary passes, before
            // the existing destructive trim. Never merge a lossy prefix into new work.
            if turn.summary == nil {
                let summaries = AgentTranscriptIO.buildSummaries(for: snapshot)
                turn.summary = summaries.canonical
                turn.quietLocal?.summary = summaries.local
            }
            for index in turn.responseSpans.indices {
                trimSpanForRetention(&turn.responseSpans[index], in: snapshot, tier: turn.retentionTier)
            }
            if let summary = turn.summary {
                turn.summary = normalizeSummaryForRetention(summary, tier: turn.retentionTier)
            }
            if let summary = turn.quietLocal?.summary {
                turn.quietLocal?.summary = normalizeSummaryForRetention(summary, tier: turn.retentionTier)
            }
            if turn.retentionTier == .archived {
                for index in turn.responseSpans.indices {
                    turn.responseSpans[index].quietLocal = nil
                }
            }
        }
    }

    private static func trimSpanForRetention(
        _ span: inout AgentTranscriptProviderResponseSpan,
        in turn: AgentTranscriptTurn,
        tier: AgentTranscriptRetentionTier
    ) {
        if span.lastActivityAt == nil {
            span.lastActivityAt = span.activities.last?.timestamp
        }
        if span.completedAt == nil, span.lifecycle != .open {
            span.completedAt = span.lastActivityAt ?? span.startedAt
        }
        if turn.summary == nil, turn.quietLocal != nil, span.quietLocal == nil, tier != .full {
            let summaries = AgentTranscriptIO.buildCollapsedSummaries(for: span, in: turn)
            span.collapsedSummary = span.collapsedSummary ?? summaries.canonical
            span.quietLocal = AgentTranscriptQuietLocalSpan(collapsedSummary: summaries.local)
        }
        switch tier {
        case .full:
            span.collapsedSummary = nil
            if !turn.isCompleted || span.lifecycle == .open {
                span.fullRenderGroupedHistoryCache = nil
            }
        case .condensed, .summary:
            span.fullRenderGroupedHistoryCache = nil
            if span.collapsedSummary == nil {
                span.collapsedSummary = AgentTranscriptIO.buildCollapsedSummary(for: span, in: turn)
            }
            let conclusionID = turn.conclusionActivityID
            span.activities = span.activities.filter { $0.id == conclusionID }
        case .archived:
            span.fullRenderGroupedHistoryCache = nil
            span.collapsedSummary = nil
            let conclusionID = turn.conclusionActivityID
            span.activities = span.activities.filter { $0.id == conclusionID }
        }
    }

    private static func normalizeSummaryForRetention(
        _ summary: AgentTranscriptTurnSummary,
        tier: AgentTranscriptRetentionTier
    ) -> AgentTranscriptTurnSummary {
        var normalized = summary
        normalized.requestText = nil
        if normalized.compactConclusionText == nil {
            normalized.compactConclusionText = AgentTranscriptIO.compactConclusionText(from: normalized.conclusionText)
        }
        switch tier {
        case .full:
            break
        case .condensed:
            break
        case .summary, .archived:
            normalized.conclusionText = nil
        }
        return normalized
    }
}

package struct AgentTranscriptTurnProjectionCache: Equatable {
    package struct ValidationToken: Equatable {
        package let turnID: UUID
        // Retained paths and request metadata can change after the turn has completed.
        package let request: AgentTranscriptRequestAnchor?
        package let retentionTier: AgentTranscriptRetentionTier
        package let isCompleted: Bool
        package let responseSpanCount: Int
        package let activityCount: Int
        package let conclusionActivityID: UUID?
        package let frozenDetailedToolTailLimit: Int?
        package var quietLocal: AgentTranscriptQuietLocalTurn?
        package var excludingQuiet: Bool = false
        package var replyPresentation: Bool = false
        package var activityRevisions: [UUID] = []
        package var effectiveTailLimit: Int?
        package var presentationSummary: AgentTranscriptTurnSummary?
        package var presentationCompletedAt: Date?
        package var presentationLastActivityAt: Date?
        package var presentationStartedAt: Date?
        package var presentationSpanSummaries: [AgentTranscriptGroupedHistorySummary?] = []

        package init(
            turnID: UUID,
            request: AgentTranscriptRequestAnchor?,
            retentionTier: AgentTranscriptRetentionTier,
            isCompleted: Bool,
            responseSpanCount: Int,
            activityCount: Int,
            conclusionActivityID: UUID?,
            frozenDetailedToolTailLimit: Int?,
            quietLocal: AgentTranscriptQuietLocalTurn? = nil,
            excludingQuiet: Bool = false,
            replyPresentation: Bool = false,
            activityRevisions: [UUID] = [],
            effectiveTailLimit: Int? = nil,
            presentationSummary: AgentTranscriptTurnSummary? = nil,
            presentationCompletedAt: Date? = nil,
            presentationLastActivityAt: Date? = nil,
            presentationStartedAt: Date? = nil,
            presentationSpanSummaries: [AgentTranscriptGroupedHistorySummary?] = []
        ) {
            self.turnID = turnID
            self.request = request
            self.retentionTier = retentionTier
            self.isCompleted = isCompleted
            self.responseSpanCount = responseSpanCount
            self.activityCount = activityCount
            self.conclusionActivityID = conclusionActivityID
            self.frozenDetailedToolTailLimit = frozenDetailedToolTailLimit
            self.quietLocal = quietLocal
            self.excludingQuiet = excludingQuiet
            self.replyPresentation = replyPresentation
            self.activityRevisions = activityRevisions
            self.effectiveTailLimit = effectiveTailLimit
            self.presentationSummary = presentationSummary
            self.presentationCompletedAt = presentationCompletedAt
            self.presentationLastActivityAt = presentationLastActivityAt
            self.presentationStartedAt = presentationStartedAt
            self.presentationSpanSummaries = presentationSpanSummaries
        }
    }

    package let token: ValidationToken
    package let workingBlocks: [AgentTranscriptRenderBlock]
    package let archivedBlocks: [AgentTranscriptRenderBlock]
    package let workingRows: [AgentChatItem]
    package let archivedRows: [AgentChatItem]
    package let rowAnchorIndex: [UUID: AgentTranscriptAnchor]

    package init(
        token: ValidationToken,
        workingBlocks: [AgentTranscriptRenderBlock],
        archivedBlocks: [AgentTranscriptRenderBlock],
        workingRows: [AgentChatItem],
        archivedRows: [AgentChatItem],
        rowAnchorIndex: [UUID: AgentTranscriptAnchor],
        anchorBlockIndex: [AgentTranscriptAnchor: String]
    ) {
        self.token = token
        self.workingBlocks = workingBlocks
        self.archivedBlocks = archivedBlocks
        self.workingRows = workingRows
        self.archivedRows = archivedRows
        self.rowAnchorIndex = rowAnchorIndex
        self.anchorBlockIndex = anchorBlockIndex
    }

    package let anchorBlockIndex: [AgentTranscriptAnchor: String]
}

package struct AgentTranscriptProjectionBuildResult: Equatable {
    package let projection: AgentTranscriptProjection
    package let updatedTurnCaches: [UUID: AgentTranscriptTurnProjectionCache]

    package init(
        projection: AgentTranscriptProjection,
        updatedTurnCaches: [UUID: AgentTranscriptTurnProjectionCache]
    ) {
        self.projection = projection
        self.updatedTurnCaches = updatedTurnCaches
    }
}

package enum AgentTranscriptReplyClassifier {
    package enum State {
        case inactive, awaitingReply, inReply

        package mutating func consume(_ activity: AgentTranscriptActivity) -> Bool {
            switch activity.itemKind {
            case .user:
                self = .awaitingReply
            case .assistant, .assistantInline:
                guard AgentDisplayableText.hasDisplayableBody(activity.text), self != .inactive else { return false }
                self = .inReply
                return true
            case .toolCall, .toolResult:
                if self == .inReply { self = .inactive }
            default:
                break
            }
            return false
        }
    }

    /// Classifies ordered activities without inferring intent from their text or length.
    package static func replyActivityIDs(in activities: [AgentTranscriptActivity], startsAfterUser: Bool = false) -> Set<UUID> {
        var state: State = startsAfterUser ? .awaitingReply : .inactive
        var ids = Set<UUID>()
        for activity in activities where state.consume(activity) {
            ids.insert(activity.id)
        }
        return ids
    }
}

/// Ordered ranges of hidden work and visible replies within a collapsible prefix.
/// Indices refer to the input leaves and preserve their original order.
package struct AgentTranscriptReplySplitPlan: Equatable {
    package enum Segment: Equatable {
        case group(Range<Int>)
        case reply(Int)
    }

    package let segments: [Segment]

    package init(replyFlags: [Bool]) {
        self.init(leafCount: replyFlags.count, replyIndices: replyFlags.indices.filter { replyFlags[$0] })
    }

    package init(leafCount: Int, replyIndices: [Int], breakIndices: [Int] = []) {
        var segments: [Segment] = []
        var runStart = 0
        var replyCursor = 0
        var breakCursor = 0
        while replyCursor < replyIndices.count || breakCursor < breakIndices.count {
            let reply = replyCursor < replyIndices.count ? replyIndices[replyCursor] : leafCount
            let boundary = breakCursor < breakIndices.count ? breakIndices[breakCursor] : leafCount
            let index = min(reply, boundary)
            guard index < leafCount else { break }
            if runStart < index { segments.append(.group(runStart ..< index)) }
            runStart = index
            if boundary == index { breakCursor += 1 }
            if reply == index {
                segments.append(.reply(index))
                runStart = index + 1
                replyCursor += 1
            }
        }
        if runStart < leafCount { segments.append(.group(runStart ..< leafCount)) }
        self.segments = segments
    }
}

package enum AgentTranscriptProjectionBuilder {
    private static func anchorIsHidden(_ anchor: AgentTranscriptAnchor?, sourceIDs: Set<UUID>) -> Bool {
        switch anchor {
        case let .activity(_, _, id), let .conclusion(_, id): sourceIDs.contains(id)
        default: false
        }
    }

    package struct DisplayMaskResult {
        package let presentation: AgentTranscriptPresentationSnapshot
        package let archivedBlocks: [AgentTranscriptRenderBlock]
        package let blockVisits: Int
        package let rowVisits: Int
        package let anchorVisits: Int
        package var archiveBlockVisits = 0
        package var archiveRowVisits = 0

        package init(
            presentation: AgentTranscriptPresentationSnapshot,
            archivedBlocks: [AgentTranscriptRenderBlock],
            blockVisits: Int,
            rowVisits: Int,
            anchorVisits: Int,
            archiveBlockVisits: Int = 0,
            archiveRowVisits: Int = 0
        ) {
            self.presentation = presentation
            self.archivedBlocks = archivedBlocks
            self.blockVisits = blockVisits
            self.rowVisits = rowVisits
            self.anchorVisits = anchorVisits
            self.archiveBlockVisits = archiveBlockVisits
            self.archiveRowVisits = archiveRowVisits
        }
    }

    /// The existing transform's temporary identity/count contribution, retained only with the
    /// derived display cache. No independently maintained source index or history revision.
    package struct DisplayMaskRegion {
        package let blocks: [AgentTranscriptRenderBlock]
        package let removedRowIDs: Set<UUID>
        package let blockIDs: Set<String>
        package let originalTurnIDs: Set<UUID>
        package let retainedTurnIDs: Set<UUID>
        package let changed: Bool
        package let presentedRowCount: Int
        package let blockVisits: Int
        package let rowVisits: Int

        package init(
            blocks: [AgentTranscriptRenderBlock],
            removedRowIDs: Set<UUID>,
            blockIDs: Set<String>,
            originalTurnIDs: Set<UUID>,
            retainedTurnIDs: Set<UUID>,
            changed: Bool,
            presentedRowCount: Int,
            blockVisits: Int,
            rowVisits: Int
        ) {
            self.blocks = blocks
            self.removedRowIDs = removedRowIDs
            self.blockIDs = blockIDs
            self.originalTurnIDs = originalTurnIDs
            self.retainedTurnIDs = retainedTurnIDs
            self.changed = changed
            self.presentedRowCount = presentedRowCount
            self.blockVisits = blockVisits
            self.rowVisits = rowVisits
        }
    }

    package static func maskArchiveForLocalDisplay(
        _ archive: AgentArchivedTranscriptSnapshot, hiddenSourceIDs: Set<UUID>
    ) -> DisplayMaskRegion {
        maskDisplayRegion(archive.blocks, rowAnchorIndex: archive.rowAnchorIndex, hiddenSourceIDs: hiddenSourceIDs)
    }

    private static func maskDisplayRegion(
        _ blocks: [AgentTranscriptRenderBlock], rowAnchorIndex: [UUID: AgentTranscriptAnchor], hiddenSourceIDs: Set<UUID>
    ) -> DisplayMaskRegion {
        let context = AgentTranscriptProjectionBuildContext()
        var blockVisits = 0
        var rowVisits = 0
        var removedRowIDs = Set<UUID>()
        var mutations = 0
        var blockIDs = Set<String>()
        var originalTurnIDs = Set<UUID>()
        var retainedTurnIDs = Set<UUID>()
        var presentedRowCount = 0
        func hideRow(_ row: AgentChatItem) -> Bool {
            hiddenSourceIDs.contains(row.id) || anchorIsHidden(rowAnchorIndex[row.id], sourceIDs: hiddenSourceIDs)
        }
        func masked(_ blocks: [AgentTranscriptRenderBlock], topLevel: Bool = false) -> [AgentTranscriptRenderBlock] {
            let initialMutations = mutations
            let result = blocks.compactMap { block -> AgentTranscriptRenderBlock? in
                let before = mutations
                blockVisits += 1
                originalTurnIDs.insert(block.turnID)
                let rows = block.rows.filter { row in
                    rowVisits += 1
                    let hidden = hideRow(row) || (block.kind == .conclusion && anchorIsHidden(block.primaryAnchor, sourceIDs: hiddenSourceIDs))
                    if hidden {
                        mutations += 1
                        removedRowIDs.insert(row.id)
                    }
                    return !hidden
                }
                var grouped = block.groupedHistory
                var inputs = block.displaySummaryInputs
                if let history = grouped {
                    if !history.sections.isEmpty {
                        let childStart = mutations
                        let children = masked(history.sections.flatMap(\.childBlocks))
                        let childrenChanged = mutations != childStart
                        let priorInputCount = inputs.count
                        inputs = inputs.filter { input in
                            !input.rows.contains { row in
                                rowVisits += 1
                                return hiddenSourceIDs.contains(row.id)
                            }
                        }
                        let prefixChanged = inputs.count != priorInputCount
                        if prefixChanged {
                            mutations += 1
                        }
                        if childrenChanged || prefixChanged {
                            guard !children.isEmpty else { return nil }
                            let childInputs = children.map(displaySummaryInput)
                            grouped = .init(
                                summary: displaySummary(for: inputs + childInputs, preservingTools: history.summary, countedInputs: childInputs),
                                sections: childrenChanged
                                    ? groupedHistorySections(for: children, spanID: block.spanID ?? block.turnID, context: context)
                                    : history.sections
                            )
                        }
                    } else if !inputs.isEmpty {
                        var changed = false
                        inputs = inputs.compactMap { input in
                            let surviving = input.rows.filter { row in
                                rowVisits += 1
                                return !hiddenSourceIDs.contains(row.id)
                            }
                            let ids = input.activityIDs.filter { !hiddenSourceIDs.contains($0) }
                            changed = changed || surviving.count != input.rows.count || ids.count != input.activityIDs.count
                            guard !surviving.isEmpty || !ids.isEmpty else { return nil }
                            return .init(
                                blockID: input.blockID,
                                kind: input.kind,
                                primaryAnchor: input.primaryAnchor,
                                anchorActivityID: input.anchorActivityID.flatMap { hiddenSourceIDs.contains($0) ? nil : $0 } ?? ids.first,
                                activityIDs: ids,
                                rows: surviving
                            )
                        }
                        if changed {
                            mutations += 1
                        }
                        guard !inputs.isEmpty else { return nil }
                        if changed {
                            grouped = .init(summary: displaySummary(for: inputs, preservingTools: history.summary), sections: [])
                        }
                    }
                }
                let ids = block.activityIDs.filter { !hiddenSourceIDs.contains($0) }
                if ids.count != block.activityIDs.count {
                    mutations += 1
                }
                func retain(_ result: AgentTranscriptRenderBlock) -> AgentTranscriptRenderBlock {
                    retainedTurnIDs.insert(result.turnID)
                    if topLevel {
                        blockIDs.insert(result.id)
                        // presentedItemCount reads only the already visited block and rows.count.
                        presentedRowCount += presentedItemCount(for: result)
                    }
                    return result
                }
                guard mutations != before else { return retain(block) }
                if block.groupedHistory == nil, block.collapsedHistoryRange == nil, rows.isEmpty {
                    return nil
                }
                // A hidden first anchor cannot hide visible siblings. Prefer a surviving source row.
                let anchorID = block.anchorActivityID.flatMap { hiddenSourceIDs.contains($0) ? nil : $0 } ?? ids.first
                let primary = anchorIsHidden(block.primaryAnchor, sourceIDs: hiddenSourceIDs)
                    ? anchorID.flatMap { rowAnchorIndex[$0] } ?? rows.first.flatMap { rowAnchorIndex[$0.id] }
                    : block.primaryAnchor
                let summary = block.clusterSummary == nil ? nil : clusterSummary(for: rows, context: context)
                var result = AgentTranscriptRenderBlock(
                    id: block.id, kind: block.kind, turnID: block.turnID, spanID: block.spanID,
                    retentionTier: block.retentionTier, rows: rows, isArchived: block.isArchived,
                    primaryAnchor: primary, anchorActivityID: anchorID, activityIDs: ids,
                    clusterSummary: summary, groupedHistory: grouped, collapsedHistoryRange: block.collapsedHistoryRange,
                    defaultPresentation: block.defaultPresentation
                )
                result.displaySummaryInputs = inputs
                return retain(result)
            }
            return mutations == initialMutations ? blocks : result
        }
        let result = masked(blocks, topLevel: true)
        return .init(
            blocks: result, removedRowIDs: removedRowIDs, blockIDs: blockIDs,
            originalTurnIDs: originalTurnIDs, retainedTurnIDs: retainedTurnIDs, changed: mutations != 0,
            presentedRowCount: presentedRowCount, blockVisits: blockVisits, rowVisits: rowVisits
        )
    }

    /// Pure local-UI transform. Never installed in a canonical/session projection or used by Read.
    package static func maskForLocalDisplay(
        _ base: AgentTranscriptPresentationSnapshot,
        archivedBlocks: [AgentTranscriptRenderBlock],
        hiddenSourceIDs: Set<UUID>,
        reusableArchive: DisplayMaskRegion? = nil
    ) -> DisplayMaskResult {
        guard !hiddenSourceIDs.isEmpty else {
            return .init(presentation: base, archivedBlocks: archivedBlocks, blockVisits: 0, rowVisits: 0, anchorVisits: 0)
        }
        let visible = maskDisplayRegion(base.visibleBlocks, rowAnchorIndex: base.rowAnchorIndex, hiddenSourceIDs: hiddenSourceIDs)
        let working = maskDisplayRegion(base.workingBlocks, rowAnchorIndex: base.rowAnchorIndex, hiddenSourceIDs: hiddenSourceIDs)
        let archive = reusableArchive ?? maskDisplayRegion(archivedBlocks, rowAnchorIndex: base.rowAnchorIndex, hiddenSourceIDs: hiddenSourceIDs)
        let archiveBlocksVisited = reusableArchive == nil ? archive.blockVisits : 0
        let archiveRowsVisited = reusableArchive == nil ? archive.rowVisits : 0
        var rowVisits = visible.rowVisits + working.rowVisits + archiveRowsVisited
        var anchorVisits = 0
        func removed(_ id: UUID) -> Bool {
            hiddenSourceIDs.contains(id) || visible.removedRowIDs.contains(id)
                || working.removedRowIDs.contains(id) || archive.removedRowIDs.contains(id)
        }
        func rows(_ input: [AgentChatItem]) -> [AgentChatItem] {
            var changed = false
            let result = input.filter { row in
                rowVisits += 1
                let hide = removed(row.id) || anchorIsHidden(base.rowAnchorIndex[row.id], sourceIDs: hiddenSourceIDs)
                changed = changed || hide
                return !hide
            }
            return changed ? result : input
        }
        let visibleRows = rows(base.visibleRows)
        let workingRows = rows(base.workingRows)
        let blockVisits = visible.blockVisits + working.blockVisits + archiveBlocksVisited
        guard visible.changed || working.changed || archive.changed
            || visibleRows.count != base.visibleRows.count || workingRows.count != base.workingRows.count
        else {
            return .init(
                presentation: base, archivedBlocks: archive.blocks, blockVisits: blockVisits, rowVisits: rowVisits, anchorVisits: 0,
                archiveBlockVisits: archiveBlocksVisited, archiveRowVisits: archiveRowsVisited
            )
        }
        let rowAnchors = base.rowAnchorIndex.filter { id, anchor in
            anchorVisits += 1
            return !removed(id) && !anchorIsHidden(anchor, sourceIDs: hiddenSourceIDs)
        }
        let blockAnchors = base.anchorBlockIndex.filter { anchor, block in
            anchorVisits += 1
            // Reuse the archive's already-computed contribution: no archive-containing union/map.
            return (visible.blockIDs.contains(block) || working.blockIDs.contains(block) || archive.blockIDs.contains(block)) && !anchorIsHidden(anchor, sourceIDs: hiddenSourceIDs)
        }
        let old = base.metadata
        func retained(_ id: UUID?) -> UUID? {
            id.flatMap { removed($0) ? nil : $0 }
        }
        func lostTurn(_ target: UUID) -> Bool {
            let wasMaterialized = visible.originalTurnIDs.contains(target) || working.originalTurnIDs.contains(target) || archive.originalTurnIDs.contains(target)
            let survives = visible.retainedTurnIDs.contains(target) || working.retainedTurnIDs.contains(target) || archive.retainedTurnIDs.contains(target)
            return wasMaterialized && !survives
        }
        let metadata = AgentTranscriptPresentationMetadata(
            latestUserMessageID: retained(old.latestUserMessageID),
            latestTurnID: old.latestTurnID.flatMap { lostTurn($0) ? visible.blocks.last?.turnID : $0 },
            dynamicSummaryLockTargetTurnID: old.dynamicSummaryLockTargetTurnID.flatMap { lostTurn($0) ? nil : $0 },
            recentAssistantItemIDs: old.recentAssistantItemIDs.filter { !removed($0) },
            activeContextBuilderCallItemID: retained(old.activeContextBuilderCallItemID),
            activeContextBuilderResultItemID: retained(old.activeContextBuilderResultItemID), mostRecentEditItemID: retained(old.mostRecentEditItemID)
        )
        let presentation = AgentTranscriptPresentationSnapshot(
            tabID: base.tabID, revision: base.revision, visibleBlocks: visible.blocks, workingBlocks: working.blocks,
            visibleRows: visibleRows, workingRows: workingRows, rowAnchorIndex: rowAnchors, anchorBlockIndex: blockAnchors,
            archivedHistoryState: archive.changed
                ? .init(hasArchivedHistory: !archive.blocks.isEmpty, presentedRowCount: archive.presentedRowCount, blockCount: archive.blocks.count)
                : base.archivedHistoryState,
            isCompressedHistoryRevealed: base.isCompressedHistoryRevealed, isTranscriptWindowExpanded: base.isTranscriptWindowExpanded,
            isWindowCappedWhileActive: base.isWindowCappedWhileActive, bindingsHydrated: base.bindingsHydrated,
            hydratedPersistentBinding: base.hydratedPersistentBinding, hydratedBindingTransitionGeneration: base.hydratedBindingTransitionGeneration,
            performanceSnapshot: base.performanceSnapshot, metadata: metadata,
            rawToolResultPayloadRenderRevisionByItemID: base.rawToolResultPayloadRenderRevisionByItemID
        )
        return .init(
            presentation: presentation, archivedBlocks: archive.blocks, blockVisits: blockVisits, rowVisits: rowVisits, anchorVisits: anchorVisits,
            archiveBlockVisits: archiveBlocksVisited, archiveRowVisits: archiveRowsVisited
        )
    }

    private static func displaySummary(
        for inputs: [AgentTranscriptDisplaySummaryInput], preservingTools original: AgentTranscriptGroupedHistorySummary,
        countedInputs: [AgentTranscriptDisplaySummaryInput]? = nil
    ) -> AgentTranscriptGroupedHistorySummary {
        let rows = inputs.flatMap(\.rows)
        let narration = rows.last(where: { $0.hasAssistantBody })?.narration
            ?? (rows.contains(where: \.hasAssistantBody) ? nil : rows.last(where: { $0.kind == .thinking })?.narration)
        let toolSummary = original.toolSummary.map { tool in
            let value = AgentTranscriptClusterSummary(
                toolCount: tool.toolCount, toolNames: tool.toolNames, toolNameCounts: tool.toolNameCounts, toolGroups: tool.toolGroups,
                keyPaths: tool.keyPaths, containsRunningWork: tool.containsRunningWork, containsFailure: tool.containsFailure,
                containsWarning: tool.containsWarning, shortNarration: narration
            )
            return AgentTranscriptClusterSummary(
                toolCount: value.toolCount, toolNames: value.toolNames, toolNameCounts: value.toolNameCounts, toolGroups: value.toolGroups,
                keyPaths: value.keyPaths, containsRunningWork: value.containsRunningWork, containsFailure: value.containsFailure,
                containsWarning: value.containsWarning, shortNarration: narration,
                collapsedDisplay: AgentTranscriptSummaryTextFormatter.collapsedDisplay(for: value, fallbackCount: value.toolCount)
            )
        }
        // With zero tools the existing cluster builder still emits narration metadata for any rows.
        let narrationSummary = toolSummary ?? (rows.isEmpty ? nil : AgentTranscriptClusterSummary(
            toolCount: 0, toolNames: [], keyPaths: [], containsRunningWork: false, containsFailure: false,
            containsWarning: false, shortNarration: narration
        ))
        let countedRows = countedInputs?.flatMap(\.rows) ?? rows
        let summary = AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: original.hiddenToolCardCount,
            hiddenAssistantCount: countedRows.count(where: \.hasAssistantBody),
            hiddenProgressCount: countedRows.count(where: { $0.kind == .thinking }),
            hiddenNoteCount: countedRows.count(where: { $0.kind == .system || $0.kind == .error }),
            toolSummary: narrationSummary
        )
        return .init(
            hiddenToolCardCount: summary.hiddenToolCardCount,
            hiddenAssistantCount: summary.hiddenAssistantCount,
            hiddenProgressCount: summary.hiddenProgressCount,
            hiddenNoteCount: summary.hiddenNoteCount,
            toolSummary: summary.toolSummary,
            collapsedDisplay: AgentTranscriptSummaryTextFormatter.collapsedDisplay(summary: summary)
        )
    }

    private static func debugRowSummary(_ item: AgentChatItem) -> String {
        let label = item.toolName ?? item.kind.rawValue
        return "\(item.sequenceIndex):\(item.kind.rawValue):\(label):stream=\(item.isStreaming)"
    }

    private static func debugBlockSummary(_ block: AgentTranscriptRenderBlock) -> String {
        let rowSummary = block.rows.map { "\($0.sequenceIndex):\($0.kind.rawValue)" }.joined(separator: ",")
        return "\(block.kind.rawValue){\(rowSummary)}"
    }

    private struct ReusableProjectionPrefix {
        let turnCount: Int
        let workingBlocks: [AgentTranscriptRenderBlock]
        let archivedBlocks: [AgentTranscriptRenderBlock]
        let workingRows: [AgentChatItem]
        let archivedRows: [AgentChatItem]
        let rowAnchorIndex: [UUID: AgentTranscriptAnchor]
        let anchorBlockIndex: [AgentTranscriptAnchor: String]
    }

    private struct GroupedHistoryCollapsePlan {
        let contentBlocks: [AgentTranscriptRenderBlock]
        let conclusionBlocks: [AgentTranscriptRenderBlock]
        let collapsedPrefix: [AgentTranscriptRenderBlock]
        let groupedPrefix: [AgentTranscriptRenderBlock]
        let detailedSuffix: [AgentTranscriptRenderBlock]
        let bufferedLeadingAssistant: AgentTranscriptRenderBlock?
        let collapseDigest: String
    }

    private struct AppendedProjectionState {
        let workingBlocks: [AgentTranscriptRenderBlock]
        let archivedBlocks: [AgentTranscriptRenderBlock]
        let workingRows: [AgentChatItem]
        let archivedRows: [AgentChatItem]
        let rowAnchorIndex: [UUID: AgentTranscriptAnchor]
        let anchorBlockIndex: [AgentTranscriptAnchor: String]
    }

    /// Refreshes completed full-turn grouped-history summary caches.
    /// Also intentionally tightens `frozenDetailedToolTailLimit` when an eligible completed
    /// full turn emits grouped history under the current newest-first allocation. Callers
    /// must use the returned transcript; this method is not cache-only.
    package static func refreshCompletedFullTurnGroupedHistoryCaches(
        in transcript: AgentTranscript,
        reusablePrefixTurnCount: Int? = nil,
        onSummaryRebuild: ((UUID) -> Void)? = nil
    ) -> AgentTranscript {
        var updatedTranscript = transcript
        let context = AgentTranscriptProjectionBuildContext()
        let firstTurnIndex = min(max(0, reusablePrefixTurnCount ?? 0), updatedTranscript.turns.count)
        let detailedToolTailLimits = detailedToolTailLimits(for: updatedTranscript)
        for turnIndex in updatedTranscript.turns.indices {
            let turn = updatedTranscript.turns[turnIndex]
            let detailedToolTailLimit = detailedToolTailLimits[turn.id] ?? 0
            if turnIndex < firstTurnIndex,
               canReuseGroupedHistoryState(
                   for: turn,
                   detailedToolTailLimit: detailedToolTailLimit
               )
            {
                continue
            }
            let isEligible = turn.retentionTier == .full
                && turn.isCompleted
                && !turn.responseSpans.contains(where: { $0.lifecycle == .open })
            guard isEligible else {
                for spanIndex in updatedTranscript.turns[turnIndex].responseSpans.indices {
                    updatedTranscript.turns[turnIndex].responseSpans[spanIndex].fullRenderGroupedHistoryCache = nil
                }
                continue
            }
            var didCollapseTurn = false
            var emittedConclusionActivityIDs = Set<UUID>()
            for spanIndex in updatedTranscript.turns[turnIndex].responseSpans.indices {
                let span = updatedTranscript.turns[turnIndex].responseSpans[spanIndex]
                let leafBlocks = fullSpanLeafBlocks(
                    for: span,
                    in: turn,
                    archived: false,
                    context: context,
                    emittedConclusionActivityIDs: &emittedConclusionActivityIDs
                )
                guard let plan = groupedHistoryCollapsePlan(
                    in: leafBlocks,
                    spanID: span.id,
                    detailedToolTailLimit: detailedToolTailLimit
                ) else {
                    updatedTranscript.turns[turnIndex].responseSpans[spanIndex].fullRenderGroupedHistoryCache = nil
                    continue
                }
                didCollapseTurn = true
                if let cache = span.fullRenderGroupedHistoryCache,
                   cache.detailedToolTailLimit == detailedToolTailLimit,
                   cache.collapseDigest == plan.collapseDigest,
                   cache.activityRevision == span.activityRevision
                {
                    continue
                }
                onSummaryRebuild?(turn.id)
                let summary = groupedHistorySummary(
                    for: plan.groupedPrefix,
                    summarySourceBlocks: plan.collapsedPrefix,
                    context: context
                )
                updatedTranscript.turns[turnIndex].responseSpans[spanIndex].fullRenderGroupedHistoryCache = .init(
                    detailedToolTailLimit: detailedToolTailLimit,
                    collapseDigest: plan.collapseDigest,
                    activityRevision: span.activityRevision,
                    summary: summary
                )
            }
            if didCollapseTurn {
                let frozenLimit = normalizedFrozenDetailedToolTailLimit(for: updatedTranscript.turns[turnIndex])
                if frozenLimit == nil || detailedToolTailLimit < (frozenLimit ?? Int.max) {
                    updatedTranscript.turns[turnIndex].frozenDetailedToolTailLimit = detailedToolTailLimit
                }
            }
        }
        return updatedTranscript
    }

    private static func canReuseGroupedHistoryState(
        for turn: AgentTranscriptTurn,
        detailedToolTailLimit: Int
    ) -> Bool {
        let isEligible = turn.retentionTier == .full
            && turn.isCompleted
            && !turn.responseSpans.contains(where: { $0.lifecycle == .open })
        guard isEligible else {
            return turn.responseSpans.allSatisfy { $0.fullRenderGroupedHistoryCache == nil }
        }
        if let frozenLimit = normalizedFrozenDetailedToolTailLimit(for: turn) {
            guard frozenLimit == detailedToolTailLimit else { return false }
            return turn.responseSpans.allSatisfy { span in
                (
                    span.fullRenderGroupedHistoryCache?.detailedToolTailLimit == detailedToolTailLimit
                        && span.fullRenderGroupedHistoryCache?.activityRevision == span.activityRevision
                )
                    || span.fullRenderGroupedHistoryCache == nil
            }
        }
        return standaloneToolBlockCount(for: turn) <= detailedToolTailLimit
            && turn.responseSpans.allSatisfy { $0.fullRenderGroupedHistoryCache == nil }
    }

    package static func build(
        from transcript: AgentTranscript,
        protection: AgentTranscriptProjectionProtection = .none,
        context: AgentToolResultProcessingContext? = nil,
        excludingQuiet: Bool = false
    ) -> AgentTranscriptProjection {
        buildWithCaches(
            from: transcript,
            protection: protection,
            turnCaches: [:],
            context: context,
            excludingQuiet: excludingQuiet
        ).projection
    }

    package static func buildWithCaches(
        from transcript: AgentTranscript,
        protection: AgentTranscriptProjectionProtection = .none,
        turnCaches: [UUID: AgentTranscriptTurnProjectionCache],
        context: AgentToolResultProcessingContext? = nil,
        excludingQuiet: Bool = false,
        replyPresentation: Bool = false,
        onReplyClassification: ((UUID) -> Void)? = nil
    ) -> AgentTranscriptProjectionBuildResult {
        buildProjection(
            from: transcript,
            protection: protection,
            reusablePrefix: nil,
            turnCaches: turnCaches,
            processingContext: context,
            excludingQuiet: excludingQuiet,
            replyPresentation: replyPresentation,
            onReplyClassification: onReplyClassification
        )
    }

    package static func buildReusingFrozenPrefix(
        from transcript: AgentTranscript,
        previousTranscript: AgentTranscript,
        previousProjection: AgentTranscriptProjection,
        previousProtection: AgentTranscriptProjectionProtection,
        previousExcludingQuiet: Bool = false,
        previousReplyPresentation: Bool = false,
        protection: AgentTranscriptProjectionProtection = .none,
        reusableFrozenPrefixTurnCount: Int,
        turnCaches: [UUID: AgentTranscriptTurnProjectionCache] = [:],
        context: AgentToolResultProcessingContext? = nil,
        excludingQuiet: Bool = false,
        replyPresentation: Bool = false
    ) -> AgentTranscriptProjectionBuildResult? {
        guard reusableFrozenPrefixTurnCount > 0,
              protection == previousProtection,
              excludingQuiet == previousExcludingQuiet,
              replyPresentation == previousReplyPresentation,
              AgentTranscriptIO.validatedReusableFrozenPrefixTurnCount(in: transcript) == reusableFrozenPrefixTurnCount,
              previousTranscript.turns.count >= reusableFrozenPrefixTurnCount,
              transcript.turns.count > reusableFrozenPrefixTurnCount,
              previousTranscript.turns.prefix(reusableFrozenPrefixTurnCount).elementsEqual(
                  transcript.turns.prefix(reusableFrozenPrefixTurnCount)
              )
        else {
            return nil
        }
        let prefixTurnIDs = Set(transcript.turns.prefix(reusableFrozenPrefixTurnCount).map(\.id))
        let reusablePrefix = reusableProjectionPrefix(
            from: previousProjection,
            turnIDs: prefixTurnIDs,
            turnCount: reusableFrozenPrefixTurnCount
        )
        return buildProjection(
            from: transcript,
            protection: protection,
            reusablePrefix: reusablePrefix,
            // Historical-mode cache tokens predate presentation revision fields;
            // retain its previous suffix-rebuild behavior rather than reusing them.
            turnCaches: replyPresentation ? turnCaches : [:],
            processingContext: context,
            excludingQuiet: excludingQuiet,
            replyPresentation: replyPresentation
        )
    }

    private static func buildProjection(
        from transcript: AgentTranscript,
        protection: AgentTranscriptProjectionProtection,
        reusablePrefix: ReusableProjectionPrefix?,
        turnCaches: [UUID: AgentTranscriptTurnProjectionCache],
        processingContext: AgentToolResultProcessingContext? = nil,
        excludingQuiet: Bool = false,
        replyPresentation: Bool = false,
        onReplyClassification: ((UUID) -> Void)? = nil
    ) -> AgentTranscriptProjectionBuildResult {
        #if DEBUG
            let startedAt = Date.timeIntervalSinceReferenceDate
        #endif
        let context = AgentTranscriptProjectionBuildContext(processingContext: processingContext ?? AgentToolResultProcessingContext(), excludingQuiet: excludingQuiet, replyPresentation: replyPresentation)
        let detailedToolTailLimits = detailedToolTailLimits(for: transcript, excludingQuiet: excludingQuiet)
        var workingBlocks: [AgentTranscriptRenderBlock] = reusablePrefix?.workingBlocks ?? []
        var archivedBlocks: [AgentTranscriptRenderBlock] = reusablePrefix?.archivedBlocks ?? []
        var workingRows: [AgentChatItem] = reusablePrefix?.workingRows ?? []
        var archivedRows: [AgentChatItem] = reusablePrefix?.archivedRows ?? []
        var rowAnchorIndex: [UUID: AgentTranscriptAnchor] = reusablePrefix?.rowAnchorIndex ?? [:]
        var anchorBlockIndex: [AgentTranscriptAnchor: String] = reusablePrefix?.anchorBlockIndex ?? [:]
        let transcriptTurnIDs = Set(transcript.turns.map(\.id))
        let protectedTurnID = protection.protectedTurnID
        var updatedTurnCaches = turnCaches.filter { transcriptTurnIDs.contains($0.key) }
        var cacheHitCount = 0

        for canonicalTurn in transcript.turns.dropFirst(reusablePrefix?.turnCount ?? 0) {
            let turn = excludingQuiet ? AgentTranscriptIO.quietLocalProjectionTurn(canonicalTurn) : canonicalTurn
            if let cachedProjection = cachedProjection(
                for: turn,
                protectedTurnID: protectedTurnID,
                turnCaches: updatedTurnCaches,
                excludingQuiet: excludingQuiet,
                replyPresentation: replyPresentation,
                effectiveTailLimit: detailedToolTailLimits[turn.id] ?? 0
            ) {
                appendCachedProjectionState(
                    cachedProjection,
                    workingBlocks: &workingBlocks,
                    archivedBlocks: &archivedBlocks,
                    workingRows: &workingRows,
                    archivedRows: &archivedRows,
                    rowAnchorIndex: &rowAnchorIndex,
                    anchorBlockIndex: &anchorBlockIndex
                )
                cacheHitCount += 1
                continue
            }

            let appendedState = appendProjectionState(
                for: turn,
                detailedToolTailLimit: detailedToolTailLimits[turn.id] ?? 0,
                context: context,
                replyPresentation: replyPresentation,
                onReplyClassification: onReplyClassification,
                workingBlocks: &workingBlocks,
                archivedBlocks: &archivedBlocks,
                workingRows: &workingRows,
                archivedRows: &archivedRows,
                rowAnchorIndex: &rowAnchorIndex,
                anchorBlockIndex: &anchorBlockIndex
            )
            if turn.isCompleted, turn.id != protectedTurnID {
                updatedTurnCaches[turn.id] = projectionCache(
                    for: turn,
                    token: validationToken(for: turn, excludingQuiet: excludingQuiet, replyPresentation: replyPresentation, effectiveTailLimit: detailedToolTailLimits[turn.id] ?? 0),
                    workingBlocks: appendedState.workingBlocks,
                    archivedBlocks: appendedState.archivedBlocks,
                    workingRows: appendedState.workingRows,
                    archivedRows: appendedState.archivedRows,
                    rowAnchorIndex: appendedState.rowAnchorIndex,
                    anchorBlockIndex: appendedState.anchorBlockIndex
                )
            } else if !turn.isCompleted {
                updatedTurnCaches.removeValue(forKey: turn.id)
            }
        }

        workingRows.sort { lhs, rhs in lhs.sequenceIndex < rhs.sequenceIndex }
        archivedRows.sort { lhs, rhs in lhs.sequenceIndex < rhs.sequenceIndex }
        let projection = AgentTranscriptProjection(
            workingBlocks: workingBlocks,
            archivedBlocks: archivedBlocks,
            workingRows: workingRows,
            archivedRows: archivedRows,
            rowAnchorIndex: rowAnchorIndex,
            anchorBlockIndex: anchorBlockIndex,
            workingUnitCount: workingBlocks.count
        )
        #if DEBUG
            let workingRowTail = Array(workingRows.suffix(8)).map(debugRowSummary).joined(separator: ", ")
            let workingBlockTail = Array(workingBlocks.suffix(8)).map(debugBlockSummary).joined(separator: " | ")
            if UserDefaults.standard.bool(forKey: "enableCodexDebugLogging") {
                print(
                    "[AgentTranscriptProjection] build turns=\(transcript.turns.count) workingRows=\(workingRows.count) workingBlocks=\(workingBlocks.count) reusedPrefixTurns=\(reusablePrefix?.turnCount ?? 0) cacheHits=\(cacheHitCount) workingRowTail=[\(workingRowTail)] workingBlockTail=[\(workingBlockTail)]"
                )
            }
            if AgentTranscriptDebugInstrumentation.isEnabled {
                AgentTranscriptDebugInstrumentation.emitProjectionBuild(.init(
                    turnCount: transcript.turns.count,
                    reusedPrefixTurnCount: reusablePrefix?.turnCount ?? 0,
                    cacheHitCount: cacheHitCount,
                    workingBlockCount: workingBlocks.count,
                    archivedBlockCount: archivedBlocks.count,
                    workingRowCount: workingRows.count,
                    archivedRowCount: archivedRows.count,
                    workingUnitCount: projection.workingUnitCount,
                    durationMS: AgentTranscriptDebugInstrumentation.durationMS(since: startedAt)
                ))
            }
        #endif
        return AgentTranscriptProjectionBuildResult(
            projection: projection,
            updatedTurnCaches: updatedTurnCaches
        )
    }

    package static func updatedTurnCaches(
        for transcript: AgentTranscript,
        projection: AgentTranscriptProjection,
        protection: AgentTranscriptProjectionProtection = .none,
        existingTurnCaches: [UUID: AgentTranscriptTurnProjectionCache] = [:],
        excludingQuiet: Bool = false,
        replyPresentation: Bool = false
    ) -> [UUID: AgentTranscriptTurnProjectionCache] {
        let transcriptTurnIDs = Set(transcript.turns.map(\.id))
        let protectedTurnID = protection.protectedTurnID
        let tailLimits = detailedToolTailLimits(for: transcript, excludingQuiet: excludingQuiet)
        var updatedTurnCaches = existingTurnCaches.filter { transcriptTurnIDs.contains($0.key) }
        // Group the whole-projection collections once; per-turn filters would make this O(turns × blocks).
        let workingBlocksByTurn = Dictionary(grouping: projection.workingBlocks, by: \.turnID)
        let archivedBlocksByTurn = Dictionary(grouping: projection.archivedBlocks, by: \.turnID)
        var rowAnchorsByTurn: [UUID: [UUID: AgentTranscriptAnchor]] = [:]
        for (rowID, anchor) in projection.rowAnchorIndex {
            rowAnchorsByTurn[turnID(for: anchor), default: [:]][rowID] = anchor
        }
        var anchorBlocksByTurn: [UUID: [AgentTranscriptAnchor: String]] = [:]
        for (anchor, blockID) in projection.anchorBlockIndex {
            anchorBlocksByTurn[turnID(for: anchor), default: [:]][anchor] = blockID
        }
        for turn in transcript.turns {
            guard turn.isCompleted else {
                updatedTurnCaches.removeValue(forKey: turn.id)
                continue
            }
            guard turn.id != protectedTurnID else { continue }
            let turnWorkingBlocks = workingBlocksByTurn[turn.id] ?? []
            let turnArchivedBlocks = archivedBlocksByTurn[turn.id] ?? []
            updatedTurnCaches[turn.id] = projectionCache(
                for: turn,
                token: validationToken(for: turn, excludingQuiet: excludingQuiet, replyPresentation: replyPresentation, effectiveTailLimit: tailLimits[turn.id] ?? 0),
                workingBlocks: turnWorkingBlocks,
                archivedBlocks: turnArchivedBlocks,
                workingRows: projectionRows(for: turnWorkingBlocks),
                archivedRows: projectionRows(for: turnArchivedBlocks),
                rowAnchorIndex: rowAnchorsByTurn[turn.id] ?? [:],
                anchorBlockIndex: anchorBlocksByTurn[turn.id] ?? [:]
            )
        }
        return updatedTurnCaches
    }

    package static func rows(for turn: AgentTranscriptTurn, archived: Bool, isLatestTurn: Bool = true) -> [AgentChatItem] {
        if turn.retentionTier != .full {
            return compactedRows(for: turn)
        }
        let context = AgentTranscriptProjectionBuildContext()
        return blocks(
            for: turn,
            archived: archived,
            isLatestTurn: isLatestTurn,
            context: context
        ).flatMap(projectionRows(for:))
    }

    package static func estimatedWorkingUnitCount(for transcript: AgentTranscript) -> Int {
        let detailedToolTailLimits = detailedToolTailLimits(for: transcript)
        return transcript.turns.reduce(into: 0) { partial, turn in
            guard turn.retentionTier != .archived else { return }
            partial += estimatedBlockCount(
                for: turn,
                detailedToolTailLimit: detailedToolTailLimits[turn.id] ?? 0
            )
        }
    }

    fileprivate static func estimatedSummaryWorkingUnitContribution(for turn: AgentTranscriptTurn) -> Int {
        guard turn.retentionTier == .summary else { return 0 }
        // Must remain exactly equivalent to `estimatedBlockCount`'s `.summary` contribution:
        // summary archival subtracts this value locally instead of rebuilding full pressure.
        return compactTierCount(for: turn, countingRows: false)
    }

    package static func projectionCounts(for transcript: AgentTranscript) -> AgentTranscriptProjectionCounts {
        let detailedToolTailLimits = detailedToolTailLimits(for: transcript)
        var workingVisibleRowCount = 0
        var archivedVisibleRowCount = 0
        for turn in transcript.turns {
            let visibleRowCount: Int = switch turn.retentionTier {
            case .full:
                fullTurnVisibleRowCount(
                    for: turn,
                    detailedToolTailLimit: detailedToolTailLimits[turn.id] ?? 0
                )
            case .condensed, .summary:
                compactTierCount(for: turn, countingRows: true)
            case .archived:
                compactedVisibleRowCount(for: turn)
            }
            if turn.retentionTier == .archived {
                archivedVisibleRowCount += visibleRowCount
            } else {
                workingVisibleRowCount += visibleRowCount
            }
        }
        return .init(
            canonicalVisibleRowCount: workingVisibleRowCount + archivedVisibleRowCount,
            defaultPresentedRowCount: workingVisibleRowCount
        )
    }

    package static func projectionCounts(for projection: AgentTranscriptProjection) -> AgentTranscriptProjectionCounts {
        .init(
            canonicalVisibleRowCount: presentedItemCount(for: projection.workingBlocks)
                + presentedItemCount(for: projection.archivedBlocks),
            defaultPresentedRowCount: presentedItemCount(for: projection.workingBlocks)
        )
    }

    package static func workingProjection(from fullProjection: AgentTranscriptProjection) -> AgentTranscriptProjection {
        let workingRowIDs = Set(fullProjection.workingRows.map(\.id))
        let workingBlockIDs = Set(fullProjection.workingBlocks.map(\.id))
        return .init(
            workingBlocks: fullProjection.workingBlocks,
            workingRows: fullProjection.workingRows,
            rowAnchorIndex: filteredRowAnchorIndex(
                fullProjection.rowAnchorIndex,
                retaining: workingRowIDs
            ),
            anchorBlockIndex: filteredAnchorBlockIndex(
                fullProjection.anchorBlockIndex,
                retaining: workingBlockIDs
            ),
            workingUnitCount: fullProjection.workingUnitCount
        )
    }

    package static func tailWindowedProjection(
        from projection: AgentTranscriptProjection,
        transcript: AgentTranscript,
        isExpanded: Bool,
        tailTurnLimit: Int = 40
    ) -> AgentTranscriptProjection {
        guard !isExpanded, tailTurnLimit > 0 else { return projection }
        let nonArchivedTurns = transcript.turns.filter { $0.retentionTier != .archived }
        guard nonArchivedTurns.count > tailTurnLimit else { return projection }

        let tailTurnIDs = Set(nonArchivedTurns.suffix(tailTurnLimit).map(\.id))
        let hiddenTurnIDs = Set(nonArchivedTurns.compactMap { turn -> UUID? in
            guard turn.isCompleted, !tailTurnIDs.contains(turn.id) else { return nil }
            return turn.id
        })
        guard !hiddenTurnIDs.isEmpty else { return projection }

        let hiddenBlocks = projection.workingBlocks.filter { hiddenTurnIDs.contains($0.turnID) }
        guard let firstHiddenBlock = hiddenBlocks.first else { return projection }
        let hiddenBlockIDs = Set(hiddenBlocks.map(\.id))
        let collapsedBlockID = "collapsed-range:\(firstHiddenBlock.turnID.uuidString)"
        let collapsedBlock = AgentTranscriptRenderBlock(
            id: collapsedBlockID,
            kind: .collapsedHistoryRange,
            turnID: firstHiddenBlock.turnID,
            retentionTier: firstHiddenBlock.retentionTier,
            rows: [],
            isArchived: false,
            primaryAnchor: firstHiddenBlock.primaryAnchor ?? .request(turnID: firstHiddenBlock.turnID),
            collapsedHistoryRange: .init(hiddenTurnCount: hiddenTurnIDs.count),
            defaultPresentation: .collapsed
        )

        var didInsertCollapsedBlock = false
        var windowedBlocks: [AgentTranscriptRenderBlock] = []
        windowedBlocks.reserveCapacity(projection.workingBlocks.count - hiddenBlocks.count + 1)
        for block in projection.workingBlocks {
            if hiddenBlockIDs.contains(block.id) {
                if !didInsertCollapsedBlock {
                    windowedBlocks.append(collapsedBlock)
                    didInsertCollapsedBlock = true
                }
                continue
            }
            windowedBlocks.append(block)
        }

        let visibleRowIDs = Set(windowedBlocks.flatMap(projectionRows(for:)).map(\.id))
        var anchorBlockIndex = projection.anchorBlockIndex
        for (anchor, blockID) in projection.anchorBlockIndex where hiddenBlockIDs.contains(blockID) {
            anchorBlockIndex[anchor] = collapsedBlockID
        }
        let visibleBlockIDs = Set(windowedBlocks.map(\.id)).union(projection.archivedBlocks.map(\.id))
        anchorBlockIndex = anchorBlockIndex.filter { visibleBlockIDs.contains($0.value) }

        return .init(
            workingBlocks: windowedBlocks,
            archivedBlocks: projection.archivedBlocks,
            workingRows: projection.workingRows.filter { visibleRowIDs.contains($0.id) },
            archivedRows: projection.archivedRows,
            rowAnchorIndex: projection.rowAnchorIndex,
            anchorBlockIndex: anchorBlockIndex,
            workingUnitCount: windowedBlocks.count
        )
    }

    package static func archivedSnapshot(from fullProjection: AgentTranscriptProjection) -> AgentArchivedTranscriptSnapshot {
        let archivedRowIDs = Set(fullProjection.archivedRows.map(\.id))
        let archivedBlockIDs = Set(fullProjection.archivedBlocks.map(\.id))
        return .init(
            blocks: fullProjection.archivedBlocks,
            rows: fullProjection.archivedRows,
            rowAnchorIndex: filteredRowAnchorIndex(
                fullProjection.rowAnchorIndex,
                retaining: archivedRowIDs
            ),
            anchorBlockIndex: filteredAnchorBlockIndex(
                fullProjection.anchorBlockIndex,
                retaining: archivedBlockIDs
            ),
            compressedItems: fullProjection.archivedRows.map { .single($0) },
            presentedRowCount: presentedItemCount(for: fullProjection.archivedBlocks),
            blockCount: fullProjection.archivedBlocks.count
        )
    }

    package static func projectedVisibleRowCount(for transcript: AgentTranscript) -> Int {
        projectionCounts(for: transcript).canonicalVisibleRowCount
    }

    package static func visibleToolResultRowIDs(in projection: AgentTranscriptProjection) -> Set<UUID> {
        var ids = Set<UUID>()
        ids.reserveCapacity(projection.workingRows.count + projection.archivedRows.count)
        for block in projection.workingBlocks {
            for row in block.rows where row.kind == .toolResult {
                ids.insert(row.id)
            }
        }
        for block in projection.archivedBlocks {
            for row in block.rows where row.kind == .toolResult {
                ids.insert(row.id)
            }
        }
        return ids
    }

    package static func blocks(for transcript: AgentTranscript) -> [AgentTranscriptRenderBlock] {
        let context = AgentTranscriptProjectionBuildContext()
        let detailedToolTailLimits = detailedToolTailLimits(for: transcript)
        return transcript.turns.flatMap { turn in
            let archived = turn.retentionTier == .archived
            return blocksForTurn(
                turn,
                archived: archived,
                detailedToolTailLimit: detailedToolTailLimits[turn.id] ?? 0,
                context: context,
                protectDetachedFocus: false
            )
        }
    }

    private static func projectionRows(for block: AgentTranscriptRenderBlock) -> [AgentChatItem] {
        switch block.kind {
        case .groupedHistory:
            []
        case .request, .activityCluster, .standaloneAssistant, .standaloneTool, .standaloneNote, .middleSummary, .conclusion:
            block.rows
        case .collapsedHistoryRange:
            []
        }
    }

    private static func projectionRows(for blocks: [AgentTranscriptRenderBlock]) -> [AgentChatItem] {
        blocks.flatMap(projectionRows(for:))
    }

    private static func reusableProjectionPrefix(
        from projection: AgentTranscriptProjection,
        turnIDs: Set<UUID>,
        turnCount: Int
    ) -> ReusableProjectionPrefix {
        let workingBlocks = projection.workingBlocks.filter { turnIDs.contains($0.turnID) }
        let archivedBlocks = projection.archivedBlocks.filter { turnIDs.contains($0.turnID) }
        let reusableWorkingRowIDs = Set(workingBlocks.flatMap(projectionRows(for:)).map(\.id))
        let reusableArchivedRowIDs = Set(archivedBlocks.flatMap(projectionRows(for:)).map(\.id))
        let rowAnchorIndex = projection.rowAnchorIndex.filter { turnIDs.contains(turnID(for: $0.value)) }
        return ReusableProjectionPrefix(
            turnCount: turnCount,
            workingBlocks: workingBlocks,
            archivedBlocks: archivedBlocks,
            workingRows: projection.workingRows.filter { reusableWorkingRowIDs.contains($0.id) },
            archivedRows: projection.archivedRows.filter { reusableArchivedRowIDs.contains($0.id) },
            rowAnchorIndex: rowAnchorIndex,
            anchorBlockIndex: projection.anchorBlockIndex.filter { turnIDs.contains(turnID(for: $0.key)) }
        )
    }

    private static func appendProjectionState(
        for turn: AgentTranscriptTurn,
        detailedToolTailLimit: Int,
        context: AgentTranscriptProjectionBuildContext,
        replyPresentation: Bool,
        onReplyClassification: ((UUID) -> Void)?,
        workingBlocks: inout [AgentTranscriptRenderBlock],
        archivedBlocks: inout [AgentTranscriptRenderBlock],
        workingRows: inout [AgentChatItem],
        archivedRows: inout [AgentChatItem],
        rowAnchorIndex: inout [UUID: AgentTranscriptAnchor],
        anchorBlockIndex: inout [AgentTranscriptAnchor: String]
    ) -> AppendedProjectionState {
        let archived = turn.retentionTier == .archived
        if replyPresentation, !archived {
            onReplyClassification?(turn.id)
        }
        let blocks = blocksForTurn(
            turn,
            archived: archived,
            detailedToolTailLimit: detailedToolTailLimit,
            context: context,
            protectDetachedFocus: false
        )
        var appendedWorkingBlocks: [AgentTranscriptRenderBlock] = []
        var appendedArchivedBlocks: [AgentTranscriptRenderBlock] = []
        var appendedWorkingRows: [AgentChatItem] = []
        var appendedArchivedRows: [AgentChatItem] = []
        for block in blocks {
            let projectedRows = projectionRows(for: block)
            if archived {
                archivedBlocks.append(block)
                archivedRows.append(contentsOf: projectedRows)
                appendedArchivedBlocks.append(block)
                appendedArchivedRows.append(contentsOf: projectedRows)
            } else {
                workingBlocks.append(block)
                workingRows.append(contentsOf: projectedRows)
                appendedWorkingBlocks.append(block)
                appendedWorkingRows.append(contentsOf: projectedRows)
            }
        }

        var appendedRowAnchorIndex: [UUID: AgentTranscriptAnchor] = [:]
        registerAnchors(for: turn, blocks: blocks, into: &appendedRowAnchorIndex)
        rowAnchorIndex.merge(appendedRowAnchorIndex) { _, new in new }

        var appendedAnchorBlockIndex: [AgentTranscriptAnchor: String] = [:]
        registerBlockAnchors(for: turn, blocks: blocks, replyPresentation: replyPresentation, into: &appendedAnchorBlockIndex)
        anchorBlockIndex.merge(appendedAnchorBlockIndex) { _, new in new }

        return AppendedProjectionState(
            workingBlocks: appendedWorkingBlocks,
            archivedBlocks: appendedArchivedBlocks,
            workingRows: appendedWorkingRows,
            archivedRows: appendedArchivedRows,
            rowAnchorIndex: appendedRowAnchorIndex,
            anchorBlockIndex: appendedAnchorBlockIndex
        )
    }

    package static func validationToken(for turn: AgentTranscriptTurn, excludingQuiet: Bool = false, replyPresentation: Bool = false, effectiveTailLimit: Int? = nil) -> AgentTranscriptTurnProjectionCache.ValidationToken {
        let turn = excludingQuiet ? AgentTranscriptIO.quietLocalProjectionTurn(turn) : turn
        return .init(
            turnID: turn.id,
            request: turn.request,
            retentionTier: turn.retentionTier,
            isCompleted: turn.isCompleted,
            responseSpanCount: turn.responseSpans.count,
            activityCount: turn.responseSpans.reduce(0) { $0 + $1.activities.count },
            conclusionActivityID: turn.conclusionActivityID,
            frozenDetailedToolTailLimit: turn.frozenDetailedToolTailLimit,
            quietLocal: turn.quietLocal,
            excludingQuiet: excludingQuiet,
            replyPresentation: replyPresentation,
            activityRevisions: replyPresentation ? turn.responseSpans.map(\.activityRevision) : [],
            effectiveTailLimit: replyPresentation ? effectiveTailLimit : nil,
            presentationSummary: replyPresentation ? turn.summary : nil,
            presentationCompletedAt: replyPresentation ? turn.completedAt : nil,
            presentationLastActivityAt: replyPresentation ? turn.lastActivityAt : nil,
            presentationStartedAt: replyPresentation ? turn.startedAt : nil,
            presentationSpanSummaries: replyPresentation ? turn.responseSpans.map { span in
                excludingQuiet && turn.quietLocal != nil ? span.quietLocal?.collapsedSummary : span.collapsedSummary
            } : []
        )
    }

    private static func cachedProjection(
        for turn: AgentTranscriptTurn,
        protectedTurnID: UUID?,
        turnCaches: [UUID: AgentTranscriptTurnProjectionCache],
        excludingQuiet: Bool = false,
        replyPresentation: Bool = false,
        effectiveTailLimit: Int? = nil
    ) -> AgentTranscriptTurnProjectionCache? {
        guard turn.isCompleted,
              turn.id != protectedTurnID,
              let cachedProjection = turnCaches[turn.id],
              cachedProjection.token == validationToken(for: turn, excludingQuiet: excludingQuiet, replyPresentation: replyPresentation, effectiveTailLimit: effectiveTailLimit)
        else {
            return nil
        }
        return cachedProjection
    }

    private static func appendCachedProjectionState(
        _ cachedProjection: AgentTranscriptTurnProjectionCache,
        workingBlocks: inout [AgentTranscriptRenderBlock],
        archivedBlocks: inout [AgentTranscriptRenderBlock],
        workingRows: inout [AgentChatItem],
        archivedRows: inout [AgentChatItem],
        rowAnchorIndex: inout [UUID: AgentTranscriptAnchor],
        anchorBlockIndex: inout [AgentTranscriptAnchor: String]
    ) {
        workingBlocks.append(contentsOf: cachedProjection.workingBlocks)
        archivedBlocks.append(contentsOf: cachedProjection.archivedBlocks)
        workingRows.append(contentsOf: cachedProjection.workingRows)
        archivedRows.append(contentsOf: cachedProjection.archivedRows)
        rowAnchorIndex.merge(cachedProjection.rowAnchorIndex) { _, new in new }
        anchorBlockIndex.merge(cachedProjection.anchorBlockIndex) { _, new in new }
    }

    private static func projectionCache(
        for turn: AgentTranscriptTurn,
        token: AgentTranscriptTurnProjectionCache.ValidationToken,
        workingBlocks: [AgentTranscriptRenderBlock],
        archivedBlocks: [AgentTranscriptRenderBlock],
        workingRows: [AgentChatItem],
        archivedRows: [AgentChatItem],
        rowAnchorIndex: [UUID: AgentTranscriptAnchor],
        anchorBlockIndex: [AgentTranscriptAnchor: String]
    ) -> AgentTranscriptTurnProjectionCache {
        AgentTranscriptTurnProjectionCache(
            token: token,
            workingBlocks: workingBlocks,
            archivedBlocks: archivedBlocks,
            workingRows: workingRows,
            archivedRows: archivedRows,
            rowAnchorIndex: rowAnchorIndex.filter { turnID(for: $0.value) == turn.id },
            anchorBlockIndex: anchorBlockIndex.filter { turnID(for: $0.key) == turn.id }
        )
    }

    package static func blocks(for turn: AgentTranscriptTurn, archived: Bool, isLatestTurn: Bool = true) -> [AgentTranscriptRenderBlock] {
        let context = AgentTranscriptProjectionBuildContext()
        return blocks(
            for: turn,
            archived: archived,
            isLatestTurn: isLatestTurn,
            context: context
        )
    }

    private static func blocks(
        for turn: AgentTranscriptTurn,
        archived: Bool,
        isLatestTurn: Bool,
        context: AgentTranscriptProjectionBuildContext
    ) -> [AgentTranscriptRenderBlock] {
        _ = isLatestTurn
        return blocksForTurn(
            turn,
            archived: archived,
            detailedToolTailLimit: effectiveDetailedToolTailLimit(for: turn),
            context: context,
            protectDetachedFocus: false
        )
    }

    package static func blocks(for turn: AgentTranscriptTurn, archived: Bool, detailedToolTailLimit: Int) -> [AgentTranscriptRenderBlock] {
        let context = AgentTranscriptProjectionBuildContext()
        return blocksForTurn(
            turn,
            archived: archived,
            detailedToolTailLimit: detailedToolTailLimit,
            context: context,
            protectDetachedFocus: false
        )
    }

    package static func normalizedFrozenDetailedToolTailLimits(in transcript: AgentTranscript) -> AgentTranscript {
        var updatedTranscript = transcript
        for index in updatedTranscript.turns.indices {
            guard updatedTranscript.turns[index].retentionTier == .full,
                  updatedTranscript.turns[index].isCompleted
            else {
                updatedTranscript.turns[index].frozenDetailedToolTailLimit = nil
                continue
            }
            updatedTranscript.turns[index].frozenDetailedToolTailLimit =
                normalizedFrozenDetailedToolTailLimit(for: updatedTranscript.turns[index])
        }

        let detailedToolTailLimits = detailedToolTailLimits(for: updatedTranscript)
        for index in updatedTranscript.turns.indices {
            guard updatedTranscript.turns[index].retentionTier == .full,
                  updatedTranscript.turns[index].isCompleted
            else {
                updatedTranscript.turns[index].frozenDetailedToolTailLimit = nil
                continue
            }
            let detailedToolTailLimit = detailedToolTailLimits[updatedTranscript.turns[index].id] ?? 0
            updatedTranscript.turns[index].frozenDetailedToolTailLimit = groupedHistoryWouldCollapse(
                in: updatedTranscript.turns[index],
                detailedToolTailLimit: detailedToolTailLimit
            ) ? detailedToolTailLimit : nil
        }
        return updatedTranscript
    }

    private struct ReplySpanToolState {
        var currentExecutionID: String?
        var hasCurrentExecution = false
        var previousWasCompanion = false
        var slot = -1
        var emittedKeys = Set<String>()
    }

    private static func updateReplySpanToolState(
        _ state: inout ReplySpanToolState,
        activity: AgentTranscriptActivity,
        turn: AgentTranscriptTurn
    ) -> Int? {
        guard classify(activity: activity, in: turn) == .standaloneTool else {
            state.hasCurrentExecution = false
            state.previousWasCompanion = false
            return nil
        }
        let executionID = activity.toolExecution?.stableExecutionID
        if !state.hasCurrentExecution || state.currentExecutionID != executionID {
            let companion = isComputerUseCompanionLeaf(firstActivity: activity, stableExecutionID: executionID, emittedToolExecutionKeys: &state.emittedKeys)
            if !companion || !state.previousWasCompanion { state.slot += 1 }
            state.previousWasCompanion = companion
            state.currentExecutionID = executionID
            state.hasCurrentExecution = true
        }
        return state.slot
    }

    private static func replyPresentationInfo(in turn: AgentTranscriptTurn, excludingQuiet: Bool, detailedToolTailLimit: Int) -> (ids: [UUID: Set<UUID>], buckets: [UUID: Int], toolSlots: [UUID: Int], ordinals: [UUID: Int], orderedBySpan: [UUID: [AgentTranscriptActivity]]) {
        var state: AgentTranscriptReplyClassifier.State = turn.request == nil ? .inactive : .awaitingReply
        var result: [UUID: Set<UUID>] = [:]
        var buckets: [UUID: Int] = [:]
        var orderedBySpan: [UUID: [AgentTranscriptActivity]] = [:]
        var toolSlots: [UUID: Int] = [:]
        var ordinals: [UUID: Int] = [:]
        var spanToolStates: [UUID: ReplySpanToolState] = [:]
        var bucket = 0
        // A provider's spans may overlap in transcript order. Classify the request's
        // activities together, with stable span/row tie breakers, rather than ending
        // a reply on a later tool from a span visited too early.
        let ordered = turn.responseSpans.enumerated().flatMap { spanIndex, span in
            span.activities.enumerated().map { activityIndex, activity in
                (spanIndex: spanIndex, activityIndex: activityIndex, spanID: span.id, activity: activity)
            }
        }.sorted { lhs, rhs in
            if lhs.activity.sequenceIndex != rhs.activity.sequenceIndex {
                return lhs.activity.sequenceIndex < rhs.activity.sequenceIndex
            }
            if lhs.activity.timestamp != rhs.activity.timestamp {
                return lhs.activity.timestamp < rhs.activity.timestamp
            }
            if lhs.spanIndex != rhs.spanIndex { return lhs.spanIndex < rhs.spanIndex }
            return lhs.activityIndex < rhs.activityIndex
        }
        for entry in ordered {
            orderedBySpan[entry.spanID, default: []].append(entry.activity)
        }
        var visibleAssistants = Set<UUID>()
        if turn.responseSpans.count > 1 {
            for span in turn.responseSpans {
                let activities = orderedBySpan[span.id] ?? []
                var emitted = Set<UUID>()
                let descriptors = fullSpanLeafDescriptors(for: span, in: turn, emittedConclusionActivityIDs: &emitted, excludingQuiet: excludingQuiet, preorderedActivities: activities)
                let content = descriptors.filter { $0.kind != .conclusion }
                let toolIndices = content.indices.filter { content[$0].kind == .standaloneTool || content[$0].kind == .activityCluster }
                var end = 0
                if !toolIndices.isEmpty {
                    if detailedToolTailLimit <= 0 {
                        end = content.count
                    } else if toolIndices.count > detailedToolTailLimit {
                        end = toolIndices[toolIndices.count - detailedToolTailLimit]
                        while end > 0, content[end - 1].kind != .standaloneTool, content[end - 1].kind != .activityCluster {
                            end -= 1
                        }
                    }
                }
                if turn.request == nil, end > 0, shouldBufferLeadingAssistant(in: content.prefix(end)), let id = content.first?.activityID {
                    visibleAssistants.insert(id)
                }
                for descriptor in content.dropFirst(end) where descriptor.kind == .standaloneAssistant {
                    if let id = descriptor.activityID { visibleAssistants.insert(id) }
                }
            }
        }
        for (ordinal, entry) in ordered.enumerated() {
            let activity = entry.activity
            ordinals[activity.id] = ordinal
            guard !(excludingQuiet && turn.quietLocal != nil && activity.quietCheckInWakeID != nil) else { continue }
            if isSuppressedActivity(activity) {
                if activity.itemKind == .toolCall || activity.itemKind == .toolResult { _ = state.consume(activity) }
                continue
            }
            if turn.responseSpans.count > 1,
               let slot = updateReplySpanToolState(&spanToolStates[entry.spanID, default: ReplySpanToolState()], activity: activity, turn: turn)
            {
                toolSlots[activity.id] = slot
            }
            buckets[activity.id] = bucket
            let isReply = state.consume(activity)
            if isReply { result[entry.spanID, default: []].insert(activity.id) }
            if isReply || visibleAssistants.contains(activity.id) || (activity.id == turn.conclusionActivityID && AgentDisplayableText.hasDisplayableBody(activity.text)) {
                bucket += 1
            }
        }
        if turn.responseSpans.count <= 1 || bucket == 0 { buckets.removeAll() }
        return (result, buckets, toolSlots, ordinals, orderedBySpan)
    }

    /// Internal for tests; production callers stay inside this enum.
    package static func groupedHistoryWouldCollapse(
        in turn: AgentTranscriptTurn,
        detailedToolTailLimit: Int,
        excludingQuiet: Bool = false,
        replyPresentation: Bool = false
    ) -> Bool {
        let turn = excludingQuiet ? AgentTranscriptIO.quietLocalProjectionTurn(turn) : turn
        guard turn.retentionTier == .full else { return false }
        var emittedConclusionActivityIDs = Set<UUID>()
        for span in turn.responseSpans {
            let leafDescriptors = fullSpanLeafDescriptors(
                for: span,
                in: turn,
                emittedConclusionActivityIDs: &emittedConclusionActivityIDs, excludingQuiet: excludingQuiet
            )
            if groupedHistoryDescriptorsWouldCollapse(
                leafDescriptors,
                detailedToolTailLimit: detailedToolTailLimit,
                replyPresentation: replyPresentation
            ) {
                return true
            }
        }
        return false
    }

    /// Descriptor-level mirror of `groupedHistoryCollapsePlan`'s nil/non-nil decision so
    /// the probe answers "would collapse" without constructing blocks or cluster
    /// summaries. Per-span leaves share one spanID, so the plan's cross-span walk-back
    /// guard has no descriptor equivalent.
    private static func groupedHistoryDescriptorsWouldCollapse(
        _ leafDescriptors: [CollapsibleLeafDescriptor],
        detailedToolTailLimit: Int,
        replyPresentation: Bool = false
    ) -> Bool {
        let contentDescriptors = leafDescriptors.filter { $0.kind != .conclusion }
        let toolIndices = contentDescriptors.indices.filter {
            contentDescriptors[$0].kind == .standaloneTool || contentDescriptors[$0].kind == .activityCluster
        }
        guard !toolIndices.isEmpty else { return false }
        let collapsedPrefix: ArraySlice<CollapsibleLeafDescriptor>
        if detailedToolTailLimit <= 0 {
            collapsedPrefix = contentDescriptors[...]
        } else {
            guard toolIndices.count > detailedToolTailLimit else { return false }
            let firstKeptToolIndex = toolIndices[toolIndices.count - detailedToolTailLimit]
            var detailedStartIndex = firstKeptToolIndex
            while detailedStartIndex > 0 {
                let previousDescriptor = contentDescriptors[detailedStartIndex - 1]
                if previousDescriptor.kind == .standaloneTool || previousDescriptor.kind == .activityCluster {
                    break
                }
                detailedStartIndex -= 1
            }
            collapsedPrefix = contentDescriptors.prefix(detailedStartIndex)
        }
        guard !collapsedPrefix.isEmpty else { return false }
        // Every qualifying prefix contains an omitted tool or cluster, which remains
        // grouped even when replies split that prefix. No reply scan is needed here.
        if replyPresentation { return true }
        // The plan returns nil when the whole prefix buffers into one leading assistant.
        if collapsedPrefix.count == 1,
           shouldBufferLeadingAssistant(in: collapsedPrefix)
        {
            return false
        }
        return true
    }

    fileprivate static func normalizedFrozenDetailedToolTailLimit(for turn: AgentTranscriptTurn, excludingQuiet: Bool = false) -> Int? {
        guard turn.retentionTier == .full,
              turn.isCompleted,
              let rawFrozen = turn.frozenDetailedToolTailLimit
        else {
            return nil
        }
        let frozen = max(0, rawFrozen)
        guard standaloneToolBlockCount(for: turn, excludingQuiet: excludingQuiet) > frozen else { return nil }
        return groupedHistoryWouldCollapse(in: turn, detailedToolTailLimit: frozen, excludingQuiet: excludingQuiet) ? frozen : nil
    }

    fileprivate static func detailedToolTailLimits(for transcript: AgentTranscript, excludingQuiet: Bool = false) -> [UUID: Int] {
        var remainingBudget = globalDetailedToolTailLimit
        var limits: [UUID: Int] = [:]

        for canonicalTurn in transcript.turns.reversed() {
            let turn = excludingQuiet ? AgentTranscriptIO.quietLocalProjectionTurn(canonicalTurn) : canonicalTurn
            guard turn.retentionTier == .full else {
                limits[turn.id] = 0
                continue
            }
            let visibleToolCeiling = normalizedFrozenDetailedToolTailLimit(for: turn, excludingQuiet: excludingQuiet)
                ?? standaloneToolBlockCount(for: turn, excludingQuiet: excludingQuiet)
            let visibleToolCount = min(visibleToolCeiling, remainingBudget)
            limits[turn.id] = visibleToolCount
            remainingBudget = max(0, remainingBudget - visibleToolCount)
        }

        return limits
    }

    private static func effectiveDetailedToolTailLimit(for turn: AgentTranscriptTurn) -> Int {
        guard turn.retentionTier == .full else { return 0 }
        if let frozen = normalizedFrozenDetailedToolTailLimit(for: turn) {
            return frozen
        }
        return min(standaloneToolBlockCount(for: turn), globalDetailedToolTailLimit)
    }

    package static func projectionProtection(
        for transcript: AgentTranscript,
        viewportState: AgentTranscriptViewportState
    ) -> AgentTranscriptProjectionProtection {
        guard viewportState.isDetachedFromLiveBottom,
              let authority = viewportState.effectiveDetachedAuthority
        else {
            return .none
        }
        if let targetTurnID = authority.targetID.flatMap({ turnID(for: $0, in: transcript) }) {
            return .protectedTurn(targetTurnID)
        }
        if let anchorTurnID = authority.anchor.map(turnID(for:)) {
            return .protectedTurn(anchorTurnID)
        }
        if let sequenceIndex = authority.sequenceIndex,
           let sequenceTurnID = turnID(containingSequenceIndex: sequenceIndex, in: transcript)
        {
            return .protectedTurn(sequenceTurnID)
        }
        return .none
    }

    private static func turnID(
        for targetID: AgentTranscriptViewportTargetID,
        in transcript: AgentTranscript
    ) -> UUID? {
        switch targetID {
        case let .row(rowID):
            transcript.turns.first { turn in
                turn.request?.id == rowID || turn.allActivities.contains(where: { $0.id == rowID })
            }?.id
        case .block:
            nil
        }
    }

    private static func turnID(for anchor: AgentTranscriptAnchor) -> UUID {
        switch anchor {
        case let .request(turnID), let .summary(turnID), let .groupedHistory(turnID, _):
            turnID
        case let .activity(turnID, _, _), let .conclusion(turnID, _):
            turnID
        }
    }

    private static func turnID(
        containingSequenceIndex sequenceIndex: Int,
        in transcript: AgentTranscript
    ) -> UUID? {
        transcript.turns.first { turn in
            if turn.request?.sequenceIndex == sequenceIndex {
                return true
            }
            return turn.allActivities.contains(where: { $0.sequenceIndex == sequenceIndex })
        }?.id
    }

    private static func preferredDetailedToolTailLimit(for turn: AgentTranscriptTurn) -> Int {
        isEligibleForDetailedTailBoost(in: turn)
            ? boostedDetailedToolActivityThreshold
            : fullTurnDetailedActivityThreshold
    }

    private static func isEligibleForDetailedTailBoost(in turn: AgentTranscriptTurn) -> Bool {
        var previousSpanExceededBaseThreshold = false
        for span in turn.responseSpans {
            let orderedActivities = activitiesInRenderOrder(span.activities)
            var seenStandaloneToolBlockCount = 0
            var hasOpenStandaloneToolBlock = false
            var openToolExecutionID: String?
            for activity in orderedActivities {
                guard !isSuppressedActivity(activity) else { continue }
                switch classify(activity: activity, in: turn) {
                case .standaloneTool:
                    let executionID = activity.toolExecution?.stableExecutionID
                    let startsNewBlock = !hasOpenStandaloneToolBlock || openToolExecutionID != executionID
                    guard startsNewBlock else { continue }
                    hasOpenStandaloneToolBlock = true
                    openToolExecutionID = executionID
                    if isDetailedTailBoostTool(activity: activity) {
                        return !previousSpanExceededBaseThreshold
                            && seenStandaloneToolBlockCount <= fullTurnDetailedActivityThreshold
                    }
                    seenStandaloneToolBlockCount += 1
                case .conclusion, .standaloneAssistant, .standaloneNote:
                    hasOpenStandaloneToolBlock = false
                    openToolExecutionID = nil
                }
            }
            if seenStandaloneToolBlockCount > fullTurnDetailedActivityThreshold {
                previousSpanExceededBaseThreshold = true
            }
        }
        return false
    }

    private static func isDetailedTailBoostTool(activity: AgentTranscriptActivity) -> Bool {
        guard activity.itemKind == .toolCall || activity.itemKind == .toolResult else { return false }
        let toolName = AgentTranscriptToolNormalizer.normalizedToolName(activity.toolExecution?.toolName) ?? ""
        return detailedToolTailBoostToolNames.contains(toolName)
    }

    fileprivate static func standaloneToolBlockCount(for turn: AgentTranscriptTurn, excludingQuiet: Bool = false) -> Int {
        var emittedConclusionActivityIDs = Set<UUID>()
        return turn.responseSpans.reduce(into: 0) { partial, span in
            let kinds = fullSpanLeafBlockKinds(
                for: span,
                in: turn,
                emittedConclusionActivityIDs: &emittedConclusionActivityIDs, excludingQuiet: excludingQuiet
            )
            // A companion cluster is one visible tool leaf for tail-budget purposes.
            partial += kinds.count(where: { $0 == .standaloneTool || $0 == .activityCluster })
        }
    }

    private static func blocksForTurn(
        _ turn: AgentTranscriptTurn,
        archived: Bool,
        detailedToolTailLimit: Int,
        context: AgentTranscriptProjectionBuildContext,
        protectDetachedFocus: Bool
    ) -> [AgentTranscriptRenderBlock] {
        let unsortedBlocks: [AgentTranscriptRenderBlock] = if protectDetachedFocus, turn.retentionTier != .archived {
            fullBlocks(
                for: turn,
                archived: archived,
                detailedToolTailLimit: standaloneToolBlockCount(for: turn),
                context: context
            )
        } else {
            switch turn.retentionTier {
            case .full:
                fullBlocks(
                    for: turn,
                    archived: archived,
                    detailedToolTailLimit: detailedToolTailLimit,
                    context: context
                )
            case .condensed, .summary:
                compactTierBlocks(
                    for: turn,
                    archived: archived,
                    context: context
                )
            case .archived:
                if context.replyPresentation {
                    archivedReplyBlocks(for: turn, archived: archived, context: context)
                } else {
                    compactedBlocks(for: turn, archived: archived, excludingQuiet: context.excludingQuiet)
                }
            }
        }
        if context.replyPresentation, turn.retentionTier != .full, !protectDetachedFocus { return unsortedBlocks }
        guard unsortedBlocks.count > 1 else { return unsortedBlocks }
        let sequences = unsortedBlocks.map(blockSequenceIndex)
        return unsortedBlocks.indices.sorted { lhs, rhs in
            sequences[lhs] == sequences[rhs] ? lhs < rhs : sequences[lhs] < sequences[rhs]
        }.map { unsortedBlocks[$0] }
    }

    private static func blockSequenceIndex(_ block: AgentTranscriptRenderBlock) -> Int {
        if let rowSequence = block.rows.map(\.sequenceIndex).min() {
            return rowSequence
        }
        if let groupedHistory = block.groupedHistory {
            let childSequences = groupedHistory.sections
                .flatMap(\.childBlocks)
                .map(blockSequenceIndex)
            if let childSequence = childSequences.min() {
                return childSequence
            }
        }
        return Int.max
    }

    private static func estimatedBlockCount(for turn: AgentTranscriptTurn, detailedToolTailLimit: Int) -> Int {
        switch turn.retentionTier {
        case .full:
            estimatedFullBlockCount(for: turn, detailedToolTailLimit: detailedToolTailLimit)
        case .condensed, .summary:
            compactTierCount(for: turn, countingRows: false)
        case .archived:
            0
        }
    }

    private static func compactedVisibleRowCount(for turn: AgentTranscriptTurn) -> Int {
        compactedRows(for: turn).count
    }

    private static func compactTierCount(for turn: AgentTranscriptTurn, countingRows: Bool) -> Int {
        var count = turn.request == nil ? 0 : 1
        count += recoveryDiagnosticBlocks(for: turn, archived: false).count
        var emittedConclusionActivityIDs = Set<UUID>()
        for span in turn.responseSpans {
            if span.activities.isEmpty {
                if span.collapsedSummary != nil {
                    count += 1
                }
                continue
            }
            let leafDescriptors = fullSpanLeafDescriptors(
                for: span,
                in: turn,
                emittedConclusionActivityIDs: &emittedConclusionActivityIDs
            )
            if leafDescriptors.contains(where: { $0.kind != .conclusion }) {
                count += 1
            }
            count += leafDescriptors
                .filter { $0.kind == .conclusion }
                .reduce(0) { $0 + (countingRows ? $1.rowCount : 1) }
        }
        if emittedConclusionActivityIDs.isEmpty, conclusionRow(for: turn) != nil {
            count += 1
        }
        return count
    }

    private static func compactedRows(for turn: AgentTranscriptTurn) -> [AgentChatItem] {
        var rows: [AgentChatItem] = []
        if let request = turn.request?.toItem() {
            rows.append(request)
        }
        // Recovery notices precede the turn's summarized work (the fresh thread starts
        // before any retained activity), so they sit directly after the request — the
        // same fixed position the block builders and history get_session use.
        rows.append(
            contentsOf: turn.summary?.normalizedRecoveryDiagnostics.map(recoveryDiagnosticRow) ?? []
        )
        if let summaryRow = middleSummaryRow(for: turn) {
            rows.append(summaryRow)
        }
        if let conclusionRow = conclusionRow(for: turn) {
            rows.append(conclusionRow)
        }
        return rows
    }

    /// Rebuilds the original system/error notice kind for a summary-carried diagnostic,
    /// reusing the originating activity's identity so anchors and cutoff handling stay
    /// stable and the notice renders exactly once.
    private static func recoveryDiagnosticRow(
        _ diagnostic: AgentTranscriptRecoveryDiagnostic
    ) -> AgentChatItem {
        AgentChatItem(
            id: diagnostic.id,
            timestamp: diagnostic.timestamp,
            kind: diagnostic.itemKind,
            text: diagnostic.text,
            sequenceIndex: diagnostic.sequenceIndex,
            isStreaming: false,
            recoveryDiagnostic: diagnostic
        )
    }

    /// Standalone-note blocks for a turn's summary-carried recovery diagnostics. Skips
    /// any diagnostic whose originating row is still among the turn's retained
    /// activities — the live row already renders, so a second block would collide on
    /// `activityBlockID`.
    private static func recoveryDiagnosticBlocks(
        for turn: AgentTranscriptTurn,
        archived: Bool
    ) -> [AgentTranscriptRenderBlock] {
        let retainedActivityIDs = Set(turn.allActivities.map(\.id))
        return (turn.summary?.normalizedRecoveryDiagnostics ?? [])
            .filter { !retainedActivityIDs.contains($0.id) }
            .map { diagnostic in
                AgentTranscriptRenderBlock(
                    id: activityBlockID(diagnostic.id, fallback: turn.id),
                    kind: .standaloneNote,
                    turnID: turn.id,
                    retentionTier: turn.retentionTier,
                    rows: [recoveryDiagnosticRow(diagnostic)],
                    isArchived: archived,
                    primaryAnchor: nil,
                    anchorActivityID: diagnostic.id,
                    activityIDs: [diagnostic.id]
                )
            }
    }

    private static func estimatedFullBlockCount(for turn: AgentTranscriptTurn, detailedToolTailLimit: Int) -> Int {
        var count = turn.request == nil ? 0 : 1
        var emittedConclusionActivityIDs = Set<UUID>()
        for span in turn.responseSpans {
            count += estimatedFullSpanBlockCount(
                for: span,
                in: turn,
                detailedToolTailLimit: detailedToolTailLimit,
                emittedConclusionActivityIDs: &emittedConclusionActivityIDs
            )
        }
        if emittedConclusionActivityIDs.isEmpty, conclusionRow(for: turn) != nil {
            count += 1
        }
        return count
    }

    package static func fullTurnVisibleRowCount(
        for turn: AgentTranscriptTurn,
        detailedToolTailLimit: Int,
        replyPresentation: Bool = false,
        excludingQuiet: Bool = false
    ) -> Int {
        let turn = excludingQuiet ? AgentTranscriptIO.quietLocalProjectionTurn(turn) : turn
        var count = turn.request == nil ? 0 : 1
        let info = replyPresentation ? replyPresentationInfo(in: turn, excludingQuiet: excludingQuiet, detailedToolTailLimit: detailedToolTailLimit) : nil
        let replies = info?.ids ?? [:]
        var emittedConclusionActivityIDs = Set<UUID>()
        for span in turn.responseSpans {
            let replyIDs = replies[span.id] ?? []
            let leafDescriptors = fullSpanLeafDescriptors(
                for: span,
                in: turn,
                emittedConclusionActivityIDs: &emittedConclusionActivityIDs,
                excludingQuiet: excludingQuiet,
                replyIDs: replyIDs,
                replyBuckets: info?.buckets ?? [:],
                toolSlots: info?.toolSlots ?? [:],
                preorderedActivities: info?.orderedBySpan[span.id]
            )
            count += collapsedPresentationMetrics(
                for: leafDescriptors,
                detailedToolTailLimit: detailedToolTailLimit,
                replyPresentation: replyPresentation,
                hasReplyBuckets: !(info?.buckets.isEmpty ?? true),
                protectBufferedNarration: turn.request != nil
            ).visibleRowCount
        }
        if emittedConclusionActivityIDs.isEmpty, conclusionRow(for: turn) != nil {
            count += 1
        }
        return count
    }

    private static func estimatedFullSpanBlockCount(
        for span: AgentTranscriptProviderResponseSpan,
        in turn: AgentTranscriptTurn,
        detailedToolTailLimit: Int,
        emittedConclusionActivityIDs: inout Set<UUID>
    ) -> Int {
        let leafDescriptors = fullSpanLeafDescriptors(
            for: span,
            in: turn,
            emittedConclusionActivityIDs: &emittedConclusionActivityIDs
        )
        return collapsedBlockCount(for: leafDescriptors, detailedToolTailLimit: detailedToolTailLimit)
    }

    private static func activitiesInRenderOrder(_ activities: [AgentTranscriptActivity]) -> [AgentTranscriptActivity] {
        guard !activities.isEmpty else { return activities }
        var previousSequence = activities[0].sequenceIndex
        var previousTimestamp = activities[0].timestamp
        for index in activities.indices.dropFirst() {
            let sequence = activities[index].sequenceIndex, timestamp = activities[index].timestamp
            if sequence < previousSequence || (sequence == previousSequence && timestamp < previousTimestamp) {
                let keys = activities.indices.map { (index: $0, sequence: activities[$0].sequenceIndex, timestamp: activities[$0].timestamp) }
                return keys.sorted { lhs, rhs in
                    if lhs.sequence != rhs.sequence { return lhs.sequence < rhs.sequence }
                    if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
                    return lhs.index < rhs.index
                }.map { activities[$0.index] }
            }
            previousSequence = sequence
            previousTimestamp = timestamp
        }
        return activities
    }

    /// Internal for tests; production callers stay inside this enum.
    package static func fullSpanLeafBlockKinds(
        for span: AgentTranscriptProviderResponseSpan,
        in turn: AgentTranscriptTurn,
        emittedConclusionActivityIDs: inout Set<UUID>,
        excludingQuiet: Bool = false
    ) -> [AgentTranscriptRenderBlockKind] {
        let orderedActivities = activitiesInRenderOrder(span.activities)
        var kinds: [AgentTranscriptRenderBlockKind] = []
        var leafIsCompanion: [Bool] = []
        var currentToolExecutionID: String?
        var emittedToolExecutionKeys = Set<String>()
        visitProjectionActivities(orderedActivities, in: turn, excludingQuiet: excludingQuiet) { activity, classification in
            switch classification {
            case .conclusion:
                currentToolExecutionID = nil
                if emittedConclusionActivityIDs.insert(activity.id).inserted {
                    kinds.append(.conclusion)
                    leafIsCompanion.append(false)
                }
            case .standaloneTool:
                let stableExecutionID = activity.toolExecution?.stableExecutionID
                if currentToolExecutionID != stableExecutionID {
                    kinds.append(.standaloneTool)
                    leafIsCompanion.append(isComputerUseCompanionLeaf(
                        firstActivity: activity,
                        stableExecutionID: stableExecutionID,
                        emittedToolExecutionKeys: &emittedToolExecutionKeys
                    ))
                    currentToolExecutionID = stableExecutionID
                }
            case .standaloneAssistant:
                currentToolExecutionID = nil
                kinds.append(.standaloneAssistant)
                leafIsCompanion.append(false)
            case .standaloneNote:
                currentToolExecutionID = nil
                kinds.append(.standaloneNote)
                leafIsCompanion.append(false)
            }
        }
        return mergedComputerUseCompanionLeafKinds(kinds, isCompanionLeaf: leafIsCompanion)
    }

    /// Internal for tests; production callers stay inside this enum.
    package static func fullSpanLeafDescriptors(
        for span: AgentTranscriptProviderResponseSpan,
        in turn: AgentTranscriptTurn,
        emittedConclusionActivityIDs: inout Set<UUID>,
        excludingQuiet: Bool = false,
        replyIDs: Set<UUID> = [],
        replyBuckets: [UUID: Int] = [:],
        toolSlots: [UUID: Int] = [:],
        preorderedActivities: [AgentTranscriptActivity]? = nil
    ) -> [CollapsibleLeafDescriptor] {
        let orderedActivities = preorderedActivities ?? activitiesInRenderOrder(span.activities)
        var descriptors: [CollapsibleLeafDescriptor] = []
        var leafIsCompanion: [Bool] = []
        var currentToolExecutionID: String?
        var currentToolRowCount = 0
        var currentToolReplyBucket = 0
        var currentToolSlot: Int?
        var currentToolIsCompanion = false
        var emittedToolExecutionKeys = Set<String>()

        func flushStandaloneToolDescriptor() {
            guard currentToolRowCount > 0 else { return }
            descriptors.append(.init(kind: .standaloneTool, rowCount: currentToolRowCount, replyBucket: currentToolReplyBucket, toolSlot: currentToolSlot))
            leafIsCompanion.append(currentToolIsCompanion)
            currentToolExecutionID = nil
            currentToolRowCount = 0
            currentToolIsCompanion = false
        }

        visitProjectionActivities(orderedActivities, in: turn, excludingQuiet: excludingQuiet) { activity, classification in
            switch classification {
            case .conclusion:
                flushStandaloneToolDescriptor()
                if emittedConclusionActivityIDs.insert(activity.id).inserted {
                    descriptors.append(.init(kind: .conclusion, rowCount: 1))
                    leafIsCompanion.append(false)
                }
            case .standaloneTool:
                let stableExecutionID = activity.toolExecution?.stableExecutionID
                if currentToolRowCount > 0,
                   currentToolExecutionID == stableExecutionID,
                   currentToolReplyBucket == (replyBuckets[activity.id] ?? 0)
                {
                    currentToolRowCount += 1
                } else {
                    flushStandaloneToolDescriptor()
                    currentToolExecutionID = stableExecutionID
                    currentToolReplyBucket = replyBuckets[activity.id] ?? 0
                    currentToolSlot = toolSlots[activity.id]
                    currentToolRowCount = 1
                    currentToolIsCompanion = isComputerUseCompanionLeaf(
                        firstActivity: activity,
                        stableExecutionID: stableExecutionID,
                        emittedToolExecutionKeys: &emittedToolExecutionKeys
                    )
                }
            case .standaloneAssistant:
                flushStandaloneToolDescriptor()
                descriptors.append(.init(
                    kind: .standaloneAssistant,
                    rowCount: 1,
                    isReply: replyIDs.contains(activity.id),
                    replyBucket: replyBuckets[activity.id] ?? 0,
                    activityID: activity.id
                ))
                leafIsCompanion.append(false)
            case .standaloneNote:
                flushStandaloneToolDescriptor()
                descriptors.append(.init(
                    kind: .standaloneNote,
                    rowCount: 1,
                    containsProgressNote: activity.itemKind == .thinking,
                    replyBucket: replyBuckets[activity.id] ?? 0
                ))
                leafIsCompanion.append(false)
            }
        }

        flushStandaloneToolDescriptor()
        return mergedComputerUseCompanionLeafDescriptors(descriptors, isCompanionLeaf: leafIsCompanion, useReplyBuckets: !replyBuckets.isEmpty)
    }

    /// A tool leaf joins a companion run only when its first activity is qualified with
    /// the reserved companion server and the execution has not already been emitted in
    /// an earlier leaf. A continuation fragment split by a boundary stays standalone,
    /// so one logical call can never be counted in two places.
    private static func isComputerUseCompanionLeaf(
        firstActivity: AgentTranscriptActivity,
        stableExecutionID: String?,
        emittedToolExecutionKeys: inout Set<String>
    ) -> Bool {
        let executionKey = stableExecutionID ?? "\u{0}activity:\(firstActivity.id.uuidString)"
        let isFirstExecutionLeaf = emittedToolExecutionKeys.insert(executionKey).inserted
        return isFirstExecutionLeaf
            && RepoPromptToolNameResolver.isComputerUseCompanionToolName(firstActivity.toolExecution?.toolName)
    }

    /// One merge mechanic shared by the block, kind, and descriptor projections so all
    /// three collapse the same runs: each run of >= 2 consecutive companion-flagged
    /// leaves becomes one leaf produced by `makeCluster`. Singletons stay untouched.
    private static func mergedComputerUseCompanionLeaves<Leaf>(
        _ leaves: [Leaf],
        isCompanionLeaf: [Bool],
        replyBuckets: [Int] = [],
        onUnmergedLeaf: ((Int, Int) -> Void)? = nil,
        makeCluster: (ArraySlice<Leaf>) -> Leaf
    ) -> [Leaf] {
        precondition(leaves.count == isCompanionLeaf.count)
        var mergeByStart: [Int: Int] = [:]
        var index = 0
        var outputIndex = 0
        while index < isCompanionLeaf.count {
            guard isCompanionLeaf[index] else {
                onUnmergedLeaf?(index, outputIndex)
                outputIndex += 1
                index += 1
                continue
            }
            var end = index + 1
            while end < isCompanionLeaf.count, isCompanionLeaf[end],
                  replyBuckets.isEmpty || replyBuckets[end] == replyBuckets[index]
            {
                end += 1
            }
            if end - index >= 2 {
                mergeByStart[index] = end - index
            }
            outputIndex += 1
            index = end
        }
        guard !mergeByStart.isEmpty else { return leaves }
        var merged: [Leaf] = []
        merged.reserveCapacity(leaves.count)
        index = 0
        while index < leaves.count {
            if let length = mergeByStart[index] {
                merged.append(makeCluster(leaves[index ..< index + length]))
                index += length
            } else {
                merged.append(leaves[index])
                index += 1
            }
        }
        return merged
    }

    /// Consecutive companion executions collapse into one expandable activity cluster.
    private static func mergeComputerUseCompanionToolBlocks(
        in blocks: [AgentTranscriptRenderBlock],
        leafIsCompanion: [Bool],
        turn: AgentTranscriptTurn,
        spanID: UUID,
        archived: Bool,
        context: AgentTranscriptProjectionBuildContext
    ) -> [AgentTranscriptRenderBlock] {
        var conclusionsBefore = 0
        return mergedComputerUseCompanionLeaves(
            blocks,
            isCompanionLeaf: leafIsCompanion,
            replyBuckets: context.activityReplyBuckets.isEmpty ? [] : blocks.map { $0.activityIDs.first.flatMap { context.activityReplyBuckets[$0] } ?? 0 },
            onUnmergedLeaf: { sourceIndex, outputIndex in
                let block = blocks[sourceIndex]
                if block.kind == .conclusion {
                    if context.replyPresentation { context.spanConclusionCuts.append((outputIndex - conclusionsBefore, block)) }
                    conclusionsBefore += 1
                }
                if context.replyPresentation, block.kind == .standaloneAssistant,
                   let id = block.activityIDs.first, context.spanReplyIDs.contains(id)
                {
                    context.spanReplyIndices.append(outputIndex - conclusionsBefore)
                }
            }
        ) { childBlocks in
            activityClusterBlock(
                for: Array(childBlocks),
                turn: turn,
                spanID: spanID,
                archived: archived,
                context: context,
                isComputerUseCompanionRun: true
            )
        }
    }

    /// Kind-path mirror of `mergeComputerUseCompanionToolBlocks` so tool-tail budgeting
    /// counts the same collapsed runs the renderer emits.
    private static func mergedComputerUseCompanionLeafKinds(
        _ kinds: [AgentTranscriptRenderBlockKind],
        isCompanionLeaf: [Bool]
    ) -> [AgentTranscriptRenderBlockKind] {
        mergedComputerUseCompanionLeaves(kinds, isCompanionLeaf: isCompanionLeaf) { _ in .activityCluster }
    }

    /// Descriptor-path mirror: a merged cluster presents one row, matching
    /// `presentedItemCount(for:)` for `.activityCluster`.
    private static func mergedComputerUseCompanionLeafDescriptors(
        _ descriptors: [CollapsibleLeafDescriptor],
        isCompanionLeaf: [Bool],
        useReplyBuckets: Bool = false
    ) -> [CollapsibleLeafDescriptor] {
        mergedComputerUseCompanionLeaves(descriptors, isCompanionLeaf: isCompanionLeaf, replyBuckets: useReplyBuckets ? descriptors.map(\.replyBucket) : []) { children in
            .init(kind: .activityCluster, rowCount: 1, replyBucket: children.first?.replyBucket ?? 0, toolSlot: children.first?.toolSlot)
        }
    }

    private static func collapsedBlockCount(
        for leafDescriptors: [CollapsibleLeafDescriptor],
        detailedToolTailLimit: Int
    ) -> Int {
        collapsedPresentationMetrics(
            for: leafDescriptors,
            detailedToolTailLimit: detailedToolTailLimit
        ).visibleBlockCount
    }

    private static func collapsedVisibleRowCount(
        for leafDescriptors: [CollapsibleLeafDescriptor],
        detailedToolTailLimit: Int
    ) -> Int {
        collapsedPresentationMetrics(
            for: leafDescriptors,
            detailedToolTailLimit: detailedToolTailLimit
        ).visibleRowCount
    }

    private struct CollapsedPresentationMetrics {
        let visibleBlockCount: Int
        let visibleRowCount: Int
    }

    private static func collapsedPresentationMetrics(
        for leafDescriptors: [CollapsibleLeafDescriptor],
        detailedToolTailLimit: Int,
        replyPresentation: Bool = false,
        hasReplyBuckets: Bool = false,
        protectBufferedNarration: Bool = true
    ) -> CollapsedPresentationMetrics {
        var conclusionBlockCount = 0
        var conclusionRowCount = 0
        var conclusionCuts: [Int] = []
        var contentDescriptors: [CollapsibleLeafDescriptor] = []
        for descriptor in leafDescriptors {
            if descriptor.kind == .conclusion {
                conclusionBlockCount += 1
                conclusionRowCount += descriptor.rowCount
                if replyPresentation { conclusionCuts.append(contentDescriptors.count) }
            } else {
                contentDescriptors.append(descriptor)
            }
        }
        var toolIndices: [Int] = []
        var lastSlot: Int?
        for index in contentDescriptors.indices {
            let descriptor = contentDescriptors[index]
            guard descriptor.kind == .standaloneTool || descriptor.kind == .activityCluster else { continue }
            if descriptor.toolSlot == nil || descriptor.toolSlot != lastSlot { toolIndices.append(index) }
            lastSlot = descriptor.toolSlot
        }
        guard !toolIndices.isEmpty else {
            return .init(
                visibleBlockCount: contentDescriptors.count + conclusionBlockCount,
                visibleRowCount: contentDescriptors.reduce(0) { $0 + $1.rowCount } + conclusionRowCount
            )
        }

        let detailedStartIndex: Int
        if detailedToolTailLimit <= 0 {
            detailedStartIndex = contentDescriptors.count
        } else {
            guard toolIndices.count > detailedToolTailLimit else {
                return .init(
                    visibleBlockCount: contentDescriptors.count + conclusionBlockCount,
                    visibleRowCount: contentDescriptors.reduce(0) { $0 + $1.rowCount } + conclusionRowCount
                )
            }
            let firstKeptToolIndex = toolIndices[toolIndices.count - detailedToolTailLimit]
            var computedDetailedStartIndex = firstKeptToolIndex
            while computedDetailedStartIndex > 0 {
                let previousDescriptor = contentDescriptors[computedDetailedStartIndex - 1]
                if previousDescriptor.kind == .standaloneTool || previousDescriptor.kind == .activityCluster {
                    break
                }
                computedDetailedStartIndex -= 1
            }
            detailedStartIndex = computedDetailedStartIndex
        }

        let collapsedPrefix = contentDescriptors.prefix(detailedStartIndex)
        let detailedSuffix = contentDescriptors.dropFirst(detailedStartIndex)
        guard !collapsedPrefix.isEmpty else {
            return .init(
                visibleBlockCount: contentDescriptors.count + conclusionBlockCount,
                visibleRowCount: contentDescriptors.reduce(0) { $0 + $1.rowCount } + conclusionRowCount
            )
        }

        let bufferedLeadingDescriptor = shouldBufferLeadingAssistant(in: collapsedPrefix)
            ? collapsedPrefix.first
            : nil
        let groupedPrefix = bufferedLeadingDescriptor == nil ? collapsedPrefix : collapsedPrefix.dropFirst()
        var breaks = hasReplyBuckets ? Array(collapsedPrefix.indices.dropFirst().filter { collapsedPrefix[$0 - 1].replyBucket != collapsedPrefix[$0].replyBucket }) : []
        if replyPresentation { breaks.append(contentsOf: conclusionCuts.filter { $0 > 0 && $0 < collapsedPrefix.count }) }
        if bufferedLeadingDescriptor != nil, !protectBufferedNarration || bufferedLeadingDescriptor?.isReply == true, !conclusionCuts.contains(1) {
            breaks.removeAll { $0 == 1 }
        }
        breaks = Array(Set(breaks)).sorted()
        if replyPresentation, !breaks.isEmpty || groupedPrefix.contains(where: \.isReply) || (protectBufferedNarration && bufferedLeadingDescriptor != nil && bufferedLeadingDescriptor?.isReply == false) {
            let descriptors = Array(collapsedPrefix)
            var replies = descriptors.indices.filter { descriptors[$0].isReply }
            if !protectBufferedNarration, bufferedLeadingDescriptor != nil, replies.first != 0 { replies.insert(0, at: 0) }
            let plan = AgentTranscriptReplySplitPlan(
                leafCount: descriptors.count,
                replyIndices: replies,
                breakIndices: breaks
            )
            var prefixBlocks = 0
            var prefixRows = 0
            for segment in plan.segments {
                prefixBlocks += 1
                switch segment {
                case .group: prefixRows += 1
                case let .reply(index): prefixRows += descriptors[index].rowCount
                }
            }
            return .init(
                visibleBlockCount: prefixBlocks + detailedSuffix.count + conclusionBlockCount,
                visibleRowCount: prefixRows + detailedSuffix.reduce(0) { $0 + $1.rowCount } + conclusionRowCount
            )
        }
        return .init(
            visibleBlockCount: 1 + (bufferedLeadingDescriptor == nil ? 0 : 1) + detailedSuffix.count + conclusionBlockCount,
            visibleRowCount: 1
                + (bufferedLeadingDescriptor?.rowCount ?? 0)
                + detailedSuffix.reduce(0) { $0 + $1.rowCount }
                + conclusionRowCount
        )
    }

    private static func filteredRowAnchorIndex(
        _ index: [UUID: AgentTranscriptAnchor],
        retaining rowIDs: Set<UUID>
    ) -> [UUID: AgentTranscriptAnchor] {
        guard !index.isEmpty, !rowIDs.isEmpty else { return [:] }
        return index.filter { rowIDs.contains($0.key) }
    }

    private static func filteredAnchorBlockIndex(
        _ index: [AgentTranscriptAnchor: String],
        retaining blockIDs: Set<String>
    ) -> [AgentTranscriptAnchor: String] {
        guard !index.isEmpty, !blockIDs.isEmpty else { return [:] }
        return index.filter { blockIDs.contains($0.value) }
    }

    private static func presentedItemCount(for blocks: [AgentTranscriptRenderBlock]) -> Int {
        blocks.reduce(0) { partial, block in
            partial + presentedItemCount(for: block)
        }
    }

    private static func presentedItemCount(for block: AgentTranscriptRenderBlock) -> Int {
        switch block.kind {
        case .activityCluster, .groupedHistory, .collapsedHistoryRange:
            1
        case .request, .standaloneAssistant, .standaloneTool, .standaloneNote, .middleSummary, .conclusion:
            block.rows.count
        }
    }

    private static func shouldBufferLeadingAssistant(
        in collapsedPrefix: [AgentTranscriptRenderBlock]
    ) -> Bool {
        guard let firstCollapsed = collapsedPrefix.first,
              firstCollapsed.kind == .standaloneAssistant
        else {
            return false
        }
        return !collapsedPrefix.dropFirst().contains { block in
            block.kind == .standaloneNote && block.rows.contains(where: { $0.kind == .thinking })
        }
    }

    private static func shouldBufferLeadingAssistant(
        in collapsedPrefix: ArraySlice<CollapsibleLeafDescriptor>
    ) -> Bool {
        guard let firstCollapsed = collapsedPrefix.first,
              firstCollapsed.kind == .standaloneAssistant
        else {
            return false
        }
        return !collapsedPrefix.dropFirst().contains(where: \.containsProgressNote)
    }

    private static func groupedHistoryCollapsePlan(
        in leafBlocks: [AgentTranscriptRenderBlock],
        spanID: UUID,
        detailedToolTailLimit: Int,
        toolSlots: [UUID: Int] = [:]
    ) -> GroupedHistoryCollapsePlan? {
        let conclusionBlocks = leafBlocks.filter { $0.kind == .conclusion }
        let contentBlocks = leafBlocks.filter { $0.kind != .conclusion }
        var toolIndices: [Int] = []
        var lastSlot: Int?
        for index in contentBlocks.indices {
            let block = contentBlocks[index]
            guard block.kind == .standaloneTool || block.kind == .activityCluster else { continue }
            let slot = block.activityIDs.first.flatMap { toolSlots[$0] }
            if slot == nil || slot != lastSlot { toolIndices.append(index) }
            lastSlot = slot
        }
        guard !toolIndices.isEmpty else { return nil }

        let collapsedPrefix: [AgentTranscriptRenderBlock]
        let detailedSuffix: [AgentTranscriptRenderBlock]
        if detailedToolTailLimit <= 0 {
            collapsedPrefix = contentBlocks
            detailedSuffix = []
        } else {
            guard toolIndices.count > detailedToolTailLimit else { return nil }
            let firstKeptToolIndex = toolIndices[toolIndices.count - detailedToolTailLimit]
            var detailedStartIndex = firstKeptToolIndex
            while detailedStartIndex > 0 {
                let previousBlock = contentBlocks[detailedStartIndex - 1]
                if previousBlock.kind == .standaloneTool
                    || previousBlock.kind == .activityCluster
                    || previousBlock.spanID != spanID
                {
                    break
                }
                detailedStartIndex -= 1
            }
            collapsedPrefix = Array(contentBlocks.prefix(detailedStartIndex))
            detailedSuffix = Array(contentBlocks.dropFirst(detailedStartIndex))
        }
        guard !collapsedPrefix.isEmpty else { return nil }

        let bufferedLeadingAssistant: AgentTranscriptRenderBlock?
        let groupedPrefix: [AgentTranscriptRenderBlock]
        if shouldBufferLeadingAssistant(in: collapsedPrefix),
           let firstCollapsed = collapsedPrefix.first
        {
            bufferedLeadingAssistant = firstCollapsed
            groupedPrefix = Array(collapsedPrefix.dropFirst())
        } else {
            bufferedLeadingAssistant = nil
            groupedPrefix = collapsedPrefix
        }
        guard !groupedPrefix.isEmpty else { return nil }

        return GroupedHistoryCollapsePlan(
            contentBlocks: contentBlocks,
            conclusionBlocks: conclusionBlocks,
            collapsedPrefix: collapsedPrefix,
            groupedPrefix: groupedPrefix,
            detailedSuffix: detailedSuffix,
            bufferedLeadingAssistant: bufferedLeadingAssistant,
            collapseDigest: groupedHistoryCollapseDigest(
                for: collapsedPrefix,
                detailedToolTailLimit: detailedToolTailLimit
            )
        )
    }

    private static func groupedHistoryCollapseDigest(
        for collapsedPrefix: [AgentTranscriptRenderBlock],
        detailedToolTailLimit: Int
    ) -> String {
        let blockSignature = collapsedPrefix.map { block in
            let activityIDs = block.activityIDs.map { $0.uuidString.lowercased() }.joined(separator: ",")
            return "\(block.kind.rawValue)|\(block.id)|\(activityIDs)"
        }.joined(separator: ";")
        return "tail:\(detailedToolTailLimit)#\(blockSignature)"
    }

    private static func requestBlockID(_ requestID: UUID) -> String {
        "block-\(requestID.uuidString.lowercased())"
    }

    private static func requestAnchor(for turnID: UUID) -> AgentTranscriptAnchor {
        .request(turnID: turnID)
    }

    private static func summaryAnchor(for turnID: UUID) -> AgentTranscriptAnchor {
        .summary(turnID: turnID)
    }

    private static func groupedHistoryAnchor(for turnID: UUID, spanID: UUID) -> AgentTranscriptAnchor {
        .groupedHistory(turnID: turnID, spanID: spanID)
    }

    private static func activityAnchor(for activityID: UUID, turnID: UUID, spanID: UUID) -> AgentTranscriptAnchor {
        .activity(turnID: turnID, spanID: spanID, activityID: activityID)
    }

    private static func conclusionAnchor(for activityID: UUID, turnID: UUID) -> AgentTranscriptAnchor {
        .conclusion(turnID: turnID, activityID: activityID)
    }

    private static func semanticAnchor(for activityID: UUID, in turn: AgentTranscriptTurn, spanID: UUID) -> AgentTranscriptAnchor {
        if activityID == turn.conclusionActivityID {
            return conclusionAnchor(for: activityID, turnID: turn.id)
        }
        return activityAnchor(for: activityID, turnID: turn.id, spanID: spanID)
    }

    private static func activityBlockID(_ activityID: UUID?, fallback turnID: UUID) -> String {
        "block-\((activityID ?? turnID).uuidString.lowercased())"
    }

    private static func groupedHistoryBlockID(turnID: UUID, spanID: UUID) -> String {
        "grouped-history:\(turnID.uuidString.lowercased()):\(spanID.uuidString.lowercased())"
    }

    private static func summaryBlockID(_ summaryID: UUID) -> String {
        "block-\(summaryID.uuidString.lowercased())"
    }

    fileprivate static let globalDetailedToolTailLimit = 8
    private static let fullTurnDetailedActivityThreshold = 5
    private static let boostedDetailedToolActivityThreshold = 10
    private static let detailedToolTailBoostToolNames: Set<String> = ["apply_edits", "apply_patch", "bash"]

    private enum ActivityRenderClass {
        case conclusion
        case standaloneAssistant
        case standaloneTool
        case standaloneNote
    }

    private static func requestBlocks(for turn: AgentTranscriptTurn, archived: Bool) -> [AgentTranscriptRenderBlock] {
        guard let request = turn.request else { return [] }
        return [.init(
            id: requestBlockID(request.id), kind: .request, turnID: turn.id,
            retentionTier: turn.retentionTier, rows: [request.toItem()], isArchived: archived,
            primaryAnchor: requestAnchor(for: turn.id)
        )]
    }

    private static func conclusionBlock(row: AgentChatItem, turn: AgentTranscriptTurn, archived: Bool) -> AgentTranscriptRenderBlock {
        let activityID = turn.conclusionActivityID ?? row.id
        return .init(
            id: activityBlockID(activityID, fallback: turn.id), kind: .conclusion, turnID: turn.id,
            retentionTier: turn.retentionTier, rows: [row], isArchived: archived,
            primaryAnchor: conclusionAnchor(for: activityID, turnID: turn.id),
            anchorActivityID: activityID, activityIDs: [activityID]
        )
    }

    private static func preparedSpanLeafBlocks(
        for span: AgentTranscriptProviderResponseSpan,
        in turn: AgentTranscriptTurn,
        archived: Bool,
        context: AgentTranscriptProjectionBuildContext,
        emittedConclusionActivityIDs: inout Set<UUID>,
        replyIDs: Set<UUID>?,
        repliesPreclassified: Bool,
        preorderedActivities: [AgentTranscriptActivity]?
    ) -> [AgentTranscriptRenderBlock] {
        context.spanReplyIDs = replyIDs ?? []
        context.spanReplyIndices.removeAll(keepingCapacity: true)
        context.spanConclusionCuts.removeAll(keepingCapacity: true)
        return fullSpanLeafBlocks(
            for: span, in: turn, archived: archived, context: context,
            emittedConclusionActivityIDs: &emittedConclusionActivityIDs,
            repliesPreclassified: repliesPreclassified, preorderedActivities: preorderedActivities
        )
    }

    private static func fullBlocks(
        for turn: AgentTranscriptTurn,
        archived: Bool,
        detailedToolTailLimit: Int,
        context: AgentTranscriptProjectionBuildContext
    ) -> [AgentTranscriptRenderBlock] {
        var blocks = requestBlocks(for: turn, archived: archived)
        var emittedConclusionActivityIDs = Set<UUID>()
        context.replyState = turn.request == nil ? .inactive : .awaitingReply
        let replyInfo = context.replyPresentation && turn.responseSpans.count > 1
            ? replyPresentationInfo(in: turn, excludingQuiet: context.excludingQuiet, detailedToolTailLimit: detailedToolTailLimit) : nil
        let repliesBySpan = replyInfo?.ids
        context.activityReplyBuckets = replyInfo?.buckets ?? [:]
        context.activityToolSlots = replyInfo?.toolSlots ?? [:]
        for span in turn.responseSpans {
            let leafBlocks = preparedSpanLeafBlocks(
                for: span, in: turn, archived: archived, context: context,
                emittedConclusionActivityIDs: &emittedConclusionActivityIDs,
                replyIDs: repliesBySpan?[span.id], repliesPreclassified: repliesBySpan != nil,
                preorderedActivities: replyInfo?.orderedBySpan[span.id]
            )
            blocks.append(contentsOf: collapseOlderHistory(
                in: leafBlocks,
                span: span,
                turn: turn,
                spanID: span.id,
                archived: archived,
                detailedToolTailLimit: detailedToolTailLimit,
                context: context
            ))
        }
        if repliesBySpan != nil {
            // Spans may be interleaved; place their rendered blocks in activity order.
            let ordinals = replyInfo?.ordinals ?? [:]
            let requestCount = turn.request == nil ? 0 : 1
            var ranked: [(index: Int, block: AgentTranscriptRenderBlock, ordinal: Int)] = []
            for (index, block) in blocks.dropFirst(requestCount).enumerated() {
                let ordinal = block.activityIDs.compactMap { ordinals[$0] }.min() ?? Int.max
                ranked.append((index, block, ordinal))
            }
            ranked.sort { lhs, rhs in
                lhs.ordinal == rhs.ordinal ? lhs.index < rhs.index : lhs.ordinal < rhs.ordinal
            }
            blocks = Array(blocks.prefix(requestCount)) + ranked.map(\.block)
        }
        if emittedConclusionActivityIDs.isEmpty,
           let conclusionRow = conclusionRow(for: turn)
        {
            blocks.append(conclusionBlock(row: conclusionRow, turn: turn, archived: archived))
        }
        return blocks
    }

    private static func compactTierBlocks(
        for turn: AgentTranscriptTurn,
        archived: Bool,
        context: AgentTranscriptProjectionBuildContext
    ) -> [AgentTranscriptRenderBlock] {
        var blocks = requestBlocks(for: turn, archived: archived)
        // Recovery diagnostics sit directly after the request — the notice precedes the
        // turn's summarized work — matching compactedRows, compactedBlocks, and history.
        blocks.append(contentsOf: recoveryDiagnosticBlocks(for: turn, archived: archived))
        let fixedHeaderCount = blocks.count
        let replyInfo = context.replyPresentation
            ? replyPresentationInfo(in: turn, excludingQuiet: context.excludingQuiet, detailedToolTailLimit: 0) : nil
        context.activityReplyBuckets = replyInfo?.buckets ?? [:]
        context.activityToolSlots = replyInfo?.toolSlots ?? [:]
        var emittedConclusionActivityIDs = Set<UUID>()
        for canonicalSpan in turn.responseSpans {
            var span = canonicalSpan
            if context.excludingQuiet, turn.quietLocal != nil {
                span.collapsedSummary = span.quietLocal?.collapsedSummary
            }
            if span.activities.isEmpty {
                if let collapsedSummary = span.collapsedSummary {
                    blocks.append(groupedHistoryBlock(
                        for: [],
                        frozenSummary: collapsedSummary,
                        turn: turn,
                        spanID: span.id,
                        archived: archived,
                        context: context
                    ))
                }
                continue
            }
            let leafBlocks = preparedSpanLeafBlocks(
                for: span, in: turn, archived: archived, context: context,
                emittedConclusionActivityIDs: &emittedConclusionActivityIDs,
                replyIDs: replyInfo?.ids[span.id], repliesPreclassified: replyInfo != nil,
                preorderedActivities: replyInfo?.orderedBySpan[span.id]
            )
            let contentBlocks = leafBlocks.filter { $0.kind != .conclusion }
            let conclusionBlocks = leafBlocks.filter { $0.kind == .conclusion }
            let buckets = context.activityReplyBuckets.isEmpty ? [] : contentBlocks.map { block in
                block.activityIDs.first.flatMap { context.activityReplyBuckets[$0] } ?? 0
            }
            var breaks = Array(buckets.indices.dropFirst().filter { buckets[$0 - 1] != buckets[$0] })
            breaks.append(contentsOf: context.spanConclusionCuts.map(\.index).filter { $0 > 0 && $0 < contentBlocks.count })
            breaks = Array(Set(breaks)).sorted()
            if replyInfo != nil, !context.spanReplyIndices.isEmpty || !breaks.isEmpty {
                let split = AgentTranscriptReplySplitPlan(leafCount: contentBlocks.count, replyIndices: context.spanReplyIndices, breakIndices: breaks)
                var emittedGroup = false
                for segment in split.segments {
                    switch segment {
                    case let .reply(index):
                        blocks.append(contentBlocks[index])
                    case let .group(range):
                        let children = Array(contentBlocks[range])
                        guard let firstID = children.first?.activityIDs.first else { continue }
                        let groupID = emittedGroup ? "\(groupedHistoryBlockID(turnID: turn.id, spanID: span.id)):\(firstID.uuidString.lowercased())" : nil
                        let frozenSummary = emittedGroup ? nil : span.collapsedSummary
                        emittedGroup = true
                        blocks.append(groupedHistoryBlock(for: children, frozenSummary: frozenSummary, groupID: groupID, turn: turn, spanID: span.id, archived: archived, context: context))
                    }
                }
                if !emittedGroup, let frozenSummary = span.collapsedSummary {
                    blocks.append(groupedHistoryBlock(for: [], frozenSummary: frozenSummary, turn: turn, spanID: span.id, archived: archived, context: context))
                }
            } else if !contentBlocks.isEmpty || (context.replyPresentation && span.collapsedSummary != nil) || (context.excludingQuiet && turn.quietLocal != nil && span.quietLocal != nil && span.collapsedSummary != nil) {
                blocks.append(groupedHistoryBlock(
                    for: contentBlocks,
                    frozenSummary: span.collapsedSummary,
                    turn: turn,
                    spanID: span.id,
                    archived: archived,
                    context: context
                ))
            }
            blocks.append(contentsOf: conclusionBlocks)
        }
        if let replyInfo {
            var ranked: [(index: Int, block: AgentTranscriptRenderBlock, ordinal: Int, phase: Int)] = []
            let conclusionOrdinal = turn.conclusionActivityID.flatMap { replyInfo.ordinals[$0] }
            for (index, block) in blocks.dropFirst(fixedHeaderCount).enumerated() {
                let sourceOrdinal = block.activityIDs.compactMap { replyInfo.ordinals[$0] }.min()
                let summaryOnly = block.kind == .groupedHistory && block.activityIDs.isEmpty
                let ordinal = sourceOrdinal ?? (summaryOnly ? conclusionOrdinal : nil) ?? Int.max
                ranked.append((index, block, ordinal, summaryOnly ? -1 : 0))
            }
            ranked.sort { lhs, rhs in
                if lhs.ordinal != rhs.ordinal { return lhs.ordinal < rhs.ordinal }
                if lhs.phase != rhs.phase { return lhs.phase < rhs.phase }
                return lhs.index < rhs.index
            }
            blocks = Array(blocks.prefix(fixedHeaderCount)) + ranked.map(\.block)
        }
        if emittedConclusionActivityIDs.isEmpty,
           let conclusionRow = conclusionRow(for: turn, preserveFullCondensedText: context.excludingQuiet && turn.quietLocal != nil)
        {
            blocks.append(conclusionBlock(row: conclusionRow, turn: turn, archived: archived))
        }
        return blocks
    }

    private static func archivedReplyBlocks(
        for turn: AgentTranscriptTurn,
        archived: Bool,
        context: AgentTranscriptProjectionBuildContext
    ) -> [AgentTranscriptRenderBlock] {
        var blocks = compactedBlocks(for: turn, archived: archived, excludingQuiet: context.excludingQuiet)
        guard turn.responseSpans.contains(where: { !$0.activities.isEmpty }) else { return blocks }
        let info = replyPresentationInfo(in: turn, excludingQuiet: context.excludingQuiet, detailedToolTailLimit: 0)
        for span in turn.responseSpans {
            let ids = info.ids[span.id] ?? []
            for activity in info.orderedBySpan[span.id] ?? [] where ids.contains(activity.id) && activity.id != turn.conclusionActivityID {
                blocks.append(standaloneBlock(for: activity, renderClass: .standaloneAssistant, turn: turn, spanID: span.id, archived: archived))
            }
        }
        return blocks.enumerated().sorted { lhs, rhs in
            let left = blockSequenceIndex(lhs.element), right = blockSequenceIndex(rhs.element)
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map(\.element)
    }

    private static func compactedBlocks(for turn: AgentTranscriptTurn, archived: Bool, excludingQuiet: Bool = false) -> [AgentTranscriptRenderBlock] {
        var blocks = requestBlocks(for: turn, archived: archived)
        // Recovery diagnostics precede the summarized work; emit before the summary
        // block so all surfaces agree on request → diagnostics → summary → conclusion.
        blocks.append(contentsOf: recoveryDiagnosticBlocks(for: turn, archived: archived))
        if let summaryRow = middleSummaryRow(for: turn, excludingQuiet: excludingQuiet) {
            blocks.append(.init(
                id: summaryBlockID(summaryRow.id),
                kind: .middleSummary,
                turnID: turn.id,
                retentionTier: turn.retentionTier,
                rows: [summaryRow],
                isArchived: archived,
                primaryAnchor: summaryAnchor(for: turn.id),
                anchorActivityID: summaryRow.id,
                activityIDs: [summaryRow.id]
            ))
        }
        if let conclusionRow = conclusionRow(for: turn) {
            blocks.append(conclusionBlock(row: conclusionRow, turn: turn, archived: archived))
        }
        return blocks
    }

    private static func visitProjectionActivities(
        _ activities: [AgentTranscriptActivity],
        in turn: AgentTranscriptTurn,
        excludingQuiet: Bool,
        visit: (AgentTranscriptActivity, ActivityRenderClass) -> Void
    ) {
        #if DEBUG
            AgentTranscriptDebugInstrumentation.emitSummaryTraversal(.init(phase: "projection-descriptors", turnID: turn.id, activityCount: activities.count))
        #endif
        for activity in activities {
            guard !(excludingQuiet && turn.quietLocal != nil && activity.quietCheckInWakeID != nil), !isSuppressedActivity(activity) else { continue }
            visit(activity, classify(activity: activity, in: turn))
        }
    }

    private static func classify(activity: AgentTranscriptActivity, in turn: AgentTranscriptTurn) -> ActivityRenderClass {
        if activity.id == turn.conclusionActivityID {
            return .conclusion
        }
        switch activity.itemKind {
        case .assistant, .assistantInline:
            return .standaloneAssistant
        case .toolCall, .toolResult:
            return .standaloneTool
        case .thinking, .system:
            return .standaloneNote
        case .error, .user:
            return .standaloneNote
        }
    }

    private static func fullSpanLeafBlocks(
        for span: AgentTranscriptProviderResponseSpan,
        in turn: AgentTranscriptTurn,
        archived: Bool,
        context: AgentTranscriptProjectionBuildContext,
        emittedConclusionActivityIDs: inout Set<UUID>,
        repliesPreclassified: Bool = false,
        preorderedActivities: [AgentTranscriptActivity]? = nil
    ) -> [AgentTranscriptRenderBlock] {
        let orderedActivities = preorderedActivities ?? activitiesInRenderOrder(span.activities)
        var blocks: [AgentTranscriptRenderBlock] = []
        var leafIsCompanion: [Bool] = []
        var standaloneToolActivities: [AgentTranscriptActivity] = []
        var emittedToolExecutionKeys = Set<String>()

        func flushStandaloneToolActivities() {
            guard !standaloneToolActivities.isEmpty else { return }
            let first = standaloneToolActivities[0]
            leafIsCompanion.append(isComputerUseCompanionLeaf(
                firstActivity: first,
                stableExecutionID: first.toolExecution?.stableExecutionID,
                emittedToolExecutionKeys: &emittedToolExecutionKeys
            ))
            blocks.append(standaloneToolBlock(
                for: standaloneToolActivities,
                turn: turn,
                spanID: span.id,
                archived: archived
            ))
            standaloneToolActivities.removeAll(keepingCapacity: true)
        }

        #if DEBUG
            AgentTranscriptDebugInstrumentation.emitSummaryTraversal(.init(phase: "projection-leaves", turnID: turn.id, activityCount: orderedActivities.count))
        #endif
        for activity in orderedActivities {
            guard !(context.excludingQuiet && turn.quietLocal != nil && activity.quietCheckInWakeID != nil) else { continue }
            if isSuppressedActivity(activity) {
                if context.replyPresentation, !repliesPreclassified,
                   activity.itemKind == .toolCall || activity.itemKind == .toolResult
                {
                    _ = context.replyState.consume(activity)
                }
                continue
            }
            if context.replyPresentation, !repliesPreclassified, context.replyState.consume(activity) {
                context.spanReplyIDs.insert(activity.id)
            }
            let renderClass = classify(activity: activity, in: turn)
            if renderClass == .conclusion {
                flushStandaloneToolActivities()
                if emittedConclusionActivityIDs.insert(activity.id).inserted {
                    blocks.append(conclusionBlock(
                        for: activity,
                        turn: turn,
                        spanID: span.id,
                        archived: archived
                    ))
                    leafIsCompanion.append(false)
                }
                continue
            }

            switch renderClass {
            case .standaloneTool:
                if let first = standaloneToolActivities.first,
                   first.toolExecution?.stableExecutionID == activity.toolExecution?.stableExecutionID,
                   context.activityReplyBuckets[first.id] == context.activityReplyBuckets[activity.id]
                {
                    standaloneToolActivities.append(activity)
                } else {
                    flushStandaloneToolActivities()
                    standaloneToolActivities.append(activity)
                }
            case .standaloneAssistant, .standaloneNote:
                flushStandaloneToolActivities()
                blocks.append(standaloneBlock(
                    for: activity,
                    renderClass: renderClass,
                    turn: turn,
                    spanID: span.id,
                    archived: archived
                ))
                leafIsCompanion.append(false)
            case .conclusion:
                break
            }
        }

        flushStandaloneToolActivities()
        return mergeComputerUseCompanionToolBlocks(
            in: blocks,
            leafIsCompanion: leafIsCompanion,
            turn: turn,
            spanID: span.id,
            archived: archived,
            context: context
        )
    }

    private static func isDisplaylessAssistant(_ activity: AgentTranscriptActivity) -> Bool {
        guard activity.itemKind == .assistant || activity.itemKind == .assistantInline else { return false }
        return !AgentDisplayableText.hasDisplayableBody(activity.text)
    }

    private static func isSuppressedActivity(_ activity: AgentTranscriptActivity) -> Bool {
        isDisplaylessAssistant(activity) || AgentTranscriptToolVisibilityPolicy.shouldSuppressActivity(activity)
    }

    private static func collapseOlderHistory(
        in leafBlocks: [AgentTranscriptRenderBlock],
        span: AgentTranscriptProviderResponseSpan,
        turn: AgentTranscriptTurn,
        spanID: UUID,
        archived: Bool,
        detailedToolTailLimit: Int,
        context: AgentTranscriptProjectionBuildContext
    ) -> [AgentTranscriptRenderBlock] {
        guard !leafBlocks.isEmpty else { return [] }
        guard let plan = groupedHistoryCollapsePlan(
            in: leafBlocks,
            spanID: spanID,
            detailedToolTailLimit: detailedToolTailLimit,
            toolSlots: context.activityToolSlots
        ) else {
            if context.replyPresentation { return leafBlocks }
            let conclusionBlocks = leafBlocks.filter { $0.kind == .conclusion }
            let contentBlocks = leafBlocks.filter { $0.kind != .conclusion }
            return contentBlocks + conclusionBlocks
        }

        if context.replyPresentation {
            var replyIndices = Array(context.spanReplyIndices.prefix { $0 < plan.collapsedPrefix.count })
            let bufferedCount = plan.bufferedLeadingAssistant == nil ? 0 : 1
            let groupedHasReply = replyIndices.contains { $0 >= bufferedCount }
            let bufferedNarration = turn.request != nil && bufferedCount == 1 && replyIndices.first != 0
            let buckets = context.activityReplyBuckets.isEmpty ? [] : plan.collapsedPrefix.map { block in
                block.activityIDs.first.flatMap { context.activityReplyBuckets[$0] } ?? 0
            }
            var breaks = Array(buckets.indices.dropFirst().filter { buckets[$0 - 1] != buckets[$0] })
            breaks.append(contentsOf: context.spanConclusionCuts.map(\.index).filter { $0 > 0 && $0 < plan.collapsedPrefix.count })
            if bufferedCount == 1, !bufferedNarration, !context.spanConclusionCuts.contains(where: { $0.index == 1 }) {
                breaks.removeAll { $0 == 1 }
            }
            breaks = Array(Set(breaks)).sorted()
            if groupedHasReply || bufferedNarration || !breaks.isEmpty {
                if bufferedCount == 1, !bufferedNarration, replyIndices.first != 0 { replyIndices.insert(0, at: 0) }
                let splitPlan = AgentTranscriptReplySplitPlan(leafCount: plan.collapsedPrefix.count, replyIndices: replyIndices, breakIndices: breaks)
                var emittedGroup = false
                var emittedConclusions = Set<String>()
                var visible: [AgentTranscriptRenderBlock] = []
                func emitConclusions(at index: Int) {
                    for cut in context.spanConclusionCuts where cut.index == index {
                        if emittedConclusions.insert(cut.block.id).inserted { visible.append(cut.block) }
                    }
                }
                for segment in splitPlan.segments {
                    switch segment {
                    case let .reply(index):
                        emitConclusions(at: index)
                        visible.append(plan.collapsedPrefix[index])
                    case let .group(range):
                        emitConclusions(at: range.lowerBound)
                        let children = Array(plan.collapsedPrefix[range])
                        guard let firstID = children.first?.activityIDs.first else { continue }
                        let groupID = emittedGroup
                            ? "\(groupedHistoryBlockID(turnID: turn.id, spanID: spanID)):\(firstID.uuidString.lowercased())"
                            : nil
                        emittedGroup = true
                        let summarySource = bufferedCount == 1 && range.lowerBound == 1 && range.upperBound == plan.collapsedPrefix.count
                            ? plan.collapsedPrefix : nil
                        visible.append(groupedHistoryBlock(
                            for: children,
                            summarySourceBlocks: summarySource,
                            groupID: groupID,
                            turn: turn, spanID: spanID, archived: archived, context: context
                        ))
                    }
                }
                for (index, block) in plan.detailedSuffix.enumerated() {
                    emitConclusions(at: plan.collapsedPrefix.count + index)
                    visible.append(block)
                }
                emitConclusions(at: plan.contentBlocks.count)
                visible.append(contentsOf: plan.conclusionBlocks.filter { !emittedConclusions.contains($0.id) })
                return visible
            }
        }

        var visibleBlocks: [AgentTranscriptRenderBlock] = []
        var emittedConclusions = Set<String>()
        func emitConclusions(at index: Int) {
            guard context.replyPresentation else { return }
            for cut in context.spanConclusionCuts where cut.index == index {
                if emittedConclusions.insert(cut.block.id).inserted { visibleBlocks.append(cut.block) }
            }
        }
        emitConclusions(at: 0)
        if let bufferedLeadingAssistant = plan.bufferedLeadingAssistant {
            visibleBlocks.append(bufferedLeadingAssistant)
        }
        if !plan.groupedPrefix.isEmpty {
            let frozenSummary: AgentTranscriptGroupedHistorySummary? = if !(context.excludingQuiet && turn.quietLocal != nil), let cache = span.fullRenderGroupedHistoryCache,
                                                                          cache.detailedToolTailLimit == detailedToolTailLimit,
                                                                          cache.collapseDigest == plan.collapseDigest,
                                                                          cache.activityRevision == span.activityRevision
            {
                cache.summary
            } else {
                nil
            }
            visibleBlocks.append(groupedHistoryBlock(
                for: plan.groupedPrefix,
                summarySourceBlocks: plan.collapsedPrefix,
                frozenSummary: frozenSummary,
                turn: turn,
                spanID: spanID,
                archived: archived,
                context: context
            ))
        }
        for (index, block) in plan.detailedSuffix.enumerated() {
            emitConclusions(at: plan.collapsedPrefix.count + index)
            visibleBlocks.append(block)
        }
        emitConclusions(at: plan.contentBlocks.count)
        return visibleBlocks + plan.conclusionBlocks.filter { !emittedConclusions.contains($0.id) }
    }

    private static func standaloneBlock(
        for activity: AgentTranscriptActivity,
        renderClass: ActivityRenderClass,
        turn: AgentTranscriptTurn,
        spanID: UUID,
        archived: Bool
    ) -> AgentTranscriptRenderBlock {
        let kind: AgentTranscriptRenderBlockKind = switch renderClass {
        case .standaloneAssistant:
            .standaloneAssistant
        case .standaloneTool:
            .standaloneTool
        case .standaloneNote:
            .standaloneNote
        case .conclusion:
            .standaloneNote
        }
        return .init(
            id: activityBlockID(activity.id, fallback: turn.id),
            kind: kind,
            turnID: turn.id,
            spanID: spanID,
            retentionTier: turn.retentionTier,
            rows: [activity.toItem()],
            isArchived: archived,
            primaryAnchor: semanticAnchor(for: activity.id, in: turn, spanID: spanID),
            anchorActivityID: activity.id,
            activityIDs: [activity.id]
        )
    }

    private static func activityClusterBlock(
        for childBlocks: [AgentTranscriptRenderBlock],
        turn: AgentTranscriptTurn,
        spanID: UUID,
        archived: Bool,
        context: AgentTranscriptProjectionBuildContext,
        isComputerUseCompanionRun: Bool = false
    ) -> AgentTranscriptRenderBlock {
        let rows = childBlocks.flatMap(\.rows)
        let allActivityIDs = childBlocks.flatMap(\.activityIDs)
        let anchorActivityID = allActivityIDs.first
        return .init(
            id: activityBlockID(anchorActivityID, fallback: turn.id),
            kind: .activityCluster,
            turnID: turn.id,
            spanID: spanID,
            retentionTier: turn.retentionTier,
            rows: rows,
            isArchived: archived,
            primaryAnchor: childBlocks.first?.primaryAnchor,
            anchorActivityID: anchorActivityID,
            activityIDs: allActivityIDs,
            clusterSummary: clusterSummary(
                for: rows,
                context: context,
                isComputerUseCompanionRun: isComputerUseCompanionRun,
                logicalRowGroups: isComputerUseCompanionRun ? childBlocks.map(\.rows) : nil
            ),
            defaultPresentation: .collapsed
        )
    }

    private static func standaloneToolBlock(
        for activities: [AgentTranscriptActivity],
        turn: AgentTranscriptTurn,
        spanID: UUID,
        archived: Bool
    ) -> AgentTranscriptRenderBlock {
        let rows = activities.map { $0.toItem() }
        let anchorActivityID = activities.first?.id
        return .init(
            id: activityBlockID(anchorActivityID, fallback: turn.id),
            kind: .standaloneTool,
            turnID: turn.id,
            spanID: spanID,
            retentionTier: turn.retentionTier,
            rows: rows,
            isArchived: archived,
            primaryAnchor: anchorActivityID.map { semanticAnchor(for: $0, in: turn, spanID: spanID) },
            anchorActivityID: anchorActivityID,
            activityIDs: activities.map(\.id)
        )
    }

    private static func groupedHistoryBlock(
        for childBlocks: [AgentTranscriptRenderBlock],
        summarySourceBlocks: [AgentTranscriptRenderBlock]? = nil,
        frozenSummary: AgentTranscriptGroupedHistorySummary? = nil,
        groupID: String? = nil,
        turn: AgentTranscriptTurn,
        spanID: UUID,
        archived: Bool,
        context: AgentTranscriptProjectionBuildContext
    ) -> AgentTranscriptRenderBlock {
        let allActivityIDs = childBlocks.flatMap(\.activityIDs)
        let summaryBlocks = summarySourceBlocks ?? childBlocks
        let presentationSummary = frozenSummary.map(sanitizedGroupedHistorySummaryForPresentation)
        var block = AgentTranscriptRenderBlock(
            id: groupID ?? groupedHistoryBlockID(turnID: turn.id, spanID: spanID),
            kind: .groupedHistory,
            turnID: turn.id,
            spanID: spanID,
            retentionTier: turn.retentionTier,
            rows: [],
            isArchived: archived,
            primaryAnchor: groupID == nil ? groupedHistoryAnchor(for: turn.id, spanID: spanID) : childBlocks.first?.primaryAnchor,
            anchorActivityID: allActivityIDs.first,
            activityIDs: allActivityIDs,
            groupedHistory: .init(
                summary: presentationSummary ?? groupedHistorySummary(
                    for: childBlocks,
                    summarySourceBlocks: summaryBlocks,
                    context: context
                ),
                sections: turn.retentionTier == .full
                    ? groupedHistorySections(
                        for: childBlocks,
                        spanID: spanID,
                        context: context
                    )
                    : []
            ),
            defaultPresentation: .collapsed
        )
        // Full sections already own their children. Only a buffered leading source, excluded
        // from those sections but included in the frozen summary, needs the lightweight helper.
        let summaryOnlyPrefix = summaryBlocks.prefix(max(0, summaryBlocks.count - childBlocks.count))
        block.displaySummaryInputs = (turn.retentionTier == .full ? Array(summaryOnlyPrefix) : childBlocks)
            .map(displaySummaryInput)

        return block
    }

    private static func displaySummaryInput(_ child: AgentTranscriptRenderBlock) -> AgentTranscriptDisplaySummaryInput {
        .init(
            blockID: child.id, kind: child.kind, primaryAnchor: child.primaryAnchor,
            anchorActivityID: child.anchorActivityID, activityIDs: child.activityIDs,
            rows: child.rows.map { row in
                let assistant = row.hasDisplayableAssistantBody
                let thinking = row.kind == .thinking
                return .init(
                    id: row.id,
                    kind: row.kind,
                    hasAssistantBody: assistant,
                    narration: assistant || thinking ? ownedDisplayNarration(row.text) : nil
                )
            }
        )
    }

    private static func conclusionBlock(
        for activity: AgentTranscriptActivity,
        turn: AgentTranscriptTurn,
        spanID: UUID,
        archived: Bool
    ) -> AgentTranscriptRenderBlock {
        .init(
            id: activityBlockID(activity.id, fallback: turn.id),
            kind: .conclusion,
            turnID: turn.id,
            spanID: spanID,
            retentionTier: turn.retentionTier,
            rows: [activity.toItem(isStreaming: false)],
            isArchived: archived,
            primaryAnchor: conclusionAnchor(for: activity.id, turnID: turn.id),
            anchorActivityID: activity.id,
            activityIDs: [activity.id]
        )
    }

    private static func sanitizedGroupedHistorySummaryForPresentation(
        _ summary: AgentTranscriptGroupedHistorySummary
    ) -> AgentTranscriptGroupedHistorySummary {
        let placeholderSanitized = placeholderSanitizedGroupedHistorySummaryForPresentation(summary)
        return retaxedAgentControlGroupedHistorySummaryForPresentation(placeholderSanitized)
    }

    private static func placeholderSanitizedGroupedHistorySummaryForPresentation(
        _ summary: AgentTranscriptGroupedHistorySummary
    ) -> AgentTranscriptGroupedHistorySummary {
        guard let toolSummary = summary.toolSummary,
              !toolSummary.containsFailure,
              !toolSummary.containsWarning
        else {
            return summary
        }
        let placeholderNames = Set(toolSummary.toolNames.filter(AgentTranscriptToolVisibilityPolicy.isPlaceholderToolName))
        let placeholderCount = toolSummary.toolNameCounts.reduce(0) { partial, entry in
            AgentTranscriptToolVisibilityPolicy.isPlaceholderToolName(entry.key) ? partial + entry.value : partial
        }
        guard !placeholderNames.isEmpty || placeholderCount > 0 else { return summary }
        let filteredNames = toolSummary.toolNames.filter { !AgentTranscriptToolVisibilityPolicy.isPlaceholderToolName($0) }
        let filteredCounts = toolSummary.toolNameCounts.filter { !AgentTranscriptToolVisibilityPolicy.isPlaceholderToolName($0.key) }
        let remainingToolCount = max(0, toolSummary.toolCount - max(placeholderCount, placeholderNames.count))
        let filteredToolSummary: AgentTranscriptClusterSummary? = remainingToolCount > 0 || toolSummary.shortNarration != nil
            ? AgentTranscriptClusterSummary(
                toolCount: remainingToolCount,
                toolNames: filteredNames,
                toolNameCounts: filteredCounts,
                toolGroups: ClusterToolCategory.buildGroups(
                    toolNames: filteredCounts.isEmpty ? filteredNames : Array(filteredCounts.keys.sorted()),
                    counts: filteredCounts
                ),
                keyPaths: toolSummary.keyPaths,
                containsRunningWork: toolSummary.containsRunningWork,
                containsFailure: toolSummary.containsFailure,
                containsWarning: toolSummary.containsWarning,
                shortNarration: toolSummary.shortNarration
            )
            : nil
        let hiddenToolCardCount = max(0, summary.hiddenToolCardCount - max(placeholderCount, placeholderNames.count))
        let sanitized = AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: hiddenToolCardCount,
            hiddenAssistantCount: summary.hiddenAssistantCount,
            hiddenProgressCount: summary.hiddenProgressCount,
            hiddenNoteCount: summary.hiddenNoteCount,
            toolSummary: filteredToolSummary
        )
        return AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: sanitized.hiddenToolCardCount,
            hiddenAssistantCount: sanitized.hiddenAssistantCount,
            hiddenProgressCount: sanitized.hiddenProgressCount,
            hiddenNoteCount: sanitized.hiddenNoteCount,
            toolSummary: sanitized.toolSummary,
            collapsedDisplay: AgentTranscriptSummaryTextFormatter.collapsedDisplay(summary: sanitized)
        )
    }

    private static func retaxedAgentControlGroupedHistorySummaryForPresentation(
        _ summary: AgentTranscriptGroupedHistorySummary
    ) -> AgentTranscriptGroupedHistorySummary {
        guard let toolSummary = summary.toolSummary else { return summary }
        let sourceNames = toolSummary.toolNames + Array(toolSummary.toolNameCounts.keys)
        guard sourceNames.contains(where: {
            ClusterToolCategory.classification(forNormalizedToolName: $0).family == .agentControl
        }) else {
            return summary
        }

        let groupSourceNames = toolSummary.toolNameCounts.isEmpty
            ? toolSummary.toolNames
            : Array(toolSummary.toolNameCounts.keys.sorted())
        let retaxedToolGroups = ClusterToolCategory.buildGroups(
            toolNames: groupSourceNames,
            counts: toolSummary.toolNameCounts
        )
        let retaxedToolSummaryBase = AgentTranscriptClusterSummary(
            toolCount: toolSummary.toolCount,
            toolNames: toolSummary.toolNames,
            toolNameCounts: toolSummary.toolNameCounts,
            toolGroups: retaxedToolGroups,
            keyPaths: toolSummary.keyPaths,
            containsRunningWork: toolSummary.containsRunningWork,
            containsFailure: toolSummary.containsFailure,
            containsWarning: toolSummary.containsWarning,
            shortNarration: toolSummary.shortNarration
        )
        let retaxedToolSummary = AgentTranscriptClusterSummary(
            toolCount: retaxedToolSummaryBase.toolCount,
            toolNames: retaxedToolSummaryBase.toolNames,
            toolNameCounts: retaxedToolSummaryBase.toolNameCounts,
            toolGroups: retaxedToolSummaryBase.toolGroups,
            keyPaths: retaxedToolSummaryBase.keyPaths,
            containsRunningWork: retaxedToolSummaryBase.containsRunningWork,
            containsFailure: retaxedToolSummaryBase.containsFailure,
            containsWarning: retaxedToolSummaryBase.containsWarning,
            shortNarration: retaxedToolSummaryBase.shortNarration,
            collapsedDisplay: AgentTranscriptSummaryTextFormatter.collapsedDisplay(
                for: retaxedToolSummaryBase,
                fallbackCount: retaxedToolSummaryBase.toolCount
            )
        )
        let retaxedSummary = AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: summary.hiddenToolCardCount,
            hiddenAssistantCount: summary.hiddenAssistantCount,
            hiddenProgressCount: summary.hiddenProgressCount,
            hiddenNoteCount: summary.hiddenNoteCount,
            toolSummary: retaxedToolSummary
        )
        return AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: retaxedSummary.hiddenToolCardCount,
            hiddenAssistantCount: retaxedSummary.hiddenAssistantCount,
            hiddenProgressCount: retaxedSummary.hiddenProgressCount,
            hiddenNoteCount: retaxedSummary.hiddenNoteCount,
            toolSummary: retaxedSummary.toolSummary,
            collapsedDisplay: AgentTranscriptSummaryTextFormatter.collapsedDisplay(summary: retaxedSummary)
        )
    }

    private static func groupedHistorySummary(
        for childBlocks: [AgentTranscriptRenderBlock],
        summarySourceBlocks: [AgentTranscriptRenderBlock]? = nil,
        context: AgentTranscriptProjectionBuildContext
    ) -> AgentTranscriptGroupedHistorySummary {
        var hiddenAssistantCount = 0, hiddenProgressCount = 0, hiddenNoteCount = 0, hiddenToolCardCount = 0
        for block in childBlocks {
            if block.kind == .standaloneTool || block.kind == .activityCluster { hiddenToolCardCount += 1 }
            for row in block.rows {
                if row.hasDisplayableAssistantBody { hiddenAssistantCount += 1 }
                if row.kind == .thinking { hiddenProgressCount += 1 }
                if row.kind == .system || row.kind == .error { hiddenNoteCount += 1 }
            }
        }
        let summaryRows = (summarySourceBlocks ?? childBlocks).flatMap(\.rows)
        let summary = AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: hiddenToolCardCount,
            hiddenAssistantCount: hiddenAssistantCount,
            hiddenProgressCount: hiddenProgressCount,
            hiddenNoteCount: hiddenNoteCount,
            toolSummary: clusterSummary(for: summaryRows, context: context)
        )
        return AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: summary.hiddenToolCardCount,
            hiddenAssistantCount: summary.hiddenAssistantCount,
            hiddenProgressCount: summary.hiddenProgressCount,
            hiddenNoteCount: summary.hiddenNoteCount,
            toolSummary: summary.toolSummary,
            collapsedDisplay: AgentTranscriptSummaryTextFormatter.collapsedDisplay(summary: summary)
        )
    }

    private static func groupedHistorySections(
        for childBlocks: [AgentTranscriptRenderBlock],
        spanID: UUID,
        context: AgentTranscriptProjectionBuildContext
    ) -> [AgentTranscriptGroupedSection] {
        guard !childBlocks.isEmpty else { return [] }
        var sections: [AgentTranscriptGroupedSection] = []
        var currentBlocks: [AgentTranscriptRenderBlock] = []

        func flushSection() {
            guard !currentBlocks.isEmpty else { return }
            let kind = groupedSectionKind(for: currentBlocks)
            let firstChildID = currentBlocks.first?.id ?? UUID().uuidString.lowercased()
            let summary = currentBlocks.contains(where: { $0.kind == .standaloneTool })
                ? clusterSummary(for: currentBlocks.flatMap(\.rows), context: context)
                : nil
            let titleAndIcon = groupedSectionTitleAndIcon(kind: kind, sectionSummary: summary)
            sections.append(.init(
                id: "grouped-section:\(spanID.uuidString.lowercased()):\(firstChildID)",
                kind: kind,
                title: titleAndIcon.title,
                icon: titleAndIcon.icon,
                childBlocks: currentBlocks,
                clusterSummary: summary
            ))
            currentBlocks.removeAll(keepingCapacity: true)
        }

        for block in childBlocks {
            if shouldStartNewGroupedSection(currentBlocks: currentBlocks, nextBlock: block) {
                flushSection()
            }
            currentBlocks.append(block)
        }
        flushSection()
        return sections
    }

    private static func shouldStartNewGroupedSection(
        currentBlocks: [AgentTranscriptRenderBlock],
        nextBlock: AgentTranscriptRenderBlock
    ) -> Bool {
        guard let currentBlock = currentBlocks.last else { return false }
        return groupedSectionAffinity(for: currentBlock) != groupedSectionAffinity(for: nextBlock)
    }

    private static func groupedSectionAffinity(for block: AgentTranscriptRenderBlock) -> GroupedSectionAffinity {
        switch block.kind {
        case .standaloneTool, .standaloneAssistant:
            .activity
        case .standaloneNote:
            block.rows.contains(where: { $0.kind == .thinking }) ? .activity : .notes
        case .request, .activityCluster, .groupedHistory, .collapsedHistoryRange, .middleSummary, .conclusion:
            .mixed
        }
    }

    private static func groupedSectionKind(for childBlocks: [AgentTranscriptRenderBlock]) -> AgentTranscriptGroupedSectionKind {
        var containsTools = false
        var containsAssistant = false
        var containsProgress = false
        var containsNotes = false
        var containsMixed = false

        for block in childBlocks {
            switch block.kind {
            case .standaloneTool:
                containsTools = true
            case .standaloneAssistant:
                containsAssistant = true
            case .standaloneNote:
                if block.rows.contains(where: { $0.kind == .thinking }) {
                    containsProgress = true
                } else {
                    containsNotes = true
                }
            case .request, .activityCluster, .groupedHistory, .collapsedHistoryRange, .middleSummary, .conclusion:
                containsMixed = true
            }
        }

        if containsMixed || containsNotes {
            if containsNotes, !containsMixed, !containsTools, !containsAssistant, !containsProgress {
                return .notes
            }
            return .mixed
        }
        if containsTools {
            return .tools
        }
        if containsAssistant, containsProgress {
            return .mixed
        }
        if containsAssistant {
            return .assistant
        }
        if containsProgress {
            return .progress
        }
        return .mixed
    }

    private enum GroupedSectionAffinity {
        case activity
        case notes
        case mixed
    }

    private static func groupedSectionTitleAndIcon(
        kind: AgentTranscriptGroupedSectionKind,
        sectionSummary: AgentTranscriptClusterSummary?
    ) -> (title: String?, icon: String?) {
        switch kind {
        case .assistant:
            return ("Assistant updates", "text.bubble")
        case .tools:
            let title = AgentTranscriptSummaryTextFormatter.summaryTitle(for: sectionSummary, fallbackCount: 0, fallbackTitle: "Earlier activity")
            return (title, "folder")
        case .progress:
            return ("Progress", "clock.arrow.trianglehead.counterclockwise.rotate.90")
        case .notes:
            return ("Notes", "info.circle")
        case .mixed:
            return ("Earlier activity", "square.stack.3d.down.right")
        }
    }

    private static func clusterSummary(
        for rows: [AgentChatItem],
        context: AgentTranscriptProjectionBuildContext,
        isComputerUseCompanionRun: Bool = false,
        logicalRowGroups: [[AgentChatItem]]? = nil
    ) -> AgentTranscriptClusterSummary? {
        guard !rows.isEmpty else { return nil }
        let shortNarration = latestNarrationText(from: rows).flatMap(AgentTranscriptSummaryTextFormatter.displayNarration)
        // Group summaries can include a buffered assistant omitted from their sections.
        // Only tool rows and displayed narration affect this aggregate, so share it
        // across those views instead of normalizing/grouping the same tools twice.
        let cacheKey = ClusterSummaryCacheKey(
            rowIDs: rows.indices.compactMap { index in
                let kind = rows[index].kind
                return kind == .toolCall || kind == .toolResult ? rows[index].id : nil
            },
            isComputerUseCompanionRun: isComputerUseCompanionRun,
            narrationUTF8: shortNarration.map { Array($0.utf8) }
        )
        if let cached = context.clusterSummaryByRowIDs[cacheKey] {
            return cached
        }
        // Companion clusters preserve the merger's logical grouping: one leaf is one
        // execution even when rows re-derive distinct IDs (e.g. nil invocationID).
        // Every other caller groups rows by the derived stable execution ID.
        // Sort integer indices, never tuples containing a full AgentChatItem. In
        // unoptimized builds a comparator's .last/subscript copies and retains all
        // of that row's payload and attribution fields on every comparison.
        var rowOrders: [(sequenceIndex: Int, timestamp: Date, id: UUID)] = []
        var executions: [AgentTranscriptToolExecution] = []
        func appendExecution(for row: borrowing AgentChatItem) -> Int? {
            guard let execution = AgentTranscriptToolNormalizer.toolExecution(
                for: row, context: context.processingContext
            ) else { return nil }
            let index = executions.count
            rowOrders.append((row.sequenceIndex, row.timestamp, row.id))
            executions.append(execution)
            return index
        }
        var groups: [[Int]]
        if let logicalRowGroups {
            groups = logicalRowGroups.map { rows in rows.indices.compactMap { appendExecution(for: rows[$0]) } }
        } else {
            var byExecutionID: [String: [Int]] = [:]
            for rowIndex in rows.indices {
                guard let index = appendExecution(for: rows[rowIndex]) else { continue }
                byExecutionID[executions[index].stableExecutionID, default: []].append(index)
            }
            groups = Array(byExecutionID.values)
        }
        groups = groups.map { indices in
            indices.sorted { lhs, rhs in
                let left = rowOrders[lhs], right = rowOrders[rhs]
                if left.sequenceIndex == right.sequenceIndex {
                    return left.timestamp < right.timestamp
                }
                return left.sequenceIndex < right.sequenceIndex
            }
        }
        if logicalRowGroups == nil {
            groups.sort { lhs, rhs in
                guard let leftIndex = lhs.last else { return false }
                guard let rightIndex = rhs.last else { return true }
                let left = rowOrders[leftIndex], right = rowOrders[rightIndex]
                if left.sequenceIndex == right.sequenceIndex {
                    if left.timestamp == right.timestamp {
                        return left.id.uuidString < right.id.uuidString
                    }
                    return left.timestamp < right.timestamp
                }
                return left.sequenceIndex < right.sequenceIndex
            }
        }
        let toolExecutions = groups.compactMap { indices -> AgentTranscriptToolExecution? in
            guard let last = indices.last else { return nil }
            return indices.dropLast().reduce(executions[last]) { partial, index in
                mergedToolExecutionMetadata(partial, with: executions[index])
            }
        }
        let renderedSummary = AgentTranscriptSummaryTextFormatter.clusterSummary(
            executions: toolExecutions,
            shortNarration: shortNarration,
            semanticOverride: isComputerUseCompanionRun ? .computerUse : nil,
            processingContext: context.processingContext
        )
        context.clusterSummaryByRowIDs[cacheKey] = renderedSummary
        return renderedSummary
    }

    private static func ownedDisplayNarration(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = String(trimmed.prefix(122))
        // The sanitizer only removes NUL Characters. Once the sanitized prefix has more than
        // 120 graphemes, its first 120 boundaries are closed regardless of later input. Otherwise
        // NUL removal may join graphemes or leave too few, so preserve the full-input formatter.
        let input = prefix.sanitizedForDisplay.count > 120 ? prefix : trimmed
        guard let narration = AgentTranscriptSummaryTextFormatter.displayNarration(input) else { return nil }
        // A new bounded UTF-8 buffer, never a Substring/full-body storage reference. Character
        // truncation is the existing policy; UTF-8 byte size is measured, not assumed to be 120.
        return String(decoding: Array(narration.utf8), as: UTF8.self)
    }

    private static func latestNarrationText(from rows: [AgentChatItem]) -> String? {
        let latestAssistantText = rows.reversed().first(where: {
            $0.hasDisplayableAssistantBody
        })?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let latestAssistantText {
            return latestAssistantText
        }

        let latestThinkingText = rows.reversed().first(where: {
            $0.kind == .thinking
        })?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let latestThinkingText, !latestThinkingText.isEmpty {
            return latestThinkingText
        }
        return nil
    }

    private static func middleSummaryRow(for turn: AgentTranscriptTurn, excludingQuiet: Bool = false) -> AgentChatItem? {
        guard let summary = turn.summary,
              let text = summary.middleSummaryText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else {
            return nil
        }
        let requestSequence: Int
        let conclusionSequence: Int
        if excludingQuiet, turn.quietLocal != nil {
            // Local summary ordering uses the same retained ordinary source coordinates as
            // exact member removal. The conclusion row itself may still synthesize its
            // documented canonical-tail identity. Fold stamp checks into this existing
            // coordinate-selection pass, without flattened source copies or sizing changes.
            var firstSequence: Int?
            var lastSequence: Int?
            var retainedConclusionSequence: Int?
            for span in turn.responseSpans {
                for activity in span.activities where activity.quietCheckInWakeID == nil {
                    if firstSequence == nil {
                        firstSequence = activity.sequenceIndex
                    }
                    lastSequence = activity.sequenceIndex
                    if activity.id == turn.conclusionActivityID {
                        retainedConclusionSequence = activity.sequenceIndex
                    }
                }
            }
            requestSequence = turn.request?.sequenceIndex ?? firstSequence ?? 0
            conclusionSequence = retainedConclusionSequence ?? max(turn.request?.sequenceIndex ?? 0, (lastSequence ?? 0) + 1)
        } else {
            requestSequence = turn.request?.sequenceIndex ?? (turn.allActivities.first?.sequenceIndex ?? 0)
            conclusionSequence = conclusionRow(for: turn)?.sequenceIndex ?? (turn.allActivities.last?.sequenceIndex ?? requestSequence + 1)
        }
        let sequenceIndex = min(conclusionSequence - 1, requestSequence + 1)
        return AgentChatItem(
            id: summary.middleSummaryItemID,
            timestamp: turn.completedAt ?? turn.lastActivityAt ?? turn.startedAt,
            kind: .system,
            text: text,
            sequenceIndex: max(sequenceIndex, requestSequence),
            isStreaming: false
        )
    }

    private static func conclusionRow(for turn: AgentTranscriptTurn, preserveFullCondensedText: Bool = false) -> AgentChatItem? {
        if let conclusionActivityID = turn.conclusionActivityID,
           let activity = turn.allActivities.first(where: { $0.id == conclusionActivityID })
        {
            let text: String? = switch turn.retentionTier {
            case .full, .condensed:
                displayableAssistantText(activity.text)
            case .summary, .archived:
                displayableAssistantText(turn.summary?.compactConclusionText)
                    ?? displayableAssistantText(turn.summary?.conclusionText)
                    ?? displayableAssistantText(activity.text)
            }
            if let text {
                return activity.toItem(text: text, isStreaming: false)
            }
        }
        guard let summary = turn.summary,
              let text = (
                  turn.retentionTier == .condensed && preserveFullCondensedText
                      ? displayableAssistantText(summary.conclusionText) ?? displayableAssistantText(summary.compactConclusionText)
                      : displayableAssistantText(summary.compactConclusionText) ?? displayableAssistantText(summary.conclusionText)
              )
        else {
            return nil
        }
        let sequenceIndex = max(turn.request?.sequenceIndex ?? 0, (turn.allActivities.last?.sequenceIndex ?? 0) + 1)
        return AgentChatItem(
            id: AgentTranscriptIO.deterministicConclusionItemID(for: turn.id),
            timestamp: turn.completedAt ?? turn.lastActivityAt ?? turn.startedAt,
            kind: .assistant,
            text: text,
            sequenceIndex: sequenceIndex,
            isStreaming: false
        )
    }

    private static func displayableAssistantText(_ text: String?) -> String? {
        guard let text,
              AgentDisplayableText.hasDisplayableBody(text)
        else {
            return nil
        }
        return text
    }

    private static func registerAnchors(
        for turn: AgentTranscriptTurn,
        blocks: [AgentTranscriptRenderBlock],
        into index: inout [UUID: AgentTranscriptAnchor]
    ) {
        if let request = turn.request {
            index[request.id] = .request(turnID: turn.id)
        }
        for span in turn.responseSpans {
            for activity in span.activities {
                guard !isSuppressedActivity(activity) else { continue }
                if activity.id == turn.conclusionActivityID {
                    index[activity.id] = .conclusion(turnID: turn.id, activityID: activity.id)
                } else {
                    index[activity.id] = .activity(turnID: turn.id, spanID: span.id, activityID: activity.id)
                }
            }
        }
        // A compacted conclusion can be a synthetic row with the original source anchor even
        // after its activity leaves the canonical suffix. Retention/reload proof uses this same
        // existing index; neither the synthetic row nor its represented source is a pending wake.
        for block in blocks where block.kind == .conclusion {
            guard let anchor = block.primaryAnchor, case let .conclusion(_, sourceID) = anchor else { continue }
            index[sourceID] = anchor
            for row in block.rows {
                index[row.id] = anchor
            }
        }
        if let summary = turn.summary,
           blocks.contains(where: { $0.rows.contains(where: { $0.id == summary.middleSummaryItemID }) })
        {
            index[summary.middleSummaryItemID] = .summary(turnID: turn.id)
        }
    }

    private static func registerBlockAnchors(
        for turn: AgentTranscriptTurn,
        blocks: [AgentTranscriptRenderBlock],
        replyPresentation: Bool,
        into index: inout [AgentTranscriptAnchor: String]
    ) {
        for block in blocks {
            if let primaryAnchor = block.primaryAnchor {
                index[primaryAnchor] = block.id
            }
            guard let spanID = block.spanID else { continue }
            if block.kind == .groupedHistory {
                let anchor = groupedHistoryAnchor(for: turn.id, spanID: spanID)
                if index[anchor] == nil {
                    index[anchor] = block.id
                }
            }
            for activityID in block.activityIDs {
                index[semanticAnchor(for: activityID, in: turn, spanID: spanID)] = block.id
            }
        }

        switch turn.retentionTier {
        case .full:
            return
        case .condensed, .summary:
            let groupedHistoryBlockIDBySpan: [UUID: String] = Dictionary(
                blocks.compactMap { block -> (UUID, String)? in
                    guard block.kind == .groupedHistory, let spanID = block.spanID else { return nil }
                    return (spanID, block.id)
                }, uniquingKeysWith: { first, _ in first }
            )
            let firstGroupedHistoryBlockID = blocks.first(where: { $0.kind == .groupedHistory })?.id
            let conclusionBlockID = blocks.first(where: { $0.kind == .conclusion })?.id
            let requestBlockID = blocks.first(where: { $0.kind == .request })?.id
            let fallbackBlockID = firstGroupedHistoryBlockID ?? conclusionBlockID ?? requestBlockID
            guard let fallbackBlockID else { return }

            if let firstGroupedHistoryBlockID {
                index[summaryAnchor(for: turn.id)] = firstGroupedHistoryBlockID
            }

            for span in turn.responseSpans {
                let spanBlockID = groupedHistoryBlockIDBySpan[span.id] ?? fallbackBlockID
                index[groupedHistoryAnchor(for: turn.id, spanID: span.id)] = spanBlockID
                for activity in span.activities {
                    guard !isSuppressedActivity(activity) else { continue }
                    if activity.id == turn.conclusionActivityID {
                        index[conclusionAnchor(for: activity.id, turnID: turn.id)] = conclusionBlockID ?? spanBlockID
                    } else {
                        let anchor = semanticAnchor(for: activity.id, in: turn, spanID: span.id)
                        if !replyPresentation || index[anchor] == nil { index[anchor] = spanBlockID }
                    }
                }
            }
        case .archived:
            let summaryBlockID = blocks.first(where: { $0.kind == .middleSummary })?.id
            let conclusionBlockID = blocks.first(where: { $0.kind == .conclusion })?.id
            let requestBlockID = blocks.first(where: { $0.kind == .request })?.id
            let fallbackBlockID = summaryBlockID ?? conclusionBlockID ?? requestBlockID
            guard let fallbackBlockID else { return }

            for span in turn.responseSpans {
                for activity in span.activities {
                    guard !isSuppressedActivity(activity) else { continue }
                    if activity.id == turn.conclusionActivityID {
                        index[conclusionAnchor(for: activity.id, turnID: turn.id)] = conclusionBlockID ?? fallbackBlockID
                    } else {
                        let anchor = semanticAnchor(for: activity.id, in: turn, spanID: span.id)
                        if !replyPresentation || index[anchor] == nil { index[anchor] = summaryBlockID ?? fallbackBlockID }
                    }
                }
            }
        }
    }
}

package enum AgentTranscriptAnalyticsBuilder {
    private struct ReadFileDisplayPathReply: Decodable {
        let displayPath: String?

        private enum CodingKeys: String, CodingKey {
            case content
            case totalLines = "total_lines"
            case firstLine = "first_line"
            case lastLine = "last_line"
            case displayPath = "display_path"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // Validate the required read-file fields so an unrelated nested object cannot mask a valid outer reply.
            _ = try container.decode(String.self, forKey: .content)
            _ = try container.decode(Int.self, forKey: .totalLines)
            _ = try container.decode(Int.self, forKey: .firstLine)
            _ = try container.decode(Int.self, forKey: .lastLine)
            displayPath = try container.decodeIfPresent(String.self, forKey: .displayPath)
        }
    }

    package static func build(from transcript: AgentTranscript, selectedAgent: AgentProviderKind?, visitRequest: ((AgentTranscriptRequestAnchor) -> Void)? = nil) -> AgentTranscriptAnalyticsSnapshot {
        var observedReadFiles = Set<String>()
        var latestWorkspaceContextItem: AgentChatItem?
        var latestManageSelectionItem: AgentChatItem?
        var latestContextBuilderItem: AgentChatItem?
        var totalCharacters = 0

        for turn in transcript.turns {
            totalCharacters += turn.request?.text.count ?? 0
            if let request = turn.request {
                visitRequest?(request)
            }
        }

        for activity in transcript.allActivities {
            let row = activity.toItem()
            totalCharacters += row.text.count
            guard row.kind == .toolCall || row.kind == .toolResult,
                  !AgentTranscriptToolVisibilityPolicy.shouldSuppressActivity(activity),
                  let normalizedToolName = AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(row.toolName)?.lowercased()
            else {
                continue
            }
            if row.kind == .toolCall, normalizedToolName == "read_file",
               let args = ToolJSON.decodeArgs(ToolArgsDTOs.ReadFileArgs.self, from: row.toolArgsJSON),
               let path = args.path?.trimmingCharacters(in: .whitespacesAndNewlines),
               !path.isEmpty
            {
                observedReadFiles.insert(path)
            }
            guard row.kind == .toolResult else { continue }
            switch normalizedToolName {
            case "workspace_context":
                latestWorkspaceContextItem = row
            case "manage_selection":
                latestManageSelectionItem = row
            case "context_builder":
                latestContextBuilderItem = row
            case "read_file":
                if let dto = ToolJSON.decodeResult(ReadFileDisplayPathReply.self, from: row.toolResultJSON),
                   let path = dto.displayPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !path.isEmpty
                {
                    observedReadFiles.insert(path)
                }
            default:
                break
            }
        }

        return AgentTranscriptAnalyticsSnapshot(
            observedReadFiles: observedReadFiles,
            latestWorkspaceContextItem: latestWorkspaceContextItem,
            latestManageSelectionItem: latestManageSelectionItem,
            latestContextBuilderItem: latestContextBuilderItem,
            estimatedTranscriptTokens: totalCharacters > 0 ? totalCharacters / 4 : nil,
            selectedAgent: selectedAgent
        )
    }
}
