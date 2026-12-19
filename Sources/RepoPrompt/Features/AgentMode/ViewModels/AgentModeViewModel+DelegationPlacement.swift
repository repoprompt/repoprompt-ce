import Foundation
import RepoPromptAgentRuntime

extension AgentModeViewModel {
    /// Compatibility entry for local creation callers; saved admin targets prepare a writer before
    /// entering their final synchronous decision region. There is no unloaded-file rewrite fallback.
    func commitDelegationPlacement(
        sessionID: UUID,
        organizationalParentID: UUID?,
        delegationScopeID: UUID?
    ) throws -> DelegationPlacementCommit? {
        guard let command = try runtimeCommand(sessionID: sessionID) else { return nil }
        return try command.commitDelegationPlacement(
            organizationalParentID: organizationalParentID, delegationScopeID: delegationScopeID
        ) { writer in
            WindowStatesManager.shared.sessionLinkHost.projectDelegationPlacement(writer)
            // An isolated composition may not be registered as a window yet.
            if var entry = ownerValidatedSessionIndex[sessionID] {
                entry.organizationalParentID = organizationalParentID
                entry.delegationScopeID = delegationScopeID
                sessionIndexStore.applyLocalUpsert(entry)
            }
        }
    }

    /// Placement facts of a session this window owns: the live tab when there is one, else the
    /// owner-validated index entry; `nil` when neither is known.
    func delegationSpawnTargetPlacement(sessionID: UUID) -> DelegationSpawnTargetPlacement? {
        let live = try? authoritativeLiveSession(for: sessionID)
        let entry = ownerValidatedSessionIndex[sessionID]
        guard live != nil || entry != nil else { return nil }
        // Either source holding a fact is enough: a placement is never inferred away.
        return DelegationSpawnTargetPlacement(
            organizationalParentID: live?.organizationalParentID ?? entry?.organizationalParentID,
            parentSessionID: live?.parentSessionID ?? entry?.parentSessionID,
            createdByOverseerSessionID: live?.createdByOverseerSessionID ?? entry?.createdByOverseerSessionID,
            delegationScopeID: live?.delegationScopeID ?? entry?.delegationScopeID
        )
    }

    /// What an `agent_run start` into `tabID` by `creatorSessionID` would target, for scope admission:
    /// a new session, an existing session with no tree placement (it joins under the creator), an
    /// already-placed session that stays put (adopted, spawned, or the creator's own lane), or another
    /// creator's lane that the start would move.
    func delegationSpawnTarget(tabID: UUID?, creatorSessionID: UUID?) -> DelegationSpawnTarget {
        guard let tabID, let sessionID = boundSessionID(for: tabID) else { return .newSession }
        return DelegationSpawnTarget.classify(
            sessionID: sessionID,
            placement: delegationSpawnTargetPlacement(sessionID: sessionID),
            creatorSessionID: creatorSessionID
        )
    }

    /// Stages an auto-join stamp on the exact creating runtime, without publishing an incomplete
    /// payload through the ordinary placement writer. The creator's configured first save owns
    /// persistence; membership still sees the in-memory placement immediately.
    func stageCreationDelegationPlacementIfUnplaced(
        creationHandle: AgentSessionCreationHandle,
        sessionID: UUID,
        creatorSessionID: UUID,
        delegationScopeID: UUID
    ) throws -> Bool {
        let session = creationHandle.session
        try requireSessionConfigurationAdmission(session, creationHandle: creationHandle)
        guard session.activeAgentSessionID == sessionID else {
            throw DelegationPlacementPersistenceError.ownerChanged
        }
        guard DelegationSpawnAdmission.applyCreationStamp(
            to: session, creatorSessionID: creatorSessionID, delegationScopeID: delegationScopeID
        ) else { return false }
        if var entry = ownerValidatedSessionIndex[sessionID] {
            entry.organizationalParentID = creatorSessionID
            entry.delegationScopeID = delegationScopeID
            sessionIndexStore.applyLocalUpsert(entry)
        }
        return true
    }

    /// Auto-join stamp for a session created (or taken) under `creatorSessionID`'s scope. Never
    /// overwrites an existing organizational parent or scope stamp, and never moves a session whose
    /// spawn parent or lane creator is someone else.
    ///
    /// - Returns: `nil` when the session is not owned here or must not be stamped.
    func stampDelegationPlacementIfUnplaced(
        sessionID: UUID,
        creatorSessionID: UUID,
        delegationScopeID: UUID
    ) throws -> DelegationPlacementCommit? {
        guard let placement = delegationSpawnTargetPlacement(sessionID: sessionID),
              placement.admitsStamp(by: creatorSessionID)
        else { return nil }
        return try commitDelegationPlacement(
            sessionID: sessionID,
            organizationalParentID: creatorSessionID,
            delegationScopeID: delegationScopeID
        )
    }
}
