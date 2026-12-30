import Foundation
import os
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// Keep domain diagnostics (which may contain file paths) out of composer notices.
enum FirstSendWorkspaceFailure: LocalizedError, Equatable {
    case busy, readOnly, externalConflict, saveFailed

    static func checkHealth(_ health: DomainAuthorityHealth) throws {
        switch health {
        case .externalConflict: throw externalConflict
        case .degradedReadOnly: throw readOnly
        case .writable, .removed: break // Opening availability handles a missing document.
        }
    }

    static func checkPublication(_ outcome: DomainCommandOutcome) throws {
        switch outcome.errorCode {
        case .lockTimedOut: throw busy
        case .workspaceReadOnlyDegraded, .runtimeReadOnlyDegraded: throw readOnly
        case .workspaceExternalConflict: throw externalConflict
        case .persistenceFailure: throw saveFailed
        case .recoveryBackupRequired:
            throw WorkspaceRecoveryBackupBlockedError(
                reason: outcome.diagnostic ?? DomainCommandErrorCode.recoveryBackupRequired.rawValue
            )
        default: break // The host owns revision conflicts and cancellation.
        }
    }

    var errorDescription: String? {
        switch self {
        case .busy:
            "The workspace is busy. Your draft was kept. Try sending again in a moment."
        case .readOnly:
            "This workspace is read-only. Resolve the workspace warning before sending again."
        case .externalConflict:
            "The workspace changed on disk. Resolve the conflicting changes before sending again."
        case .saveFailed:
            "Couldn’t save this chat. Check the workspace folder’s permissions and available disk space."
        }
    }
}

/// Retains file roots for execution against the existing domain authority. The lease
/// proves readable resources, not an Agent writer or permission to mutate a workspace.
@MainActor
struct AgentHostWorkspaceResources {
    enum Failure: LocalizedError {
        case authorityUnavailable, contextUnavailable, rootsChanged, contextChanged
        case workspaceFilesUnavailable

        var errorDescription: String? {
            if case .workspaceFilesUnavailable = self { return "Reconnect the workspace folders before using project files or a worktree." }
            return nil
        }
    }

    enum SnapshotAuthority {
        case canonical
        case readOverlay
    }

    let files: WorkspaceFileContextStore
    let contexts: DomainContextStore?
    private(set) var runtimeAttachment: RuntimeAttachment?

    @MainActor
    final class RuntimeAttachment {
        let registry: WorkspaceRuntimeRegistry
        let lease: WorkspaceRuntimeLease
        private nonisolated let releasedLock = OSAllocatedUnfairLock(initialState: false)

        init(registry: WorkspaceRuntimeRegistry, lease: WorkspaceRuntimeLease) {
            self.registry = registry
            self.lease = lease
        }

        deinit {
            let shouldRelease = releasedLock.withLock { released in
                guard !released else { return false }
                released = true
                return true
            }
            if shouldRelease {
                let registry = registry
                let viewportID = lease.viewportID
                Task { _ = await registry.release(viewportID: viewportID) }
            }
        }

        func release() async {
            let shouldRelease = releasedLock.withLock { released in
                guard !released else { return false }
                released = true
                return true
            }
            guard shouldRelease else { return }
            _ = await registry.release(viewportID: lease.viewportID)
        }
    }

    static func attach(
        workspaceID: UUID, rootPaths: [String], registry: WorkspaceRuntimeRegistry, contexts: DomainContextStore?
    ) async -> Self {
        let lease = await registry.acquire(workspaceID: workspaceID, viewportID: .agentHost(UUID()), rootPaths: rootPaths)
        var resources = Self(files: lease.runtime.fileContextStore, contexts: contexts)
        resources.runtimeAttachment = RuntimeAttachment(registry: registry, lease: lease)
        return resources
    }

    func releaseRuntimeAttachment() async {
        await runtimeAttachment?.release()
    }

    #if DEBUG
        /// Deterministic suspension point right after root retention, before post-retention validation.
        var test_afterRetainRootsBeforeRecheck: (@MainActor () async -> Void)?
    #endif

    func withContexts(_ contexts: DomainContextStore?) -> AgentHostWorkspaceResources {
        var copy = AgentHostWorkspaceResources(files: files, contexts: contexts)
        copy.runtimeAttachment = runtimeAttachment
        #if DEBUG
            copy.test_afterRetainRootsBeforeRecheck = test_afterRetainRootsBeforeRecheck
        #endif
        return copy
    }

    func workspaceSnapshot(
        for workspaceID: UUID,
        authority: SnapshotAuthority
    ) async -> DomainWorkspaceSnapshot? {
        switch authority {
        case .canonical:
            await contexts?.canonicalWorkspaceSnapshot(workspaceID)
        case .readOverlay:
            await contexts?.workspaceSnapshot(workspaceID)
        }
    }

    /// Visible chats need a canonical workspace document even when its project files
    /// are unavailable. Root loading grants a separate capability for this host.
    func prepareVisibleWorkspace(
        _ original: DomainWorkspaceSnapshot,
        fileSystemSettings: FileSystemSettingsSnapshot,
        isCurrent: () -> Bool
    ) async throws -> Lease {
        try await WorkspaceOpeningAvailability.requireAvailable(original)
        guard isCurrent() else { throw Failure.authorityUnavailable }
        var pendingRetentions: [WorkspaceFileContextStore.RootRetention] = []
        let result: Result<Lease, Error>
        do {
            result = try await .success(prepareVisibleWorkspaceLease(
                original, fileSystemSettings: fileSystemSettings, isCurrent: isCurrent,
                pendingRetentions: &pendingRetentions
            ))
        } catch {
            result = .failure(error)
        }
        // The completed lease retains the exact roots. A cancelled candidate can
        // release its temporary holds without pruning roots needed by another owner.
        for retention in pendingRetentions {
            await files.releaseRootRetention(retention)
        }
        return try result.get()
    }

    private func prepareVisibleWorkspaceLease(
        _ original: DomainWorkspaceSnapshot,
        fileSystemSettings: FileSystemSettingsSnapshot,
        isCurrent: () -> Bool,
        pendingRetentions: inout [WorkspaceFileContextStore.RootRetention]
    ) async throws -> Lease {
        let paths = original.document.metadata.canonicalLoadableRepoPaths
        let rootIDs: [UUID]
        let access: AgentWorkspaceFileAccess
        do {
            var loaded: [UUID] = []
            if !paths.isEmpty {
                let probe = WorkspaceRootDirectoryProbe()
                guard try await probe.run(paths: paths, attemptID: UUID(), checkpoint: nil) == nil else {
                    throw Failure.workspaceFilesUnavailable
                }
            }
            for path in paths {
                try Task.checkCancellation()
                guard isCurrent() else { throw CancellationError() }
                let retained = try await files.loadOrJoinAndRetainPrimaryRoot(
                    path: path, fileSystemSettings: fileSystemSettings
                )
                loaded.append(retained.root.id)
                pendingRetentions.append(retained.retention)
            }
            rootIDs = loaded
            access = .workspace
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            guard isCurrent() else { throw Failure.authorityUnavailable }
            rootIDs = []
            access = try .conversationOnly(in: FileManager.default.temporaryDirectory)
        }
        do {
            return try await acquire(
                workspaceID: original.document.workspaceID, rootIDs: rootIDs, authority: .canonical,
                fileAccess: access, lineageScope: .workspacePlacement, admits: {
                    $0.isInSameWorkspacePlacementLineage(as: original)
                }
            )
        } catch {
            access.release()
            throw error
        }
    }

    /// Roots must already have been loaded through this store's ordinary bounded load API and
    /// cover the canonical workspace paths. An actually empty workspace needs no root retention.
    /// This retains resources and a read receipt, NOT writer, mutation, consent or run admission.
    func acquire(
        context identity: DomainContextIdentity,
        rootIDs: [UUID],
        authority: SnapshotAuthority = .readOverlay
    ) async throws -> Lease {
        try await acquire(
            workspaceID: identity.workspaceID, rootIDs: rootIDs, authority: authority
        ) { snapshot in
            snapshot.contexts.contains { $0.metadata.identity == identity && $0.health != .removed }
        }
    }

    /// Saved starts prove a carrier in the canonical document, including stashed tabs which
    /// intentionally are not selectable domain contexts.
    func acquire(
        workspaceID: UUID,
        rootIDs: [UUID],
        authority: SnapshotAuthority = .canonical,
        lineageScope: Lease.LineageScope = .workspace,
        matchesSnapshot: ((DomainWorkspaceSnapshot, DomainWorkspaceSnapshot) -> Bool)? = nil,
        admits: (DomainWorkspaceSnapshot) -> Bool
    ) async throws -> Lease {
        try await acquire(
            workspaceID: workspaceID, rootIDs: rootIDs, authority: authority,
            fileAccess: .workspace, lineageScope: lineageScope, matchesSnapshot: matchesSnapshot, admits: admits
        )
    }

    private func acquire(
        workspaceID: UUID, rootIDs: [UUID], authority: SnapshotAuthority,
        fileAccess: AgentWorkspaceFileAccess,
        lineageScope: Lease.LineageScope = .workspace,
        matchesSnapshot: ((DomainWorkspaceSnapshot, DomainWorkspaceSnapshot) -> Bool)? = nil,
        admits: (DomainWorkspaceSnapshot) -> Bool
    ) async throws -> Lease {
        try Task.checkCancellation()
        guard contexts != nil else { throw Failure.authorityUnavailable }
        guard let snapshot = await workspaceSnapshot(for: workspaceID, authority: authority),
              snapshot.health != .removed, admits(snapshot)
        else { throw Failure.contextUnavailable }
        let paths = snapshot.document.metadata.canonicalLoadableRepoPathSet
        let requestedRoots: [WorkspaceRootRef]
        let retention: WorkspaceFileContextStore.RootRetention?
        if fileAccess.permitsWorkspaceFiles {
            let requestedIDs = Set(rootIDs)
            requestedRoots = await files.rootRefs().filter { requestedIDs.contains($0.id) }
            guard requestedRoots.count == requestedIDs.count,
                  Set(requestedRoots.compactMap { StandardizedPath.canonicalWorkspaceRootPath($0.fullPath) }) == paths
            else { throw Failure.rootsChanged }
            try Task.checkCancellation()
            retention = try await files.retainRoots(ids: rootIDs)
        } else {
            requestedRoots = []
            retention = nil
        }
        do {
            #if DEBUG
                await test_afterRetainRootsBeforeRecheck?()
            #endif
            try Task.checkCancellation()
            guard let after = await workspaceSnapshot(for: workspaceID, authority: authority),
                  after.health != .removed,
                  lineageScope.matches(after, baseline: snapshot), admits(after),
                  matchesSnapshot?(snapshot, after) ?? true
            else { throw Failure.contextChanged }
            guard after.document.metadata.canonicalLoadableRepoPathSet == paths else { throw Failure.rootsChanged }
            if let retention, await !files.isRootRetentionCurrent(retention) { throw Failure.rootsChanged }
            try Task.checkCancellation()
            return Lease(
                resources: self, snapshot: after, snapshotAuthority: authority,
                lineageScope: lineageScope, roots: requestedRoots, retention: retention, fileAccess: fileAccess
            )
        } catch {
            if let retention { await files.releaseRootRetention(retention) }
            throw error
        }
    }

    @MainActor
    final class Lease {
        enum LineageScope: Equatable {
            case workspace
            case workspacePlacement
            case context(UUID)

            func matches(_ current: DomainWorkspaceSnapshot, baseline: DomainWorkspaceSnapshot) -> Bool {
                switch self {
                case .workspace:
                    current.isInSameExecutionLineage(as: baseline)
                case .workspacePlacement:
                    current.isInSameWorkspacePlacementLineage(as: baseline)
                case let .context(contextID):
                    current.isInSameContextExecutionLineage(as: baseline, contextID: contextID)
                }
            }
        }

        let resources: AgentHostWorkspaceResources
        let snapshot: DomainWorkspaceSnapshot
        let snapshotAuthority: SnapshotAuthority
        let lineageScope: LineageScope
        let roots: [WorkspaceRootRef]
        let fileAccess: AgentWorkspaceFileAccess
        private let retention: WorkspaceFileContextStore.RootRetention?
        private let rootOwner: Lease?
        private(set) var isReleased = false
        private var executionFence: DomainWorkspaceExecutionFence?
        private var isInvalidated = false

        fileprivate init(
            resources: AgentHostWorkspaceResources,
            snapshot: DomainWorkspaceSnapshot,
            snapshotAuthority: SnapshotAuthority,
            lineageScope: LineageScope = .workspace,
            roots: [WorkspaceRootRef],
            retention: WorkspaceFileContextStore.RootRetention?,
            fileAccess: AgentWorkspaceFileAccess,
            rootOwner: Lease? = nil
        ) {
            self.resources = resources
            self.snapshot = snapshot
            self.snapshotAuthority = snapshotAuthority
            self.lineageScope = lineageScope
            self.roots = roots
            self.retention = retention
            self.fileAccess = fileAccess
            self.rootOwner = rootOwner
        }

        /// Root lifetime revocation is independently readable after any actor hop. Context
        /// document currency remains the domain authority's async check, never a local mirror.
        var rootsAreCurrent: Bool {
            !isReleased && (retention?.rootLifetimesAreCurrent ?? true) && (rootOwner?.rootsAreCurrent ?? true)
        }

        /// Startup leases alone carry a revocable canonical proof. It survives
        /// unrelated edits and can be checked after provider proof without a hop.
        var executionIsCurrent: Bool {
            !isInvalidated && rootsAreCurrent && executionFence?.isCurrent != false
        }

        func captureExecutionFence(contextID: UUID?) async -> Bool {
            guard snapshotAuthority == .canonical, executionFence == nil, executionIsCurrent,
                  let fence = await resources.contexts?.executionFence(matching: snapshot, contextID: contextID),
                  await retainedRootsAreCurrent(), executionFence == nil, fence.isCurrent, executionIsCurrent
            else { return false }
            executionFence = fence
            return true
        }

        var projectPaths: [String] {
            fileAccess.permitsWorkspaceFiles ? snapshot.document.metadata.canonicalLoadableRepoPaths : []
        }

        func executionDirectory(for bindings: [RepoPromptDomainRuntime.AgentSessionWorktreeBinding]) throws -> String? {
            guard fileAccess.permitsWorkspaceFiles || bindings.isEmpty else { throw Failure.workspaceFilesUnavailable }
            return fileAccess.workingDirectory(primaryWorkspacePath: projectPaths.first)
        }

        /// The same retained roots can outlive a presentation/document revision. Mutation
        /// callers must prove their canonical carrier separately, never reacquire replacement roots.
        func retainedRootsAreCurrent() async -> Bool {
            guard rootsAreCurrent else { return false }
            if let retention, await !resources.files.isRootRetentionCurrent(retention) { return false }
            return rootsAreCurrent
        }

        func lookupContext(for source: AgentWorkspaceLookupContextSource) async throws -> WorkspaceLookupContext {
            guard fileAccess.permitsWorkspaceFiles else { throw Failure.workspaceFilesUnavailable }
            guard await retainedRootsAreCurrent() else { throw Failure.rootsChanged }
            let lookup = try await AgentWorkspaceLookupContextResolver.requiredLookupContext(
                source: source, visibleRoots: roots, store: resources.files, usesRetainedRoots: true
            )
            guard await retainedRootsAreCurrent() else { throw Failure.rootsChanged }
            return lookup
        }

        func isCurrent(requiresExactSnapshot: Bool = false) async -> Bool {
            await validateCurrent(lineageScope: lineageScope, requiresExactSnapshot: requiresExactSnapshot)
        }

        func isCurrent(forContext contextID: UUID, requiresExactSnapshot: Bool = false) async -> Bool {
            await validateCurrent(lineageScope: .context(contextID), requiresExactSnapshot: requiresExactSnapshot)
        }

        private func validateCurrent(
            lineageScope: LineageScope,
            requiresExactSnapshot: Bool
        ) async -> Bool {
            guard !isInvalidated, rootsAreCurrent,
                  let current = await resources.workspaceSnapshot(
                      for: snapshot.document.workspaceID, authority: snapshotAuthority
                  ),
                  lineageScope.matches(current, baseline: snapshot),
                  !requiresExactSnapshot || current == snapshot
            else {
                isInvalidated = true
                return false
            }
            let rootsValid = await retainedRootsAreCurrent()
            if !rootsValid {
                isInvalidated = true
            }
            return rootsValid && !isInvalidated
        }

        /// A request captures fresh canonical bytes while borrowing this activation's existing
        /// root retention. Context edits do not allocate another root lease or update old receipts.
        func capture(context: DomainContextIdentity) async throws -> Lease {
            try await capture(workspaceID: context.workspaceID) { current in
                current.contexts.contains { $0.metadata.identity == context && $0.health != .removed }
            }
        }

        func capture(
            workspaceID: UUID,
            authority: SnapshotAuthority? = nil,
            lineageScope: LineageScope = .workspace,
            matchesSnapshot: ((DomainWorkspaceSnapshot, DomainWorkspaceSnapshot) -> Bool)? = nil,
            admits: (DomainWorkspaceSnapshot) -> Bool
        ) async throws -> Lease {
            let effectiveAuthority = authority ?? snapshotAuthority
            try Task.checkCancellation()
            guard rootsAreCurrent, workspaceID == snapshot.document.workspaceID,
                  let current = await resources.workspaceSnapshot(for: workspaceID, authority: effectiveAuthority),
                  current.health != .removed, admits(current)
            else { throw Failure.contextUnavailable }
            let declaredPaths = snapshot.document.metadata.canonicalLoadableRepoPathSet
            guard current.document.metadata.canonicalLoadableRepoPathSet == declaredPaths,
                  await retainedRootsAreCurrent()
            else { throw Failure.rootsChanged }
            guard let after = await resources.workspaceSnapshot(for: workspaceID, authority: effectiveAuthority),
                  after.health != .removed,
                  lineageScope.matches(after, baseline: current), admits(after),
                  matchesSnapshot?(current, after) ?? true
            else { throw Failure.contextChanged }
            guard after.document.metadata.canonicalLoadableRepoPathSet == declaredPaths else {
                throw Failure.rootsChanged
            }
            try Task.checkCancellation()
            guard rootsAreCurrent else { throw Failure.rootsChanged }
            return Lease(
                resources: resources, snapshot: after, snapshotAuthority: effectiveAuthority,
                lineageScope: lineageScope, roots: roots, retention: retention, fileAccess: fileAccess,
                rootOwner: rootOwner ?? self
            )
        }

        func release() async {
            guard !isReleased else { return }
            isReleased = true
            guard rootOwner == nil else { return }
            if let retention { await resources.files.releaseRootRetention(retention) }
            fileAccess.release()
        }
    }
}

extension DomainWorkspaceSnapshot {
    /// Returns true when `self` belongs to the same unbroken presentation-only lineage as `baseline`:
    /// same workspace identity/file/roots/health/contexts, monotonic working revision, and identical
    /// store-maintained `executionRevision` and `executionContentDigest`. Any intermediate
    /// execution-relevant edit—even one later reverted to matching bytes—advances `executionRevision`
    /// permanently and fails closed here.
    func isInSameExecutionLineage(as baseline: DomainWorkspaceSnapshot) -> Bool {
        guard health != .removed, baseline.health != .removed, health == baseline.health,
              document.workspaceID == baseline.document.workspaceID,
              document.fileURL == baseline.document.fileURL,
              document.metadata.repoPaths == baseline.document.metadata.repoPaths,
              revisions.workingRevision >= baseline.revisions.workingRevision,
              executionRevision == baseline.executionRevision,
              contexts.count == baseline.contexts.count
        else { return false }
        for (lhs, rhs) in zip(contexts, baseline.contexts) {
            guard lhs.metadata.identity == rhs.metadata.identity,
                  lhs.health != .removed, rhs.health != .removed,
                  lhs.health == rhs.health
            else { return false }
        }
        return document.hasSameExecutionContent(as: baseline.document)
    }
}
