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
    func materializeExplicitlyRequestedFile(
        _ userPath: String,
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) async throws -> WorkspaceExplicitFileMaterializationResult {
        try await materializeExplicitlyRequestedFile(
            userPath,
            rootRefs: rootRefs(scope: rootScope)
        )
    }

    func materializeExplicitlyRequestedFile(
        _ userPath: String,
        rootRefs roots: [WorkspaceRootRef],
        expectedRootLifetimeIDs: [UUID: UUID]? = nil
    ) async throws -> WorkspaceExplicitFileMaterializationResult {
        let lifecycleCorrelation = EditFlowPerf.currentLifecycleCorrelation
        var diagnosticRootToken: UUID?
        var terminalOutcome: String?
        func setTerminalOutcome(_ outcome: @autoclosure () -> String) {
            guard lifecycleCorrelation != nil else { return }
            terminalOutcome = outcome()
        }
        func setDiagnosticRootToken(_ rootToken: UUID) {
            guard lifecycleCorrelation != nil else { return }
            diagnosticRootToken = rootToken
        }
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
            correlation: lifecycleCorrelation,
            EditFlowPerf.Dimensions(runPurpose: "explicitMaterialization", status: "materializationBegan")
        )
        defer {
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    runPurpose: "explicitMaterialization",
                    status: "materializationEnded",
                    outcome: terminalOutcome ?? "error",
                    rootToken: diagnosticRootToken?.uuidString
                )
            )
        }
        let trimmed = userPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            setTerminalOutcome("noCandidate")
            return .noCandidate
        }
        guard !StandardizedPath.containsNUL(trimmed) else {
            setTerminalOutcome("blocked")
            return .blocked
        }
        guard (trimmed as NSString).expandingTildeInPath.hasPrefix("/") else {
            setTerminalOutcome("noCandidate")
            return .noCandidate
        }

        let candidates: [(rootID: UUID, relativePath: String)]
        switch explicitDiskLookupCandidates(for: trimmed, rootRefs: roots) {
        case let .candidates(resolvedCandidates):
            candidates = resolvedCandidates
        case .ambiguousAlias:
            setTerminalOutcome("ambiguous")
            return .ambiguous
        }
        var materializable: [(
            rootID: UUID,
            relativePath: String,
            lifetimeID: UUID,
            service: FileSystemService,
            eligibility: CatalogRegularFileEligibility,
            policyIdentity: WorkspaceRootCatalogPolicyIdentity,
            ignoreRulesRevision: UInt64
        )] = []
        var foundBlockedCandidate = false
        var foundUnavailableCandidate = false
        for (serialPosition, candidate) in candidates.enumerated() {
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    runPurpose: "explicitMaterialization",
                    status: "candidateEligibilityBegan",
                    rootToken: rootStatesByID[candidate.rootID]?.service.diagnosticRootToken.uuidString,
                    serialPosition: serialPosition
                )
            )
            guard let state = rootStatesByID[candidate.rootID],
                  expectedRootLifetimeIDs?[candidate.rootID].map({ $0 == state.lifetimeID }) ?? true
            else {
                foundUnavailableCandidate = true
                EditFlowPerf.lifecycleEvent(
                    EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                    correlation: lifecycleCorrelation,
                    EditFlowPerf.Dimensions(
                        runPurpose: "explicitMaterialization",
                        status: "candidateEligibilityEnded",
                        outcome: "unavailable",
                        serialPosition: serialPosition
                    )
                )
                continue
            }
            let expectedLifetimeID = state.lifetimeID
            let evidence = try await state.service.cancellationResponsiveCatalogRegularFileEligibilityWithPolicy(relativePath: candidate.relativePath)
            let eligibility = evidence.eligibility
            #if DEBUG
                await awaitExactFileSuspensionGateForTesting(point: .explicitMaterializationEligibility, rootID: candidate.rootID)
            #endif
            try Task.checkCancellation()
            guard let currentState = rootStatesByID[candidate.rootID],
                  currentState.lifetimeID == expectedLifetimeID,
                  currentState.service === state.service,
                  file(rootID: candidate.rootID, relativePath: candidate.relativePath) == nil
            else {
                foundUnavailableCandidate = true
                EditFlowPerf.lifecycleEvent(
                    EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                    correlation: lifecycleCorrelation,
                    EditFlowPerf.Dimensions(
                        runPurpose: "explicitMaterialization",
                        status: "candidateEligibilityEnded",
                        outcome: "unavailable",
                        serialPosition: serialPosition
                    )
                )
                continue
            }
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    runPurpose: "explicitMaterialization",
                    status: "candidateEligibilityEnded",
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
            case .eligible, .ineligible(.ignored):
                materializable.append((candidate.rootID, candidate.relativePath, expectedLifetimeID, state.service, evidence.eligibility, evidence.policyIdentity, evidence.ignoreRulesRevision))
            case .ineligible(.missingOrDirectory):
                EditFlowPerf.lifecycleEvent(
                    EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                    correlation: lifecycleCorrelation,
                    EditFlowPerf.Dimensions(
                        runPurpose: "explicitMaterialization",
                        status: "candidateMissingFilePruneBegan",
                        rootToken: currentState.service.diagnosticRootToken.uuidString,
                        serialPosition: serialPosition
                    )
                )
                let missingClassificationIsCurrent = try await fenceAndPruneCatalogFileMissingOnDisk(
                    rootID: candidate.rootID,
                    relativePath: candidate.relativePath,
                    publishDelta: true,
                    expectedLifetimeID: expectedLifetimeID,
                    requireCatalogFileAbsent: true
                )
                try Task.checkCancellation()
                let stateAfterPrune: RootState? = rootStatesByID[candidate.rootID].flatMap { currentState in
                    guard missingClassificationIsCurrent,
                          currentState.lifetimeID == expectedLifetimeID,
                          currentState.service === state.service,
                          file(rootID: candidate.rootID, relativePath: candidate.relativePath) == nil
                    else { return nil }
                    return currentState
                }
                if stateAfterPrune == nil {
                    foundUnavailableCandidate = true
                }
                EditFlowPerf.lifecycleEvent(
                    EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                    correlation: lifecycleCorrelation,
                    EditFlowPerf.Dimensions(
                        runPurpose: "explicitMaterialization",
                        status: "candidateMissingFilePruneEnded",
                        outcome: stateAfterPrune == nil ? "unavailable" : "completed",
                        rootToken: stateAfterPrune?.service.diagnosticRootToken.uuidString,
                        serialPosition: serialPosition
                    )
                )
                continue
            case .ineligible:
                foundBlockedCandidate = true
            }
        }
        guard materializable.count <= 1 else {
            setTerminalOutcome("ambiguous")
            return .ambiguous
        }
        guard let candidate = materializable.first,
              let state = rootStatesByID[candidate.rootID],
              state.lifetimeID == candidate.lifetimeID,
              state.service === candidate.service,
              file(rootID: candidate.rootID, relativePath: candidate.relativePath) == nil
        else {
            let unavailable = foundUnavailableCandidate || !materializable.isEmpty
            setTerminalOutcome(unavailable ? "unavailable" : foundBlockedCandidate ? "blocked" : "noCandidate")
            return unavailable ? .unavailable : foundBlockedCandidate ? .blocked : .noCandidate
        }
        setDiagnosticRootToken(state.service.diagnosticRootToken)
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
            correlation: lifecycleCorrelation,
            EditFlowPerf.Dimensions(
                runPurpose: "explicitMaterialization",
                status: "managedRegistrationBegan",
                rootToken: state.service.diagnosticRootToken.uuidString
            )
        )
        let registration = try await state.service.beginExplicitlyManagedRegularFileRegistration(
            relativePath: candidate.relativePath,
            validatedEligibility: candidate.eligibility,
            policyIdentity: candidate.policyIdentity,
            ignoreRulesRevision: candidate.ignoreRulesRevision
        )
        let registeredEligibility = registration.eligibility
        var pendingRegistrationToken = registration.token
        #if DEBUG
            await awaitExactFileSuspensionGateForTesting(
                point: .explicitManagedRegistration,
                rootID: candidate.rootID
            )
        #endif
        if Task.isCancelled {
            if let pendingRegistrationToken {
                _ = await candidate.service.rollbackExplicitlyManagedRegularFileRegistration(
                    pendingRegistrationToken
                )
            }
            throw CancellationError()
        }
        guard let currentState = rootStatesByID[candidate.rootID],
              currentState.lifetimeID == candidate.lifetimeID,
              currentState.service === candidate.service,
              file(rootID: candidate.rootID, relativePath: candidate.relativePath) == nil
        else {
            if let pendingRegistrationToken {
                _ = await candidate.service.rollbackExplicitlyManagedRegularFileRegistration(
                    pendingRegistrationToken
                )
            }
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    runPurpose: "explicitMaterialization",
                    status: "managedRegistrationEnded",
                    outcome: "unavailable"
                )
            )
            setTerminalOutcome("unavailable")
            return .unavailable
        }
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
            correlation: lifecycleCorrelation,
            EditFlowPerf.Dimensions(
                runPurpose: "explicitMaterialization",
                status: "managedRegistrationEnded",
                outcome: {
                    switch registeredEligibility {
                    case .eligible: "eligible"
                    case .ineligible(.ignored): "ignored"
                    case .ineligible(.missingOrDirectory): "missingOrDirectory"
                    case .ineligible: "ineligible"
                    }
                }(),
                rootToken: currentState.service.diagnosticRootToken.uuidString
            )
        )
        var managedOnly: Bool
        switch registeredEligibility {
        case .eligible:
            managedOnly = false
        case .ineligible(.ignored):
            managedOnly = true
        case .ineligible(.missingOrDirectory):
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    runPurpose: "explicitMaterialization",
                    status: "missingFilePruneBegan",
                    rootToken: currentState.service.diagnosticRootToken.uuidString
                )
            )
            let missingClassificationIsCurrent = try await fenceAndPruneCatalogFileMissingOnDisk(
                rootID: candidate.rootID,
                relativePath: candidate.relativePath,
                publishDelta: true,
                expectedLifetimeID: candidate.lifetimeID,
                requireCatalogFileAbsent: true
            )
            if Task.isCancelled {
                if let pendingRegistrationToken {
                    _ = await candidate.service.rollbackExplicitlyManagedRegularFileRegistration(
                        pendingRegistrationToken
                    )
                }
                throw CancellationError()
            }
            let stateAfterPrune: RootState? = rootStatesByID[candidate.rootID].flatMap { state in
                guard missingClassificationIsCurrent,
                      state.lifetimeID == candidate.lifetimeID,
                      state.service === candidate.service,
                      file(rootID: candidate.rootID, relativePath: candidate.relativePath) == nil
                else { return nil }
                return state
            }
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    runPurpose: "explicitMaterialization",
                    status: "missingFilePruneEnded",
                    outcome: stateAfterPrune == nil ? "unavailable" : "completed",
                    rootToken: stateAfterPrune?.service.diagnosticRootToken.uuidString
                )
            )
            guard stateAfterPrune != nil else {
                if let pendingRegistrationToken {
                    _ = await candidate.service.rollbackExplicitlyManagedRegularFileRegistration(
                        pendingRegistrationToken
                    )
                }
                setTerminalOutcome("unavailable")
                return .unavailable
            }
            if let pendingRegistrationToken {
                _ = await candidate.service.rollbackExplicitlyManagedRegularFileRegistration(
                    pendingRegistrationToken
                )
            }
            setTerminalOutcome("noCandidate")
            return .noCandidate
        case .ineligible:
            if let pendingRegistrationToken {
                _ = await candidate.service.rollbackExplicitlyManagedRegularFileRegistration(
                    pendingRegistrationToken
                )
            }
            setTerminalOutcome("blocked")
            return .blocked
        }
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
            correlation: lifecycleCorrelation,
            EditFlowPerf.Dimensions(
                runPurpose: "explicitMaterialization",
                status: "codemapRootFenceBegan",
                rootToken: currentState.service.diagnosticRootToken.uuidString
            )
        )
        let codemapFence = await beginCodemapRootMutationFence(
            rootID: candidate.rootID,
            command: .catalogAdvanced,
            cancelCleanupWaitWithCaller: true
        )
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
            correlation: lifecycleCorrelation,
            EditFlowPerf.Dimensions(
                runPurpose: "explicitMaterialization",
                status: "codemapRootFenceEnded",
                outcome: codemapFence == nil ? "unavailable" : "acquired",
                rootToken: rootStatesByID[candidate.rootID]?.service.diagnosticRootToken.uuidString
            )
        )
        if Task.isCancelled {
            finishCodemapRootMutationFence(codemapFence, didCommitMutation: false)
            if let pendingRegistrationToken {
                _ = await candidate.service.rollbackExplicitlyManagedRegularFileRegistration(
                    pendingRegistrationToken
                )
            }
            throw CancellationError()
        }
        guard let codemapFence,
              codemapFence.rootEpoch.rootLifetimeID == candidate.lifetimeID,
              let fencedState = rootStatesByID[candidate.rootID],
              fencedState.lifetimeID == candidate.lifetimeID,
              fencedState.service === candidate.service,
              file(rootID: candidate.rootID, relativePath: candidate.relativePath) == nil
        else {
            finishCodemapRootMutationFence(codemapFence, didCommitMutation: false)
            if let pendingRegistrationToken {
                _ = await candidate.service.rollbackExplicitlyManagedRegularFileRegistration(
                    pendingRegistrationToken
                )
            }
            setTerminalOutcome("unavailable")
            return .unavailable
        }
        var didCommitCatalogMutation = false
        defer {
            finishCodemapRootMutationFence(
                codemapFence,
                didCommitMutation: didCommitCatalogMutation
            )
        }
        do {
            #if DEBUG
                if let handler = explicitMaterializationDidAcquireCodemapFenceHandler {
                    await handler(candidate.service)
                }
            #endif
            try Task.checkCancellation()
            let finalEvidence = try await candidate.service.cancellationResponsiveCatalogRegularFileEligibilityWithPolicy(
                relativePath: candidate.relativePath
            )
            try Task.checkCancellation()
            guard let finalState = rootStatesByID[candidate.rootID],
                  finalState.lifetimeID == candidate.lifetimeID,
                  finalState.service === candidate.service,
                  file(rootID: candidate.rootID, relativePath: candidate.relativePath) == nil
            else {
                if let pendingRegistrationToken {
                    _ = await candidate.service.rollbackExplicitlyManagedRegularFileRegistration(pendingRegistrationToken)
                }
                setTerminalOutcome("unavailable")
                return .unavailable
            }
            // Refresh registration under the current policy, retaining transaction ownership.
            let finalRegistration = try await candidate.service.beginExplicitlyManagedRegularFileRegistration(
                relativePath: candidate.relativePath,
                validatedEligibility: finalEvidence.eligibility,
                policyIdentity: finalEvidence.policyIdentity,
                ignoreRulesRevision: finalEvidence.ignoreRulesRevision
            )
            if let pendingRegistrationToken {
                _ = await candidate.service.rollbackExplicitlyManagedRegularFileRegistration(pendingRegistrationToken)
            }
            pendingRegistrationToken = finalRegistration.token
            try Task.checkCancellation()
            guard let commitState = rootStatesByID[candidate.rootID],
                  commitState.lifetimeID == candidate.lifetimeID,
                  commitState.service === candidate.service,
                  file(rootID: candidate.rootID, relativePath: candidate.relativePath) == nil
            else {
                if let pendingRegistrationToken {
                    _ = await candidate.service.rollbackExplicitlyManagedRegularFileRegistration(pendingRegistrationToken)
                }
                setTerminalOutcome("unavailable")
                return .unavailable
            }
            switch finalRegistration.eligibility {
            case .eligible: managedOnly = false
            case .ineligible(.ignored): managedOnly = true
            case .ineligible:
                throw WorkspaceFileContextStoreError.catalogMaterializationFailed(
                    "file is no longer eligible for explicit materialization: \(candidate.relativePath)"
                )
            }
            let materialized = try materializeCatalogRegularFile(
                rootID: candidate.rootID,
                relativePath: candidate.relativePath,
                managedOnly: managedOnly,
                physicalPresenceValidated: true
            )
            didCommitCatalogMutation = true
            if let registrationToken = pendingRegistrationToken {
                _ = await candidate.service.commitExplicitlyManagedRegularFileRegistration(
                    registrationToken
                )
                pendingRegistrationToken = nil
            }
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    runPurpose: "explicitMaterialization",
                    status: "codemapCleanupFlightsBegan",
                    rootToken: diagnosticRootToken?.uuidString
                )
            )
            #if DEBUG
                await awaitExactFileSuspensionGateForTesting(
                    point: .codemapCleanupWait,
                    rootID: candidate.rootID
                )
            #endif
            try Task.checkCancellation()
            try await awaitCodemapCleanupForExactMaterialization(rootEpoch: codemapFence.rootEpoch)
            try Task.checkCancellation()
            let currentMaterializedRecord = file(
                rootID: candidate.rootID,
                relativePath: candidate.relativePath
            )
            let materializedIsCurrent = rootStatesByID[candidate.rootID].map { state in
                state.lifetimeID == candidate.lifetimeID &&
                    state.service === candidate.service
            } == true && currentMaterializedRecord?.id == materialized.id &&
                currentMaterializedRecord?.standardizedFullPath == materialized.standardizedFullPath
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.WorkspaceExactResolution.checkpoint,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    runPurpose: "explicitMaterialization",
                    status: "codemapCleanupFlightsEnded",
                    outcome: materializedIsCurrent ? "completed" : "unavailable",
                    rootToken: diagnosticRootToken?.uuidString
                )
            )
            guard materializedIsCurrent else {
                setTerminalOutcome("unavailable")
                return .unavailable
            }
            setTerminalOutcome("materialized")
            return .materialized(materialized)
        } catch {
            if let pendingRegistrationToken {
                _ = await candidate.service.rollbackExplicitlyManagedRegularFileRegistration(
                    pendingRegistrationToken
                )
            }
            setTerminalOutcome(error is CancellationError ? "cancelled" : "error")
            throw error
        }
    }

    func registerPostWriteFileForCurrentService(
        rootID: UUID,
        relativePath: String
    ) async throws -> (
        registration: FileSystemExplicitlyManagedRegularFileRegistration,
        service: FileSystemService
    ) {
        let expectedLifetimeID = try state(for: rootID).lifetimeID
        var didReroute = false
        while true {
            let state = try state(for: rootID)
            guard state.lifetimeID == expectedLifetimeID else {
                throw WorkspaceFileContextStoreError.rootNotLoaded(rootID)
            }
            let registration = await state.service.beginExplicitlyManagedRegularFileRegistration(
                relativePath: relativePath
            )
            #if DEBUG
                if let postWriteCatalogRegistrationDidBeginHandler {
                    await postWriteCatalogRegistrationDidBeginHandler(rootID, relativePath)
                }
                if let postWriteCatalogRegistrationDidReturnHandler {
                    await postWriteCatalogRegistrationDidReturnHandler(rootID, relativePath)
                }
            #endif
            guard let currentState = rootStatesByID[rootID],
                  currentState.lifetimeID == state.lifetimeID
            else {
                if let token = registration.token {
                    _ = await state.service.rollbackExplicitlyManagedRegularFileRegistration(token)
                }
                throw WorkspaceFileContextStoreError.rootNotLoaded(rootID)
            }
            guard currentState.service === state.service else {
                if let token = registration.token {
                    _ = await state.service.rollbackExplicitlyManagedRegularFileRegistration(token)
                }
                guard !didReroute else {
                    throw WorkspaceFileContextStoreError.catalogMaterializationFailed(
                        "filesystem service changed more than once while registering a post-write file: \(relativePath)"
                    )
                }
                didReroute = true
                continue
            }
            return (registration: registration, service: state.service)
        }
    }

    @discardableResult
    func materializeCatalogFileAfterDiskWrite(
        rootID: UUID,
        relativePath: String,
        codemapPathLocalMutation: Bool = false
    ) async throws -> WorkspaceFileCatalogMaterializationResult {
        let standardizedRelativePath = StandardizedPath.relative(relativePath)
        let registered = try await registerPostWriteFileForCurrentService(
            rootID: rootID,
            relativePath: standardizedRelativePath
        )
        let registration = registered.registration
        var pendingRegistrationToken = registration.token

        do {
            /// Registration and catalog materialization are one Store-actor
            /// admission. Do not re-check cancellation here: once registration
            /// has been installed, the post-write public call must settle it.
            func materialize(managedOnly: Bool) throws -> WorkspaceFileCatalogMaterializationResult {
                let perform = {
                    try self.materializeCatalogRegularFile(
                        rootID: rootID,
                        relativePath: standardizedRelativePath,
                        managedOnly: managedOnly
                    )
                }
                let file = if codemapPathLocalMutation {
                    try withCodemapPathLocalCatalogMutation(rootID: rootID, perform)
                } else {
                    try perform()
                }
                return .materialized(file)
            }

            let result: WorkspaceFileCatalogMaterializationResult
            switch registration.eligibility {
            case .ineligible(.ignored):
                // A direct app/MCP write is an explicit request to manage this exact file.
                // Keep it available for follow-up read_file/apply_edits calls without making
                // ignored siblings discoverable through scans or replay.
                result = try materialize(managedOnly: true)
            case let .ineligible(reason):
                guard isExpectedDiskWriteCatalogIneligibility(reason) else {
                    throw WorkspaceFileContextStoreError.catalogMaterializationFailed(
                        "file was written but is not catalog-eligible after the write: \(reason.description)"
                    )
                }
                result = .ineligible(reason)
            case .eligible:
                result = try materialize(managedOnly: false)
            }

            if let token = pendingRegistrationToken {
                _ = await registered.service.commitExplicitlyManagedRegularFileRegistration(token)
                pendingRegistrationToken = nil
            }
            return result
        } catch {
            if let pendingRegistrationToken {
                _ = await registered.service.rollbackExplicitlyManagedRegularFileRegistration(pendingRegistrationToken)
            }
            throw error
        }
    }

    package func ingressPublishedGitArtifacts(
        _ request: WorkspacePublishedGitArtifactIngressRequest
    ) async -> WorkspacePublishedGitArtifactIngressResult {
        func staleRootResult() -> WorkspacePublishedGitArtifactIngressResult {
            WorkspacePublishedGitArtifactIngressResult(outcomes: request.artifacts.map {
                WorkspacePublishedGitArtifactIngressOutcome(artifact: $0, status: .staleRoot)
            })
        }

        guard let initialState = exactRootState(
            expectedRoot: request.root,
            expectedKind: .workspaceGitData
        ) else {
            return staleRootResult()
        }
        let expectedBatchLifetimeID = initialState.lifetimeID
        guard let codemapFence = await beginCodemapRootMutationFence(
            rootID: request.root.id,
            command: .catalogAdvanced
        ) else { return staleRootResult() }
        var didPublishCatalogMutation = false
        defer {
            finishCodemapRootMutationFence(
                codemapFence,
                didCommitMutation: didPublishCatalogMutation
            )
        }
        guard let fencedState = exactRootState(
            expectedRoot: request.root,
            expectedKind: .workspaceGitData
        ), fencedState.lifetimeID == expectedBatchLifetimeID else {
            return staleRootResult()
        }

        var outcomes: [WorkspacePublishedGitArtifactIngressOutcome] = []
        var seenAbsolutePaths = Set<String>()

        func append(
            _ artifact: GitDiffPublishedArtifact,
            _ status: WorkspacePublishedGitArtifactIngressOutcomeStatus
        ) {
            outcomes.append(WorkspacePublishedGitArtifactIngressOutcome(
                artifact: artifact,
                status: status
            ))
        }

        for artifact in request.artifacts {
            let relativePath = artifact.gitDataRelativePath
            guard GitDiffArtifactPathPolicy.isSafeRelativeArtifactPath(relativePath) else {
                append(artifact, .invalidRelativePath)
                continue
            }

            let absolutePath = artifact.absolutePath
            guard absolutePath.hasPrefix("/"),
                  !StandardizedPath.containsNUL(absolutePath),
                  StandardizedPath.isDescendant(absolutePath, of: request.root.standardizedFullPath),
                  absolutePath != request.root.standardizedFullPath
            else {
                append(artifact, .outsideExpectedRoot)
                continue
            }

            let reconstructedPath = StandardizedPath.join(
                standardizedRoot: request.root.standardizedFullPath,
                standardizedRelativePath: relativePath
            )
            guard reconstructedPath == absolutePath else {
                append(artifact, .outsideExpectedRoot)
                continue
            }

            guard seenAbsolutePaths.insert(absolutePath).inserted else {
                append(artifact, .duplicateOf(path: absolutePath))
                continue
            }

            guard let state = exactRootState(
                expectedRoot: request.root,
                expectedKind: .workspaceGitData
            ), state.lifetimeID == expectedBatchLifetimeID else {
                return staleRootResult()
            }
            let registration = await state.service.beginExplicitlyManagedRegularFileRegistration(
                relativePath: relativePath
            )
            var pendingRegistrationToken = registration.token
            #if DEBUG
                if let publishedGitArtifactIngressDidRegisterHandler {
                    await publishedGitArtifactIngressDidRegisterHandler(request.root.id, relativePath)
                }
            #endif
            if Task.isCancelled {
                if let pendingRegistrationToken {
                    _ = await state.service.rollbackExplicitlyManagedRegularFileRegistration(pendingRegistrationToken)
                }
                return staleRootResult()
            }

            guard let revalidatedState = exactRootState(
                expectedRoot: request.root,
                expectedKind: .workspaceGitData
            ), revalidatedState.lifetimeID == expectedBatchLifetimeID,
            revalidatedState.service === state.service
            else {
                if let pendingRegistrationToken {
                    _ = await state.service.rollbackExplicitlyManagedRegularFileRegistration(pendingRegistrationToken)
                }
                return staleRootResult()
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
                pruneCatalogFileMissingOnDisk(
                    rootID: request.root.id,
                    relativePath: relativePath,
                    publishDelta: true
                )
                append(artifact, .missingOnDisk)
                continue
            case let .ineligible(reason):
                if let pendingRegistrationToken {
                    _ = await state.service.rollbackExplicitlyManagedRegularFileRegistration(pendingRegistrationToken)
                }
                append(artifact, .ineligible(reason: reason))
                continue
            }

            do {
                let record = try materializeCatalogRegularFile(
                    rootID: request.root.id,
                    relativePath: relativePath,
                    managedOnly: managedOnly
                )
                didPublishCatalogMutation = true
                if let token = pendingRegistrationToken {
                    _ = await state.service.commitExplicitlyManagedRegularFileRegistration(token)
                    pendingRegistrationToken = nil
                }
                append(artifact, .cataloged(record: record))
            } catch {
                if let pendingRegistrationToken {
                    _ = await state.service.rollbackExplicitlyManagedRegularFileRegistration(pendingRegistrationToken)
                }
                if !regularFileAppearsPresentOnDisk(
                    root: revalidatedState.root,
                    relativePath: relativePath
                ) {
                    append(artifact, .missingOnDisk)
                } else {
                    append(artifact, .materializationFailed(reason: error.localizedDescription))
                }
            }
        }

        guard let finalState = exactRootState(
            expectedRoot: request.root,
            expectedKind: .workspaceGitData
        ), finalState.lifetimeID == expectedBatchLifetimeID else {
            return staleRootResult()
        }
        await awaitCodemapCleanupFlights(rootIDs: [request.root.id])
        return WorkspacePublishedGitArtifactIngressResult(outcomes: outcomes)
    }

    func explicitDiskLookupCandidates(
        for userPath: String,
        rootRefs roots: [WorkspaceRootRef]
    ) -> ExplicitDiskLookupCandidatesResult {
        let expanded = (userPath as NSString).expandingTildeInPath
        let standardized = StandardizedPath.absolute(expanded)
        var candidates: [(rootID: UUID, relativePath: String)] = []
        var seen = Set<String>()

        func append(root: WorkspaceRootRef, relativePath rawRelativePath: String) {
            let relativePath = StandardizedPath.relative(rawRelativePath)
            guard !relativePath.isEmpty,
                  relativePath != "..",
                  !relativePath.hasPrefix("../")
            else { return }
            let absolutePath = StandardizedPath.join(
                standardizedRoot: root.standardizedFullPath,
                standardizedRelativePath: relativePath
            )
            guard StandardizedPath.isDescendant(absolutePath, of: root.standardizedFullPath) else { return }
            let key = "\(root.id.uuidString)|\(relativePath)"
            guard seen.insert(key).inserted else { return }
            candidates.append((root.id, relativePath))
        }

        func appendAbsolute(_ absolutePath: String) {
            guard let root = roots
                .filter({ StandardizedPath.isDescendant(absolutePath, of: $0.standardizedFullPath) })
                .max(by: { $0.standardizedFullPath.count < $1.standardizedFullPath.count })
            else { return }
            let relativePath = String(absolutePath.dropFirst(root.standardizedFullPath.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            append(root: root, relativePath: relativePath)
        }

        if standardized.hasPrefix("/") {
            appendAbsolute(standardized)
            return .candidates(candidates)
        }

        switch WorkspaceAliasResolver.resolve(
            userPath: standardized,
            roots: roots,
            options: RootAliasOptions(requireRemainder: true)
        ) {
        case let .prefixed(root, _, remainder):
            append(root: root, relativePath: remainder)
            return .candidates(candidates)
        case .ambiguous:
            return .ambiguousAlias
        case .bareRoot, .notAliasPrefixed:
            break
        }

        for root in roots {
            append(root: root, relativePath: standardized)
        }
        return .candidates(candidates)
    }

    func materializeCatalogRegularFile(
        rootID: UUID,
        relativePath: String,
        managedOnly: Bool,
        physicalPresenceValidated: Bool = false
    ) throws -> WorkspaceFileRecord {
        let state = try state(for: rootID)
        let standardizedRelativePath = StandardizedPath.relative(relativePath)
        if let existing = file(rootID: rootID, relativePath: standardizedRelativePath) {
            let wasManagedOnly = managedOnlyFileIDs.contains(existing.id)
            if !managedOnly {
                promoteToDiscoverable(existing)
                if wasManagedOnly {
                    invalidatePathMatchSnapshot(
                        affectedRootKinds: [state.root.kind],
                        reason: .managedFilePromotion,
                        affectedRootIDs: [state.root.id]
                    )
                    publishAppliedIndexEvent(
                        root: state.root,
                        upsertedFiles: [existing],
                        upsertedFolders: discoverableParentFolders(for: standardizedRelativePath, rootID: rootID)
                    )
                }
            }
            return existing
        }

        guard physicalPresenceValidated || regularFileAppearsPresentOnDisk(root: state.root, relativePath: standardizedRelativePath) else {
            throw WorkspaceFileContextStoreError.catalogMaterializationFailed(
                "eligible file disappeared before it could be added to the workspace catalog: \(standardizedRelativePath)"
            )
        }
        indexFile(relativePath: standardizedRelativePath, root: state.root, managedOnly: managedOnly)
        guard let file = file(rootID: rootID, relativePath: standardizedRelativePath) else {
            throw WorkspaceFileContextStoreError.catalogMaterializationFailed(
                "eligible file exists on disk but the workspace catalog did not return a record: \(standardizedRelativePath)"
            )
        }
        if managedOnly {
            retagPublishedRootCatalogShardForProjectionNeutralGeneration(
                root: state.root,
                materializedFileID: file.id
            )
            publishProjectionNeutralCatalogGenerationChange(root: state.root)
        } else {
            publishAppliedIndexEvent(
                root: state.root,
                upsertedFiles: [file],
                upsertedFolders: discoverableParentFolders(for: standardizedRelativePath, rootID: rootID)
            )
        }
        return file
    }

    func isExpectedDiskWriteCatalogIneligibility(_ reason: CatalogRegularFileIneligibilityReason) -> Bool {
        switch reason {
        case .ignored, .symbolicLink, .nonRegularFile, .symlinkComponent, .outsideCanonicalRoot, .outsideRoot:
            true
        case .invalidRelativePath, .missingOrDirectory:
            false
        }
    }

    func regularFileAppearsPresentOnDisk(root: WorkspaceRootRecord, relativePath: String) -> Bool {
        #if DEBUG
            if indexDeltaPathsExistForTesting { return true }
        #endif
        let fullPath = StandardizedPath.join(standardizedRoot: root.standardizedFullPath, standardizedRelativePath: StandardizedPath.relative(relativePath))
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: fullPath, isDirectory: &isDirectory), !isDirectory.boolValue else { return false }
        if let values = try? URL(fileURLWithPath: fullPath).resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) {
            if values.isSymbolicLink == true { return false }
            if values.isRegularFile == false { return false }
        }
        return true
    }

    func directoryAppearsPresentOnDisk(root: WorkspaceRootRecord, relativePath: String) -> Bool {
        #if DEBUG
            if indexDeltaPathsExistForTesting { return true }
        #endif
        let fullPath = StandardizedPath.join(standardizedRoot: root.standardizedFullPath, standardizedRelativePath: StandardizedPath.relative(relativePath))
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: fullPath, isDirectory: &isDirectory), isDirectory.boolValue else { return false }
        if let values = try? URL(fileURLWithPath: fullPath).resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
            if values.isSymbolicLink == true { return false }
            if values.isDirectory == false { return false }
        }
        return true
    }

    /// Returns whether missing classification remains current; only catalog removal requires a deletion fence.
    @discardableResult
    func fenceAndPruneCatalogFileMissingOnDisk(
        rootID: UUID,
        relativePath: String,
        publishDelta: Bool,
        expectedLifetimeID: UUID? = nil,
        expectedFileID: UUID? = nil,
        requireCatalogFileAbsent: Bool = false
    ) async throws -> Bool {
        let path = StandardizedPath.relative(relativePath)
        guard let initialState = rootStatesByID[rootID] else { return false }
        let capturedLifetimeID = expectedLifetimeID ?? initialState.lifetimeID
        guard initialState.lifetimeID == capturedLifetimeID else { return false }
        let capturedFile = file(rootID: rootID, relativePath: path)
        if let expectedFileID, capturedFile?.id != expectedFileID { return false }
        if requireCatalogFileAbsent, capturedFile != nil { return false }

        let token: CodemapPathFenceToken?
        if capturedFile != nil {
            guard let acquired = await fenceCodemapPaths(
                rootID: rootID,
                commands: [.deleted([path])],
                cancelWaitWithCaller: true
            ) else {
                try Task.checkCancellation()
                return false
            }
            token = acquired
        } else {
            token = nil
        }
        var didCommitMutation = false
        defer {
            releaseCodemapPathFence(token, didCommitMutation: didCommitMutation)
        }
        #if DEBUG
            if token != nil {
                await awaitExactFileSuspensionGateForTesting(
                    point: .missingFilePruneFence,
                    rootID: rootID
                )
            }
        #endif

        func catalogIdentityIsCurrent() -> Bool {
            let currentFile = file(rootID: rootID, relativePath: path)
            if requireCatalogFileAbsent || capturedFile == nil {
                return currentFile == nil
            }
            return currentFile?.id == capturedFile?.id &&
                currentFile?.standardizedFullPath == capturedFile?.standardizedFullPath
        }

        if let token, token.rootEpoch.rootLifetimeID != capturedLifetimeID { return false }
        guard !Task.isCancelled,
              let currentState = rootStatesByID[rootID],
              currentState.lifetimeID == capturedLifetimeID,
              currentState.service === initialState.service,
              catalogIdentityIsCurrent()
        else { return false }

        let fileExists = try await initialState.service.cancellationResponsiveRegularFileExistsOnDisk(relativePath: path)
        guard !Task.isCancelled,
              !fileExists,
              let finalState = rootStatesByID[rootID],
              finalState.lifetimeID == capturedLifetimeID,
              finalState.service === initialState.service,
              catalogIdentityIsCurrent()
        else { return false }

        guard capturedFile != nil else { return true }
        let didPrune = withCodemapPathLocalCatalogMutation(rootID: rootID) {
            pruneCatalogFileMissingOnDisk(
                rootID: rootID,
                relativePath: path,
                publishDelta: publishDelta
            )
        }
        didCommitMutation = didPrune
        return true
    }

    @discardableResult
    func pruneCatalogFileMissingOnDisk(
        rootID: UUID,
        relativePath: String,
        publishDelta: Bool
    ) -> Bool {
        guard let state = rootStatesByID[rootID],
              let oldFile = file(rootID: rootID, relativePath: relativePath)
        else { return false }
        let oldFileWasDiscoverable = isDiscoverableFileID(oldFile.id)
        removeFile(relativePath: oldFile.standardizedRelativePath, rootID: rootID)
        if publishDelta, oldFileWasDiscoverable {
            publishAppliedIndexEvent(root: state.root, removedFileIDs: [oldFile.id], removedFilePaths: [oldFile.standardizedRelativePath])
        }
        return true
    }

    @discardableResult
    func pruneCatalogItemMissingOnDisk(
        rootID: UUID,
        relativePath: String,
        publishDelta: Bool
    ) -> Bool {
        let standardizedRelativePath = StandardizedPath.relative(relativePath)
        if pruneCatalogFileMissingOnDisk(rootID: rootID, relativePath: standardizedRelativePath, publishDelta: publishDelta) {
            return true
        }
        guard let state = rootStatesByID[rootID],
              let oldFolder = folder(rootID: rootID, relativePath: standardizedRelativePath)
        else { return false }
        let oldFolderWasDiscoverable = isDiscoverableFolderID(oldFolder.id)
        let removal = removeFolderTree(relativePath: standardizedRelativePath, rootID: rootID)
        if publishDelta {
            publishAppliedIndexEvent(
                root: state.root,
                removedFileIDs: removal.fileIDs,
                removedFolderIDs: removal.folderIDs.isEmpty && oldFolderWasDiscoverable ? [oldFolder.id] : removal.folderIDs,
                removedFilePaths: removal.filePaths,
                removedFolderPaths: removal.folderPaths.isEmpty && oldFolderWasDiscoverable ? [oldFolder.standardizedRelativePath] : removal.folderPaths
            )
        }
        return true
    }

    #if DEBUG
        func applyPreparedIndexDeltas(
            rootID: UUID,
            deltas: [PreparedFileSystemDelta],
            expectedLifetimeID: UUID? = nil,
            watcherAcceptedWatermark: FileSystemWatcherIngressMailbox.Watermark?,
            servicePublicationSequence: UInt64?,
            publicationCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
            diagnosticRootToken: UUID? = nil,
            requiresFullResync: Bool = false
        ) async {
            guard let servicePublicationSequence else {
                await applyPreparedIndexDeltasBody(
                    rootID: rootID,
                    deltas: deltas,
                    expectedLifetimeID: expectedLifetimeID,
                    publicationCorrelation: publicationCorrelation,
                    diagnosticRootToken: diagnosticRootToken,
                    requiresFullResync: requiresFullResync
                )
                return
            }
            let recorder = await applyPreparedIndexDeltasRecordingInvalidations(
                rootID: rootID,
                deltas: deltas,
                expectedLifetimeID: expectedLifetimeID,
                servicePublicationSequence: servicePublicationSequence,
                publicationCorrelation: publicationCorrelation,
                diagnosticRootToken: diagnosticRootToken,
                requiresFullResync: requiresFullResync
            )
            guard isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: expectedLifetimeID) else { return }
            recordPublicationInvalidationDiagnostics(
                rootID: rootID,
                servicePublicationSequence: servicePublicationSequence,
                watcherAcceptedWatermark: watcherAcceptedWatermark,
                recorder: recorder
            )
        }

        func applyPreparedIndexDeltasRecordingInvalidations(
            rootID: UUID,
            deltas: [PreparedFileSystemDelta],
            expectedLifetimeID: UUID? = nil,
            servicePublicationSequence: UInt64? = nil,
            publicationCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
            diagnosticRootToken: UUID? = nil,
            requiresFullResync: Bool = false
        ) async -> PublicationInvalidationRecorder {
            let recorder = PublicationInvalidationRecorder(preparedDeltaCount: deltas.count)
            await Self.$activePublicationInvalidationRecorder.withValue(recorder) {
                await applyPreparedIndexDeltasBody(
                    rootID: rootID,
                    deltas: deltas,
                    expectedLifetimeID: expectedLifetimeID,
                    servicePublicationSequence: servicePublicationSequence,
                    publicationCorrelation: publicationCorrelation,
                    diagnosticRootToken: diagnosticRootToken,
                    requiresFullResync: requiresFullResync
                )
            }
            return recorder
        }
    #else
        func applyPreparedIndexDeltas(
            rootID: UUID,
            deltas: [PreparedFileSystemDelta],
            expectedLifetimeID: UUID? = nil,
            servicePublicationSequence: UInt64? = nil,
            publicationCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
            diagnosticRootToken: UUID? = nil,
            requiresFullResync: Bool = false
        ) async {
            await applyPreparedIndexDeltasBody(
                rootID: rootID,
                deltas: deltas,
                expectedLifetimeID: expectedLifetimeID,
                servicePublicationSequence: servicePublicationSequence,
                publicationCorrelation: publicationCorrelation,
                diagnosticRootToken: diagnosticRootToken,
                requiresFullResync: requiresFullResync
            )
        }
    #endif

    func codemapWatcherInvalidationCommands(
        rootID: UUID,
        deltas: [PreparedFileSystemDelta],
        requiresFullResync: Bool
    ) -> (rootCommand: CodemapInvalidationCommand?, pathCommands: [CodemapInvalidationCommand]) {
        if requiresFullResync {
            return (.watcherGap, [])
        }
        var commands: [CodemapInvalidationCommand] = []
        for prepared in deltas {
            switch prepared.delta {
            case .fileAdded:
                commands.append(.modified([prepared.relativePath]))
            case .fileModified:
                commands.append(.modified([prepared.relativePath]))
            case .fileRemoved:
                commands.append(.deleted([prepared.relativePath]))
            case .folderRemoved:
                let folderPath = StandardizedPath.relative(prepared.relativePath)
                let descendantPaths = Set(
                    rootStatesByID[rootID]?.fileIDsByRelativePath.keys.filter {
                        $0 == folderPath || $0.hasPrefix(folderPath + "/")
                    } ?? []
                )
                if !descendantPaths.isEmpty {
                    commands.append(.deleted(descendantPaths))
                }
            case .folderAdded, .folderModified:
                break
            }
        }
        return (nil, commands)
    }

    func applyPreparedIndexDeltasBody(
        rootID: UUID,
        deltas: [PreparedFileSystemDelta],
        expectedLifetimeID: UUID? = nil,
        servicePublicationSequence: UInt64? = nil,
        publicationCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
        diagnosticRootToken: UUID? = nil,
        requiresFullResync: Bool = false
    ) async {
        guard isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: expectedLifetimeID) else { return }
        var didCommitRepositoryMutation = false
        let repositoryMutationFence = await beginCodemapRepositoryAuthorityMutationIfNeeded(
            rootID: rootID,
            deltas: deltas,
            requiresFullResync: requiresFullResync
        )
        defer {
            finishCodemapRootMutationFence(
                repositoryMutationFence,
                didCommitMutation: didCommitRepositoryMutation
            )
        }
        let applicableDeltas = await preflightPreparedIndexDeltas(
            rootID: rootID,
            deltas: deltas,
            expectedLifetimeID: expectedLifetimeID
        )
        guard isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: expectedLifetimeID) else { return }
        let invalidation = codemapWatcherInvalidationCommands(
            rootID: rootID,
            deltas: applicableDeltas,
            requiresFullResync: requiresFullResync
        )
        if let rootCommand = invalidation.rootCommand {
            // Same ownership rule as the repository-authority route above: the recovery that
            // produced these deltas already holds this epoch, so it neither re-fences it nor waits
            // on cleanup flights for it.
            let recoveryOwnsApplication = codemapRecoveryOwnsCatalogApplication(rootID: rootID)
            if repositoryMutationFence == nil, !recoveryOwnsApplication {
                await fenceCodemapRootAuthority(rootIDs: [rootID], command: rootCommand)
            }
            guard isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: expectedLifetimeID) else { return }
            applyPreparedIndexDeltaMutations(
                rootID: rootID,
                deltas: applicableDeltas,
                requiresFullResync: requiresFullResync
            )
            didCommitRepositoryMutation = repositoryMutationFence != nil
            // Publisher application has already revoked the old root codemap authority. Keep the
            // derived cleanup flight retained/fenced, but do not hold the basic catalog publication
            // open on its completion. Direct codemap-sensitive callers retain the synchronous fence.
            if servicePublicationSequence == nil, !recoveryOwnsApplication {
                await awaitCodemapCleanupFlights(rootIDs: [rootID])
            }
            if repositoryMutationFence == nil, let current = rootStatesByID[rootID] {
                scheduleCodemapGraphIndexBuildAfterRootReady(rootEpoch: WorkspaceCodemapRootEpoch(
                    rootID: rootID,
                    rootLifetimeID: current.lifetimeID
                ))
            }
            return
        }

        if repositoryMutationFence != nil {
            guard isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: expectedLifetimeID) else { return }
            applyPreparedIndexDeltaMutations(
                rootID: rootID,
                deltas: applicableDeltas,
                requiresFullResync: requiresFullResync
            )
            didCommitRepositoryMutation = true
            return
        }

        let token: CodemapPathFenceToken? = if let servicePublicationSequence {
            beginCodemapPathInvalidation(
                rootID: rootID,
                commands: invalidation.pathCommands,
                publicationCorrelation: publicationCorrelation,
                diagnosticRootToken: diagnosticRootToken,
                servicePublicationSequence: servicePublicationSequence
            ).token
        } else {
            await fenceCodemapPaths(
                rootID: rootID,
                commands: invalidation.pathCommands
            )
        }
        var didCommitPathMutation = false
        defer {
            releaseCodemapPathFence(token, didCommitMutation: didCommitPathMutation)
        }
        guard isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: expectedLifetimeID) else { return }
        withCodemapPathLocalCatalogMutation(rootID: rootID) {
            applyPreparedIndexDeltaMutations(
                rootID: rootID,
                deltas: applicableDeltas,
                requiresFullResync: requiresFullResync
            )
        }
        #if DEBUG
            if let recorder = Self.activePublicationInvalidationRecorder,
               recorder.topologyInvalidationCount == 0
            {
                recorder.codemapInvalidationRequestCount += token?.standardizedRelativePaths.count ?? 0
            }
        #endif
        didCommitPathMutation = true
    }

    func beginCodemapRepositoryAuthorityMutationIfNeeded(
        rootID: UUID,
        deltas: [PreparedFileSystemDelta],
        requiresFullResync: Bool
    ) async -> CodemapRootMutationFenceToken? {
        guard let state = rootStatesByID[rootID] else { return nil }
        let rootEpoch = WorkspaceCodemapRootEpoch(rootID: rootID, rootLifetimeID: state.lifetimeID)
        if requiresFullResync {
            filesystemCodemapEvidenceByRootEpoch.removeValue(forKey: rootEpoch)
        }
        // Control-entry deltas produced by this root's own authority recovery stay under that
        // recovery's barrier; detaching its owner again would deadlock it against the cleanup the
        // detach creates.
        guard !codemapRecoveryOwnsCatalogApplication(rootID: rootID) else { return nil }
        let repositoryLayoutMayHaveChanged = deltas.contains { prepared in
            let path = prepared.relativePath
            return path == ".git" || path.hasPrefix(".git/") || path == "HEAD" ||
                path == "objects" || path.hasPrefix("objects/") || path == "refs" || path.hasPrefix("refs/")
        }
        guard repositoryLayoutMayHaveChanged else { return nil }

        filesystemCodemapEvidenceByRootEpoch.removeValue(forKey: rootEpoch)
        recordCodemapGraphIndexBuildStoreEvent(
            .repositoryAuthorityDetached,
            rootEpoch: rootEpoch,
            phase: .superseded
        )
        return await beginCodemapRootMutationFence(
            rootID: rootID,
            command: .repositoryAuthority
        )
    }

    func preflightPreparedIndexDeltas(
        rootID: UUID,
        deltas: [PreparedFileSystemDelta],
        expectedLifetimeID: UUID? = nil
    ) async -> [PreparedFileSystemDelta] {
        var applicableDeltas: [PreparedFileSystemDelta] = []
        applicableDeltas.reserveCapacity(deltas.count)
        for prepared in deltas {
            switch prepared.delta {
            case .fileAdded:
                guard isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: expectedLifetimeID),
                      let service = rootStatesByID[rootID]?.service,
                      await service.catalogEligibleRegularFileExists(relativePath: prepared.relativePath),
                      isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: expectedLifetimeID)
                else { continue }
                applicableDeltas.append(prepared)
            case .folderAdded:
                guard isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: expectedLifetimeID),
                      let service = rootStatesByID[rootID]?.service,
                      await service.catalogFolderIsDiscoverable(relativePath: prepared.relativePath),
                      isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: expectedLifetimeID)
                else { continue }
                applicableDeltas.append(prepared)
            case .fileRemoved, .folderRemoved, .fileModified, .folderModified:
                applicableDeltas.append(prepared)
            }
        }
        return applicableDeltas
    }

    func applyPreparedIndexDeltaMutations(
        rootID: UUID,
        deltas: [PreparedFileSystemDelta],
        requiresFullResync: Bool = false
    ) {
        guard let root = rootStatesByID[rootID]?.root else { return }
        precondition(activePublicationInvalidationBatch == nil)
        let invalidationBatch = PublicationInvalidationBatch()
        activePublicationInvalidationBatch = invalidationBatch
        defer { activePublicationInvalidationBatch = nil }

        var upsertedFiles: [WorkspaceFileRecord] = []
        var upsertedFolders: [WorkspaceFolderRecord] = []
        var removedFileIDs: [UUID] = []
        var removedFolderIDs: [UUID] = []
        var removedFilePaths: [String] = []
        var removedFolderPaths: [String] = []
        var modifiedFileIDs: [UUID] = []
        var modifiedFolderIDs: [UUID] = []
        for prepared in deltas {
            let relativePath = prepared.relativePath
            switch prepared.delta {
            case .fileAdded:
                guard regularFileAppearsPresentOnDisk(root: root, relativePath: relativePath) else { continue }
                let existingFile = file(rootID: rootID, relativePath: relativePath)
                let existed = existingFile != nil
                if let existingFile {
                    invalidateSearchContent(existingFile)
                }
                // Only ancestor membership can affect newly indexed parents.
                // Read it from the canonical index before this add, avoiding both
                // per-add root scans and a second inventory to maintain on removal.
                var existingParentPaths = Set<String>()
                if !existed {
                    var parentPath = (relativePath as NSString).deletingLastPathComponent
                    while !parentPath.isEmpty, parentPath != "." {
                        #if DEBUG
                            indexDeltaPublicationWorkForTesting?.ancestorMembershipProbes += 1
                        #endif
                        if rootStatesByID[rootID]?.folderIDsByRelativePath[parentPath] != nil {
                            existingParentPaths.insert(parentPath)
                        }
                        parentPath = (parentPath as NSString).deletingLastPathComponent
                    }
                }
                indexFile(relativePath: relativePath, root: root)
                if let file = file(rootID: rootID, relativePath: relativePath) {
                    // Publish existing records too: file-system deltas may have already
                    // indexed the catalog while UI replay still has optimistic UUIDs.
                    // Treating add as an upsert lets subscribers reconcile to store IDs.
                    upsertedFiles.append(file)
                    if !existed {
                        upsertedFolders.append(contentsOf: newlyIndexedParentFolders(for: relativePath, rootID: rootID, existingFolderPaths: existingParentPaths))
                    }
                    upsertedFolders.append(contentsOf: discoverableParentFolders(for: relativePath, rootID: rootID))
                }
            case .folderAdded:
                guard directoryAppearsPresentOnDisk(root: root, relativePath: relativePath) else { continue }
                indexFolder(relativePath: relativePath, root: root)
                if let folder = folder(rootID: rootID, relativePath: relativePath) {
                    // Same upsert semantics as files: repeated folder add deltas are
                    // harmless and allow UI identity reconciliation.
                    upsertedFolders.append(folder)
                }
            case .fileRemoved:
                if let oldFile = file(rootID: rootID, relativePath: relativePath) {
                    let oldFileWasDiscoverable = isDiscoverableFileID(oldFile.id)
                    removeFile(relativePath: relativePath, rootID: rootID)
                    if oldFileWasDiscoverable {
                        removedFileIDs.append(oldFile.id)
                        removedFilePaths.append(oldFile.standardizedRelativePath)
                    }
                }
            case .folderRemoved:
                if let oldFolder = folder(rootID: rootID, relativePath: relativePath) {
                    let oldFolderWasDiscoverable = isDiscoverableFolderID(oldFolder.id)
                    let removal = removeFolderTree(relativePath: relativePath, rootID: rootID)
                    removedFileIDs.append(contentsOf: removal.fileIDs)
                    removedFolderIDs.append(contentsOf: removal.folderIDs.isEmpty && oldFolderWasDiscoverable ? [oldFolder.id] : removal.folderIDs)
                    removedFilePaths.append(contentsOf: removal.filePaths)
                    removedFolderPaths.append(contentsOf: removal.folderPaths.isEmpty && oldFolderWasDiscoverable ? [oldFolder.standardizedRelativePath] : removal.folderPaths)
                }
            case .fileModified:
                if let file = file(rootID: rootID, relativePath: relativePath) {
                    invalidateSearchContent(file)
                    if isDiscoverableFileID(file.id) { modifiedFileIDs.append(file.id) }
                }
            case .folderModified:
                if let folder = folder(rootID: rootID, relativePath: relativePath), isDiscoverableFolderID(folder.id) {
                    modifiedFolderIDs.append(folder.id)
                }
            }
        }

        finalizePublicationInvalidations(invalidationBatch)
        publishAppliedIndexEvent(
            root: root,
            upsertedFiles: upsertedFiles,
            upsertedFolders: upsertedFolders,
            removedFileIDs: removedFileIDs,
            removedFolderIDs: removedFolderIDs,
            removedFilePaths: removedFilePaths,
            removedFolderPaths: removedFolderPaths,
            modifiedFileIDs: modifiedFileIDs,
            modifiedFolderIDs: modifiedFolderIDs,
            requiresFullResync: requiresFullResync
        )
    }
}
