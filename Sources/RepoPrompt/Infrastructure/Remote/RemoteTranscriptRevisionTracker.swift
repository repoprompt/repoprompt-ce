import Foundation
import RepoPromptAgentRuntime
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
        let turn: AgentTranscriptTurn
        let rows: [ProjectedRowFingerprint]
        let minCursor: RemoteTranscriptCursor?
        let maxCursor: RemoteTranscriptCursor?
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
        return ProjectedTurnFingerprint(
            turn: turn,
            rows: rows,
            minCursor: rows.first?.cursor,
            maxCursor: rows.last?.cursor
        )
    }

    nonisolated static func combine(turns: [ProjectedTurnFingerprint]) -> Self {
        var totalCount = 0
        var isMonotonic = true
        var previousMax: RemoteTranscriptCursor?
        for turn in turns {
            totalCount += turn.rows.count
            guard let minCursor = turn.minCursor, let maxCursor = turn.maxCursor else { continue }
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
        combine(turns: transcript.turns.map(projectTurn))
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

    private var turnCacheBySessionID: [UUID: [UUID: RemoteTranscriptRevisionFingerprint.ProjectedTurnFingerprint]] = [:]
    private var sessionOrder: [UUID] = []

    #if DEBUG
        private var incrementalTurnReuses = 0
        private var incrementalTurnProjections = 0
        private var offMainExecutionCount = 0
    #endif

    func fingerprintLive(sessionID: UUID, transcript: AgentTranscript) -> RemoteTranscriptRevisionFingerprint {
        #if DEBUG
            if !Thread.isMainThread {
                offMainExecutionCount += 1
            }
        #endif
        var previous = turnCacheBySessionID[sessionID] ?? [:]
        var next: [UUID: RemoteTranscriptRevisionFingerprint.ProjectedTurnFingerprint] = [:]
        next.reserveCapacity(transcript.turns.count)
        var projectedTurns: [RemoteTranscriptRevisionFingerprint.ProjectedTurnFingerprint] = []
        projectedTurns.reserveCapacity(transcript.turns.count)

        for turn in transcript.turns {
            if let cached = previous.removeValue(forKey: turn.id), cached.turn == turn {
                #if DEBUG
                    incrementalTurnReuses += 1
                #endif
                next[turn.id] = cached
                projectedTurns.append(cached)
            } else {
                #if DEBUG
                    incrementalTurnProjections += 1
                #endif
                let projected = RemoteTranscriptRevisionFingerprint.projectTurn(turn)
                next[turn.id] = projected
                projectedTurns.append(projected)
            }
        }

        turnCacheBySessionID[sessionID] = next
        touchSession(sessionID)
        return RemoteTranscriptRevisionFingerprint.combine(turns: projectedTurns)
    }

    func fingerprintLiveBatch(
        _ batch: [(sessionID: UUID, transcript: AgentTranscript)]
    ) -> [UUID: RemoteTranscriptRevisionFingerprint] {
        var results: [UUID: RemoteTranscriptRevisionFingerprint] = [:]
        results.reserveCapacity(batch.count)
        for item in batch {
            results[item.sessionID] = fingerprintLive(sessionID: item.sessionID, transcript: item.transcript)
        }
        return results
    }

    func fingerprintPersisted(transcript: AgentTranscript) -> RemoteTranscriptRevisionFingerprint {
        #if DEBUG
            if !Thread.isMainThread {
                offMainExecutionCount += 1
            }
        #endif
        return RemoteTranscriptRevisionFingerprint.persisted(transcript: transcript)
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
        func test_metrics() -> (reuses: Int, projections: Int, offMainExecutions: Int) {
            (incrementalTurnReuses, incrementalTurnProjections, offMainExecutionCount)
        }
    #endif
}

/// Process-lifetime monotonic transcript revisions. Gateway stop/start keeps
/// this instance alive; a full application restart begins a new revision epoch.
@MainActor
final class RemoteTranscriptRevisionTracker {
    private struct State {
        var fingerprint: RemoteTranscriptRevisionFingerprint
        var revision: UInt64
        /// Cache token only. It is deliberately excluded from the fingerprint.
        var persistedSavedAt: Date?
        /// Includes the exact owner and the live projection inputs, without retaining rows.
        var liveMutationRevision: AgentSessionRuntimeStore.LiveTranscriptRevision?
    }

    private var stateBySessionID: [UUID: State] = [:]
    private var nextObserveSequenceBySessionID: [UUID: UInt64] = [:]
    private var lastCommittedSequenceBySessionID: [UUID: UInt64] = [:]
    private var removalEpochBySessionID: [UUID: UInt64] = [:]
    private let worker = RemoteTranscriptFingerprintWorker()

    @discardableResult
    func observe(
        sessionID: UUID,
        fingerprint: RemoteTranscriptRevisionFingerprint
    ) -> UInt64 {
        let sequence = allocateObserveSequence(for: sessionID)
        lastCommittedSequenceBySessionID[sessionID] = sequence
        return observe(
            sessionID: sessionID,
            fingerprint: fingerprint,
            persistedSavedAt: nil,
            liveMutationRevision: nil
        )
    }

    func cachedLiveRevision(
        sessionID: UUID,
        liveMutationRevision: AgentSessionRuntimeStore.LiveTranscriptRevision
    ) -> UInt64? {
        guard let state = stateBySessionID[sessionID], state.liveMutationRevision == liveMutationRevision else {
            return nil
        }
        return state.revision
    }

    func observeLive(sessionID: UUID, live: AgentSessionRuntimeStore.LiveTranscriptState) -> UInt64 {
        if let cached = cachedLiveRevision(sessionID: sessionID, liveMutationRevision: live.mutationRevision) {
            return cached
        }
        let sequence = allocateObserveSequence(for: sessionID)
        lastCommittedSequenceBySessionID[sessionID] = sequence
        return observe(
            sessionID: sessionID,
            fingerprint: .live(transcript: live.transcript),
            persistedSavedAt: nil,
            liveMutationRevision: live.mutationRevision
        )
    }

    func observeLiveAsync(
        sessionID: UUID,
        live: AgentSessionRuntimeStore.LiveTranscriptState
    ) async -> UInt64 {
        if let cached = cachedLiveRevision(sessionID: sessionID, liveMutationRevision: live.mutationRevision) {
            return cached
        }
        let sequence = allocateObserveSequence(for: sessionID)
        let removalEpoch = removalEpochBySessionID[sessionID] ?? 0
        let fingerprint = await worker.fingerprintLive(sessionID: sessionID, transcript: live.transcript)
        return commitAsyncObservation(
            sessionID: sessionID,
            sequence: sequence,
            removalEpoch: removalEpoch,
            fingerprint: fingerprint,
            persistedSavedAt: nil,
            liveMutationRevision: live.mutationRevision
        )
    }

    func observeLiveBatchAsync(
        _ entries: [(sessionID: UUID, live: AgentSessionRuntimeStore.LiveTranscriptState)]
    ) async -> [UUID: UInt64] {
        var revisions: [UUID: UInt64] = [:]
        revisions.reserveCapacity(entries.count)
        struct PendingEntry {
            let sessionID: UUID
            let live: AgentSessionRuntimeStore.LiveTranscriptState
            let sequence: UInt64
            let removalEpoch: UInt64
        }
        var pending: [PendingEntry] = []
        var workerPayload: [(sessionID: UUID, transcript: AgentTranscript)] = []
        for entry in entries {
            if let cached = cachedLiveRevision(
                sessionID: entry.sessionID,
                liveMutationRevision: entry.live.mutationRevision
            ) {
                revisions[entry.sessionID] = cached
                continue
            }
            let sequence = allocateObserveSequence(for: entry.sessionID)
            let removalEpoch = removalEpochBySessionID[entry.sessionID] ?? 0
            pending.append(PendingEntry(
                sessionID: entry.sessionID,
                live: entry.live,
                sequence: sequence,
                removalEpoch: removalEpoch
            ))
            workerPayload.append((entry.sessionID, entry.live.transcript))
        }
        guard !pending.isEmpty else { return revisions }

        let fingerprints = await worker.fingerprintLiveBatch(workerPayload)
        for item in pending {
            guard let fingerprint = fingerprints[item.sessionID] else { continue }
            revisions[item.sessionID] = commitAsyncObservation(
                sessionID: item.sessionID,
                sequence: item.sequence,
                removalEpoch: item.removalEpoch,
                fingerprint: fingerprint,
                persistedSavedAt: nil,
                liveMutationRevision: item.live.mutationRevision
            )
        }
        return revisions
    }

    func cachedPersistedRevision(sessionID: UUID, savedAt: Date) -> UInt64? {
        guard let state = stateBySessionID[sessionID], state.persistedSavedAt == savedAt else {
            return nil
        }
        return state.revision
    }

    @discardableResult
    func observePersisted(
        sessionID: UUID,
        savedAt: Date,
        fingerprint: RemoteTranscriptRevisionFingerprint
    ) -> UInt64 {
        let sequence = allocateObserveSequence(for: sessionID)
        lastCommittedSequenceBySessionID[sessionID] = sequence
        return observe(
            sessionID: sessionID,
            fingerprint: fingerprint,
            persistedSavedAt: savedAt,
            liveMutationRevision: nil
        )
    }

    func observePersistedAsync(
        sessionID: UUID,
        savedAt: Date,
        transcript: AgentTranscript
    ) async -> UInt64 {
        if let cached = cachedPersistedRevision(sessionID: sessionID, savedAt: savedAt) {
            return cached
        }
        let sequence = allocateObserveSequence(for: sessionID)
        let removalEpoch = removalEpochBySessionID[sessionID] ?? 0
        let fingerprint = await worker.fingerprintPersisted(transcript: transcript)
        return commitAsyncObservation(
            sessionID: sessionID,
            sequence: sequence,
            removalEpoch: removalEpoch,
            fingerprint: fingerprint,
            persistedSavedAt: savedAt,
            liveMutationRevision: nil
        )
    }

    func revision(for sessionID: UUID) -> UInt64? {
        stateBySessionID[sessionID]?.revision
    }

    func remove(sessionID: UUID) {
        stateBySessionID.removeValue(forKey: sessionID)
        removalEpochBySessionID[sessionID, default: 0] &+= 1
        let sequence = allocateObserveSequence(for: sessionID)
        lastCommittedSequenceBySessionID[sessionID] = sequence
        let worker = worker
        Task {
            await worker.remove(sessionID: sessionID)
        }
    }

    private func allocateObserveSequence(for sessionID: UUID) -> UInt64 {
        let next = (nextObserveSequenceBySessionID[sessionID] ?? 0) &+ 1
        nextObserveSequenceBySessionID[sessionID] = next
        return next
    }

    private func commitAsyncObservation(
        sessionID: UUID,
        sequence: UInt64,
        removalEpoch: UInt64,
        fingerprint: RemoteTranscriptRevisionFingerprint,
        persistedSavedAt: Date?,
        liveMutationRevision: AgentSessionRuntimeStore.LiveTranscriptRevision?
    ) -> UInt64 {
        guard (removalEpochBySessionID[sessionID] ?? 0) == removalEpoch else {
            return stateBySessionID[sessionID]?.revision ?? 1
        }
        if let committed = lastCommittedSequenceBySessionID[sessionID], committed >= sequence {
            return stateBySessionID[sessionID]?.revision ?? 1
        }
        lastCommittedSequenceBySessionID[sessionID] = sequence
        return observe(
            sessionID: sessionID,
            fingerprint: fingerprint,
            persistedSavedAt: persistedSavedAt,
            liveMutationRevision: liveMutationRevision
        )
    }

    private func observe(
        sessionID: UUID,
        fingerprint: RemoteTranscriptRevisionFingerprint,
        persistedSavedAt: Date?,
        liveMutationRevision: AgentSessionRuntimeStore.LiveTranscriptRevision?
    ) -> UInt64 {
        guard var state = stateBySessionID[sessionID] else {
            stateBySessionID[sessionID] = State(
                fingerprint: fingerprint,
                revision: 1,
                persistedSavedAt: persistedSavedAt,
                liveMutationRevision: liveMutationRevision
            )
            return 1
        }
        if state.fingerprint != fingerprint {
            state.fingerprint = fingerprint
            if state.revision < UInt64.max {
                state.revision += 1
            }
        }
        state.persistedSavedAt = persistedSavedAt
        state.liveMutationRevision = liveMutationRevision
        stateBySessionID[sessionID] = state
        return state.revision
    }

    #if DEBUG
        func test_workerMetrics() async -> (reuses: Int, projections: Int, offMainExecutions: Int) {
            await worker.test_metrics()
        }
    #endif
}
