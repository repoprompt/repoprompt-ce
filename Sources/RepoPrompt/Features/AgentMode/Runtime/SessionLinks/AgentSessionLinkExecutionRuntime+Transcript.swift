import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

// The canonical transcript an observer may `read` from a live target endpoint.
//
// `AgentSessionLinkCanonicalTranscript` and `AgentSessionLinkReadUnavailableReason` live in
// `RepoPromptAgentRuntime`. This file owns the runtime accessor that snapshots a live endpoint's
// transcript and hands it to `AgentSessionLinkTranscriptSanitizer` for the coarse, budgeted,
// redacted page the tool returns. Invariant: the snapshot names the exact incarnation it was taken
// from, so a rebind cannot serve a predecessor's transcript.

extension AgentSessionLinkExecutionRuntime {
    /// Exact memory-only target lookup. Never hydrates, materializes Read, or scans session history.
    func agentSessionLinkLocalInputSnapshot(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        includeRecords: Bool
    ) -> AgentSessionLinkRetainedLocalInputIndex.Snapshot? {
        guard agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint,
              let session = sessions[endpoint.tabID], session.hasLoadedPersistedState,
              !session.localInputCanonicalCommitPending,
              let snapshot = session.localInputIndex.snapshot else { return nil }
        if includeRecords { return snapshot }
        return .init(
            epoch: snapshot.epoch,
            revision: snapshot.revision,
            producedThrough: snapshot.producedThrough,
            droppedThrough: snapshot.droppedThrough,
            records: []
        )
    }

    /// Read admission carries exact session and scope incarnation without admitting a mutation.
    func transcriptWriter(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> Result<AgentSessionRuntimeStore.Writer, AgentSessionLinkReadUnavailableReason> {
        guard let scope, !scope.isRetiring, !scope.hasReleasedWriterClaims, commands.isAvailable(),
              routeID == candidate.windowID, let session = sessions[candidate.tabID],
              let binding = session.persistentSessionBindingIdentity,
              binding.sessionID == candidate.sessionID, binding.workspaceID == candidate.workspaceID,
              binding.generation == candidate.persistentBindingGeneration,
              session.bindingTransitionGeneration == candidate.bindingTransitionGeneration,
              commands.workspaceID(session) == candidate.workspaceID,
              !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: candidate.sessionID),
              !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: candidate.sessionID)
        else { return .failure(.endpointInvalidated) }
        switch scope.resolveWriter(sessionID: candidate.sessionID, expectedWorkspaceID: candidate.workspaceID) {
        case let .unique(writer) where writer.scope === scope && writer.session === session:
            guard session.hasLoadedPersistedState, !scope.isAwaitingWorkspaceAdoption else { return .failure(.targetLoading) }
            return .success(writer)
        case .unavailable(.bindingTransition):
            return .failure(.targetLoading)
        default:
            return .failure(.endpointInvalidated)
        }
    }

    /// Pure canonical projection: runtime tool-result policy, then the canonical archived + working
    /// projection builder.
    ///
    /// `nonisolated` and `static` because it is a pure function of its inputs, which is what makes
    /// the projection/summary-classification behaviour testable without constructing a view model.
    ///
    /// Live reads (`agentSessionLinkTranscriptPage`) memoize this projection per session keyed by
    /// `AgentTabSession.remoteTranscriptMutationRevision` (which increments and clears the cache on
    /// every `session.transcript` write), turning repeated polls and multi-page reads on an
    /// unchanged transcript from `O(transcript)` into `O(page)`. Cache misses still materialize off
    /// `@MainActor` so even a first read against a long transcript never stalls the UI.
    nonisolated static func canonicalTranscript(
        from transcript: AgentTranscript,
        sourceItemsRevision: UInt64?
    ) -> AgentSessionLinkCanonicalTranscript {
        AgentSessionLinkCanonicalTranscript.make(
            from: transcript,
            sourceItemsRevision: sourceItemsRevision
        )
    }

    /// Sanitized, bounded transcript page for one exact live endpoint.
    ///
    /// Three steps, in this order: prove the endpoint and snapshot the transcript (or its
    /// revision-matched canonical cache) on the actor, materialize/page the snapshot **off** the
    /// actor, then re-prove the exact endpoint before releasing the page and populating the cache.
    ///
    /// The snapshot is a `Sendable` value copy, so the off-actor step observes no mutable view-model
    /// state and the page can only be as stale as the instant it was taken — which is harmless,
    /// because cursors only move forward. The recheck is the security-relevant half: authority was
    /// proven before a suspension point, and an in-place rebind can land inside it, so the page is
    /// released only if the *same* incarnation is still the one the read was authorized against. It
    /// is the identical predicate used to take the snapshot, not a weaker one.
    ///
    /// - Parameter readerSessionID: the reading observer, used only to mark its own previously
    ///   delivered cross-session rows. It never widens what the page may contain.
    func agentSessionLinkTranscriptPage(
        for candidate: AgentSessionLinkEndpointCandidate,
        anchor: AgentSessionLinkTranscriptAnchor?,
        direction: AgentSessionLinkReadDirectionInput,
        maxItems: Int,
        maxOutputBytes: Int,
        readerSessionID: UUID?,
        sourceIsAvailable: @MainActor () -> Bool = { true }
    ) async -> Result<AgentSessionLinkTranscriptPage, AgentSessionLinkReadUnavailableReason> {
        guard sourceIsAvailable(), !Task.isCancelled else { return .failure(.endpointInvalidated) }
        let identity: AgentSessionRuntimeStore.WriterIdentity
        let transcript: AgentTranscript
        let transcriptRevision: UInt64
        let cachedCanonical: AgentSessionLinkCanonicalTranscript?
        let sourceItemsRevision: UInt64
        switch transcriptWriter(for: candidate) {
        case let .success(writer):
            identity = writer.identity
            transcript = writer.session.transcript
            transcriptRevision = writer.session.remoteTranscriptMutationRevision
            if let cached = writer.session.cachedCanonicalLinkTranscript,
               cached.transcriptRevision == transcriptRevision
            {
                cachedCanonical = cached.canonical
            } else {
                cachedCanonical = nil
            }
            sourceItemsRevision = UInt64(max(0, writer.session.sourceItemsRevision))
        case let .failure(reason):
            return .failure(reason)
        }

        let (canonical, page) = await Task.detached(priority: .userInitiated) {
            let canonical = cachedCanonical ?? AgentSessionLinkExecutionRuntime.canonicalTranscript(
                from: transcript,
                sourceItemsRevision: sourceItemsRevision
            )
            let page = AgentSessionLinkTranscriptSanitizer.page(
                rows: canonical.rows,
                summaryRowIDs: canonical.summaryRowIDs,
                anchor: anchor,
                direction: direction,
                maxItems: maxItems,
                maxOutputBytes: maxOutputBytes,
                readerSessionID: readerSessionID
            )
            return (canonical, page)
        }.value

        #if DEBUG
            // Stands in for a lifecycle change landing inside the materialization above: the page
            // exists, and the gate below has not decided yet. See
            // `test_afterSessionLinkTranscriptPageMaterialized`.
            await test_afterSessionLinkTranscriptPageMaterialized?()
        #endif
        guard sourceIsAvailable(), !Task.isCancelled else { return .failure(.endpointInvalidated) }
        switch transcriptWriter(for: candidate) {
        case let .success(current) where current.identity == identity:
            if cachedCanonical == nil, current.session.remoteTranscriptMutationRevision == transcriptRevision {
                current.session.cachedCanonicalLinkTranscript = (transcriptRevision, canonical)
            }
            return .success(page)
        case let .failure(reason):
            return .failure(reason)
        default:
            return .failure(.endpointInvalidated)
        }
    }
}
