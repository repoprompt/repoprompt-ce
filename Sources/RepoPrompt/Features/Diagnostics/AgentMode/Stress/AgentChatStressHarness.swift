#if DEBUG
    import Foundation
    import MCP
    import Observation
    import RepoPromptAIContracts
    import RepoPromptCodexProvider
    import RepoPromptDomainRuntime
    import SwiftUI

    struct AgentChatStressTelemetrySnapshot: Codable, Equatable {
        var sampleIndex: Int
        var timestamp: Date
        var tabID: UUID?
        var isPinnedToLiveBottom: Bool
        var userDetachedAutoFollow: Bool
        var canScrollTowardHistory: Bool
        var canScrollTowardLiveBottom: Bool
        var isNearBottom: Bool
        var distanceToBottom: CGFloat
        /// Block the reading-position probe is tracking while detached (nil while following).
        var readingAnchorBlockID: String?
        var lastScrollIntentReason: String?
        var lastSettledBottomReason: String?
        var pendingPinnedBottomSourceDescription: String?
        var hasPendingPinnedBottomFlush: Bool
        var deferredPinnedCorrectionSourceDescription: String?
        var millisecondsSinceLastBottomSettle: Double?
        var scrollIntentCount: Int
        var detachCount: Int
        var repinCount: Int
        var unexpectedPinnedDriftCount: Int
        var maxUnexpectedPinnedDrift: CGFloat
        var unexpectedJumpCount: Int
        var maxUnexpectedJumpMagnitude: CGFloat
        var unexpectedHistoricalExposureCount: Int
        var maxUnexpectedHistoricalExposureBlocksBelowTop: Int
        var lastUnexpectedHistoricalExposureBlockID: String?
        var lastUnexpectedHistoricalExposureKind: String?
        var activeStreamingAssistantCharacterCount: Int
        var activeStreamingAssistantLineCount: Int
        var isLargeStreamingAssistantActive: Bool
        var largeStreamingPinnedJumpCount: Int
        var maxLargeStreamingPinnedJumpMagnitude: CGFloat
        var largeStreamingHistoricalExposureCount: Int
        var maxLargeStreamingHistoricalExposureBlocksBelowTop: Int
        var lastLargeStreamingHistoricalExposureBlockID: String?
        var lastLargeStreamingHistoricalExposureKind: String?
        var detachedJumpCount: Int
        var maxDetachedJumpMagnitude: CGFloat
        /// Times the reading anchor moved more than 1pt with no user scroll input while detached.
        var positionShiftWhileReadingCount: Int
        var maxPositionShiftWhileReading: CGFloat
        /// Programmatic bottom scrolls that executed while the user was detached/reading.
        var snapBackWhileReadingCount: Int
        /// Display-link frame intervals sampled while an assistant row streams.
        var streamingFrameIntervalSampleCount: Int
        var streamingFrameIntervalP50MS: Double?
        var streamingFrameIntervalP95MS: Double?
        var streamingFrameIntervalP99MS: Double?
        var storedDetachedTargetDescription: String?
        var storedDetachedAnchorDescription: String?
        var storedDetachedViewportMinY: CGFloat?
        var detachedAcceptedDriftCount: Int
        var detachedRestoreIntentCount: Int
        var lastDetachedRebaseAction: String?
        var smoothSendScrollCount: Int
        var smoothSendStartCount: Int
        var smoothSendCompletionCount: Int
        var smoothSendFinishedWithoutAnimationCount: Int
        var smoothSendInterruptedCount: Int
        var smoothSendCorrectiveScrollCount: Int
        var lastSmoothSendSettleDurationMS: Double?
        var maxSmoothSendSettleDurationMS: Double?
        var projectionBuildCount: Int
        var projectionPublishCount: Int
        var lastProjectionBuildDurationMS: Double?
        var maxProjectionBuildDurationMS: Double?
        var lastColdLoadProjectionBuildDurationMS: Double?
        var refreshRequestCount: Int
        var refreshCoalescedCount: Int
        var refreshImmediateCount: Int
        var lastRefreshTotalDurationMS: Double?
        var maxRefreshTotalDurationMS: Double?
        var lastImportDurationMS: Double?
        var maxImportDurationMS: Double?
        var incrementalImportAttemptCount: Int
        var incrementalImportSuccessCount: Int
        var incrementalImportFallbackCount: Int
        var frontierReuseAttemptCount: Int
        var frontierReuseSuccessCount: Int
        var frontierReuseFallbackCount: Int
        var lastIncrementalImportDurationMS: Double?
        var maxIncrementalImportDurationMS: Double?
        var lastPayloadCaptureDurationMS: Double?
        var maxPayloadCaptureDurationMS: Double?
        var lastSanitizeDurationMS: Double?
        var maxSanitizeDurationMS: Double?
        var sanitizeReuseAttemptCount: Int
        var sanitizeReuseSuccessCount: Int
        var sanitizeReuseFallbackCount: Int
        var projectionReuseAttemptCount: Int
        var projectionReuseSuccessCount: Int
        var projectionReuseFallbackCount: Int
        var lastSourceItemCount: Int?
        var lastPayloadCaptureScannedItemCount: Int?
        var lastSanitizedActivityCount: Int?
        var lastSanitizeReusedTurnCount: Int?
        var lastProjectionReusedTurnCount: Int?
        var retainedRawPayloadEntryCount: Int
        var retainedRawPayloadTotalBytes: Int
        var coldRestoreStartCount: Int
        var coldRestoreScrollCount: Int
        var coldRestoreCorrectiveScrollCount: Int
        var coldRestoreCompletionCount: Int
        var lastColdRestoreSettleDurationMS: Double?
        var maxColdRestoreSettleDurationMS: Double?
        var manualScrollGestureCount: Int
        var manualScrollEffectCount: Int
        var manualScrollTowardHistoryGestureCount: Int
        var manualScrollTowardHistoryEffectCount: Int
        var manualScrollTowardLiveBottomGestureCount: Int
        var manualScrollTowardLiveBottomEffectCount: Int
        var manualScrollUnknownDirectionCount: Int
        var lastManualScrollDirection: String?
        var lastManualScrollOutcome: String?
        var scrollToBottomTapCount: Int
        var scrollToBottomSuccessCount: Int
        var scrollToBottomNoEffectCount: Int
        var lastScrollToBottomOutcome: String?
        var expandedApplyEditsCardCount: Int
        var expandedApplyEditsDiffPreviewCardCount: Int
        var expandedApplyEditsMarkdownFallbackCardCount: Int
        var expandedApplyPatchCardCount: Int
        var expandedApplyPatchDiffPreviewCardCount: Int
        var expandedApplyPatchMarkdownFallbackCardCount: Int
        var liveBashCardCount: Int
        var expandedLiveBashCardCount: Int
        var completedBashCardCount: Int
        var expandedCompletedBashCardCount: Int
        var latestExpandedHighSignalToolDescription: String?
        var latestExpandedHighSignalRenderMode: String?
        var supportsGeometryMetrics: Bool

        static let empty = AgentChatStressTelemetrySnapshot(
            sampleIndex: 0,
            timestamp: .distantPast,
            tabID: nil,
            isPinnedToLiveBottom: true,
            userDetachedAutoFollow: false,
            canScrollTowardHistory: false,
            canScrollTowardLiveBottom: false,
            isNearBottom: true,
            distanceToBottom: 0,
            readingAnchorBlockID: nil,
            lastScrollIntentReason: nil,
            lastSettledBottomReason: nil,
            pendingPinnedBottomSourceDescription: nil,
            hasPendingPinnedBottomFlush: false,
            deferredPinnedCorrectionSourceDescription: nil,
            millisecondsSinceLastBottomSettle: nil,
            scrollIntentCount: 0,
            detachCount: 0,
            repinCount: 0,
            unexpectedPinnedDriftCount: 0,
            maxUnexpectedPinnedDrift: 0,
            unexpectedJumpCount: 0,
            maxUnexpectedJumpMagnitude: 0,
            unexpectedHistoricalExposureCount: 0,
            maxUnexpectedHistoricalExposureBlocksBelowTop: 0,
            lastUnexpectedHistoricalExposureBlockID: nil,
            lastUnexpectedHistoricalExposureKind: nil,
            activeStreamingAssistantCharacterCount: 0,
            activeStreamingAssistantLineCount: 0,
            isLargeStreamingAssistantActive: false,
            largeStreamingPinnedJumpCount: 0,
            maxLargeStreamingPinnedJumpMagnitude: 0,
            largeStreamingHistoricalExposureCount: 0,
            maxLargeStreamingHistoricalExposureBlocksBelowTop: 0,
            lastLargeStreamingHistoricalExposureBlockID: nil,
            lastLargeStreamingHistoricalExposureKind: nil,
            detachedJumpCount: 0,
            maxDetachedJumpMagnitude: 0,
            positionShiftWhileReadingCount: 0,
            maxPositionShiftWhileReading: 0,
            snapBackWhileReadingCount: 0,
            streamingFrameIntervalSampleCount: 0,
            streamingFrameIntervalP50MS: nil,
            streamingFrameIntervalP95MS: nil,
            streamingFrameIntervalP99MS: nil,
            storedDetachedTargetDescription: nil,
            storedDetachedAnchorDescription: nil,
            storedDetachedViewportMinY: nil,
            detachedAcceptedDriftCount: 0,
            detachedRestoreIntentCount: 0,
            lastDetachedRebaseAction: nil,
            smoothSendScrollCount: 0,
            smoothSendStartCount: 0,
            smoothSendCompletionCount: 0,
            smoothSendFinishedWithoutAnimationCount: 0,
            smoothSendInterruptedCount: 0,
            smoothSendCorrectiveScrollCount: 0,
            lastSmoothSendSettleDurationMS: nil,
            maxSmoothSendSettleDurationMS: nil,
            projectionBuildCount: 0,
            projectionPublishCount: 0,
            lastProjectionBuildDurationMS: nil,
            maxProjectionBuildDurationMS: nil,
            lastColdLoadProjectionBuildDurationMS: nil,
            refreshRequestCount: 0,
            refreshCoalescedCount: 0,
            refreshImmediateCount: 0,
            lastRefreshTotalDurationMS: nil,
            maxRefreshTotalDurationMS: nil,
            lastImportDurationMS: nil,
            maxImportDurationMS: nil,
            incrementalImportAttemptCount: 0,
            incrementalImportSuccessCount: 0,
            incrementalImportFallbackCount: 0,
            frontierReuseAttemptCount: 0,
            frontierReuseSuccessCount: 0,
            frontierReuseFallbackCount: 0,
            lastIncrementalImportDurationMS: nil,
            maxIncrementalImportDurationMS: nil,
            lastPayloadCaptureDurationMS: nil,
            maxPayloadCaptureDurationMS: nil,
            lastSanitizeDurationMS: nil,
            maxSanitizeDurationMS: nil,
            sanitizeReuseAttemptCount: 0,
            sanitizeReuseSuccessCount: 0,
            sanitizeReuseFallbackCount: 0,
            projectionReuseAttemptCount: 0,
            projectionReuseSuccessCount: 0,
            projectionReuseFallbackCount: 0,
            lastSourceItemCount: nil,
            lastPayloadCaptureScannedItemCount: nil,
            lastSanitizedActivityCount: nil,
            lastSanitizeReusedTurnCount: nil,
            lastProjectionReusedTurnCount: nil,
            retainedRawPayloadEntryCount: 0,
            retainedRawPayloadTotalBytes: 0,
            coldRestoreStartCount: 0,
            coldRestoreScrollCount: 0,
            coldRestoreCorrectiveScrollCount: 0,
            coldRestoreCompletionCount: 0,
            lastColdRestoreSettleDurationMS: nil,
            maxColdRestoreSettleDurationMS: nil,
            manualScrollGestureCount: 0,
            manualScrollEffectCount: 0,
            manualScrollTowardHistoryGestureCount: 0,
            manualScrollTowardHistoryEffectCount: 0,
            manualScrollTowardLiveBottomGestureCount: 0,
            manualScrollTowardLiveBottomEffectCount: 0,
            manualScrollUnknownDirectionCount: 0,
            lastManualScrollDirection: nil,
            lastManualScrollOutcome: nil,
            scrollToBottomTapCount: 0,
            scrollToBottomSuccessCount: 0,
            scrollToBottomNoEffectCount: 0,
            lastScrollToBottomOutcome: nil,
            expandedApplyEditsCardCount: 0,
            expandedApplyEditsDiffPreviewCardCount: 0,
            expandedApplyEditsMarkdownFallbackCardCount: 0,
            expandedApplyPatchCardCount: 0,
            expandedApplyPatchDiffPreviewCardCount: 0,
            expandedApplyPatchMarkdownFallbackCardCount: 0,
            liveBashCardCount: 0,
            expandedLiveBashCardCount: 0,
            completedBashCardCount: 0,
            expandedCompletedBashCardCount: 0,
            latestExpandedHighSignalToolDescription: nil,
            latestExpandedHighSignalRenderMode: nil,
            supportsGeometryMetrics: false
        )
    }

    struct AgentChatStressGroupingSnapshot: Codable, Equatable {
        var sampleIndex: Int
        var visibleBlockKindCounts: [String: Int]
        var workingBlockKindCounts: [String: Int]
        var archivedBlockKindCounts: [String: Int]
        var visibleStandaloneToolNameCounts: [String: Int]
        var latestVisibleStandaloneToolNames: [String]
        var latestClusterTitle: String?
        var latestGroupedHistoryTitle: String?
        var latestToolGroupLabels: [String]

        static let empty = AgentChatStressGroupingSnapshot(
            sampleIndex: 0,
            visibleBlockKindCounts: [:],
            workingBlockKindCounts: [:],
            archivedBlockKindCounts: [:],
            visibleStandaloneToolNameCounts: [:],
            latestVisibleStandaloneToolNames: [],
            latestClusterTitle: nil,
            latestGroupedHistoryTitle: nil,
            latestToolGroupLabels: []
        )
    }

    /// DEBUG-only Agent chat stress harness. Off unless the app is launched with
    /// `-RP_AGENT_CHAT_STRESS`; see `AgentChatStressLaunchConfiguration` for the environment
    /// variables, including `RP_AGENT_STRESS_RESTORED_TURNS` for large (e.g. 1000-turn) synthetic
    /// persisted sessions. Telemetry includes reading-position stability
    /// (`positionShiftWhileReadingCount`, `snapBackWhileReadingCount`) and streaming frame-interval
    /// percentiles sampled from a display link.
    @MainActor
    @Observable
    final class AgentChatStressHarness {
        static let forceDetachRequestedNotification = Notification.Name("AgentChatStressHarness.forceDetachRequested")
        enum Status: Equatable {
            case idle
            case bootstrapping
            case running
            case paused
            case failed(String)

            var label: String {
                switch self {
                case .idle:
                    "Idle"
                case .bootstrapping:
                    "Bootstrapping"
                case .running:
                    "Running"
                case .paused:
                    "Paused"
                case let .failed(message):
                    "Failed: \(message)"
                }
            }
        }

        enum MockTranscriptRole {
            case user
            case assistant
            case assistantInline
            case thinking
            case system
        }

        enum ScenarioToolStep {
            case repoPromptTool(
                toolName: String,
                args: [String: Value],
                resultJSON: String,
                isError: Bool
            )
            case liveBash(
                command: String,
                processID: String,
                initialResultJSON: String,
                outputChunks: [String],
                finalResultJSON: String,
                isError: Bool
            )

            static func toolCall(
                _ toolName: String,
                argsJSON: String,
                resultJSON: String,
                isError: Bool = false
            ) -> Self {
                .repoPromptTool(
                    toolName: toolName,
                    args: Value.objectFromJSONString(argsJSON) ?? ["raw": .string(argsJSON)],
                    resultJSON: resultJSON,
                    isError: isError
                )
            }

            static func repoPromptTool(
                _ toolName: String,
                args: [String: Value],
                resultJSON: String,
                isError: Bool = false
            ) -> Self {
                .repoPromptTool(
                    toolName: toolName,
                    args: args,
                    resultJSON: resultJSON,
                    isError: isError
                )
            }
        }

        struct ScenarioBatch {
            let title: String
            let includeUserTurn: Bool
            let userText: String?
            let preamble: [(MockTranscriptRole, String)]
            let toolSteps: [ScenarioToolStep]
            let intermittentMessages: [(MockTranscriptRole, String)]
            let assistantText: String
        }

        struct StreamingOverlapLiveBash {
            let command: String
            let processID: String
            let initialResultJSON: String
            let outputChunks: [String]
            let finalResultJSON: String
        }

        static let finalAssistantOverlapBashAssistantChunkStride = 4
        static let finalAssistantOverlapBashChunkCount = 120

        static let encoder: JSONEncoder = {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            return encoder
        }()

        static let persistedCodexReplayBashFixtureName = "codexlogs-live-bash-test-1-mirrored-deltas.jsonl"
        static let persistedCodexReplayBashFixtureThreadID = "019c81fc-a7bd-7ce1-abe1-cfc05f6bb895"

        let configuration: AgentChatStressLaunchConfiguration
        unowned let agentModeViewModel: AgentModeViewModel
        unowned let promptManager: PromptViewModel
        unowned let workspaceManager: WorkspaceManagerViewModel
        let windowID: Int
        /// Reading-position probe; nil when `RP_AGENT_STRESS_TRACK_READING_POSITION` is off.
        let readingProbe: AgentChatStressReadingProbe?
        let frameIntervalSampler = AgentChatStressFrameIntervalSampler()

        private(set) var status: Status = .idle
        private(set) var telemetry: AgentChatStressTelemetrySnapshot = .empty
        private(set) var grouping: AgentChatStressGroupingSnapshot = .empty
        private(set) var recentEvents: [String] = []

        @ObservationIgnored var targetTabID: UUID?
        @ObservationIgnored var persistedReplaySessionID: UUID?
        @ObservationIgnored var scenarioTask: Task<Void, Never>?
        @ObservationIgnored var scenarioCursor = 0
        @ObservationIgnored var autoStarted = false
        @ObservationIgnored var hasLoggedComposeTabWait = false
        @ObservationIgnored var hasLoggedWorkspaceWait = false

        var usesUrgentMutationRefresh: Bool {
            configuration.mutationRefreshPolicy == .urgentPerMutation
        }

        init(
            configuration: AgentChatStressLaunchConfiguration,
            agentModeViewModel: AgentModeViewModel,
            promptManager: PromptViewModel,
            workspaceManager: WorkspaceManagerViewModel,
            windowID: Int
        ) {
            self.configuration = configuration
            self.agentModeViewModel = agentModeViewModel
            self.promptManager = promptManager
            self.workspaceManager = workspaceManager
            self.windowID = windowID
            readingProbe = configuration.tracksReadingPosition ? AgentChatStressReadingProbe() : nil
        }

        var statusText: String {
            status.label
        }

        var telemetryJSONString: String {
            encode(telemetry) ?? "{}"
        }

        var groupingJSONString: String {
            encode(grouping) ?? "{}"
        }

        var recentEventsText: String {
            recentEvents.joined(separator: "\n")
        }

        func bootstrapIfNeeded(currentTabID: UUID?) {
            guard configuration.autoStart else { return }
            guard status != .bootstrapping, status != .running else { return }
            if let requiredWorkspaceName = configuration.workspaceName,
               workspaceManager.activeWorkspace?.name != requiredWorkspaceName
            {
                if !hasLoggedWorkspaceWait {
                    hasLoggedWorkspaceWait = true
                    note("Waiting for workspace \(requiredWorkspaceName) before auto-start")
                }
                return
            }
            hasLoggedWorkspaceWait = false
            guard let currentTabID = currentTabID ?? promptManager.activeComposeTabID else {
                if !hasLoggedComposeTabWait {
                    hasLoggedComposeTabWait = true
                    note("Waiting for compose tab before auto-start")
                }
                return
            }
            hasLoggedComposeTabWait = false
            autoStarted = true
            start(currentTabID: currentTabID)
        }

        func start(currentTabID: UUID?) {
            scenarioTask?.cancel()
            scenarioCursor = 0
            persistedReplaySessionID = nil
            hasLoggedComposeTabWait = false
            hasLoggedWorkspaceWait = false
            status = .bootstrapping
            note("Starting stress harness")
            scenarioTask = Task { [weak self] in
                guard let self else { return }
                if configuration.scenario == .persistedCodexReplayChurn {
                    await bootstrapPersistedCodexReplayScenario(preferredTabID: currentTabID)
                    return
                }
                if configuration.scenario == .persistedAgentSessionFixture {
                    await bootstrapPersistedAgentSessionFixtureScenario(preferredTabID: currentTabID)
                    return
                }
                let tabID = await resolveTargetTabID(preferred: currentTabID)
                guard !Task.isCancelled else { return }
                guard let tabID else {
                    status = .failed("No compose tab available")
                    note("Unable to acquire a compose tab")
                    return
                }
                targetTabID = tabID
                await agentModeViewModel.testResetStressTranscript(tabID: tabID)
                await agentModeViewModel.testPrepareStressSession(tabID: tabID)
                await seedWarmup(on: tabID)
                beginLoop(on: tabID)
            }
        }

        func pause() {
            scenarioTask?.cancel()
            scenarioTask = nil
            if case .failed = status {
                return
            }
            status = .paused
            note("Paused stress harness")
        }

        func resume(currentTabID: UUID?) {
            guard status == .paused || status == .idle else { return }
            if configuration.scenario == .persistedAgentSessionFixture {
                note("Persisted agent session fixture scenario remains idle")
                status = .paused
                return
            }
            guard let tabID = currentTabID ?? targetTabID else {
                start(currentTabID: currentTabID)
                return
            }
            targetTabID = tabID
            note("Resuming stress harness")
            beginLoop(on: tabID)
        }

        func reset(currentTabID: UUID?) {
            scenarioTask?.cancel()
            scenarioTask = nil
            scenarioCursor = 0
            persistedReplaySessionID = nil
            hasLoggedComposeTabWait = false
            hasLoggedWorkspaceWait = false
            telemetry = .empty
            grouping = .empty
            recentEvents = []
            readingProbe?.reset()
            frameIntervalSampler.reset()
            status = .idle
            note("Reset stress harness")
            Task { [weak self] in
                guard let self else { return }
                if let tabID = await resolveTargetTabID(preferred: currentTabID ?? targetTabID) {
                    targetTabID = tabID
                    await agentModeViewModel.testResetStressTranscript(tabID: tabID)
                }
                if configuration.autoStart {
                    start(currentTabID: currentTabID)
                }
            }
        }

        func recordScrollSnapshot(_ snapshot: AgentChatStressTelemetrySnapshot) {
            telemetry = snapshot
        }

        func recordGroupingSnapshot(_ snapshot: AgentChatStressGroupingSnapshot) {
            grouping = snapshot
        }

        func note(_ message: String) {
            let timestamp = ISO8601DateFormatter().string(from: Date())
            recentEvents.append("[\(timestamp)] \(message)")
            if recentEvents.count > configuration.maxVisibleEventLogEntries {
                recentEvents.removeFirst(recentEvents.count - configuration.maxVisibleEventLogEntries)
            }
        }

        func requestForceDetach() {
            note("Force detach requested from stress panel")
            NotificationCenter.default.post(name: Self.forceDetachRequestedNotification, object: self)
        }

        func resolveTargetTabID(preferred: UUID?) async -> UUID? {
            if let preferred {
                _ = await promptManager.ensureActiveComposeTab(preferred)
                return preferred
            }
            if let current = promptManager.activeComposeTabID {
                return current
            }
            let tab = await promptManager.ensureActiveComposeTab(nil, creationStrategy: .blank, name: "Stress Harness")
            return tab?.id
        }

        func seedWarmup(on tabID: UUID) async {
            guard configuration.warmupTurnCount > 0 else { return }
            for _ in 0 ..< configuration.warmupTurnCount {
                await appendNextBatch(on: tabID, isWarmup: true)
            }
        }

        func beginLoop(on tabID: UUID) {
            scenarioTask?.cancel()
            status = .running
            note("Loop active on tab \(String(tabID.uuidString.prefix(8)))")
            scenarioTask = Task { [weak self] in
                await self?.runScenarioLoop(on: tabID)
            }
        }

        func runScenarioLoop(on tabID: UUID) async {
            while !Task.isCancelled {
                await appendNextBatch(on: tabID, isWarmup: false)
                do {
                    try await Task.sleep(nanoseconds: UInt64(configuration.insertionInterval * 1_000_000_000))
                } catch {
                    break
                }
            }
            if case .running = status {
                status = .paused
            }
        }

        func appendNextBatch(on tabID: UUID, isWarmup: Bool) async {
            if configuration.scenario == .persistedCodexReplayChurn {
                await appendPersistedCodexReplayChurn(on: tabID, isWarmup: isWarmup)
                return
            }
            if configuration.scenario == .assistantMarkdownChurn {
                await appendAssistantMarkdownChurn(on: tabID, isWarmup: isWarmup)
                return
            }
            if configuration.scenario == .assistantMarkdownMegaChurn {
                await appendAssistantMarkdownMegaChurn(on: tabID, isWarmup: isWarmup)
                return
            }
            let batch = scenarioBatches[scenarioCursor % scenarioBatches.count]
            scenarioCursor += 1
            note("Appending batch: \(batch.title)")
            if configuration.scenario == .richToolChurn {
                agentModeViewModel.testSetStressRunState(
                    tabID: tabID,
                    state: .running,
                    statusText: "Rich stress turn running",
                    urgentUIRefresh: usesUrgentMutationRefresh
                )
            }
            if batch.includeUserTurn, let userText = batch.userText {
                agentModeViewModel.testAppendMockTranscriptMessage(
                    tabID: tabID,
                    role: .user,
                    text: userText,
                    urgentUIRefresh: usesUrgentMutationRefresh
                )
            }
            for (role, text) in batch.preamble {
                agentModeViewModel.testAppendMockTranscriptMessage(
                    tabID: tabID,
                    role: role.toViewModelRole,
                    text: text,
                    urgentUIRefresh: usesUrgentMutationRefresh
                )
            }
            for repeatIndex in 0 ..< configuration.toolStepRepeatCount {
                for (stepIndex, step) in batch.toolSteps.enumerated() {
                    await execute(step: step, on: tabID, isWarmup: isWarmup)
                    guard configuration.toolStepRepeatCount > 1,
                          !batch.intermittentMessages.isEmpty,
                          (stepIndex + 1).isMultiple(of: 2) else { continue }
                    let messageIndex = ((repeatIndex * batch.toolSteps.count) + stepIndex) % batch.intermittentMessages.count
                    let message = batch.intermittentMessages[messageIndex]
                    let progressText = configuration.toolStepRepeatCount > 2
                        ? "[pass \(repeatIndex + 1)] \(message.1)"
                        : message.1
                    agentModeViewModel.testAppendMockTranscriptMessage(
                        tabID: tabID,
                        role: message.0.toViewModelRole,
                        text: progressText,
                        urgentUIRefresh: usesUrgentMutationRefresh
                    )
                }
            }
            agentModeViewModel.testAppendMockTranscriptMessage(
                tabID: tabID,
                role: .assistant,
                text: batch.assistantText,
                urgentUIRefresh: usesUrgentMutationRefresh
            )
            if configuration.scenario == .richToolChurn {
                agentModeViewModel.testSetStressRunState(
                    tabID: tabID,
                    state: .completed,
                    statusText: "Rich stress turn complete",
                    urgentUIRefresh: usesUrgentMutationRefresh
                )
            } else {
                agentModeViewModel.testSetStressRunState(
                    tabID: tabID,
                    state: .running,
                    statusText: "Stress harness running",
                    urgentUIRefresh: usesUrgentMutationRefresh
                )
            }
        }

        var scenarioBatches: [ScenarioBatch] {
            switch configuration.scenario {
            case .mixedToolLoop:
                mixedScenarioBatches
            case .richToolChurn, .persistedCodexReplayChurn, .persistedAgentSessionFixture:
                richScenarioBatches
            case .assistantMarkdownChurn, .assistantMarkdownMegaChurn:
                richScenarioBatches
            }
        }

        func execute(step: ScenarioToolStep, on tabID: UUID, isWarmup: Bool) async {
            switch step {
            case let .repoPromptTool(toolName, args, resultJSON, isError):
                if configuration.scenario == .richToolChurn {
                    switch toolName {
                    case "apply_edits":
                        note("payload=applyEditsRich")
                    case "apply_patch":
                        note("payload=applyPatchRich")
                    default:
                        break
                    }
                }
                let invocationID = UUID()
                agentModeViewModel.testSimulateCodexRepoPromptToolCall(
                    tabID: tabID,
                    invocationID: invocationID,
                    toolName: toolName,
                    args: args
                )
                agentModeViewModel.testSimulateCodexRepoPromptToolResult(
                    tabID: tabID,
                    invocationID: invocationID,
                    toolName: toolName,
                    args: args,
                    resultJSON: resultJSON,
                    isError: isError
                )
                if configuration.scenario == .richToolChurn {
                    switch toolName {
                    case "apply_edits":
                        note("payload=applyEditsRichApplied")
                    case "apply_patch":
                        note("payload=applyPatchRichApplied")
                    default:
                        break
                    }
                }
            case let .liveBash(command, processID, initialResultJSON, outputChunks, finalResultJSON, isError):
                let invocationID = UUID()
                let args: [String: Value] = ["cmd": .string(command)]
                note("payload=bashLiveBurst pid=\(processID) chunks=\(outputChunks.count)")
                agentModeViewModel.testSimulateCodexRepoPromptToolCall(
                    tabID: tabID,
                    invocationID: invocationID,
                    toolName: "bash",
                    args: args
                )
                agentModeViewModel.testSimulateCodexRepoPromptToolResult(
                    tabID: tabID,
                    invocationID: invocationID,
                    toolName: "bash",
                    args: args,
                    resultJSON: initialResultJSON,
                    isError: false
                )
                let chunkDelayNanos = richBashChunkDelayNanos(isWarmup: isWarmup)
                for (chunkIndex, chunk) in outputChunks.enumerated() {
                    await agentModeViewModel.testSimulateCodexBashRunningUpdate(
                        tabID: tabID,
                        invocationID: invocationID,
                        processID: processID,
                        appendedOutput: chunk,
                        sealsAssistantBoundary: chunkIndex == 0
                    )
                    if chunkIndex == 0 {
                        note("payload=bashLiveBurstLive pid=\(processID)")
                    }
                    guard chunkDelayNanos > 0 else { continue }
                    try? await Task.sleep(nanoseconds: chunkDelayNanos)
                }
                if chunkDelayNanos > 0 {
                    try? await Task.sleep(nanoseconds: chunkDelayNanos)
                }
                agentModeViewModel.testSimulateCodexRepoPromptToolResult(
                    tabID: tabID,
                    invocationID: invocationID,
                    toolName: "bash",
                    args: args,
                    resultJSON: finalResultJSON,
                    isError: isError
                )
                note("payload=bashLiveBurstCompleted pid=\(processID)")
            }
        }

        func richBashChunkDelayNanos(isWarmup: Bool) -> UInt64 {
            let seconds: TimeInterval = if isWarmup {
                0.015
            } else {
                max(0.11, min(0.14, configuration.insertionInterval * 1.35))
            }
            return UInt64(seconds * 1_000_000_000)
        }

        func bootstrapPersistedCodexReplayScenario(preferredTabID: UUID?) async {
            do {
                guard let playbackTab = await promptManager.createBackgroundComposeTab(
                    strategy: .blank,
                    name: "Stress Persisted Replay"
                ) else {
                    status = .failed("No playback tab available")
                    note("Persisted replay setup failed: unable to create playback tab")
                    return
                }
                let playbackTabID = playbackTab.id
                targetTabID = playbackTabID
                note("persistedCodexReplayPlaybackTabCreated tab=\(String(playbackTabID.uuidString.prefix(8)))")

                let session = makePersistedCodexReplaySession(for: playbackTabID)
                let stagedSession = try await agentModeViewModel.testStagePersistedStressSession(
                    tabID: playbackTabID,
                    agentSession: session
                )
                persistedReplaySessionID = stagedSession.id
                note(
                    "persistedCodexReplayFixturePrepared session=\(String(stagedSession.id.uuidString.prefix(8))) tab=\(String(playbackTabID.uuidString.prefix(8))) items=\(stagedSession.items.count) visibleRows=\(stagedSession.effectiveItemCount)"
                )

                if let preferredTabID, preferredTabID != playbackTabID,
                   preferredTabID == promptManager.activeComposeTabID
                {
                    note("persistedCodexReplayPreservedSourceTab tab=\(String(preferredTabID.uuidString.prefix(8)))")
                }

                await promptManager.switchComposeTab(playbackTabID, focusIntent: .preservesLiveText)
                note("persistedCodexReplaySwitchToPlaybackTab tab=\(String(playbackTabID.uuidString.prefix(8)))")

                guard await waitForPersistedCodexReplayRestore(tabID: playbackTabID) else {
                    status = .failed("Persisted replay restore timed out")
                    note("Persisted replay restore timed out for tab \(String(playbackTabID.uuidString.prefix(8)))")
                    return
                }

                note(
                    "persistedCodexReplayRestoreReady session=\(String(stagedSession.id.uuidString.prefix(8))) tab=\(String(playbackTabID.uuidString.prefix(8)))"
                )
                beginLoop(on: playbackTabID)
            } catch {
                status = .failed("Persisted replay setup failed")
                note("Persisted replay setup failed: \(error.localizedDescription)")
            }
        }

        func waitForPersistedCodexReplayRestore(tabID: UUID) async -> Bool {
            // Default restores keep the original 30 s budget; only explicitly large synthetic sessions
            // (RP_AGENT_STRESS_RESTORED_TURNS) get longer to project and settle.
            let timeout: TimeInterval = configuration.restoredTurnCountOverride.map { min(300, 30 + Double($0) * 0.1) } ?? 30
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                guard !Task.isCancelled else { return false }
                let isActivePlaybackTab = promptManager.activeComposeTabID == tabID && agentModeViewModel.currentTabID == tabID
                let hasHydratedBindings = agentModeViewModel.activeSessionBindingsAreHydrated
                let hasTranscriptContent = !agentModeViewModel.transcriptItems.isEmpty
                let sessionMatches = agentModeViewModel.activeSession?.activeAgentSessionID == persistedReplaySessionID
                let settledTelemetry = telemetry.tabID == tabID
                    && telemetry.coldRestoreStartCount > 0
                    && telemetry.coldRestoreCompletionCount > 0
                    && telemetry.isPinnedToLiveBottom
                    && !telemetry.userDetachedAutoFollow
                    && telemetry.distanceToBottom <= 40
                if isActivePlaybackTab, hasHydratedBindings, hasTranscriptContent, sessionMatches, settledTelemetry {
                    return true
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            return false
        }

        func bootstrapPersistedAgentSessionFixtureScenario(preferredTabID: UUID?) async {
            do {
                guard let fixtureName = configuration.agentSessionFixtureName else {
                    status = .failed("No persisted agent session fixture configured")
                    note("Persisted agent session fixture setup failed: missing fixture name")
                    return
                }
                guard let playbackTab = await promptManager.createBackgroundComposeTab(
                    strategy: .blank,
                    name: "Stress Agent Session Fixture"
                ) else {
                    status = .failed("No playback tab available")
                    note("Persisted agent session fixture setup failed: unable to create playback tab")
                    return
                }
                let playbackTabID = playbackTab.id
                targetTabID = playbackTabID
                note(
                    "persistedAgentSessionFixtureLoading fixture=\(fixtureName) tab=\(String(playbackTabID.uuidString.prefix(8)))"
                )

                let stagedSession = try await agentModeViewModel.testStagePersistedStressSession(
                    tabID: playbackTabID,
                    fixtureNamed: fixtureName,
                    workspaceRootPaths: configuration.workspaceRootPaths
                )
                persistedReplaySessionID = stagedSession.id
                note(
                    "persistedAgentSessionFixturePrepared session=\(String(stagedSession.id.uuidString.prefix(8))) fixture=\(fixtureName) tab=\(String(playbackTabID.uuidString.prefix(8))) items=\(stagedSession.items.count) visibleRows=\(stagedSession.effectiveItemCount)"
                )

                if let preferredTabID, preferredTabID != playbackTabID,
                   preferredTabID == promptManager.activeComposeTabID
                {
                    note("persistedAgentSessionFixturePreservedSourceTab tab=\(String(preferredTabID.uuidString.prefix(8)))")
                }

                await promptManager.switchComposeTab(playbackTabID, focusIntent: .preservesLiveText)
                note("persistedAgentSessionFixtureSwitchToPlaybackTab tab=\(String(playbackTabID.uuidString.prefix(8)))")

                guard await waitForPersistedAgentSessionFixtureRestore(
                    tabID: playbackTabID,
                    sessionID: stagedSession.id
                ) else {
                    status = .failed("Persisted agent session fixture restore timed out")
                    note("Persisted agent session fixture restore timed out for tab \(String(playbackTabID.uuidString.prefix(8)))")
                    return
                }

                note(
                    "persistedAgentSessionFixtureRestoreReady session=\(String(stagedSession.id.uuidString.prefix(8))) fixture=\(fixtureName) tab=\(String(playbackTabID.uuidString.prefix(8)))"
                )
                status = .paused
            } catch {
                status = .failed("Persisted agent session fixture setup failed")
                note("Persisted agent session fixture setup failed: \(error.localizedDescription)")
            }
        }

        func waitForPersistedAgentSessionFixtureRestore(
            tabID: UUID,
            sessionID: UUID
        ) async -> Bool {
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                guard !Task.isCancelled else { return false }
                let isActivePlaybackTab = promptManager.activeComposeTabID == tabID && agentModeViewModel.currentTabID == tabID
                let hasHydratedBindings = agentModeViewModel.activeSessionBindingsAreHydrated
                let hasTranscriptContent = !agentModeViewModel.transcriptItems.isEmpty
                let sessionMatches = agentModeViewModel.activeSession?.activeAgentSessionID == sessionID
                let settledTelemetry = telemetry.tabID == tabID
                    && (telemetry.coldRestoreStartCount ?? 0) > 0
                    && (telemetry.coldRestoreCompletionCount ?? 0) > 0
                    && (telemetry.projectionBuildCount ?? 0) > 0
                    && (telemetry.projectionPublishCount ?? 0) > 0
                    && telemetry.isPinnedToLiveBottom
                    && !telemetry.userDetachedAutoFollow
                    && telemetry.distanceToBottom <= 40
                if isActivePlaybackTab, hasHydratedBindings, hasTranscriptContent, sessionMatches, settledTelemetry {
                    return true
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            return false
        }
    }
#endif
