import Combine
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
    enum ExactCatalogFileValidationResult {
        case current(
            file: WorkspaceFileRecord,
            rootLifetimeID: UUID,
            rootService: FileSystemService
        )
        case missing
        case unavailable
    }

    func validateCatalogFileStillPresent(
        _ file: WorkspaceFileRecord
    ) async throws -> ExactCatalogFileValidationResult {
        let lifecycleCorrelation = EditFlowPerf.currentLifecycleCorrelation
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.Search.contentFreshnessStoreEntered,
            correlation: lifecycleCorrelation
        )
        let validationState = EditFlowPerf.begin(EditFlowPerf.Stage.Search.contentFreshnessValidationStoreActorBody)
        var outcome = "missing"
        defer {
            EditFlowPerf.end(
                EditFlowPerf.Stage.Search.contentFreshnessValidationStoreActorBody,
                validationState,
                EditFlowPerf.Dimensions(outcome: outcome)
            )
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.Search.contentFreshnessStoreReturned,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(outcome: outcome)
            )
        }
        guard let state = rootStatesByID[file.rootID] else {
            outcome = "unavailable"
            return .unavailable
        }
        guard let current = self.file(
            rootID: file.rootID,
            relativePath: file.standardizedRelativePath
        ) else { return .missing }
        guard current.id == file.id,
              current.standardizedFullPath == file.standardizedFullPath
        else {
            outcome = "unavailable"
            return .unavailable
        }
        let expectedLifetimeID = state.lifetimeID
        let expectedFileID = current.id
        let expectedFullPath = current.standardizedFullPath
        let exists = try await state.service.cancellationResponsiveRegularFileExistsOnDisk(
            relativePath: current.standardizedRelativePath
        )
        #if DEBUG
            await awaitExactFileSuspensionGateForTesting(
                point: .catalogValidation,
                rootID: file.rootID
            )
        #endif
        guard !Task.isCancelled,
              let currentState = rootStatesByID[file.rootID],
              currentState.lifetimeID == expectedLifetimeID,
              currentState.service === state.service,
              let currentRecord = self.file(rootID: file.rootID, relativePath: current.standardizedRelativePath),
              currentRecord.id == expectedFileID,
              currentRecord.standardizedFullPath == expectedFullPath
        else {
            outcome = "unavailable"
            return .unavailable
        }
        if exists {
            outcome = "current"
            return .current(
                file: current,
                rootLifetimeID: expectedLifetimeID,
                rootService: state.service
            )
        }
        let missingClassificationIsCurrent = try await fenceAndPruneCatalogFileMissingOnDisk(
            rootID: file.rootID,
            relativePath: current.standardizedRelativePath,
            publishDelta: true,
            expectedLifetimeID: expectedLifetimeID,
            expectedFileID: expectedFileID
        )
        guard !Task.isCancelled,
              missingClassificationIsCurrent,
              let currentState = rootStatesByID[file.rootID],
              currentState.lifetimeID == expectedLifetimeID,
              currentState.service === state.service,
              self.file(rootID: file.rootID, relativePath: current.standardizedRelativePath) == nil
        else {
            outcome = "unavailable"
            return .unavailable
        }
        return .missing
    }

    @discardableResult
    func pruneMissingCatalogFilesForExactMutationLookup(
        _ userPath: String,
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) async -> Bool {
        let trimmed = userPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var candidates: [WorkspaceFileRecord] = []
        func appendCandidate(rootID: UUID, relativePath: String) {
            guard let file = file(rootID: rootID, relativePath: relativePath),
                  !candidates.contains(where: { $0.id == file.id })
            else { return }
            candidates.append(file)
        }
        func appendAbsoluteCandidate(_ path: String) {
            let absolute = StandardizedPath.absolute(path)
            guard let fileID = fileIDsByStandardizedFullPath[absolute], let file = filesByID[fileID],
                  rootsForPathLookup(scope: rootScope).contains(where: { $0.id == file.rootID }),
                  !candidates.contains(where: { $0.id == file.id })
            else { return }
            candidates.append(file)
        }

        let expanded = (trimmed as NSString).expandingTildeInPath
        let standardizedInput = (expanded as NSString).standardizingPath
        let roots = rootRefs(scope: rootScope)
        if standardizedInput.hasPrefix("/") {
            appendAbsoluteCandidate(standardizedInput)
            let pseudoAlias = standardizedInput.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            switch WorkspaceAliasResolver.resolve(userPath: pseudoAlias, roots: roots, options: RootAliasOptions(requireRemainder: true)) {
            case let .prefixed(root, _, remainder):
                appendCandidate(rootID: root.id, relativePath: remainder)
            case .ambiguous, .bareRoot, .notAliasPrefixed:
                break
            }
        } else {
            switch WorkspaceAliasResolver.resolve(userPath: standardizedInput, roots: roots, options: RootAliasOptions(requireRemainder: true)) {
            case let .prefixed(root, _, remainder):
                appendCandidate(rootID: root.id, relativePath: remainder)
            case .ambiguous, .bareRoot, .notAliasPrefixed:
                break
            }
            let relative = StandardizedPath.relative(standardizedInput)
            if !relative.isEmpty {
                for root in roots {
                    appendCandidate(rootID: root.id, relativePath: relative)
                }
            }
        }

        var pruned = false
        for candidate in candidates {
            switch try? await validateCatalogFileStillPresent(candidate) {
            case .current:
                break
            case .missing, .unavailable:
                pruned = true
            case .none:
                break
            }
        }
        return pruned
    }

    /// Returns an exact cataloged file without touching disk. Disk recovery for ignored
    /// files is intentionally reserved for absolute-path misses.
    func lookupCatalogFileForExplicitRequest(
        _ userPath: String,
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) -> WorkspaceExplicitCatalogFileLookupResult {
        lookupCatalogFileForExplicitRequest(
            userPath,
            rootRefs: rootRefs(scope: rootScope)
        )
    }

    func lookupCatalogFileForExplicitRequest(
        _ userPath: String,
        rootRefs roots: [WorkspaceRootRef]
    ) -> WorkspaceExplicitCatalogFileLookupResult {
        #if DEBUG || EDIT_FLOW_PERF
            var exactCatalogLookupOutcome = "noCandidate"
            var exactCatalogLookupRoute = "empty"
            let exactCatalogLookupActorBody = EditFlowPerf.begin(EditFlowPerf.Stage.ReadFile.exactCatalogLookupActorBody)
            defer {
                let dimensions = EditFlowPerf.Dimensions(status: exactCatalogLookupRoute, outcome: exactCatalogLookupOutcome)
                EditFlowPerf.end(
                    EditFlowPerf.Stage.ReadFile.exactCatalogLookupActorBody,
                    exactCatalogLookupActorBody,
                    dimensions
                )
                EditFlowPerf.lifecycleEvent(
                    EditFlowPerf.Lifecycle.ReadFile.exactCatalogLookupResolved,
                    dimensions
                )
            }
        #endif

        let trimmed = userPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .noCandidate }
        guard !StandardizedPath.containsNUL(trimmed) else {
            #if DEBUG || EDIT_FLOW_PERF
                exactCatalogLookupRoute = "blocked"
                exactCatalogLookupOutcome = "blocked"
            #endif
            return .blocked
        }

        let expanded = (trimmed as NSString).expandingTildeInPath
        let standardized = StandardizedPath.absolute(expanded)

        if standardized.hasPrefix("/") {
            #if DEBUG || EDIT_FLOW_PERF
                exactCatalogLookupRoute = "absolute"
            #endif
            guard let root = roots
                .filter({ StandardizedPath.isDescendant(standardized, of: $0.standardizedFullPath) })
                .max(by: { $0.standardizedFullPath.count < $1.standardizedFullPath.count })
            else { return .noCandidate }
            let relativePath = String(standardized.dropFirst(root.standardizedFullPath.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let file = file(rootID: root.id, relativePath: relativePath) else { return .noCandidate }
            #if DEBUG || EDIT_FLOW_PERF
                exactCatalogLookupOutcome = "matched"
            #endif
            return .matched(file)
        }

        switch WorkspaceAliasResolver.resolve(
            userPath: standardized,
            roots: roots,
            options: RootAliasOptions(requireRemainder: true)
        ) {
        case let .prefixed(root, _, remainder):
            #if DEBUG || EDIT_FLOW_PERF
                exactCatalogLookupRoute = "rootAlias"
            #endif
            guard let file = file(rootID: root.id, relativePath: remainder) else { return .noCandidate }
            #if DEBUG || EDIT_FLOW_PERF
                exactCatalogLookupOutcome = "matched"
            #endif
            return .matched(file)
        case .ambiguous:
            #if DEBUG || EDIT_FLOW_PERF
                exactCatalogLookupRoute = "rootAlias"
                exactCatalogLookupOutcome = "ambiguous"
            #endif
            return .ambiguous
        case .bareRoot, .notAliasPrefixed:
            break
        }

        #if DEBUG || EDIT_FLOW_PERF
            exactCatalogLookupRoute = "relative"
        #endif
        let relativePath = StandardizedPath.relative(standardized)
        guard !relativePath.isEmpty,
              relativePath != "..",
              !relativePath.hasPrefix("../")
        else {
            #if DEBUG || EDIT_FLOW_PERF
                exactCatalogLookupOutcome = "blocked"
            #endif
            return .blocked
        }
        let matches = roots.compactMap { file(rootID: $0.id, relativePath: relativePath) }
        guard matches.count <= 1 else {
            #if DEBUG || EDIT_FLOW_PERF
                exactCatalogLookupOutcome = "ambiguous"
            #endif
            return .ambiguous
        }
        guard let match = matches.first else { return .noCandidate }
        #if DEBUG || EDIT_FLOW_PERF
            exactCatalogLookupOutcome = "matched"
        #endif
        return .matched(match)
    }

    package func resolveExactExistingWorkspaceFile(
        _ input: WorkspaceExactFileInput,
        namespace: WorkspaceExactFileNamespace
    ) async throws -> WorkspaceExactExistingFileResolution {
        switch input {
        case let .absolute(path):
            guard let target = exactAbsoluteTarget(path, namespace: namespace) else { return .noCandidate }
            if target.relativePath.isEmpty {
                guard rootStatesByID[target.binding.lookupRoot.id] != nil else { return .claimedMissing }
                return try .directory(exactDirectoryMatch(
                    binding: target.binding,
                    relativePath: target.relativePath,
                    namespace: namespace
                ))
            }
            let candidates = try await exactFileCandidates(
                relativePath: target.relativePath,
                bindings: [target.binding],
                purpose: .qualifiedTargetValidation
            )
            if let directoryBinding = candidates.directoryBindings.first {
                return try .directory(exactDirectoryMatch(
                    binding: directoryBinding,
                    relativePath: target.relativePath,
                    namespace: namespace
                ))
            }
            switch try await materializeSingleExactFile(
                from: candidates,
                relativePath: target.relativePath
            ) {
            case let .materialized(file):
                return try .matched(exactQualifiedExistingFileMatch(
                    file,
                    addressedBinding: target.binding,
                    namespace: namespace
                ))
            case .blocked:
                return .issue(.unresolved(input: path))
            case .noCandidate:
                return .claimedMissing
            case .unavailable:
                return .issue(.unresolved(input: path))
            case .ambiguous:
                throw WorkspaceFileContextStoreError.catalogMaterializationFailed(
                    "An exact absolute path produced multiple candidates: \(path)."
                )
            }

        case let .explicitRoot(alias, relativePath):
            switch exactAliasBinding(alias: alias, namespace: namespace) {
            case let .success(binding):
                let candidates = try await exactFileCandidates(
                    relativePath: relativePath,
                    bindings: [binding],
                    purpose: .qualifiedTargetValidation
                )
                if let directoryBinding = candidates.directoryBindings.first {
                    return try .directory(exactDirectoryMatch(
                        binding: directoryBinding,
                        relativePath: relativePath,
                        namespace: namespace
                    ))
                }
                switch try await materializeSingleExactFile(from: candidates, relativePath: relativePath) {
                case let .materialized(file):
                    return try .matched(exactQualifiedExistingFileMatch(
                        file,
                        addressedBinding: binding,
                        namespace: namespace
                    ))
                case .blocked:
                    return .issue(.unresolved(input: input.renderedPath))
                case .noCandidate:
                    return .claimedMissing
                case .unavailable:
                    return .issue(.unresolved(input: input.renderedPath))
                case .ambiguous:
                    throw WorkspaceFileContextStoreError.catalogMaterializationFailed(
                        "An explicit root path produced multiple candidates: \(input.renderedPath)."
                    )
                }
            case let .failure(issue):
                return .issue(issue)
            }

        case let .relative(relativePath):
            let literalCandidates = try await exactFileCandidates(
                relativePath: relativePath,
                bindings: namespace.rootBindings,
                purpose: .bareRelativeNamespaceClassification
            )
            if literalCandidates.matches.count > 1 {
                return .issue(.ambiguousRootMatch(
                    input: relativePath,
                    candidateRoots: literalCandidates.matches.map(\.binding.preferredClientRoot)
                ))
            }
            if literalCandidates.blocked || literalCandidates.hasUnavailableBinding {
                return .issue(.unresolved(input: relativePath))
            }
            if let literalCandidate = literalCandidates.matches.first {
                switch try await materializeSingleExactFile(
                    from: literalCandidates,
                    relativePath: relativePath
                ) {
                case let .materialized(file):
                    guard let compactedMatch = try await exactNamespaceCompactedExistingFileMatch(
                        file,
                        namespace: namespace
                    ) else {
                        return .issue(.unresolved(input: relativePath))
                    }
                    return .matched(compactedMatch)
                case .blocked:
                    return .issue(.unresolved(input: relativePath))
                case .noCandidate:
                    return .noCandidate
                case .unavailable:
                    return .issue(.unresolved(input: relativePath))
                case .ambiguous:
                    throw WorkspaceFileContextStoreError.catalogMaterializationFailed(
                        "A single literal candidate became ambiguous: \(literalCandidate.binding.lookupRoot.fullPath)."
                    )
                }
            }
            if literalCandidates.directoryBindings.count > 1 {
                return .issue(.ambiguousRootMatch(
                    input: relativePath,
                    candidateRoots: literalCandidates.directoryBindings.map(\.preferredClientRoot)
                ))
            }
            if let directoryBinding = literalCandidates.directoryBindings.first {
                return try .directory(exactDirectoryMatch(
                    binding: directoryBinding,
                    relativePath: relativePath,
                    namespace: namespace
                ))
            }
            if literalCandidates.blocked {
                return .issue(.unresolved(input: relativePath))
            }

            switch WorkspaceAliasResolver.resolve(
                userPath: relativePath,
                roots: namespace.clientRoots,
                options: RootAliasOptions(requireRemainder: true)
            ) {
            case let .prefixed(clientRoot, _, remainder):
                guard let binding = namespace.rootBindings.first(where: {
                    $0.clientRoots.contains(where: { $0.id == clientRoot.id })
                }) else { return .noCandidate }
                let aliasCandidates = try await exactFileCandidates(
                    relativePath: remainder,
                    bindings: [binding],
                    purpose: .qualifiedTargetValidation
                )
                if let directoryBinding = aliasCandidates.directoryBindings.first {
                    return try .directory(exactDirectoryMatch(
                        binding: directoryBinding,
                        relativePath: remainder,
                        namespace: namespace
                    ))
                }
                switch try await materializeSingleExactFile(from: aliasCandidates, relativePath: remainder) {
                case let .materialized(file):
                    return try .matched(exactQualifiedExistingFileMatch(
                        file,
                        addressedBinding: binding,
                        namespace: namespace
                    ))
                case .blocked:
                    return .issue(.unresolved(input: relativePath))
                case .noCandidate:
                    return .noCandidate
                case .unavailable:
                    return .issue(.unresolved(input: relativePath))
                case .ambiguous:
                    throw WorkspaceFileContextStoreError.catalogMaterializationFailed(
                        "One alias binding produced multiple exact candidates: \(binding.lookupRoot.fullPath)."
                    )
                }
            case let .ambiguous(alias, matchingRoots):
                return .issue(.ambiguousAlias(alias: alias, matchingRoots: matchingRoots))
            case .bareRoot, .notAliasPrefixed:
                return .noCandidate
            }
        }
    }

    func exactAbsoluteTarget(
        _ path: String,
        namespace: WorkspaceExactFileNamespace
    ) -> (binding: WorkspaceExactFileNamespace.RootBinding, relativePath: String)? {
        let standardized = StandardizedPath.absolute(path)
        let physicalMatch = namespace.rootBindings
            .filter {
                $0.lookupRole == .projectedPhysical
                    && StandardizedPath.isDescendant(standardized, of: $0.lookupRoot.standardizedFullPath)
            }
            .max { $0.lookupRoot.standardizedFullPath.count < $1.lookupRoot.standardizedFullPath.count }
        if let physicalMatch {
            return (
                physicalMatch,
                relativePath(for: standardized, rootPath: physicalMatch.lookupRoot.standardizedFullPath)
            )
        }

        let clientMatch = namespace.rootBindings.flatMap { binding in
            binding.clientRoots.map { (clientRoot: $0, binding: binding) }
        }
        .filter { StandardizedPath.isDescendant(standardized, of: $0.clientRoot.standardizedFullPath) }
        .max { $0.clientRoot.standardizedFullPath.count < $1.clientRoot.standardizedFullPath.count }
        guard let clientMatch else { return nil }
        return (
            clientMatch.binding,
            relativePath(for: standardized, rootPath: clientMatch.clientRoot.standardizedFullPath)
        )
    }

    func exactAliasBinding(
        alias: String,
        namespace: WorkspaceExactFileNamespace
    ) -> Result<WorkspaceExactFileNamespace.RootBinding, PathResolutionIssue> {
        let matches = namespace.rootBindings.compactMap { binding -> (
            binding: WorkspaceExactFileNamespace.RootBinding,
            roots: [WorkspaceRootRef]
        )? in
            let roots = binding.clientRoots.filter {
                namespace.explicitAlias(clientRootID: $0.id)?.caseInsensitiveCompare(alias) == .orderedSame
            }
            return roots.isEmpty ? nil : (binding, roots)
        }
        guard matches.count <= 1 else {
            return .failure(.ambiguousAlias(
                alias: alias,
                matchingRoots: matches.flatMap(\.roots)
            ))
        }
        guard let match = matches.first else { return .failure(.unresolved(input: alias)) }
        return .success(match.binding)
    }

    func exactDirectoryMatch(
        binding: WorkspaceExactFileNamespace.RootBinding,
        relativePath: String,
        namespace: WorkspaceExactFileNamespace
    ) throws -> WorkspaceExactDirectoryMatch {
        let displayPath: String
        if relativePath.isEmpty {
            displayPath = binding.preferredClientRoot.name
        } else if namespace.clientRoots.count == 1 {
            displayPath = relativePath
        } else {
            guard let alias = namespace.explicitAlias(clientRootID: binding.preferredClientRoot.id) else {
                throw WorkspaceFileContextStoreError.exactFileNamespaceMissingAlias(binding.preferredClientRoot.id)
            }
            displayPath = "\(alias)//\(relativePath)"
        }
        return WorkspaceExactDirectoryMatch(
            lookupRoot: binding.lookupRoot,
            relativePath: relativePath,
            displayPath: displayPath
        )
    }

    struct ExactFileCandidate {
        let binding: WorkspaceExactFileNamespace.RootBinding
        let rootLifetimeID: UUID
        let rootService: FileSystemService
        let file: WorkspaceFileRecord?
    }

    enum ExactFileDiskPathState: Equatable {
        case regularFile
        case directory
        case missingOrOther
    }

    struct ExactFileBindingObservation {
        let rootID: UUID
        let rootLifetimeID: UUID
        let rootService: FileSystemService
        let catalogFileID: UUID?
        let catalogFileFullPath: String?
        let diskPathState: ExactFileDiskPathState
    }

    struct ExactFileCandidates {
        let matches: [ExactFileCandidate]
        let blocked: Bool
        let hasUnavailableBinding: Bool
        let directoryBindings: [WorkspaceExactFileNamespace.RootBinding]
        let bindingObservations: [ExactFileBindingObservation]
    }

    enum ExactFileCandidatePurpose: String {
        case qualifiedTargetValidation
        case bareRelativeNamespaceClassification
        case canonicalCompaction
    }

    #if DEBUG
        enum ExactFileSuspensionPoint {
            case catalogValidation
            case catalogValidationResult
            case candidateEligibility
            case candidateObservation
            case explicitMaterializationEligibility
            case candidateMissingFilePrune
            case missingFilePruneFence
            case explicitManagedRegistration
            case codemapCleanupWait
            case canonicalCompactionRevalidation
        }
    #endif

    func exactFileCandidates(
        relativePath: String,
        bindings: [WorkspaceExactFileNamespace.RootBinding],
        purpose: ExactFileCandidatePurpose
    ) async throws -> ExactFileCandidates {
        var matches: [ExactFileCandidate] = []
        var blocked = false
        var hasUnavailableBinding = false
        var directoryBindings: [WorkspaceExactFileNamespace.RootBinding] = []
        var bindingObservations: [ExactFileBindingObservation] = []
        for (serialPosition, binding) in bindings.enumerated() {
            #if DEBUG
                if let gate = exactFileGateForTesting,
                   case let .candidateProbe(gatePurpose, gateRootID, gateSerialPosition) = gate.target,
                   gatePurpose == purpose,
                   gateRootID == binding.lookupRoot.id,
                   gateSerialPosition == serialPosition
                {
                    await gate.wait()
                }
            #endif
            try Task.checkCancellation()
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                EditFlowPerf.Dimensions(
                    runPurpose: purpose.rawValue,
                    status: "bindingProbeBegan",
                    rootToken: rootStatesByID[binding.lookupRoot.id]?.service.diagnosticRootToken.uuidString,
                    serialPosition: serialPosition
                )
            )
            var didEndBindingProbe = false
            func endBindingProbe(outcome: String, rootToken: String? = nil) {
                guard !didEndBindingProbe else { return }
                didEndBindingProbe = true
                EditFlowPerf.lifecycleEvent(
                    EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                    EditFlowPerf.Dimensions(
                        runPurpose: purpose.rawValue,
                        status: "bindingProbeEnded",
                        outcome: outcome,
                        rootToken: rootToken,
                        serialPosition: serialPosition
                    )
                )
            }
            defer {
                endBindingProbe(
                    outcome: Task.isCancelled ? "cancelled" : "unavailable",
                    rootToken: rootStatesByID[binding.lookupRoot.id]?.service.diagnosticRootToken.uuidString
                )
            }
            if let candidate = file(rootID: binding.lookupRoot.id, relativePath: relativePath) {
                EditFlowPerf.lifecycleEvent(
                    EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                    EditFlowPerf.Dimensions(
                        runPurpose: purpose.rawValue,
                        status: "catalogValidationBegan",
                        rootToken: rootStatesByID[binding.lookupRoot.id]?.service.diagnosticRootToken.uuidString,
                        serialPosition: serialPosition
                    )
                )
                let validation = try await validateCatalogFileStillPresent(candidate)
                #if DEBUG
                    await awaitExactFileSuspensionGateForTesting(
                        point: .catalogValidationResult,
                        rootID: binding.lookupRoot.id
                    )
                #endif
                try Task.checkCancellation()
                let currentState = rootStatesByID[binding.lookupRoot.id]
                EditFlowPerf.lifecycleEvent(
                    EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                    EditFlowPerf.Dimensions(
                        runPurpose: purpose.rawValue,
                        status: "catalogValidationEnded",
                        outcome: {
                            switch validation {
                            case .current: "current"
                            case .missing: "missing"
                            case .unavailable: "unavailable"
                            }
                        }(),
                        rootToken: currentState?.service.diagnosticRootToken.uuidString,
                        serialPosition: serialPosition
                    )
                )
                switch validation {
                case let .current(current, validatedLifetimeID, validatedService):
                    guard let currentState,
                          currentState.lifetimeID == validatedLifetimeID,
                          currentState.service === validatedService,
                          let currentRecord = file(
                              rootID: current.rootID,
                              relativePath: current.standardizedRelativePath
                          ),
                          currentRecord.id == current.id,
                          currentRecord.standardizedFullPath == current.standardizedFullPath
                    else {
                        hasUnavailableBinding = true
                        endBindingProbe(outcome: "unavailable")
                        continue
                    }
                    guard let observation = try await exactFileBindingObservation(
                        binding: binding,
                        relativePath: relativePath,
                        state: currentState
                    ) else {
                        hasUnavailableBinding = true
                        continue
                    }
                    bindingObservations.append(observation)
                    matches.append(ExactFileCandidate(
                        binding: binding,
                        rootLifetimeID: validatedLifetimeID,
                        rootService: validatedService,
                        file: current
                    ))
                    endBindingProbe(
                        outcome: "catalogCurrent",
                        rootToken: currentState.service.diagnosticRootToken.uuidString
                    )
                    continue
                case .unavailable:
                    hasUnavailableBinding = true
                    endBindingProbe(outcome: "unavailable")
                    continue
                case .missing:
                    break
                }
            }
            guard let state = rootStatesByID[binding.lookupRoot.id] else {
                hasUnavailableBinding = true
                endBindingProbe(outcome: "unavailable")
                continue
            }
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                EditFlowPerf.Dimensions(
                    runPurpose: purpose.rawValue,
                    status: "eligibilityBegan",
                    rootToken: state.service.diagnosticRootToken.uuidString,
                    serialPosition: serialPosition
                )
            )
            let expectedLifetimeID = state.lifetimeID
            let eligibility = try await state.service.cancellationResponsiveCatalogRegularFileEligibility(relativePath: relativePath)
            #if DEBUG
                await awaitExactFileSuspensionGateForTesting(
                    point: .candidateEligibility,
                    rootID: binding.lookupRoot.id
                )
            #endif
            try Task.checkCancellation()
            guard let currentState = rootStatesByID[binding.lookupRoot.id],
                  currentState.lifetimeID == expectedLifetimeID,
                  currentState.service === state.service
            else {
                hasUnavailableBinding = true
                EditFlowPerf.lifecycleEvent(
                    EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                    EditFlowPerf.Dimensions(
                        runPurpose: purpose.rawValue,
                        status: "eligibilityEnded",
                        outcome: "unavailable",
                        serialPosition: serialPosition
                    )
                )
                endBindingProbe(outcome: "unavailable")
                continue
            }
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                EditFlowPerf.Dimensions(
                    runPurpose: purpose.rawValue,
                    status: "eligibilityEnded",
                    outcome: {
                        switch eligibility {
                        case .eligible: "eligible"
                        case .ineligible(.ignored): "ignored"
                        case .ineligible(.missingOrDirectory): "missingOrDirectory"
                        case .ineligible: "ineligible"
                        }
                    }(),
                    rootToken: currentState.service.diagnosticRootToken.uuidString,
                    serialPosition: serialPosition
                )
            )
            switch eligibility {
            case .eligible:
                guard let probed = try await exactFileCandidateAfterEligibility(
                    binding: binding,
                    relativePath: relativePath,
                    state: currentState
                ) else {
                    hasUnavailableBinding = true
                    continue
                }
                bindingObservations.append(probed.observation)
                matches.append(probed.candidate)
                endBindingProbe(
                    outcome: "eligible",
                    rootToken: currentState.service.diagnosticRootToken.uuidString
                )
            case .ineligible(.ignored):
                guard let probed = try await exactFileCandidateAfterEligibility(
                    binding: binding,
                    relativePath: relativePath,
                    state: currentState
                ) else {
                    hasUnavailableBinding = true
                    continue
                }
                bindingObservations.append(probed.observation)
                matches.append(probed.candidate)
                endBindingProbe(
                    outcome: "ignored",
                    rootToken: currentState.service.diagnosticRootToken.uuidString
                )
            case .ineligible(.missingOrDirectory):
                guard file(rootID: binding.lookupRoot.id, relativePath: relativePath) == nil else {
                    hasUnavailableBinding = true
                    continue
                }
                EditFlowPerf.lifecycleEvent(
                    EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                    EditFlowPerf.Dimensions(
                        runPurpose: purpose.rawValue,
                        status: "missingFilePruneBegan",
                        rootToken: currentState.service.diagnosticRootToken.uuidString,
                        serialPosition: serialPosition
                    )
                )
                let missingClassificationIsCurrent = try await fenceAndPruneCatalogFileMissingOnDisk(
                    rootID: binding.lookupRoot.id,
                    relativePath: relativePath,
                    publishDelta: true,
                    expectedLifetimeID: expectedLifetimeID,
                    requireCatalogFileAbsent: true
                )
                #if DEBUG
                    await awaitExactFileSuspensionGateForTesting(
                        point: .candidateMissingFilePrune,
                        rootID: binding.lookupRoot.id
                    )
                #endif
                try Task.checkCancellation()
                let stateAfterPrune: RootState? = rootStatesByID[binding.lookupRoot.id].flatMap { currentState in
                    guard missingClassificationIsCurrent,
                          currentState.lifetimeID == expectedLifetimeID,
                          currentState.service === state.service,
                          file(rootID: binding.lookupRoot.id, relativePath: relativePath) == nil
                    else { return nil }
                    return currentState
                }
                EditFlowPerf.lifecycleEvent(
                    EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                    EditFlowPerf.Dimensions(
                        runPurpose: purpose.rawValue,
                        status: "missingFilePruneEnded",
                        outcome: stateAfterPrune == nil ? "unavailable" : "completed",
                        rootToken: stateAfterPrune?.service.diagnosticRootToken.uuidString,
                        serialPosition: serialPosition
                    )
                )
                if let stateAfterPrune {
                    guard let observation = try await exactFileBindingObservation(
                        binding: binding,
                        relativePath: relativePath,
                        state: stateAfterPrune
                    ) else {
                        hasUnavailableBinding = true
                        continue
                    }
                    bindingObservations.append(observation)
                    if observation.diskPathState == .directory {
                        directoryBindings.append(binding)
                    }
                } else {
                    hasUnavailableBinding = true
                }
                endBindingProbe(
                    outcome: stateAfterPrune == nil ? "unavailable" : "missingOrDirectory",
                    rootToken: stateAfterPrune?.service.diagnosticRootToken.uuidString
                )
            case .ineligible:
                guard file(rootID: binding.lookupRoot.id, relativePath: relativePath) == nil else {
                    hasUnavailableBinding = true
                    continue
                }
                guard let observation = try await exactFileBindingObservation(
                    binding: binding,
                    relativePath: relativePath,
                    state: currentState
                ) else {
                    hasUnavailableBinding = true
                    continue
                }
                bindingObservations.append(observation)
                blocked = true
                endBindingProbe(
                    outcome: "ineligible",
                    rootToken: currentState.service.diagnosticRootToken.uuidString
                )
            }
        }
        return ExactFileCandidates(
            matches: matches,
            blocked: blocked,
            hasUnavailableBinding: hasUnavailableBinding,
            directoryBindings: directoryBindings,
            bindingObservations: bindingObservations
        )
    }

    /// A catalog publication while probing an uncatalogued path is progress, not a root
    /// replacement. Adopt it only after the ordinary catalog-present disk validation, under
    /// the original root lifetime/service. There is no retry across record or root turnover.
    func publishedExactFileCandidate(
        binding: WorkspaceExactFileNamespace.RootBinding,
        relativePath: String,
        state: RootState
    ) async throws -> (candidate: ExactFileCandidate, observation: ExactFileBindingObservation)? {
        guard let currentState = rootStatesByID[binding.lookupRoot.id],
              currentState.lifetimeID == state.lifetimeID,
              currentState.service === state.service,
              let published = file(rootID: binding.lookupRoot.id, relativePath: relativePath)
        else { return nil }
        let validation = try await validateCatalogFileStillPresent(published)
        try Task.checkCancellation()
        guard case let .current(validated, lifetimeID, service) = validation,
              lifetimeID == state.lifetimeID,
              service === state.service,
              let observation = try await exactFileBindingObservation(
                  binding: binding, relativePath: relativePath, state: state
              ),
              observation.catalogFileID == validated.id,
              observation.catalogFileFullPath == validated.standardizedFullPath,
              observation.diskPathState == .regularFile
        else { return nil }
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
            correlation: EditFlowPerf.currentLifecycleCorrelation,
            EditFlowPerf.Dimensions(runPurpose: "catalogPublicationValidation", status: "catalogPublishedDuringProbe", rootToken: service.diagnosticRootToken.uuidString)
        )
        return (
            ExactFileCandidate(binding: binding, rootLifetimeID: lifetimeID, rootService: service, file: validated),
            observation
        )
    }

    func exactFileCandidateAfterEligibility(
        binding: WorkspaceExactFileNamespace.RootBinding,
        relativePath: String,
        state: RootState
    ) async throws -> (candidate: ExactFileCandidate, observation: ExactFileBindingObservation)? {
        if file(rootID: binding.lookupRoot.id, relativePath: relativePath) != nil {
            return try await publishedExactFileCandidate(binding: binding, relativePath: relativePath, state: state)
        }
        let observation = try await exactFileBindingObservation(binding: binding, relativePath: relativePath, state: state)
        // Publication may also arrive during the observation's physical path-state read.
        if file(rootID: binding.lookupRoot.id, relativePath: relativePath) != nil {
            return try await publishedExactFileCandidate(binding: binding, relativePath: relativePath, state: state)
        }
        guard let observation, observation.catalogFileID == nil else { return nil }
        return (
            ExactFileCandidate(binding: binding, rootLifetimeID: state.lifetimeID, rootService: state.service, file: nil),
            observation
        )
    }

    func exactFileBindingObservation(
        binding: WorkspaceExactFileNamespace.RootBinding,
        relativePath: String,
        state: RootState
    ) async throws -> ExactFileBindingObservation? {
        let catalogFile = file(rootID: binding.lookupRoot.id, relativePath: relativePath)
        let physicalState = try await state.service.cancellationResponsiveCatalogPathState(relativePath: relativePath)
        #if DEBUG
            await awaitExactFileSuspensionGateForTesting(point: .candidateObservation, rootID: binding.lookupRoot.id)
        #endif
        try Task.checkCancellation()
        let currentFile = file(rootID: binding.lookupRoot.id, relativePath: relativePath)
        guard let currentState = rootStatesByID[binding.lookupRoot.id],
              currentState.lifetimeID == state.lifetimeID,
              currentState.service === state.service,
              currentFile?.id == catalogFile?.id,
              currentFile?.standardizedFullPath == catalogFile?.standardizedFullPath
        else { return nil }
        let diskPathState: ExactFileDiskPathState = switch physicalState {
        case .regularFile: .regularFile
        case .directory: .directory
        case .missingOrOther: .missingOrOther
        }
        return ExactFileBindingObservation(
            rootID: binding.lookupRoot.id,
            rootLifetimeID: state.lifetimeID,
            rootService: state.service,
            catalogFileID: catalogFile?.id,
            catalogFileFullPath: catalogFile?.standardizedFullPath,
            diskPathState: diskPathState
        )
    }

    func exactFileBindingObservationsAreCurrent(
        _ observations: [ExactFileBindingObservation],
        relativePath: String,
        bindings: [WorkspaceExactFileNamespace.RootBinding]
    ) async throws -> Bool {
        guard observations.count == bindings.count else { return false }
        for (binding, observation) in zip(bindings, observations) {
            #if DEBUG
                await awaitExactFileSuspensionGateForTesting(
                    point: .canonicalCompactionRevalidation,
                    rootID: observation.rootID
                )
            #endif
            guard observation.rootID == binding.lookupRoot.id,
                  let state = rootStatesByID[observation.rootID],
                  state.lifetimeID == observation.rootLifetimeID,
                  state.service === observation.rootService
            else { return false }
            guard let current = try await exactFileBindingObservation(
                binding: binding,
                relativePath: relativePath,
                state: state
            ), current.catalogFileID == observation.catalogFileID,
            current.catalogFileFullPath == observation.catalogFileFullPath,
            current.diskPathState == observation.diskPathState
            else { return false }
        }
        // Later physical probes may suspend; revalidate all actor-owned identities together.
        return observations.allSatisfy { observation in
            let currentFile = file(rootID: observation.rootID, relativePath: relativePath)
            return rootStatesByID[observation.rootID].map {
                $0.lifetimeID == observation.rootLifetimeID && $0.service === observation.rootService
            } == true && currentFile?.id == observation.catalogFileID
                && currentFile?.standardizedFullPath == observation.catalogFileFullPath
        }
    }

    enum ExactFileMaterializationResult {
        case materialized(WorkspaceFileRecord)
        case noCandidate
        case blocked
        case ambiguous
        case unavailable
    }

    func materializeSingleExactFile(
        from candidates: ExactFileCandidates,
        relativePath: String
    ) async throws -> ExactFileMaterializationResult {
        guard !candidates.hasUnavailableBinding else { return .unavailable }
        guard candidates.matches.count <= 1 else { return .ambiguous }
        guard let candidate = candidates.matches.first else {
            return candidates.blocked ? .blocked : .noCandidate
        }
        guard let currentState = rootStatesByID[candidate.binding.lookupRoot.id],
              currentState.lifetimeID == candidate.rootLifetimeID,
              currentState.service === candidate.rootService
        else { return .unavailable }
        if let file = candidate.file {
            guard let currentFile = self.file(
                rootID: file.rootID,
                relativePath: file.standardizedRelativePath
            ),
                currentFile.id == file.id,
                currentFile.standardizedFullPath == file.standardizedFullPath
            else { return .unavailable }
            return .materialized(file)
        }
        let physicalPath = StandardizedPath.join(
            standardizedRoot: candidate.binding.lookupRoot.standardizedFullPath,
            standardizedRelativePath: relativePath
        )
        let result = try await materializeExplicitlyRequestedFile(
            physicalPath,
            rootRefs: [candidate.binding.lookupRoot],
            expectedRootLifetimeIDs: [candidate.binding.lookupRoot.id: candidate.rootLifetimeID]
        )
        try Task.checkCancellation()
        guard let currentState = rootStatesByID[candidate.binding.lookupRoot.id],
              currentState.lifetimeID == candidate.rootLifetimeID,
              currentState.service === candidate.rootService
        else { return .unavailable }
        switch result {
        case let .materialized(file):
            guard let currentFile = self.file(
                rootID: file.rootID,
                relativePath: file.standardizedRelativePath
            ),
                currentFile.id == file.id,
                currentFile.standardizedFullPath == file.standardizedFullPath
            else { return .unavailable }
            return .materialized(file)
        case .noCandidate:
            return .noCandidate
        case .blocked:
            return .blocked
        case .ambiguous:
            return .ambiguous
        case .unavailable:
            // Materialization also suspends with an absent-catalog precondition. If a
            // watcher or another explicit reader published the file meanwhile, validate
            // that record instead of treating benign publication as lost authority.
            guard let published = try await publishedExactFileCandidate(
                binding: candidate.binding, relativePath: relativePath, state: currentState
            ), let file = published.candidate.file else { return .unavailable }
            return .materialized(file)
        }
    }

    func exactQualifiedExistingFileMatch(
        _ file: WorkspaceFileRecord,
        addressedBinding: WorkspaceExactFileNamespace.RootBinding,
        namespace: WorkspaceExactFileNamespace
    ) throws -> WorkspaceExactExistingFileMatch {
        guard addressedBinding.lookupRoot.id == file.rootID else {
            throw WorkspaceFileContextStoreError.exactFileNamespaceMissingRoot(file.rootID)
        }
        guard let namespaceBinding = namespace.binding(lookupRootID: file.rootID),
              namespaceBinding == addressedBinding
        else {
            throw WorkspaceFileContextStoreError.exactFileNamespaceMissingRoot(file.rootID)
        }

        // Multi-binding namespaces need a binding-explicit replay token; the addressed
        // binding already establishes identity, so canonicalization must not consult peers.
        if namespace.rootBindings.count == 1,
           namespace.rootBindings[0].lookupRoot.id == file.rootID,
           namespace.binding(lookupRootID: file.rootID) == namespace.rootBindings[0],
           exactRelativeTokenIsStructurallySafe(file, namespace: namespace)
        {
            return WorkspaceExactExistingFileMatch(file: file, canonicalPath: file.standardizedRelativePath)
        }
        return try exactExplicitExistingFileMatch(file, binding: namespaceBinding, namespace: namespace)
    }

    func exactRelativeTokenIsStructurallySafe(
        _ file: WorkspaceFileRecord,
        namespace: WorkspaceExactFileNamespace
    ) -> Bool {
        let relativePathUsesAliasFallback = switch WorkspaceAliasResolver.resolve(
            userPath: file.standardizedRelativePath,
            roots: namespace.clientRoots,
            options: RootAliasOptions(requireRemainder: true)
        ) {
        case .prefixed:
            true
        case .ambiguous, .bareRoot, .notAliasPrefixed:
            false
        }
        let relativePathRoundTrips = try? WorkspaceExactFileInput.parse(file.standardizedRelativePath)
            == .relative(file.standardizedRelativePath)
        return !relativePathUsesAliasFallback && relativePathRoundTrips == true
    }

    func exactNamespaceCompactedExistingFileMatch(
        _ file: WorkspaceFileRecord,
        namespace: WorkspaceExactFileNamespace
    ) async throws -> WorkspaceExactExistingFileMatch? {
        guard let initialState = rootStatesByID[file.rootID],
              let initialRecord = self.file(rootID: file.rootID, relativePath: file.standardizedRelativePath),
              initialRecord.id == file.id,
              initialRecord.standardizedFullPath == file.standardizedFullPath
        else { return nil }
        let expectedLifetimeID = initialState.lifetimeID
        let candidates = try await exactFileCandidates(
            relativePath: file.standardizedRelativePath,
            bindings: namespace.rootBindings,
            purpose: .canonicalCompaction
        )
        try Task.checkCancellation()
        guard let currentState = rootStatesByID[file.rootID],
              currentState.lifetimeID == expectedLifetimeID,
              currentState.service === initialState.service,
              let currentRecord = self.file(rootID: file.rootID, relativePath: file.standardizedRelativePath),
              currentRecord.id == file.id,
              currentRecord.standardizedFullPath == file.standardizedFullPath
        else { return nil }
        var canUseRelativeToken = false
        if candidates.matches.count == 1,
           candidates.matches[0].file?.id == file.id,
           !candidates.blocked,
           !candidates.hasUnavailableBinding,
           try await exactFileBindingObservationsAreCurrent(
               candidates.bindingObservations,
               relativePath: file.standardizedRelativePath,
               bindings: namespace.rootBindings
           ),
           exactRelativeTokenIsStructurallySafe(file, namespace: namespace)
        {
            canUseRelativeToken = true
        }
        // Observation revalidation suspends. Its failure may represent target turnover,
        // not merely a peer collision that can safely fall back to an explicit token.
        try Task.checkCancellation()
        guard let finalState = rootStatesByID[file.rootID],
              finalState.lifetimeID == expectedLifetimeID,
              finalState.service === initialState.service,
              let finalRecord = self.file(rootID: file.rootID, relativePath: file.standardizedRelativePath),
              finalRecord.id == file.id,
              finalRecord.standardizedFullPath == file.standardizedFullPath
        else { return nil }
        if canUseRelativeToken {
            return WorkspaceExactExistingFileMatch(file: file, canonicalPath: file.standardizedRelativePath)
        }
        guard let binding = namespace.binding(lookupRootID: file.rootID) else {
            throw WorkspaceFileContextStoreError.exactFileNamespaceMissingRoot(file.rootID)
        }
        return try exactExplicitExistingFileMatch(file, binding: binding, namespace: namespace)
    }

    func exactExplicitExistingFileMatch(
        _ file: WorkspaceFileRecord,
        binding: WorkspaceExactFileNamespace.RootBinding,
        namespace: WorkspaceExactFileNamespace
    ) throws -> WorkspaceExactExistingFileMatch {
        guard binding.lookupRoot.id == file.rootID else {
            throw WorkspaceFileContextStoreError.exactFileNamespaceMissingRoot(file.rootID)
        }
        guard let alias = namespace.explicitAlias(clientRootID: binding.preferredClientRoot.id) else {
            throw WorkspaceFileContextStoreError.exactFileNamespaceMissingAlias(binding.preferredClientRoot.id)
        }
        return WorkspaceExactExistingFileMatch(
            file: file,
            canonicalPath: "\(alias)//\(file.standardizedRelativePath)"
        )
    }

    // Resolves an exact file path that the caller explicitly requested, even when
    // discovery policy hides it. Ignore rules remain discovery filters: background scans,
    // replay, tree rendering, search, and fuzzy matching still skip managed-only files.
}
