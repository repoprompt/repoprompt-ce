import Dispatch
import Foundation
import RepoPromptInstrumentation
import RepoPromptVCS

// MARK: - Workspace-Integrated Worktree Creation Result

package struct WorkspaceGitWorktreeCreateResult: Equatable {
    package let descriptor: GitWorktreeDescriptor
    package let includeCopyResult: GitWorktreeIncludeCopyResult?
    package let checkoutReport: GitWorktreeCheckoutReport?
    package let initializationReceipt: GitWorktreeCreationReceipt?
    package let initializationFallbackReason: WorkspaceRootSeedFallbackReason?

    package init(
        descriptor: GitWorktreeDescriptor,
        includeCopyResult: GitWorktreeIncludeCopyResult? = nil,
        checkoutReport: GitWorktreeCheckoutReport? = nil,
        initializationReceipt: GitWorktreeCreationReceipt? = nil,
        initializationFallbackReason: WorkspaceRootSeedFallbackReason? = nil
    ) {
        self.descriptor = descriptor
        self.includeCopyResult = includeCopyResult
        self.checkoutReport = checkoutReport
        self.initializationReceipt = initializationReceipt
        self.initializationFallbackReason = initializationFallbackReason
    }
}

package extension GitBackend {
    func createWorktreeWithResult(
        request: GitWorktreeCreateRequest,
        at repoURL: URL,
        initializationContext: GitWorktreeInitializationContext?,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> WorkspaceGitWorktreeCreateResult {
        try await gitService.createWorktreeWithResult(
            request: request,
            at: repoURL,
            initializationContext: initializationContext,
            beforeCommit: beforeCommit
        )
    }
}

package extension VCSService {
    func createGitWorktreeWithResult(
        request: GitWorktreeCreateRequest,
        at repoURL: URL,
        initializationContext: GitWorktreeInitializationContext?,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> WorkspaceGitWorktreeCreateResult {
        let resolved = await resolveRepo(from: repoURL)
        guard let resolved else {
            throw VCSError.notARepository(path: repoURL.path)
        }
        guard resolved.backendKind == .git else {
            throw VCSError.unsupportedOperation(operation: "create_worktree", backend: resolved.backendKind)
        }

        let result: WorkspaceGitWorktreeCreateResult
        do {
            result = try await gitBackend().createWorktreeWithResult(
                request: request,
                at: resolved.rootURL,
                initializationContext: initializationContext,
                beforeCommit: beforeCommit
            )
        } catch {
            // `git worktree add` may have succeeded before a later step threw.
            invalidateCache(for: resolved.rootURL)
            invalidateCache(for: request.path)
            throw error
        }
        invalidateCache(for: resolved.rootURL)
        invalidateCache(for: request.path)
        return result
    }
}

package extension GitService {
    #if DEBUG
        final class ReceiptCreationTerminalClaim: @unchecked Sendable {
            private let lock = NSLock()
            private var claimed = false

            func claim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard !claimed else { return false }
                claimed = true
                return true
            }
        }

        final class ReceiptParentLookupTrace: @unchecked Sendable {
            var currentLeasePresent: Bool?
            var currentLeaseCurrentAtSnapshotLookup: Bool?
            var currentSnapshotPresent: Bool?
            var currentSnapshotContentAddressValid: Bool?
            var currentSnapshotSHA256: String?
            var route: WorkspaceReceiptParentLookupRoute = .notAttempted
            var failure: WorkspaceReceiptParentLookupFailure = .none
        }

        @TaskLocal static var currentReceiptParentLookupTrace: ReceiptParentLookupTrace?

        nonisolated static func receiptMatch(
            _ matches: Bool
        ) -> WorkspaceReceiptMatchState {
            matches ? .match : .mismatch
        }

        nonisolated static func receiptAuthorityKeyDigest(
            _ key: GitWorkspaceAuthorityRepositoryKey
        ) -> String {
            WorkspaceContextStartupInstrumentation.receiptDecisionDigest(
                [
                    key.standardizedCommonDirectoryPath,
                    key.standardizedGitDirectoryPath,
                    key.commonDirectoryDevice.map(String.init) ?? "missing-device",
                    key.commonDirectoryInode.map(String.init) ?? "missing-inode"
                ].joined(separator: "\0"),
                domain: .authorityKey
            )
        }

        nonisolated static func applyReceiptWitnessCoverage(
            _ coverage: GitWorktreeCreationWitnessCoverage?,
            to decision: inout WorkspaceReceiptCreationDecision
        ) {
            decision.witnessFinished = coverage != nil
            guard let coverage else { return }
            decision.witnessStartEventID = coverage.startEventID
            decision.witnessEndEventID = coverage.endEventID
            decision.witnessStartEventIDValid = coverage.startEventID > 0
                && coverage.startEventID != UInt64.max
            decision.witnessEndEventIDValid = coverage.endEventID > 0
                && coverage.endEventID != UInt64.max
            decision.witnessStableRootAvailableBeforeMutation = coverage.stableWatchRootAvailableBeforeMutation
            decision.witnessDestinationAbsentBeforeMutation = coverage.destinationWasAbsentBeforeMutation
            decision.witnessDestinationStrictDescendant = coverage.destinationWasStrictDescendant
            decision.witnessStableRootUnchangedAfterInitialization =
                coverage.stableWatchRootUnchangedAfterInitialization
            decision.witnessStreamCreationSucceeded = coverage.streamCreationSucceeded
            decision.witnessActivationFlushCompleted = coverage.activationFlushCompleted
            decision.witnessActivationCallbackBarrierCompleted = coverage.activationCallbackBarrierCompleted
            decision.witnessEndingFlushCompleted = coverage.endingFlushCompleted
            decision.witnessEndingCallbackBarrierCompleted = coverage.endingCallbackBarrierCompleted
            decision.witnessStartAcceptedCallbackWatermark = coverage.startAcceptedCallbackWatermark
            decision.witnessEndAcceptedCallbackWatermark = coverage.endAcceptedCallbackWatermark
            decision.witnessAcceptedCallbackCount = coverage.acceptedCallbackCount
            decision.witnessAcceptedEventCount = coverage.acceptedEventCount
            decision.witnessAcceptedDestinationEventCount = coverage.acceptedDestinationEventCount
            decision.witnessAcceptedNonDestinationEventCount = coverage.acceptedNonDestinationEventCount
            decision.witnessMustScanSubDirs = coverage.mustScanSubDirs
            decision.witnessRootChanged = coverage.rootChanged
            decision.witnessUserDropped = coverage.userDropped
            decision.witnessKernelDropped = coverage.kernelDropped
            decision.witnessEventIDsWrapped = coverage.eventIDsWrapped
            decision.witnessEventIDRegressed = coverage.eventIDRegressed
            decision.witnessLifetimeExceeded = coverage.lifetimeExceeded
            decision.witnessGap = coverage.hadGap
            decision.witnessDrop = coverage.hadDrop
            decision.witnessOverflow = coverage.overflowed
            decision.witnessProvesInterval = coverage.provesCreationInterval
        }
    #endif

    /// Create a Git worktree and return best-effort `.worktreeinclude` copy details plus
    /// optional seeded-worktree receipt observation. Receipt observation is additive and fail-open:
    /// creation remains successful when authority or witness evidence cannot be proven.
    func createWorktreeWithResult(
        request: GitWorktreeCreateRequest,
        at repoURL: URL,
        initializationContext: GitWorktreeInitializationContext?,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> WorkspaceGitWorktreeCreateResult {
        let sourceLayout = getLayout(for: repoURL)
        let mutationKey = sourceLayout?.commonDir.standardizedFileURL.path
            ?? repoURL.standardizedFileURL.path
        let destinationIsAppManaged = request.appManagedContainer.map {
            Self.isPath(request.path, equalToOrInside: $0)
        } ?? false
        let reusableReceiptDestinationIsEligible = destinationIsAppManaged
            && request.copyWorktreeIncludeFiles
        #if DEBUG
            let initialReceiptDecision = initializationContext.map { context in
                var decision = WorkspaceReceiptCreationDecision()
                decision.sourceLayoutState = if let sourceLayout {
                    sourceLayout.isLinkedWorktree ? .linkedWorktree : .mainCheckout
                } else {
                    .missing
                }
                decision.destinationEligibility = if !destinationIsAppManaged {
                    .notAppManaged
                } else if !request.copyWorktreeIncludeFiles {
                    .includeCopyDisabled
                } else {
                    .eligible
                }
                decision.requestedPrefixDigest = WorkspaceContextStartupInstrumentation.receiptDecisionDigest(
                    context.repositoryRelativeRootPrefix.value,
                    domain: .requestedPrefix
                )
                decision.includeCopyRequested = request.copyWorktreeIncludeFiles
                decision.witnessRequested = false
                decision.witnessStarted = false
                if let sourceLayout {
                    decision.sourceAuthorityKeyDigest = Self.receiptAuthorityKeyDigest(
                        GitWorkspaceAuthorityRepositoryKey(layout: sourceLayout)
                    )
                    decision.sourceCommonDirectoryDigest = WorkspaceContextStartupInstrumentation.receiptDecisionDigest(
                        sourceLayout.commonDir.standardizedFileURL.path,
                        domain: .commonDirectory
                    )
                }
                return decision
            }
            let receiptCreationTerminalClaim = initializationContext.map { _ in
                ReceiptCreationTerminalClaim()
            }
            let mutationLockAcquiredHandler = worktreeMutationLockAcquiredHandlerForTesting
        #endif

        do {
            return try await worktreeMutationCoordinator.withLock(key: mutationKey) { [weak self] in
                guard let self else {
                    throw GitError(message: "git service was released before worktree creation")
                }
                #if DEBUG
                    if let mutationLockAcquiredHandler {
                        await mutationLockAcquiredHandler(initializationContext?.correlationID)
                    }
                #endif
                let mutationRequest = try Self.canonicalizedAppManagedRequestAtMutationBoundary(request)
                #if DEBUG
                    let parentLookupTrace = initializationContext.map { _ in ReceiptParentLookupTrace() }
                    var receiptDecision = initialReceiptDecision
                #endif
                if let mainWorktreeRoot = mutationRequest.mainWorktreeRoot {
                    do {
                        try GitWorktreeDefaultPathPlanner.validate(
                            path: mutationRequest.path,
                            mainWorktreeRoot: mainWorktreeRoot,
                            knownWorktreeRoots: mutationRequest.knownWorktreeRoots,
                            appManagedContainer: mutationRequest.appManagedContainer,
                            allowExternalPath: mutationRequest.allowExternalPath
                        )
                    } catch {
                        #if DEBUG
                            if let initializationContext,
                               var receiptDecision,
                               receiptCreationTerminalClaim?.claim() == true
                            {
                                receiptDecision.outcome = .failed
                                WorkspaceContextStartupInstrumentation.recordReceiptCreationDecision(
                                    correlationID: initializationContext.correlationID,
                                    decision: receiptDecision,
                                    terminal: true
                                )
                            }
                        #endif
                        throw error
                    }
                }
                // Deterministic Git refusals settle here, before any creation side effect and
                // before the caller's commit fence, so a protected caller can report not-applied.
                try await validateWorktreeCreatePreconditions(mutationRequest, at: repoURL)
                var parentEvidence: (
                    lease: GitWorkspaceAuthorityLease,
                    snapshot: WorkspaceRootReusableSnapshot,
                    baseTree: GitObjectID
                )?
                var witnessSession: WorkspaceRootCreationReceiptCoordinator.Session?
                var reusableEvidence: (
                    lease: GitWorkspaceAuthorityLease,
                    snapshot: WorkspaceRootReusableSnapshot
                )?
                if let initializationContext,
                   initializationContext.observeReceipt,
                   reusableReceiptDestinationIsEligible,
                   let sourceLayout
                {
                    #if DEBUG
                        reusableEvidence = try? await Self.$currentReceiptParentLookupTrace.withValue(
                            parentLookupTrace
                        ) {
                            try await self.reusableParentEvidence(
                                layout: sourceLayout,
                                prefix: initializationContext.repositoryRelativeRootPrefix
                            )
                        }
                    #else
                        reusableEvidence = try? await reusableParentEvidence(
                            layout: sourceLayout,
                            prefix: initializationContext.repositoryRelativeRootPrefix
                        )
                    #endif
                }
                if let initializationContext,
                   let sourceLayout,
                   let reusableEvidence
                {
                    #if DEBUG
                        receiptDecision?.currentLeasePresent = parentLookupTrace?.currentLeasePresent
                        receiptDecision?.currentLeaseCurrentAtSnapshotLookup = parentLookupTrace?
                            .currentLeaseCurrentAtSnapshotLookup
                        receiptDecision?.currentSnapshotPresent = parentLookupTrace?.currentSnapshotPresent
                        receiptDecision?.currentSnapshotContentAddressValid = parentLookupTrace?
                            .currentSnapshotContentAddressValid
                        receiptDecision?.currentSnapshotSHA256 = parentLookupTrace?.currentSnapshotSHA256
                        receiptDecision?.parentLookupRoute = parentLookupTrace?.route ?? .notAttempted
                        receiptDecision?.parentLookupFailure = parentLookupTrace?.failure ?? .none
                        receiptDecision?.parentAuthorityKeyMatch = Self.receiptMatch(
                            reusableEvidence.lease.snapshot.repositoryKey
                                == GitWorkspaceAuthorityRepositoryKey(layout: sourceLayout)
                        )
                        receiptDecision?.parentPrefixMatch = Self.receiptMatch(
                            reusableEvidence.lease.snapshot.repositoryRelativeRootPrefix
                                == initializationContext.repositoryRelativeRootPrefix
                        )
                        receiptDecision?.repositoryNamespaceDigest = WorkspaceContextStartupInstrumentation
                            .receiptDecisionDigest(
                                reusableEvidence.lease.snapshot.repositoryNamespace.rawValue,
                                domain: .repositoryNamespace
                            )
                    #endif
                    var targetTree = try? await resolveTreeOID(
                        mutationRequest.baseRef?.isEmpty == false ? mutationRequest.baseRef! : "HEAD",
                        in: sourceLayout
                    )
                    #if DEBUG
                        if consumeReceiptCreationFailureForTesting(
                            .targetTreeUnavailable,
                            correlationID: initializationContext.correlationID
                        ) {
                            targetTree = nil
                        }
                    #endif
                    if let targetTree {
                        #if DEBUG
                            receiptDecision?.targetTreeResolution = .succeeded
                            receiptDecision?.witnessRequested = true
                        #endif
                        parentEvidence = (reusableEvidence.lease, reusableEvidence.snapshot, targetTree)
                        if let stableWatchRootURL = mutationRequest.appManagedContainer {
                            witnessSession = await creationReceiptCoordinator.start(
                                destinationURL: mutationRequest.path,
                                stableWatchRootURL: stableWatchRootURL
                            )
                        }
                        #if DEBUG
                            receiptDecision?.witnessStarted = witnessSession?.streamStartedBeforeMutation ?? false
                        #endif
                    } else {
                        #if DEBUG
                            receiptDecision?.targetTreeResolution = .failed
                        #endif
                    }
                }
                #if DEBUG
                    if parentEvidence == nil {
                        receiptDecision?.currentLeasePresent = parentLookupTrace?.currentLeasePresent
                        receiptDecision?.currentLeaseCurrentAtSnapshotLookup = parentLookupTrace?
                            .currentLeaseCurrentAtSnapshotLookup
                        receiptDecision?.currentSnapshotPresent = parentLookupTrace?.currentSnapshotPresent
                        receiptDecision?.currentSnapshotContentAddressValid = parentLookupTrace?
                            .currentSnapshotContentAddressValid
                        receiptDecision?.currentSnapshotSHA256 = parentLookupTrace?.currentSnapshotSHA256
                        receiptDecision?.parentLookupRoute = parentLookupTrace?.route ?? .notAttempted
                        receiptDecision?.parentLookupFailure = parentLookupTrace?.failure ?? .none
                    }
                #endif

                let authority = await workspaceStateAuthority
                let mutationToken: GitWorkspaceMutationToken? = if let sourceLayout {
                    await authority.beginMutation(
                        repositoryKey: GitWorkspaceAuthorityRepositoryKey(layout: sourceLayout),
                        kind: .worktreeCreate,
                        correlationID: initializationContext?.correlationID
                    )
                } else {
                    nil
                }
                do {
                    #if DEBUG
                        let benchmarkMutationStarted = DispatchTime.now().uptimeNanoseconds
                    #endif
                    let executed = try await executeWorktreeCreateAddAndCopy(
                        mutationRequest: mutationRequest,
                        at: repoURL,
                        sourceLayout: sourceLayout,
                        beforeCommit: beforeCommit
                    )
                    let created = executed.created
                    let worktrees = executed.worktrees
                    let includeCopyResult = executed.includeCopyResult
                    let checkoutReport = executed.checkoutReport
                    #if DEBUG
                        let benchmarkMutationFinished = executed.mutationFinishedUptimeNanoseconds
                        let benchmarkPostMutationStarted = benchmarkMutationFinished
                    #endif
                    let destinationURL = URL(fileURLWithPath: created.path, isDirectory: true)

                    var targetLayout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: destinationURL)
                    #if DEBUG
                        if consumeReceiptCreationFailureForTesting(
                            .targetLayoutUnavailable,
                            correlationID: initializationContext?.correlationID
                        ) {
                            targetLayout = nil
                        }
                    #endif
                    var witnessCoverage: GitWorktreeCreationWitnessCoverage?
                    if let activeWitnessSession = witnessSession {
                        witnessCoverage = await creationReceiptCoordinator.finish(activeWitnessSession)
                    }
                    witnessSession = nil
                    #if DEBUG
                        if consumeReceiptCreationFailureForTesting(
                            .witnessCoverageInvalid,
                            correlationID: initializationContext?.correlationID
                        ), let coverage = witnessCoverage {
                            witnessCoverage = GitWorktreeCreationWitnessCoverage(
                                startedAtUptimeNanoseconds: coverage.startedAtUptimeNanoseconds,
                                endedAtUptimeNanoseconds: coverage.endedAtUptimeNanoseconds,
                                startEventID: coverage.startEventID,
                                endEventID: coverage.endEventID,
                                stableWatchRootAvailableBeforeMutation: coverage
                                    .stableWatchRootAvailableBeforeMutation,
                                destinationWasAbsentBeforeMutation: coverage.destinationWasAbsentBeforeMutation,
                                destinationWasStrictDescendant: coverage.destinationWasStrictDescendant,
                                stableWatchRootUnchangedAfterInitialization: coverage
                                    .stableWatchRootUnchangedAfterInitialization,
                                streamCreationSucceeded: coverage.streamCreationSucceeded,
                                streamStartedBeforeMutation: coverage.streamStartedBeforeMutation,
                                activationFlushCompleted: coverage.activationFlushCompleted,
                                activationCallbackBarrierCompleted: coverage
                                    .activationCallbackBarrierCompleted,
                                streamEndedAfterInitialization: coverage.streamEndedAfterInitialization,
                                endingFlushCompleted: coverage.endingFlushCompleted,
                                endingCallbackBarrierCompleted: coverage.endingCallbackBarrierCompleted,
                                startAcceptedCallbackWatermark: coverage.startAcceptedCallbackWatermark,
                                endAcceptedCallbackWatermark: coverage.endAcceptedCallbackWatermark,
                                acceptedCallbackCount: coverage.acceptedCallbackCount,
                                acceptedEventCount: coverage.acceptedEventCount,
                                acceptedDestinationEventCount: coverage.acceptedDestinationEventCount,
                                acceptedNonDestinationEventCount: coverage.acceptedNonDestinationEventCount,
                                mustScanSubDirs: coverage.mustScanSubDirs,
                                rootChanged: coverage.rootChanged,
                                userDropped: coverage.userDropped,
                                kernelDropped: coverage.kernelDropped,
                                eventIDsWrapped: coverage.eventIDsWrapped,
                                eventIDRegressed: coverage.eventIDRegressed,
                                lifetimeExceeded: coverage.lifetimeExceeded,
                                hadGap: true,
                                hadDrop: coverage.hadDrop,
                                overflowed: coverage.overflowed
                            )
                        }
                        if var decision = receiptDecision {
                            Self.applyReceiptWitnessCoverage(witnessCoverage, to: &decision)
                            receiptDecision = decision
                        }
                    #endif
                    if let mutationToken {
                        await authority.finishMutation(mutationToken, outcome: .succeeded)
                    }
                    #if DEBUG
                        let targetAuthorityWasAttempted = targetLayout != nil
                            && initializationContext != nil
                            && parentEvidence != nil
                    #endif
                    var targetAuthority: GitWorkspaceAuthoritySnapshot? = if let targetLayout,
                                                                             let initializationContext,
                                                                             parentEvidence != nil
                    {
                        try? await generationFencedAuthoritySnapshot(
                            layout: targetLayout,
                            prefix: initializationContext.repositoryRelativeRootPrefix
                        )
                    } else {
                        nil
                    }
                    #if DEBUG
                        if consumeReceiptCreationFailureForTesting(
                            .targetAuthorityUnavailable,
                            correlationID: initializationContext?.correlationID
                        ) {
                            targetAuthority = nil
                        }
                        receiptDecision?.targetAuthorityCapture = if targetAuthorityWasAttempted {
                            targetAuthority == nil ? .failed : .succeeded
                        } else {
                            .notAttempted
                        }
                    #endif
                    let includeCopyHadFailures = includeCopyResult.map {
                        !$0.skippedSummaries.isEmpty || !$0.errorSummaries.isEmpty
                    } ?? false
                    // Opt-in untracked copies are not part of the parent snapshot's ignored-file
                    // model, so they conservatively disable receipt reuse.
                    var includeCopyWasComplete = reusableReceiptDestinationIsEligible
                        && !includeCopyHadFailures
                        && (includeCopyResult.map {
                            $0.copiedCount == $0.matchedCount
                                && $0.copiedRelativePaths.count == $0.copiedCount
                                && $0.copiedUntrackedCount == 0
                        } ?? true)
                    #if DEBUG
                        if consumeReceiptCreationFailureForTesting(
                            .includeCopyIncomplete,
                            correlationID: initializationContext?.correlationID
                        ) {
                            includeCopyWasComplete = false
                        }
                        receiptDecision?.includeCopyResultPresent = includeCopyResult != nil
                        receiptDecision?.includeCopyComplete = includeCopyWasComplete
                        receiptDecision?.includeCopyHadFailures = includeCopyHadFailures
                        receiptDecision?.targetLayoutPresent = targetLayout != nil
                        receiptDecision?.targetLayoutLinked = targetLayout?.isLinkedWorktree
                        if let sourceLayout, let targetLayout {
                            receiptDecision?.commonDirectoryMatch = Self.receiptMatch(
                                sourceLayout.commonDir.standardizedFileURL.path
                                    == targetLayout.commonDir.standardizedFileURL.path
                            )
                        }
                        if let sourceDescriptor = worktrees.first(where: {
                            $0.path == repoURL.standardizedFileURL.path
                        }) {
                            receiptDecision?.repositoryIDDigest = WorkspaceContextStartupInstrumentation
                                .receiptDecisionDigest(
                                    sourceDescriptor.repository.repositoryID,
                                    domain: .repositoryID
                                )
                            receiptDecision?.repositoryIDMatch = Self.receiptMatch(
                                sourceDescriptor.repository.repositoryID == created.repository.repositoryID
                            )
                        }
                        if let parentEvidence, let targetAuthority {
                            receiptDecision?.repositoryNamespaceMatch = Self.receiptMatch(
                                parentEvidence.lease.snapshot.repositoryNamespace
                                    == targetAuthority.repositoryNamespace
                            )
                            receiptDecision?.targetPrefixMatch = Self.receiptMatch(
                                targetAuthority.repositoryRelativeRootPrefix
                                    == initializationContext?.repositoryRelativeRootPrefix
                            )
                            receiptDecision?.targetTreeAuthorityMatch = Self.receiptMatch(
                                targetAuthority.treeOID == parentEvidence.baseTree
                            )
                        }
                    #endif

                    let receipt: GitWorktreeCreationReceipt? = if let initializationContext,
                                                                  let parentEvidence,
                                                                  let targetLayout,
                                                                  let targetAuthority,
                                                                  let witnessCoverage
                    {
                        GitWorktreeCreationReceipt(
                            id: UUID(),
                            agentSessionID: initializationContext.agentSessionID,
                            correlationID: initializationContext.correlationID,
                            standardizedLogicalRootPath: initializationContext.standardizedLogicalRootPath,
                            expectedOwnerBindingGeneration: initializationContext.expectedOwnerBindingGeneration,
                            mutationID: mutationToken?.id ?? UUID(),
                            parentSnapshotIdentity: parentEvidence.snapshot.identity,
                            parentCompatibilityKey: parentEvidence.snapshot.compatibilityKey,
                            parentAuthorityBefore: parentEvidence.lease.snapshot,
                            targetAuthorityAfter: targetAuthority,
                            requestedBaseRef: mutationRequest.baseRef,
                            resolvedBaseTreeOID: parentEvidence.baseTree,
                            repositoryRelativeRootPrefix: initializationContext.repositoryRelativeRootPrefix,
                            plannedTargetPath: mutationRequest.path.standardizedFileURL.path,
                            actualTargetPath: created.path,
                            exactCopiedRelativePaths: includeCopyResult?.copiedRelativePaths ?? [],
                            includeCopyHadFailures: includeCopyHadFailures,
                            includeCopyWasComplete: includeCopyWasComplete,
                            destinationIsAppManaged: destinationIsAppManaged,
                            worktree: created,
                            targetLayout: targetLayout,
                            witnessCoverage: witnessCoverage,
                            expiresAtUptimeNanoseconds: witnessCoverage.endedAtUptimeNanoseconds
                                + UInt64(60 * NSEC_PER_SEC)
                        )
                    } else {
                        nil
                    }
                    let initializationFallbackReason: WorkspaceRootSeedFallbackReason? = if initializationContext?.observeReceipt == true {
                        if !destinationIsAppManaged {
                            .unsupportedDestination
                        } else if !includeCopyWasComplete {
                            .includeCopyFailure
                        } else if receipt == nil {
                            .authorityUnstable
                        } else {
                            nil
                        }
                    } else {
                        nil
                    }
                    #if DEBUG
                        if let initializationContext,
                           var receiptDecision,
                           receiptCreationTerminalClaim?.claim() == true
                        {
                            receiptDecision.receiptEmitted = receipt != nil
                            receiptDecision.receiptFallbackReason = receipt?.fallbackReason()
                            receiptDecision.initializationFallbackReason = initializationFallbackReason
                            receiptDecision.outcome = receipt == nil ? .receiptAbsent : .receiptEmitted
                            WorkspaceContextStartupInstrumentation.recordReceiptCreationDecision(
                                correlationID: initializationContext.correlationID,
                                decision: receiptDecision
                            )
                        }
                    #endif
                    #if DEBUG
                        let benchmarkPostMutationFinished = DispatchTime.now().uptimeNanoseconds
                        WorkspaceContextStartupInstrumentation.recordBenchmarkMutationWork(
                            tag: WorkspaceContextStartupInstrumentation.currentBenchmarkMetricTag,
                            mutationDurationMicroseconds: (
                                benchmarkMutationFinished - benchmarkMutationStarted
                            ) / 1000,
                            postMutationFinalizationMicroseconds: (
                                benchmarkPostMutationFinished - benchmarkPostMutationStarted
                            ) / 1000
                        )
                    #endif
                    return WorkspaceGitWorktreeCreateResult(
                        descriptor: created,
                        includeCopyResult: includeCopyResult,
                        checkoutReport: checkoutReport,
                        initializationReceipt: receipt,
                        initializationFallbackReason: initializationFallbackReason
                    )
                } catch is CancellationError {
                    let witnessCoverage: GitWorktreeCreationWitnessCoverage? = if let activeWitnessSession = witnessSession {
                        await creationReceiptCoordinator.finish(activeWitnessSession)
                    } else {
                        nil
                    }
                    if let mutationToken {
                        await authority.finishMutation(mutationToken, outcome: .cancelled)
                    }
                    #if DEBUG
                        if let initializationContext,
                           var receiptDecision,
                           receiptCreationTerminalClaim?.claim() == true
                        {
                            Self.applyReceiptWitnessCoverage(witnessCoverage, to: &receiptDecision)
                            receiptDecision.outcome = .cancelled
                            WorkspaceContextStartupInstrumentation.recordReceiptCreationDecision(
                                correlationID: initializationContext.correlationID,
                                decision: receiptDecision,
                                terminal: true
                            )
                        }
                    #endif
                    throw CancellationError()
                } catch {
                    let witnessCoverage: GitWorktreeCreationWitnessCoverage? = if let activeWitnessSession = witnessSession {
                        await creationReceiptCoordinator.finish(activeWitnessSession)
                    } else {
                        nil
                    }
                    if let mutationToken {
                        await authority.finishMutation(mutationToken, outcome: .failed)
                    }
                    #if DEBUG
                        if let initializationContext,
                           var receiptDecision,
                           receiptCreationTerminalClaim?.claim() == true
                        {
                            Self.applyReceiptWitnessCoverage(witnessCoverage, to: &receiptDecision)
                            receiptDecision.outcome = .failed
                            WorkspaceContextStartupInstrumentation.recordReceiptCreationDecision(
                                correlationID: initializationContext.correlationID,
                                decision: receiptDecision,
                                terminal: true
                            )
                        }
                    #endif
                    throw error
                }
            }
        } catch {
            #if DEBUG
                if let initializationContext,
                   var receiptDecision = initialReceiptDecision,
                   receiptCreationTerminalClaim?.claim() == true
                {
                    receiptDecision.outcome = error is CancellationError ? .cancelled : .failed
                    WorkspaceContextStartupInstrumentation.recordReceiptCreationDecision(
                        correlationID: initializationContext.correlationID,
                        decision: receiptDecision,
                        terminal: true
                    )
                }
            #endif
            throw error
        }
    }

    func reusableParentEvidence(
        layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix
    ) async throws -> (lease: GitWorkspaceAuthorityLease, snapshot: WorkspaceRootReusableSnapshot)? {
        #if DEBUG
            let diagnosticTrace = Self.currentReceiptParentLookupTrace
        #endif
        let currentLease = try? await currentAuthorityLease(layout: layout, prefix: prefix)
        #if DEBUG
            diagnosticTrace?.currentLeasePresent = currentLease != nil
            if let currentLease {
                diagnosticTrace?.currentLeaseCurrentAtSnapshotLookup = await workspaceStateAuthority.isCurrent(
                    currentLease
                )
            }
        #endif
        if let currentLease {
            let currentSnapshot = await workspaceStateAuthority.currentReusableSnapshot(capturedUsing: currentLease)
            #if DEBUG
                diagnosticTrace?.currentSnapshotPresent = currentSnapshot != nil
                diagnosticTrace?.currentSnapshotContentAddressValid = currentSnapshot?.hasValidContentAddress()
                diagnosticTrace?.currentSnapshotSHA256 = currentSnapshot?.identity.sha256
            #endif
            if let currentSnapshot {
                #if DEBUG
                    diagnosticTrace?.route = .currentAlias
                    diagnosticTrace?.failure = .none
                #endif
                return (currentLease, currentSnapshot)
            }
            #if DEBUG
                diagnosticTrace?.failure = .currentSnapshotUnavailable
            #endif
        } else {
            #if DEBUG
                diagnosticTrace?.currentLeaseCurrentAtSnapshotLookup = false
                diagnosticTrace?.failure = .currentLeaseUnavailable
            #endif
        }

        var discoveryObservation: GitWorkspaceMetadataMonitor.RetainToken?
        var replacementObservation: GitWorkspaceMetadataMonitor.RetainToken?
        do {
            let discoveryToken: GitWorkspaceMetadataMonitor.RetainToken
            do {
                discoveryToken = try await workspaceStateAuthority.retainMetadataObservation(for: layout)
            } catch {
                #if DEBUG
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .recoveryObservationUnavailable
                #endif
                throw error
            }
            discoveryObservation = discoveryToken
            let discovery = try await workspaceAuthoritySnapshot(in: layout, prefix: prefix)
            let discoveredExternalPaths = Self.canonicalPathSet(
                discovery.metadata.resolvedExternalAuthorityPaths
            )
            let observation: GitWorkspaceMetadataMonitor.RetainToken
            do {
                observation = try await workspaceStateAuthority.retainMetadataObservation(
                    for: layout,
                    additionalAuthorityPaths: discovery.metadata.resolvedExternalAuthorityPaths
                )
            } catch {
                #if DEBUG
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .recoveryObservationUnavailable
                #endif
                throw error
            }
            replacementObservation = observation
            await workspaceStateAuthority.releaseMetadataObservation(discoveryToken)
            discoveryObservation = nil

            let scope = GitWorkspaceAuthorityScopeKey(
                repositoryKey: GitWorkspaceAuthorityRepositoryKey(layout: layout),
                repositoryRelativeRootPrefix: prefix
            )
            let captureToken: GitWorkspaceAuthorityCaptureToken
            switch await workspaceStateAuthority.beginCollection(scopeKey: scope) {
            case let .success(value): captureToken = value
            case .failure:
                #if DEBUG
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .recoveryCollectionUnavailable
                #endif
                await workspaceStateAuthority.releaseMetadataObservation(observation)
                return nil
            }
            let captured = try await workspaceAuthoritySnapshot(in: layout, prefix: prefix)
            guard Self.canonicalPathSet(captured.metadata.resolvedExternalAuthorityPaths) == discoveredExternalPaths else {
                #if DEBUG
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .externalAuthorityChanged
                #endif
                await workspaceStateAuthority.releaseMetadataObservation(observation)
                return nil
            }
            guard await workspaceStateAuthority.metadataObservationIsCurrent(
                observation,
                for: layout,
                additionalAuthorityPaths: captured.metadata.resolvedExternalAuthorityPaths,
                expectedAcceptedWatermark: captureToken.acceptedMetadataWatermark
            ) else {
                #if DEBUG
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .recoveryObservationStale
                #endif
                await workspaceStateAuthority.releaseMetadataObservation(observation)
                return nil
            }
            let lease: GitWorkspaceAuthorityLease
            switch await workspaceStateAuthority.install(captured.snapshot, capturedUsing: captureToken) {
            case let .success(value): lease = value
            case .failure:
                #if DEBUG
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .recoveryInstallFailed
                #endif
                await workspaceStateAuthority.releaseMetadataObservation(observation)
                return nil
            }
            guard let snapshot = await workspaceStateAuthority.reusableSnapshot(compatibleWith: captured.snapshot) else {
                #if DEBUG
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .compatibleSnapshotMissing
                #endif
                await workspaceStateAuthority.releaseMetadataObservation(observation)
                return nil
            }
            replacementObservation = nil
            guard await workspaceStateAuthority.admitReusableSnapshot(
                snapshot,
                capturedUsing: lease,
                observationToken: observation
            ) else {
                #if DEBUG
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .recoveryAdmissionFailed
                #endif
                return nil
            }
            #if DEBUG
                diagnosticTrace?.route = .recovered
                diagnosticTrace?.failure = .none
            #endif
            return (lease, snapshot)
        } catch {
            #if DEBUG
                if diagnosticTrace?.route != .failed {
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .unexpected
                }
            #endif
            if let discoveryObservation {
                await workspaceStateAuthority.releaseMetadataObservation(discoveryObservation)
            }
            if let replacementObservation {
                await workspaceStateAuthority.releaseMetadataObservation(replacementObservation)
            }
            throw error
        }
    }
}
