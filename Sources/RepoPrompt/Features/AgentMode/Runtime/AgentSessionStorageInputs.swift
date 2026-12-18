import Foundation
import RepoPromptAgentRuntime

/// Borrowed storage inputs; composition may use canonical async point reads for persistence.
/// Synchronous reads remain the legacy/attachment adapter, not a cached replacement catalog.
/// This value owns no catalog, selected tab, binding map or lifetime; reads must remain current.
@MainActor
struct AgentSessionStorageInputs {
    let workspaceID: UUID
    let workspaceWithID: (UUID) -> WorkspaceModel?
    let displayName: (UUID) -> String
    let isSuppressed: () -> Bool
    let attachmentWorkspaceDirectory: () -> URL?

    var workspace: WorkspaceModel? {
        guard let workspace = workspaceWithID(workspaceID), workspace.id == workspaceID else { return nil }
        return workspace
    }

    /// A saved host never manufactures a fresh binding while saving. Fresh creation is admitted
    /// only with an already-issued exact creation handle, through the same durable transaction.
    /// Hosts must explicitly call saveSessionCore(.configured(handle)) before ordinary required
    /// flushes. A required flush must not silently qualify an unconfigured new session.
    func persistenceComposition(
        scope: AgentSessionRuntimeStore.Scope,
        saveAdmission: @escaping (AgentTabSession) -> String? = { _ in nil },
        canonicalStorage: AgentSessionPersistenceRuntime.CanonicalStorage? = nil
    ) -> SavedHostPersistenceComposition {
        precondition(canonicalStorage == nil || canonicalStorage?.workspaceID == workspaceID)
        return SavedHostPersistenceComposition(
            inputs: self,
            scope: scope,
            saveAdmission: saveAdmission,
            canonicalStorage: canonicalStorage
        )
    }

    func attachmentConfiguration() -> AgentSessionAttachmentRuntime.Configuration {
        .canonical { session in
            guard let directory = attachmentWorkspaceDirectory() else { return nil }
            if let binding = session.persistentSessionBindingIdentity, binding.workspaceID != workspaceID { return nil }
            return .init(
                workspaceDirectory: directory,
                retainedRoot: Self.retainedAttachmentsRoot(workspace: workspace, isSuppressed: isSuppressed()),
                sessionLocation: workspace.map { WorkspaceSessionLocation($0, root: AgentSessionDataService.defaultWorkspaceRootURL()) }
            )
        }
    }

    /// Capture only an immutable storage location, not a replacement workspace catalog. Every
    /// retention/repair validates the original location against the canonical authority before
    /// disk work and before publication. A later storage move requires explicit recomposition.
    static func canonicalAttachmentConfiguration(
        storage: AgentSessionPersistenceRuntime.CanonicalStorage,
        workspaceDirectory: URL, isSuppressed: Bool,
        resourcesAreCurrent: @escaping () -> Bool
    ) async throws -> AgentSessionAttachmentRuntime.Configuration {
        guard resourcesAreCurrent(),
              let workspace = await storage.readWorkspace(storage.workspaceID), workspace.id == storage.workspaceID,
              resourcesAreCurrent(), !Task.isCancelled
        else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        let location = AgentSessionAttachmentLocation(
            workspaceDirectory: workspaceDirectory,
            retainedRoot: retainedAttachmentsRoot(workspace: workspace, isSuppressed: isSuppressed),
            sessionLocation: WorkspaceSessionLocation(workspace, root: AgentSessionDataService.defaultWorkspaceRootURL())
        )
        return .init(location: { session in
            guard resourcesAreCurrent(),
                  session.persistentSessionBindingIdentity?.workspaceID == storage.workspaceID
            else { return nil }
            return location
        }, locationIsCurrent: { captured, session in
            guard resourcesAreCurrent(), captured == location,
                  session.persistentSessionBindingIdentity?.workspaceID == storage.workspaceID,
                  let current = await storage.readWorkspace(storage.workspaceID), current.id == storage.workspaceID
            else { return false }
            return resourcesAreCurrent()
                && session.persistentSessionBindingIdentity?.workspaceID == storage.workspaceID
                && AgentSessionAttachmentLocation(
                    workspaceDirectory: workspaceDirectory,
                    retainedRoot: retainedAttachmentsRoot(workspace: current, isSuppressed: isSuppressed),
                    sessionLocation: WorkspaceSessionLocation(current, root: AgentSessionDataService.defaultWorkspaceRootURL())
                ) == location
        }, requiresCurrentLocationBeforeIO: true)
    }

    static func retainedAttachmentsRoot(workspace: (any AgentSessionWorkspaceTarget)?, isSuppressed: Bool) -> URL? {
        guard !isSuppressed, let workspace else { return nil }
        let folder = WorkspaceSessionSidecarMigration
            .workspaceDirectory(for: workspace, root: AgentSessionDataService.defaultWorkspaceRootURL())
            .appendingPathComponent("AgentSessions", isDirectory: true)
        return AgentSessionAttachmentStore.rootURL(forAgentSessionsFolder: folder)
    }
}

@MainActor
final class SavedHostPersistenceComposition: AgentSessionPersistenceComposition {
    private let inputs: AgentSessionStorageInputs
    private weak var scope: AgentSessionRuntimeStore.Scope?
    var saveAdmissionOverride: (AgentTabSession) -> String?
    var isRestoringConfigurationOverride: () -> Bool = { false }
    var canonicalStorage: AgentSessionPersistenceRuntime.CanonicalStorage?
    var canonicalDisplayName: ((any AgentSessionWorkspaceTarget, UUID) -> String?)?

    init(
        inputs: AgentSessionStorageInputs,
        scope: AgentSessionRuntimeStore.Scope,
        saveAdmission: @escaping (AgentTabSession) -> String? = { _ in nil },
        canonicalStorage: AgentSessionPersistenceRuntime.CanonicalStorage? = nil
    ) {
        self.inputs = inputs
        self.scope = scope
        saveAdmissionOverride = saveAdmission
        self.canonicalStorage = canonicalStorage
    }

    private func currentWriter(for session: AgentTabSession) -> AgentSessionRuntimeStore.Writer? {
        guard let scope, scope.sessions[session.tabID] === session,
              let id = session.activeAgentSessionID,
              case let .unique(writer) = scope.resolveWriter(sessionID: id, expectedWorkspaceID: inputs.workspaceID),
              writer.scope === scope, writer.session === session else { return nil }
        return writer
    }

    func workspace() -> (any AgentSessionWorkspaceTarget)? {
        inputs.workspace
    }

    func workspaceWithID(_ id: UUID) -> (any AgentSessionWorkspaceTarget)? {
        inputs.workspaceWithID(id)
    }

    func displayName(_ tabID: UUID) -> String {
        inputs.displayName(tabID)
    }

    func isSuppressed() -> Bool {
        inputs.isSuppressed()
    }

    func bypassesSuppression() -> Bool {
        false
    }

    func isPreparedSavedHost() -> Bool {
        true
    }

    func saveAdmission(_ session: AgentTabSession) -> String? {
        saveAdmissionOverride(session)
    }

    func creationIsCurrent(_ handle: AgentSessionCreationHandle) -> Bool {
        guard canonicalStorage != nil || inputs.workspace != nil, let writer = currentWriter(for: handle.session) else { return false }
        guard writer.restoration == handle.bindingToken else { return false }
        return (try? writer.admitCommand(.creation(handle)).get()) != nil
            || handle.session.qualifiedRestorationReadiness == .authoritative(handle.bindingToken, .freshBindingDurablyCreated)
    }

    func admitBinding(_ session: AgentTabSession) -> AgentSessionPersistenceRuntime.Admission? {
        // Originating final saves remain valid during retirement. Command admission is
        // deliberately not substituted for the save owner's restoration/creation checks.
        guard canonicalStorage != nil || inputs.workspace != nil, let writer = currentWriter(for: session) else { return nil }
        return .init(sessionID: writer.identity.sessionID, creation: nil)
    }

    func isRestoringConfiguration() -> Bool {
        isRestoringConfigurationOverride()
    }
}
