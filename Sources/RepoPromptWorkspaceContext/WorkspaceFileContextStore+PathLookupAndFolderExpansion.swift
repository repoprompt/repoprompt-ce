import CoreServices
import Dispatch
import Foundation
import RepoPromptCodeMapCore
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceCore
#if DEBUG
    import CryptoKit
#endif

extension WorkspaceFileContextStore {
    package func lookupPath(
        _ userPath: String,
        profile: PathLocateProfile = .uiAssisted,
        rootScope: WorkspaceLookupRootScope = .allLoaded
    ) async -> WorkspacePathLookupResult? {
        let request = WorkspacePathLookupRequest(userPath: userPath, profile: profile, rootScope: rootScope)
        return await lookupPath(request)
    }

    package func lookupPath(_ request: WorkspacePathLookupRequest) async -> WorkspacePathLookupResult? {
        let normalizedPath = normalizeUserInputPath(request.userPath)
        guard !normalizedPath.isEmpty else { return nil }

        let selectedFileFullPaths = request.selectedFileFullPaths
        let staticData = buildStaticSnapshot(scope: request.rootScope)
        guard let match = await pathMatchWorker.locate(
            userPath: normalizedPath,
            profile: request.profile,
            staticData: staticData,
            selectedFileFullPaths: selectedFileFullPaths,
            selectionSig: selectionSignature(for: selectedFileFullPaths)
        ) else { return nil }
        return lookupResult(input: request.userPath, match: match)
    }

    package func lookupPath(
        _ request: WorkspacePathLookupRequest,
        rootRefs: [WorkspaceRootRef]
    ) async -> WorkspacePathLookupResult? {
        let normalizedPath = normalizeUserInputPath(request.userPath)
        guard !normalizedPath.isEmpty else { return nil }

        let selectedFileFullPaths = request.selectedFileFullPaths
        let staticData = buildStaticSnapshot(scope: request.rootScope, rootRefs: rootRefs)
        guard let match = await pathMatchWorker.locate(
            userPath: normalizedPath,
            profile: request.profile,
            staticData: staticData,
            selectedFileFullPaths: selectedFileFullPaths,
            selectionSig: selectionSignature(for: selectedFileFullPaths)
        ) else { return nil }
        return lookupResult(input: request.userPath, match: match)
    }

    package func lookupPaths(_ requests: [WorkspacePathLookupRequest]) async -> [String: WorkspacePathLookupResult] {
        struct LookupBatchKey: Hashable {
            let rootScope: WorkspaceLookupRootScope
            let profile: PathLocateProfile
            let selectedFileFullPaths: Set<String>
        }

        var grouped: [LookupBatchKey: [(original: String, normalized: String)]] = [:]
        for request in requests {
            let normalizedPath = normalizeUserInputPath(request.userPath)
            guard !normalizedPath.isEmpty else { continue }
            let key = LookupBatchKey(
                rootScope: request.rootScope,
                profile: request.profile,
                selectedFileFullPaths: request.selectedFileFullPaths
            )
            grouped[key, default: []].append((request.userPath, normalizedPath))
        }

        var results: [String: WorkspacePathLookupResult] = [:]
        for (key, paths) in grouped {
            let staticData = buildStaticSnapshot(scope: key.rootScope)
            let matches = await pathMatchWorker.locateMany(
                userPaths: paths.map(\.normalized),
                profile: key.profile,
                staticData: staticData,
                selectedFileFullPaths: key.selectedFileFullPaths,
                selectionSig: selectionSignature(for: key.selectedFileFullPaths)
            )
            for path in paths {
                guard let match = matches[path.normalized],
                      let result = lookupResult(input: path.original, match: match)
                else { continue }
                results[path.original] = result
            }
        }
        return results
    }

    package func findCreationPath(
        userPath: String,
        rootScope: WorkspaceLookupRootScope = .allLoaded,
        selectedFileFullPaths: Set<String> = []
    ) async -> FileCreationResult? {
        let normalizedPath = normalizeUserInputPath(userPath)
        guard !normalizedPath.isEmpty else { return nil }
        let staticData = buildStaticSnapshot(scope: rootScope)
        return await pathMatchWorker.findCreationPath(
            userPath: normalizedPath,
            staticData: staticData,
            selectedFileFullPaths: selectedFileFullPaths,
            selectionSig: selectionSignature(for: selectedFileFullPaths)
        )
    }

    package func resolveCreationPath(
        userPath: String,
        rootScope: WorkspaceLookupRootScope = .allLoaded,
        selectedFileFullPaths: Set<String> = [],
        mode: CreationResolutionMode
    ) async -> FileCreationResolution? {
        let normalizedPath = normalizeUserInputPath(userPath)
        guard !normalizedPath.isEmpty else { return nil }
        let staticData = buildStaticSnapshot(scope: rootScope)
        return await pathMatchWorker.resolveCreationPath(
            userPath: normalizedPath,
            staticData: staticData,
            selectedFileFullPaths: selectedFileFullPaths,
            selectionSig: selectionSignature(for: selectedFileFullPaths),
            mode: mode
        )
    }

    package func lookupPath(rootID: UUID, relativePath: String) -> WorkspacePathLookupResult? {
        guard let state = rootStatesByID[rootID] else { return nil }
        let key = StandardizedPath.relative(relativePath)
        if let fileID = state.fileIDsByRelativePath[key], let file = filesByID[fileID] {
            return lookupResult(input: relativePath, root: state.root, correctedPath: file.standardizedRelativePath)
        }
        if let folderID = state.folderIDsByRelativePath[key], let folder = foldersByID[folderID] {
            return lookupResult(input: relativePath, root: state.root, correctedPath: folder.standardizedRelativePath)
        }
        return nil
    }

    func lookupDiscoverablePath(rootID: UUID, relativePath: String) -> WorkspacePathLookupResult? {
        guard publishedSeededAuthorityIsQueryable(rootID: rootID),
              let result = lookupPath(rootID: rootID, relativePath: relativePath),
              isDiscoverableLookupResult(result)
        else { return nil }
        return result
    }

    package func lookupDiscoverableCatalogPathForExactAbsoluteSearchScope(
        _ userPath: String,
        rootScope: WorkspaceLookupRootScope
    ) -> WorkspacePathLookupResult? {
        let trimmed = userPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !StandardizedPath.containsNUL(trimmed) else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return nil }
        let standardizedPath = StandardizedPath.absolute(expanded)
        guard let root = rootsForPathLookup(scope: rootScope)
            .filter({ StandardizedPath.isDescendant(standardizedPath, of: $0.standardizedFullPath) })
            .max(by: { $0.standardizedFullPath.count < $1.standardizedFullPath.count })
        else { return nil }
        let relativePath = relativePath(for: standardizedPath, rootPath: root.standardizedFullPath)
        guard let result = lookupPath(rootID: root.id, relativePath: relativePath),
              isDiscoverableLookupResult(result)
        else { return nil }
        return result
    }

    package func rootRefs(scope: WorkspaceLookupRootScope = .allLoaded) -> [WorkspaceRootRef] {
        rootsForPathLookup(scope: scope).map {
            WorkspaceRootRef(id: $0.id, name: $0.name, fullPath: $0.standardizedFullPath)
        }
    }

    func rootContextSnapshot(scope: WorkspaceLookupRootScope = .visibleWorkspace) -> WorkspaceContextRootSnapshot? {
        guard rootScopeAvailability(scope) == .available else { return nil }
        let selectedRoots = rootsForPathLookup(scope: scope)
        var roots: [WorkspaceContextRootSnapshot.Root] = []
        var lifetimeTokens: [WorkspaceContextRootLifetimeToken] = []
        roots.reserveCapacity(selectedRoots.count)
        lifetimeTokens.reserveCapacity(selectedRoots.count)
        for root in selectedRoots {
            guard let state = rootStatesByID[root.id],
                  let token = rootLifetimeTokensByID[root.id],
                  let key = rootCatalogShardKey(for: root),
                  key.lifetimeID == state.lifetimeID
            else { return nil }
            roots.append(WorkspaceContextRootSnapshot.Root(
                reference: WorkspaceRootRef(id: root.id, name: root.name, fullPath: root.standardizedFullPath),
                lifetimeID: state.lifetimeID,
                catalogGeneration: key.topologyGeneration
            ))
            lifetimeTokens.append(token)
        }
        let requirement: WorkspaceSearchCatalogAccessRequirement = .recordsAndPathIndexes
        let generation = scopedSnapshotGeneration(
            scope: scope,
            validationToken: searchCatalogSnapshotValidationToken(scope: scope)
        )
        let preparedShards = prepareAndPublishRootCatalogShardBatch(
            for: selectedRoots,
            requirement: requirement
        )
        let matchingShards = preparedShards.flatMap { batch -> [RootCatalogShard]? in
            let shards = batch.shards
            guard shards.count == selectedRoots.count,
                  zip(selectedRoots, shards).allSatisfy({ root, shard in
                      shard.key == rootCatalogShardKey(for: root) && shard.pathSearchIndex != nil
                  })
            else { return nil }
            return shards
        }
        let catalog: WorkspaceSearchCatalogSnapshot = if let shards = matchingShards {
            composeSearchCatalogSnapshot(
                rootScope: scope,
                generation: generation,
                roots: selectedRoots,
                shards: shards,
                requirement: requirement
            )
        } else {
            // Retention or retag failure may leave no publishable shard. Retain a complete
            // immutable catalog instead of claiming a partially covered generation.
            buildAuthoritativeSearchCatalogSnapshot(
                rootScope: scope,
                generation: generation,
                roots: selectedRoots,
                requirement: requirement
            )
        }
        guard catalog.roots.map(\.id) == selectedRoots.map(\.id),
              catalog.rootPathIndexes.count == selectedRoots.count,
              zip(catalog.rootPathIndexes, roots).allSatisfy({ index, root in
                  index.identity.rootID == root.reference.id
                      && index.identity.lifetimeID == root.lifetimeID
                      && index.identity.topologyGeneration == root.catalogGeneration
              })
        else { return nil }
        return WorkspaceContextRootSnapshot(
            scope: scope,
            roots: roots,
            catalog: catalog,
            lifetimeTokens: lifetimeTokens
        )
    }

    #if DEBUG
        func evictPublishedRootCatalogShardForTesting(rootID: UUID) {
            publishedRootCatalogShardsByRootID.removeValue(forKey: rootID)
        }

        func advanceRootCatalogGenerationWithoutRetagForTesting(rootID: UUID) {
            catalogGenerationsByRootID[rootID, default: 0] &+= 1
        }
    #endif

    func isRootContextSnapshotCurrent(_ snapshot: WorkspaceContextRootSnapshot) -> Bool {
        guard snapshot.lifetimeIsCurrent(), rootScopeAvailability(snapshot.scope) == .available else { return false }
        let currentRoots = rootsForPathLookup(scope: snapshot.scope)
        guard currentRoots.count == snapshot.roots.count else { return false }
        return zip(currentRoots, snapshot.roots).allSatisfy { root, captured in
            root.id == captured.reference.id
                && root.standardizedFullPath == captured.reference.standardizedFullPath
                && rootStatesByID[root.id]?.lifetimeID == captured.lifetimeID
                && (catalogGenerationsByRootID[root.id] ?? 0) == captured.catalogGeneration
        }
    }

    func codemapRootEpochs(scope: WorkspaceLookupRootScope = .allLoaded) -> [UUID: WorkspaceCodemapRootEpoch] {
        Dictionary(uniqueKeysWithValues: rootsForPathLookup(scope: scope).compactMap { root in
            guard let state = rootStatesByID[root.id] else { return nil }
            return (
                root.id,
                WorkspaceCodemapRootEpoch(rootID: root.id, rootLifetimeID: state.lifetimeID)
            )
        })
    }

    /// Returns one already-loaded root by exact path and kind without consulting a lookup scope.
    /// This is intentionally not a discovery API: it never loads, enumerates, or aliases roots.
    package func exactRootRef(path: String, kind: WorkspaceRootKind) -> WorkspaceRootRef? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !StandardizedPath.containsNUL(trimmed),
              trimmed.hasPrefix("/")
        else { return nil }

        let standardizedPath = StandardizedPath.absolute(trimmed)
        guard let rootID = rootIDsByStandardizedPath[standardizedPath],
              let state = rootStatesByID[rootID],
              publishedSeededAuthorityIsQueryable(rootID: rootID),
              state.root.kind == kind,
              state.root.standardizedFullPath == standardizedPath
        else { return nil }

        return WorkspaceRootRef(
            id: state.root.id,
            name: state.root.name,
            fullPath: state.root.standardizedFullPath
        )
    }

    /// Resolves one Context Builder selection candidate against an exact Agent-owned
    /// session root. This route never consults another root, aliases, general lookup, or
    /// raw filesystem fallback.
    package func resolveContextBuilderSelectionCandidate(
        path rawPath: String,
        authorization: WorkspaceSessionRootAuthorization,
        folderPolicy: SelectedGitDiffFolderPolicy
    ) async throws -> WorkspaceAuthorizedSelectionCandidateResolution {
        try Task.checkCancellation()
        if let mismatch = sessionRootAuthorizationMismatch(authorization) {
            return .staleAuthority(mismatch)
        }

        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !StandardizedPath.containsNUL(trimmed)
        else {
            return .blockedOrAmbiguous(.invalidPath)
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else {
            return .blockedOrAmbiguous(.invalidPath)
        }
        let standardizedPath = StandardizedPath.absolute(expanded)
        let selectsAuthorizedRoot = standardizedPath == authorization.root.standardizedFullPath
        guard selectsAuthorizedRoot
            || StandardizedPath.isDescendant(
                standardizedPath,
                of: authorization.root.standardizedFullPath
            )
        else {
            return .blockedOrAmbiguous(.outsideAuthorizedRoot)
        }

        if selectsAuthorizedRoot {
            let expandsFolders = switch folderPolicy {
            case .filesOnly: false
            case .expandFolders: true
            }
            guard expandsFolders,
                  let folder = rootFolderRecord(rootID: authorization.root.id)
            else {
                return .noCandidate
            }
            if let mismatch = sessionRootAuthorizationMismatch(authorization) {
                return .staleAuthority(mismatch)
            }
            return .resolved(files: descendantFiles(in: folder.id), route: .catalogFolder)
        }

        let relativePath = relativePath(
            for: standardizedPath,
            rootPath: authorization.root.standardizedFullPath
        )
        guard !relativePath.isEmpty,
              relativePath != "..",
              !relativePath.hasPrefix("../")
        else {
            return .blockedOrAmbiguous(.outsideAuthorizedRoot)
        }
        guard let state = rootStatesByID[authorization.root.id] else {
            return .staleAuthority(.rootID)
        }

        let eligibility = await state.service.catalogRegularFileEligibility(
            relativePath: relativePath
        )
        #if DEBUG
            if let contextBuilderSelectionCandidateEligibilityDidResolveHandler {
                await contextBuilderSelectionCandidateEligibilityDidResolveHandler(authorization.root.id)
            }
        #endif
        try Task.checkCancellation()
        if let mismatch = sessionRootAuthorizationMismatch(authorization) {
            return .staleAuthority(mismatch)
        }

        switch eligibility {
        case .eligible, .ineligible(.ignored):
            if let record = file(rootID: authorization.root.id, relativePath: relativePath),
               record.rootID == authorization.root.id,
               record.standardizedFullPath == standardizedPath
            {
                return .resolved(files: [record], route: .catalogFile)
            }

            let registration = await state.service.beginExplicitlyManagedRegularFileRegistration(
                relativePath: relativePath
            )
            var pendingRegistrationToken = registration.token
            #if DEBUG
                if let contextBuilderSelectionCandidateDidRegisterHandler {
                    await contextBuilderSelectionCandidateDidRegisterHandler(authorization.root.id, relativePath)
                }
            #endif
            if Task.isCancelled {
                if let pendingRegistrationToken {
                    _ = await state.service.rollbackExplicitlyManagedRegularFileRegistration(pendingRegistrationToken)
                }
                throw CancellationError()
            }
            guard let currentState = rootStatesByID[authorization.root.id],
                  currentState.lifetimeID == state.lifetimeID,
                  currentState.service === state.service
            else {
                if let pendingRegistrationToken {
                    _ = await state.service.rollbackExplicitlyManagedRegularFileRegistration(pendingRegistrationToken)
                }
                return .staleAuthority(.lifetime)
            }
            if let mismatch = sessionRootAuthorizationMismatch(authorization) {
                if let pendingRegistrationToken {
                    _ = await state.service.rollbackExplicitlyManagedRegularFileRegistration(pendingRegistrationToken)
                }
                return .staleAuthority(mismatch)
            }
            let managedOnly: Bool
            switch registration.eligibility {
            case .eligible:
                managedOnly = false
            case .ineligible(.ignored):
                managedOnly = true
            case .ineligible(.missingOrDirectory):
                if let pendingRegistrationToken {
                    _ = await state.service.rollbackExplicitlyManagedRegularFileRegistration(pendingRegistrationToken)
                }
                return .noCandidate
            case let .ineligible(reason):
                if let pendingRegistrationToken {
                    _ = await state.service.rollbackExplicitlyManagedRegularFileRegistration(pendingRegistrationToken)
                }
                return .blockedOrAmbiguous(
                    contextBuilderSelectionCandidateBlock(for: reason)
                )
            }
            do {
                let record = try materializeCatalogRegularFile(
                    rootID: authorization.root.id,
                    relativePath: relativePath,
                    managedOnly: managedOnly
                )
                if let token = pendingRegistrationToken {
                    _ = await state.service.commitExplicitlyManagedRegularFileRegistration(token)
                    pendingRegistrationToken = nil
                }
                if let mismatch = sessionRootAuthorizationMismatch(authorization) {
                    return .staleAuthority(mismatch)
                }
                return .resolved(files: [record], route: .materializedFile)
            } catch {
                if let pendingRegistrationToken {
                    _ = await state.service.rollbackExplicitlyManagedRegularFileRegistration(pendingRegistrationToken)
                }
                return .blockedOrAmbiguous(.materializationFailed)
            }

        case .ineligible(.missingOrDirectory):
            let expandsFolders = switch folderPolicy {
            case .filesOnly: false
            case .expandFolders: true
            }
            guard expandsFolders,
                  let folder = folder(rootID: authorization.root.id, relativePath: relativePath),
                  isDiscoverableFolderID(folder.id)
            else {
                return .noCandidate
            }
            if let mismatch = sessionRootAuthorizationMismatch(authorization) {
                return .staleAuthority(mismatch)
            }
            return .resolved(files: descendantFiles(in: folder.id), route: .catalogFolder)

        case let .ineligible(reason):
            return .blockedOrAmbiguous(
                contextBuilderSelectionCandidateBlock(for: reason)
            )
        }
    }

    func contextBuilderSelectionCandidateBlock(
        for reason: CatalogRegularFileIneligibilityReason
    ) -> WorkspaceAuthorizedSelectionCandidateBlock {
        switch reason {
        case .invalidRelativePath:
            .invalidPath
        case .outsideRoot:
            .outsideAuthorizedRoot
        case .symbolicLink:
            .symbolicLink
        case .symlinkComponent:
            .symlinkComponent
        case .outsideCanonicalRoot:
            .outsideCanonicalRoot
        case .nonRegularFile:
            .nonRegularFile
        case .missingOrDirectory, .ignored:
            .materializationFailed
        }
    }

    /// Returns one exact catalog record under a previously frozen root identity.
    /// Missing records remain missing; this never materializes an ignored or on-disk file.
    package func exactCatalogFile(
        absolutePath: String,
        expectedRoot: WorkspaceRootRef,
        expectedKind: WorkspaceRootKind
    ) -> WorkspaceFileRecord? {
        guard let state = exactRootState(expectedRoot: expectedRoot, expectedKind: expectedKind) else {
            return nil
        }
        guard publishedSeededAuthorityIsQueryable(rootID: state.root.id) else { return nil }

        let trimmed = absolutePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !StandardizedPath.containsNUL(trimmed),
              trimmed.hasPrefix("/")
        else { return nil }

        let standardizedPath = StandardizedPath.absolute(trimmed)
        guard StandardizedPath.isDescendant(standardizedPath, of: state.root.standardizedFullPath),
              standardizedPath != state.root.standardizedFullPath
        else { return nil }

        let relativePath = relativePath(for: standardizedPath, rootPath: state.root.standardizedFullPath)
        guard let record = file(rootID: state.root.id, relativePath: relativePath),
              record.rootID == state.root.id,
              record.standardizedFullPath == standardizedPath
        else { return nil }
        return record
    }

    /// Reads one exact, already-cataloged record and revalidates its root lifetime after the await.
    /// No raw absolute-path or filesystem fallback is permitted.
    package func readExactCatalogFile(
        _ file: WorkspaceFileRecord,
        expectedRoot: WorkspaceRootRef
    ) async -> String? {
        guard await (try? requirePublishedSeededAuthorityFresh(rootID: file.rootID)) != nil else { return nil }
        guard let state = exactRootState(expectedRoot: expectedRoot, expectedKind: .workspaceGitData),
              file.rootID == state.root.id,
              let current = self.file(rootID: state.root.id, relativePath: file.standardizedRelativePath),
              current.id == file.id,
              current.standardizedFullPath == file.standardizedFullPath
        else { return nil }

        let expectedLifetimeID = state.lifetimeID
        let content = try? await state.service.loadContent(ofRelativePath: file.standardizedRelativePath)

        guard await (try? requirePublishedSeededAuthorityFresh(rootID: file.rootID)) != nil else { return nil }

        guard let currentState = rootStatesByID[expectedRoot.id],
              currentState.lifetimeID == expectedLifetimeID,
              currentState.root.standardizedFullPath == expectedRoot.standardizedFullPath,
              currentState.root.kind == .workspaceGitData,
              let revalidated = self.file(rootID: expectedRoot.id, relativePath: file.standardizedRelativePath),
              revalidated.id == file.id,
              revalidated.standardizedFullPath == file.standardizedFullPath
        else { return nil }
        return content
    }

    func exactRootState(
        expectedRoot: WorkspaceRootRef,
        expectedKind: WorkspaceRootKind
    ) -> RootState? {
        guard let state = rootStatesByID[expectedRoot.id],
              state.root.id == expectedRoot.id,
              state.root.standardizedFullPath == expectedRoot.standardizedFullPath,
              state.root.kind == expectedKind
        else { return nil }
        return state
    }

    package func displayRootRefsSnapshot() -> WorkspaceDisplayRootRefsSnapshot {
        WorkspaceDisplayRootRefsSnapshot(
            visibleRoots: rootRefs(scope: .visibleWorkspace),
            allRoots: rootRefs(scope: .allLoaded)
        )
    }

    package func exactPathResolutionIssue(
        for userPath: String,
        kind: WorkspaceExactPathLookupKind,
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) -> PathResolutionIssue? {
        exactPathResolutionIssue(
            for: userPath,
            kind: kind,
            rootRefs: rootRefs(scope: rootScope)
        )
    }

    /// Validates a batch of user paths in a single actor hop and a single root-ref snapshot,
    /// returning the first resolution issue encountered in input order.
    package func firstExactPathResolutionIssue(
        for userPaths: [String],
        kind: WorkspaceExactPathLookupKind,
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) throws -> PathResolutionIssue? {
        try Task.checkCancellation()
        guard !userPaths.isEmpty else { return nil }
        let roots = rootRefs(scope: rootScope)
        for userPath in userPaths {
            try Task.checkCancellation()
            if let issue = exactPathResolutionIssue(for: userPath, kind: kind, rootRefs: roots) {
                return issue
            }
        }
        return nil
    }

    package func exactPathResolutionIssue(
        for userPath: String,
        kind: WorkspaceExactPathLookupKind,
        rootRefs roots: [WorkspaceRootRef]
    ) -> PathResolutionIssue? {
        let trimmedInput = userPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else { return .emptyInput }
        if StandardizedPath.containsNUL(trimmedInput) {
            return .invalidPathCharacters(
                input: trimmedInput,
                reason: "embedded NUL (\\0) characters are not allowed"
            )
        }
        let expanded = (trimmedInput as NSString).expandingTildeInPath
        let standardized = StandardizedPath.absolute(expanded)
        guard !standardized.hasPrefix("/") else { return nil }

        guard !roots.isEmpty else { return nil }

        switch WorkspaceAliasResolver.resolve(
            userPath: standardized,
            roots: roots,
            options: RootAliasOptions(requireRemainder: false, allowCompatibilityAlias: true)
        ) {
        case let .ambiguous(alias, matchingRoots):
            return .ambiguousAlias(alias: alias, matchingRoots: matchingRoots)
        case let .bareRoot(root, _):
            switch kind {
            case .folder, .either:
                if rootStatesByID[root.id] != nil { return nil }
            case .file:
                break
            }
        case let .prefixed(root, _, remainder):
            let absolute = StandardizedPath.join(
                standardizedRoot: root.standardizedFullPath,
                standardizedRelativePath: StandardizedPath.relative(remainder)
            )
            if exactRecordExists(standardizedFullPath: absolute, kind: kind) { return nil }
        case .notAliasPrefixed:
            break
        }

        let relative = StandardizedPath.relative(standardized.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        guard !relative.isEmpty else { return nil }
        let matchingRoots = roots.filter { root in
            let absolute = StandardizedPath.join(
                standardizedRoot: root.standardizedFullPath,
                standardizedRelativePath: relative
            )
            return exactRecordExists(standardizedFullPath: absolute, kind: kind)
        }
        guard matchingRoots.count > 1 else { return nil }
        return .ambiguousRootMatch(input: trimmedInput, candidateRoots: matchingRoots)
    }

    package func lookupFiles(
        atPaths paths: [String],
        profile: PathLocateProfile = .mcpSelection,
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) async -> [String: WorkspaceFileRecord] {
        var files: [String: WorkspaceFileRecord] = [:]
        var generalLookupPaths: [String] = []
        for path in paths {
            switch lookupCatalogFileForExplicitRequest(path, rootScope: rootScope) {
            case let .matched(file):
                files[path] = file
                continue
            case .ambiguous, .blocked:
                continue
            case .noCandidate:
                break
            }
            do {
                switch try await materializeExplicitlyRequestedFile(path, rootScope: rootScope) {
                case let .materialized(file):
                    files[path] = file
                case .ambiguous, .blocked, .unavailable:
                    continue
                case .noCandidate:
                    generalLookupPaths.append(path)
                }
            } catch is CancellationError {
                return files
            } catch {
                // Batch lookup remains best-effort for ordinary materialization failures.
                generalLookupPaths.append(path)
            }
        }
        let requests = generalLookupPaths.map { WorkspacePathLookupRequest(userPath: $0, profile: profile, rootScope: rootScope) }
        let results = await lookupPaths(requests)
        for path in generalLookupPaths where files[path] == nil {
            if let file = results[path]?.file {
                files[path] = file
            }
        }
        return files
    }

    func resolveFolderInput(
        _ path: String,
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        profile: PathLocateProfile = .mcpSelection
    ) async -> (folder: WorkspaceFolderRecord?, displayPath: String?, issue: PathResolutionIssue?) {
        await resolveFolderInput(
            path,
            rootScope: rootScope,
            profile: profile,
            rootRefs: rootRefs(scope: rootScope)
        )
    }

    func resolveFolderInput(
        _ path: String,
        rootScope: WorkspaceLookupRootScope,
        profile: PathLocateProfile,
        rootRefs roots: [WorkspaceRootRef],
        validateIssue: Bool = true,
        allowGeneralLookupFallback: Bool = true
    ) async -> (folder: WorkspaceFolderRecord?, displayPath: String?, issue: PathResolutionIssue?) {
        let cleaned = normalizeUserInputPath(path).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return (nil, nil, .emptyInput) }

        if validateIssue,
           let issue = exactPathResolutionIssue(for: cleaned, kind: .folder, rootRefs: roots)
        {
            return (nil, nil, issue)
        }

        if cleaned.hasPrefix("/") {
            if let folderID = folderIDsByStandardizedFullPath[StandardizedPath.absolute(cleaned)],
               isDiscoverableFolderID(folderID),
               let folder = foldersByID[folderID],
               let root = roots.first(where: { $0.id == folder.rootID })
            {
                return (folder, ClientPathFormatter.displayPath(root: root, relativePath: folder.standardizedRelativePath, visibleRoots: roots), nil)
            }
            let pseudoAlias = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            switch WorkspaceAliasResolver.resolve(userPath: pseudoAlias, roots: roots, options: RootAliasOptions(requireRemainder: false)) {
            case let .bareRoot(root, _):
                if let folder = rootFolderRecord(rootID: root.id) {
                    return (folder, ClientPathFormatter.displayPath(root: root, relativePath: "", visibleRoots: roots), nil)
                }
            case let .prefixed(root, _, remainder):
                if let folder = folder(rootID: root.id, relativePath: remainder), isDiscoverableFolderID(folder.id) {
                    return (folder, ClientPathFormatter.displayPath(root: root, relativePath: folder.standardizedRelativePath, visibleRoots: roots), nil)
                }
            case let .ambiguous(alias, matchingRoots):
                return (nil, nil, .ambiguousAlias(alias: alias, matchingRoots: matchingRoots))
            case .notAliasPrefixed:
                break
            }
        }

        switch WorkspaceAliasResolver.resolve(userPath: cleaned, roots: roots, options: RootAliasOptions(requireRemainder: false)) {
        case let .bareRoot(root, _):
            if let folder = rootFolderRecord(rootID: root.id) {
                return (folder, ClientPathFormatter.displayPath(root: root, relativePath: "", visibleRoots: roots), nil)
            }
        case let .prefixed(root, _, remainder):
            if let folder = folder(rootID: root.id, relativePath: remainder), isDiscoverableFolderID(folder.id) {
                return (folder, ClientPathFormatter.displayPath(root: root, relativePath: folder.standardizedRelativePath, visibleRoots: roots), nil)
            }
        case let .ambiguous(alias, matchingRoots):
            return (nil, nil, .ambiguousAlias(alias: alias, matchingRoots: matchingRoots))
        case .notAliasPrefixed:
            break
        }

        let relative = StandardizedPath.relative(cleaned)
        let directRelativeMatches = roots.compactMap { root -> (WorkspaceRootRef, WorkspaceFolderRecord)? in
            guard let folder = folder(rootID: root.id, relativePath: relative), isDiscoverableFolderID(folder.id) else { return nil }
            return (root, folder)
        }
        if directRelativeMatches.count == 1, let match = directRelativeMatches.first {
            return (
                match.1,
                ClientPathFormatter.displayPath(root: match.0, relativePath: match.1.standardizedRelativePath, visibleRoots: roots),
                nil
            )
        }

        guard allowGeneralLookupFallback else { return (nil, nil, nil) }
        let generalLookupState = EditFlowPerf.begin(EditFlowPerf.Stage.ReadFile.folderResolutionGeneralLookupFallback)
        let lookup = await lookupPath(
            WorkspacePathLookupRequest(userPath: cleaned, profile: profile, rootScope: rootScope),
            rootRefs: roots
        )
        EditFlowPerf.end(
            EditFlowPerf.Stage.ReadFile.folderResolutionGeneralLookupFallback,
            generalLookupState,
            EditFlowPerf.Dimensions(outcome: lookup?.folder == nil ? "noFolder" : "folder")
        )
        if let folder = lookup?.folder,
           let root = roots.first(where: { $0.id == folder.rootID })
        {
            return (folder, ClientPathFormatter.displayPath(root: root, relativePath: folder.standardizedRelativePath, visibleRoots: roots), nil)
        }
        return (nil, nil, nil)
    }

    package func expandFolderInputToFiles(
        _ path: String,
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        profile: PathLocateProfile = .mcpSelection
    ) async -> WorkspaceFolderExpansionResult {
        let resolution = await resolveFolderInput(path, rootScope: rootScope, profile: profile)
        if let folder = resolution.folder {
            return WorkspaceFolderExpansionResult(
                files: descendantFiles(in: folder.id),
                handled: true,
                displayPath: resolution.displayPath,
                issue: nil
            )
        }
        if let issue = resolution.issue {
            return WorkspaceFolderExpansionResult(files: [], handled: false, displayPath: nil, issue: issue)
        }
        return WorkspaceFolderExpansionResult(files: [], handled: false, displayPath: nil, issue: .unresolved(input: path))
    }

    package func resolveSelectedCodeStructureFiles(
        atPaths paths: [String],
        rootScope: WorkspaceLookupRootScope,
        maximumUniqueFileCount: Int
    ) async -> WorkspaceBoundedCodeStructureFileResolution {
        precondition(maximumUniqueFileCount > 0)
        #if DEBUG
            codeStructureSelectedMetadataResolutionRequestCountForTesting += 1
        #endif
        var files: [WorkspaceFileRecord] = []
        var seenStandardizedFullPaths = Set<String>()

        for path in paths {
            switch lookupCatalogFileForExplicitRequest(path, rootScope: rootScope) {
            case let .matched(file):
                guard seenStandardizedFullPaths.insert(file.standardizedFullPath).inserted else {
                    continue
                }
                files.append(file)
                if files.count > maximumUniqueFileCount {
                    return WorkspaceBoundedCodeStructureFileResolution(
                        files: files,
                        didExceedLimit: true,
                        visitedUniqueFileCount: files.count
                    )
                }
                continue
            case .ambiguous, .blocked:
                continue
            case .noCandidate:
                break
            }

            let folderResolution = await expandFolderInputToFiles(
                path,
                rootScope: rootScope,
                profile: .mcpSelection,
                excludingStandardizedFullPaths: seenStandardizedFullPaths,
                maximumUniqueFileCount: maximumUniqueFileCount - files.count,
                allowGeneralLookupFallback: false
            )
            guard folderResolution.handled else { continue }
            for file in folderResolution.files
                where seenStandardizedFullPaths.insert(file.standardizedFullPath).inserted
            {
                files.append(file)
            }
            if folderResolution.didExceedLimit {
                return WorkspaceBoundedCodeStructureFileResolution(
                    files: files,
                    didExceedLimit: true,
                    visitedUniqueFileCount: files.count
                )
            }
        }
        return WorkspaceBoundedCodeStructureFileResolution(
            files: files,
            didExceedLimit: false,
            visitedUniqueFileCount: files.count
        )
    }

    package func expandFolderInputToFiles(
        _ path: String,
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        profile: PathLocateProfile = .mcpSelection,
        excludingStandardizedFullPaths: Set<String>,
        maximumUniqueFileCount: Int,
        allowGeneralLookupFallback: Bool = true
    ) async -> WorkspaceBoundedFolderExpansionResult {
        precondition(maximumUniqueFileCount >= 0)
        let resolution = await resolveFolderInput(
            path,
            rootScope: rootScope,
            profile: profile,
            rootRefs: rootRefs(scope: rootScope),
            allowGeneralLookupFallback: allowGeneralLookupFallback
        )
        if let folder = resolution.folder {
            let traversal = boundedDescendantFiles(
                in: folder.id,
                excludingStandardizedFullPaths: excludingStandardizedFullPaths,
                maximumUniqueFileCount: maximumUniqueFileCount
            )
            return WorkspaceBoundedFolderExpansionResult(
                files: traversal.files,
                handled: true,
                displayPath: resolution.displayPath,
                issue: nil,
                didExceedLimit: traversal.didExceedLimit,
                visitedUniqueFileCount: traversal.files.count
            )
        }
        if let issue = resolution.issue {
            return WorkspaceBoundedFolderExpansionResult(
                files: [],
                handled: false,
                displayPath: nil,
                issue: issue,
                didExceedLimit: false,
                visitedUniqueFileCount: 0
            )
        }
        return WorkspaceBoundedFolderExpansionResult(
            files: [],
            handled: false,
            displayPath: nil,
            issue: .unresolved(input: path),
            didExceedLimit: false,
            visitedUniqueFileCount: 0
        )
    }

    func boundedDescendantFiles(
        in folderID: UUID,
        excludingStandardizedFullPaths: Set<String>,
        maximumUniqueFileCount: Int
    ) -> (files: [WorkspaceFileRecord], didExceedLimit: Bool) {
        guard let folder = foldersByID[folderID],
              let state = rootStatesByID[folder.rootID]
        else { return ([], false) }

        var files: [WorkspaceFileRecord] = []
        var seenStandardizedFullPaths = excludingStandardizedFullPaths
        var visitedFolderIDs = Set<UUID>()

        func visit(_ currentFolderID: UUID) -> Bool {
            guard visitedFolderIDs.insert(currentFolderID).inserted else { return false }

            for fileID in state.childFileIDsByFolderID[currentFolderID] ?? [] {
                guard isDiscoverableFileID(fileID),
                      let file = filesByID[fileID],
                      seenStandardizedFullPaths.insert(file.standardizedFullPath).inserted
                else { continue }
                files.append(file)
                if files.count > maximumUniqueFileCount { return true }
            }
            for childFolderID in state.childFolderIDsByFolderID[currentFolderID] ?? [] {
                guard isDiscoverableFolderID(childFolderID) else { continue }
                if visit(childFolderID) { return true }
            }
            return false
        }

        let didExceedLimit = visit(folderID)
        return (files, didExceedLimit)
    }

    func exactRecordExists(standardizedFullPath: String, kind: WorkspaceExactPathLookupKind) -> Bool {
        let absolute = StandardizedPath.absolute(standardizedFullPath)
        switch kind {
        case .file:
            return fileIDsByStandardizedFullPath[absolute] != nil
        case .folder:
            return folderIDsByStandardizedFullPath[absolute].map(isDiscoverableFolderID) ?? false
        case .either:
            return fileIDsByStandardizedFullPath[absolute] != nil || (folderIDsByStandardizedFullPath[absolute].map(isDiscoverableFolderID) ?? false)
        }
    }

    func rootFolderRecord(rootID: UUID) -> WorkspaceFolderRecord? {
        guard let state = rootStatesByID[rootID],
              let folderID = state.folderIDsByRelativePath[""]
        else { return nil }
        return foldersByID[folderID]
    }

    func descendantFiles(in folderID: UUID) -> [WorkspaceFileRecord] {
        guard let folder = foldersByID[folderID], let state = rootStatesByID[folder.rootID] else { return [] }
        let ids = descendantFileIDs(in: folderID, state: state)
        return ids.compactMap { filesByID[$0] }
            .sorted { $0.standardizedRelativePath < $1.standardizedRelativePath }
    }

    func lookupResult(input: String, match: PathMatchLocation) -> WorkspacePathLookupResult? {
        let rootPath = (match.rootPath as NSString).standardizingPath
        guard let rootID = rootIDsByStandardizedPath[rootPath],
              let state = rootStatesByID[rootID]
        else { return nil }
        return lookupResult(input: input, root: state.root, correctedPath: match.correctedPath)
    }

    func lookupResult(input: String, root: WorkspaceRootRecord, correctedPath: String) -> WorkspacePathLookupResult? {
        let correctedPath = StandardizedPath.relative(correctedPath)
        let fullPath = ((root.standardizedFullPath as NSString).appendingPathComponent(correctedPath) as NSString).standardizingPath
        let file = fileIDsByStandardizedFullPath[fullPath].flatMap { filesByID[$0] }
        let folder = folderIDsByStandardizedFullPath[fullPath].flatMap { foldersByID[$0] }
        guard file != nil || folder != nil else { return nil }
        return WorkspacePathLookupResult(
            input: input,
            location: WorkspacePathLocation(rootID: root.id, rootPath: root.standardizedFullPath, correctedPath: correctedPath),
            file: file,
            folder: folder
        )
    }

    func buildStaticSnapshot(scope: WorkspaceLookupRootScope) -> StaticPathMatchData {
        let cacheIdentity = pathMatchCacheIdentity(scope: scope)
        if var cached = staticPathMatchSnapshotsByScope[scope],
           cached.snapshot.cacheIdentity == cacheIdentity
        {
            cached.lastAccessSequence = nextStaticPathMatchSnapshotAccessSequenceValue()
            staticPathMatchSnapshotsByScope[scope] = cached
            return cached.snapshot
        }
        let snapshot = buildStaticSnapshot(
            rootRefs: rootRefs(scope: scope),
            cacheIdentity: cacheIdentity
        )
        cacheStaticPathMatchSnapshot(snapshot, scope: scope)
        return snapshot
    }

    func buildStaticSnapshot(
        scope: WorkspaceLookupRootScope,
        rootRefs roots: [WorkspaceRootRef]
    ) -> StaticPathMatchData {
        buildStaticSnapshot(
            rootRefs: roots,
            cacheIdentity: pathMatchCacheIdentity(scope: scope, rootRefs: roots)
        )
    }

    func buildStaticSnapshot(
        rootRefs roots: [WorkspaceRootRef],
        cacheIdentity: PathMatchCacheIdentity
    ) -> StaticPathMatchData {
        let snapshotState = EditFlowPerf.begin(EditFlowPerf.Stage.ReadFile.pathLookupStaticSnapshotBuild)
        defer { EditFlowPerf.end(EditFlowPerf.Stage.ReadFile.pathLookupStaticSnapshotBuild, snapshotState) }
        let allowedRootIDs = Set(roots.map(\.id))
        // Records land in path-keyed dictionaries, so iteration order is irrelevant; sorting every
        // path here dominated chat token estimation on large workspaces.
        var fileRecords: [String: FileRecord] = [:]
        for file in filesByID.values {
            guard allowedRootIDs.contains(file.rootID),
                  isDiscoverableFileID(file.id),
                  let root = rootStatesByID[file.rootID]?.root,
                  fileRecords[file.standardizedFullPath] == nil
            else { continue }
            fileRecords[file.standardizedFullPath] = FrozenFileRecord(
                name: file.name,
                relativePath: file.standardizedRelativePath,
                fullPath: file.standardizedFullPath,
                rootFolderPath: root.standardizedFullPath
            ) as FileRecord
        }
        var folderRecords: [String: FolderRecord] = [:]
        for folder in foldersByID.values {
            guard allowedRootIDs.contains(folder.rootID),
                  isDiscoverableFolderID(folder.id),
                  let root = rootStatesByID[folder.rootID]?.root,
                  folderRecords[folder.standardizedFullPath] == nil
            else { continue }
            folderRecords[folder.standardizedFullPath] = FrozenFolderRecord(
                name: folder.name,
                relativePath: folder.standardizedRelativePath,
                fullPath: folder.standardizedFullPath,
                rootPath: root.standardizedFullPath,
                displayName: folder.name
            ) as FolderRecord
        }
        let rootFolders: [FolderRecord] = roots.compactMap { root in
            guard let folderID = rootStatesByID[root.id]?.folderIDsByRelativePath[""],
                  let folder = foldersByID[folderID]
            else { return nil }
            return FrozenFolderRecord(
                name: folder.name,
                relativePath: "",
                fullPath: folder.standardizedFullPath,
                rootPath: root.standardizedFullPath,
                displayName: folder.name
            ) as FolderRecord
        }
        return StaticPathMatchData(
            filesByFullPath: fileRecords,
            foldersByFullPath: folderRecords,
            rootFolders: rootFolders,
            cacheScopeID: cacheIdentity.scopeID,
            id: cacheIdentity.snapshotID
        )
    }

    func cacheStaticPathMatchSnapshot(
        _ snapshot: StaticPathMatchData,
        scope: WorkspaceLookupRootScope
    ) {
        if staticPathMatchSnapshotsByScope[scope] == nil,
           staticPathMatchSnapshotsByScope.count >= Self.maxCachedStaticPathMatchSnapshotScopes,
           let eviction = staticPathMatchSnapshotsByScope.min(by: {
               $0.value.lastAccessSequence < $1.value.lastAccessSequence
           })
        {
            staticPathMatchSnapshotsByScope.removeValue(forKey: eviction.key)
            if pathMatchSnapshotIdentitiesByScope[eviction.key] == eviction.value.snapshot.cacheIdentity {
                pathMatchSnapshotIdentitiesByScope.removeValue(forKey: eviction.key)
            }
            invalidatePathMatchCache(snapshotIdentities: [eviction.value.snapshot.cacheIdentity])
        }
        pathMatchSnapshotIdentitiesByScope[scope] = snapshot.cacheIdentity
        staticPathMatchSnapshotsByScope[scope] = StaticPathMatchSnapshotCacheEntry(
            snapshot: snapshot,
            lastAccessSequence: nextStaticPathMatchSnapshotAccessSequenceValue()
        )
    }

    func nextStaticPathMatchSnapshotAccessSequenceValue() -> UInt64 {
        nextStaticPathMatchSnapshotAccessSequence &+= 1
        return nextStaticPathMatchSnapshotAccessSequence
    }

    func pathMatchCacheIdentity(scope: WorkspaceLookupRootScope) -> PathMatchCacheIdentity {
        PathMatchCacheIdentity(
            scopeID: scopeDiscriminator(scope),
            snapshotID: scopedSnapshotGeneration(scope: scope)
        )
    }

    func pathMatchCacheIdentity(
        scope: WorkspaceLookupRootScope,
        rootRefs roots: [WorkspaceRootRef]
    ) -> PathMatchCacheIdentity {
        var hasher = Hasher()
        hasher.combine("explicitRootRefs")
        hasher.combine(scopeDiscriminator(scope))
        for root in roots {
            hasher.combine(root.id)
            hasher.combine(root.standardizedFullPath)
            hasher.combine(rootStatesByID[root.id]?.lifetimeID)
            hasher.combine(catalogGenerationsByRootID[root.id] ?? 0)
        }
        return PathMatchCacheIdentity(
            scopeID: scopeDiscriminator(scope),
            snapshotID: UInt64(bitPattern: Int64(hasher.finalize()))
        )
    }
}
