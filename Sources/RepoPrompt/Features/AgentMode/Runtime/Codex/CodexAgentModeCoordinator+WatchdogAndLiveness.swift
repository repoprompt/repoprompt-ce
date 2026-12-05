import Foundation
import MCP
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
#if canImport(Darwin)
    import Darwin
#endif

@MainActor
extension CodexAgentModeCoordinator {
    func logCodex(_ message: @autoclosure () -> String) {
        AgentModeViewModel.logCodexDebug(message())
    }

    func logCodexTranscriptOrdering(
        _ label: String,
        session: AgentTabSession,
        extra: String = ""
    ) {
        let lastDescription = session.items.last.map(Self.codexTranscriptItemDebugSummary) ?? "none"
        let extraSuffix = extra.isEmpty ? "" : " \(extra)"
        logCodex(
            "[AgentModeVM][CodexOrder] \(label) tab=\(session.tabID) nextSeq=\(session.nextSequenceIndex) items=\(session.items.count) pendingAssistantChars=\(session.pendingAssistantDelta.count) last=\(lastDescription)\(extraSuffix)"
        )
    }

    private static func codexTranscriptItemDebugSummary(_ item: AgentChatItem) -> String {
        let name = item.toolName ?? item.kind.rawValue
        let invocation = item.toolInvocationID?.uuidString ?? "nil"
        return "seq=\(item.sequenceIndex):\(item.kind.rawValue):\(name):inv=\(invocation):stream=\(item.isStreaming)"
    }

    func resetCodexWatchdogState(_ session: AgentTabSession) {
        clearCodexWatchdogOwnedStatus(for: session)
        // Controller replacement can keep the same turn alive; its capacity notice stays shown
        // once. The key names a unique turn, so carrying it across resets never hides a new turn.
        let capacityNoticeTurnKey = session.codexWatchdogState.capacityNoticeTurnKey
        session.codexWatchdogState = .init()
        session.codexWatchdogState.capacityNoticeTurnKey = capacityNoticeTurnKey
    }

    func recordCodexWatchdogProgress(
        for session: AgentTabSession,
        at timestamp: Date = Date()
    ) {
        session.codexWatchdogState.lastProgressAt = timestamp
        session.codexWatchdogState.progressGeneration &+= 1
        session.codexWatchdogState.suppressUntil = nil
        session.codexWatchdogState.lastAmbiguousProbeKind = nil
        session.codexWatchdogState.lastAmbiguousProbeFingerprint = nil
        session.codexWatchdogState.ambiguousActiveProbeCount = 0
        session.codexWatchdogState.activeTurnGrace = nil
        clearCodexWatchdogOwnedStatus(for: session)
        guard session.runState.isActive else {
            return
        }
    }

    func codexWatchdogReferenceDate(for session: AgentTabSession) -> Date {
        session.codexWatchdogState.lastProgressAt
            ?? session.codexLastEventAt
            ?? session.lastUserMessageAt
            ?? session.lastActivityAt
    }

    static let codexStillInProgressStatusText = "Still working — no updates from Codex for 5 min."
    static let codexCapacityRetryNoticeText =
        "Model at capacity. Codex is retrying automatically; this can take several minutes."

    static func codexCapacityRetryStatusText(attempt: Int, maxAttempts: Int) -> String {
        "Model at capacity. Codex retries automatically (\(attempt)/\(maxAttempts))."
    }

    /// How long an unchanged active turn may stay silent before reattach: a silent extension
    /// or a provider capacity backoff. Twice the recovery threshold (600 s in production).
    private var codexActiveTurnGraceInterval: TimeInterval {
        codexStallWatchdogRecoveryThreshold * 2
    }

    /// Codex marks a provider capacity rejection in a retry notice's details
    /// ("Selected model is at capacity. …") or, structurally, as `serverOverloaded`.
    static func isCodexCapacityRetryNotification(
        _ notification: CodexNativeSessionController.ErrorNotification
    ) -> Bool {
        if let details = notification.additionalDetails,
           details.range(of: "selected model is at capacity", options: .caseInsensitive) != nil
        {
            return true
        }
        guard let info = notification.codexErrorInfo else { return false }
        let normalized = info.lowercased().filter { $0 != "_" && $0 != "-" }
        return normalized.contains("serveroverloaded")
    }

    /// Parses Codex's "Reconnecting... n/m" retry notice into its retry number and limit.
    static func codexRetryAttempt(fromReconnectMessage message: String) -> (attempt: Int, maxAttempts: Int)? {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("reconnecting"),
              let range = trimmed.range(of: #"(\d+)\s*/\s*(\d+)"#, options: .regularExpression)
        else {
            return nil
        }
        let parts = trimmed[range].split(separator: "/").map {
            Int($0.trimmingCharacters(in: .whitespaces))
        }
        guard parts.count == 2,
              let attempt = parts[0],
              let maxAttempts = parts[1],
              attempt >= 1,
              attempt <= maxAttempts
        else {
            return nil
        }
        return (attempt, maxAttempts)
    }

    func setCodexWatchdogOwnedStatus(
        _ text: String,
        source: AgentTabSession.RunningStatusSource,
        session: AgentTabSession
    ) {
        setRunningStatus(text, source: source, session: session, urgent: true)
        session.codexWatchdogState.ownedStatusText = text
    }

    /// Removes a watchdog-owned pill unless another status already replaced it.
    private func clearCodexWatchdogOwnedStatus(for session: AgentTabSession) {
        guard let owned = session.codexWatchdogState.ownedStatusText else { return }
        session.codexWatchdogState.ownedStatusText = nil
        if session.runningStatusText == owned {
            setRunningStatus(nil, source: nil, session: session, urgent: true)
        }
    }

    /// Renews the active-turn grace for a provider capacity retry and appends the capacity
    /// notice once per turn. Runs after the event preamble recorded progress.
    func noteCodexCapacityRetry(
        session: AgentTabSession,
        notificationTurnID: String?,
        now: Date = Date()
    ) {
        session.codexWatchdogState.activeTurnGrace = .init(
            until: now.addingTimeInterval(codexActiveTurnGraceInterval),
            reason: .capacityRetry
        )
        recordCodexWatchdogTransition("capacityGraceRenewed", session: session)
        let turnKey = Self.nonEmptyTrimmed(session.codexAuthoritativeActiveTurn?.turnID)
            ?? Self.nonEmptyTrimmed(notificationTurnID)
            ?? session.activeRunAttemptID.map { "attempt:\($0.uuidString)" }
            ?? "run"
        guard session.codexWatchdogState.capacityNoticeTurnKey != turnKey else { return }
        session.codexWatchdogState.capacityNoticeTurnKey = turnKey
        session.appendItem(AgentChatItem.system(
            Self.codexCapacityRetryNoticeText,
            sequenceIndex: session.nextSequenceIndex
        ))
        presentationRuntime.requestUIRefresh(for: session, urgent: true)
        persistenceRuntime?.scheduleSave(for: session)
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    func codexWatchdogAttemptRemainsCurrent(
        session: AgentTabSession,
        controller: any CodexSessionControlling,
        expectedRunID: UUID?,
        expectedRunAttemptID: UUID,
        expectedProgressGeneration: UInt64,
        checkpoint: String
    ) -> Bool {
        guard !Task.isCancelled,
              session.selectedAgent == .codexExec,
              session.runID == expectedRunID,
              session.activeRunAttemptID == expectedRunAttemptID,
              session.runState.isActive,
              session.codexWatchdogState.progressGeneration == expectedProgressGeneration,
              !hasPendingCodexInteraction(for: session),
              let activeController = session.codexController,
              Self.sameCodexControllerInstance(activeController, controller)
        else {
            recordCodexWatchdogTransition(
                "probeSuperseded",
                session: session,
                fields: ["checkpoint": checkpoint]
            )
            return false
        }

        let hardToolReasons = hardLocalToolLivenessReasons(for: session)
        guard hardToolReasons.isEmpty else {
            recordCodexWatchdogProgress(for: session)
            recordCodexWatchdogTransition(
                "toolExempt",
                session: session,
                fields: [
                    "checkpoint": checkpoint,
                    "reasonCount": String(hardToolReasons.count)
                ]
            )
            logCodex(
                "[AgentModeVM][CodexWatchdog] suppressing watchdog at \(checkpoint) for tab \(session.tabID) because strong local tool liveness became active reasons=\(hardToolReasons.joined(separator: ","))"
            )
            return false
        }
        return true
    }

    func shouldSuppressCodexWatchdog(
        for session: AgentTabSession,
        now: Date = Date()
    ) -> Bool {
        guard let suppressUntil = session.codexWatchdogState.suppressUntil else {
            return false
        }
        if now < suppressUntil {
            return true
        }
        session.codexWatchdogState.suppressUntil = nil
        return false
    }

    private func hasActiveRepoPromptTools(for session: AgentTabSession) -> Bool {
        guard let runID = session.runID else {
            return false
        }
        return activeToolQuery(runID)
    }

    private func hasActiveAgentRunWaits(for session: AgentTabSession) -> Bool {
        guard let runID = session.runID else {
            return false
        }
        return activeAgentRunWaitQuery(runID)
    }

    func hasPendingCodexInteraction(for session: AgentTabSession) -> Bool {
        session.pendingApproval != nil
            || session.hasPendingCodexHookReviewWait
            || session.pendingPermissionsRequest != nil
            || session.pendingMCPElicitationRequest != nil
            || !session.queuedMCPElicitationRequests.isEmpty
            || session.pendingUserInputRequest != nil
            || !session.queuedUserInputRequests.isEmpty
            || session.runState == .waitingForApproval
    }

    @discardableResult
    func clearCodexPendingInteractions(in session: AgentTabSession) -> Bool {
        let didClear = session.pendingApproval != nil
            || session.hasPendingCodexHookReviewWait
            || session.pendingPermissionsRequest != nil
            || session.pendingMCPElicitationRequest != nil
            || !session.queuedMCPElicitationRequests.isEmpty
            || session.pendingUserInputRequest != nil
            || !session.queuedUserInputRequests.isEmpty
        session.pendingApproval = nil
        if session.hasActiveCodexHookGateOperation {
            session.resetCodexHookGateBinding()
        }
        session.pendingPermissionsRequest = nil
        session.pendingMCPElicitationRequest = nil
        session.queuedMCPElicitationRequests.removeAll()
        session.pendingUserInputRequest = nil
        session.queuedUserInputRequests.removeAll()
        return didClear
    }

    private func pendingCodexInteractionMatches(turnID: String, session: AgentTabSession) -> Bool {
        session.pendingApproval?.turnID == turnID
            || session.pendingPermissionsRequest?.turnID == turnID
            || session.pendingMCPElicitationRequest?.turnID == turnID
            || session.queuedMCPElicitationRequests.contains { $0.turnID == turnID }
            || session.pendingUserInputRequest?.turnID == turnID
            || session.queuedUserInputRequests.contains { $0.turnID == turnID }
    }

    func clearStaleCodexPendingInteractionsForNewTurn(
        _ turnID: String?,
        session: AgentTabSession
    ) {
        // Hook approval is a controller-binding startup gate, not a turn-scoped
        // server request. A turnStarted event must never stale-match or clear it.
        guard !session.hasPendingCodexHookReviewWait,
              let turnID,
              hasPendingCodexInteraction(for: session),
              !pendingCodexInteractionMatches(turnID: turnID, session: session)
        else {
            return
        }
        guard clearCodexPendingInteractions(in: session) else { return }
        AgentSessionInteractionRuntime.reconcileInteractiveRunState(session)
        mcpRuntime?.handleObservedMCPStateChange(for: session)
        handleRunInteractionStateChange(for: session, reason: .pendingQuestionCancelled)
        logCodex("[AgentModeVM][CodexUI] cleared stale pending Codex interactions for tab \(session.tabID) before new turn \(turnID)")
    }

    func isCodexHookApprovalStrictModeEnabled(workspaceID: UUID?) -> Bool {
        codexHookApprovalSettings.codexHookApprovalStrictModeEnabled(workspaceID: workspaceID)
    }

    func isCodexHookApprovalStrictModeEnabled(for session: AgentTabSession) -> Bool {
        guard let workspaceID = session.persistentSessionBindingIdentity?.workspaceID else { return true }
        return isCodexHookApprovalStrictModeEnabled(workspaceID: workspaceID)
    }

    private func codexHookExecutionCWD(for session: AgentTabSession) -> String {
        if let path = session.codexControllerWorkspacePaths?.executionDirectory,
           !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return path
        }
        if let paths = try? runtimeWorkspacePathsProvider(session),
           let path = paths.executionDirectory,
           !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return path
        }
        return "<execution-cwd-unavailable>"
    }

    func gateFirstTurnForProjectHooks(
        session: AgentTabSession,
        controller: any CodexSessionControlling
    ) async throws -> UUID? {
        guard let interactions else { throw AgentCodexHookReviewResolutionError.staleWriter }
        let command = try interactions.codexHookCommand(for: session)
        return try await interactions.gateFirstTurnForProjectHooks(
            command: command, controller: controller, executionCWD: codexHookExecutionCWD(for: session)
        )
    }

    static func isCodexWaitingOnUserInputFlag(_ flag: String) -> Bool {
        let normalized = normalizedCodexActiveFlag(flag)
        return normalized.contains("waiting")
            && normalized.contains("user")
            && normalized.contains("input")
    }

    static func isCodexWaitingOnApprovalFlag(_ flag: String) -> Bool {
        let normalized = normalizedCodexActiveFlag(flag)
        return normalized.contains("waiting")
            && normalized.contains("approval")
    }

    private static func normalizedCodexActiveFlag(_ flag: String) -> String {
        flag
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .lowercased()
    }

    func reconcileCodexReportedWaitingFlags(
        _ activeFlags: [String],
        session: AgentTabSession
    ) {
        guard session.runState.isActive else { return }
        if activeFlags.contains(where: Self.isCodexWaitingOnUserInputFlag),
           session.pendingUserInputRequest == nil,
           session.queuedUserInputRequests.isEmpty
        {
            setRunningStatus("Codex reports it is waiting for user input…", source: .transport, session: session, urgent: true)
            return
        }
        if activeFlags.contains(where: Self.isCodexWaitingOnApprovalFlag),
           session.pendingApproval == nil,
           !session.hasPendingCodexHookReviewWait,
           session.pendingPermissionsRequest == nil,
           session.pendingMCPElicitationRequest == nil,
           session.queuedMCPElicitationRequests.isEmpty,
           session.runState != .waitingForApproval
        {
            setRunningStatus("Codex reports it is waiting for approval…", source: .transport, session: session, urgent: true)
        }
    }

    func isRepoPromptTrackerToolName(_ toolName: String) -> Bool {
        guard let toolName = AgentToolNamePolicy.accepted(toolName) else { return false }
        if AgentToolTrackingSupport.isRepoPromptTool(toolName) {
            return true
        }
        let normalized = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let server = MCPIntegrationHelper.repoPromptMCPServerName.lowercased()
        return normalized.hasPrefix("mcp__\(server)__")
            || normalized.hasPrefix("mcp_\(server)__")
            || normalized.hasPrefix("\(server)__")
            || normalized.hasPrefix("\(server)_")
    }

    static func canonicalNativeToolFallbackSignature(
        toolName: String,
        argsJSON: String?
    ) -> String {
        let normalizedToolName = normalizedExternalToolName(toolName) ?? toolName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let canonicalArgs: String = {
            guard let trimmedArgs = argsJSON?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmedArgs.isEmpty
            else {
                return ""
            }
            guard let data = trimmedArgs.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let pretty = JSONDictionaryHelpers.prettyJSONString(from: object, sortedKeys: true)
            else {
                return trimmedArgs
            }
            return pretty.trimmingCharacters(in: .whitespacesAndNewlines)
        }()
        return normalizedToolName + "\n" + canonicalArgs
    }

    private static func matchingNativeToolLivenessKey(
        in state: NativeToolLivenessState,
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?
    ) -> NativeToolLivenessState.Key? {
        if let invocationID {
            return state.inFlight.first(where: { $0.key.invocationID == invocationID })?.key
        }
        let fallbackSignature = canonicalNativeToolFallbackSignature(toolName: toolName, argsJSON: argsJSON)
        let candidate = state.inFlight
            .filter { $0.key.fallbackSignature == fallbackSignature }
            .max { lhs, rhs in lhs.value.lastSignalAt < rhs.value.lastSignalAt }
        return candidate?.key
    }

    private static func matchingNativeToolLivenessKeyForRunningSignal(
        in state: NativeToolLivenessState,
        invocationID: UUID?,
        processID: String?
    ) -> NativeToolLivenessState.Key? {
        if let invocationID,
           let exact = state.inFlight.first(where: { $0.key.invocationID == invocationID })?.key
        {
            return exact
        }
        if let processID,
           let exact = state.inFlight.first(where: { $0.value.processID == processID })?.key
        {
            return exact
        }
        let bashCandidates = state.inFlight.filter {
            normalizedExternalToolName($0.value.toolName) == "bash"
        }
        guard !bashCandidates.isEmpty else {
            return nil
        }
        if bashCandidates.count == 1 {
            return bashCandidates.first?.key
        }
        let candidate = bashCandidates.max { lhs, rhs in
            lhs.value.lastSignalAt < rhs.value.lastSignalAt
        }
        return candidate?.key
    }

    func clearCodexNativeToolLiveness(_ session: AgentTabSession) {
        session.codexNativeToolLiveness = .init()
    }

    func currentAuthoritativeNativeToolTurnID(
        for session: AgentTabSession
    ) -> String? {
        guard let identity = session.codexAuthoritativeActiveTurn,
              authoritativeCodexTurnIsCurrent(identity, session: session)
        else {
            return nil
        }
        return identity.turnID
    }

    func noteCodexNativeToolCall(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        session: AgentTabSession,
        at timestamp: Date
    ) {
        // RepoPrompt MCP calls are included: Codex can start one before the app registers it
        // as an active tool, and only this span lets a probe corroborate it as in flight.
        let key = Self.matchingNativeToolLivenessKey(
            in: session.codexNativeToolLiveness,
            toolName: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON
        ) ?? NativeToolLivenessState.Key(
            invocationID: invocationID,
            fallbackSignature: Self.canonicalNativeToolFallbackSignature(toolName: toolName, argsJSON: argsJSON)
        )
        let existing = session.codexNativeToolLiveness.inFlight[key]
        session.codexNativeToolLiveness.inFlight[key] = .init(
            toolName: toolName,
            turnID: existing?.turnID ?? currentAuthoritativeNativeToolTurnID(for: session),
            startedAt: existing?.startedAt ?? timestamp,
            lastSignalAt: timestamp,
            processID: existing?.processID,
            sawRunningUpdate: existing?.sawRunningUpdate ?? false
        )
    }

    func noteCodexNativeToolRunningSignal(
        invocationID: UUID?,
        processID: String?,
        session: AgentTabSession,
        at timestamp: Date
    ) {
        let key = Self.matchingNativeToolLivenessKeyForRunningSignal(
            in: session.codexNativeToolLiveness,
            invocationID: invocationID,
            processID: processID
        ) ?? {
            guard invocationID != nil else { return nil }
            return NativeToolLivenessState.Key(
                invocationID: invocationID,
                fallbackSignature: "bash\ninvocation:\(invocationID?.uuidString ?? "nil")"
            )
        }()
        guard let key else { return }
        let existing = session.codexNativeToolLiveness.inFlight[key]
        let normalizedProcessID = processID?.trimmingCharacters(in: .whitespacesAndNewlines)
        session.codexNativeToolLiveness.inFlight[key] = .init(
            toolName: existing?.toolName ?? "bash",
            turnID: existing?.turnID ?? currentAuthoritativeNativeToolTurnID(for: session),
            startedAt: existing?.startedAt ?? timestamp,
            lastSignalAt: timestamp,
            processID: (normalizedProcessID?.isEmpty == false ? normalizedProcessID : nil) ?? existing?.processID,
            sawRunningUpdate: true
        )
    }

    func completeCodexNativeTool(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        session: AgentTabSession
    ) {
        guard let key = Self.matchingNativeToolLivenessKey(
            in: session.codexNativeToolLiveness,
            toolName: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON
        ) else {
            return
        }
        session.codexNativeToolLiveness.inFlight.removeValue(forKey: key)
    }

    func hardLocalToolLivenessReasons(for session: AgentTabSession) -> [String] {
        var reasons: [String] = []
        if hasActiveRepoPromptTools(for: session) {
            reasons.append("repoprompt-mcp")
        }
        if hasActiveAgentRunWaits(for: session) {
            reasons.append("agent-run-wait")
        }
        return reasons
    }

    func hasSoftLocalToolLiveness(for session: AgentTabSession) -> Bool {
        !session.codexNativeToolLiveness.inFlight.isEmpty
    }

    private enum SnapshotNativeToolIdentityMatch {
        case invocationID
        case processID
    }

    private static func isSnapshotCommandExecutionToolName(_ normalizedToolName: String?) -> Bool {
        switch normalizedToolName {
        case "bash", "exec", "wait", "write_stdin":
            true
        default:
            false
        }
    }

    /// Snapshot MCP items carry the bare tool name (`apply_edits`) while lifecycle events carry
    /// the server-qualified one (`mcp__RepoPromptCE__apply_edits`). Identity still comes from the
    /// item's invocation ID; this only keeps the name check from rejecting a matching span.
    private static func snapshotRepoPromptToolNameMatches(
        _ snapshotToolName: String?,
        executionToolName: String
    ) -> Bool {
        guard AgentToolTrackingSupport.isRepoPromptTool(executionToolName),
              let snapshotToolName = AgentToolNamePolicy.accepted(snapshotToolName),
              AgentToolTrackingSupport.isRepoPromptTool(snapshotToolName)
        else {
            return false
        }
        return MCPIntegrationHelper.normalizedRepoPromptToolName(snapshotToolName)
            == MCPIntegrationHelper.normalizedRepoPromptToolName(executionToolName)
    }

    private func snapshotToolKindIsCompatible(
        _ item: CodexNativeSessionController.ThreadSnapshot.ToolItemObservation,
        execution: AgentModeViewModel.CodexNativeToolLivenessState.Execution
    ) -> Bool {
        let normalizedToolName = Self.normalizedExternalToolName(execution.toolName)
        return switch item.kind {
        case .commandExecution:
            Self.isSnapshotCommandExecutionToolName(normalizedToolName)
        case .mcpToolCall:
            normalizedToolName != "bash"
                && (
                    Self.normalizedExternalToolName(item.toolName).map { $0 == normalizedToolName } == true
                        || Self.snapshotRepoPromptToolNameMatches(item.toolName, executionToolName: execution.toolName)
                )
        case .dynamicToolCall:
            normalizedToolName != "bash"
                && Self.normalizedExternalToolName(item.toolName).map { $0 == normalizedToolName } == true
        case .fileChange:
            normalizedToolName == "apply_patch"
        }
    }

    private func correlatedNativeToolSpan(
        for item: CodexNativeSessionController.ThreadSnapshot.ToolItemObservation,
        among snapshotItems: [CodexNativeSessionController.ThreadSnapshot.ToolItemObservation],
        authoritativeTurnID: String,
        session: AgentTabSession
    ) -> (
        key: NativeToolLivenessState.Key,
        execution: NativeToolLivenessState.Execution,
        identity: SnapshotNativeToolIdentityMatch
    )? {
        guard item.turnID == authoritativeTurnID else { return nil }
        let eligibleSpans = session.codexNativeToolLiveness.inFlight.filter {
            $0.value.turnID == authoritativeTurnID
                && snapshotToolKindIsCompatible(item, execution: $0.value)
        }

        if let invocationID = item.invocationID {
            let invocationMatches = eligibleSpans.filter { $0.key.invocationID == invocationID }
            if invocationMatches.count == 1 {
                let snapshotIdentityMatches = snapshotItems.filter {
                    $0.turnID == authoritativeTurnID && $0.invocationID == invocationID
                }
                guard snapshotIdentityMatches.count == 1, let match = invocationMatches.first else {
                    return nil
                }
                return (match.key, match.value, .invocationID)
            }
            guard invocationMatches.isEmpty else { return nil }
        }

        guard item.kind == .commandExecution,
              let processID = item.processID,
              !Self.canonicalProcessIDSet(processID).isEmpty
        else {
            return nil
        }
        let processMatches = eligibleSpans.filter {
            Self.processIDsMatch($0.value.processID, processID)
        }
        // `itemsView: full` is the authority that makes handle uniqueness meaningful:
        // every command item in the active turn must participate in this ambiguity check.
        let snapshotProcessMatches = snapshotItems.filter {
            $0.turnID == authoritativeTurnID
                && $0.kind == .commandExecution
                && Self.processIDsMatch($0.processID, processID)
        }
        guard processMatches.count == 1,
              snapshotProcessMatches.count == 1,
              let match = processMatches.first
        else {
            return nil
        }
        return (match.key, match.value, .processID)
    }

    func probeCorroboratesOpenNativeTool(
        _ snapshot: CodexNativeSessionController.ThreadSnapshot,
        session: AgentTabSession
    ) -> Bool {
        guard hasSoftLocalToolLiveness(for: session),
              snapshot.hasActiveTurn,
              snapshot.hasAuthoritativeActiveTurnItems,
              let authoritativeTurnID = currentAuthoritativeNativeToolTurnID(for: session),
              snapshot.activeTurnIDs.contains(authoritativeTurnID)
        else {
            return false
        }
        let runningItems = snapshot.activeToolItems.filter {
            $0.turnID == authoritativeTurnID && $0.status == .inProgress
        }
        return runningItems.contains { item in
            correlatedNativeToolSpan(
                for: item,
                among: snapshot.activeToolItems,
                authoritativeTurnID: authoritativeTurnID,
                session: session
            ) != nil
        }
    }

    func reconcileTerminalNativeToolItems(
        _ snapshot: CodexNativeSessionController.ThreadSnapshot,
        session: AgentTabSession
    ) {
        guard snapshot.hasAuthoritativeActiveTurnItems,
              let authoritativeTurnID = currentAuthoritativeNativeToolTurnID(for: session),
              snapshot.activeTurnIDs.contains(authoritativeTurnID)
        else {
            return
        }
        let terminalItems = snapshot.activeToolItems.filter {
            $0.turnID == authoritativeTurnID && $0.status == .terminal
        }
        guard !terminalItems.isEmpty else { return }

        var reconciledKeys: Set<NativeToolLivenessState.Key> = []
        for item in terminalItems {
            guard let match = correlatedNativeToolSpan(
                for: item,
                among: snapshot.activeToolItems,
                authoritativeTurnID: authoritativeTurnID,
                session: session
            ), reconciledKeys.insert(match.key).inserted else {
                continue
            }

            if item.kind == .commandExecution {
                let liveState: AgentModeViewModel.BashLiveExecutionState?
                switch match.identity {
                case .invocationID:
                    liveState = existingBashExecutionLookup(
                        invocationID: match.key.invocationID,
                        processID: nil,
                        fallbackSignature: nil,
                        session: session
                    )?.state
                case .processID:
                    if let processID = item.processID,
                       let spanInvocationID = match.key.invocationID
                    {
                        let matches = session.bashLiveExecutionByKey.values.filter {
                            $0.invocationID == spanInvocationID
                                && Self.processIDsMatch($0.processID, processID)
                        }
                        liveState = matches.count == 1 ? matches[0] : nil
                    } else {
                        liveState = nil
                    }
                }
                if let liveState {
                    _ = finalizeLiveBashExecution(
                        toolName: liveState.toolName,
                        invocationID: liveState.invocationID,
                        argsJSON: session.items.first(where: { $0.id == liveState.transcriptItemID })?.toolArgsJSON,
                        resultJSON: nil,
                        statusWord: "finished",
                        isError: nil,
                        session: session,
                        observedAt: Date()
                    )
                }
            }
            session.codexNativeToolLiveness.inFlight.removeValue(forKey: match.key)
        }
    }

    func deferCodexWatchdogUntilNextProbeWindow(
        for session: AgentTabSession,
        reason: String,
        now: Date = Date()
    ) -> Bool {
        guard codexStallWatchdogProbeThreshold > 0 else {
            return false
        }
        let nextProbeDate = now.addingTimeInterval(codexStallWatchdogProbeThreshold)
        if let existingSuppressUntil = session.codexWatchdogState.suppressUntil,
           existingSuppressUntil > nextProbeDate
        {
            logCodex(
                "[AgentModeVM][CodexWatchdog] preserving watchdog suppression for tab \(session.tabID) reason=\(reason) until=\(existingSuppressUntil.timeIntervalSince1970)"
            )
            return true
        }
        session.codexWatchdogState.suppressUntil = nextProbeDate
        logCodex(
            "[AgentModeVM][CodexWatchdog] deferring watchdog until next probe window for tab \(session.tabID) reason=\(reason) until=\(nextProbeDate.timeIntervalSince1970)"
        )
        return true
    }

    static func codexWatchdogProbeFingerprint(
        _ snapshot: CodexNativeSessionController.ThreadSnapshot
    ) -> String {
        let runtimeKind = switch snapshot.runtimeStatus {
        case .notLoaded:
            "not-loaded"
        case .idle:
            "idle"
        case .systemError:
            "system-error"
        case .active:
            "active"
        }
        return [
            runtimeKind,
            snapshot.conversationID,
            snapshot.currentTurnID ?? "",
            snapshot.activeTurnIDs.sorted().joined(separator: "\u{1E}"),
            snapshot.activeFlags.sorted().joined(separator: "\u{1E}"),
            snapshot.activeToolItems.map {
                "\(String(describing: $0.kind)):\(String(describing: $0.status))"
            }.sorted().joined(separator: "\u{1E}"),
            snapshot.latestTurnStatus.map { String(describing: $0) } ?? ""
        ].joined(separator: "\u{1F}")
    }

    func activeCodexProbeShouldReattach(
        fingerprint: String,
        session: AgentTabSession,
        referenceDate: Date,
        now: Date = Date()
    ) -> Bool {
        let probeKind = "active"
        let previousFingerprint = session.codexWatchdogState.lastAmbiguousProbeKind == probeKind
            ? session.codexWatchdogState.lastAmbiguousProbeFingerprint
            : nil
        if let previousFingerprint, previousFingerprint != fingerprint {
            recordCodexWatchdogProgress(for: session, at: now)
            session.codexWatchdogState.lastAmbiguousProbeKind = probeKind
            session.codexWatchdogState.lastAmbiguousProbeFingerprint = fingerprint
            recordCodexWatchdogTransition(
                "snapshotDelta",
                session: session,
                fields: ["kind": probeKind]
            )
            logCodex(
                "[AgentModeVM][CodexWatchdog] active probe changed for tab \(session.tabID); treating the delta as progress"
            )
            return false
        }

        session.codexWatchdogState.lastAmbiguousProbeKind = probeKind
        session.codexWatchdogState.lastAmbiguousProbeFingerprint = fingerprint
        session.codexWatchdogState.ambiguousActiveProbeCount += 1
        let recoveryDeadline = referenceDate.addingTimeInterval(codexStallWatchdogRecoveryThreshold)
        if recoveryDeadline > now {
            session.codexWatchdogState.suppressUntil = recoveryDeadline
            recordCodexWatchdogTransition(
                "probeDeferred",
                session: session,
                fields: [
                    "kind": probeKind,
                    "probeCount": String(session.codexWatchdogState.ambiguousActiveProbeCount)
                ]
            )
            return false
        }

        if previousFingerprint == nil {
            _ = deferCodexWatchdogUntilNextProbeWindow(
                for: session,
                reason: "late-first-active-probe",
                now: now
            )
            return false
        }
        if activeTurnGraceDefersReattach(session: session, referenceDate: referenceDate, now: now) {
            return false
        }
        _ = deferCodexWatchdogUntilNextProbeWindow(
            for: session,
            reason: "active-reattach",
            now: now
        )
        return true
    }

    /// An unchanged active turn may be healthy but silent, e.g. while Codex sleeps through a
    /// provider retry backoff. A live grace keeps probing every probe window instead of
    /// reattaching; the first silent stretch of each progress generation earns one extension.
    /// Expired grace falls through to the existing reattach path.
    private func activeTurnGraceDefersReattach(
        session: AgentTabSession,
        referenceDate: Date,
        now: Date
    ) -> Bool {
        let state = session.codexWatchdogState
        let grace: AgentModeViewModel.CodexWatchdogState.ActiveTurnGrace
        if let existing = state.activeTurnGrace {
            guard existing.until > now else { return false }
            grace = existing
            recordCodexWatchdogTransition("activeTurnGraceDeferred", session: session)
        } else {
            guard state.stillInProgressGraceGeneration != state.progressGeneration else { return false }
            let until = referenceDate.addingTimeInterval(codexActiveTurnGraceInterval)
            guard until > now else { return false }
            grace = .init(until: until, reason: .stillInProgress)
            setCodexWatchdogOwnedStatus(Self.codexStillInProgressStatusText, source: .transport, session: session)
            session.codexWatchdogState.activeTurnGrace = grace
            session.codexWatchdogState.stillInProgressGraceGeneration = state.progressGeneration
            recordCodexWatchdogTransition("activeTurnGraceGranted", session: session)
        }
        _ = deferCodexWatchdogUntilNextProbeWindow(for: session, reason: "active-turn-grace", now: now)
        if let suppressUntil = session.codexWatchdogState.suppressUntil, suppressUntil > grace.until {
            session.codexWatchdogState.suppressUntil = grace.until
        }
        return true
    }

    func ambiguousCodexProbeShouldDefer(
        fingerprint: String,
        kind: String,
        session: AgentTabSession,
        referenceDate: Date,
        now: Date = Date()
    ) -> Bool {
        let previousFingerprint = session.codexWatchdogState.lastAmbiguousProbeKind == kind
            ? session.codexWatchdogState.lastAmbiguousProbeFingerprint
            : nil
        if let previousFingerprint, previousFingerprint != fingerprint {
            recordCodexWatchdogProgress(for: session, at: now)
            session.codexWatchdogState.lastAmbiguousProbeKind = kind
            session.codexWatchdogState.lastAmbiguousProbeFingerprint = fingerprint
            recordCodexWatchdogTransition(
                "snapshotDelta",
                session: session,
                fields: ["kind": kind]
            )
            return true
        }

        session.codexWatchdogState.lastAmbiguousProbeKind = kind
        session.codexWatchdogState.lastAmbiguousProbeFingerprint = fingerprint
        session.codexWatchdogState.ambiguousActiveProbeCount += 1
        let recoveryDeadline = referenceDate.addingTimeInterval(codexStallWatchdogRecoveryThreshold)
        if recoveryDeadline > now {
            session.codexWatchdogState.suppressUntil = recoveryDeadline
            recordCodexWatchdogTransition(
                "probeDeferred",
                session: session,
                fields: [
                    "kind": kind,
                    "probeCount": String(session.codexWatchdogState.ambiguousActiveProbeCount)
                ]
            )
            return true
        }

        guard previousFingerprint == nil else {
            return false
        }
        // A late first probe has no comparison sample. Confirm the idle thread once
        // more before automatic recovery so a delayed lifecycle event can win.
        return deferCodexWatchdogUntilNextProbeWindow(
            for: session,
            reason: "late-first-\(kind)-probe",
            now: now
        )
    }

    func recordCodexWatchdogTransition(
        _ transition: String,
        session: AgentTabSession,
        fields: [String: String] = [:]
    ) {
        #if DEBUG
            guard perfRecorder.isEnabled else { return }
            perfRecorder.increment(
                "provider.codex.watchdog.\(transition)",
                tabID: session.tabID
            )
            var redactedFields = fields
            redactedFields["transition"] = transition
            perfRecorder.event(
                "provider.codex.watchdog.transition",
                tabID: session.tabID,
                fields: redactedFields
            )
        #endif
    }
}
