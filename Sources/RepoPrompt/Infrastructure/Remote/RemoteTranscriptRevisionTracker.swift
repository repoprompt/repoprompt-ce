import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptRemoteProtocol

/// Non-sensitive digest of every default-visible transcript row. Live and
/// persisted transcripts use the same projection so representation changes do
/// not create revisions, while edits to any visible row do.
struct RemoteTranscriptRevisionFingerprint: Equatable {
    private let visibleContentDigest: UInt64

    struct ProjectedRowFingerprint {
        let cursor: RemoteTranscriptCursor
        let digest: UInt64
    }

    struct ProjectedTurnFingerprint {
        let rows: [ProjectedRowFingerprint]
    }

    nonisolated static func live(transcript: AgentTranscript) -> Self {
        canonical(transcript: transcript)
    }

    nonisolated static func persisted(transcript: AgentTranscript) -> Self {
        canonical(transcript: transcript)
    }

    nonisolated static func projectTurn(_ turn: AgentTranscriptTurn) -> ProjectedTurnFingerprint {
        let items = WindowRemoteReadService.projectTurn(turn, includeDetails: false)
        var rows: [ProjectedRowFingerprint] = []
        rows.reserveCapacity(items.count)
        for item in items {
            rows.append(ProjectedRowFingerprint(
                cursor: WindowRemoteReadService.cursor(for: item),
                digest: itemDigest(for: item)
            ))
        }
        return ProjectedTurnFingerprint(rows: rows)
    }

    nonisolated static func combine(turns: [ProjectedTurnFingerprint]) -> Self {
        var totalCount = 0
        var isMonotonic = true
        var previousMax: RemoteTranscriptCursor?
        for turn in turns {
            totalCount += turn.rows.count
            guard let minCursor = turn.rows.first?.cursor, let maxCursor = turn.rows.last?.cursor else { continue }
            if let previousMax, !(previousMax < minCursor) {
                isMonotonic = false
            }
            previousMax = maxCursor
        }

        var digest = FNV1a64()
        digest.add(totalCount)
        if isMonotonic {
            for turn in turns {
                for row in turn.rows {
                    digest.add(row.digest)
                }
            }
            return Self(visibleContentDigest: digest.value)
        }

        var allRows: [ProjectedRowFingerprint] = []
        allRows.reserveCapacity(totalCount)
        for turn in turns {
            allRows.append(contentsOf: turn.rows)
        }
        allRows.sort { $0.cursor < $1.cursor }
        for row in allRows {
            digest.add(row.digest)
        }
        return Self(visibleContentDigest: digest.value)
    }

    private nonisolated static func canonical(transcript: AgentTranscript) -> Self {
        let items = WindowRemoteReadService.project(transcript: transcript, includeDetails: false)
        var digest = FNV1a64()
        digest.add(items.count)
        for item in items {
            digest.add(itemDigest(for: item))
        }
        return Self(visibleContentDigest: digest.value)
    }

    private nonisolated static func itemDigest(for item: RemoteTranscriptItem) -> UInt64 {
        var digest = FNV1a64()
        digest.add(item.id)
        digest.add(item.turnID)
        digest.add(item.timestamp.timeIntervalSinceReferenceDate.bitPattern)
        digest.add(item.sequenceIndex)
        digest.add(item.kind.rawValue)
        digest.add(item.semanticKind?.rawValue)
        digest.add(item.role)
        digest.add(item.text)
        digest.add(item.toolName)
        digest.add(item.toolStatus)
        digest.add(item.summaryOnly)
        digest.add(item.detailAvailable)
        if let attachments = item.attachments {
            digest.add(attachments.count)
            for attachment in attachments {
                digest.add(attachment.id)
                digest.add(attachment.name)
                digest.add(attachment.isImage)
            }
        }
        return digest.value
    }

    private struct FNV1a64 {
        private(set) var value: UInt64 = 14_695_981_039_346_656_037

        mutating func add(_ value: String?) {
            guard let value else {
                addMarker(0)
                return
            }
            addMarker(1)
            add(value.utf8.count)
            for byte in value.utf8 {
                mix(byte)
            }
        }

        mutating func add(_ uuid: UUID) {
            addMarker(6)
            var raw = uuid.uuid
            withUnsafeBytes(of: &raw) { bytes in
                for byte in bytes {
                    mix(byte)
                }
            }
        }

        mutating func add(_ value: Int) {
            addMarker(4)
            addBytes(UInt64(bitPattern: Int64(value)))
        }

        mutating func add(_ value: UInt64) {
            addMarker(5)
            addBytes(value)
        }

        private mutating func addBytes(_ value: UInt64) {
            var value = value
            for _ in 0 ..< MemoryLayout<UInt64>.size {
                mix(UInt8(truncatingIfNeeded: value))
                value >>= 8
            }
        }

        mutating func add(_ value: Bool) {
            addMarker(value ? 2 : 3)
        }

        private mutating func addMarker(_ marker: UInt8) {
            mix(marker)
        }

        private mutating func mix(_ byte: UInt8) {
            value ^= UInt64(byte)
            value &*= 1_099_511_628_211
        }
    }
}

/// Off-main worker that computes canonical transcript fingerprints while reusing
/// per-turn projections for unchanged historical turns in live sessions.
private actor RemoteTranscriptFingerprintWorker {
    private static let maxCachedSessions = 32
    private static let maxTurnsPerSession = 1024
    private static let maxRowsPerSession = 4096

    private struct CachedTurn {
        let key: Int
        let projection: RemoteTranscriptRevisionFingerprint.ProjectedTurnFingerprint
    }

    private var turnCacheBySessionID: [UUID: [UUID: CachedTurn]] = [:]
    private var sessionOrder: [UUID] = []

    #if DEBUG
        private var incrementalTurnReuses = 0
        private var incrementalTurnProjections = 0
        private var offMainExecutionCount = 0
    #endif

    /// Span mutation tokens cover nested activity edits without retaining or comparing
    /// raw messages, tool payloads or reasoning. The other rendered inputs are values.
    /// Hash their UTF-8 bytes because String equality normalizes canonically equivalent text.
    private func projectionKey(for turn: AgentTranscriptTurn) -> Int {
        var key = Hasher()
        func addText(_ value: String) {
            key.combine(value.utf8.count)
            if value.utf8.withContiguousStorageIfAvailable({ bytes in
                key.combine(bytes: UnsafeRawBufferPointer(bytes))
            }) == nil {
                for byte in value.utf8 {
                    key.combine(byte)
                }
            }
        }

        let summaryOnly = turn.retentionTier != .full
        key.combine(summaryOnly)
        key.combine(turn.conclusionActivityID)
        key.combine(turn.responseSpans.count)
        for span in turn.responseSpans {
            key.combine(span.activityRevision)
        }
        if let request = turn.request {
            key.combine(request.id)
            key.combine(request.timestamp.timeIntervalSinceReferenceDate.bitPattern)
            key.combine(request.sequenceIndex)
            key.combine(request.userInputOrigin == nil && request.crossSessionAttribution == nil)
            addText(request.text)
            for attachment in request.attachments.prefix(RemoteAttachmentLimits.maxCount) {
                key.combine(attachment.id)
                key.combine(attachment.kind == .image)
                addText(attachment.facts.fileName)
            }
        }
        if summaryOnly, let summary = turn.summary,
           let text = summary.conclusionText ?? summary.compactConclusionText ?? summary.middleSummaryText ?? summary.requestText
        {
            key.combine(summary.middleSummaryItemID)
            key.combine((turn.lastActivityAt ?? turn.startedAt).timeIntervalSinceReferenceDate.bitPattern)
            addText(text)
        }
        return key.finalize()
    }

    private func fingerprintLive(sessionID: UUID, transcript: AgentTranscript) -> RemoteTranscriptRevisionFingerprint {
        let previous = turnCacheBySessionID[sessionID] ?? [:]
        var next: [UUID: CachedTurn] = [:]
        next.reserveCapacity(min(Self.maxTurnsPerSession, transcript.turns.count))
        var remainingRows = Self.maxRowsPerSession
        var projectedTurns: [RemoteTranscriptRevisionFingerprint.ProjectedTurnFingerprint] = []
        projectedTurns.reserveCapacity(transcript.turns.count)

        for turn in transcript.turns {
            let canCache = next.count < Self.maxTurnsPerSession && remainingRows > 0
            let key = canCache ? projectionKey(for: turn) : nil
            let projection: RemoteTranscriptRevisionFingerprint.ProjectedTurnFingerprint
            if let key, let cached = previous[turn.id], cached.key == key {
                #if DEBUG
                    incrementalTurnReuses += 1
                #endif
                projection = cached.projection
            } else {
                #if DEBUG
                    incrementalTurnProjections += 1
                #endif
                projection = RemoteTranscriptRevisionFingerprint.projectTurn(turn)
            }
            projectedTurns.append(projection)
            if let key, projection.rows.count <= remainingRows {
                next[turn.id] = CachedTurn(key: key, projection: projection)
                remainingRows -= projection.rows.count
            }
        }

        turnCacheBySessionID[sessionID] = next
        touchSession(sessionID)
        return RemoteTranscriptRevisionFingerprint.combine(turns: projectedTurns)
    }

    func fingerprints(
        _ batch: [(sessionID: UUID, transcript: AgentTranscript, isLive: Bool)]
    ) -> [UUID: RemoteTranscriptRevisionFingerprint] {
        #if DEBUG
            if !Thread.isMainThread {
                offMainExecutionCount += 1
            }
        #endif
        var results: [UUID: RemoteTranscriptRevisionFingerprint] = [:]
        results.reserveCapacity(batch.count)
        for item in batch {
            guard !Task.isCancelled else { break }
            results[item.sessionID] = item.isLive
                ? fingerprintLive(sessionID: item.sessionID, transcript: item.transcript)
                : .persisted(transcript: item.transcript)
        }
        return results
    }

    func remove(sessionID: UUID) {
        turnCacheBySessionID.removeValue(forKey: sessionID)
        sessionOrder.removeAll { $0 == sessionID }
    }

    private func touchSession(_ sessionID: UUID) {
        sessionOrder.removeAll { $0 == sessionID }
        sessionOrder.append(sessionID)
        while sessionOrder.count > Self.maxCachedSessions {
            let evicted = sessionOrder.removeFirst()
            turnCacheBySessionID.removeValue(forKey: evicted)
        }
    }

    #if DEBUG
        func test_metrics() -> (reuses: Int, projections: Int, offMainExecutions: Int, cachedTurns: Int, cachedRows: Int) {
            let turns = turnCacheBySessionID.values.flatMap(\.values)
            let rows = turns.reduce(0) { $0 + $1.projection.rows.count }
            return (incrementalTurnReuses, incrementalTurnProjections, offMainExecutionCount, turns.count, rows)
        }
    #endif
}

/// Process-lifetime monotonic transcript revisions. Gateway stop/start keeps
/// this instance alive; a full application restart begins a new revision epoch.
@MainActor
final class RemoteTranscriptRevisionTracker {
    struct Ticket {
        fileprivate let sessionID: UUID
        fileprivate let sequence: UInt64
    }

    struct Observation {
        fileprivate let ticket: Ticket
        fileprivate let persistedSavedAt: Date?
        fileprivate let liveMutationRevision: AgentSessionRuntimeStore.LiveTranscriptRevision?
        fileprivate var fingerprint: RemoteTranscriptRevisionFingerprint?
        fileprivate var transcript: AgentTranscript?
    }

    private struct State {
        let sequence: UInt64
        let fingerprint: RemoteTranscriptRevisionFingerprint
        let revision: UInt64
        let persistedSavedAt: Date?
        let liveMutationRevision: AgentSessionRuntimeStore.LiveTranscriptRevision?
    }

    private var stateBySessionID: [UUID: State] = [:]
    private var nextSequence: UInt64 = 0
    private var discardedThrough: UInt64 = 0
    private var removedThrough: [UUID: UInt64] = [:]
    private var worker = RemoteTranscriptFingerprintWorker()

    /// Reserve in capture order, before disk I/O or collecting any other session.
    func beginObservation(sessionID: UUID) -> Ticket {
        nextSequence &+= 1
        return Ticket(sessionID: sessionID, sequence: nextSequence)
    }

    func captureLive(_ ticket: Ticket, live: AgentSessionRuntimeStore.LiveTranscriptState) -> Observation {
        let state = stateBySessionID[ticket.sessionID]
        let cached = state?.liveMutationRevision == live.mutationRevision ? state?.fingerprint : nil
        return Observation(
            ticket: ticket, persistedSavedAt: nil, liveMutationRevision: live.mutationRevision,
            fingerprint: cached, transcript: cached == nil ? live.transcript : nil
        )
    }

    /// A matching index date saves a disk read. Once a page has actually loaded
    /// rows it must fingerprint those rows even if the timestamp happens to match.
    func captureCachedIndex(_ ticket: Ticket, savedAt: Date) -> Observation? {
        guard let state = stateBySessionID[ticket.sessionID], state.persistedSavedAt == savedAt else { return nil }
        return Observation(
            ticket: ticket, persistedSavedAt: savedAt, liveMutationRevision: nil,
            fingerprint: state.fingerprint, transcript: nil
        )
    }

    func capturePersisted(_ ticket: Ticket, savedAt: Date, transcript: AgentTranscript) -> Observation {
        Observation(
            ticket: ticket, persistedSavedAt: savedAt, liveMutationRevision: nil,
            fingerprint: nil, transcript: transcript
        )
    }

    func prepare(_ observations: [UUID: Observation]) async -> [UUID: Observation] {
        let pending = observations.compactMap { id, observation -> (UUID, AgentTranscript, Bool)? in
            guard let transcript = observation.transcript, isCurrent(observation.ticket) else { return nil }
            return (id, transcript, observation.liveMutationRevision != nil)
        }
        guard !pending.isEmpty else { return observations }
        let fingerprints = await worker.fingerprints(pending)
        var prepared = observations
        for (id, fingerprint) in fingerprints {
            prepared[id]?.fingerprint = fingerprint
            prepared[id]?.transcript = nil
        }
        return prepared
    }

    private func isCurrent(_ ticket: Ticket) -> Bool {
        ticket.sequence > discardedThrough && ticket.sequence > (removedThrough[ticket.sessionID] ?? 0)
    }

    /// Call synchronously after validating the captured owner. Never attach a newer
    /// revision to different rows, even if the stale observation was a cache hit.
    func commit(_ observation: Observation) -> UInt64? {
        let ticket = observation.ticket
        guard !Task.isCancelled, isCurrent(ticket), let fingerprint = observation.fingerprint else { return nil }
        let previous = stateBySessionID[ticket.sessionID]
        if let previous, previous.sequence >= ticket.sequence {
            return previous.fingerprint == fingerprint ? previous.revision : nil
        }
        var revision = previous?.revision ?? 0
        if previous?.fingerprint != fingerprint, revision < UInt64.max {
            revision += 1
        }
        stateBySessionID[ticket.sessionID] = State(
            sequence: ticket.sequence,
            fingerprint: fingerprint,
            revision: revision,
            persistedSavedAt: observation.persistedSavedAt,
            liveMutationRevision: observation.liveMutationRevision
        )
        return revision
    }

    func revision(for sessionID: UUID) -> UInt64? {
        stateBySessionID[sessionID]?.revision
    }

    func discardProjectionCache() {
        discardedThrough = nextSequence
        removedThrough.removeAll()
        worker = RemoteTranscriptFingerprintWorker()
    }

    func remove(sessionID: UUID) {
        stateBySessionID.removeValue(forKey: sessionID)
        removedThrough[sessionID] = nextSequence
        let worker = worker
        Task {
            await worker.remove(sessionID: sessionID)
        }
    }

    #if DEBUG
        func test_workerMetrics() async -> (reuses: Int, projections: Int, offMainExecutions: Int, cachedTurns: Int, cachedRows: Int) {
            await worker.test_metrics()
        }
    #endif
}
