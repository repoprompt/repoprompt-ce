import Foundation
import os
import RepoPromptSettingsCore

/// ISO8601DateFormatter is non-Sendable. Each instance is created here, never escapes
/// and is used only under its lock. Retire the wrapper when a Sendable formatter
/// matches the existing date parsing and wire format on every supported OS.
struct SynchronizedISO8601DateFormatter {
    private let lock: OSAllocatedUnfairLock<ISO8601DateFormatter>

    init(_ options: ISO8601DateFormatter.Options) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = options
        formatter.timeZone = .gmt
        lock = OSAllocatedUnfairLock(uncheckedState: formatter)
    }

    func string(from date: Date) -> String {
        lock.withLockUnchecked { $0.string(from: date) }
    }

    func date(from string: String) -> Date? {
        lock.withLockUnchecked { $0.date(from: string) }
    }
}

package extension HistoryMCPToolService {
    // MARK: - Scoped Session Resolution

    /// Resolve the filtered session set shared by `search` and `time`: apply the
    /// workspace/date scope, and — when `sessionID` is given — validate it is a UUID and
    /// narrow to that one session across all workspaces. Throws a validation error when
    /// `sessionID` is supplied but malformed, so the caller surfaces it instead of
    /// silently broadening the scope.
    static func resolveScopedSessions(
        scanResults: [HistoryWorkspaceScanResult],
        scanner: HistorySessionScanning,
        workspace: String?,
        sessionID: String?,
        from: Date?,
        to: Date?
    ) throws -> [HistoryFilteredSessionRecord] {
        if let sessionID, UUID(uuidString: sessionID) == nil {
            throw HistoryValidationError(message: "Invalid session_id: expected UUID format")
        }
        let matched = scanner.sessionsMatchingFilters(
            scanResults,
            workspace: workspace,
            agentKind: nil,
            model: nil,
            filePath: nil,
            from: from,
            to: to
        )
        if let sessionID, let uuid = UUID(uuidString: sessionID) {
            return matched.filter { $0.record.id == uuid }
        }
        return matched
    }

    // MARK: - Time: Calendar Grouping (per-day attribution)

    /// For day/week/month grouping, each turn's active duration is attributed to the
    /// calendar group (day/week/month) in which the turn's `startedAt` falls. This
    /// prevents double counting: a session active on both Monday and Tuesday contributes
    /// Monday's turns to Monday's group and Tuesday's turns to Tuesday's group.
    /// Inter-group gaps (e.g. overnight) are always idle. Transcript loading is required,
    /// so `maxSessionsScanned` bounds the work.
    static func executeTimeCalendarGrouped(
        _ sessions: [HistoryFilteredSessionRecord],
        groupBy: String,
        calendar: Calendar,
        idleThresholdMinutes: Int,
        includeDetails: Bool,
        dateFrom: Date?,
        dateTo: Date?,
        maxSessionsScanned: Int,
        limit: Int,
        skippedWorkspaces: [String],
        workDiagnostics initialWorkDiagnostics: [HistoryScanDiagnostic],
        scanner: HistorySessionScanning,
        requestBudget: HistoryRequestBudget
    ) async throws -> HistoryToolReply {
        let dateLabels = makeDateOnlyFormatter(timeZone: calendar.timeZone)

        /// Group boundary for a date: [start, end) + key. Used to clip each turn's
        /// interval to the group it falls in, so a turn that crosses a group boundary
        /// (e.g. spans midnight) contributes only its in-boundary portion to each group
        /// — preventing an overlap with a turn in the next group from being counted
        /// twice (the all-turns session path merges it once).
        func groupBounds(for date: Date) -> (start: Date, end: Date, key: String)? {
            let component: Calendar.Component
            switch groupBy {
            case "day": component = .day
            case "week": component = .weekOfYear
            case "month": component = .month
            default: return nil
            }
            guard let interval = calendar.dateInterval(of: component, for: date) else { return nil }
            let fullDate = dateLabels.string(from: interval.start)
            let key = component == .month ? String(fullDate.dropLast(3)) : fullDate
            return (interval.start, interval.end, key)
        }

        var sessionsScanned = 0
        var sessionsAttempted = 0
        var workDiagnostics = initialWorkDiagnostics
        var scanTruncated = !workDiagnostics.isEmpty
        var turnsProcessed = 0
        var collectionUnitsProcessed = 0
        var budgetStopped = false

        var groupKeys: Set<String> = []
        var groupSessionIDs: [String: Set<UUID>] = [:]
        var groupDuration: [String: Int] = [:]
        var groupTurns: [String: Int] = [:]
        var groupToolCalls: [String: Int] = [:]
        var sessionNames: [UUID: String] = [:]
        var detailDuration: [String: [UUID: Int]] = [:]
        var detailTurns: [String: [UUID: Int]] = [:]

        let orderedSessionSort = try await cooperativelySorted(
            sessions,
            requestBudget: requestBudget,
            phase: "calendar_session_sort",
            by: sessionSortComparator(by: "last_activity", idleThresholdMinutes: idleThresholdMinutes)
        )
        let orderedSessions = orderedSessionSort.values
        if let diagnostic = orderedSessionSort.diagnostic {
            workDiagnostics.append(diagnostic)
            scanTruncated = true
        }
        calendarLoop: for session in orderedSessions {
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
                let diagnostic = sessionReadFailureDiagnostic(for: error, phase: "calendar_transcript_scan")
                workDiagnostics.append(diagnostic)
                scanTruncated = true
                if isRequestWideStop(diagnostic) { break }
                continue
            } catch {
                workDiagnostics.append(sessionReadFailureDiagnostic(phase: "calendar_transcript_scan"))
                scanTruncated = true
                continue
            }

            let sid = session.record.id
            sessionNames[sid] = session.record.name
            // Bucket this session's turn intervals by group key, then compute the merged
            // active duration per group — same sort+merge+`<=threshold` math as
            // `AgentSessionMetadataRecord.activeDurationSeconds(thresholdMinutes:)`, so
            // overlapping/nested/out-of-order turns aren't double-counted and gaps are
            // measured between merged intervals (the raw `prevEnd` approach regressed on
            // nested turns and double-counted overlaps).
            var intervalsByKey: [String: [(start: Date, end: Date)]] = [:]
            var turnsByKey: [String: Int] = [:]
            var toolCallsByKey: [String: Int] = [:]

            for turn in transcript.turns {
                if let diagnostic = try await cooperativeCheckpoint(
                    requestBudget: requestBudget,
                    turnsProcessed: turnsProcessed,
                    checksTurnBudget: true
                ) {
                    workDiagnostics.append(diagnostic)
                    scanTruncated = true
                    budgetStopped = true
                    break
                }
                turnsProcessed += 1
                let start = turn.startedAt
                if let dateFrom, start < dateFrom { continue }
                if let dateTo, start > dateTo { continue }
                // The turn (and its tool calls) belong to the group it started in.
                guard let startGroup = groupBounds(for: start) else { continue }
                turnsByKey[startGroup.key, default: 0] += 1
                if let tc = turn.summary?.toolCount, tc > 0 {
                    toolCallsByKey[startGroup.key, default: 0] += tc
                } else {
                    var fallbackToolCalls = 0
                    spanLoop: for span in turn.responseSpans {
                        for activity in span.activities {
                            collectionUnitsProcessed += 1
                            if collectionUnitsProcessed.isMultiple(of: 64),
                               let diagnostic = try await cooperativeCollectionCheckpoint(
                                   requestBudget: requestBudget,
                                   unitsProcessed: collectionUnitsProcessed,
                                   phase: "calendar_activity_scan"
                               )
                            {
                                workDiagnostics.append(diagnostic)
                                scanTruncated = true
                                budgetStopped = true
                                break spanLoop
                            }
                            if activity.toolExecution != nil { fallbackToolCalls += 1 }
                        }
                    }
                    if budgetStopped { break }
                    toolCallsByKey[startGroup.key, default: 0] += fallbackToolCalls
                }

                // Treat each observed request/provider/activity timestamp as a point of work.
                // The idle threshold then decides which gaps are active, including gaps inside
                // one long-lived turn. Using the full turn boundary here made approval waits and
                // resumed multi-day turns look continuously active.
                for interval in AgentSessionMetadataRecord.activityIntervals(from: turn) {
                    if interval.start == interval.end {
                        guard let group = groupBounds(for: interval.start) else { continue }
                        intervalsByKey[group.key, default: []].append(interval)
                        continue
                    }

                    var cursor = interval.start
                    while cursor < interval.end {
                        collectionUnitsProcessed += 1
                        if collectionUnitsProcessed.isMultiple(of: 64),
                           let diagnostic = try await cooperativeCollectionCheckpoint(
                               requestBudget: requestBudget,
                               unitsProcessed: collectionUnitsProcessed,
                               phase: "calendar_interval_expansion"
                           )
                        {
                            workDiagnostics.append(diagnostic)
                            scanTruncated = true
                            budgetStopped = true
                            break
                        }
                        guard let group = groupBounds(for: cursor) else { break }
                        let clippedEnd = min(interval.end, group.end)
                        intervalsByKey[group.key, default: []].append((cursor, clippedEnd))
                        cursor = clippedEnd
                    }
                    if budgetStopped { break }
                }
                if budgetStopped { break }
            }

            if budgetStopped { break calendarLoop }

            for (key, intervals) in intervalsByKey {
                try Task.checkCancellation()
                let activeSeconds = AgentSessionMetadataRecord.activeDurationSeconds(intervals: intervals, thresholdMinutes: idleThresholdMinutes)
                groupKeys.insert(key)
                groupSessionIDs[key, default: []].insert(sid)
                groupDuration[key, default: 0] += activeSeconds
                groupTurns[key, default: 0] += turnsByKey[key] ?? 0
                groupToolCalls[key, default: 0] += toolCallsByKey[key] ?? 0
                if includeDetails {
                    detailDuration[key, default: [:]][sid, default: 0] += activeSeconds
                    detailTurns[key, default: [:]][sid, default: 0] += turnsByKey[key] ?? 0
                }
            }
            sessionsScanned += 1
        }

        let keySort = try await cooperativelySorted(
            Array(groupKeys),
            requestBudget: requestBudget,
            phase: "calendar_group_sort",
            by: >
        )
        if let diagnostic = keySort.diagnostic {
            workDiagnostics.append(diagnostic)
            scanTruncated = true
        }
        var allGroupDTOs: [HistoryTimeReply.GroupDTO] = []
        allGroupDTOs.reserveCapacity(keySort.values.count)
        for (groupIndex, key) in keySort.values.enumerated() {
            if groupIndex.isMultiple(of: 64),
               let diagnostic = try await cooperativeCollectionCheckpoint(
                   requestBudget: requestBudget,
                   unitsProcessed: groupIndex,
                   phase: "calendar_dto_construction"
               )
            {
                workDiagnostics.append(diagnostic)
                scanTruncated = true
                break
            }
            let details: [HistoryTimeReply.GroupDTO.DetailDTO]?
            if includeDetails {
                let dd = detailDuration[key] ?? [:]
                let dt = detailTurns[key] ?? [:]
                let detailSort = try await cooperativelySorted(
                    Array(dd.keys),
                    requestBudget: requestBudget,
                    phase: "calendar_detail_sort",
                    by: { $0.uuidString < $1.uuidString }
                )
                if let diagnostic = detailSort.diagnostic {
                    workDiagnostics.append(diagnostic)
                    scanTruncated = true
                }
                details = detailSort.values.map { sid in
                    HistoryTimeReply.GroupDTO.DetailDTO(
                        sessionID: sid.uuidString,
                        sessionName: sessionNames[sid] ?? "",
                        activeDurationSeconds: dd[sid] ?? 0,
                        turnCount: dt[sid] ?? 0
                    )
                }
            } else { details = nil }
            allGroupDTOs.append(HistoryTimeReply.GroupDTO(
                key: key,
                sessions: groupSessionIDs[key]?.count ?? 0,
                activeDurationSeconds: groupDuration[key] ?? 0,
                turnCount: groupTurns[key] ?? 0,
                toolCallCount: groupToolCalls[key] ?? 0,
                details: details
            ))
        }

        let groupDTOs = Array(allGroupDTOs.prefix(limit))
        let totalDuration = allGroupDTOs.reduce(0) { $0 + $1.activeDurationSeconds }
        return .time(HistoryTimeReply(
            totalSessions: sessions.count,
            totalActiveDurationSeconds: totalDuration,
            truncated: allGroupDTOs.count > groupDTOs.count,
            sessionsScanned: sessionsScanned,
            scanTruncated: scanTruncated,
            scanDiagnostics: nonEmptyScanDiagnostics(workDiagnostics),
            totalsAreLowerBounds: scanTruncated ? true : nil,
            skippedWorkspaces: nonEmptyDiagnostics(skippedWorkspaces),
            groups: groupDTOs
        ))
    }

    // MARK: - Sorting

    static func cooperativelySorted<Element>(
        _ values: [Element],
        requestBudget: HistoryRequestBudget,
        phase: String,
        by areInIncreasingOrder: (Element, Element) -> Bool
    ) async throws -> (values: [Element], diagnostic: HistoryScanDiagnostic?) {
        try Task.checkCancellation()
        if let diagnostic = requestBudget.elapsedDiagnostic(phase: phase) {
            return (values, diagnostic)
        }
        guard values.count > 1 else { return (values, nil) }

        // Bottom-up stable merge sort provides deterministic checkpoints inside the
        // sort rather than only before and after an opaque stdlib sort.
        var source = values
        var destination = values
        var width = 1
        var unitsProcessed = 0
        while width < source.count {
            var lowerBound = 0
            while lowerBound < source.count {
                let middle = min(lowerBound + width, source.count)
                let upperBound = min(lowerBound + width * 2, source.count)
                var left = lowerBound
                var right = middle
                var output = lowerBound
                while output < upperBound {
                    unitsProcessed += 1
                    if unitsProcessed.isMultiple(of: 256),
                       let diagnostic = try await cooperativeCollectionCheckpoint(
                           requestBudget: requestBudget,
                           unitsProcessed: unitsProcessed,
                           phase: phase
                       )
                    {
                        return (source, diagnostic)
                    }
                    if left < middle,
                       right >= upperBound || !areInIncreasingOrder(source[right], source[left])
                    {
                        destination[output] = source[left]
                        left += 1
                    } else {
                        destination[output] = source[right]
                        right += 1
                    }
                    output += 1
                }
                lowerBound += width * 2
            }
            swap(&source, &destination)
            width *= 2
        }
        return (source, requestBudget.elapsedDiagnostic(phase: phase))
    }

    static func sessionSortComparator(
        by sortRaw: String,
        idleThresholdMinutes: Int
    ) -> (HistoryFilteredSessionRecord, HistoryFilteredSessionRecord) -> Bool {
        switch sortRaw {
        case "duration":
            { $0.record.activeDurationSeconds(thresholdMinutes: idleThresholdMinutes) > $1.record.activeDurationSeconds(thresholdMinutes: idleThresholdMinutes) }
        case "turn_count":
            { $0.record.transcriptTurnCount > $1.record.transcriptTurnCount }
        case "last_activity":
            fallthrough
        default:
            { ($0.record.lastActivityAt ?? $0.record.savedAt) > ($1.record.lastActivityAt ?? $1.record.savedAt) }
        }
    }

    // MARK: - Grouping

    static func groupSessions(
        _ sessions: [HistoryFilteredSessionRecord],
        by groupBy: String,
        includeDetails: Bool,
        idleThresholdMinutes: Int
    ) -> [HistoryTimeReply.GroupDTO] {
        let calendar = Calendar.current

        switch groupBy {
        case "day":
            return buildGroups(sessions, keyProvider: { iso8601DateOnly.string(from: $0.record.lastActivityAt ?? $0.record.activityDate) }, sortKeys: { $0.sort(by: >) }, includeDetails: includeDetails, idleThresholdMinutes: idleThresholdMinutes)
        case "week":
            return buildGroups(
                sessions,
                keyProvider: { session in
                    let activityDate = session.record.lastActivityAt ?? session.record.activityDate
                    guard let weekStart = calendar.date(from: calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: activityDate)) else {
                        return iso8601DateOnly.string(from: activityDate)
                    }
                    return iso8601DateOnly.string(from: weekStart)
                },
                sortKeys: { $0.sort(by: >) },
                includeDetails: includeDetails,
                idleThresholdMinutes: idleThresholdMinutes
            )
        case "month":
            return buildGroups(
                sessions,
                keyProvider: { session in
                    let components = calendar.dateComponents([.year, .month], from: session.record.lastActivityAt ?? session.record.activityDate)
                    return String(format: "%04d-%02d", components.year ?? 0, components.month ?? 0)
                },
                sortKeys: { $0.sort(by: >) },
                includeDetails: includeDetails,
                idleThresholdMinutes: idleThresholdMinutes
            )
        case "session":
            return buildGroups(sessions, keyProvider: { $0.record.id.uuidString }, sortKeys: nil, includeDetails: includeDetails, idleThresholdMinutes: idleThresholdMinutes)
        case "workspace":
            return buildGroups(sessions, keyProvider: { $0.workspaceName }, sortKeys: { $0.sort() }, includeDetails: includeDetails, idleThresholdMinutes: idleThresholdMinutes)
        default:
            return []
        }
    }

    /// Build group DTOs from sessions by a derived key. Unifies the three former
    /// `[[String: Any]]` builders (calendar component / session / workspace), which
    /// differed only in key derivation and sort direction. Keys preserve first-
    /// occurrence insertion order unless `sortKeys` reorders them (descending for
    /// calendar groups, ascending for workspace, untouched for per-session).
    static func buildGroups(
        _ sessions: [HistoryFilteredSessionRecord],
        keyProvider: (HistoryFilteredSessionRecord) -> String,
        sortKeys: ((inout [String]) -> Void)?,
        includeDetails: Bool,
        idleThresholdMinutes: Int
    ) -> [HistoryTimeReply.GroupDTO] {
        var orderedKeys: [String] = []
        var grouped: [String: [HistoryFilteredSessionRecord]] = [:]
        for session in sessions {
            let key = keyProvider(session)
            if grouped[key] == nil { orderedKeys.append(key) }
            grouped[key, default: []].append(session)
        }
        if let sortKeys { sortKeys(&orderedKeys) }

        return orderedKeys.compactMap { key in
            guard let sessionsInGroup = grouped[key] else { return nil }
            let totalDuration = sessionsInGroup.reduce(0) { $0 + $1.record.activeDurationSeconds(thresholdMinutes: idleThresholdMinutes) }
            let totalTurns = sessionsInGroup.reduce(0) { $0 + $1.record.transcriptTurnCount }
            let totalToolCalls = sessionsInGroup.reduce(0) { $0 + $1.record.toolCallCount }

            return HistoryTimeReply.GroupDTO(
                key: key,
                sessions: sessionsInGroup.count,
                activeDurationSeconds: totalDuration,
                turnCount: totalTurns,
                toolCallCount: totalToolCalls,
                details: includeDetails
                    ? sessionsInGroup.map { s in
                        HistoryTimeReply.GroupDTO.DetailDTO(
                            sessionID: s.record.id.uuidString,
                            sessionName: s.record.name,
                            activeDurationSeconds: s.record.activeDurationSeconds(thresholdMinutes: idleThresholdMinutes),
                            turnCount: s.record.transcriptTurnCount
                        )
                    }
                    : nil
            )
        }
    }

    // MARK: - get_session Rendering

    static func clampGetSessionContextTurns(_ value: Int?) -> Int {
        guard let value else { return 1 }
        return max(0, min(value, 5))
    }

    static func getSessionTargetTurnIndex(args: [String: HistoryToolArgumentValue], totalTurns: Int) -> Int {
        if let aroundTurn = args["around_turn"]?.intValue, (0 ..< totalTurns).contains(aroundTurn) {
            return aroundTurn
        }
        if let turnStart = args["turn_start"]?.intValue, (0 ..< totalTurns).contains(turnStart) {
            return turnStart
        }
        return 0
    }

    static func getSessionContentBudget(maxChars: Int) -> Int {
        // `max_chars` applies to the user-visible formatted tool output, not just
        // raw transcript text. Reserve ~28% for headings, bullets, and retry hints so
        // the formatter can stay near the caller's requested token budget. The same
        // fraction is used at every budget, so the curve is continuous (no cliff
        // between small and large budgets) and large budgets keep their ~72% share.
        let reserve = max(1, Int(Double(maxChars) * 0.28))
        return max(1, maxChars - reserve)
    }

    static func resolveGetSessionTurnRange(
        args: [String: HistoryToolArgumentValue],
        totalTurns: Int,
        contextTurns: Int
    ) throws -> Range<Int> {
        if let aroundTurn = args["around_turn"]?.intValue {
            guard (0 ..< totalTurns).contains(aroundTurn) else {
                throw HistoryValidationError(message: "around_turn must be between 0 and \(max(0, totalTurns - 1))")
            }
            let start = max(0, aroundTurn - contextTurns)
            let end = min(totalTurns, aroundTurn + contextTurns + 1)
            return start ..< end
        }

        guard let start = args["turn_start"]?.intValue else {
            throw HistoryValidationError(message: "get_session requires around_turn from a search result, or turn_start/turn_end for a bounded range")
        }
        let requestedEnd = args["turn_end"]?.intValue ?? start
        guard start >= 0, start < totalTurns else {
            throw HistoryValidationError(message: "turn_start must be between 0 and \(max(0, totalTurns - 1))")
        }
        guard requestedEnd >= start else {
            throw HistoryValidationError(message: "turn_end must be greater than or equal to turn_start")
        }
        let cappedEndInclusive = min(totalTurns - 1, min(requestedEnd, start + 19))
        return start ..< (cappedEndInclusive + 1)
    }

    static func normalizedGetSessionRoles(_ rawRoles: [String]?) -> Set<String> {
        let roles = rawRoles?.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }.filter { !$0.isEmpty }
        guard let roles, !roles.isEmpty else {
            return ["user", "assistant", "error", "summary"]
        }
        return Set(roles)
    }

    static func renderGetSessionTurn(
        _ turn: AgentTranscriptTurn,
        turnIndex: Int,
        roles: Set<String>,
        tokenUsage: [AgentTokenUsagePersist],
        remainingChars: inout Int,
        requestBudget: HistoryRequestBudget
    ) async throws -> (
        dto: HistoryGetSessionReply.TurnDTO,
        truncated: Bool,
        diagnostic: HistoryScanDiagnostic?
    ) {
        var entries: [HistoryGetSessionReply.EntryDTO] = []
        var turnTruncated = false
        var entriesOmitted = 0
        var diagnostic: HistoryScanDiagnostic?
        var toolCounts: [String: Int] = [:]
        var toolOrder: [String] = []
        let requestText: String?
        if roles.contains("user"), let request = nonEmptyText(turn.request?.text), remainingChars > 0 {
            let clipped = clipHistoryText(request, maxChars: min(2000, remainingChars))
            requestText = clipped.text
            remainingChars -= clipped.text.count
            turnTruncated = turnTruncated || clipped.truncated
        } else {
            requestText = nil
        }

        // Recovery diagnostics ride the summary projection: they are emitted under the
        // "summary" role for non-full tiers, independent of `isStructurallyCompacted`, so
        // a demoted turn that still retains its conclusion exposes the notice too.
        if turn.retentionTier != .full, roles.contains("summary") {
            let diagnostics = turn.summary?.normalizedRecoveryDiagnostics ?? []
            let rendersConclusion = turn.isStructurallyCompacted
                ? historySummaryText(turn.summary) != nil
                : roles.contains("assistant") && turn.conclusionActivityID != nil
            let diagnosticEntryLimit = maxGetSessionEntriesPerTurn - (rendersConclusion ? 1 : 0)
            for diagnostic in diagnostics where remainingChars > 0 {
                if entries.count >= diagnosticEntryLimit {
                    entriesOmitted += 1
                    turnTruncated = true
                    continue
                }
                appendGetSessionEntry(
                    role: "summary",
                    text: diagnostic.text,
                    perEntryMaxChars: AgentTranscriptRecoveryDiagnostic.maximumTextLength,
                    entries: &entries,
                    remainingChars: &remainingChars,
                    turnTruncated: &turnTruncated
                )
            }
        }

        if turn.isStructurallyCompacted, roles.contains("summary"), let summaryText = historySummaryText(turn.summary), remainingChars > 0 {
            if entries.count >= maxGetSessionEntriesPerTurn {
                entriesOmitted += 1
                turnTruncated = true
            } else {
                appendGetSessionEntry(
                    role: "summary",
                    text: summaryText,
                    perEntryMaxChars: 2000,
                    entries: &entries,
                    remainingChars: &remainingChars,
                    turnTruncated: &turnTruncated
                )
            }
        }

        for (activityIndex, activity) in turn.allActivities.enumerated() {
            if activityIndex.isMultiple(of: 64),
               let checkpoint = try await cooperativeCollectionCheckpoint(
                   requestBudget: requestBudget,
                   unitsProcessed: activityIndex,
                   phase: "get_session_activity_render"
               )
            {
                diagnostic = checkpoint
                turnTruncated = true
                break
            }
            if let tool = activity.toolExecution {
                let key = "\(tool.toolName ?? "unknown") \(tool.status.rawValue)"
                if toolCounts[key] == nil { toolOrder.append(key) }
                toolCounts[key, default: 0] += 1
            }
            guard remainingChars > 0 else {
                turnTruncated = true
                break
            }
            guard let role = getSessionRole(for: activity.role), roles.contains(role) else {
                continue
            }
            if entries.count >= maxGetSessionEntriesPerTurn {
                entriesOmitted += 1
                turnTruncated = true
                continue
            }
            let text: String?
            let perEntryMaxChars: Int
            if role == "tool" {
                text = getSessionToolSummary(activity)
                perEntryMaxChars = 500
            } else {
                text = nonEmptyText(activity.text)
                perEntryMaxChars = role == "error" ? 500 : 4000
            }
            guard let text else { continue }
            appendGetSessionEntry(
                role: role,
                text: text,
                perEntryMaxChars: perEntryMaxChars,
                entries: &entries,
                remainingChars: &remainingChars,
                turnTruncated: &turnTruncated
            )
        }

        return (
            HistoryGetSessionReply.TurnDTO(
                turnIndex: turnIndex,
                startedAt: iso8601DateTime.string(from: turn.startedAt),
                requestText: requestText,
                toolCallSummary: roles.contains("tool")
                    ? nil
                    : getSessionToolCallSummary(counts: toolCounts, order: toolOrder),
                runIDs: Array(Set(turn.responseSpans.compactMap(\.runID))).map(\.uuidString).sorted(),
                tokenUsage: tokenUsage.map {
                    HistoryGetSessionReply.TokenUsageDTO(
                        runID: $0.runID?.uuidString,
                        turnID: $0.turnID?.uuidString,
                        inputTokens: $0.promptTokens,
                        outputTokens: $0.completionTokens,
                        contextUsedTokens: $0.contextUsedTokens,
                        estimatedUserInputTokens: $0.estimatedUserInputTokens,
                        estimatedToolInputTokens: $0.estimatedToolInputTokens,
                        estimatedToolOutputTokens: $0.estimatedToolOutputTokens,
                        timestamp: iso8601DateTime.string(from: $0.timestamp)
                    )
                },
                entries: entries,
                truncated: turnTruncated,
                entriesOmitted: entriesOmitted > 0 ? entriesOmitted : nil
            ),
            turnTruncated,
            diagnostic
        )
    }

    static func appendGetSessionEntry(
        role: String,
        text: String,
        perEntryMaxChars: Int,
        entries: inout [HistoryGetSessionReply.EntryDTO],
        remainingChars: inout Int,
        turnTruncated: inout Bool
    ) {
        let clipped = clipHistoryText(text, maxChars: min(perEntryMaxChars, remainingChars))
        entries.append(HistoryGetSessionReply.EntryDTO(
            role: role,
            text: clipped.text,
            truncated: clipped.truncated
        ))
        remainingChars -= clipped.text.count
        turnTruncated = turnTruncated || clipped.truncated
    }

    static func getSessionRole(for role: AgentTranscriptActivityRole) -> String? {
        switch role {
        case .assistant:
            "assistant"
        case .toolExecution:
            "tool"
        case .error:
            "error"
        case .progress, .note, .system:
            "system"
        case .thinking:
            "thinking"
        }
    }

    static func getSessionToolSummary(_ activity: AgentTranscriptActivity) -> String? {
        guard let tool = activity.toolExecution else {
            return nonEmptyText(activity.text)
        }
        var parts = ["[tool:", tool.toolName ?? "unknown", tool.status.rawValue + "]"]
        if let summary = nonEmptyText(tool.summaryText) {
            parts.append(summary.replacingOccurrences(of: "\n", with: " "))
        }
        return parts.joined(separator: " ")
    }

    static func getSessionToolCallSummary(
        counts: [String: Int],
        order: [String]
    ) -> String? {
        guard !order.isEmpty else { return nil }
        let shown = order.prefix(5).map { key in
            let count = counts[key] ?? 0
            return count == 1 ? key : "\(key) ×\(count)"
        }.joined(separator: ", ")
        let omittedKinds = max(0, order.count - 5)
        return omittedKinds > 0 ? "\(shown), +\(omittedKinds) more" : shown
    }

    static func historySummaryText(_ summary: AgentTranscriptTurnSummary?) -> String? {
        guard let summary else { return nil }
        return nonEmptyText(summary.compactConclusionText)
            ?? nonEmptyText(summary.conclusionText)
            ?? nonEmptyText(summary.middleSummaryText)
            ?? nonEmptyText(summary.requestText)
    }

    static func nonEmptyText(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func clipHistoryText(_ text: String, maxChars: Int) -> (text: String, truncated: Bool) {
        guard maxChars > 0 else { return ("", true) }
        guard text.count > maxChars else { return (text, false) }
        if maxChars == 1 { return ("…", true) }
        return (String(text.prefix(maxChars - 1)) + "…", true)
    }

    // MARK: - Snippet Extraction

    /// Extract a ~200-char snippet centered on the first occurrence of the query in text.
    /// Clamps to string bounds. Returns the full text if the text is short.
    static func extractSnippet(text: String, query: String) -> String {
        guard let range = text.range(of: query, options: .caseInsensitive)
        else {
            // Fallback: return prefix of text.
            let end = text.index(text.startIndex, offsetBy: min(200, text.count), limitedBy: text.endIndex) ?? text.endIndex
            return String(text[..<end])
        }

        let matchLower = range.lowerBound
        let matchUpper = range.upperBound

        // Take ±100 chars around the match.
        let contextRadius = 100
        let snippetStart = text.index(matchLower, offsetBy: -contextRadius, limitedBy: text.startIndex) ?? text.startIndex
        let snippetEnd = text.index(matchUpper, offsetBy: contextRadius, limitedBy: text.endIndex) ?? text.endIndex

        return String(text[snippetStart ..< snippetEnd])
    }

    // MARK: - Role Mapping

    /// Map an ``AgentTranscriptActivityRole`` to a user-facing role string for the search response.
    static func mapActivityRole(_ role: AgentTranscriptActivityRole) -> String {
        switch role {
        case .assistant, .thinking:
            "assistant"
        case .toolExecution:
            "tool"
        case .progress, .note, .system, .error:
            "system"
        }
    }

    // MARK: - Helpers

    /// Datetime bounds represent exact instants. Date-only bounds use the
    /// calendar's day when supplied, and default to UTC for other history queries.
    static func parseDateBound(_ value: String?, isUpperBound: Bool, calendar: Calendar? = nil) -> Date? {
        guard let stringValue = value, !stringValue.isEmpty else { return nil }
        if let date = iso8601WithFractionalSeconds.date(from: stringValue) {
            return date
        }
        if let date = iso8601DateTime.date(from: stringValue) {
            return date
        }
        if let calendar {
            let formatter = makeDateOnlyFormatter(timeZone: calendar.timeZone)
            guard let date = formatter.date(from: stringValue),
                  let day = calendar.dateInterval(of: .day, for: date) else { return nil }
            // Include the last representable instant before the next local day.
            return isUpperBound ? Date(timeIntervalSinceReferenceDate: day.end.timeIntervalSinceReferenceDate.nextDown) : day.start
        }
        guard let midnight = iso8601DateOnly.date(from: stringValue) else { return nil }
        return isUpperBound ? midnight.addingTimeInterval(86399) : midnight
    }

    static func parseValidatedDateBound(
        _ value: String?,
        parameterName: String,
        isUpperBound: Bool,
        calendar: Calendar? = nil
    ) throws -> Date? {
        guard let value, !value.isEmpty else { return nil }
        guard let parsed = parseDateBound(value, isUpperBound: isUpperBound, calendar: calendar) else {
            throw HistoryValidationError(message: "Invalid '\(parameterName)' value '\(value)': expected ISO 8601 date or datetime")
        }
        return parsed
    }

    static func clippedTurnRequestText(_ text: String?) -> String? {
        guard let text else { return nil }
        let maxLength = 240
        guard text.count > maxLength else { return text }
        return String(text.prefix(maxLength - 1)) + "…"
    }

    static func historyPath(_ keyPath: String, matches query: String) -> Bool {
        let normalizedKey = normalizedHistoryPath(keyPath)
        let normalizedQuery = normalizedHistoryPath(query)
        guard !normalizedKey.isEmpty, !normalizedQuery.isEmpty else { return false }

        return normalizedKey.localizedCaseInsensitiveContains(normalizedQuery)
            || normalizedQuery.hasSuffix("/\(normalizedKey)")
    }

    static func normalizedHistoryPath(_ path: String) -> String {
        path.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true)
            .joined(separator: "/")
            .lowercased()
    }

    static func scanDiagnostics(from scanResults: [HistoryWorkspaceScanResult]) -> [String] {
        var counts: [String: Int] = [:]
        var order: [String] = []
        for result in scanResults {
            let reason: String? = if result.indexReadFailed {
                "unreadable index"
            } else if let schemaVersion = result.indexSchemaVersion {
                "stale index schema v\(schemaVersion)"
            } else {
                nil
            }
            guard let reason else { continue }
            if counts[reason] == nil { order.append(reason) }
            counts[reason, default: 0] += 1
        }
        return order.prefix(10).map { reason in
            "\(reason): \(counts[reason] ?? 0)"
        }
    }

    static func nonEmptyDiagnostics(_ diagnostics: [String]) -> [String]? {
        diagnostics.isEmpty ? nil : diagnostics
    }

    static func nonEmptyScanDiagnostics(
        _ diagnostics: [HistoryScanDiagnostic]
    ) -> [HistoryScanDiagnostic]? {
        guard !diagnostics.isEmpty else { return nil }

        struct Key: Hashable {
            let kind: HistoryScanDiagnostic.Kind
            let phase: String?
            let retryable: Bool
        }

        var order: [Key] = []
        var grouped: [Key: HistoryScanDiagnostic] = [:]
        for diagnostic in diagnostics {
            let key = Key(
                kind: diagnostic.kind,
                phase: diagnostic.phase,
                retryable: diagnostic.retryable
            )
            if var existing = grouped[key] {
                existing = HistoryScanDiagnostic(
                    kind: existing.kind,
                    limit: max(existing.limit, diagnostic.limit),
                    consumed: max(existing.consumed, diagnostic.consumed),
                    unit: existing.unit,
                    retryable: existing.retryable,
                    phase: existing.phase,
                    count: existing.count + diagnostic.count
                )
                grouped[key] = existing
            } else {
                order.append(key)
                grouped[key] = diagnostic
            }
        }

        let maximumGroups = 16
        var result = order.prefix(maximumGroups).compactMap { grouped[$0] }
        let omitted = max(0, order.count - maximumGroups)
        if omitted > 0 {
            result.append(HistoryScanDiagnostic(
                kind: .diagnosticCount,
                limit: Int64(maximumGroups),
                consumed: Int64(omitted),
                unit: .sessions,
                phase: "diagnostic_aggregation",
                count: omitted
            ))
        }
        return result
    }

    static func cooperativeCollectionCheckpoint(
        requestBudget: HistoryRequestBudget,
        unitsProcessed: Int,
        phase: String
    ) async throws -> HistoryScanDiagnostic? {
        try Task.checkCancellation()
        if unitsProcessed > 0, unitsProcessed.isMultiple(of: 64) {
            await Task.yield()
            try Task.checkCancellation()
        }
        return requestBudget.elapsedDiagnostic(phase: phase)
    }

    static func cooperativeCheckpoint(
        requestBudget: HistoryRequestBudget,
        turnsProcessed: Int,
        checksTurnBudget: Bool
    ) async throws -> HistoryScanDiagnostic? {
        try Task.checkCancellation()
        if checksTurnBudget, turnsProcessed >= requestBudget.maxTurns {
            return HistoryScanDiagnostic(
                kind: .turnCount,
                limit: Int64(requestBudget.maxTurns),
                consumed: Int64(turnsProcessed),
                unit: .turns,
                phase: "transcript_scan"
            )
        }
        if turnsProcessed > 0,
           turnsProcessed.isMultiple(of: max(1, requestBudget.yieldEveryTurns))
        {
            await Task.yield()
            try Task.checkCancellation()
        }
        return requestBudget.elapsedDiagnostic(phase: "service_processing")
    }

    static func clampLimit(_ value: Int?, default defaultValue: Int, max maxValue: Int) -> Int {
        guard let intValue = value else { return defaultValue }
        return max(1, min(intValue, maxValue))
    }

    /// Resolve `idle_threshold_minutes` to a validated threshold. Omitted/null uses
    /// `AgentSessionMetadataRecord.defaultIdleThresholdMinutes`; out-of-range or
    /// non-integer values throw a validation error (no clamping). Callers map the thrown
    /// error to an error reply.
    static func resolveIdleThreshold(_ value: HistoryToolArgumentValue?) throws -> Int {
        let rawDefault = (UserDefaults.standard.object(forKey: Self.idleThresholdSettingsKey) as? Int) ?? AgentSessionMetadataRecord.defaultIdleThresholdMinutes
        // Clamp the stored default: explicit args are validated to 0...1440, but a raw
        // `defaults write` (or any future writer) could store an out-of-range value.
        let defaultThreshold = min(max(0, rawDefault), 1440)
        guard let value else { return defaultThreshold }
        guard let intValue = value.intValue else {
            throw HistoryValidationError(message: "idle_threshold_minutes must be an integer")
        }
        guard (0 ... 1440).contains(intValue) else {
            throw HistoryValidationError(message: "idle_threshold_minutes must be between 0 and 1440")
        }
        return intValue
    }

    static func resolveMaxSessionsScanned(_ value: HistoryToolArgumentValue?) throws -> Int {
        guard let value else { return defaultMaxSessionsScanned }
        guard let intValue = value.intValue else {
            throw HistoryValidationError(message: "max_sessions_scanned must be an integer")
        }
        guard intValue > 0 else {
            throw HistoryValidationError(message: "max_sessions_scanned must be greater than 0")
        }
        return min(intValue, absoluteMaxSessionsScanned)
    }

    // MARK: - Shared Formatters

    /// ISO 8601 datetime with fractional seconds (for parsing inputs that include them).
    internal static let iso8601WithFractionalSeconds = SynchronizedISO8601DateFormatter([.withInternetDateTime, .withFractionalSeconds])

    /// ISO 8601 datetime without fractional seconds — used both to parse inputs and to
    /// render response timestamps (`first_activity_at`, `last_activity_at`, `timestamp`).
    internal static let iso8601DateTime = SynchronizedISO8601DateFormatter(.withInternetDateTime)

    /// ISO 8601 full date (`yyyy-MM-dd`) — used to parse date-only bounds and to render
    /// day/week group keys.
    internal static let iso8601DateOnly = SynchronizedISO8601DateFormatter(.withFullDate)

    static func makeDateOnlyFormatter(timeZone: TimeZone) -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        formatter.timeZone = timeZone
        return formatter
    }

    // MARK: - Validation Error

    struct HistoryValidationError: LocalizedError {
        package let message: String
        package var errorDescription: String? {
            message
        }
    }

    // MARK: - Search Match (intermediate)

    struct HistorySearchMatch {
        package let sessionID: UUID
        package let sessionName: String
        package let workspaceName: String
        package let turnIndex: Int
        package let role: String
        package let timestamp: Date
        package let snippet: String
        package let source: String
        package let turnRequestText: String?
    }
}
