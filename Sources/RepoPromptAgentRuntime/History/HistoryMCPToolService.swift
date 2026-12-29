import Foundation
import RepoPromptSettingsCore

package struct HistoryExecutionBudget: Equatable {
    package let maxTurns: Int
    package let maxElapsed: Duration
    package let yieldEveryTurns: Int
    package let maxIndexBytes: Int64
    package let maxIndexFileBytes: Int64
    package let maxTranscriptBytes: Int64
    package let maxTranscriptFileBytes: Int64

    package static let `default` = HistoryExecutionBudget(
        maxTurns: 250_000,
        maxElapsed: .seconds(20),
        yieldEveryTurns: 64,
        maxIndexBytes: 128 * 1024 * 1024,
        maxIndexFileBytes: 16 * 1024 * 1024,
        maxTranscriptBytes: 256 * 1024 * 1024,
        maxTranscriptFileBytes: 64 * 1024 * 1024
    )

    package init(
        maxTurns: Int,
        maxElapsed: Duration,
        yieldEveryTurns: Int,
        maxIndexBytes: Int64 = 128 * 1024 * 1024,
        maxIndexFileBytes: Int64 = 16 * 1024 * 1024,
        maxTranscriptBytes: Int64 = 256 * 1024 * 1024,
        maxTranscriptFileBytes: Int64 = 64 * 1024 * 1024
    ) {
        self.maxTurns = maxTurns
        self.maxElapsed = maxElapsed
        self.yieldEveryTurns = yieldEveryTurns
        self.maxIndexBytes = maxIndexBytes
        self.maxIndexFileBytes = maxIndexFileBytes
        self.maxTranscriptBytes = maxTranscriptBytes
        self.maxTranscriptFileBytes = maxTranscriptFileBytes
    }
}

/// Dispatches the `history` MCP tool operations (`list_sessions`, `search`, `time`,
/// `get_session`)
/// against the cross-workspace session scanner.
///
/// Each operation returns a typed ``HistoryToolReply`` (a `Codable & Sendable` reply
/// DTO, or an error DTO). The provider encodes the reply to an MCP `Value` via
/// `Value(dto)`, matching the sibling window-tool providers — no `[String: Any]`
/// bridge is involved.
package enum HistoryMCPToolService {
    /// UserDefaults key shared with GlobalSettingsStore.setHistoryIdleThresholdMinutes.
    package static let idleThresholdSettingsKey = "history.idle_threshold_minutes"
    package static let maxFilesTouchedPerListedSession = 20
    package static let maxGetSessionEntriesPerTurn = 20

    // MARK: - Public Entry Point

    /// Execute a `history` tool operation.
    /// - Parameters:
    ///   - args: The MCP tool arguments (`[String: HistoryToolArgumentValue]`). Must contain `"op"`.
    ///   - scanner: A ``HistorySessionScanning`` conformant object for data access.
    /// - Returns: A typed ``HistoryToolReply``. Scanner faults propagate via `throws`;
    ///   argument validation failures surface as a `.error` reply (preserving the tool's
    ///   "return a result with an `error` field" contract rather than throwing).
    package static func execute(
        args: [String: HistoryToolArgumentValue],
        scanner: HistorySessionScanning,
        budget: HistoryExecutionBudget = .default,
        calendar: Calendar = .current,
        defaultIdleThresholdMinutes: Int = AgentSessionMetadataRecord.defaultIdleThresholdMinutes,
        nowProvider: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock().now }
    ) async throws -> HistoryToolReply {
        let startedAt = nowProvider()
        let requestBudget = HistoryRequestBudget(
            startedAt: startedAt,
            deadline: startedAt + budget.maxElapsed,
            maxTurns: budget.maxTurns,
            yieldEveryTurns: budget.yieldEveryTurns,
            maxIndexBytes: budget.maxIndexBytes,
            maxIndexFileBytes: budget.maxIndexFileBytes,
            maxTranscriptBytes: budget.maxTranscriptBytes,
            maxTranscriptFileBytes: budget.maxTranscriptFileBytes,
            nowProvider: nowProvider
        )
        guard let op = args["op"]?.stringValue, !op.isEmpty else {
            return .error(HistoryErrorReply(error: "Missing or empty required parameter 'op'"))
        }

        do {
            switch op {
            case "list_sessions":
                return try await executeListSessions(
                    args: args,
                    scanner: scanner,
                    requestBudget: requestBudget,
                    defaultIdleThresholdMinutes: defaultIdleThresholdMinutes
                )
            case "search":
                return try await executeSearch(args: args, scanner: scanner, requestBudget: requestBudget)
            case "time":
                return try await executeTime(
                    args: args,
                    scanner: scanner,
                    requestBudget: requestBudget,
                    calendar: calendar,
                    defaultIdleThresholdMinutes: defaultIdleThresholdMinutes
                )
            case "get_session":
                return try await executeGetSession(args: args, scanner: scanner, requestBudget: requestBudget)
            default:
                return .error(HistoryErrorReply(error: "Unknown op '\(op)'. Valid ops: list_sessions, search, time, get_session"))
            }
        } catch let error as HistoryValidationError {
            return .error(HistoryErrorReply(error: error.message))
        }
    }

    // MARK: - list_sessions

    package static func executeListSessions(
        args: [String: HistoryToolArgumentValue],
        scanner: HistorySessionScanning,
        requestBudget: HistoryRequestBudget,
        defaultIdleThresholdMinutes: Int = AgentSessionMetadataRecord.defaultIdleThresholdMinutes
    ) async throws -> HistoryToolReply {
        let workspaceFilter = args["workspace"]?.stringValue
        let agentKindFilter = args["agent_kind"]?.stringValue
        let modelFilter = args["model"]?.stringValue
        let filePathFilter = args["touched_file"]?.stringValue
        let dateFrom = try parseValidatedDateBound(args["date_from"]?.stringValue, parameterName: "date_from", isUpperBound: false)
        let dateTo = try parseValidatedDateBound(args["date_to"]?.stringValue, parameterName: "date_to", isUpperBound: true)
        let sortRaw = args["sort"]?.stringValue ?? "last_activity"
        guard ["last_activity", "duration", "turn_count"].contains(sortRaw) else {
            return .error(HistoryErrorReply(error: "Invalid 'sort' value '\(sortRaw)'. Valid values: last_activity, duration, turn_count"))
        }
        let limit = clampLimit(args["limit"]?.intValue, default: 30, max: 100)

        let idleThresholdMinutes = try resolveIdleThreshold(
            args["idle_threshold_minutes"],
            defaultThreshold: defaultIdleThresholdMinutes
        )
        let maxSessionsScanned = try resolveMaxSessionsScanned(args["max_sessions_scanned"])
        let inventory = try await scanner.scanWorkspaces(
            matching: workspaceFilter,
            requestBudget: requestBudget
        )
        let scanResults = inventory.workspaces
        var workDiagnostics = inventory.diagnostics
        let skippedWorkspaces = scanDiagnostics(from: scanResults)
        let filtered = scanner.sessionsMatchingFilters(
            scanResults,
            workspace: workspaceFilter,
            agentKind: agentKindFilter,
            model: modelFilter,
            filePath: nil,
            from: dateFrom,
            to: dateTo
        )

        // Keep metadata filtering/sorting cheap, then hydrate only bounded candidates.
        // When touched_file is present, stub-rebuilt records may have empty keyPaths, so
        // the file filter is applied after bounded on-demand enrichment.
        let initialSortKey = sortRaw == "duration" ? "last_activity" : sortRaw
        let initialSort = try await cooperativelySorted(
            filtered,
            requestBudget: requestBudget,
            phase: "list_sessions_sort",
            by: sessionSortComparator(by: initialSortKey, idleThresholdMinutes: idleThresholdMinutes)
        )
        var sorted = initialSort.values
        if let diagnostic = initialSort.diagnostic { workDiagnostics.append(diagnostic) }
        let candidates = Array(sorted.prefix(maxSessionsScanned))
        var scanTruncated = sorted.count > candidates.count
            || inventory.isTruncated
            || initialSort.diagnostic != nil
        // list_sessions uses index-inventory durations (recomputeStale off): cheap, but
        // can lag `time` for sessions whose transcript grew post-save; `time` is the
        // live-transcript-authoritative duration.
        let enrichment = try await Self.enrichingStubBuiltSessions(
            candidates,
            scanner: scanner,
            requestBudget: requestBudget
        )
        var hydrated = enrichment.sessions
        let sessionsScanned = enrichment.sessionsScanned
        workDiagnostics.append(contentsOf: enrichment.diagnostics)
        if !enrichment.diagnostics.isEmpty { scanTruncated = true }
        if sortRaw == "duration" {
            let durationSort = try await cooperativelySorted(
                hydrated,
                requestBudget: requestBudget,
                phase: "list_sessions_duration_sort",
                by: sessionSortComparator(by: sortRaw, idleThresholdMinutes: idleThresholdMinutes)
            )
            hydrated = durationSort.values
            if let diagnostic = durationSort.diagnostic {
                workDiagnostics.append(diagnostic)
                scanTruncated = true
            }
        }
        let totalSessions: Int
        if let filePathFilter {
            hydrated = hydrated.filter { session in
                session.record.keyPaths.contains { historyPath($0, matches: filePathFilter) }
            }
            totalSessions = hydrated.count
        } else {
            totalSessions = filtered.count
        }
        sorted = hydrated
        let truncated = sorted.count > limit
        let sliced = Array(sorted.prefix(limit))

        let sessions: [HistoryListSessionsReply.SessionDTO] = sliced.map { session in
            let r = session.record
            let filesTouched = Array(r.keyPaths).sorted()
            let cappedFilesTouched = Array(filesTouched.prefix(maxFilesTouchedPerListedSession))
            return HistoryListSessionsReply.SessionDTO(
                sessionID: r.id.uuidString,
                sessionName: r.name,
                workspaceName: session.workspaceName,
                firstActivityAt: iso8601DateTime.string(from: r.firstActivityAt ?? r.activityDate),
                lastActivityAt: iso8601DateTime.string(from: r.lastActivityAt ?? r.savedAt),
                activeDurationSeconds: r.activeDurationSeconds(thresholdMinutes: idleThresholdMinutes),
                turnCount: r.transcriptTurnCount,
                projectedItemCount: r.itemCount,
                toolCallCount: r.toolCallCount,
                filesTouched: cappedFilesTouched,
                filesTouchedCount: filesTouched.count,
                hadErrors: r.hasUnknownConversationContent,
                agentKind: r.agentKindRaw,
                agentModel: r.agentModelRaw,
                lastRunState: r.lastRunStateRaw
            )
        }

        return .listSessions(HistoryListSessionsReply(
            totalSessions: totalSessions,
            truncated: truncated,
            sessionsScanned: sessionsScanned,
            scanTruncated: scanTruncated,
            scanDiagnostics: nonEmptyScanDiagnostics(workDiagnostics),
            totalsAreLowerBounds: inventory.isTruncated || (filePathFilter != nil && scanTruncated) ? true : nil,
            skippedWorkspaces: nonEmptyDiagnostics(skippedWorkspaces),
            sessions: sessions
        ))
    }

    // MARK: - get_session

    package static func executeGetSession(
        args: [String: HistoryToolArgumentValue],
        scanner: HistorySessionScanning,
        requestBudget: HistoryRequestBudget
    ) async throws -> HistoryToolReply {
        guard let sessionIDRaw = args["session_id"]?.stringValue, !sessionIDRaw.isEmpty else {
            return .error(HistoryErrorReply(error: "Missing or empty required parameter 'session_id'"))
        }
        guard let sessionID = UUID(uuidString: sessionIDRaw) else {
            return .error(HistoryErrorReply(error: "Invalid session_id: expected UUID format"))
        }

        let maxChars = clampLimit(args["max_chars"]?.intValue, default: 6000, max: 20000)
        let contextTurns = clampGetSessionContextTurns(args["context_turns"]?.intValue)
        let roles = normalizedGetSessionRoles(args["roles"]?.stringArrayValue)

        func resolveSession(in results: [HistoryWorkspaceScanResult]) -> HistoryFilteredSessionRecord? {
            for scan in results {
                if let record = scan.records.first(where: { $0.id == sessionID }) {
                    return HistoryFilteredSessionRecord(
                        record: record,
                        workspaceName: scan.workspaceName,
                        workspaceDir: scan.workspaceDir
                    )
                }
            }
            return nil
        }

        let directLookup: HistoryDirectSessionLookup
        var registeredLocation: HistoryWorkspaceLocation?
        if let argument = args["workspace"] {
            // A session UUID can exist in more than one workspace. A scoped read
            // must use the selected index and retain its authority through a cache
            // hit. Never widen a miss to the global filename lookup.
            guard let selector = argument.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !selector.isEmpty
            else {
                return .error(HistoryErrorReply(error: "Specify a workspace UUID or exact registered name."))
            }
            guard let scan = try await scanner.scanRegisteredWorkspace(matching: selector, requestBudget: requestBudget) else {
                return .error(HistoryErrorReply(error: "Cannot verify the requested workspace. Select a registered workspace."))
            }
            guard scan.workspaces.count == 1, let scope = scan.workspaces.first,
                  let owner = scope.registeredLocation, owner.workspaceID == scope.workspaceID,
                  UUID(uuidString: selector).map({ $0 == owner.workspaceID }) ?? (owner.name.caseInsensitiveCompare(selector) == .orderedSame),
                  let record = scope.records.first(where: { $0.id == sessionID }),
                  record.workspaceID == nil || record.workspaceID == owner.workspaceID
            else {
                return .error(HistoryErrorReply(
                    error: "No verified session in this workspace. Refresh its history before opening the session.",
                    retryable: scan.diagnostics.contains { $0.makesInventoryIncomplete && $0.retryable },
                    scanTruncated: scan.isTruncated,
                    scanDiagnostics: scan.diagnostics.isEmpty ? nil : scan.diagnostics
                ))
            }
            registeredLocation = owner
            directLookup = HistoryDirectSessionLookup(
                location: .init(record: record, workspaceName: owner.name, workspaceDir: scope.workspaceDir),
                diagnostics: scan.diagnostics, isComplete: !scan.isTruncated
            )
        } else {
            // Unscoped lookups retain the fast filename lookup and just-saved fallback.
            directLookup = try await scanner.locateSession(sessionID: sessionID, requestBudget: requestBudget)
        }
        var lookupDiagnostics = directLookup.diagnostics
        var record = directLookup.location?.record
        var workspaceName = directLookup.location?.workspaceName
        var workspaceDir = directLookup.location?.workspaceDir
        if workspaceDir == nil, !directLookup.isComplete {
            return .error(HistoryErrorReply(
                error: "History session lookup was incomplete before the request work budget expired.",
                retryable: true,
                scanTruncated: true,
                scanDiagnostics: nonEmptyScanDiagnostics(lookupDiagnostics),
                suggestion: "Retry the same get_session request; no authoritative not-found result was produced."
            ))
        }
        if workspaceDir == nil {
            // Use one remaining-time snapshot for the refresh decision. A pair of
            // independent checks can straddle the deadline and silently skip refresh,
            // incorrectly turning an incomplete lookup into authoritative not-found.
            switch requestBudget.remainingTimeDecision(
                minimumRemaining: .seconds(2),
                phase: "get_session_refresh"
            ) {
            case let .insufficient(diagnostic):
                lookupDiagnostics.append(diagnostic)
                return .error(HistoryErrorReply(
                    error: "History session lookup was incomplete before the request work budget expired.",
                    retryable: true,
                    scanTruncated: true,
                    scanDiagnostics: nonEmptyScanDiagnostics(lookupDiagnostics),
                    suggestion: "Retry the same get_session request; no authoritative not-found result was produced."
                ))
            case .sufficient:
                let refreshed = try await scanner.scanWorkspacesRefreshing(
                    matching: nil,
                    requestBudget: requestBudget
                )
                lookupDiagnostics.append(contentsOf: refreshed.diagnostics)
                if let refreshedSession = resolveSession(in: refreshed.workspaces) {
                    record = refreshedSession.record
                    workspaceName = refreshedSession.workspaceName
                    workspaceDir = refreshedSession.workspaceDir
                }
            }
        }
        guard let workspaceDir, let workspaceName else {
            let retryable = !lookupDiagnostics.isEmpty
            return .error(HistoryErrorReply(
                error: retryable
                    ? "History session lookup was incomplete before the request work budget expired."
                    : "No history session found for session_id '\(sessionIDRaw)'",
                retryable: retryable ? true : nil,
                scanTruncated: retryable ? true : nil,
                scanDiagnostics: nonEmptyScanDiagnostics(lookupDiagnostics),
                suggestion: retryable
                    ? "Retry the same get_session request; no authoritative not-found result was produced."
                    : nil
            ))
        }

        let loaded: HistoryLoadedSession
        do {
            loaded = try await scanner.loadSessionForHistory(
                sessionID: sessionID,
                workspaceDir: workspaceDir,
                requestBudget: requestBudget,
                workspaceLocation: registeredLocation
            )
        } catch let error as HistorySessionScannerError {
            if let diagnostic = error.scanDiagnostic {
                return .error(HistoryErrorReply(
                    error: error.localizedDescription,
                    retryable: diagnostic.retryable,
                    scanTruncated: true,
                    scanDiagnostics: [diagnostic],
                    suggestion: diagnostic.retryable
                        ? "Retry the same get_session request."
                        : "This session file exceeds the safe history read limit."
                ))
            }
            if case .sessionAuthorityViolation = error {
                return .error(HistoryErrorReply(error: error.localizedDescription, retryable: false))
            }
            throw error
        }
        let transcript = loaded.transcript
        let sessionName = loaded.name ?? record?.name ?? ""
        let tokenUsageSummary = HistoryGetSessionReply.TokenUsageSummaryDTO(
            providerInputTokens: loaded.providerTokenUsageByTurn.reduce(0) { $0 + $1.promptTokens },
            providerOutputTokens: loaded.providerTokenUsageByTurn.reduce(0) { $0 + $1.completionTokens },
            estimatedToolInputTokens: loaded.providerTokenUsageByTurn.reduce(0) { $0 + $1.estimatedToolInputTokens },
            estimatedToolOutputTokens: loaded.providerTokenUsageByTurn.reduce(0) { $0 + $1.estimatedToolOutputTokens },
            attributedRunCount: Set(loaded.providerTokenUsageByTurn.compactMap(\.runID)).count,
            unattributedUsageCount: loaded.providerTokenUsageByTurn.count(where: { $0.runID == nil }),
            codexLastContextTokens: loaded.codexLastTotalTokens,
            codexTotalTokens: loaded.codexTotalTotalTokens
        )
        let tokenUsageByTurnID = Dictionary(
            grouping: loaded.providerTokenUsageByTurn.compactMap { usage in
                usage.turnID.map { ($0, usage) }
            },
            by: { $0.0 }
        ).mapValues { $0.map(\.1) }
        let totalTurns = transcript.turns.count
        guard totalTurns > 0 else {
            return .getSession(HistoryGetSessionReply(
                sessionID: sessionID.uuidString,
                sessionName: sessionName,
                workspaceName: workspaceName,
                totalTurns: 0,
                returnedTurnStart: 0,
                returnedTurnEnd: 0,
                truncated: false,
                scanTruncated: lookupDiagnostics.isEmpty ? nil : true,
                scanDiagnostics: nonEmptyScanDiagnostics(lookupDiagnostics),
                tokenUsageSummary: tokenUsageSummary,
                turns: []
            ))
        }

        let requestedRange = try resolveGetSessionTurnRange(
            args: args,
            totalTurns: totalTurns,
            contextTurns: contextTurns
        )
        let targetTurnIndex = getSessionTargetTurnIndex(args: args, totalTurns: totalTurns)
        let indexedTurns = Array(transcript.turns.enumerated())
        let window = Array(indexedTurns[requestedRange])
        var remainingChars = getSessionContentBudget(maxChars: maxChars)
        var replyTruncated = requestedRange.count < totalTurns
        var renderedTurnsByIndex: [Int: HistoryGetSessionReply.TurnDTO] = [:]

        // Render outward from the target by distance (ties → lower index first) so a
        // budget-exhausted partial render is always contiguous around the target.
        // The prior target-first-then-ascending order could leave a gapped set like
        // {target, target-2}, making returned_turn_start/end bracket an unrendered hole.
        let budgetOrder = window.sorted { lhs, rhs in
            let lhsDist = abs(lhs.offset - targetTurnIndex)
            let rhsDist = abs(rhs.offset - targetTurnIndex)
            if lhsDist != rhsDist { return lhsDist < rhsDist }
            return lhs.offset < rhs.offset
        }

        for (turnIndex, turn) in budgetOrder {
            if let diagnostic = try await cooperativeCheckpoint(
                requestBudget: requestBudget,
                turnsProcessed: renderedTurnsByIndex.count,
                checksTurnBudget: true
            ) {
                lookupDiagnostics.append(diagnostic)
                replyTruncated = true
                break
            }
            if remainingChars <= 0 {
                replyTruncated = true
                break
            }
            let rendered = try await renderGetSessionTurn(
                turn,
                turnIndex: turnIndex,
                roles: roles,
                tokenUsage: tokenUsageByTurnID[turn.id] ?? [],
                remainingChars: &remainingChars,
                requestBudget: requestBudget
            )
            if let diagnostic = rendered.diagnostic {
                lookupDiagnostics.append(diagnostic)
                replyTruncated = true
            }
            if rendered.truncated { replyTruncated = true }
            renderedTurnsByIndex[turnIndex] = rendered.dto
            if rendered.diagnostic != nil { break }
        }

        let turnDTOs = window.compactMap { renderedTurnsByIndex[$0.offset] }
        if turnDTOs.count < window.count { replyTruncated = true }
        let returnedTurnStart = turnDTOs.map(\.turnIndex).min() ?? requestedRange.lowerBound
        let returnedTurnEnd = turnDTOs.map(\.turnIndex).max() ?? requestedRange.lowerBound

        return .getSession(HistoryGetSessionReply(
            sessionID: sessionID.uuidString,
            sessionName: sessionName,
            workspaceName: workspaceName,
            totalTurns: totalTurns,
            returnedTurnStart: returnedTurnStart,
            returnedTurnEnd: returnedTurnEnd,
            truncated: replyTruncated,
            scanTruncated: lookupDiagnostics.isEmpty ? nil : true,
            scanDiagnostics: nonEmptyScanDiagnostics(lookupDiagnostics),
            tokenUsageSummary: tokenUsageSummary,
            turns: turnDTOs
        ))
    }

    // MARK: - search

    /// Hard cap on the number of session transcripts the `search` op will decode and
    /// scan. `limit` caps matches, not work; without this, a broad query forces a full
    /// `AgentSession` decode across every filtered session. When the cap is hit,
    /// `scan_truncated` is surfaced in the reply.
    package static let defaultMaxSessionsScanned = 200
    package static let absoluteMaxSessionsScanned = 1000

    package static func executeSearch(
        args: [String: HistoryToolArgumentValue],
        scanner: HistorySessionScanning,
        requestBudget: HistoryRequestBudget
    ) async throws -> HistoryToolReply {
        guard let rawQuery = args["query"]?.stringValue,
              !rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return .error(HistoryErrorReply(error: "Missing or empty required parameter 'query'"))
        }
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        let workspaceFilter = args["workspace"]?.stringValue
        let sessionIDFilter = args["session_id"]?.stringValue
        let sourceFilter = args["source"]?.stringValue ?? "all"
        guard ["activities", "summaries", "all"].contains(sourceFilter) else {
            return .error(HistoryErrorReply(error: "Invalid 'source' value '\(sourceFilter)'. Valid values: activities, summaries, all"))
        }
        let dateFrom = try parseValidatedDateBound(args["date_from"]?.stringValue, parameterName: "date_from", isUpperBound: false)
        let dateTo = try parseValidatedDateBound(args["date_to"]?.stringValue, parameterName: "date_to", isUpperBound: true)
        let limit = clampLimit(args["limit"]?.intValue, default: 20, max: 100)
        let includeTurnRequestText = args["include_turn_request_text"]?.boolValue ?? false
        let maxSessionsScanned = try resolveMaxSessionsScanned(args["max_sessions_scanned"])

        let inventory = try await scanner.scanWorkspaces(
            matching: workspaceFilter,
            requestBudget: requestBudget
        )
        let scanResults = inventory.workspaces
        var workDiagnostics = inventory.diagnostics
        let skippedWorkspaces = scanDiagnostics(from: scanResults)

        let filtered = try resolveScopedSessions(
            scanResults: scanResults,
            scanner: scanner,
            workspace: workspaceFilter,
            sessionID: sessionIDFilter,
            from: dateFrom,
            to: dateTo
        )

        let queryLower = query.lowercased()
        var retainedMatches: [HistorySearchMatch] = []
        var totalMatches = 0
        var sessionsScanned = 0
        var sessionsAttempted = 0
        var scanTruncated = inventory.isTruncated
        var turnsProcessed = 0

        let orderedSessionSort = try await cooperativelySorted(
            filtered,
            requestBudget: requestBudget,
            phase: "search_session_sort",
            by: sessionSortComparator(
                by: "last_activity",
                idleThresholdMinutes: AgentSessionMetadataRecord.defaultIdleThresholdMinutes
            )
        )
        let orderedSessions = orderedSessionSort.values
        if let diagnostic = orderedSessionSort.diagnostic {
            workDiagnostics.append(diagnostic)
            scanTruncated = true
        }
        searchLoop: for session in orderedSessions {
            if sessionsAttempted >= maxSessionsScanned {
                scanTruncated = true
                break
            }
            if let diagnostic = try await cooperativeCheckpoint(
                requestBudget: requestBudget,
                turnsProcessed: turnsProcessed,
                checksTurnBudget: false
            ) {
                workDiagnostics.append(diagnostic)
                scanTruncated = true
                break
            }
            sessionsAttempted += 1

            let transcript: AgentTranscript
            do {
                transcript = try await scanner.loadTranscriptForSearch(
                    sessionID: session.record.id,
                    workspaceDir: session.workspaceDir,
                    requestBudget: requestBudget,
                    workspaceLocation: session.registeredLocation
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as HistorySessionScannerError {
                let diagnostic = sessionReadFailureDiagnostic(for: error, phase: "transcript_scan")
                workDiagnostics.append(diagnostic)
                scanTruncated = true
                if isRequestWideStop(diagnostic) { break }
                continue
            } catch {
                workDiagnostics.append(sessionReadFailureDiagnostic(phase: "transcript_scan"))
                scanTruncated = true
                continue
            }

            var completedSession = true
            for (turnIndex, turn) in transcript.turns.enumerated() {
                if let diagnostic = try await cooperativeCheckpoint(
                    requestBudget: requestBudget,
                    turnsProcessed: turnsProcessed,
                    checksTurnBudget: true
                ) {
                    workDiagnostics.append(diagnostic)
                    scanTruncated = true
                    completedSession = false
                    break
                }
                turnsProcessed += 1
                var turnMatches: [HistorySearchMatch] = []

                // Search activity text. `source:"activities"` is the activity subset of
                // `source:"all"`, so both treat compacted turns identically (per spec a
                // compacted turn discards its activities, but any retained activity is
                // searchable under both filters — no carve-out that would make
                // `source:"activities"` narrower than the activity matches in `source:"all"`).
                if sourceFilter != "summaries" {
                    for (activityIndex, activity) in turn.allActivities.enumerated() {
                        if activityIndex.isMultiple(of: 64),
                           let diagnostic = try await cooperativeCollectionCheckpoint(
                               requestBudget: requestBudget,
                               unitsProcessed: activityIndex,
                               phase: "search_activity_scan"
                           )
                        {
                            workDiagnostics.append(diagnostic)
                            scanTruncated = true
                            completedSession = false
                            break
                        }
                        if activity.text.lowercased().contains(queryLower) {
                            let snippet = extractSnippet(text: activity.text, query: queryLower)
                            let roleString = mapActivityRole(activity.role)
                            let match = HistorySearchMatch(
                                sessionID: session.record.id,
                                sessionName: session.record.name,
                                workspaceName: session.workspaceName,
                                turnIndex: turnIndex,
                                role: roleString,
                                timestamp: activity.timestamp,
                                snippet: snippet,
                                source: "activity",
                                turnRequestText: turn.request?.text
                            )
                            turnMatches.append(match)
                            break // One match per activity is sufficient for dedup base.
                        }
                    }
                }

                if !completedSession {
                    if let completedMatch = turnMatches.first {
                        retainedMatches.append(completedMatch)
                    }
                    break
                }

                // Search summary text fields. conclusionText is the full (non-truncated)
                // conclusion and is preferred when available (full/condensed tiers).
                // compactConclusionText is the truncated fallback for summary/archived tiers
                // where conclusionText is nilled out during compaction. Recovery
                // diagnostics are included so a demoted turn's recovery notice stays
                // findable after its `.system` row is trimmed.
                if sourceFilter != "activities", let summary = turn.summary {
                    let conclusionText = summary.conclusionText ?? summary.compactConclusionText
                    // Only diagnostics whose live `.system` row has been trimmed need the
                    // summary carrier — a retained row already matches the activity scan,
                    // so including it here would double-count on full-tier turns.
                    let retainedActivityIDs = Set(turn.allActivities.map(\.id))
                    let diagnosticsText = summary.normalizedRecoveryDiagnostics
                        .filter { !retainedActivityIDs.contains($0.id) }
                        .map(\.text)
                        .joined(separator: "\n")
                    let summaryTexts: [(String, String)] = [
                        (conclusionText ?? "", "conclusion"),
                        (summary.middleSummaryText ?? "", "middleSummaryText"),
                        (summary.requestText ?? "", "requestText"),
                        (diagnosticsText, "recoveryDiagnostic")
                    ]

                    for (text, field) in summaryTexts where !text.isEmpty {
                        if text.lowercased().contains(queryLower) {
                            let snippet = extractSnippet(text: text, query: queryLower)
                            let roleString = switch field {
                            case "requestText": "user"
                            case "recoveryDiagnostic": "system"
                            default: "assistant"
                            }
                            let timestamp = turn.startedAt
                            let match = HistorySearchMatch(
                                sessionID: session.record.id,
                                sessionName: session.record.name,
                                workspaceName: session.workspaceName,
                                turnIndex: turnIndex,
                                role: roleString,
                                timestamp: timestamp,
                                snippet: snippet,
                                source: "summary",
                                turnRequestText: turn.request?.text
                            )
                            turnMatches.append(match)
                            break // One match per summary is sufficient.
                        }
                    }
                }

                // Dedup: if both activity and summary matched for this turn, keep only activity.
                if turnMatches.count > 1 {
                    let activityMatch = turnMatches.first { $0.source == "activity" }
                    if let activityMatch {
                        retainedMatches.append(activityMatch)
                    } else {
                        retainedMatches.append(turnMatches[0])
                    }
                } else if let only = turnMatches.first {
                    retainedMatches.append(only)
                }
            }
            if completedSession {
                sessionsScanned += 1
            } else {
                break searchLoop
            }
        }

        totalMatches = retainedMatches.count
        let resultSort = try await cooperativelySorted(
            retainedMatches,
            requestBudget: requestBudget,
            phase: "search_result_sort",
            by: { $0.timestamp > $1.timestamp }
        )
        retainedMatches = resultSort.values
        if let diagnostic = resultSort.diagnostic {
            workDiagnostics.append(diagnostic)
            scanTruncated = true
        }

        let truncated = totalMatches > limit
        let sliced = Array(retainedMatches.prefix(limit))

        let results: [HistorySearchReply.MatchDTO] = sliced.map { match in
            HistorySearchReply.MatchDTO(
                sessionID: match.sessionID.uuidString,
                sessionName: match.sessionName,
                workspaceName: match.workspaceName,
                turnIndex: match.turnIndex,
                role: match.role,
                timestamp: iso8601DateTime.string(from: match.timestamp),
                snippet: match.snippet,
                source: match.source,
                turnRequestText: includeTurnRequestText ? clippedTurnRequestText(match.turnRequestText) : nil
            )
        }

        return .search(HistorySearchReply(
            totalMatches: totalMatches,
            truncated: truncated,
            scanTruncated: scanTruncated,
            scanDiagnostics: nonEmptyScanDiagnostics(workDiagnostics),
            totalsAreLowerBounds: scanTruncated ? true : nil,
            sessionsScanned: sessionsScanned,
            skippedWorkspaces: nonEmptyDiagnostics(skippedWorkspaces),
            results: results
        ))
    }

    // MARK: - time

    package static func executeTime(
        args: [String: HistoryToolArgumentValue],
        scanner: HistorySessionScanning,
        requestBudget: HistoryRequestBudget,
        calendar: Calendar,
        defaultIdleThresholdMinutes: Int = AgentSessionMetadataRecord.defaultIdleThresholdMinutes
    ) async throws -> HistoryToolReply {
        guard let groupBy = args["group_by"]?.stringValue, !groupBy.isEmpty else {
            return .error(HistoryErrorReply(error: "Missing or empty required parameter 'group_by'. Valid values: day, week, month, session, workspace"))
        }

        let validGroupBys: Set = ["day", "week", "month", "session", "workspace"]
        guard validGroupBys.contains(groupBy) else {
            return .error(HistoryErrorReply(error: "Invalid 'group_by' value '\(groupBy)'. Valid values: day, week, month, session, workspace"))
        }

        let workspaceFilter = args["workspace"]?.stringValue
        let sessionIDFilter = args["session_id"]?.stringValue
        // Date-only bounds and ISO date labels share the calendar's time zone.
        let usesCalendarGrouping = ["day", "week", "month"].contains(groupBy)
        var groupingCalendar = Calendar(identifier: .gregorian)
        groupingCalendar.timeZone = calendar.timeZone
        groupingCalendar.firstWeekday = calendar.firstWeekday
        groupingCalendar.minimumDaysInFirstWeek = calendar.minimumDaysInFirstWeek
        let boundsCalendar = usesCalendarGrouping ? groupingCalendar : nil
        let dateFrom = try parseValidatedDateBound(
            args["date_from"]?.stringValue, parameterName: "date_from", isUpperBound: false, calendar: boundsCalendar
        )
        let dateTo = try parseValidatedDateBound(
            args["date_to"]?.stringValue, parameterName: "date_to", isUpperBound: true, calendar: boundsCalendar
        )
        let includeDetails = args["include_details"]?.boolValue ?? false
        let limit = clampLimit(args["limit"]?.intValue, default: 30, max: 100)
        let maxSessionsScanned = try resolveMaxSessionsScanned(args["max_sessions_scanned"])

        let inventory = try await scanner.scanWorkspaces(
            matching: workspaceFilter,
            requestBudget: requestBudget
        )
        let scanResults = inventory.workspaces
        var workDiagnostics = inventory.diagnostics
        let skippedWorkspaces = scanDiagnostics(from: scanResults)

        let filtered = try resolveScopedSessions(
            scanResults: scanResults,
            scanner: scanner,
            workspace: workspaceFilter,
            sessionID: sessionIDFilter,
            from: dateFrom,
            to: dateTo
        )
        let idleThresholdMinutes = try resolveIdleThreshold(
            args["idle_threshold_minutes"],
            defaultThreshold: defaultIdleThresholdMinutes
        )

        // Calendar grouping (day/week/month) uses per-day attribution via transcript
        // loading — each turn's duration is attributed to the day it occurred, preventing
        // double counting across day-scoped queries. Session/workspace grouping stays
        // metadata-only (no per-day splitting needed).
        if usesCalendarGrouping {
            return try await executeTimeCalendarGrouped(
                filtered,
                groupBy: groupBy,
                calendar: groupingCalendar,
                idleThresholdMinutes: idleThresholdMinutes,
                includeDetails: includeDetails,
                dateFrom: dateFrom,
                dateTo: dateTo,
                maxSessionsScanned: maxSessionsScanned,
                limit: limit,
                skippedWorkspaces: skippedWorkspaces,
                workDiagnostics: workDiagnostics,
                scanner: scanner,
                requestBudget: requestBudget
            )
        }

        // Non-calendar grouping reads stored duration; hydrate only a bounded candidate set.
        let candidateSort = try await cooperativelySorted(
            filtered,
            requestBudget: requestBudget,
            phase: "time_session_sort",
            by: sessionSortComparator(by: "last_activity", idleThresholdMinutes: idleThresholdMinutes)
        )
        if let diagnostic = candidateSort.diagnostic { workDiagnostics.append(diagnostic) }
        let candidates = Array(candidateSort.values.prefix(maxSessionsScanned))
        var scanTruncated = filtered.count > candidates.count
            || inventory.isTruncated
            || candidateSort.diagnostic != nil
        // `recomputeStale` so group_by:session/workspace totals come from the live
        // transcript (matching the calendar path) instead of stale persisted primitives.
        let enrichment = try await Self.enrichingStubBuiltSessions(
            candidates,
            scanner: scanner,
            recomputeStale: true,
            requestBudget: requestBudget
        )
        let enriched = enrichment.sessions
        let sessionsScanned = enrichment.sessionsScanned
        workDiagnostics.append(contentsOf: enrichment.diagnostics)
        if !enrichment.diagnostics.isEmpty { scanTruncated = true }
        // Report the full filtered count
        // `sessionsScanned`/`scanTruncated` convey the bounded-scan semantic separately.
        let totalSessions = filtered.count
        let totalDuration = enriched.reduce(0) { $0 + $1.record.activeDurationSeconds(thresholdMinutes: idleThresholdMinutes) }

        let allGroups = groupSessions(enriched, by: groupBy, includeDetails: includeDetails, idleThresholdMinutes: idleThresholdMinutes)
        let groups = Array(allGroups.prefix(limit))

        return .time(HistoryTimeReply(
            totalSessions: totalSessions,
            totalActiveDurationSeconds: totalDuration,
            truncated: allGroups.count > groups.count,
            sessionsScanned: sessionsScanned,
            scanTruncated: scanTruncated,
            scanDiagnostics: nonEmptyScanDiagnostics(workDiagnostics),
            totalsAreLowerBounds: scanTruncated ? true : nil,
            skippedWorkspaces: nonEmptyDiagnostics(skippedWorkspaces),
            groups: groups
        ))
    }

    // MARK: - On-Demand Transcript Enrichment

    /// Enrich index records that were rebuilt from lightweight stubs with their transcript-derived
    /// v5 fields (duration primitives, keyPaths, toolCount, activity bounds), loaded on demand.
    ///
    /// `rebuildMetadataIndex` loads stubs (transcript=nil) so it does not tax the agent-mode sidebar
    /// and workspace restore; the trade-off is that rebuilt records lack the fields history needs.
    /// Sessions saved or loaded through normal app use already carry these fields, so this only loads
    /// a transcript for genuinely stub-built records — those whose transcript-derived fields are all
    /// absent (`lacksTranscriptDerivedFields`). Any populated v5 field means a real transcript was
    /// already seen and the record is passed through unchanged. The calendar-grouped `time` op already
    /// walks transcripts and does not call this. See `AgentSessionMetadataRecord`
    /// `.enrichingTranscriptDerivedFields(from:)`.
    package static func enrichingStubBuiltSessions(
        _ sessions: [HistoryFilteredSessionRecord],
        scanner: HistorySessionScanning,
        recomputeStale: Bool = false,
        requestBudget: HistoryRequestBudget
    ) async throws -> (
        sessions: [HistoryFilteredSessionRecord],
        diagnostics: [HistoryScanDiagnostic],
        sessionsScanned: Int
    ) {
        var enriched: [HistoryFilteredSessionRecord] = []
        var diagnostics: [HistoryScanDiagnostic] = []
        var sessionsScanned = 0
        enriched.reserveCapacity(sessions.count)
        for (offset, session) in sessions.enumerated() {
            if offset > 0, offset.isMultiple(of: 16) { await Task.yield() }
            if let diagnostic = try await cooperativeCheckpoint(
                requestBudget: requestBudget,
                turnsProcessed: 0,
                checksTurnBudget: false
            ) {
                diagnostics.append(diagnostic)
                return (enriched, diagnostics, sessionsScanned)
            }
            // Skip records that already carry transcript-derived fields. With
            // `recomputeStale` (used by `time`), also recompute when the session file
            // changed since the stored observed signature — so `time` totals aren't
            // read from stale persisted primitives and agree with the calendar path.
            // Listings leave `recomputeStale` off: their per-session duration is an
            // index-inventory value (cheap), not the live-transcript-authoritative one.
            let isStub = session.record.lacksTranscriptDerivedFields
            var isStale = false
            if recomputeStale {
                do {
                    isStale = try await scanner.transcriptDerivedFieldsAreStale(
                        for: session.record,
                        sessionID: session.record.id,
                        workspaceDir: session.workspaceDir,
                        requestBudget: requestBudget,
                        workspaceLocation: session.registeredLocation
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as HistorySessionScannerError {
                    let diagnostic = sessionReadFailureDiagnostic(for: error, phase: "transcript_staleness")
                    diagnostics.append(diagnostic)
                    if isRequestWideStop(diagnostic) {
                        return (enriched, diagnostics, sessionsScanned)
                    }
                    // Preserve truthful stored metadata when this one transcript cannot
                    // be inspected. It remains visible, but is not counted as completed
                    // enrichment work.
                    enriched.append(session)
                    continue
                } catch {
                    diagnostics.append(sessionReadFailureDiagnostic(phase: "transcript_staleness"))
                    enriched.append(session)
                    continue
                }
            }
            if !isStub, !isStale {
                enriched.append(session)
                sessionsScanned += 1
                continue
            }
            do {
                // Use the live transcript even when it has no turns — an empty
                // transcript means zero duration, matching the calendar path. Fall back
                // to the stored record only on an actual load failure (missing/corrupt
                // file), not on a successfully-loaded empty transcript.
                let transcript = try await scanner.loadTranscriptForSearch(
                    sessionID: session.record.id,
                    workspaceDir: session.workspaceDir,
                    requestBudget: requestBudget,
                    workspaceLocation: session.registeredLocation
                )
                enriched.append(
                    HistoryFilteredSessionRecord(
                        record: session.record.enrichingTranscriptDerivedFields(from: transcript.turns),
                        workspaceName: session.workspaceName,
                        workspaceDir: session.workspaceDir,
                        registeredLocation: session.registeredLocation
                    )
                )
                sessionsScanned += 1
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as HistorySessionScannerError {
                let diagnostic = sessionReadFailureDiagnostic(for: error, phase: "transcript_load")
                diagnostics.append(diagnostic)
                if isRequestWideStop(diagnostic) {
                    return (enriched, diagnostics, sessionsScanned)
                }
                enriched.append(session)
            } catch {
                diagnostics.append(sessionReadFailureDiagnostic(phase: "transcript_load"))
                enriched.append(session)
            }
        }
        return (enriched, diagnostics, sessionsScanned)
    }

    package static func sessionReadFailureDiagnostic(
        phase: String,
        retryable: Bool = true
    ) -> HistoryScanDiagnostic {
        HistoryScanDiagnostic(
            kind: .transcriptReadFailure,
            limit: 1,
            consumed: 1,
            unit: .sessions,
            retryable: retryable,
            phase: phase
        )
    }

    package static func sessionReadFailureDiagnostic(
        for error: HistorySessionScannerError,
        phase: String
    ) -> HistoryScanDiagnostic {
        if let diagnostic = error.scanDiagnostic {
            return diagnostic
        }
        switch error {
        case .sessionFileNotFound:
            return sessionReadFailureDiagnostic(phase: phase)
        case .transcriptDecodingFailed, .sessionAuthorityViolation:
            return sessionReadFailureDiagnostic(phase: phase, retryable: false)
        case let .workBudgetExceeded(diagnostic):
            return diagnostic
        }
    }

    package static func isRequestWideStop(_ diagnostic: HistoryScanDiagnostic) -> Bool {
        switch diagnostic.kind {
        case .elapsedTime, .transcriptBytes, .turnCount, .indexBytes, .indexCount,
             .workspaceCount, .workspaceDiscovery:
            true
        case .transcriptFileBytes, .transcriptReadFailure, .workspaceMetadataFileBytes,
             .workspaceMetadataReadFailure, .indexFileBytes, .indexReadFailure,
             .diagnosticCount:
            false
        }
    }
}
