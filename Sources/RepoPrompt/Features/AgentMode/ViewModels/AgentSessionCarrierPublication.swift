import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Owns the transition from a saved fork transcript to a confirmed workspace binding.
/// The workspace may be saved independently at any suspension, including during retries.
@MainActor
enum AgentSessionCarrierPublication {
    static func matches(
        _ creation: AgentSessionCreationHandle, in scope: AgentSessionRuntimeStore.Scope, manager: WorkspaceManagerViewModel,
        handoff: Bool = false
    ) -> Bool {
        let session = creation.session
        let sessionID = creation.bindingToken.bindingIdentity.sessionID
        guard manager.activeWorkspaceID == creation.workspaceID, scope.sessions[session.tabID] === session,
              session.currentRestorationBindingToken == creation.bindingToken,
              let carrier = manager.uniqueSessionCarrier(tabID: session.tabID), carrier.workspaceID == creation.workspaceID
        else { return false }
        if let pending = session.unpublishedCarrier, pending.ownerID != creation.ownerID { return false }
        // Acknowledging the saved file clears the pending state, but a fork must still
        // prove exclusive ownership through chat cloning, link inheritance and focus.
        if handoff || session.unpublishedCarrier != nil {
            guard carrier.stashedTabID == nil,
                  let workspace = manager.composeTabCarrierWorkspace(workspaceID: creation.workspaceID)?.workspace,
                  !workspace.composeTabsDecodeWasLossy, workspace.consolidatedIntoWorkspaceID == nil,
                  manager.sessionCarriers(sessionIDs: [sessionID], tabIDs: [session.tabID]).count == 1
            else { return false }
        }
        let unpublished = session.unpublishedCarrier?.installed == false
        guard carrier.tab.activeAgentSessionID == (unpublished ? nil : sessionID) else { return false }
        return session.creationHandleIsCurrent(creation)
            || session.qualifiedRestorationReadiness == .authoritative(creation.bindingToken, .freshBindingDurablyCreated)
    }

    static func publish(
        _ handle: AgentSessionCreationHandle, in scope: AgentSessionRuntimeStore.Scope, manager: WorkspaceManagerViewModel,
        isCurrent: @escaping @MainActor () -> Bool, persist: @escaping @MainActor () async -> Bool
    ) async -> AgentSessionSaveCoreResult {
        let binding = handle.bindingToken.bindingIdentity
        let session = handle.session
        guard session.unpublishedCarrier?.ownerID == handle.ownerID, session.activeCreationSaveOwnerID == nil,
              isCurrent(), matches(handle, in: scope, manager: manager),
              case let .unique(writer) = scope.resolveWriter(sessionID: binding.sessionID, expectedWorkspaceID: handle.workspaceID),
              writer.scope === scope, writer.session === session, writer.restoration == handle.bindingToken
        else { return .deferred("The destination changed before its saved transcript could be linked.") }

        session.activeCreationSaveOwnerID = handle.ownerID
        defer {
            if session.activeCreationSaveOwnerID == handle.ownerID { session.activeCreationSaveOwnerID = nil }
        }
        if session.unpublishedCarrier?.installed == false {
            guard manager.compareAndSetActiveAgentSessionID(
                expected: nil, replacement: binding.sessionID, forTabID: binding.tabID, inWorkspaceID: handle.workspaceID
            ), session.unpublishedCarrier?.ownerID == handle.ownerID else { return .deferred("The destination was rebound before publication.") }
            session.unpublishedCarrier?.installed = true
        }
        // The transcript already committed. Finish this exact publication even if the
        // requesting task is cancelled, without granting authority to a successor writer.
        let saved = await Task { @MainActor in
            guard isCurrent(), writer.isCurrent, matches(handle, in: scope, manager: manager),
                  let workspace = manager.activeWorkspace, workspace.id == handle.workspaceID else { return false }
            if workspace.isEphemeral {
                manager.pollAndSaveState()
                return true
            }
            return await persist()
        }.value
        guard saved, isCurrent(), writer.isCurrent, matches(handle, in: scope, manager: manager),
              session.confirmCarrierPublication(handle)
        else {
            return .deferred("The conversation was saved but its workspace binding could not be confirmed.")
        }
        return .durablySaved(handle.bindingToken)
    }
}
