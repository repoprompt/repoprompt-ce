#if DEBUG
    import Combine
#endif
import Darwin
import Foundation
import RepoPromptDomainRuntime
import RepoPromptShared
import RepoPromptWorkspaceCore

struct DomainWorkspaceSaveOperationIDs {
    let working: UUID
    let saved: UUID

    init(working: UUID = UUID(), saved: UUID = UUID()) {
        self.working = working
        self.saved = saved
    }
}

/// Both phases of an ordinary save. `working` is nil when the document already matched the
/// expected digest and only the save command ran; `final` is the last command executed.
struct DomainWorkspacePhasedSaveOutcome {
    let working: DomainCommandOutcome?
    let final: DomainCommandOutcome
}

struct DomainWorkspaceFailClosedSaveOutcome {
    let working: DomainCommandOutcome?
    let saved: DomainCommandOutcome?

    var finalOutcome: DomainCommandOutcome? {
        saved ?? working
    }

    var workingCommitted: Bool {
        working?.isSuccessfulDomainMutation == true
    }
}

/// Revisioned app-process client for the runtime-owned workspace/context authority.
/// It is the only production persistence dependency injected into a workspace manager.
struct DomainWorkspaceAuthorityClient {
    let store: DomainWorkspaceStore
    let windowID: Int
    var metadataPathPolicy: AppMetadataPathPolicy?

    /// Admit through the same policy the runtime writer uses, before UI relocation mutates disk.
    func admitStorageRoot(_ root: URL) throws {
        try metadataPathPolicy?.admitWorkspaceRoot(root)
    }

    #if DEBUG
        /// Per-client suspension only: the real envelope and authority execution remain unchanged.
        var commandWillExecuteForTesting: (@Sendable (DomainWorkspaceCommandEnvelope) async -> Void)?
        /// Optional test hook to inject deterministic command outcomes (returns `nil` for real execution).
        var commandOutcomeOverrideForTesting: (@Sendable (DomainWorkspaceCommandEnvelope) async -> DomainCommandOutcome?)?
    #endif

    func snapshot() async -> DomainWorkspaceCatalogSnapshot {
        await store.snapshot()
    }

    func activationSnapshot(workspaceID: UUID, fileURL: URL) async -> DomainWorkspaceActivationSnapshot {
        await store.activationSnapshot(workspaceID: workspaceID, fileURL: fileURL)
    }

    func exactRootSelection(canonicalRootPath: String) async throws -> DomainExactRootSelection {
        try await store.exactRootSelection(canonicalRootPath: canonicalRootPath)
    }

    func workspaceSnapshot(_ workspaceID: UUID) async -> DomainWorkspaceSnapshot? {
        await store.workspaceSnapshot(workspaceID)
    }

    func canonicalWorkspaceSnapshot(_ workspaceID: UUID) async -> DomainWorkspaceSnapshot? {
        await store.canonicalWorkspaceSnapshot(workspaceID)
    }

    func withCanonicalWorkspacePublication(
        _ workspaceID: UUID,
        validate: @Sendable () async -> Bool,
        publish: @MainActor @Sendable (DomainWorkspaceSnapshot?) -> Bool
    ) async -> Bool {
        await store.withCanonicalWorkspacePublication(workspaceID) { snapshot, fence in
            guard await validate(), !Task.isCancelled else { return false }
            return await MainActor.run {
                fence.publishIfCurrent { publish(snapshot) }
            }
        }
    }

    func agentAdmissionSnapshot(_ workspaceID: UUID) async -> DomainWorkspaceAdmissionSnapshot {
        await store.agentAdmissionSnapshot(workspaceID)
    }

    /// Awaited read-registration seam for current app state. Unlike create/replace/save, this is
    /// transient and therefore also supports ephemeral and focused-test workspaces.
    func registerForRead(
        _ workspace: WorkspaceModel,
        fileURL: URL
    ) async throws -> DomainWorkspaceSnapshot {
        try await store.registerReadDocument(Self.document(for: workspace, fileURL: fileURL))
    }

    func create(
        _ workspace: WorkspaceModel,
        fileURL: URL,
        expectedCatalogRevision: UInt64? = nil,
        operationID: UUID = UUID()
    ) async throws -> DomainCommandOutcome {
        let document = try Self.document(for: workspace, fileURL: fileURL)
        let envelope = DomainWorkspaceCommandEnvelope(
            operationID: operationID,
            expectedCatalogRevision: expectedCatalogRevision,
            expectedWorkspaceRevision: 0,
            origin: .appPresentation(windowID: windowID),
            command: .createWorkspace(document)
        )
        let first = await executeStable(envelope)
        guard expectedCatalogRevision == nil,
              first.disposition == .conflict,
              first.errorCode == .stateConflict,
              first.diagnostic == "durable_create_conflict"
              || first.diagnostic == "catalog_revision_mismatch",
              !Task.isCancelled
        else { return first }
        // The authority refreshes its durable catalog before returning a catalog-only conflict.
        // Retry the identical envelope once so the operation ID remains idempotent while work is bounded.
        return await executeStable(envelope)
    }

    func resolveOrCreatePersistentWorkspace(
        _ workspace: WorkspaceModel,
        fileURL: URL,
        canonicalRootPath: String,
        operationID: UUID = UUID()
    ) async throws -> DomainCommandOutcome {
        let document = try Self.document(for: workspace, fileURL: fileURL)
        return await executeStable(.init(
            operationID: operationID,
            expectedWorkspaceRevision: 0,
            origin: .appPresentation(windowID: windowID),
            command: .resolveOrCreateWorkspaceForExactRoot(
                document: document,
                canonicalRootPath: canonicalRootPath
            )
        ))
    }

    // MARK: - Explicit Folder Workspace Commands (#2060 Phase 5)

    struct FolderWorkspaceResolution {
        let workspace: WorkspaceModel
        let provenance: PersistentFolderOpenProvenance
        let outcome: DomainCommandOutcome
        let snapshot: DomainWorkspaceSnapshot
    }

    enum FolderWorkspaceResolutionFailure: LocalizedError {
        case snapshot(Error)
        case command(UUID, Error)
        case outcome(UUID, DomainCommandOutcome)
        case projection(Error)

        var underlying: Error {
            switch self {
            case let .snapshot(error), let .command(_, error), let .projection(error): error
            case let .outcome(_, outcome): DomainWorkspaceAuthorityOperationError(outcome: outcome)
            }
        }

        var errorDescription: String? {
            underlying.localizedDescription
        }
    }

    static let openFolderPanelTitle = "Open Folder"
    static let openFolderPanelMessage = "Choose a folder to open. If it matches an existing workspace root, that workspace will reopen."

    /// Explicit "open matching workspace, or create one if none matches" authority command.
    /// Replaces `PersistentFolderWorkspaceResolver.resolve(...)` with zero duplicate consolidation.
    @MainActor
    func openMatchingOrCreateFolderWorkspace(
        folderURL: URL,
        fileURL: (WorkspaceModel) -> URL,
        afterSnapshot: () async -> Void = {},
        operationID: UUID = UUID()
    ) async throws -> FolderWorkspaceResolution {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &directory), directory.boolValue else {
            throw PersistentFolderOpenError.invalidFolder
        }
        let summary = await store.catalogSummarySnapshot()
        await afterSnapshot()
        try Task.checkCancellation()
        let workspace = WorkspaceModel(
            name: Self.uniqueFolderWorkspaceName(baseName: folderURL.lastPathComponent, existingNames: summary.entries.map(\.name)),
            repoPaths: [folderURL.path],
            isSavedWorkspace: true
        )
        let targetFileURL = fileURL(workspace)
        guard let canonicalRootPath = WorkspaceRootSetKey(paths: [folderURL.path])
            .normalizedPaths.first?.lowercased()
        else {
            throw PersistentFolderOpenError.invalidFolder
        }
        let outcome: DomainCommandOutcome
        do {
            outcome = try await resolveOrCreatePersistentWorkspace(
                workspace,
                fileURL: targetFileURL,
                canonicalRootPath: canonicalRootPath,
                operationID: operationID
            )
        } catch {
            throw FolderWorkspaceResolutionFailure.command(workspace.id, error)
        }
        guard outcome.disposition == .applied || outcome.disposition == .unchanged || outcome.disposition == .deduplicated,
              let outcomeWorkspace = outcome.workspace
        else {
            throw FolderWorkspaceResolutionFailure.outcome(workspace.id, outcome)
        }

        let provenance: PersistentFolderOpenProvenance
        switch outcome.exactRootResolution {
        case .created:
            provenance = .created
        case .reused:
            provenance = .reused
        case .recoveryBlocked, nil:
            throw FolderWorkspaceResolutionFailure.outcome(workspace.id, outcome)
        }

        let canonical: WorkspaceModel
        do {
            canonical = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: outcomeWorkspace.document.documentBytes,
                fileURL: outcomeWorkspace.document.fileURL
            )
        } catch {
            throw FolderWorkspaceResolutionFailure.projection(error)
        }
        return FolderWorkspaceResolution(
            workspace: canonical,
            provenance: provenance,
            outcome: outcome,
            snapshot: outcomeWorkspace
        )
    }

    /// Explicit "create a new distinct workspace from folder(s)" authority command.
    /// Allows users to create multiple distinct saved workspaces that share the same folder or
    /// overlapping monorepo subfolders without auto-consolidating or colliding with existing records.
    @MainActor
    func createDistinctWorkspaceForFolders(
        folderURLs: [URL],
        name: String? = nil,
        fileURL: (WorkspaceModel) -> URL,
        operationID: UUID = UUID()
    ) async throws -> FolderWorkspaceResolution {
        guard !folderURLs.isEmpty else {
            throw PersistentFolderOpenError.invalidFolder
        }
        var verifiedPaths: [String] = []
        for url in folderURLs {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue else {
                throw PersistentFolderOpenError.invalidFolder
            }
            verifiedPaths.append(url.standardizedFileURL.path)
        }
        let summary = await store.catalogSummarySnapshot()
        try Task.checkCancellation()
        let baseName = (name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? folderURLs.map(\.lastPathComponent).joined(separator: ", ")
        let resolvedName = Self.uniqueFolderWorkspaceName(
            baseName: baseName,
            existingNames: summary.entries.map(\.name)
        )
        let workspace = WorkspaceModel(
            name: resolvedName,
            repoPaths: verifiedPaths,
            isSavedWorkspace: true
        )
        let targetFileURL = fileURL(workspace)
        let outcome: DomainCommandOutcome
        do {
            outcome = try await create(workspace, fileURL: targetFileURL, operationID: operationID)
        } catch {
            throw FolderWorkspaceResolutionFailure.command(workspace.id, error)
        }
        guard outcome.disposition == .applied || outcome.disposition == .deduplicated,
              let outcomeWorkspace = outcome.workspace
        else {
            throw FolderWorkspaceResolutionFailure.outcome(workspace.id, outcome)
        }
        let canonical: WorkspaceModel
        do {
            canonical = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: outcomeWorkspace.document.documentBytes,
                fileURL: outcomeWorkspace.document.fileURL
            )
        } catch {
            throw FolderWorkspaceResolutionFailure.projection(error)
        }
        return FolderWorkspaceResolution(
            workspace: canonical,
            provenance: .created,
            outcome: outcome,
            snapshot: outcomeWorkspace
        )
    }

    @MainActor
    static func openMatchingOrCreateFolderWorkspace(folderURL: URL) async throws -> FolderWorkspaceResolution {
        let runtime = AppDomainRuntimeComposition.shared.runtime
        let client = DomainWorkspaceAuthorityClient(
            store: runtime.workspaceStore,
            windowID: 0,
            metadataPathPolicy: runtime.configuration.metadataPathPolicy
        )
        let root = runtime.configuration.workspaceStorageDirectory
        let resolution = try await client.openMatchingOrCreateFolderWorkspace(
            folderURL: folderURL.standardizedFileURL,
            fileURL: {
                ($0.customStoragePath ?? root.appendingPathComponent($0.id.uuidString, isDirectory: true))
                    .appendingPathComponent("workspace.json")
            }
        )
        if resolution.provenance == .created {
            NotificationCenter.default.post(
                name: .workspaceDidCreate,
                object: nil,
                userInfo: ["workspaceID": resolution.workspace.id]
            )
        }
        return resolution
    }

    enum AgentFolderResolution: Equatable {
        case resolved(UUID)
        case ambiguous([DomainWorkspaceCatalogEntry])
        case unavailable
        case ineligible
    }

    nonisolated static func canonicalAgentFolder(_ path: String) -> String? {
        guard let root = StandardizedPath.canonicalWorkspaceRootPath(path) else { return nil }
        let resolved = URL(fileURLWithPath: root, isDirectory: true).resolvingSymlinksInPath()
        return StandardizedPath.canonicalWorkspaceRootPath(resolved.path)
    }

    static let folderProbe = WorkspaceRootDirectoryProbe()

    /// Compare real directories. A case-folded path can select a different
    /// project on case-sensitive volumes, and a symlink can move during consent.
    struct AgentFolder: Equatable {
        let input: String
        let path: String
        private let device: dev_t
        private let inode: ino_t

        init?(_ input: String) {
            guard let path = DomainWorkspaceAuthorityClient.canonicalAgentFolder(input) else { return nil }
            var info = stat()
            guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, access(path, R_OK | X_OK) == 0 else { return nil }
            self.input = input
            self.path = path
            device = info.st_dev
            inode = info.st_ino
        }

        func matches(_ root: String) -> Bool {
            guard let other = Self(root) else { return false }
            return device == other.device && inode == other.inode
        }

        func isCurrent(in roots: [String]) async -> Bool {
            let result: Bool? = await DomainWorkspaceAuthorityClient.folderProbe.read {
                Self(input) == self && roots.contains(where: matches)
            }
            return result == true
        }
    }

    struct AgentFolderPlan {
        let folder: AgentFolder
        let matches: [DomainWorkspaceCatalogEntry]
        let creation: WorkspaceModel?
        let catalogRevision: UInt64

        var destination: WorkspaceModel.AgentOpenDestination? {
            if let creation { return creation.agentOpenDestination }
            guard matches.count == 1, let entry = matches.first else { return nil }
            return .init(id: entry.workspaceID, name: entry.name, repoPaths: entry.repoPaths)
        }
    }

    enum AgentFolderPlanRefusal: Error, Equatable {
        case folderUnavailable, catalogUnavailable, catalogIncomplete, cancelled
    }

    /// Resolve the whole saved destination before displaying an approval.
    /// An unmatched folder creates only an in-memory proposal at this point.
    @MainActor
    func planAgentFolder(_ input: String) async -> Result<AgentFolderPlan, AgentFolderPlanRefusal> {
        let summary = await store.catalogSummarySnapshot()
        guard !Task.isCancelled else { return .failure(.cancelled) }
        guard summary.isBootstrapped else { return .failure(.catalogUnavailable) }
        let entries = summary.entries
        let sample: (AgentFolder, [DomainWorkspaceCatalogEntry])? = await Self.folderProbe.read {
            guard let folder = AgentFolder(input) else { return nil }
            let matches = try entries.filter { entry in
                try Task.checkCancellation()
                return WorkspaceManagerViewModel.qualifiesAsAgentOpenDestination(entry) && entry.repoPaths.contains(where: folder.matches)
            }
            return (folder, matches)
        }
        guard !Task.isCancelled else { return .failure(.cancelled) }
        guard let (folder, matches) = sample else { return .failure(.folderUnavailable) }
        var proposed: WorkspaceModel?
        if matches.isEmpty {
            guard summary.health.acceptsMutations else { return .failure(.catalogUnavailable) }
            // Repeated under the creation gate: approval cannot outlive a missing document's return.
            if !summary.unavailableWorkspaceIDs.isEmpty {
                let absent = await store.unavailableWorkspacesAreProvenAbsent(summary.unavailableWorkspaceIDs)
                guard !Task.isCancelled else { return .failure(.cancelled) }
                guard absent else { return .failure(.catalogIncomplete) }
            }
            let name = Self.uniqueFolderWorkspaceName(
                baseName: URL(fileURLWithPath: folder.path, isDirectory: true).lastPathComponent,
                existingNames: summary.entries.map(\.name)
            )
            proposed = WorkspaceModel(name: name, repoPaths: [folder.path], isSavedWorkspace: true)
        }
        return .success(AgentFolderPlan(folder: folder, matches: matches, creation: proposed, catalogRevision: summary.catalogRevision))
    }

    @MainActor
    func resolveAgentFolder(
        _ input: String, approved: AgentFolderPlan? = nil,
        fileURL: (WorkspaceModel) -> URL,
        canDispatch: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> AgentFolderResolution {
        try Task.checkCancellation()
        guard canDispatch() else { return .ineligible }
        let replanned = await planAgentFolder(input)
        try Task.checkCancellation()
        guard case let .success(current) = replanned else { return .unavailable }
        guard canDispatch() else { return .ineligible }
        let plan = approved ?? current
        guard plan.folder == current.folder else { return .unavailable }
        if current.matches.count > 1 { return .ambiguous(current.matches) }
        if let existing = current.matches.first {
            guard plan.creation == nil, plan.destination == current.destination else { return .unavailable }
            return .resolved(existing.workspaceID)
        }
        guard let workspace = plan.creation, current.catalogRevision == plan.catalogRevision,
              workspace.repoPaths == [plan.folder.path], current.creation?.name == workspace.name else { return .unavailable }
        let document = try Self.document(for: workspace, fileURL: fileURL(workspace))
        let envelope = DomainWorkspaceCommandEnvelope(
            operationID: UUID(), expectedCatalogRevision: plan.catalogRevision, expectedWorkspaceRevision: 0,
            conflictRecoveryPolicy: .failClosed, origin: .appPresentation(windowID: windowID), command: .createWorkspace(document)
        )
        #if DEBUG
            await commandWillExecuteForTesting?(envelope)
        #endif
        // An edit to another workspace's roots can change the match without
        // advancing the catalog revision. Re-read under the authority's gate.
        let validatesCreation: @MainActor @Sendable () async -> Bool = {
            guard case let .success(latest) = await planAgentFolder(input), latest.folder == plan.folder,
                  latest.creation?.name == workspace.name, latest.matches.isEmpty else { return false }
            return !Task.isCancelled && canDispatch()
        }
        let outcome = await store.createAgentWorkspace(envelope, validatesOrigin: validatesCreation)
        guard outcome.isSuccessfulDomainMutation, outcome.workspace?.document.workspaceID == workspace.id else {
            try Task.checkCancellation()
            return canDispatch() ? .unavailable : .ineligible
        }
        NotificationCenter.default.post(name: .workspaceDidCreate, object: nil, userInfo: ["workspaceID": workspace.id])
        return .resolved(workspace.id)
    }

    private static func uniqueFolderWorkspaceName(baseName: String, existingNames: [String]) -> String {
        let existing = Set(existingNames)
        if !existing.contains(baseName) { return baseName }
        var counter = 1
        while existing.contains("\(baseName) (\(counter))") {
            counter += 1
        }
        return "\(baseName) (\(counter))"
    }

    func replaceWorking(
        _ workspace: WorkspaceModel,
        fileURL: URL,
        expectedWorkspaceRevision: UInt64?,
        operationID: UUID = UUID()
    ) async throws -> DomainCommandOutcome {
        let document = try Self.document(for: workspace, fileURL: fileURL)
        return await executeStable(.init(
            operationID: operationID,
            expectedWorkspaceRevision: expectedWorkspaceRevision,
            origin: .appPresentation(windowID: windowID),
            command: .replaceWorkingDocument(document)
        ))
    }

    func updateMetadata(
        workspaceID: UUID,
        patch: DomainWorkspaceMetadataPatch,
        operationID: UUID = UUID()
    ) async -> DomainCommandOutcome {
        await executeStable(.init(
            operationID: operationID,
            origin: .appPresentation(windowID: windowID),
            command: .updateWorkspaceMetadata(workspaceID: workspaceID, patch: patch)
        ))
    }

    /// Submits the captured document against its adopted revision without replaying its bytes
    /// over an interleaved durable writer.
    func replaceWorkingFailClosed(
        _ workspace: WorkspaceModel,
        fileURL: URL,
        expectedWorkspaceRevision: UInt64,
        operationID: UUID = UUID()
    ) async throws -> DomainCommandOutcome {
        let document = try await WorkspaceFileDecodeCache.shared.documentPreparation.document(for: workspace, fileURL: fileURL)
        return try await replaceWorkingFailClosed(document, expectedWorkspaceRevision: expectedWorkspaceRevision, operationID: operationID)
    }

    func replaceWorkingFailClosed(
        _ document: DomainWorkspaceDocument,
        expectedWorkspaceRevision: UInt64,
        operationID: UUID = UUID()
    ) async throws -> DomainCommandOutcome {
        try Task.checkCancellation()
        return await executeStable(.init(
            operationID: operationID,
            expectedWorkspaceRevision: expectedWorkspaceRevision,
            conflictRecoveryPolicy: .failClosed,
            origin: .appPresentation(windowID: windowID),
            command: .replaceWorkingDocument(document)
        ))
    }

    func prepareAgentTabCarrier(
        in document: DomainWorkspaceDocument,
        contextID: UUID,
        sessionID: UUID,
        modified: Date = Date(),
        draftCarrierBytes: Data?,
        allowsInsert: Bool
    ) async throws -> (document: DomainWorkspaceDocument, insertedDraft: Bool) {
        do {
            return try await WorkspaceDocumentPreparation.preparingAgentTabCarrier(
                in: document,
                contextID: contextID,
                sessionID: sessionID,
                modified: modified,
                draftCarrierBytes: draftCarrierBytes,
                allowsInsert: allowsInsert
            )
        } catch is DomainWorkspaceDocumentError {
            throw AgentHostWorkspaceResources.Failure.contextUnavailable
        }
    }

    @MainActor
    func publishAgentTabCarrier(
        initialSnapshot: DomainWorkspaceSnapshot,
        initialDocument: DomainWorkspaceDocument,
        workspaceID: UUID,
        contextID: UUID,
        sessionID: UUID,
        draftCarrierBytes: Data?,
        allowsInsert initialAllowsInsert: Bool,
        canRebase: (DomainWorkspaceSnapshot) -> Bool,
        requireOrigin: () throws -> Void,
        onAttemptStart: () -> Void,
        onAttemptRejected: (Int, DomainCommandOutcome) -> Void
    ) async throws {
        let maxPublicationAttempts = 5
        var currentSnapshot = initialSnapshot
        var currentDocument = initialDocument
        var allowsInsert = initialAllowsInsert
        for attempt in 0 ..< maxPublicationAttempts {
            try requireOrigin()
            onAttemptStart()
            let publication = try await replaceWorkingFailClosed(
                currentDocument,
                expectedWorkspaceRevision: currentSnapshot.revisions.workingRevision
            )
            if publication.errorCode == nil,
               [.applied, .unchanged, .deduplicated].contains(publication.disposition)
            {
                return
            }
            onAttemptRejected(attempt + 1, publication)
            try requireOrigin()
            switch publication.errorCode {
            case .lockTimedOut:
                guard attempt + 1 < maxPublicationAttempts else {
                    throw AgentHostWorkspaceResources.Failure.workspaceBusy
                }
                try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 150_000_000)
                try requireOrigin()
                guard let latest = await canonicalWorkspaceSnapshot(workspaceID),
                      canRebase(latest)
                else {
                    throw AgentHostWorkspaceResources.Failure.contextUnavailable
                }
                if latest.revisions.workingRevision != currentSnapshot.revisions.workingRevision
                    || latest.document.contentDigest != currentSnapshot.document.contentDigest
                {
                    let repatched = try await prepareAgentTabCarrier(
                        in: latest.document,
                        contextID: contextID,
                        sessionID: sessionID,
                        draftCarrierBytes: draftCarrierBytes,
                        allowsInsert: allowsInsert
                    )
                    if !repatched.insertedDraft {
                        allowsInsert = false
                    }
                    try requireOrigin()
                    currentSnapshot = latest
                    currentDocument = repatched.document
                }
            case .stateConflict where publication.disposition == .conflict:
                guard attempt + 1 < maxPublicationAttempts,
                      let latest = await canonicalWorkspaceSnapshot(workspaceID),
                      canRebase(latest)
                else {
                    throw AgentHostWorkspaceResources.Failure.contextUnavailable
                }
                let repatched = try await prepareAgentTabCarrier(
                    in: latest.document,
                    contextID: contextID,
                    sessionID: sessionID,
                    draftCarrierBytes: draftCarrierBytes,
                    allowsInsert: allowsInsert
                )
                if !repatched.insertedDraft {
                    allowsInsert = false
                }
                try requireOrigin()
                currentSnapshot = latest
                currentDocument = repatched.document
            case .recoveryBackupRequired:
                throw WorkspaceRecoveryBackupBlockedError(
                    reason: publication.diagnostic ?? "recovery_backup_required"
                )
            case .workspaceExternalConflict, .workspaceReadOnlyDegraded, .runtimeReadOnlyDegraded:
                throw AgentHostWorkspaceResources.Failure.workspaceReadOnly(publication.diagnostic)
            default:
                throw AgentHostWorkspaceResources.Failure.contextUnavailable
            }
        }
        throw AgentHostWorkspaceResources.Failure.contextUnavailable
    }

    func save(
        _ workspace: WorkspaceModel,
        fileURL: URL,
        expectedWorkspaceRevision: UInt64?,
        expectedContentDigest: String?,
        operationIDs: DomainWorkspaceSaveOperationIDs = .init()
    ) async throws -> DomainCommandOutcome {
        try await savePhased(
            workspace,
            fileURL: fileURL,
            expectedWorkspaceRevision: expectedWorkspaceRevision,
            expectedContentDigest: expectedContentDigest,
            operationIDs: operationIDs
        ).final
    }

    /// Ordinary save that also reports the working-phase outcome, so the caller can record which
    /// canonical working revision its own bytes produced even when the save phase does not finish.
    func savePhased(
        _ workspace: WorkspaceModel,
        fileURL: URL,
        expectedWorkspaceRevision: UInt64?,
        expectedContentDigest: String?,
        operationIDs: DomainWorkspaceSaveOperationIDs = .init()
    ) async throws -> DomainWorkspacePhasedSaveOutcome {
        let document = try Self.document(for: workspace, fileURL: fileURL)
        var saveRevision = expectedWorkspaceRevision
        var workingOutcome: DomainCommandOutcome?
        if document.contentDigest != expectedContentDigest {
            let working = await executeStable(.init(
                operationID: operationIDs.working,
                expectedWorkspaceRevision: expectedWorkspaceRevision,
                origin: .appPresentation(windowID: windowID),
                command: .replaceWorkingDocument(document)
            ))
            guard working.isSuccessfulDomainMutation else {
                return DomainWorkspacePhasedSaveOutcome(working: working, final: working)
            }
            workingOutcome = working
            saveRevision = working.after?.workingRevision
                ?? working.workspace?.revisions.workingRevision
        }
        let saved = await executeStable(.init(
            operationID: operationIDs.saved,
            expectedWorkspaceRevision: saveRevision,
            origin: .appPresentation(windowID: windowID),
            command: .saveWorkspaceDocument(workspaceID: workspace.id)
        ))
        return DomainWorkspacePhasedSaveOutcome(working: workingOutcome, final: saved)
    }

    /// Persists the authority's current working document without submitting new bytes, and only
    /// while it is still exactly `expectedWorkspaceRevision`. Fail-closed: any interleaved writer
    /// turns this into a conflict instead of a CAS replay, so it can never overwrite a newer
    /// revision. Used to finish an interrupted save of bytes this presentation already committed.
    func saveCommittedWorkingRevision(
        workspaceID: UUID,
        expectedWorkspaceRevision: UInt64,
        operationID: UUID = UUID()
    ) async -> DomainCommandOutcome {
        await executeStable(.init(
            operationID: operationID,
            expectedWorkspaceRevision: expectedWorkspaceRevision,
            conflictRecoveryPolicy: .failClosed,
            origin: .appPresentation(windowID: windowID),
            command: .saveWorkspaceDocument(workspaceID: workspaceID)
        ))
    }

    /// Saves one exact captured document without replaying or rebasing it after any durable or
    /// external conflict. Used by operations whose preflight authority must remain their authority.
    func saveFailClosed(
        _ workspace: WorkspaceModel,
        fileURL: URL,
        expectedWorkspaceRevision: UInt64,
        expectedContentDigest: String,
        operationIDs: DomainWorkspaceSaveOperationIDs = .init()
    ) async throws -> DomainWorkspaceFailClosedSaveOutcome {
        let document = try await WorkspaceFileDecodeCache.shared.documentPreparation.document(for: workspace, fileURL: fileURL)
        return try await saveFailClosed(
            document,
            expectedWorkspaceRevision: expectedWorkspaceRevision,
            expectedContentDigest: expectedContentDigest,
            operationIDs: operationIDs
        )
    }

    func saveFailClosed(
        _ document: DomainWorkspaceDocument,
        expectedWorkspaceRevision: UInt64,
        expectedContentDigest: String,
        operationIDs: DomainWorkspaceSaveOperationIDs = .init(),
        origin: DomainCommandOrigin? = nil
    ) async throws -> DomainWorkspaceFailClosedSaveOutcome {
        try Task.checkCancellation()
        let writeOrigin = origin ?? .appPresentation(windowID: windowID)
        var saveRevision = expectedWorkspaceRevision
        var workingOutcome: DomainCommandOutcome?
        if document.contentDigest != expectedContentDigest {
            let working = await executeStable(.init(
                operationID: operationIDs.working,
                expectedWorkspaceRevision: expectedWorkspaceRevision,
                conflictRecoveryPolicy: .failClosed,
                origin: writeOrigin,
                command: .replaceWorkingDocument(document)
            ))
            workingOutcome = working
            guard working.isSuccessfulDomainMutation else {
                return DomainWorkspaceFailClosedSaveOutcome(
                    working: working,
                    saved: nil
                )
            }
            saveRevision = working.after?.workingRevision
                ?? working.workspace?.revisions.workingRevision
                ?? saveRevision
        }
        let saved = await executeStable(.init(
            operationID: operationIDs.saved,
            expectedWorkspaceRevision: saveRevision,
            conflictRecoveryPolicy: .failClosed,
            origin: writeOrigin,
            command: .saveWorkspaceDocument(workspaceID: document.workspaceID)
        ))
        return DomainWorkspaceFailClosedSaveOutcome(
            working: workingOutcome,
            saved: saved
        )
    }

    func delete(
        workspaceID: UUID,
        expectedCatalogRevision: UInt64?,
        expectedWorkspaceRevision: UInt64?,
        operationID: UUID = UUID()
    ) async -> DomainCommandOutcome {
        await executeStable(.init(
            operationID: operationID,
            expectedCatalogRevision: expectedCatalogRevision,
            expectedWorkspaceRevision: expectedWorkspaceRevision,
            origin: .appPresentation(windowID: windowID),
            command: .deleteWorkspace(workspaceID: workspaceID)
        ))
    }

    func reloadExternalChanges() async -> DomainWorkspaceCatalogSnapshot {
        await store.reloadExternalChanges()
        return await store.snapshot()
    }

    /// Retries only the exact same envelope. A changed CAS expectation or payload is a new
    /// logical operation and must receive a new operation ID from the caller.
    private func executeStable(
        _ envelope: DomainWorkspaceCommandEnvelope
    ) async -> DomainCommandOutcome {
        #if DEBUG
            await commandWillExecuteForTesting?(envelope)
            if let override = await commandOutcomeOverrideForTesting?(envelope) {
                return override
            }
        #endif
        let first = await store.execute(envelope)
        guard first.disposition == .failed,
              first.errorCode == .lockTimedOut || first.errorCode == .cancelled
        else { return first }
        guard !Task.isCancelled else { return first }
        if first.errorCode == .lockTimedOut {
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return first }
        } else {
            await Task.yield()
        }
        return await store.execute(envelope)
    }
}

private extension DomainCommandOutcome {
    var isSuccessfulDomainMutation: Bool {
        disposition == .applied || disposition == .unchanged || disposition == .deduplicated
    }
}

/// MainActor-only projection of immutable runtime snapshots into the existing app view model graph.
/// Active-window choice is deliberately resolved here; it is never persisted as domain routing truth.
@MainActor
final class DomainWorkspacePresentationBridge {
    private weak var workspaceManager: WorkspaceManagerViewModel?
    private let client: DomainWorkspaceAuthorityClient
    private weak var catalogStore: WorkspaceCatalogStore?
    private let publishAcceptedMetadata: ([DomainWorkspaceSnapshot]) -> Void
    private var subscriptionTask: Task<Void, Never>?
    private var initialChooserTask: Task<Void, Never>?
    private var initialProjectionIsPending = false
    private var initialProjectionWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// Subscription incarnation created by `start()` and invalidated by `stop()`. An authority read
    /// that returns after stop must neither apply a stale snapshot nor credit a newer run.
    private var subscriptionRunID: UUID?
    private var lastPublicationSequence: UInt64 = 0
    private var projectedDigests: [UUID: String] = [:]
    private var projectedModels: [UUID: WorkspaceModel] = [:]
    /// Cached models can contain local edits beyond their canonical digest. A point adoption can
    /// discard those edits without reconciling the catalog, so each row keeps its owner generation.
    private var projectedAdoptionGenerations: [UUID: UInt64] = [:]
    /// Manager reconciliation generation the caches above were committed against; nil until this
    /// run's first accepted full reconciliation. A mismatch (manager-owned reload or cleanup) forces
    /// a complete decode/reconcile before the caches are trusted again.
    private var acceptedReconciliationGeneration: UInt64?
    /// The sole explicit catalog refresh (Retry or import fence); its ID coalesces repeated requests.
    private var catalogRefreshTask: Task<Void, Never>?
    private var catalogRefreshID: UUID?

    init(
        workspaceManager: WorkspaceManagerViewModel,
        client: DomainWorkspaceAuthorityClient,
        catalogStore: WorkspaceCatalogStore? = nil,
        publishAcceptedMetadata: @escaping ([DomainWorkspaceSnapshot]) -> Void = { _ in }
    ) {
        self.publishAcceptedMetadata = publishAcceptedMetadata
        self.workspaceManager = workspaceManager
        self.client = client
        self.catalogStore = catalogStore ?? workspaceManager.workspaceCatalogStore
    }

    deinit {
        subscriptionTask?.cancel()
        initialChooserTask?.cancel()
        catalogRefreshTask?.cancel()
    }

    func stop() {
        #if DEBUG
            let stoppedRunID = subscriptionRunID
        #endif
        subscriptionRunID = nil
        cancelCatalogRefresh()
        subscriptionTask?.cancel()
        #if DEBUG
            // Cancellation alone is not a join; keep stopped incarnations joinable.
            if let subscriptionTask {
                retiredSubscriptionTasks.append(subscriptionTask)
            }
        #endif
        subscriptionTask = nil
        finishInitialProjection()
        acceptedReconciliationGeneration = nil
        projectedDigests.removeAll(keepingCapacity: false)
        projectedModels.removeAll(keepingCapacity: false)
        projectedAdoptionGenerations.removeAll(keepingCapacity: false)
        #if DEBUG
            projectionCheckpoint = nil
            catalogProjectionCheckpoint = nil
            if let stoppedRunID {
                projectionObservationSubject.send(.stopped(runID: stoppedRunID))
            }
        #endif
    }

    private func isCurrentRun(_ runID: UUID) -> Bool {
        subscriptionRunID == runID && !Task.isCancelled
            && workspaceManager?.isPreparingForWindowClose == false
    }

    /// Explicit Retry (or import-fence refresh): one owned task runs the authority's existing
    /// `reloadExternalChanges()` recovery, then the normal projection with its own one-refetch budget.
    /// Requests while it runs coalesce onto its ID. No polling, delay or automatic retry.
    func requestCatalogRefresh(isRetry: Bool) {
        guard let runID = subscriptionRunID, let manager = workspaceManager,
              !manager.isPreparingForWindowClose
        else { return }
        if let activeID = catalogRefreshID {
            if isRetry { manager.beginWorkspaceChooserRetry(activeID) }
            return
        }
        let refreshID = UUID()
        if isRetry, !manager.beginWorkspaceChooserRetry(refreshID) { return }
        let attempt = manager.beginDomainCatalogAttempt()
        catalogRefreshID = refreshID
        #if DEBUG
            let afterCatalogReload = afterCatalogReloadForTesting
        #endif
        catalogRefreshTask = Task { [weak self, client] in
            let snapshot = await client.reloadExternalChanges()
            #if DEBUG
                await afterCatalogReload?()
            #endif
            guard let self else { return }
            if isCurrentRun(runID) {
                await projectResolvingStaleness(snapshot, attempt: attempt, runID: runID)
            }
            if catalogRefreshID == refreshID {
                catalogRefreshID = nil
                catalogRefreshTask = nil
            }
            workspaceManager?.finishWorkspaceChooserRetry(refreshID)
        }
    }

    /// Admission joins the existing catalog owner before creating or re-submitting a provisional
    /// binding. Reading a newer revision alone never qualifies a local whole-document write.
    func refreshForAgentAdmission() async -> Bool {
        guard let runID = subscriptionRunID, isCurrentRun(runID) else { return false }
        requestCatalogRefresh(isRetry: false)
        guard let task = catalogRefreshTask else { return false }
        await task.value
        return isCurrentRun(runID)
    }

    /// Close/stop cancellation: never publishes an error. A task already inside runtime I/O may finish
    /// there; its result is discarded by the run/cancellation checks.
    func cancelCatalogRefresh() {
        catalogRefreshTask?.cancel()
        #if DEBUG
            if let catalogRefreshTask { retiredSubscriptionTasks.append(catalogRefreshTask) }
        #endif
        catalogRefreshTask = nil
        if let catalogRefreshID {
            workspaceManager?.finishWorkspaceChooserRetry(catalogRefreshID)
        }
        catalogRefreshID = nil
    }

    /// What an accepted manager operation established (recorded by DEBUG checkpoints).
    enum ProjectionApplication: Equatable {
        /// Accepted catalog reconciliation; the receipt carries kind and completeness.
        case catalog(DomainCatalogApplicationReceipt)
        /// One-record baseline refresh; never a catalog certification.
        case selfEchoBaseline
    }

    #if DEBUG
        /// Captured by each refresh before scheduling; never substitutes the authority result.
        var afterCatalogReloadForTesting: (@MainActor () async -> Void)?
        /// Holds the real preparation/apply boundary, never substitutes decoded models.
        var catalogPreparationDidFinishForTesting: (@MainActor (_ wasOnMainThread: Bool) async -> Void)?

        /// A completed manager application by one subscription incarnation.
        struct ProjectionCheckpoint: Equatable {
            typealias Application = ProjectionApplication

            let runID: UUID
            /// Monotonic across stop/start; zero means no application has completed.
            let generation: UInt64
            let publicationSequence: UInt64
            let application: Application

            var catalogReceipt: DomainCatalogApplicationReceipt? {
                if case let .catalog(receipt) = application { receipt } else { nil }
            }
        }

        struct ProjectionObservationState: Equatable {
            let runID: UUID?
            let generation: UInt64
            let checkpoint: ProjectionCheckpoint?
            /// Latest accepted catalog application in this run; a later self-echo does not hide it.
            let catalogCheckpoint: ProjectionCheckpoint?
        }

        enum ProjectionObservationEvent: Equatable {
            case applied(ProjectionCheckpoint)
            /// A resolved attempt the manager did not accept; caches and checkpoints did not advance.
            case rejected(runID: UUID, publicationSequence: UInt64, reason: DomainCatalogRejection)
            case stopped(runID: UUID)
        }

        private var projectionCheckpoint: ProjectionCheckpoint?
        private var catalogProjectionCheckpoint: ProjectionCheckpoint?
        private var projectionGeneration: UInt64 = 0
        private let projectionObservationSubject = PassthroughSubject<ProjectionObservationEvent, Never>()
        private var retiredSubscriptionTasks: [Task<Void, Never>] = []

        /// Cancellation alone does not join a suspended projection into a fixture-owned manager.
        /// Joins the current and every previously stopped subscription incarnation.
        func stopAndJoinForTesting() async {
            stop()
            let retired = retiredSubscriptionTasks
            retiredSubscriptionTasks.removeAll()
            for task in retired {
                await task.value
            }
        }

        func awaitCatalogRefreshForTesting() async {
            await catalogRefreshTask?.value
        }

        var hasActiveSubscriptionForTesting: Bool {
            subscriptionTask != nil
        }

        var projectionObservationStateForTesting: ProjectionObservationState {
            ProjectionObservationState(
                runID: subscriptionRunID,
                generation: projectionGeneration,
                checkpoint: projectionCheckpoint,
                catalogCheckpoint: catalogProjectionCheckpoint
            )
        }

        var projectionObservationPublisherForTesting: AnyPublisher<ProjectionObservationEvent, Never> {
            projectionObservationSubject.eraseToAnyPublisher()
        }

    #endif

    /// Records a completed manager application for the still-current incarnation (DEBUG only).
    private func didApplyProjection(
        runID: UUID?,
        publicationSequence: UInt64,
        application: @autoclosure () -> ProjectionApplication
    ) {
        #if DEBUG
            guard let runID, subscriptionRunID == runID, let manager = workspaceManager,
                  !manager.isPreparingForWindowClose
            else { return }
            projectionGeneration += 1
            let checkpoint = ProjectionCheckpoint(
                runID: runID,
                generation: projectionGeneration,
                publicationSequence: publicationSequence,
                application: application()
            )
            projectionCheckpoint = checkpoint
            if checkpoint.catalogReceipt != nil { catalogProjectionCheckpoint = checkpoint }
            projectionObservationSubject.send(.applied(checkpoint))
        #endif
    }

    /// Programmatic saved-workspace routes need local catalog membership. A point read of
    /// Default can finish window initialization while this first projection is still pending.
    func awaitInitialProjection() async {
        guard initialProjectionIsPending, !Task.isCancelled else { return }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard initialProjectionIsPending, !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                initialProjectionWaiters[waiterID] = continuation
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                self?.initialProjectionWaiters.removeValue(forKey: waiterID)?.resume()
            }
        }
    }

    private func finishInitialProjection() {
        initialProjectionIsPending = false
        initialChooserTask?.cancel()
        initialChooserTask = nil
        if workspaceManager?.initialChooser != nil { workspaceManager?.initialChooser = nil }
        let finishedWaiters = initialProjectionWaiters
        initialProjectionWaiters.removeAll()
        for waiter in finishedWaiters.values {
            waiter.resume()
        }
    }

    #if DEBUG
        var initialProjectionWaiterCountForTesting: Int {
            initialProjectionWaiters.count
        }
    #endif

    func start() {
        guard subscriptionTask == nil, let manager = workspaceManager, !manager.isPreparingForWindowClose else { return }
        let initialAttempt = manager.beginDomainCatalogAttempt()
        let runID = UUID()
        subscriptionRunID = runID
        initialProjectionIsPending = true
        if let catalogStore, case .loading = manager.workspaceChooserPresentation {
            initialChooserTask = Task { [weak self] in
                guard let entries = await catalogStore.initialChooserEntries(),
                      let self, isCurrentRun(runID), initialProjectionIsPending,
                      let manager = workspaceManager, case .loading = manager.workspaceChooserPresentation,
                      !manager.requiresFullCatalogReconciliation else { return }
                manager.initialChooser = .init(entries: entries) { [weak self] entry in
                    guard let self, isCurrentRun(runID) else { return nil }
                    await awaitInitialProjection()
                    guard isCurrentRun(runID), let manager = workspaceManager,
                          !manager.requiresFullCatalogReconciliation,
                          case let .ready(catalog, .current) = manager.workspaceChooserPresentation,
                          !catalog.unavailableDocuments.contains(entry.id),
                          let current = catalog.workspaces.first(where: { $0.id == entry.id }),
                          !current.isSystemWorkspace, !current.isHiddenInMenus,
                          current.repoPaths == entry.repoPaths, current.name == entry.name,
                          current.isTemporaryWorkspace == entry.isTemporaryWorkspace else { return nil }
                    return current
                }
            }
        }
        subscriptionTask = Task { [weak self, client] in
            let subscription = await client.store.subscribe()
            if let self {
                if isCurrentRun(runID) {
                    await projectInitial(subscription.snapshot, attempt: initialAttempt, runID: runID)
                }
                if subscriptionRunID == runID {
                    finishInitialProjection()
                }
            }
            for await event in subscription.events {
                guard !Task.isCancelled, let self, isCurrentRun(runID) else { return }
                await self.consume(event, runID: runID)
            }
            // The authority never finishes subscriber streams; intentional stop is cancellation. A
            // still-current end is reported as an ordinary refresh failure (explicit Retry still
            // reloads); no restart or repeated Default creation.
            guard let self, isCurrentRun(runID), let manager = workspaceManager else { return }
            manager.reportDomainCatalogFailure(
                .modelProjection("subscription_ended"), snapshot: nil, attempt: manager.beginDomainCatalogAttempt()
            )
        }
    }

    private func projectInitial(
        _ snapshot: DomainWorkspaceCatalogSnapshot,
        attempt: DomainCatalogAttempt,
        runID: UUID
    ) async {
        let projectionSpan = StartupPhaseLog.begin(.bridgeInitialProjection, window: client.windowID)
        defer { projectionSpan.end() }
        guard isCurrentRun(runID) else { return }
        await projectResolvingStaleness(snapshot, attempt: attempt, runID: runID)
    }

    private func consume(_ event: DomainWorkspaceEvent, runID: UUID) async {
        guard event.sequence > lastPublicationSequence, let manager = workspaceManager else { return }
        let attempt = manager.beginDomainCatalogAttempt()
        let gap = lastPublicationSequence != 0 && event.sequence != lastPublicationSequence &+ 1
        if !gap, await suppressSelfEcho(for: event, runID: runID) { return }
        guard isCurrentRun(runID) else { return }
        let snapshot = await client.snapshot()
        guard isCurrentRun(runID) else { return }
        await projectResolvingStaleness(snapshot, attempt: attempt, runID: runID)
    }

    /// A floor raised between read and apply (or a competing transaction) gets exactly one
    /// current-snapshot refetch per triggering operation; no loop, timer or delay.
    private func projectResolvingStaleness(
        _ snapshot: DomainWorkspaceCatalogSnapshot,
        attempt: DomainCatalogAttempt,
        runID: UUID
    ) async {
        /// A manager reconciliation can cover the data without crediting this bridge's waiter/cache.
        /// Give that handoff the same single refetch budget, never an invented checkpoint.
        func needsCurrentSnapshot(
            _ rejection: DomainCatalogRejection?, _ snapshot: DomainWorkspaceCatalogSnapshot
        ) -> Bool {
            guard let rejection, [.stalePublication, .staleCatalogRevision, .reentrant, .superseded].contains(rejection)
            else { return false }
            guard let manager = workspaceManager else { return false }
            return !manager.coversDomainCatalog(snapshot)
                || lastPublicationSequence < snapshot.publicationSequence
                || acceptedReconciliationGeneration != manager.domainCatalogReconciliationGeneration
        }
        var rejection = await project(snapshot, attempt: attempt, runID: runID)
        var resolved = snapshot
        if needsCurrentSnapshot(rejection, snapshot), let refetchAttempt = workspaceManager?.beginDomainCatalogAttempt() {
            let refetched = await client.snapshot()
            guard isCurrentRun(runID) else { return }
            rejection = await project(refetched, attempt: refetchAttempt, runID: runID, allowCoveredMetadata: true)
            resolved = refetched
            // A covering reconciliation can also win during the FINAL decode suspension.
            // Complete its metadata handoff synchronously; no third read/decode or retry budget.
            if rejection == .superseded,
               acceptCoveredCatalogMetadata(refetched, attempt: refetchAttempt, runID: runID)
            {
                rejection = nil
            }
            // Budget exhausted: a visible, retryable failure rather than permanent loading.
            if needsCurrentSnapshot(rejection, refetched), workspaceManager?.coversDomainCatalog(refetched) == false {
                workspaceManager?.reportDomainCatalogFailure(
                    .catalogChangedDuringRefresh, snapshot: refetched, attempt: refetchAttempt
                )
            }
        }
        if let rejection {
            didRejectProjection(runID: runID, publicationSequence: resolved.publicationSequence, reason: rejection)
        }
    }

    /// Only an already-accepted catalog with exact qualified document descendants can hand off.
    /// Preserve the suspended attempt's failure/authority witnesses: a newer report must not be
    /// cleared, and a covering reconciliation cannot bless stale point-observed health.
    private func acceptCoveredCatalogMetadata(
        _ snapshot: DomainWorkspaceCatalogSnapshot,
        attempt: DomainCatalogAttempt,
        runID: UUID
    ) -> Bool {
        guard isCurrentRun(runID), let manager = workspaceManager,
              manager.domainCatalogReconciliationGeneration > 0,
              !manager.requiresFullCatalogReconciliation,
              manager.coversDomainCatalog(snapshot),
              snapshot.workspaces.allSatisfy({ manager.qualifiedDomainWorkspaceDescendant($0) != nil })
        else { return false }
        let handoff = DomainCatalogAttempt(
            generation: manager.beginDomainCatalogAttempt().generation,
            failureWitness: attempt.failureWitness,
            projectionIssueWitness: attempt.projectionIssueWitness,
            authorityHealthGeneration: attempt.authorityHealthGeneration
        )
        guard case let .accepted(receipt) = manager.applyDomainWorkspaceCatalog(
            snapshot,
            projection: .metadata(baselineGeneration: manager.domainCatalogReconciliationGeneration),
            preferredActiveWorkspaceID: nil,
            rootMapPolicy: .snapshotMetadata,
            attempt: handoff
        ), isCurrentRun(runID) else { return false }
        let digests = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map {
            ($0.document.workspaceID, $0.document.contentDigest)
        })
        publishChangedMetadata(snapshot.workspaces)
        cacheAcceptedModels(snapshot.workspaces, availableModelIDs: Set(digests.keys))
        commitAccepted(receipt, digests: digests, runID: runID)
        return true
    }

    /// A proven own document submission or already-adopted document may refresh bookkeeping from
    /// one record. Window identity alone cannot prove that a later canonical document belongs to
    /// this event: another command may have committed before the point read resumes.
    private func suppressSelfEcho(for event: DomainWorkspaceEvent, runID: UUID?) async -> Bool {
        let ownerRunID = runID ?? subscriptionRunID
        let suppressibleKinds: Set<DomainWorkspaceEventKind> = [
            .workingStateCommitted, .savedDocumentCommitted, .operationDeduplicated
        ]
        guard case let .appPresentation(originWindowID) = event.origin,
              originWindowID == client.windowID,
              suppressibleKinds.contains(event.kind),
              let workspaceID = event.workspaceID,
              projectedModels[workspaceID] != nil,
              let baselineGeneration = acceptedReconciliationGeneration,
              let manager = workspaceManager,
              manager.admitsDomainSelfEcho(baselineGeneration: baselineGeneration)
        else { return false }
        let authorityHealthGeneration = manager.domainAuthorityHealthGeneration
        guard let workspace = await client.canonicalWorkspaceSnapshot(workspaceID),
              workspace.health.acceptsMutations
        else { return false }
        if let runID, !isCurrentRun(runID) { return false }
        // Only an accepted one-record baseline may advance caches; otherwise take the full path.
        guard workspaceManager?.acceptDomainAuthoritySelfEchoBaseline(
            workspaceID: workspaceID,
            revisions: workspace.revisions,
            digest: workspace.document.contentDigest,
            health: workspace.health,
            catalogRevision: event.catalogRevision,
            publicationSequence: event.sequence,
            baselineGeneration: baselineGeneration,
            authorityHealthGeneration: authorityHealthGeneration,
            operationID: event.operationID,
            eventRevisions: event.revisions
        ) == true else { return false }
        guard subscriptionRunID == ownerRunID, !Task.isCancelled,
              !manager.isPreparingForWindowClose,
              let generation = manager.adoptedFullDocumentGeneration(
                  workspaceID: workspaceID, contentDigest: workspace.document.contentDigest
              ),
              let model = manager.workspace(withID: workspaceID)
        else { return false }
        // Manager acceptance proves this canonical document belongs to the local edit lineage.
        // Preserve a newer local edit without treating an unrelated newer canonical snapshot as
        // its write baseline. Cached overlays remain subject to the same per-record witness.
        publishChangedMetadata([workspace])
        projectedModels[workspaceID] = model
        projectedDigests[workspaceID] = workspace.document.contentDigest
        projectedAdoptionGenerations[workspaceID] = generation
        lastPublicationSequence = event.sequence
        didApplyProjection(runID: runID, publicationSequence: event.sequence, application: .selfEchoBaseline)
        return true
    }

    /// Applies one complete snapshot through the manager's accepted-catalog boundary. Candidate
    /// caches are committed only for an accepted reconciliation receipt (complete or incomplete), so
    /// the caches always describe reconciled manager state; chooser completeness is the manager's.
    private func project(
        _ snapshot: DomainWorkspaceCatalogSnapshot,
        attempt: DomainCatalogAttempt,
        runID: UUID,
        allowCoveredMetadata: Bool = false
    ) async -> DomainCatalogRejection? {
        guard isCurrentRun(runID), let manager = workspaceManager else { return nil }
        if let rejection = manager.catalogReadRejection(snapshot, attempt: attempt) { return rejection }
        guard snapshot.isBootstrapped else {
            manager.reportDomainCatalogFailure(.notBootstrapped, snapshot: snapshot, attempt: attempt)
            return .invalidCatalog("not_bootstrapped")
        }
        guard snapshot.publicationSequence >= lastPublicationSequence else { return .stalePublication }
        let records = snapshot.workspaces
        guard Set(records.map(\.document.workspaceID)).count == records.count else {
            manager.reportDomainCatalogFailure(
                .modelProjection("duplicate_record_id"), error: DomainProjectionError.duplicateRecords,
                snapshot: snapshot, attempt: attempt
            )
            return .invalidCatalog("duplicate_record_id")
        }
        let nextDigests = Dictionary(uniqueKeysWithValues: records.map {
            ($0.document.workspaceID, $0.document.contentDigest)
        })
        let baselineGeneration = acceptedReconciliationGeneration
            .flatMap { $0 == manager.domainCatalogReconciliationGeneration ? $0 : nil }
        var cacheIsTrusted = baselineGeneration != nil && !manager.requiresFullCatalogReconciliation
        let cachedMetadataIsQualified = baselineGeneration != nil
            && Set(projectedModels.keys) == Set(nextDigests.keys) && projectedDigests == nextDigests
            && records.allSatisfy { record in
                guard let generation = manager.adoptedFullDocumentGeneration(
                    workspaceID: record.document.workspaceID, contentDigest: record.document.contentDigest
                ) else { return false }
                return projectedAdoptionGenerations[record.document.workspaceID] == generation
            }
        // A real full reconciliation may have won while our CPU preparation was suspended.
        // Its qualified descendants already contain these exact canonical documents. Adopt that
        // owner's metadata baseline instead of decoding/adopting them again or stranding waiters.
        let coveredMetadataIsQualified = allowCoveredMetadata && baselineGeneration == nil
            && manager.domainCatalogReconciliationGeneration > 0
            && !manager.requiresFullCatalogReconciliation
            && manager.coversDomainCatalog(snapshot)
            && records.allSatisfy { record in
                manager.qualifiedDomainWorkspaceDescendant(record) != nil
            }
        let metadataGeneration = cachedMetadataIsQualified ? baselineGeneration
            : (coveredMetadataIsQualified ? manager.domainCatalogReconciliationGeneration : nil)
        if let metadataGeneration {
            switch manager.applyDomainWorkspaceCatalog(
                snapshot,
                projection: .metadata(baselineGeneration: metadataGeneration),
                preferredActiveWorkspaceID: nil,
                rootMapPolicy: .snapshotMetadata,
                attempt: attempt
            ) {
            case let .accepted(receipt):
                guard isCurrentRun(runID) else { return nil }
                if coveredMetadataIsQualified {
                    publishChangedMetadata(records)
                    cacheAcceptedModels(records, availableModelIDs: Set(nextDigests.keys))
                }
                commitAccepted(receipt, digests: nextDigests, runID: runID)
                return nil
            case .rejected(.fullProjectionRequired):
                cacheIsTrusted = false
            case let .rejected(reason):
                return reason
            }
        }

        // Canonical bytes belong to this immutable snapshot, not to the manager's local-edit
        // witness. Keep completed decodes when startup adoption or an edit invalidates a reuse
        // plan, then qualify the remaining cached rows again after every suspension. Every
        // nonterminal pass prepares at least one previously unprepared record, so local churn
        // cannot exhaust the authority refetch budget or cause an unbounded retry loop.
        var preparedIDs: Set<UUID> = []
        var reusableIDs: Set<UUID> = []
        var failedIDs: Set<UUID> = []
        var nextModels: [UUID: WorkspaceModel] = [:]
        #if DEBUG
            var usedSharedDecodeCache = false
            var didInvokePreparationHook = false
        #endif
        while true {
            guard isCurrentRun(runID) else { return .cancelled }
            if let rejection = manager.catalogReadRejection(snapshot, attempt: attempt) {
                return rejection
            }
            // Point outcomes can advance working/saved revisions without changing catalog
            // revision. That is real authority supersession, unlike a local edit or adoption
            // of this same snapshot, and still needs the existing bounded refetch.
            let preparationWitness = manager.catalogPreparationWitness
            if records.contains(where: { record in
                guard let current = preparationWitness.revisions[record.document.workspaceID] else { return false }
                return record.revisions.workingRevision < current.workingRevision
                    || record.revisions.savedRevision < current.savedRevision
            }) {
                return .superseded
            }
            let canReuseCachedModels = cacheIsTrusted
                && baselineGeneration == manager.domainCatalogReconciliationGeneration
                && !manager.requiresFullCatalogReconciliation
            reusableIDs.removeAll(keepingCapacity: true)
            var recordsToDecode: [DomainWorkspaceSnapshot] = []
            for record in records where !preparedIDs.contains(record.document.workspaceID) {
                let workspaceID = record.document.workspaceID
                if canReuseCachedModels, projectedDigests[workspaceID] == record.document.contentDigest,
                   let generation = manager.adoptedFullDocumentGeneration(workspaceID: workspaceID, contentDigest: record.document.contentDigest),
                   projectedAdoptionGenerations[workspaceID] == generation,
                   projectedModels[workspaceID] != nil,
                   manager.qualifiedDomainWorkspaceDescendant(record) != nil
                {
                    reusableIDs.insert(workspaceID)
                } else {
                    preparedIDs.insert(workspaceID)
                    do {
                        try manager.checkDomainWorkspaceCatalogRecordDecoding(record)
                        if !manager.requiresFullCatalogReconciliation,
                           let shared = catalogStore?.cachedDecodedModel(
                               workspaceID: workspaceID,
                               contentDigest: record.document.contentDigest,
                               fileURL: record.document.fileURL
                           )
                        {
                            nextModels[workspaceID] = shared
                            #if DEBUG
                                usedSharedDecodeCache = true
                            #endif
                        } else {
                            recordsToDecode.append(record)
                        }
                    } catch {
                        failedIDs.insert(workspaceID)
                    }
                }
            }
            if recordsToDecode.isEmpty {
                #if DEBUG
                    if usedSharedDecodeCache, !didInvokePreparationHook, let hook = catalogPreparationDidFinishForTesting {
                        didInvokePreparationHook = true
                        await hook(false)
                        guard isCurrentRun(runID) else { return .cancelled }
                        if let rejection = manager.catalogReadRejection(snapshot, attempt: attempt) {
                            return rejection
                        }
                    }
                #endif
                break
            }
            do {
                let prepared = try await WorkspaceFileDecodeCache.shared.documentPreparation.decode(recordsToDecode)
                #if DEBUG
                    didInvokePreparationHook = true
                    await catalogPreparationDidFinishForTesting?(prepared.wasOnMainThread)
                #endif
                guard isCurrentRun(runID) else { return .cancelled }
                if let rejection = manager.catalogReadRejection(snapshot, attempt: attempt) {
                    return rejection
                }
                #if DEBUG
                    if manager.catalogPreparationWitness != preparationWitness {
                        AgentModePerfDiagnostics.increment("workspace.prepare.projectionReplanned")
                    }
                #endif
                catalogStore?.storeDecodedModels(prepared, for: recordsToDecode)
                nextModels.merge(prepared.models) { _, prepared in prepared }
                failedIDs.formUnion(prepared.failedIDs)
            } catch {
                return .cancelled
            }
        }
        // All local descendants are read after the final await. A failed canonical decode is
        // never rescued by a local row, and no cached overlay survives a changed lineage or fence.
        for record in records where nextModels[record.document.workspaceID] != nil {
            if let descendant = manager.qualifiedDomainWorkspaceDescendant(record) {
                nextModels[record.document.workspaceID] = descendant
            }
        }
        for workspaceID in reusableIDs {
            nextModels[workspaceID] = manager.workspace(withID: workspaceID)
        }
        // Presentation-only availability, never a write to authoritative membership. The existing
        // incomplete-catalog warning carries the failed IDs and keeps valid rows usable. The manager
        // retains last-known models for unavailable members; do not cache failed decodes here,
        // otherwise an unchanged failed digest could incorrectly take the metadata fast path.
        let available = DomainWorkspaceCatalogSnapshot(
            runtimeIdentity: snapshot.runtimeIdentity, isBootstrapped: snapshot.isBootstrapped,
            publicationSequence: snapshot.publicationSequence, catalogRevision: snapshot.catalogRevision,
            health: snapshot.health, workspaces: records.filter { !failedIDs.contains($0.document.workspaceID) },
            unavailableWorkspaceIDs: snapshot.unavailableWorkspaceIDs.union(failedIDs)
        )
        let result = manager.applyDomainWorkspaceCatalog(
            available,
            projection: .full(records.compactMap { nextModels[$0.document.workspaceID] }),
            preferredActiveWorkspaceID: manager.activeWorkspaceID,
            rootMapPolicy: .snapshotMetadata,
            attempt: attempt
        )
        guard case let .accepted(receipt) = result else { return result.rejection }
        guard isCurrentRun(runID) else { return nil }
        publishChangedMetadata(available.workspaces)
        // Accepted chooser publication can synchronously adopt another model for the same digest.
        // Read each model and its witness together after those callbacks; never stamp an older
        // pre-application overlay with a newly observed owner generation.
        cacheAcceptedModels(records, availableModelIDs: Set(nextModels.keys))
        commitAccepted(receipt, digests: nextDigests, runID: runID)
        return nil
    }

    private func publishChangedMetadata(_ records: [DomainWorkspaceSnapshot]) {
        let changed = records.filter { projectedDigests[$0.document.workspaceID] != $0.document.contentDigest }
        if !changed.isEmpty { publishAcceptedMetadata(changed) }
    }

    private func cacheAcceptedModels(_ records: [DomainWorkspaceSnapshot], availableModelIDs: Set<UUID>) {
        guard let manager = workspaceManager else { return }
        var acceptedModels: [UUID: WorkspaceModel] = [:]
        var acceptedGenerations: [UUID: UInt64] = [:]
        for record in records {
            let workspaceID = record.document.workspaceID
            guard availableModelIDs.contains(workspaceID),
                  let generation = manager.adoptedFullDocumentGeneration(workspaceID: workspaceID, contentDigest: record.document.contentDigest),
                  let model = manager.workspace(withID: workspaceID)
            else { continue }
            acceptedModels[workspaceID] = model
            acceptedGenerations[workspaceID] = generation
        }
        projectedModels = acceptedModels
        projectedAdoptionGenerations = acceptedGenerations
    }

    private func commitAccepted(
        _ receipt: DomainCatalogApplicationReceipt,
        digests: [UUID: String],
        runID: UUID
    ) {
        guard isCurrentRun(runID) else { return }
        projectedDigests = digests
        lastPublicationSequence = receipt.publicationSequence
        acceptedReconciliationGeneration = receipt.reconciliationGeneration
        didApplyProjection(runID: runID, publicationSequence: receipt.publicationSequence, application: .catalog(receipt))
    }

    /// Records a resolved attempt the manager did not accept (DEBUG only); nothing advanced.
    private func didRejectProjection(runID: UUID, publicationSequence: UInt64, reason: DomainCatalogRejection) {
        #if DEBUG
            guard subscriptionRunID == runID else { return }
            projectionObservationSubject.send(.rejected(
                runID: runID, publicationSequence: publicationSequence, reason: reason
            ))
        #endif
    }
}

private enum DomainProjectionError: LocalizedError {
    case duplicateRecords

    var errorDescription: String? {
        "Runtime workspace projection contained duplicate records; the previous accepted catalog was retained."
    }
}
