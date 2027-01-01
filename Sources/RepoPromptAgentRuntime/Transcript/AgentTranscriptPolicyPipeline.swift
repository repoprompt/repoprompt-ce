import Foundation

package enum AgentTranscriptPolicyPipeline {
    package struct Result {
        package let transcript: AgentTranscript
        package let projection: AgentTranscriptProjection
        package let visibleToolResultRowIDs: Set<UUID>
        package let sanitizedActivityCount: Int
        package let retainedFullDetailBytes: Int

        package init(
            transcript: AgentTranscript,
            projection: AgentTranscriptProjection,
            visibleToolResultRowIDs: Set<UUID>,
            sanitizedActivityCount: Int,
            retainedFullDetailBytes: Int
        ) {
            self.transcript = transcript
            self.projection = projection
            self.visibleToolResultRowIDs = visibleToolResultRowIDs
            self.sanitizedActivityCount = sanitizedActivityCount
            self.retainedFullDetailBytes = retainedFullDetailBytes
        }
    }

    package static func runtimeTranscript(_ transcript: AgentTranscript) -> Result {
        materializeRuntimeTranscript(transcript)
    }

    package static func persistedTranscript(
        from transcript: AgentTranscript,
        protection: AgentTranscriptProjectionProtection = .none
    ) -> Result {
        let normalized = AgentTranscriptCompactor.compact(
            transcript,
            protection: protection
        )
        return persistedNormalizedTranscript(normalized)
    }

    package static func persistedNormalizedTranscript(_ transcript: AgentTranscript) -> Result {
        let metrics = persistenceMetrics(for: transcript)
        let projection = AgentTranscriptProjectionBuilder.build(from: metrics.transcript)
        return Result(
            transcript: metrics.transcript,
            projection: projection,
            visibleToolResultRowIDs: AgentTranscriptProjectionBuilder.visibleToolResultRowIDs(in: projection),
            sanitizedActivityCount: metrics.sanitizedActivityCount,
            retainedFullDetailBytes: AgentTranscriptCompactor.retainedFullDetailBytes(for: metrics.transcript)
        )
    }

    /// Returns only the compacted, truncated, and sanitized persisted transcript without building
    /// a display projection that storage-only callers immediately discard.
    package static func persistedTranscriptOnly(
        from transcript: AgentTranscript,
        protection: AgentTranscriptProjectionProtection = .none
    ) -> AgentTranscript {
        let normalized = AgentTranscriptCompactor.compact(
            transcript,
            protection: protection
        )
        return persistenceMetrics(for: normalized).transcript
    }

    private static func persistenceMetrics(for normalized: AgentTranscript) -> AgentSanitizedTranscriptMetrics {
        let truncated = AgentTranscriptHistoricalTruncationPolicy.truncatedTranscript(normalized)
        let metrics = AgentToolResultPersistencePolicy.sanitizeTranscriptForPersistenceWithMetrics(truncated)
        return .init(
            transcript: AgentTranscriptProjectionBuilder.refreshCompletedFullTurnGroupedHistoryCaches(in: metrics.transcript),
            sanitizedActivityCount: metrics.sanitizedActivityCount,
            reusedTurnCount: metrics.reusedTurnCount
        )
    }

    package static func handoffTranscript(
        from transcript: AgentTranscript,
        upToRowID: UUID?
    ) -> Result {
        let exportTurns = AgentTranscriptIO.turnsForExport(from: transcript, upToRowID: upToRowID)
        let truncatedTurns = AgentTranscriptHistoricalTruncationPolicy.truncatedExportSlice(exportTurns)
        let exportTranscript = AgentTranscript(
            version: transcript.version,
            turns: truncatedTurns,
            nextSequenceIndex: transcript.nextSequenceIndex,
            compactionFrontier: nil
        )
        return materializeRuntimeTranscript(exportTranscript)
    }

    private static func materializeRuntimeTranscript(_ transcript: AgentTranscript) -> Result {
        let initialProjection = AgentTranscriptProjectionBuilder.build(from: transcript)
        var visibleToolResultRowIDs = AgentTranscriptProjectionBuilder.visibleToolResultRowIDs(
            in: initialProjection
        )
        var finalMetrics = AgentToolResultPersistencePolicy.sanitizeTranscriptWithMetrics(
            transcript,
            preservedVisibleToolResultRowIDs: visibleToolResultRowIDs,
            purpose: .runtimePresentation
        )
        finalMetrics = .init(
            transcript: AgentTranscriptProjectionBuilder.refreshCompletedFullTurnGroupedHistoryCaches(in: finalMetrics.transcript),
            sanitizedActivityCount: finalMetrics.sanitizedActivityCount,
            reusedTurnCount: finalMetrics.reusedTurnCount
        )
        var finalProjection: AgentTranscriptProjection
        if finalMetrics.sanitizedActivityCount == 0, finalMetrics.transcript == transcript {
            finalProjection = initialProjection
        } else {
            finalProjection = AgentTranscriptProjectionBuilder.build(from: finalMetrics.transcript)

            for _ in 0 ..< 3 {
                let stabilizedVisibleToolResultRowIDs = AgentTranscriptProjectionBuilder.visibleToolResultRowIDs(
                    in: finalProjection
                )
                guard stabilizedVisibleToolResultRowIDs != visibleToolResultRowIDs else {
                    visibleToolResultRowIDs = stabilizedVisibleToolResultRowIDs
                    break
                }
                visibleToolResultRowIDs = stabilizedVisibleToolResultRowIDs
                finalMetrics = AgentToolResultPersistencePolicy.sanitizeTranscriptWithMetrics(
                    transcript,
                    preservedVisibleToolResultRowIDs: visibleToolResultRowIDs,
                    purpose: .runtimePresentation
                )
                finalMetrics = .init(
                    transcript: AgentTranscriptProjectionBuilder.refreshCompletedFullTurnGroupedHistoryCaches(in: finalMetrics.transcript),
                    sanitizedActivityCount: finalMetrics.sanitizedActivityCount,
                    reusedTurnCount: finalMetrics.reusedTurnCount
                )
                finalProjection = AgentTranscriptProjectionBuilder.build(from: finalMetrics.transcript)
            }
        }

        return Result(
            transcript: finalMetrics.transcript,
            projection: finalProjection,
            visibleToolResultRowIDs: visibleToolResultRowIDs,
            sanitizedActivityCount: finalMetrics.sanitizedActivityCount,
            retainedFullDetailBytes: AgentTranscriptCompactor.retainedFullDetailBytes(for: finalMetrics.transcript)
        )
    }
}
