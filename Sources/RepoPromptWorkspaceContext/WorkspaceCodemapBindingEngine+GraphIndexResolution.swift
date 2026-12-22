import Foundation
import OSLog
import RepoPromptCodeMapCore
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptPersistence
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceCore

extension WorkspaceCodemapBindingEngine {
    func graphIndexEntry(
        candidate: WorkspaceCodemapGraphIndexCatalogCandidate,
        pipelineIdentity: CodeMapPipelineIdentity,
        repositoryRelativePath: String,
        record: CodeMapRootManifestRecord
    ) -> WorkspaceCodemapGraphIndexEntry? {
        guard record.repositoryRelativePath == repositoryRelativePath,
              record.bindingGeneration == candidate.requestGeneration,
              record.locatorIdentity.pipelineIdentity == pipelineIdentity,
              record.artifactKey.pipelineIdentity == pipelineIdentity
        else {
            incrementCounter(\.graphIndexEnvelopeStale)
            emit(.graphIndexEnvelopeStale, graphIndexPhase: .loadingEnvelopes)
            return nil
        }
        let outcome: WorkspaceCodemapGraphIndexEntryOutcome
        switch record.outcome {
        case .ready, .readyNoSymbols:
            guard let envelope = record.contributionEnvelope,
                  envelope.identity.schemaVersion == CodeMapSelectionGraphContribution.currentSchemaVersion,
                  envelope.identity.policyVersion == CodeMapSelectionGraphContribution.currentPolicyVersion
            else {
                incrementCounter(\.graphIndexEnvelopeStale)
                emit(.graphIndexEnvelopeStale, graphIndexPhase: .loadingEnvelopes)
                return nil
            }
            let contribution = CodeMapSelectionGraphContribution(
                artifactKey: record.artifactKey,
                definitions: envelope.sortedUniqueDefinitions,
                references: envelope.sortedUniqueReferences
            )
            guard CodeMapRootManifestContributionIdentity(contribution) == envelope.identity else {
                incrementCounter(\.graphIndexEnvelopeInvalid)
                emit(.graphIndexEnvelopeInvalid, graphIndexPhase: .loadingEnvelopes)
                return nil
            }
            outcome = envelope.sortedUniqueDefinitions.isEmpty && envelope.sortedUniqueReferences.isEmpty
                ? .empty(contribution)
                : .contributed(contribution)
            incrementCounter(\.graphIndexEnvelopeHits)
            emit(.graphIndexEnvelopeHit, graphIndexPhase: .loadingEnvelopes)
        case .terminalOversize:
            outcome = .terminalArtifact(.oversize)
            incrementCounter(\.graphIndexTerminalRecordHits)
            emit(.graphIndexTerminalRecordHit, graphIndexPhase: .loadingEnvelopes)
        case .terminalDecodeFailure:
            outcome = .terminalArtifact(.decodeFailed)
            incrementCounter(\.graphIndexTerminalRecordHits)
            emit(.graphIndexTerminalRecordHit, graphIndexPhase: .loadingEnvelopes)
        case .terminalParseFailure:
            outcome = .terminalArtifact(.parseFailed)
            incrementCounter(\.graphIndexTerminalRecordHits)
            emit(.graphIndexTerminalRecordHit, graphIndexPhase: .loadingEnvelopes)
        }
        return WorkspaceCodemapGraphIndexEntry(
            identity: candidate.identity,
            requestGeneration: candidate.requestGeneration,
            pathGeneration: candidate.pathGeneration,
            pipelineIdentity: pipelineIdentity,
            outcome: outcome
        )
    }

    func graphIndexAutomaticSelectionRecordIsRetainable(
        rootEpoch: WorkspaceCodemapRootEpoch,
        pipelineIdentity: CodeMapPipelineIdentity,
        repositoryRelativePath: String
    ) -> Bool {
        guard case let .eligible(session)? = roots[rootEpoch],
              let pipeline = session.pipelines[pipelineIdentity],
              let gitPipeline = pipeline.git
        else { return false }
        guard gitPipeline.automaticSelectionCandidateRecords[repositoryRelativePath] == nil else { return true }
        let retainedCount = session.pipelines.values.reduce(0) {
            addingSaturating($0, $1.git?.automaticSelectionCandidateRecords.count ?? 0)
        }
        return retainedCount < policy.maximumRetainedManifestRecordCountPerRoot
    }

    func retainGraphIndexAutomaticSelectionRecord(
        rootEpoch: WorkspaceCodemapRootEpoch,
        pipelineIdentity: CodeMapPipelineIdentity,
        record: CodeMapRootManifestRecord
    ) {
        guard record.contributionEnvelope != nil,
              graphIndexAutomaticSelectionRecordIsRetainable(
                  rootEpoch: rootEpoch,
                  pipelineIdentity: pipelineIdentity,
                  repositoryRelativePath: record.repositoryRelativePath
              )
        else { return }
        // Runs once per warm graph-index candidate: move the session and pipeline out of their
        // containers so the retained-record table is updated in place instead of copied.
        guard case var .eligible(session)? = roots.removeValue(forKey: rootEpoch) else { return }
        defer { roots[rootEpoch] = .eligible(session) }
        guard var pipeline = session.pipelines.removeValue(forKey: pipelineIdentity) else { return }
        defer { session.pipelines[pipelineIdentity] = pipeline }
        guard pipeline.git != nil else { return }
        pipeline.git?.automaticSelectionCandidateRecords[record.repositoryRelativePath] = record
    }

    func resolveGraphIndexCandidate(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        candidate: WorkspaceCodemapGraphIndexCatalogCandidate,
        pipelineIdentity: CodeMapPipelineIdentity,
        classification: GitBlobIdentityClassification,
        sourceAuthority: WorkspaceCodemapSourceAuthorityToken?
    ) async -> GraphIndexCandidateResolution {
        guard let job = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch),
              case let .eligible(session)? = roots[rootEpoch],
              session.id == job.sessionID,
              let pipeline = session.pipelines[pipelineIdentity],
              let binding = classificationBinding(
                  classification,
                  session: session,
                  expectedRelativePath: candidate.identity.standardizedRelativePath
              )
        else {
            // A Git failure classifies every path as unsupported without repository coordinates, so
            // it surfaces here as a binding mismatch rather than as its own outcome below.
            let isGitWide = Self.isGitWideFailure(classification.outcome)
            return .transient(isGitWide ? .gitClassificationFailed : .rootStateChanged)
        }

        switch classification.outcome {
        case .securityExcluded:
            return .entry(WorkspaceCodemapGraphIndexEntry(
                identity: candidate.identity,
                requestGeneration: candidate.requestGeneration,
                pathGeneration: candidate.pathGeneration,
                pipelineIdentity: pipelineIdentity,
                outcome: .terminalExcluded(.securityExcluded)
            ), manifestRecord: nil)
        case let .unsupported(reason):
            let exclusion: WorkspaceCodemapGraphTerminalExclusionReason
            switch reason {
            case .gitlink: exclusion = .gitlink
            case .nonRegularFile: exclusion = .nonRegular
            case .unsupportedGit, .invalidObjectFormat, .invalidPath, .unknownIndexMode:
                return .transient(.gitClassificationFailed)
            }
            return .entry(WorkspaceCodemapGraphIndexEntry(
                identity: candidate.identity,
                requestGeneration: candidate.requestGeneration,
                pathGeneration: candidate.pathGeneration,
                pipelineIdentity: pipelineIdentity,
                outcome: .terminalExcluded(exclusion)
            ), manifestRecord: nil)
        case .unavailable:
            return await graphIndexFileFailure(candidate, otherwise: .sourceUnavailable)
        case .oidEligible, .requiresValidatedWorktreeBytes:
            break
        }

        guard let sourceAuthority else {
            return await graphIndexFileFailure(candidate, otherwise: .sourceAuthorityUnavailable)
        }
        guard !Task.isCancelled,
              sourceAuthority.isFactoryValidated,
              sourceAuthority.rootEpoch == rootEpoch,
              sourceAuthority.rootAuthority == job.rootAuthority,
              sourceAuthority.candidateRootRelativePath == candidate.identity.standardizedRelativePath,
              sourceAuthority.standardizedRepositoryRelativePath == binding.repositoryRelativePath,
              sourceAuthority.pathGeneration == candidate.pathGeneration,
              sourceAuthority.ingressGeneration == job.ingressGeneration,
              graphIndexCandidateIsCurrent(
                  jobID: jobID,
                  rootEpoch: rootEpoch,
                  candidate: candidate,
                  pipelineIdentity: pipelineIdentity
              )
        else { return .transient(.rootStateChanged) }

        switch classification.outcome {
        case let .oidEligible(blobOID):
            guard let gitCapability = session.capability.gitCapability,
                  let repositoryRelativePath = binding.repositoryRelativePath
            else { return .transient(.rootStateChanged) }
            incrementCounter(\.cleanClassifications)
            let locator = GitBlobCodeMapLocatorIdentity(
                repositoryNamespace: gitCapability.repositoryNamespace,
                blobOID: blobOID,
                pipelineIdentity: pipelineIdentity
            )
            var sourceReservation: UInt64 = 0
            defer {
                if sourceReservation > 0 {
                    releaseGraphIndexSourceBytes(
                        jobID: jobID,
                        rootEpoch: rootEpoch,
                        byteCount: sourceReservation
                    )
                }
            }
            let resolved: ResolvedArtifact
            do {
                switch try await Self.resolveCleanFastPath(
                    runtime: runtime,
                    locator: locator,
                    manifestRecord: nil,
                    ownerID: jobID,
                    priority: .background
                ) {
                case let .ready(fastPath):
                    resolved = fastPath
                case let .miss(miss):
                    recordGraphIndexFastPathMiss(miss, rootEpoch: rootEpoch)
                    let reservation = UInt64(policy.maximumValidatedWorktreeByteCount)
                    switch reserveGraphIndexResources(
                        jobID: jobID,
                        rootEpoch: rootEpoch,
                        retainedSourceBytes: reservation,
                        preserveForegroundSourceAllowance: true
                    ) {
                    case .reserved:
                        break
                    case let .retry(cause):
                        return .transient(cause)
                    case let .budget(budget):
                        return .budget(budget)
                    }
                    sourceReservation = reservation
                    resolved = try await Self.materializeAndResolveClean(
                        runtime: runtime,
                        materializationService: materializationService,
                        capability: gitCapability,
                        language: candidate.language,
                        locator: locator,
                        ownerID: jobID,
                        priority: .background
                    )
                }
            } catch GitBlobSourceMaterializationError.oversized {
                guard !Task.isCancelled,
                      graphIndexCandidateIsCurrent(
                          jobID: jobID,
                          rootEpoch: rootEpoch,
                          candidate: candidate,
                          pipelineIdentity: pipelineIdentity
                      )
                else { return .transient(.sourceChanged) }
                return .entry(
                    terminalOversizeGraphIndexEntry(
                        candidate: candidate,
                        pipelineIdentity: pipelineIdentity
                    ),
                    manifestRecord: nil
                )
            } catch {
                return .transient(.artifactBuildFailed)
            }
            guard !Task.isCancelled,
                  graphIndexCandidateIsCurrent(
                      jobID: jobID,
                      rootEpoch: rootEpoch,
                      candidate: candidate,
                      pipelineIdentity: pipelineIdentity
                  ), let association = resolved.association,
                  let mode = gitMode(classification)
            else { return .transient(.sourceChanged) }
            recordGraphIndexResolutionTelemetry(
                resolved,
                rootEpoch: rootEpoch,
                locatorMissAlreadyRecorded: sourceReservation > 0
            )
            guard let entry = graphIndexEntry(
                candidate: candidate,
                pipelineIdentity: pipelineIdentity,
                artifactKey: resolved.resolution.handle.key,
                outcome: resolved.resolution.handle.outcome
            ), let record = try? makeManifestRecord(
                session: session,
                pipeline: pipeline,
                repositoryRelativePath: repositoryRelativePath,
                gitMode: mode,
                association: association,
                bindingGeneration: candidate.requestGeneration
            ) else { return .transient(.artifactBuildFailed) }
            return .entry(entry, manifestRecord: record)

        case let .requiresValidatedWorktreeBytes(reason):
            incrementCounter(\.worktreeClassifications)
            let sourceReservation = UInt64(policy.maximumValidatedWorktreeByteCount)
            switch reserveGraphIndexResources(
                jobID: jobID,
                rootEpoch: rootEpoch,
                retainedSourceBytes: sourceReservation,
                preserveForegroundSourceAllowance: true
            ) {
            case .reserved:
                break
            case let .retry(cause):
                return .transient(cause)
            case let .budget(budget):
                return .budget(budget)
            }
            defer {
                releaseGraphIndexSourceBytes(
                    jobID: jobID,
                    rootEpoch: rootEpoch,
                    byteCount: sourceReservation
                )
            }
            let validated: ValidatedRawFileContentSnapshot
            do {
                validated = try await sourceReader.read(
                    candidate.identity,
                    sourceAuthority.acceptedPostPathFingerprint,
                    policy.maximumValidatedWorktreeByteCount,
                    jobID
                )
            } catch FileSystemError.fileTooLarge {
                guard !Task.isCancelled,
                      graphIndexCandidateIsCurrent(
                          jobID: jobID,
                          rootEpoch: rootEpoch,
                          candidate: candidate,
                          pipelineIdentity: pipelineIdentity
                      )
                else { return .transient(.sourceChanged) }
                return .entry(
                    terminalOversizeGraphIndexEntry(
                        candidate: candidate,
                        pipelineIdentity: pipelineIdentity
                    ),
                    manifestRecord: nil
                )
            } catch {
                return await graphIndexFileFailure(candidate, otherwise: .sourceReadFailed)
            }
            guard !Task.isCancelled,
                  graphIndexCandidateIsCurrent(
                      jobID: jobID,
                      rootEpoch: rootEpoch,
                      candidate: candidate,
                      pipelineIdentity: pipelineIdentity
                  )
            else { return .transient(.sourceChanged) }
            incrementCounter(\.validatedWorktreeReads)
            addToCounter(\.validatedWorktreeBytes, UInt64(validated.data.count))
            let source = CodeMapSourceSnapshot(validatedContent: validated)
            guard let input = try? CodeMapArtifactBuildInput(source: source, language: candidate.language) else {
                return .transient(.languageUnavailable)
            }
            let result: CodeMapArtifactBuildCoordinatorResult
            do {
                result = try await runtime.coordinator.resolve(CodeMapArtifactBuildRequest(
                    ownerID: jobID,
                    priority: .background,
                    target: .source(input)
                ))
            } catch {
                return .transient(.artifactBuildFailed)
            }
            guard !Task.isCancelled,
                  graphIndexCandidateIsCurrent(
                      jobID: jobID,
                      rootEpoch: rootEpoch,
                      candidate: candidate,
                      pipelineIdentity: pipelineIdentity
                  ), case let .ready(resolution) = result,
                  let entry = graphIndexEntry(
                      candidate: candidate,
                      pipelineIdentity: pipelineIdentity,
                      artifactKey: resolution.handle.key,
                      outcome: resolution.handle.outcome
                  )
            else { return .transient(.artifactBuildFailed) }
            recordGraphIndexBuildTelemetry(resolution, rootEpoch: rootEpoch)
            _ = reason
            return .entry(entry, manifestRecord: nil)

        case .unavailable, .securityExcluded, .unsupported:
            return .transient(.rootStateChanged)
        }
    }

    /// Attributes a failure to the file only when the file itself still shows the fault.
    private func graphIndexFileFailure(
        _ candidate: WorkspaceCodemapGraphIndexCatalogCandidate,
        otherwise cause: WorkspaceCodemapGraphIndexFailureCause
    ) async -> GraphIndexCandidateResolution {
        guard !Task.isCancelled else { return .transient(cause) }
        let identity = candidate.identity
        // Off the actor: opening a file on a slow volume must not stall unrelated roots.
        let fault = await Task.detached(priority: .utility) {
            WorkspaceCodemapGraphIndexFileFault.observed(
                rootPath: identity.standardizedRootPath,
                relativePath: identity.standardizedRelativePath
            )
        }.value
        return fault.map { .fileFault($0) } ?? .transient(cause)
    }

    /// Counts one more failure against `candidate` and returns whether it is now left out.
    func recordGraphIndexFileFault(
        _ fault: WorkspaceCodemapGraphIndexFileFault,
        candidate: WorkspaceCodemapGraphIndexCatalogCandidate,
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> Bool {
        let fileID = candidate.identity.fileID
        let previous = graphIndexFileFaults[rootEpoch]?[fileID].flatMap {
            $0.candidate.pathGeneration == candidate.pathGeneration ? $0 : nil
        }
        let record = GraphIndexFileFaultRecord(
            candidate: candidate,
            jobID: jobID,
            fault: fault,
            consecutiveCount: min(
                (previous?.consecutiveCount ?? 0) + 1,
                GraphIndexFileFaultRecord.exclusionThreshold
            )
        )
        graphIndexFileFaults[rootEpoch, default: [:]][fileID] = record
        guard record.isExcluded else { return false }
        if previous?.isExcluded != true {
            Self.graphIndexLogger.error(
                """
                graph index excluded a file: fault=\(fault.rawValue, privacy: .public) \
                root=\(rootEpoch.rootID.uuidString, privacy: .public) \
                file=\(candidate.identity.standardizedRelativePath, privacy: .private)
                """
            )
        }
        if previous?.isExcluded != true || previous?.fault != fault {
            publishGraphIndexExecutionState(rootEpoch: rootEpoch)
        }
        return true
    }

    func clearGraphIndexFileFault(fileID: UUID, rootEpoch: WorkspaceCodemapRootEpoch) {
        guard let removed = graphIndexFileFaults[rootEpoch]?.removeValue(forKey: fileID) else { return }
        if removed.isExcluded { publishGraphIndexExecutionState(rootEpoch: rootEpoch) }
    }

    /// A finished enumeration saw every file, so faults it did not observe belong to files that left.
    func dropGraphIndexFileFaultsNotObserved(by jobID: UUID, rootEpoch: WorkspaceCodemapRootEpoch) {
        guard let faults = graphIndexFileFaults[rootEpoch] else { return }
        let observed = faults.filter { $0.value.jobID == jobID }
        guard observed.count != faults.count else { return }
        graphIndexFileFaults[rootEpoch] = observed
        publishGraphIndexExecutionState(rootEpoch: rootEpoch)
    }

    func graphIndexExclusions(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> [WorkspaceCodemapGraphIndexExclusion] {
        let excluded = (graphIndexFileFaults[rootEpoch] ?? [:]).values.filter(\.isExcluded)
        return WorkspaceCodemapGraphIndexFileFault.allCases.compactMap { fault in
            let count = excluded.count { $0.fault == fault }
            return count == 0 ? nil : .init(fault: fault, count: count)
        }
    }

    /// Whether Git itself failed, as opposed to reporting something about this one path.
    static func isGitWideFailure(_ outcome: GitBlobIdentityOutcome) -> Bool {
        switch outcome {
        case .unsupported(.unsupportedGit), .unsupported(.invalidObjectFormat): true
        default: false
        }
    }

    func graphIndexEntry(
        candidate: WorkspaceCodemapGraphIndexCatalogCandidate,
        pipelineIdentity: CodeMapPipelineIdentity,
        artifactKey: CodeMapArtifactKey,
        outcome: CodeMapSyntaxArtifactOutcome
    ) -> WorkspaceCodemapGraphIndexEntry? {
        let graphIndexOutcome: WorkspaceCodemapGraphIndexEntryOutcome = switch outcome {
        case let .ready(artifact):
            {
                let contribution = CodeMapSelectionGraphContribution(
                    artifactKey: artifactKey,
                    artifact: artifact
                )
                return contribution.sortedUniqueDefinitions.isEmpty &&
                    contribution.sortedUniqueReferences.isEmpty
                    ? .empty(contribution)
                    : .contributed(contribution)
            }()
        case .readyNoSymbols:
            .empty(CodeMapSelectionGraphContribution(
                artifactKey: artifactKey,
                definitions: [] as [String],
                references: [] as [String]
            ))
        case .oversize:
            .terminalArtifact(.oversize)
        case .decodeFailed:
            .terminalArtifact(.decodeFailed)
        case .parseFailed:
            .terminalArtifact(.parseFailed)
        }
        return WorkspaceCodemapGraphIndexEntry(
            identity: candidate.identity,
            requestGeneration: candidate.requestGeneration,
            pathGeneration: candidate.pathGeneration,
            pipelineIdentity: pipelineIdentity,
            outcome: graphIndexOutcome
        )
    }

    func terminalOversizeGraphIndexEntry(
        candidate: WorkspaceCodemapGraphIndexCatalogCandidate,
        pipelineIdentity: CodeMapPipelineIdentity
    ) -> WorkspaceCodemapGraphIndexEntry {
        WorkspaceCodemapGraphIndexEntry(
            identity: candidate.identity,
            requestGeneration: candidate.requestGeneration,
            pathGeneration: candidate.pathGeneration,
            pipelineIdentity: pipelineIdentity,
            outcome: .terminalArtifact(.oversize)
        )
    }

    func recordGraphIndexFastPathMiss(
        _ miss: CodeMapArtifactCoordinatorMiss,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) {
        switch miss {
        case .locatorNotFound:
            incrementCounter(\.graphIndexLocatorMisses)
            emit(.graphIndexLocatorMiss, rootEpoch: rootEpoch)
        case .corruptLocator:
            incrementCounter(\.graphIndexLocatorCorruptions)
            emit(.graphIndexLocatorCorrupt, rootEpoch: rootEpoch)
        case .locatorHitWithMissingArtifact:
            incrementCounter(\.graphIndexLocatorMisses)
            incrementCounter(\.graphIndexCASMisses)
            emit(.graphIndexLocatorMiss, rootEpoch: rootEpoch)
            emit(.graphIndexCASMiss, rootEpoch: rootEpoch)
        case .artifactKeyNotFound:
            incrementCounter(\.graphIndexCASMisses)
            emit(.graphIndexCASMiss, rootEpoch: rootEpoch)
        }
    }

    func recordGraphIndexResolutionTelemetry(
        _ resolved: ResolvedArtifact,
        rootEpoch: WorkspaceCodemapRootEpoch,
        locatorMissAlreadyRecorded: Bool = false
    ) {
        if !locatorMissAlreadyRecorded {
            switch resolved.resolution.locatorLookup {
            case .miss, .hitButArtifactMissing:
                incrementCounter(\.graphIndexLocatorMisses)
                emit(.graphIndexLocatorMiss, rootEpoch: rootEpoch)
            case .corrupt:
                incrementCounter(\.graphIndexLocatorCorruptions)
                emit(.graphIndexLocatorCorrupt, rootEpoch: rootEpoch)
            case .hit, .stale, .notRequested:
                break
            }
            if resolved.resolution.locatorLookup == .hitButArtifactMissing {
                incrementCounter(\.graphIndexCASMisses)
                emit(.graphIndexCASMiss, rootEpoch: rootEpoch)
            }
        }
        if resolved.materializedByteCount > 0 {
            incrementCounter(\.materializations)
            addToCounter(\.materializedBytes, resolved.materializedByteCount)
            emit(
                .materialization,
                rootEpoch: rootEpoch,
                numericValue: resolved.materializedByteCount
            )
        }
        recordGraphIndexBuildTelemetry(resolved.resolution, rootEpoch: rootEpoch)
    }

    func recordGraphIndexBuildTelemetry(
        _ resolution: CodeMapArtifactCoordinatorResolution,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) {
        switch resolution.buildProvenance {
        case .notNeeded:
            break
        case .joinedSharedBuild:
            incrementCounter(\.graphIndexArtifactBuildsJoined)
            incrementCounter(\.graphIndexArtifactBuildsCompleted)
            emit(.graphIndexArtifactBuildJoined, rootEpoch: rootEpoch)
            emit(.graphIndexArtifactBuildCompleted, rootEpoch: rootEpoch)
        case .performed:
            incrementCounter(\.graphIndexArtifactBuildsStarted)
            incrementCounter(\.graphIndexArtifactBuildsCompleted)
            emit(.graphIndexArtifactBuildStarted, rootEpoch: rootEpoch)
            emit(.graphIndexArtifactBuildCompleted, rootEpoch: rootEpoch)
        }
    }

    struct GraphIndexChangeGroup {
        let entries: [WorkspaceCodemapGraphIndexEntry]
        let byteCount: UInt64
    }

    enum GraphIndexChangeGroupingResult {
        case groups([GraphIndexChangeGroup])
        case retry(WorkspaceCodemapGraphIndexFailureCause)
        case budget(WorkspaceCodemapGraphIndexBudget)
    }

    func reserveGraphIndexChangeGroups(
        _ entries: [WorkspaceCodemapGraphIndexEntry],
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> GraphIndexChangeGroupingResult {
        var groups: [GraphIndexChangeGroup] = []
        var currentEntries: [WorkspaceCodemapGraphIndexEntry] = []
        var currentBytes: UInt64 = 0
        for entry in entries {
            let proposedEntries = currentEntries + [entry]
            let proposedBytes: UInt64
            switch WorkspaceCodemapGraphIndexByteAccounting.normalizedByteCount(
                entries: proposedEntries
            ) {
            case let .success(value): proposedBytes = value
            case let .failure(error): return .budget(graphIndexOverflowBudget(error))
            }
            if !currentEntries.isEmpty,
               proposedBytes > policy.maximumGraphIndexChangeByteCount
            {
                groups.append(GraphIndexChangeGroup(entries: currentEntries, byteCount: currentBytes))
                currentEntries = [entry]
                let singleEntryBytes: UInt64
                switch WorkspaceCodemapGraphIndexByteAccounting.normalizedByteCount(
                    entries: currentEntries
                ) {
                case let .success(value): singleEntryBytes = value
                case let .failure(error): return .budget(graphIndexOverflowBudget(error))
                }
                guard singleEntryBytes <= policy.maximumGraphIndexChangeByteCount else {
                    return .budget(WorkspaceCodemapGraphIndexBudget(
                        dimension: .retainedGraphIndexBytes,
                        attempted: singleEntryBytes,
                        limit: policy.maximumGraphIndexChangeByteCount
                    ))
                }
                currentBytes = singleEntryBytes
            } else {
                guard proposedBytes <= policy.maximumGraphIndexChangeByteCount else {
                    return .budget(WorkspaceCodemapGraphIndexBudget(
                        dimension: .retainedGraphIndexBytes,
                        attempted: proposedBytes,
                        limit: policy.maximumGraphIndexChangeByteCount
                    ))
                }
                currentEntries = proposedEntries
                currentBytes = proposedBytes
            }
        }
        if !currentEntries.isEmpty {
            groups.append(GraphIndexChangeGroup(entries: currentEntries, byteCount: currentBytes))
        }
        let retainedBytes = groups.reduce(0) { addingSaturating($0, $1.byteCount) }
        switch reserveGraphIndexResources(
            jobID: jobID,
            rootEpoch: rootEpoch,
            retainedGraphIndexBytes: retainedBytes
        ) {
        case .reserved: return .groups(groups)
        case let .retry(cause): return .retry(cause)
        case let .budget(budget): return .budget(budget)
        }
    }

    static func graphSlot(
        _ entry: WorkspaceCodemapGraphIndexEntry
    ) -> WorkspaceCodemapGraphSlot? {
        let state: WorkspaceCodemapGraphSlotState = switch entry.outcome {
        case let .contributed(contribution): .contributed(contribution)
        case let .empty(contribution): .empty(contribution)
        case let .terminalArtifact(reason): .terminalArtifact(reason)
        case let .terminalExcluded(reason): .terminalExcluded(reason)
        }
        let contribution: CodeMapSelectionGraphContribution? = switch entry.outcome {
        case let .contributed(value), let .empty(value): value
        case .terminalArtifact, .terminalExcluded: nil
        }
        let rootEpoch = WorkspaceCodemapRootEpoch(
            rootID: entry.identity.rootID,
            rootLifetimeID: entry.identity.rootLifetimeID
        )
        return try? WorkspaceCodemapGraphSlot.validated(
            rootEpoch: rootEpoch,
            identity: entry.identity,
            requestGeneration: entry.requestGeneration,
            pathGeneration: entry.pathGeneration,
            pipelineIdentity: entry.pipelineIdentity,
            state: state,
            diagnostics: WorkspaceCodemapGraphSlotDiagnostics(
                contributionDigest: contribution?.contributionDigest,
                source: .graphIndex
            )
        ).get()
    }

    func graphIndexCounts(
        _ entries: [WorkspaceCodemapGraphIndexEntry]
    ) -> WorkspaceCodemapGraphIndexCounts {
        var contributed: UInt64 = 0
        var empty: UInt64 = 0
        var terminalArtifact: UInt64 = 0
        var terminalExcluded: UInt64 = 0
        for entry in entries {
            switch entry.outcome {
            case .contributed: contributed = addingSaturating(contributed, 1)
            case .empty: empty = addingSaturating(empty, 1)
            case .terminalArtifact: terminalArtifact = addingSaturating(terminalArtifact, 1)
            case .terminalExcluded: terminalExcluded = addingSaturating(terminalExcluded, 1)
            }
        }
        return WorkspaceCodemapGraphIndexCounts(
            supportedCandidateCount: UInt64(entries.count),
            processedCandidateCount: UInt64(entries.count),
            contributedCount: contributed,
            emptyCount: empty,
            terminalArtifactCount: terminalArtifact,
            terminalExcludedCount: terminalExcluded,
            transientCount: 0
        )
    }

    func publishGraphIndexSlots(
        rootEpoch: WorkspaceCodemapRootEpoch,
        catalogToken: WorkspaceCodemapGraphIndexCatalogToken,
        slots: [WorkspaceCodemapGraphSlot],
        projectedSupportedCandidateTotal: UInt64? = nil,
        catalogSealed: Bool = false,
        enumerationFinished: Bool
    ) async -> Bool {
        guard let graph = selectionGraphsByRootEpoch[rootEpoch] else { return false }
        let started = DispatchTime.now().uptimeNanoseconds
        let published = await overlay.publishGraphIndexSlots(
            rootEpoch: rootEpoch,
            catalogToken: catalogToken,
            slots: slots,
            projectedSupportedCandidateTotal: projectedSupportedCandidateTotal,
            catalogSealed: catalogSealed,
            enumerationFinished: enumerationFinished,
            reconciliationFence: { fileIDs, reason in
                await graph.fenceFiles(fileIDs: fileIDs, reason: reason)
            }
        )
        let finished = DispatchTime.now().uptimeNanoseconds
        let duration = finished >= started ? finished - started : 0
        let slotCount = UInt64(slots.count)
        addToCounter(\.graphIndexPublishedSlots, slotCount)
        addToCounter(\.graphIndexPublishNanoseconds, duration)
        graphIndexJobs[rootEpoch]?.currentBatchPublishedSlotCount &+= slotCount
        graphIndexJobs[rootEpoch]?.currentBatchPublishNanoseconds &+= duration
        return published
    }

    func publishGraphIndexEntries(
        _ entries: [WorkspaceCodemapGraphIndexEntry],
        progress: WorkspaceCodemapGraphIndexProgress,
        enumerationFinished: Bool,
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        markerReadinessUnavailableFileIDs: Set<UUID> = []
    ) async -> GraphIndexPublicationDisposition {
        guard updateGraphIndexPhase(
            jobID: jobID,
            rootEpoch: rootEpoch,
            phase: .publishingGraphChanges
        ), let job = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch),
        let generation = job.generation
        else { return .superseded }
        let slots = entries.compactMap(Self.graphSlot)
        guard slots.count == entries.count,
              await publishGraphIndexSlots(
                  rootEpoch: rootEpoch,
                  catalogToken: generation.catalogToken,
                  slots: slots,
                  catalogSealed: enumerationFinished,
                  enumerationFinished: enumerationFinished
              ),
              let overlaySnapshot = await overlay.snapshot(rootEpoch: rootEpoch),
              var currentJob = graphIndexJobs[rootEpoch],
              currentJob.id == jobID,
              currentJob.generation == generation
        else { return .superseded }
        currentJob.generation = WorkspaceCodemapGraphIndexGeneration(
            catalogToken: generation.catalogToken,
            rootAuthority: generation.rootAuthority,
            contributionGeneration: overlaySnapshot.contributionGeneration,
            schemaVersion: generation.schemaVersion,
            policyVersion: generation.policyVersion
        )
        graphIndexJobs[rootEpoch] = currentJob
        observeOverlayContributionGeneration(
            overlaySnapshot.contributionGeneration,
            rootEpoch: rootEpoch
        )

        await publishGraphIndexMarkerReadiness(
            entries,
            unavailableFileIDs: markerReadinessUnavailableFileIDs,
            rootEpoch: rootEpoch
        )
        return .accepted(progress)
    }

    func publishGraphIndexMarkerReadiness(
        _ entries: [WorkspaceCodemapGraphIndexEntry],
        unavailableFileIDs: Set<UUID> = [],
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async {
        let changes = entries.map { entry in
            let state: WorkspaceCodemapMarkerReadinessState = if unavailableFileIDs
                .contains(entry.identity.fileID)
            {
                .unavailable
            } else {
                switch entry.outcome {
                case .contributed: .ready
                case .terminalExcluded(.securityExcluded): .securityExcluded
                case .empty, .terminalArtifact, .terminalExcluded: .unavailable
                }
            }
            return WorkspaceCodemapMarkerReadinessChange(
                fileID: entry.identity.fileID,
                standardizedRelativePath: entry.identity.standardizedRelativePath,
                requestGeneration: entry.requestGeneration,
                pathGeneration: entry.pathGeneration,
                state: state
            )
        }
        if !changes.isEmpty {
            _ = await catalogClient.publishMarkerReadiness(
                WorkspaceCodemapMarkerReadinessUpdate(rootEpoch: rootEpoch, changes: changes)
            )
        }
    }

    /// Waits for bounded graph-index retry eligibility while preserving the overlay as the
    /// only graph publication authority.
    func waitForGraphIndexRetry(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        failure: WorkspaceCodemapGraphIndexFailure
    ) async -> Bool {
        guard var job = graphIndexJobs[rootEpoch], job.id == jobID, graphIndexJobIsCurrent(job) else {
            return false
        }
        job.lastFailure = failure
        guard job.retryAttempt < policy.maximumGraphIndexConsecutiveRetryCount else {
            job.phase = .retryExhausted
            job.isSlowRetrying = false
            job.phaseEnteredUptimeNanoseconds = uptimeNanoseconds()
            job.progress = graphIndexProgress(job.progress, phase: .retryExhausted)
            job.retry = nil
            job.inBatchProgress = nil
            job.pageStartProcessedCandidateBaseline = nil
            discardGraphIndexManifestStages(&job)
            job.checkpoint = makeGraphIndexCheckpoint(job)
            graphIndexJobs[rootEpoch] = job
            publishGraphIndexExecutionState(rootEpoch: rootEpoch)
            logGraphIndexStop(job, failure: failure)
            emit(
                .graphIndexRetry,
                rootEpoch: rootEpoch,
                numericValue: job.retryAttempt,
                graphIndexPhase: .retryExhausted
            )
            return false
        }
        let attempt = addingChecked(job.retryAttempt, 1) ?? .max
        let shift = min(attempt - 1, 62)
        let multiplier = UInt64(1) << shift
        let (scaled, scaledOverflow) = policy.graphIndexRetryInitialMilliseconds
            .multipliedReportingOverflow(by: multiplier)
        let base = min(
            policy.graphIndexRetryMaximumMilliseconds,
            scaledOverflow ? .max : scaled
        )
        let jitterRange = policy.graphIndexRetryJitterPercent
        let jitterPercent = jitterRange == 0 ? 0 : attempt % (jitterRange + 1)
        let jitter = base.multipliedReportingOverflow(by: jitterPercent).overflow
            ? 0
            : base * jitterPercent / 100
        let delay = min(policy.graphIndexRetryMaximumMilliseconds, addingSaturating(base, jitter))
        let nanoseconds = delay.multipliedReportingOverflow(by: 1_000_000).overflow
            ? UInt64.max
            : delay * 1_000_000
        let now = uptimeNanoseconds()
        let next = addingSaturating(now, nanoseconds)
        job.phase = .suspendedBusy
        job.phaseEnteredUptimeNanoseconds = now
        job.retryAttempt = attempt
        job.retry = WorkspaceCodemapGraphIndexRetry(
            attempt: attempt,
            retryAfterMilliseconds: delay,
            nextEligibleAdmissionUptimeNanoseconds: next
        )
        job.checkpoint = makeGraphIndexCheckpoint(job)
        graphIndexJobs[rootEpoch] = job
        incrementCounter(\.graphIndexRetries)
        emit(
            .graphIndexRetry,
            rootEpoch: rootEpoch,
            numericValue: attempt,
            graphIndexPhase: .suspendedBusy,
            retryAfterMilliseconds: delay
        )
        do {
            try await Task.sleep(nanoseconds: nanoseconds)
        } catch {
            return false
        }
        guard var current = graphIndexJobs[rootEpoch],
              current.id == jobID,
              graphIndexJobIsCurrent(current)
        else { return false }
        current.retry = nil
        graphIndexJobs[rootEpoch] = current
        return true
    }

    func currentGraphIndexJob(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> GraphIndexJob? {
        guard let job = graphIndexJobs[rootEpoch], job.id == jobID, graphIndexJobIsCurrent(job) else {
            return nil
        }
        return job
    }

    func graphIndexPublicationStalenessResult(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async -> GraphIndexPublicationStalenessResult {
        guard let initial = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch),
              let generation = initial.generation
        else { return .terminal }
        let tokenDisposition = await catalogClient.revalidateGraphIndexCatalogToken(
            rootEpoch,
            generation.catalogToken
        )
        switch tokenDisposition {
        case .current:
            break
        case let .unavailable(reason):
            return .retry(.init(reason))
        case .stale:
            return .terminal
        }
        guard let afterToken = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch),
              afterToken.generation == generation
        else { return .terminal }
        guard let overlaySnapshot = await overlay.snapshot(rootEpoch: rootEpoch) else {
            return .retry(.rootStateChanged)
        }
        guard let current = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch),
              current.generation == generation,
              overlaySnapshot.catalogGeneration == current.catalogGeneration,
              overlaySnapshot.rootAuthority == current.rootAuthority
        else { return .terminal }
        return overlaySnapshot.contributionGeneration > generation.contributionGeneration
            ? .restartGeneration
            : .terminal
    }

    func resetGraphIndexForLatestGeneration(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        recordSupersession: Bool
    ) -> Bool {
        guard var job = graphIndexJobs[rootEpoch],
              job.id == jobID,
              graphIndexJobAuthorityIsCurrent(job),
              job.generation != nil
        else { return false }
        let resetUptimeNanoseconds = uptimeNanoseconds()
        job.phase = .waitingForAdmission
        job.phaseEnteredUptimeNanoseconds = resetUptimeNanoseconds
        job.lastProgressUptimeNanoseconds = resetUptimeNanoseconds
        job.generation = nil
        job.cursor = nil
        job.lastProcessedCursor = nil
        job.progress = .notStarted
        job.inBatchProgress = nil
        job.pageStartProcessedCandidateBaseline = nil
        job.nextGraphChangeSequence = 0
        job.pipelineScopes = [:]
        discardGraphIndexManifestStages(&job)
        job.resources = .zero
        job.pendingManifestMutationCount = 0
        // Preserve the retry budget until a different catalog token is actually observed.
        job.retry = nil
        job.budget = nil
        job.checkpoint = nil
        job.isQueuedForAdmission = false
        job.isActiveBatch = false
        graphIndexJobs[rootEpoch] = job
        if recordSupersession {
            incrementCounter(\.graphIndexCoveragesSuperseded)
            emit(.graphIndexCoverageSuperseded, rootEpoch: rootEpoch, graphIndexPhase: .superseded)
        }
        return true
    }

    /// Whether this job's root persists a Git manifest at all. Absence is a source-mode fact, not
    /// a failure: a filesystem root completes its graph without any seal work.
    ///
    /// A superseded job whose session is already gone keeps the Git answer, so this never turns a
    /// lost session into a claim that persistence did not apply.
    func graphIndexJobHasManifestLifecycle(_ job: GraphIndexJob) -> Bool {
        guard case let .eligible(session)? = roots[job.rootEpoch], session.id == job.sessionID else {
            return true
        }
        return session.manifest.writerSession != nil
    }

    func graphIndexJobAuthorityIsCurrent(_ job: GraphIndexJob) -> Bool {
        guard case let .eligible(session)? = roots[job.rootEpoch] else { return false }
        return session.id == job.sessionID &&
            session.generation == job.sessionGeneration &&
            session.invalidationGeneration == job.invalidationGeneration &&
            session.registration.catalogGeneration == job.catalogGeneration &&
            session.registration.ingressGeneration == job.ingressGeneration &&
            session.capability.rootAuthority == job.rootAuthority &&
            job.generation.map { generation in
                generation.rootEpoch == job.rootEpoch &&
                    generation.catalogGeneration == job.catalogGeneration &&
                    generation.rootAuthority == job.rootAuthority
            } ?? true
    }

    func graphIndexJobIsCurrent(_ job: GraphIndexJob) -> Bool {
        graphIndexJobAuthorityIsCurrent(job)
    }

    func observeOverlayContributionGeneration(
        _ generation: WorkspaceCodemapSelectionGraphContributionGeneration,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) {
        if let current = latestOverlayContributionGenerationByRootEpoch[rootEpoch],
           current >= generation
        {
            return
        }
        latestOverlayContributionGenerationByRootEpoch[rootEpoch] = generation
    }

    func graphIndexCandidateIsCurrent(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        candidate: WorkspaceCodemapGraphIndexCatalogCandidate,
        pipelineIdentity: CodeMapPipelineIdentity
    ) -> Bool {
        guard let job = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch),
              case let .eligible(session)? = roots[rootEpoch],
              session.pipelines[pipelineIdentity] != nil,
              candidate.identity.rootID == rootEpoch.rootID,
              candidate.identity.rootLifetimeID == rootEpoch.rootLifetimeID,
              WorkspaceCodemapRootPathBinding.matches(
                  candidate.identity.standardizedRootPath,
                  authorizedRootURL: session.registration.capabilityRequest.loadedRootURL
              ),
              candidate.requestGeneration > 0,
              candidate.requestGeneration == candidate.pathGeneration,
              (
                  session.pathGenerations[candidate.identity.standardizedRelativePath]
                      ?? job.ingressGeneration
              ) == candidate.pathGeneration
        else { return false }
        return true
    }

    @discardableResult
    func updateGraphIndexPhase(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        phase: WorkspaceCodemapGraphIndexPhase
    ) -> Bool {
        guard var job = graphIndexJobs[rootEpoch], job.id == jobID, graphIndexJobIsCurrent(job) else {
            return false
        }
        job.phase = phase
        job.phaseEnteredUptimeNanoseconds = uptimeNanoseconds()
        job.progress = graphIndexProgress(job.progress, phase: phase)
        job.checkpoint = makeGraphIndexCheckpoint(job)
        graphIndexJobs[rootEpoch] = job
        #if DEBUG
            recordGraphIndexDebugEvent(
                kind: .graphIndexPhaseEntered,
                rootEpoch: rootEpoch,
                jobID: jobID,
                phase: phase,
                reason: .phaseEntered
            )
        #endif
        return true
    }

    func graphIndexProgress(
        _ progress: WorkspaceCodemapGraphIndexProgress,
        phase: WorkspaceCodemapGraphIndexPhase
    ) -> WorkspaceCodemapGraphIndexProgress {
        switch progress.advancing(to: phase, by: .zero) {
        case let .success(value): value
        case .failure: progress
        }
    }

    func updateGraphIndexProgress(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        progress: WorkspaceCodemapGraphIndexProgress
    ) {
        guard var job = graphIndexJobs[rootEpoch], job.id == jobID else { return }
        job.progress = progress
        job.lastProgressUptimeNanoseconds = uptimeNanoseconds()
        job.checkpoint = makeGraphIndexCheckpoint(job)
        graphIndexJobs[rootEpoch] = job
    }

    func beginGraphIndexBatchProgress(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        candidateCount: UInt64
    ) {
        guard var job = graphIndexJobs[rootEpoch], job.id == jobID else { return }
        job.inBatchProgress = WorkspaceCodemapGraphIndexInBatchProgress(
            batchID: UUID(),
            acceptedProcessedCandidateBaseline: job.progress.counts.processedCandidateCount,
            resolvedCandidateCount: 0,
            candidateCount: candidateCount
        )
        job.lastProgressUptimeNanoseconds = uptimeNanoseconds()
        graphIndexJobs[rootEpoch] = job
    }

    func advanceGraphIndexBatchProgress(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) {
        guard var job = graphIndexJobs[rootEpoch], job.id == jobID,
              let progress = job.inBatchProgress,
              progress.resolvedCandidateCount < progress.candidateCount
        else { return }
        job.inBatchProgress = WorkspaceCodemapGraphIndexInBatchProgress(
            batchID: progress.batchID,
            acceptedProcessedCandidateBaseline: progress.acceptedProcessedCandidateBaseline,
            resolvedCandidateCount: progress.resolvedCandidateCount + 1,
            candidateCount: progress.candidateCount
        )
        job.lastProgressUptimeNanoseconds = uptimeNanoseconds()
        graphIndexJobs[rootEpoch] = job
    }

    func updateGraphIndexPipelineScope(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        pipelineIdentity: CodeMapPipelineIdentity,
        manifestGeneration: UInt64?
    ) {
        guard var job = graphIndexJobs[rootEpoch], job.id == jobID else { return }
        job.pipelineScopes[pipelineIdentity] = WorkspaceCodemapGraphIndexPipelineScope(
            pipelineIdentity: pipelineIdentity,
            manifestGeneration: manifestGeneration
        )
        job.checkpoint = makeGraphIndexCheckpoint(job)
        graphIndexJobs[rootEpoch] = job
    }

    func makeGraphIndexCheckpoint(
        _ job: GraphIndexJob
    ) -> WorkspaceCodemapGraphIndexCheckpoint? {
        guard let generation = job.generation else { return nil }
        return WorkspaceCodemapGraphIndexCheckpoint(
            generation: generation,
            engineSessionID: job.sessionID,
            phase: job.phase,
            cursor: job.cursor,
            progress: job.progress,
            nextGraphChangeSequence: job.nextGraphChangeSequence,
            pipelineScopes: job.pipelineScopes.values.sorted {
                $0.pipelineIdentity.canonicalBytes.lexicographicallyPrecedes(
                    $1.pipelineIdentity.canonicalBytes
                )
            },
            resources: job.resources,
            pendingManifestMutationCount: job.pendingManifestMutationCount,
            retry: job.retry,
            budget: job.budget
        )
    }

    func reserveGraphIndexResources(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        retainedPathBytes: UInt64 = 0,
        retainedSourceBytes: UInt64 = 0,
        retainedGraphIndexBytes: UInt64 = 0,
        stagedGraphBytes: UInt64 = 0,
        queuedManifestMutationBytes: UInt64 = 0,
        preserveForegroundSourceAllowance: Bool = false
    ) -> GraphIndexResourceReservationResult {
        guard var job = graphIndexJobs[rootEpoch], job.id == jobID else { return .retry(.rootStateChanged) }
        let addition = WorkspaceCodemapGraphIndexResourceAccounting(
            retainedPathBytes: retainedPathBytes,
            retainedSourceBytes: retainedSourceBytes,
            retainedGraphIndexBytes: retainedGraphIndexBytes,
            stagedGraphBytes: stagedGraphBytes,
            residentGraphBytes: 0,
            queuedManifestMutationBytes: queuedManifestMutationBytes
        )
        let jobResources: WorkspaceCodemapGraphIndexResourceAccounting
        switch job.resources.adding(addition) {
        case let .success(value):
            jobResources = value
        case let .failure(error):
            return .budget(graphIndexOverflowBudget(error))
        }

        if let budget = fixedGraphIndexResourceBudget(jobResources, preserveForegroundSourceAllowance) {
            return .budget(budget)
        }

        var sameRootOthers = WorkspaceCodemapGraphIndexResourceAccounting.zero
        var globalOthers = WorkspaceCodemapGraphIndexResourceAccounting.zero
        for other in graphIndexJobs.values where other.id != jobID {
            switch globalOthers.adding(other.resources) {
            case let .success(value): globalOthers = value
            case let .failure(error): return .budget(graphIndexOverflowBudget(error))
            }
            if other.rootEpoch == rootEpoch {
                switch sameRootOthers.adding(other.resources) {
                case let .success(value): sameRootOthers = value
                case let .failure(error): return .budget(graphIndexOverflowBudget(error))
                }
            }
        }
        for (drainingJobID, resources) in drainingGraphIndexResources {
            switch globalOthers.adding(resources) {
            case let .success(value): globalOthers = value
            case let .failure(error): return .budget(graphIndexOverflowBudget(error))
            }
            if drainingGraphIndexRootEpochs[drainingJobID] == rootEpoch {
                switch sameRootOthers.adding(resources) {
                case let .success(value): sameRootOthers = value
                case let .failure(error): return .budget(graphIndexOverflowBudget(error))
                }
            }
        }
        let rootResources: WorkspaceCodemapGraphIndexResourceAccounting
        switch sameRootOthers.adding(jobResources) {
        case let .success(value): rootResources = value
        case let .failure(error): return .budget(graphIndexOverflowBudget(error))
        }
        let globalResources: WorkspaceCodemapGraphIndexResourceAccounting
        switch globalOthers.adding(jobResources) {
        case let .success(value): globalResources = value
        case let .failure(error): return .budget(graphIndexOverflowBudget(error))
        }
        let foregroundAllowance = preserveForegroundSourceAllowance
            ? UInt64(policy.maximumValidatedWorktreeByteCount)
            : 0
        let activeDemandSourceBytes = activeRequests.values.reduce(UInt64(0)) {
            addingSaturating($0, $1.reservedSourceBytes)
        }
        let rootDemandSourceBytes = activeRequests.values.reduce(UInt64(0)) { partial, request in
            request.rootEpoch == rootEpoch
                ? addingSaturating(partial, request.reservedSourceBytes)
                : partial
        }
        let startsMaterialization = retainedSourceBytes > 0 && job.resources.retainedSourceBytes == 0
        let graphIndexUsage = graphIndexSourceUsage(rootEpoch: rootEpoch)
        if startsMaterialization,
           addingSaturating(
               activeRequests.count,
               addingSaturating(graphIndexUsage.globalMaterializationCount, 1)
           ) >
           policy.maximumConcurrentMaterializationCount
        {
            return .retry(.hostBusy)
        }
        if startsMaterialization,
           addingSaturating(
               activeRequests.values.count(where: { $0.rootEpoch == rootEpoch }),
               addingSaturating(graphIndexUsage.rootMaterializationCount, 1)
           ) > policy.maximumConcurrentMaterializationCountPerRoot
        {
            return .retry(.hostBusy)
        }
        guard rootResources.retainedGraphIndexBytes <= policy.maximumRetainedGraphIndexByteCountPerRoot,
              globalResources.retainedGraphIndexBytes <= policy.maximumRetainedGraphIndexByteCount,
              rootResources.stagedGraphBytes <= policy.maximumStagedGraphIndexGraphByteCountPerRoot,
              globalResources.stagedGraphBytes <= policy.maximumStagedGraphIndexGraphByteCount,
              rootResources.queuedManifestMutationBytes <=
              policy.maximumQueuedGraphIndexManifestMutationByteCountPerRoot,
              globalResources.queuedManifestMutationBytes <=
              policy.maximumQueuedGraphIndexManifestMutationByteCount,
              addingSaturating(rootResources.retainedSourceBytes, rootDemandSourceBytes) <=
              policy.maximumRetainedSourceByteCountPerRoot,
              addingSaturating(
                  addingSaturating(globalResources.retainedSourceBytes, activeDemandSourceBytes),
                  foregroundAllowance
              ) <= policy.maximumRetainedSourceByteCount
        else { return .retry(.hostBusy) }
        job.resources = jobResources
        job.checkpoint = makeGraphIndexCheckpoint(job)
        graphIndexJobs[rootEpoch] = job
        return .reserved
    }

    func fixedGraphIndexResourceBudget(
        _ resources: WorkspaceCodemapGraphIndexResourceAccounting,
        _ preserveForegroundSourceAllowance: Bool
    ) -> WorkspaceCodemapGraphIndexBudget? {
        let checks: [(WorkspaceCodemapGraphIndexBudgetDimension, UInt64, UInt64)] = [
            (
                .retainedGraphIndexBytes,
                resources.retainedGraphIndexBytes,
                policy.maximumRetainedGraphIndexByteCountPerRoot
            ),
            (.retainedGraphIndexBytes, resources.retainedGraphIndexBytes, policy.maximumRetainedGraphIndexByteCount),
            (.stagedGraphBytes, resources.stagedGraphBytes, policy.maximumStagedGraphIndexGraphByteCountPerRoot),
            (.stagedGraphBytes, resources.stagedGraphBytes, policy.maximumStagedGraphIndexGraphByteCount),
            (
                .queuedManifestMutationBytes,
                resources.queuedManifestMutationBytes,
                policy.maximumQueuedGraphIndexManifestMutationByteCountPerRoot
            ),
            (
                .queuedManifestMutationBytes,
                resources.queuedManifestMutationBytes,
                policy.maximumQueuedGraphIndexManifestMutationByteCount
            ),
            (.retainedSourceBytes, resources.retainedSourceBytes, policy.maximumRetainedSourceByteCountPerRoot),
            (
                .retainedSourceBytes,
                addingSaturating(
                    resources.retainedSourceBytes,
                    preserveForegroundSourceAllowance ? UInt64(policy.maximumValidatedWorktreeByteCount) : 0
                ),
                policy.maximumRetainedSourceByteCount
            )
        ]
        guard let failure = checks.first(where: { $0.1 > $0.2 }) else { return nil }
        return WorkspaceCodemapGraphIndexBudget(
            dimension: failure.0,
            attempted: failure.1,
            limit: failure.2
        )
    }

    func graphIndexOverflowBudget(
        _ error: WorkspaceCodemapGraphIndexAccountingError
    ) -> WorkspaceCodemapGraphIndexBudget {
        let field: WorkspaceCodemapGraphIndexAccountingField = switch error {
        case let .overflow(value), let .underflow(value): value
        }
        let dimension: WorkspaceCodemapGraphIndexBudgetDimension = switch field {
        case .catalogPathBytes, .retainedPathBytes:
            .catalogPathBytes
        case .retainedSourceBytes:
            .retainedSourceBytes
        case .stagedGraphBytes:
            .stagedGraphBytes
        case .residentGraphBytes:
            .residentGraph(.bytes)
        case .queuedManifestMutationBytes:
            .queuedManifestMutationBytes
        case .retainedGraphIndexBytes, .publishedGraphChangeBytes, .publishedGraphChanges:
            .retainedGraphIndexBytes
        case .supportedCandidates, .processedCandidates, .contributed, .empty,
             .terminalArtifacts, .terminalExcluded, .transient, .catalogPages:
            .catalogEntries
        }
        return WorkspaceCodemapGraphIndexBudget(dimension: dimension, attempted: .max, limit: .max - 1)
    }

    func clearGraphIndexBatchResources(jobID: UUID, rootEpoch: WorkspaceCodemapRootEpoch) {
        guard var job = graphIndexJobs[rootEpoch], job.id == jobID else { return }
        job.resources = WorkspaceCodemapGraphIndexResourceAccounting(
            retainedPathBytes: 0,
            retainedSourceBytes: 0,
            retainedGraphIndexBytes: 0,
            stagedGraphBytes: 0,
            residentGraphBytes: job.resources.residentGraphBytes,
            queuedManifestMutationBytes: job.resources.queuedManifestMutationBytes
        )
        job.checkpoint = makeGraphIndexCheckpoint(job)
        graphIndexJobs[rootEpoch] = job
    }

    func releaseGraphIndexSourceBytes(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        byteCount: UInt64
    ) {
        guard var job = graphIndexJobs[rootEpoch], job.id == jobID else { return }
        let value = job.resources.retainedSourceBytes >= byteCount
            ? job.resources.retainedSourceBytes - byteCount
            : 0
        job.resources = WorkspaceCodemapGraphIndexResourceAccounting(
            retainedPathBytes: job.resources.retainedPathBytes,
            retainedSourceBytes: value,
            retainedGraphIndexBytes: job.resources.retainedGraphIndexBytes,
            stagedGraphBytes: job.resources.stagedGraphBytes,
            residentGraphBytes: job.resources.residentGraphBytes,
            queuedManifestMutationBytes: job.resources.queuedManifestMutationBytes
        )
        graphIndexJobs[rootEpoch] = job
    }

    func releaseStagedGraphIndexBytes(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        byteCount: UInt64
    ) {
        guard var job = graphIndexJobs[rootEpoch], job.id == jobID else { return }
        job.resources = WorkspaceCodemapGraphIndexResourceAccounting(
            retainedPathBytes: job.resources.retainedPathBytes,
            retainedSourceBytes: job.resources.retainedSourceBytes,
            retainedGraphIndexBytes: job.resources.retainedGraphIndexBytes,
            stagedGraphBytes: job.resources.stagedGraphBytes >= byteCount
                ? job.resources.stagedGraphBytes - byteCount
                : 0,
            residentGraphBytes: job.resources.residentGraphBytes,
            queuedManifestMutationBytes: job.resources.queuedManifestMutationBytes
        )
        graphIndexJobs[rootEpoch] = job
    }

    func finishGraphIndexForBudget(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        budget: WorkspaceCodemapGraphIndexBudget
    ) {
        guard var job = graphIndexJobs[rootEpoch], job.id == jobID else { return }
        incrementCounter(\.graphIndexBudgetRejections)
        job.phase = .budgetLimited
        job.phaseEnteredUptimeNanoseconds = uptimeNanoseconds()
        job.progress = graphIndexProgress(job.progress, phase: .budgetLimited)
        job.inBatchProgress = nil
        job.pageStartProcessedCandidateBaseline = nil
        job.retry = nil
        job.budget = budget
        job.checkpoint = makeGraphIndexCheckpoint(job)
        graphIndexJobs[rootEpoch] = job
        publishGraphIndexExecutionState(rootEpoch: rootEpoch)
        emit(
            .graphIndexBudget,
            rootEpoch: rootEpoch,
            numericValue: budget.attempted,
            graphIndexPhase: .budgetLimited
        )
    }

    func supersedeGraphIndexJob(jobID: UUID, rootEpoch: WorkspaceCodemapRootEpoch) {
        guard var job = graphIndexJobs[rootEpoch], job.id == jobID else { return }
        let wasSlowRetrying = job.isSlowRetrying
        job.isSlowRetrying = false
        defer { if wasSlowRetrying { publishGraphIndexExecutionState(rootEpoch: rootEpoch) } }
        job.phase = .superseded
        job.phaseEnteredUptimeNanoseconds = uptimeNanoseconds()
        job.progress = graphIndexProgress(job.progress, phase: .superseded)
        job.inBatchProgress = nil
        job.pageStartProcessedCandidateBaseline = nil
        job.checkpoint = makeGraphIndexCheckpoint(job)
        graphIndexJobs[rootEpoch] = job
        incrementCounter(\.graphIndexCoveragesSuperseded)
        emit(.graphIndexCoverageSuperseded, rootEpoch: rootEpoch, graphIndexPhase: .superseded)
    }

    func armGraphIndexWatchdog(
        jobID: UUID,
        workerID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) {
        graphIndexWatchdogTasks.removeValue(forKey: jobID)?.cancel()
        let milliseconds = policy.graphIndexWorkerNoProgressTimeoutMilliseconds
        let nanoseconds = milliseconds.multipliedReportingOverflow(by: 1_000_000).overflow
            ? UInt64.max
            : milliseconds * 1_000_000
        graphIndexWatchdogTasks[jobID] = Task(priority: .utility) { [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard let self else { return }
            await evaluateGraphIndexWatchdog(
                jobID: jobID,
                workerID: workerID,
                rootEpoch: rootEpoch,
                nowUptimeNanoseconds: nil
            )
        }
    }

    @discardableResult
    func evaluateGraphIndexWatchdog(
        jobID: UUID,
        workerID: UUID?,
        rootEpoch: WorkspaceCodemapRootEpoch,
        nowUptimeNanoseconds: UInt64?
    ) -> WorkspaceCodemapGraphIndexWatchdogDisposition {
        guard var job = graphIndexJobs[rootEpoch],
              job.id == jobID,
              graphIndexJobIsCurrent(job)
        else { return .unavailable }
        if graphIndexJobPhaseIsTerminal(job.phase) {
            graphIndexWatchdogTasks.removeValue(forKey: jobID)?.cancel()
            return .terminal
        }
        if let workerID, job.workerID != workerID {
            return .current
        }
        let now = nowUptimeNanoseconds ?? uptimeNanoseconds()
        let timeoutNanoseconds = policy.graphIndexWorkerNoProgressTimeoutMilliseconds
            .multipliedReportingOverflow(by: 1_000_000)
        let timeout = timeoutNanoseconds.overflow ? UInt64.max : timeoutNanoseconds.partialValue
        let age = now >= job.lastProgressUptimeNanoseconds
            ? now - job.lastProgressUptimeNanoseconds
            : 0
        guard age >= timeout else {
            if let currentWorkerID = job.workerID {
                armGraphIndexWatchdog(
                    jobID: jobID,
                    workerID: currentWorkerID,
                    rootEpoch: rootEpoch
                )
            }
            return .current
        }
        guard !job.workerRecoveryExhausted,
              job.workerRecoveryCount < policy.maximumGraphIndexWorkerRecoveryCount
        else {
            job.workerRecoveryExhausted = true
            job.lastWorkerCompletionReason = .watchdogRecoveryExhausted
            job.workerRestartRequestedReason = nil
            let task = job.task
            graphIndexJobs[rootEpoch] = job
            publishGraphIndexExecutionState(rootEpoch: rootEpoch)
            graphIndexWatchdogTasks.removeValue(forKey: jobID)?.cancel()
            // A cancellation-ignoring worker may still own mutation/publication work for an admitted batch.
            // Keep its admission and resources quarantined until finishGraphIndexWorker releases them.
            task?.cancel()
            #if DEBUG
                recordGraphIndexDebugEvent(
                    kind: .graphIndexWorkerFinished,
                    rootEpoch: rootEpoch,
                    jobID: jobID,
                    phase: job.phase,
                    reason: .watchdogRecoveryExhausted
                )
            #endif
            return .exhausted
        }
        #if DEBUG
            recordGraphIndexDebugEvent(
                kind: .graphIndexWorkerFinished,
                rootEpoch: rootEpoch,
                jobID: jobID,
                phase: job.phase,
                reason: .watchdogNoProgress
            )
        #endif
        guard job.task != nil else {
            return startGraphIndexWorker(
                jobID: jobID,
                rootEpoch: rootEpoch,
                recoveryReason: .watchdogNoProgress
            ) ? .restarted : .unavailable
        }
        requestGraphIndexWorkerRestart(
            jobID: jobID,
            rootEpoch: rootEpoch,
            reason: .watchdogNoProgress,
            countsTowardRecoveryLimit: true
        )
        if let currentWorkerID = job.workerID {
            armGraphIndexWatchdog(
                jobID: jobID,
                workerID: currentWorkerID,
                rootEpoch: rootEpoch
            )
        }
        return .restartRequested
    }

    func requestGraphIndexWorkerRestart(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        reason: WorkspaceCodemapGraphIndexWorkerCompletionReason,
        countsTowardRecoveryLimit: Bool = false
    ) {
        guard var job = graphIndexJobs[rootEpoch],
              job.id == jobID,
              graphIndexJobIsCurrent(job),
              !graphIndexJobPhaseIsTerminal(job.phase)
        else { return }
        job.workerRestartRequestedReason = reason
        job.lastWorkerCompletionReason = reason
        if countsTowardRecoveryLimit {
            job.workerRecoveryCount = addingSaturating(job.workerRecoveryCount, 1)
        }
        let task = job.task
        graphIndexJobs[rootEpoch] = job
        if !job.isActiveBatch {
            cancelGraphIndexAdmission(jobID: jobID)
        }
        task?.cancel()
    }

    /// Return admission and byte reservations when a detached batch finally drains.
    func finishDetachedGraphIndexBatch(jobID: UUID) {
        activeGraphIndexJobIDs.remove(jobID)
        cancelGraphIndexAdmission(jobID: jobID)
        drainingGraphIndexTasks.removeValue(forKey: jobID)
        drainingGraphIndexResources.removeValue(forKey: jobID)
        drainingGraphIndexRootEpochs.removeValue(forKey: jobID)
        scheduleQueuedRequests()
        scheduleGraphIndexAdmissions()
    }

    func finishGraphIndexWorker(
        jobID: UUID,
        workerID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        reason: WorkspaceCodemapGraphIndexWorkerCompletionReason
    ) {
        guard var job = graphIndexJobs[rootEpoch], job.id == jobID else {
            finishDetachedGraphIndexBatch(jobID: jobID)
            return
        }
        guard job.workerID == workerID else { return }
        graphIndexWatchdogTasks.removeValue(forKey: jobID)?.cancel()
        activeGraphIndexJobIDs.remove(jobID)
        cancelGraphIndexAdmission(jobID: jobID)
        drainingGraphIndexTasks.removeValue(forKey: jobID)
        drainingGraphIndexResources.removeValue(forKey: jobID)
        drainingGraphIndexRootEpochs.removeValue(forKey: jobID)
        #if DEBUG
            debugGraphIndexNonCooperativeWorkerGates.removeValue(forKey: jobID)
        #endif
        let restartReason = job.workerRestartRequestedReason
        let terminalCompletionReconciledRecovery =
            job.workerRecoveryExhausted && graphIndexJobPhaseIsTerminal(job.phase)
        if terminalCompletionReconciledRecovery {
            job.workerRecoveryExhausted = false
            job.workerRecoveryCount = 0
        }
        job.workerID = nil
        job.task = nil
        job.lastWorkerCompletionReason = job.workerRecoveryExhausted
            ? .watchdogRecoveryExhausted
            : restartReason ?? reason
        job.workerRestartRequestedReason = nil
        job.workerFinishedUptimeNanoseconds = uptimeNanoseconds()
        job.isQueuedForAdmission = false
        job.isActiveBatch = false
        job.resources = .zero
        job.checkpoint = makeGraphIndexCheckpoint(job)
        graphIndexJobs[rootEpoch] = job
        if terminalCompletionReconciledRecovery {
            publishGraphIndexExecutionState(rootEpoch: rootEpoch)
        }
        #if DEBUG
            recordGraphIndexDebugEvent(
                kind: .graphIndexWorkerFinished,
                rootEpoch: rootEpoch,
                jobID: jobID,
                phase: job.phase,
                reason: graphIndexDebugReason(for: job.lastWorkerCompletionReason ?? reason)
            )
        #endif
        let automaticRecoveryReason: WorkspaceCodemapGraphIndexWorkerCompletionReason? = switch reason {
        case .admissionUnavailable, .checkpointTransitionRejected, .generationResetRejected,
             .retryCancelled:
            reason
        case .complete, .budgetLimited, .retryExhausted, .cancelled, .superseded, .currentnessLost,
             .watchdogNoProgress, .watchdogRecoveryExhausted, .prioritizeRestart:
            nil
        }
        let recoveryReason = restartReason ?? automaticRecoveryReason
        let watchdogRecoveryWasReserved = restartReason == .watchdogNoProgress
        if let recoveryReason,
           !job.workerRecoveryExhausted,
           watchdogRecoveryWasReserved ||
           job.workerRecoveryCount < policy.maximumGraphIndexWorkerRecoveryCount,
           graphIndexJobIsCurrent(job),
           !graphIndexJobPhaseIsTerminal(job.phase)
        {
            _ = startGraphIndexWorker(
                jobID: jobID,
                rootEpoch: rootEpoch,
                recoveryReason: watchdogRecoveryWasReserved ? nil : recoveryReason
            )
        }
        armGraphIndexSlowRetryIfNeeded(jobID: jobID, rootEpoch: rootEpoch)
        scheduleQueuedRequests()
        scheduleGraphIndexAdmissions()
    }

    func graphIndexJobPhaseIsTerminal(_ phase: WorkspaceCodemapGraphIndexPhase) -> Bool {
        switch phase {
        case .budgetLimited, .retryExhausted, .complete, .cancelled, .superseded:
            true
        case .scheduled, .waitingForAdmission, .readingCatalogPage, .loadingEnvelopes,
             .classifyingBatch, .resolvingArtifacts, .stagingManifestCache,
             .publishingGraphChanges, .checkpointed, .persistingManifestCache, .suspendedBusy:
            false
        }
    }

    #if DEBUG
        func graphIndexDebugReason(
            for reason: WorkspaceCodemapGraphIndexWorkerCompletionReason
        ) -> WorkspaceCodemapGraphIndexDebugReason {
            switch reason {
            case .complete: .workerComplete
            case .budgetLimited: .workerBudgetLimited
            case .cancelled: .workerCancelled
            case .superseded: .workerSuperseded
            case .currentnessLost: .workerCurrentnessLost
            case .admissionUnavailable: .workerAdmissionUnavailable
            case .checkpointTransitionRejected: .workerCheckpointTransitionRejected
            case .generationResetRejected: .workerGenerationResetRejected
            case .retryCancelled: .workerRetryCancelled
            case .retryExhausted: .workerRetryExhausted
            case .watchdogNoProgress: .watchdogNoProgress
            case .watchdogRecoveryExhausted: .watchdogRecoveryExhausted
            case .prioritizeRestart: .prioritizeRestart
            }
        }
    #endif

    func releaseGraphIndexManifestStageStorage(_ job: inout GraphIndexJob) {
        let releasedByteCount = job.manifestStagedByteCount
        graphIndexManifestStagedByteCount = graphIndexManifestStagedByteCount >= releasedByteCount
            ? graphIndexManifestStagedByteCount - releasedByteCount
            : 0
        job.manifestStages.removeAll(keepingCapacity: false)
        job.manifestStagedByteCount = 0
    }

    func discardGraphIndexManifestStages(_ job: inout GraphIndexJob) {
        releaseGraphIndexManifestStageStorage(&job)
        job.manifestSealState = .discarded
    }

    @discardableResult
    func cancelGraphIndexJob(
        rootEpoch: WorkspaceCodemapRootEpoch,
        terminalPhase: WorkspaceCodemapGraphIndexPhase,
        cancelRunning: Bool = false
    ) -> Task<Void, Never>? {
        cancelGraphIndexSlowRetry(rootEpoch: rootEpoch)
        guard var job = graphIndexJobs.removeValue(forKey: rootEpoch) else { return nil }
        publishGraphIndexExecutionState(rootEpoch: rootEpoch)
        discardGraphIndexManifestStages(&job)
        graphIndexWatchdogTasks.removeValue(forKey: job.id)?.cancel()
        if prioritizedGraphIndexRootEpoch == rootEpoch {
            prioritizedGraphIndexRootEpoch = nil
        }
        let wasComplete = job.phase == .complete
        let wasActive = activeGraphIndexJobIDs.contains(job.id)
        job.phase = terminalPhase
        // An admitted graphIndex transaction is non-preemptive. Revocation removes publication
        // authority immediately, but the worker reaches its existing currentness boundary without
        // task cancellation. A queued worker owns no admitted transaction and may be cancelled.
        // Global disable also cancels suspended discovery/indexing waiters. Already-admitted
        // shared artifact transactions retain their coordinator-owned non-preemptive drain.
        if cancelRunning || (!wasActive && job.resources.retainedSourceBytes == 0) {
            job.task?.cancel()
        }
        let detached = graphIndexAdmissionQueue.filter { $0.jobID == job.id }
        graphIndexAdmissionQueue.removeAll { $0.jobID == job.id }
        for waiter in detached {
            waiter.continuation.resume(returning: false)
        }
        if wasActive {
            incrementCounter(\.graphIndexCancelledBatches)
            emit(.graphIndexBatchCancelled, rootEpoch: rootEpoch, graphIndexPhase: terminalPhase)
        }
        graphIndexRootLastAdmission.removeValue(forKey: rootEpoch)
        if terminalPhase == .cancelled, !wasComplete {
            incrementCounter(\.graphIndexCoveragesCancelled)
            emit(.graphIndexCoverageCancelled, rootEpoch: rootEpoch, graphIndexPhase: .cancelled)
        }
        if let task = job.task, wasActive {
            drainingGraphIndexTasks[job.id] = task
            drainingGraphIndexResources[job.id] = job.resources
            drainingGraphIndexRootEpochs[job.id] = rootEpoch
        }
        if !wasActive {
            scheduleGraphIndexAdmissions()
        }
        return job.task
    }
}
