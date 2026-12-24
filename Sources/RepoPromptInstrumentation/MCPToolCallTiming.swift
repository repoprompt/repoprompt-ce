import Foundation
import OSLog

/// Release-enabled, per-call timing for `tools/call`; see docs/architecture/source-layout.md.
///
/// Stages are exclusive and sum to the total. Sections are finer spans within them: the ones
/// a tool marks through `measure`, plus every phase already reported for the watchdog through
/// `MCPToolExecutionHandlerPhaseContext`. Marking a section is synchronous, so it cannot open
/// a suspension between a caller's check and the work that check protects. A stage includes
/// executor contention, which is not separable. Response encoding and the socket write
/// happen after the handler returns and are not included.
///
/// Only a slow call is logged, unless execution tracing is enabled. A report holds
/// canonical tool and operation names, correlation IDs, closed phase names and durations:
/// never arguments, paths, prompts or results.
package final class MCPToolCallTiming: @unchecked Sendable {
    package enum Stage: Int, CaseIterable {
        case preLane, laneWait, routing, resourceWait, prepare, provider, publish

        package var name: String {
            switch self {
            case .preLane: "pre_lane"
            case .laneWait: "lane_wait"
            case .routing: "routing"
            case .resourceWait: "resource_wait"
            case .prepare: "prepare"
            case .provider: "provider"
            case .publish: "publish"
            }
        }
    }

    /// Take `tool` and `operation` from the canonical catalog; a client can send any tool name.
    package struct Identity: Equatable {
        package let tool: String
        package let operation: String
        package let connectionID: UUID
        package let invocationID: UUID

        package init(tool: String, operation: String, connectionID: UUID, invocationID: UUID) {
            self.tool = tool
            self.operation = operation
            self.connectionID = connectionID
            self.invocationID = invocationID
        }
    }

    /// Timed only here. The watchdog keeps its own phases, so these never affect it.
    package enum Section: String {
        case fileSearchReadiness = "file_search.readiness"
        case fileSearchAdmissionWait = "file_search.admission_wait"
        case fileSearchFreshness = "file_search.freshness"
        case fileSearchCatalog = "file_search.catalog"
        case fileSearchScopeFilter = "file_search.scope_filter"
        case fileSearchMatching = "file_search.matching"
        case fileSearchReply = "file_search.reply"
        case fileSearchAutoSelection = "file_search.auto_selection"
        case agentRunStartSelection = "agent_run.start_selection"
        case agentRunStartTarget = "agent_run.start_target"
        case agentRunStartWorktree = "agent_run.start_worktree"
        case agentRunStartParameters = "agent_run.start_parameters"
        case agentRunStartConfigure = "agent_run.start_configure"
        case agentRunStartCommit = "agent_run.start_commit"
        case agentRunStartDispatch = "agent_run.start_dispatch"
        /// Waiting on the child after it started, not start latency.
        case agentRunStartedWait = "agent_run.started_wait"
    }

    package struct SectionReport: Equatable {
        /// A `Section` or `MCPToolExecutionHandlerPhase` raw value.
        package let name: String
        package let milliseconds: Double
        package let count: Int
    }

    package struct Report: Equatable {
        package let identity: Identity
        package let totalMilliseconds: Double
        package let stageMilliseconds: [Double]
        /// Completed sections in first-start order.
        package let sections: [SectionReport]
        /// The last section that started but never completed, for example at a watchdog abort.
        package let unfinishedSection: String?

        package var logMessage: String {
            var fields = [
                "event=mcpToolCall.timing", "tool=\(identity.tool)", "operation=\(identity.operation)",
                "invocation=\(identity.invocationID.uuidString)", "connection=\(identity.connectionID.uuidString)",
                "totalMS=\(Self.format(totalMilliseconds))"
            ]
            for stage in Stage.allCases {
                fields.append("\(stage.name)MS=\(Self.format(stageMilliseconds[stage.rawValue]))")
            }
            for section in sections {
                fields.append("\(section.name)MS=\(Self.format(section.milliseconds))")
                if section.count > 1 { fields.append("\(section.name)Count=\(section.count)") }
            }
            if let unfinishedSection { fields.append("unfinished=\(unfinishedSection)") }
            return fields.joined(separator: " ")
        }

        private static func format(_ milliseconds: Double) -> String {
            String(format: "%.1f", milliseconds)
        }
    }

    #if DEBUG
        private final class DebugState: @unchecked Sendable {
            let lock = NSLock()
            var sink: (@Sendable (Report) -> Void)?
        }

        private static let debugState = DebugState()

        /// Receives every identified call, regardless of threshold.
        package static func setTestSink(_ sink: (@Sendable (Report) -> Void)?) {
            debugState.lock.withLock { debugState.sink = sink }
        }
    #endif

    private struct SectionState {
        var startedAt: Duration?
        var duration = Duration.zero
        var count = 0
    }

    private static let logger = Logger(
        subsystem: "com.repoprompt.ce",
        category: "MCPToolCallTiming"
    )

    package static let slowThreshold: Duration = .seconds(1)

    private let threshold: Duration
    private let now: @Sendable () -> Duration
    private let emit: @Sendable (Report) -> Void

    private let lock = NSLock()
    private var identity: Identity?
    private var stage = Stage.preLane
    private var lastMark: Duration
    private var stageDurations = Array(repeating: Duration.zero, count: Stage.allCases.count)
    private var sectionOrder: [String] = []
    private var sectionStates: [String: SectionState] = [:]
    private var openSections: [String] = []
    private var codeStructureCheckpoint: String?
    private var finished = false

    package init(
        threshold: Duration = MCPToolCallTiming.slowThreshold,
        now: (@Sendable () -> Duration)? = nil,
        emit: (@Sendable (Report) -> Void)? = nil
    ) {
        self.threshold = threshold
        // Excludes machine sleep, like WorkspaceAgentAdmissionTiming.
        let clock = SuspendingClock()
        let origin = clock.now
        self.now = now ?? { origin.duration(to: clock.now) }
        self.emit = emit ?? { report in
            Self.logger.notice("\(report.logMessage, privacy: .public)")
        }
        lastMark = self.now()
    }

    /// Start timing before the first suspension, then identify the call once its labels
    /// are known. A call rejected before that is never reported.
    package func identify(_ identity: Identity) {
        lock.withLock { self.identity = identity }
    }

    /// Ends the current stage. Stages only move forward, so a late report cannot reopen one.
    package func enter(_ next: Stage) {
        lock.withLock {
            guard !finished, next.rawValue > stage.rawValue else { return }
            mark()
            stage = next
        }
    }

    /// Call once the result is ready, on every return path. Later calls do nothing.
    package func finish() {
        let completed: Report? = lock.withLock {
            guard !finished else { return nil }
            mark()
            finished = true
            guard let identity else { return nil }
            return Report(
                identity: identity,
                totalMilliseconds: stageDurations.reduce(.zero, +).mcpMilliseconds,
                stageMilliseconds: stageDurations.map(\.mcpMilliseconds),
                sections: sectionOrder.compactMap { name in
                    guard let state = sectionStates[name], state.count > 0 else { return nil }
                    return SectionReport(name: name, milliseconds: state.duration.mcpMilliseconds, count: state.count)
                },
                unfinishedSection: openSections.last
            )
        }
        guard let completed else { return }
        #if DEBUG
            Self.debugState.lock.withLock { Self.debugState.sink }?(completed)
        #endif
        if completed.totalMilliseconds >= threshold.mcpMilliseconds { emit(completed) }
    }

    /// The tool call running in this task, if any. A task the call starts can outlive it;
    /// marks made there after the call finishes do nothing.
    @TaskLocal
    package static var current: MCPToolCallTiming?

    /// Times one `tools/call` from arrival. The owner of each boundary marks it on `current`.
    package static func withCall<T: Sendable>(
        loggingEveryCall: Bool,
        operation: @Sendable () async -> T
    ) async -> T {
        let timing = MCPToolCallTiming(threshold: loggingEveryCall ? .zero : slowThreshold)
        defer { timing.finish() }
        return await $current.withValue(timing, operation: operation)
    }

    /// Times `operation` as `section` of the current call, including when it throws.
    package static func measure<T>(
        _ section: Section,
        isolation _: isolated (any Actor)? = #isolation,
        operation: () async throws -> T
    ) async rethrows -> T {
        let timing = current
        timing?.begin(section)
        defer { timing?.end(section) }
        return try await operation()
    }

    /// For spans that do not nest as one closure; prefer `measure`.
    package func begin(_ section: Section) {
        begin(name: section.rawValue)
    }

    /// Does nothing unless `section` is open, so a `defer` can back up an explicit end.
    package func end(_ section: Section) {
        end(name: section.rawValue)
    }

    private func begin(name: String, isCheckpoint: Bool = false) {
        lock.withLock {
            guard !finished else { return }
            let instant = now()
            if isCheckpoint {
                if let previous = codeStructureCheckpoint { close(previous, at: instant) }
                codeStructureCheckpoint = name
            }
            if sectionStates[name] == nil { sectionOrder.append(name) }
            guard sectionStates[name]?.startedAt == nil else { return }
            openSections.append(name)
            sectionStates[name, default: SectionState()].startedAt = instant
        }
    }

    private func end(name: String) {
        lock.withLock {
            guard !finished else { return }
            close(name, at: now())
        }
    }

    /// The code structure query reports each stage only on entry. A successful
    /// result ends the last interval. An abort leaves its name visible.
    package func completeCodeStructureQuery() {
        lock.withLock {
            guard !finished, let name = codeStructureCheckpoint else { return }
            close(name, at: now())
        }
    }

    /// Requires the timing lock. This never writes to the watchdog recorder.
    private func close(_ name: String, at instant: Duration) {
        guard let startedAt = sectionStates[name]?.startedAt else { return }
        sectionStates[name]?.duration += max(.zero, instant - startedAt)
        sectionStates[name]?.count += 1
        sectionStates[name]?.startedAt = nil
        openSections.removeAll { $0 == name }
        if codeStructureCheckpoint == name { codeStructureCheckpoint = nil }
    }

    /// Observes phase reports on their way to `recorder`, which stays the watchdog's source.
    package func observing(
        _ recorder: any MCPToolExecutionHandlerPhaseRecording
    ) -> any MCPToolExecutionHandlerPhaseRecording {
        ObservedRecorder(recorder: recorder, timing: self)
    }

    /// Requires `lock`.
    private func mark() {
        let current = now()
        stageDurations[stage.rawValue] += max(.zero, current - lastMark)
        lastMark = current
    }

    private struct ObservedRecorder: MCPToolExecutionHandlerPhaseRecording {
        let recorder: any MCPToolExecutionHandlerPhaseRecording
        let timing: MCPToolCallTiming

        func report(
            _ phase: MCPToolExecutionHandlerPhase,
            transition: MCPToolExecutionHandlerPhaseTransition
        ) async -> MCPToolExecutionHandlerPhaseSnapshot {
            switch transition {
            case .started:
                switch phase {
                case .getCodeStructureSeedResolution, .getCodeStructureGraphSnapshot, .getCodeStructureGraphTraversal,
                     .getCodeStructureGraphRevalidation, .getCodeStructureRenderDemand, .getCodeStructureFreeze,
                     .getCodeStructureRender, .getCodeStructureAssembly:
                    timing.begin(name: phase.rawValue, isCheckpoint: true)
                default:
                    timing.begin(name: phase.rawValue)
                }
            case .completed: timing.end(name: phase.rawValue)
            }
            return await recorder.report(phase, transition: transition)
        }

        func snapshot() -> MCPToolExecutionHandlerPhaseSnapshot? {
            recorder.snapshot()
        }
    }
}
