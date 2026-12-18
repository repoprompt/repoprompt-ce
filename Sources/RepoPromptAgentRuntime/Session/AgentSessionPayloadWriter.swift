import Foundation
import RepoPromptDomainRuntime

/// The exact source revision whose immutable payload is offered to storage. Presentation
/// selection is deliberately absent; storage placement is supplied by the workspace owner.
package struct AgentSessionSaveCommitToken: Equatable {
    package let tabID: UUID
    package let sessionIdentity: ObjectIdentifier
    package let workspaceID: UUID
    package let workspaceDirectoryPath: String
    package let binding: AgentPersistentSessionBindingIdentity
    package let bindingTransitionGeneration: UInt64
    package let sourceItemsRevision: Int
    package let persistenceMutationGeneration: UInt64
    package let saveRequestGeneration: UInt64

    package init(
        tabID: UUID,
        sessionIdentity: ObjectIdentifier,
        workspaceID: UUID,
        workspaceDirectoryPath: String,
        binding: AgentPersistentSessionBindingIdentity,
        bindingTransitionGeneration: UInt64,
        sourceItemsRevision: Int,
        persistenceMutationGeneration: UInt64,
        saveRequestGeneration: UInt64
    ) {
        self.tabID = tabID
        self.sessionIdentity = sessionIdentity
        self.workspaceID = workspaceID
        self.workspaceDirectoryPath = workspaceDirectoryPath
        self.binding = binding
        self.bindingTransitionGeneration = bindingTransitionGeneration
        self.sourceItemsRevision = sourceItemsRevision
        self.persistenceMutationGeneration = persistenceMutationGeneration
        self.saveRequestGeneration = saveRequestGeneration
    }

    @MainActor
    package func matches(_ session: AgentTabSession, creationHandle: AgentSessionCreationHandle? = nil) -> Bool {
        ObjectIdentifier(session) == sessionIdentity
            && session.tabID == tabID
            && session.persistentSessionBindingIdentity == binding
            && session.bindingTransitionGeneration == bindingTransitionGeneration
            && !session.bindingTransitionInProgress
            && session.sourceItemsRevision == sourceItemsRevision
            && session.persistenceMutationGeneration == persistenceMutationGeneration
            && session.saveRequestGeneration == saveRequestGeneration
            // A transient refusal of new operations does not revoke an admitted writer's IO.
            // Binding/revision/claim/storage fences still qualify this exact originating save.
            && (session.qualifiedRestorationReadiness.permitsBoundOperationAndSave || creationHandle.map { session.creationHandleIsCurrent($0) } == true)
    }
}

/// Request-local effect evidence. A thrown saver or a stale owner after suspension is not
/// proof of no write. Only the existing configured-save/terminal authorities acknowledge it.
package enum AgentSessionRequiredSavePhase: Equatable {
    case beforeWrite
    case writeMayHaveCommitted
    case writeReturned
    case durablySaved(AgentSessionRestorationBindingToken)
}

/// Performs the durable effect for an admitted runtime writer, without a view model, window,
/// selected tab, or provider factory. Transcript preparation and configured-creation readiness
/// stay with their existing authorities. A returned URL alone is never a durable acknowledgment.
@MainActor
package enum AgentSessionPayloadWriter {
    package typealias Saver = @MainActor (AgentSession, any AgentSessionWorkspaceTarget, Int) async throws -> URL

    package enum Outcome {
        case rejectedBeforeWrite
        case supersededAfterWrite(URL)
        case written(URL)
    }

    package static func write(
        _ payload: AgentSession,
        workspace: any AgentSessionWorkspaceTarget,
        canonicalItemCount: Int,
        writer: AgentSessionRuntimeStore.Writer,
        token: AgentSessionSaveCommitToken,
        creationHandle: AgentSessionCreationHandle? = nil,
        storageIsCurrent: () async -> Bool,
        prepareForWrite: () throws -> Void = {},
        observingPhase: ((AgentSessionRequiredSavePhase) -> Void)? = nil,
        saver: Saver
    ) async throws -> Outcome {
        // Validate payload placement as well as the capability. A valid capability cannot be
        // repurposed to write another session, tab, or workspace's frozen payload.
        guard payload.id == writer.binding.sessionID,
              payload.workspaceID == workspace.id,
              payload.composeTabID == writer.binding.tabID,
              writer.binding.workspaceID == workspace.id,
              token.workspaceID == workspace.id,
              token.workspaceDirectoryPath == WorkspaceSessionSidecarMigration.workspaceDirectory(
                  for: workspace, root: AgentSessionDataService.defaultWorkspaceRootURL()
              ).standardizedFileURL.path,
              token.binding == writer.binding,
              writer.isCurrent,
              token.matches(writer.session, creationHandle: creationHandle)
        else { return .rejectedBeforeWrite }
        guard await storageIsCurrent(), writer.isCurrent,
              token.matches(writer.session, creationHandle: creationHandle)
        else { return .rejectedBeforeWrite }

        try prepareForWrite()
        observingPhase?(.writeMayHaveCommitted)
        let fileURL = try await saver(payload, workspace, canonicalItemCount)
        observingPhase?(.writeReturned)
        guard writer.isCurrent, token.matches(writer.session, creationHandle: creationHandle) else {
            return .supersededAfterWrite(fileURL)
        }
        guard await storageIsCurrent(), writer.isCurrent,
              token.matches(writer.session, creationHandle: creationHandle)
        else { return .supersededAfterWrite(fileURL) }
        return .written(fileURL)
    }
}
