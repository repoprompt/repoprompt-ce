import Combine
import CryptoKit
import Foundation
import os
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

@MainActor
extension WorkspaceManagerViewModel {
    /// Initialization can finish after only the System Default point read. Restoring a saved
    /// identity needs accepted catalog membership, never the constructor's legacy disk index.
    /// Legacy managers have no separate authority catalog to await.
    var hasAcceptedDomainCatalogForRestoration: Bool {
        domainWorkspaceAuthorityClient == nil
            || (domainCatalogReconciliationGeneration > 0 && !requiresFullCatalogReconciliation)
    }

    /// Retained unavailable rows, legacy system workspaces, and consolidated recovery copies are not restore targets.
    func isWorkspaceAvailableForWindowRestoration(_ workspaceID: UUID) -> Bool {
        guard let workspace = workspace(withID: workspaceID), !workspace.isEphemeral,
              !workspace.isSystemWorkspace,
              workspace.consolidatedIntoWorkspaceID == nil,
              !pendingConsolidatedRestoreIDs.contains(workspaceID)
        else { return false }
        guard domainWorkspaceAuthorityClient != nil else { return true }
        guard hasAcceptedDomainCatalogForRestoration, let membership = acceptedCatalogMembership else { return false }
        return membership.available.contains(workspaceID) && !membership.unavailable.contains(workspaceID)
    }

    /// The only production boundary that may establish accepted catalog membership. Validates the
    /// whole catalog before reconciling decoded models and last-known unavailable members.
    @discardableResult
    func applyDomainWorkspaceCatalog(
        _ snapshot: DomainWorkspaceCatalogSnapshot,
        projection: DomainCatalogProjection,
        preferredActiveWorkspaceID: UUID?,
        rootMapPolicy: DomainCatalogRootMapPolicy,
        attempt: DomainCatalogAttempt? = nil
    ) -> DomainCatalogApplicationResult {
        let attempt = attempt ?? beginDomainCatalogAttempt()
        if let rejection = catalogAdmissionRejection(snapshot, projection: projection, attempt: attempt) {
            if case let .invalidCatalog(reason) = rejection {
                reportDomainCatalogFailure(
                    reason == "not_bootstrapped" ? .notBootstrapped : .modelProjection(reason),
                    snapshot: snapshot, attempt: attempt
                )
            }
            return .rejected(rejection)
        }
        let records = snapshot.workspaces
        func map<Value>(_ value: (DomainWorkspaceSnapshot) -> Value) -> [UUID: Value] {
            Dictionary(uniqueKeysWithValues: records.map { ($0.document.workspaceID, value($0)) })
        }
        let revisions = map(\.revisions)
        let digests = map(\.document.contentDigest)
        let health = map(\.health)
        catalogApplicationDepth += 1
        defer { catalogApplicationDepth -= 1 }
        let kind: DomainCatalogApplicationReceipt.Kind
        let applied: Bool
        switch projection {
        case let .full(models):
            kind = .full
            applied = applyDomainWorkspaceProjection(
                models,
                canonicalRepoPathsByWorkspaceID: rootMapPolicy == .snapshotMetadata ? map(\.document.metadata.repoPaths) : nil,
                fileURLsByWorkspaceID: map(\.document.fileURL),
                revisionsByWorkspaceID: revisions, digestsByWorkspaceID: digests, healthByWorkspaceID: health,
                catalogRevision: snapshot.catalogRevision, preferredActiveWorkspaceID: preferredActiveWorkspaceID,
                publicationSequence: snapshot.publicationSequence,
                unavailableWorkspaceIDs: snapshot.unavailableWorkspaceIDs
            )
        case .metadata:
            kind = .metadata
            applied = applyDomainAuthorityMetadataProjection(
                revisionsByWorkspaceID: revisions, digestsByWorkspaceID: digests, healthByWorkspaceID: health,
                catalogRevision: snapshot.catalogRevision, publicationSequence: snapshot.publicationSequence,
                unavailableWorkspaceIDs: snapshot.unavailableWorkspaceIDs
            )
        }
        guard applied else { return .rejected(.stalePublication) }
        // Synchronous reconciliation subscribers may close, cancel, or resolve a newer attempt.
        if let rejection = catalogReadRejection(snapshot, attempt: attempt) { return .rejected(rejection) }
        let completeness = catalogCompleteness(of: snapshot)
        // Scoped clearance: only the failure/issue that existed when this attempt began, never a newer
        // report with the same kind or payload. Command and record-health issues keep their owners.
        let current = workspaceChooserPresentation.failure
        let resolvesCurrent = current.map { failure in
            attempt.failureWitness == .init(id: failure.id, reportVersion: failure.reportVersion)
                && snapshot.publicationSequence >= failure.publicationSequence
                && snapshot.catalogRevision >= failure.catalogRevision
        } ?? true
        let issueWitness = currentProjectionIssueWitness
        // Full clears the projection issue that existed when the attempt began; metadata clears only
        // the issue owned by the chooser failure it resolves.
        let clearsProjectionIssue = switch kind {
        case .full: attempt.projectionIssueWitness == issueWitness
        case .metadata: resolvesCurrent && current?.legacyIssue == issueWitness
        }
        if issueWitness != nil, clearsProjectionIssue {
            publishDomainAuthorityIssueIfChanged(nil)
        }
        // Credit only after every synchronous reconciliation/issue subscriber returned with ownership intact.
        if let rejection = catalogReadRejection(snapshot, attempt: attempt) { return .rejected(rejection) }
        if kind == .full {
            // Production callers supply freshly decoded canonical records, or bridge cache rows
            // whose per-document witness was checked. Lifecycle/root overlays are owned descendants.
            for record in records {
                adoptFullDocumentBaseline(
                    workspaceID: record.document.workspaceID, revisions: record.revisions,
                    digest: record.document.contentDigest, fileURL: record.document.fileURL
                )
            }
        }
        incrementDomainCatalogReconciliationGeneration()
        acceptedCatalogMembership = (Set(digests.keys), snapshot.unavailableWorkspaceIDs)
        lastResolvedDomainCatalogAttempt = (snapshot.publicationSequence, attempt.generation)
        lastAcceptedDomainCatalog = (snapshot.publicationSequence, snapshot.catalogRevision)
        if kind == .full, completeness == .complete { setRequiresFullCatalogReconciliation(false) }
        publishAcceptedChooserCatalog(
            stamp: .init(
                publicationSequence: snapshot.publicationSequence, catalogRevision: snapshot.catalogRevision,
                reconciliationGeneration: domainCatalogReconciliationGeneration, isComplete: completeness == .complete
            ),
            refreshFailure: resolvesCurrent ? completeness.failure : current,
            unavailableWorkspaceIDs: snapshot.unavailableWorkspaceIDs
        )
        return .accepted(.init(
            kind: kind, publicationSequence: snapshot.publicationSequence, catalogRevision: snapshot.catalogRevision,
            reconciliationGeneration: domainCatalogReconciliationGeneration, completeness: completeness
        ))
    }

    /// One coherent value after the whole reconciliation returned. Before any complete baseline the
    /// accepted available rows are shown with their warning; afterwards the last complete list stays.
    private func publishAcceptedChooserCatalog(
        stamp: WorkspaceChooserAcceptanceStamp,
        refreshFailure: WorkspaceChooserFailure?,
        unavailableWorkspaceIDs: Set<UUID>
    ) {
        // Retained models are not newly decoded rows. Before a complete chooser baseline,
        // show only available members; afterwards the existing last-complete policy owns rows.
        let accepted = WorkspaceChooserCatalog(
            workspaces: workspaces.filter { !unavailableWorkspaceIDs.contains($0.id) }, source: .authority(stamp)
        )
        let refresh = refreshFailure.map(WorkspaceChooserRefresh.failed) ?? .current
        if stamp.isComplete {
            hasAcceptedCompleteChooserCatalog = true
            chooserRetainsLastCompleteRows = false
            publishChooserRows(accepted, refresh: refresh)
        } else if hasAcceptedCompleteChooserCatalog, case let .ready(retained, _) = workspaceChooserPresentation {
            chooserRetainsLastCompleteRows = true
            // An incomplete read can retain a known member whose document could not be read.
            // An absent member of that same accepted catalog has no opening target.
            let knownIDs = Set(accepted.workspaces.map(\.id)).union(unavailableWorkspaceIDs)
            var qualified = retained
            qualified.workspaces.removeAll { !knownIDs.contains($0.id) }
            publishChooserRows(qualified, refresh: refresh)
        } else {
            chooserRetainsLastCompleteRows = true
            publishChooserRows(accepted, refresh: refresh)
        }
    }

    /// Admitted local mutations update a ready chooser without an authority echo. Loading/failure are
    /// never promoted, accepted reconciliation publishes itself, and an unaccepted import waits.
    func refreshChooserRowsAfterLocalMutation(from oldValue: [WorkspaceModel]) {
        guard catalogApplicationDepth == 0, !isPreparingForWindowClose, !requiresFullCatalogReconciliation,
              case .ready(var catalog, let refresh) = workspaceChooserPresentation
        else { return }
        if chooserRetainsLastCompleteRows {
            catalog.applyLocalDelta(from: oldValue, to: workspaces)
        } else {
            catalog.workspaces = workspaces
        }
        publishChooserRows(catalog, refresh: refresh)
    }

    func openingTarget(for workspace: WorkspaceModel, checkingDocument: Bool = false) -> WorkspaceOpeningAvailability.Target {
        .init(
            folders: workspace.isSystemWorkspace ? [] : workspace.repoPaths,
            document: checkingDocument && !workspace.isEphemeral ? domainWorkspaceFileURLsByID[workspace.id] : nil
        )
    }

    func publishChooserRows(_ rows: WorkspaceChooserCatalog, refresh: WorkspaceChooserRefresh) {
        var catalog = rows
        let members = Set(catalog.workspaces.map(\.id))
        catalog.unavailableDocuments = members.filter { id in
            acceptedCatalogMembership?.unavailable.contains(id) == true
                || domainWorkspaceHealthByID[id]?.acceptsMutations == false
        }
        catalog.openingTargets = Dictionary(
            catalog.workspaces.compactMap { workspace in
                let target = openingTarget(for: workspace)
                return target.requiresFolder ? (workspace.id, target) : nil
            },
            uniquingKeysWith: { _, newest in newest }
        )
        if case let .ready(previous, _) = workspaceChooserPresentation {
            let currentTargets = Set(catalog.openingTargets.values)
            catalog.openingEvidence = previous.openingEvidence.filter { currentTargets.contains($0.key) }
        }
        setWorkspaceChooserPresentation(.ready(catalog, refresh: refresh))
        refreshWorkspaceOpeningAvailability(recheck: false)
    }

    /// Revalidate on entry and focus. Metadata-only catalog updates reuse matching path evidence.
    func refreshWorkspaceOpeningAvailability(recheck: Bool = true) {
        guard !isPreparingForWindowClose,
              case let .ready(catalog, _) = workspaceChooserPresentation else { return }
        let targets = Set(catalog.openingTargets.values)
        if chooserOpeningCheck?.targets == targets { return }
        if let previous = chooserOpeningCheck {
            chooserOpeningCheck = nil
            previous.task.cancel()
        }
        guard !targets.isEmpty, recheck || targets.contains(where: { catalog.openingEvidence[$0] == nil }) else { return }
        let id = UUID()
        let task = Task { [weak self] in
            let evidence = try? await WorkspaceOpeningAvailability.inspect(targets)
            guard let self, chooserOpeningCheck?.id == id else { return }
            chooserOpeningCheck = nil
            guard !isPreparingForWindowClose, let evidence,
                  case .ready(var current, let refresh) = workspaceChooserPresentation
            else { return }
            current.openingEvidence.merge(evidence) { _, latest in latest }
            setWorkspaceChooserPresentation(.ready(current, refresh: refresh))
        }
        chooserOpeningCheck = (id, targets, task)
    }

    #if DEBUG
        func awaitWorkspaceOpeningAvailabilityForTesting() async {
            await chooserOpeningCheck?.task.value
        }
    #endif

    /// Read admission precedes decoding and ordinary failure reporting; exhaustion is reported separately.
    func catalogReadRejection(_ snapshot: DomainWorkspaceCatalogSnapshot, attempt: DomainCatalogAttempt) -> DomainCatalogRejection? {
        if isPreparingForWindowClose { return .closing }
        if Task.isCancelled { return .cancelled }
        if snapshot.publicationSequence < lastDomainProjectionSequence { return .stalePublication }
        if snapshot.catalogRevision < domainWorkspaceCatalogRevision { return .staleCatalogRevision }
        if !isOrderedAfterResolvedCatalogAttempt(snapshot.publicationSequence, attempt) { return .superseded }
        // A point read can learn a health-only transition without advancing any revision or
        // publication floor. Fence the entire read/preparation attempt, including metadata and
        // covering handoffs. A later attempt may read a legitimate recovery; merely disagreeing
        // with health known before its read is not evidence that its snapshot is stale.
        if snapshot.workspaces.contains(where: { record in
            hasNewerConflictingDomainHealth(
                workspaceID: record.document.workspaceID, health: record.health,
                since: attempt.authorityHealthGeneration
            )
        }) {
            return .superseded
        }
        return nil
    }

    private func catalogAdmissionRejection(
        _ snapshot: DomainWorkspaceCatalogSnapshot,
        projection: DomainCatalogProjection,
        attempt: DomainCatalogAttempt
    ) -> DomainCatalogRejection? {
        if let rejection = catalogReadRejection(snapshot, attempt: attempt) { return rejection }
        guard snapshot.isBootstrapped else { return .invalidCatalog("not_bootstrapped") }
        // Competing complete-catalog transactions are never partially accepted; callers refetch.
        if catalogApplicationDepth > 0 { return .reentrant }
        let recordIDs = snapshot.workspaces.map(\.document.workspaceID)
        let membership = Set(recordIDs)
        guard membership.count == recordIDs.count else { return .invalidCatalog("duplicate_record_id") }
        switch projection {
        case let .full(models):
            let modelIDs = models.map(\.id)
            guard modelIDs.count == recordIDs.count, Set(modelIDs) == membership else {
                return .invalidCatalog("model_set_mismatch")
            }
        case let .metadata(baselineGeneration):
            guard domainCatalogReconciliationGeneration > 0,
                  baselineGeneration == domainCatalogReconciliationGeneration,
                  !requiresFullCatalogReconciliation,
                  acceptedCatalogMembership?.available == membership,
                  acceptedCatalogMembership?.unavailable == snapshot.unavailableWorkspaceIDs
            else { return .fullProjectionRequired }
        }
        return nil
    }

    /// Bulk replacement with models the authority never supplied (backup import). In authority mode
    /// the chooser keeps its accepted value, and metadata/self-echo cannot vouch for this baseline,
    /// until an accepted complete full reconciliation; no accepted generation is fabricated.
    func replaceWorkspacesFromUnacceptedImport(_ imported: [WorkspaceModel]) {
        if domainWorkspaceAuthorityClient != nil { setRequiresFullCatalogReconciliation(true) }
        workspaces = imported
        // One refresh through the Bridge's owned task; failure uses the normal warning/Retry path.
        if requiresFullCatalogReconciliation { domainCatalogRefreshRequest?(false) }
    }

    /// Shared identity-checked record decode for catalog projection and scoped restore classification.
    func decodeDomainWorkspaceCatalogRecord(_ record: DomainWorkspaceSnapshot) throws -> WorkspaceModel {
        try checkDomainWorkspaceCatalogRecordDecoding(record)
        return try WorkspaceDocumentPreparation.decodeRecordBytes(record)
    }

    /// Fault injection stays on the manager's actor; immutable bytes are decoded separately.
    func checkDomainWorkspaceCatalogRecordDecoding(_ record: DomainWorkspaceSnapshot) throws {
        #if DEBUG
            if let error = catalogRecordDecodeFailureForTesting?(record.document.workspaceID) { throw error }
        #endif
    }

    /// Decode every record before changing membership. Read local edits only
    /// after preparation returns, and only for the exact canonical lineage.
    func prepareAndApplyFullCatalog(
        _ snapshot: DomainWorkspaceCatalogSnapshot, attempt: DomainCatalogAttempt, preserveLocalEdits: Bool
    ) async -> DomainCatalogApplicationResult {
        do {
            try snapshot.workspaces.forEach(checkDomainWorkspaceCatalogRecordDecoding)
            let decoded = try await WorkspaceFileDecodeCache.shared.documentPreparation.decodeAllOrThrow(snapshot.workspaces)
            #if DEBUG
                await didPrepareFullCatalogForTesting?(decoded.wasOnMainThread)
            #endif
            if let rejection = catalogReadRejection(snapshot, attempt: attempt) { return .rejected(rejection) }
            // A point read can advance a working or saved revision without
            // moving the publication sequence or catalog revision.
            if snapshot.workspaces.contains(where: { isOlderDomainRevision($0.revisions, workspaceID: $0.document.workspaceID) }) {
                return .rejected(.superseded)
            }
            var models = decoded.models
            if preserveLocalEdits {
                for (index, record) in snapshot.workspaces.enumerated() {
                    if let local = qualifiedDomainWorkspaceDescendant(record) { models[index] = local }
                }
            }
            return applyDomainWorkspaceCatalog(
                snapshot, projection: .full(models), preferredActiveWorkspaceID: activeWorkspaceID,
                rootMapPolicy: preserveLocalEdits ? .snapshotMetadata : .decodedModels, attempt: attempt
            )
        } catch is CancellationError {
            return .rejected(.cancelled)
        } catch {
            reportDomainCatalogFailure(.modelProjection(error.localizedDescription), error: error, snapshot: snapshot, attempt: attempt)
            return .rejected(.invalidCatalog(error.localizedDescription))
        }
    }

    /// Local provenance observed across CPU preparation. Even an equal-value setter or a point
    /// adoption can require a new cache reuse plan without invalidating decoded canonical bytes.
    struct CatalogPreparationWitness: Equatable {
        let publicationSerial: UInt64
        let reconciliationGeneration: UInt64
        let requiresFullReconciliation: Bool
        let adoptionGenerations: [UUID: UInt64]
        let stateVersions: [UUID: Int]
        let revisions: [UUID: DomainRevisionState]
        let digests: [UUID: String]
        let health: [UUID: DomainAuthorityHealth]
    }

    var catalogPreparationWitness: CatalogPreparationWitness {
        CatalogPreparationWitness(
            publicationSerial: workspacePublicationSerial,
            reconciliationGeneration: domainCatalogReconciliationGeneration,
            requiresFullReconciliation: requiresFullCatalogReconciliation,
            adoptionGenerations: fullDocumentAdoptionGenerations,
            stateVersions: stateVersionByWorkspaceID,
            revisions: domainWorkspaceRevisionsByID,
            digests: domainWorkspaceDigestsByID,
            health: domainWorkspaceHealthByID
        )
    }

    #if DEBUG
        /// Injects a decode error for selected records on every catalog decode path of this manager.
        func setCatalogRecordDecodeFailureForTesting(_ failure: ((UUID) -> Error?)?) {
            catalogRecordDecodeFailureForTesting = failure
        }

        func awaitWorkspaceReloadForTesting() async {
            await reloadWorkspacesTask?.value
        }

        func awaitAuthorityIncompleteRestoreClassificationForTesting() async {
            _ = await authorityIncompleteRestoreClassificationTask?.value
        }
    #endif

    /// An accepted reconciliation, not chooser health, proves the one-record baseline. A healthy
    /// projected member can echo while other members or a refresh are unavailable; this never clears
    /// their warnings or certifies catalog completeness. Import/uncertain-save fences still require
    /// full reconciliation, and the Bridge separately validates event origin and canonical health.
    func admitsDomainSelfEcho(baselineGeneration: UInt64) -> Bool {
        guard !isPreparingForWindowClose,
              baselineGeneration > 0,
              baselineGeneration == domainCatalogReconciliationGeneration,
              !requiresFullCatalogReconciliation,
              case let .ready(catalog, _) = workspaceChooserPresentation,
              case .authority = catalog.source
        else { return false }
        return true
    }

    /// Accepts a self-echo's one-record baseline; never certifies or replaces catalog membership.
    /// The health generation belongs to the canonical read's start, before its await.
    func acceptDomainAuthoritySelfEchoBaseline(
        workspaceID: UUID,
        revisions: DomainRevisionState,
        digest: String,
        health: DomainAuthorityHealth,
        catalogRevision: UInt64,
        publicationSequence: UInt64,
        baselineGeneration: UInt64,
        authorityHealthGeneration: UInt64,
        operationID: UUID?,
        eventRevisions: DomainRevisionState?
    ) -> Bool {
        guard let eventRevisions,
              eventRevisions.workingRevision == revisions.workingRevision,
              hasAdoptedFullDocumentBaseline(workspaceID: workspaceID, contentDigest: digest)
              || pendingFullDocumentWriteMatches(
                  operationID: operationID,
                  workspaceID: workspaceID,
                  workingRevision: revisions.workingRevision,
                  digest: digest
              )
              || pendingMetadataPatchWriteMatches(
                  operationID: operationID,
                  workspaceID: workspaceID,
                  workingRevision: revisions.workingRevision
              ),
              admitsDomainSelfEcho(baselineGeneration: baselineGeneration),
              !Task.isCancelled,
              publicationSequence >= lastDomainProjectionSequence,
              catalogRevision >= domainWorkspaceCatalogRevision,
              !isOlderDomainRevision(revisions, workspaceID: workspaceID),
              !hasNewerConflictingDomainHealth(
                  workspaceID: workspaceID, health: health, since: authorityHealthGeneration
              )
        else { return false }
        applyDomainAuthorityBaseline(
            workspaceID: workspaceID, revisions: revisions, digest: digest, health: health,
            catalogRevision: catalogRevision
        )
        if let operationID, let pending = pendingFullDocumentWrites[operationID],
           pendingFullDocumentWriteMatches(
               operationID: operationID,
               workspaceID: workspaceID,
               workingRevision: revisions.workingRevision,
               digest: digest
           )
        {
            adoptFullDocumentBaseline(workspaceID: workspaceID, revisions: revisions, digest: digest, fileURL: pending.baseline.fileURL)
            acknowledgeComposeTabEdits(pending)
        } else if let operationID, let pending = pendingMetadataPatchWrites[operationID],
                  pendingMetadataPatchWriteMatches(
                      operationID: operationID,
                      workspaceID: workspaceID,
                      workingRevision: revisions.workingRevision
                  )
        {
            adoptFullDocumentBaseline(workspaceID: workspaceID, revisions: revisions, digest: digest, fileURL: pending.baseline.fileURL)
        }
        lastDomainProjectionSequence = publicationSequence
        return true
    }

    /// Aggregate health and member availability, evaluated after reconciliation was admitted.
    private func catalogCompleteness(
        of snapshot: DomainWorkspaceCatalogSnapshot
    ) -> DomainCatalogCompleteness {
        let kind: WorkspaceChooserFailure.Kind
        if snapshot.health != .writable {
            kind = .authorityUnavailable(snapshot.health)
        } else if !snapshot.unavailableWorkspaceIDs.isEmpty {
            kind = .unavailableMembers(snapshot.unavailableWorkspaceIDs)
        } else {
            return .complete
        }
        return .incomplete(makeChooserFailure(kind, snapshot: snapshot, legacyIssue: nil))
    }

    /// Captured before an attempt's first await; see `DomainCatalogAttempt`.
    func beginDomainCatalogAttempt() -> DomainCatalogAttempt {
        domainCatalogAttemptGeneration += 1
        return DomainCatalogAttempt(
            generation: domainCatalogAttemptGeneration,
            failureWitness: workspaceChooserPresentation.failure.map { .init(id: $0.id, reportVersion: $0.reportVersion) },
            projectionIssueWitness: currentProjectionIssueWitness,
            authorityHealthGeneration: domainAuthorityHealthGeneration
        )
    }

    /// Sequence first, then attempt generation: a late same-sequence attempt never replaces a newer one.
    private func isOrderedAfterResolvedCatalogAttempt(_ sequence: UInt64, _ attempt: DomainCatalogAttempt) -> Bool {
        let last = lastResolvedDomainCatalogAttempt
        return sequence > last.sequence || (sequence == last.sequence && attempt.generation >= last.generation)
    }

    /// Whether an accepted reconciliation already covers this snapshot, so a rejected attempt needs no
    /// refetch or failure.
    func coversDomainCatalog(_ snapshot: DomainWorkspaceCatalogSnapshot) -> Bool {
        guard let accepted = lastAcceptedDomainCatalog else { return false }
        return accepted.sequence >= snapshot.publicationSequence && accepted.catalogRevision >= snapshot.catalogRevision
    }

    private var currentProjectionIssueWitness: DomainProjectionIssueWitness? {
        guard let issue = domainWorkspaceAuthorityIssue, issue.kind == .projectionFailure else { return nil }
        return DomainProjectionIssueWitness(issueID: issue.id, reportGeneration: domainProjectionReportGeneration)
    }

    /// Reports a rejected catalog attempt: no rows before any accepted catalog, otherwise the accepted
    /// rows are retained with a warning. Also publishes the legacy projection issue and records the
    /// actual (possibly deduplicated) issue it produced.
    @discardableResult
    func reportDomainCatalogFailure(
        _ kind: WorkspaceChooserFailure.Kind,
        error: Error? = nil,
        snapshot: DomainWorkspaceCatalogSnapshot?,
        attempt: DomainCatalogAttempt
    ) -> Bool {
        let sequence = snapshot?.publicationSequence ?? lastDomainProjectionSequence
        if kind != .catalogChangedDuringRefresh, let snapshot,
           catalogReadRejection(snapshot, attempt: attempt) != nil { return false }
        guard !isPreparingForWindowClose, !Task.isCancelled,
              isOrderedAfterResolvedCatalogAttempt(sequence, attempt)
        else { return false }
        lastResolvedDomainCatalogAttempt = (sequence, attempt.generation)
        reportDomainProjectionFailure(error ?? NSError(
            domain: "WorkspaceChooserCatalog",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Runtime workspace catalog could not be applied (\(kind))."]
        ))
        // Legacy issue emission can synchronously close, cancel, or resolve a newer attempt.
        guard !isPreparingForWindowClose, !Task.isCancelled,
              isOrderedAfterResolvedCatalogAttempt(sequence, attempt)
        else { return false }
        setChooserFailure(makeChooserFailure(
            kind, snapshot: snapshot, legacyIssue: currentProjectionIssueWitness
        ))
        return true
    }

    /// Equivalent causes keep their ID; every report gets a new version and an idle recovery.
    private func makeChooserFailure(
        _ kind: WorkspaceChooserFailure.Kind,
        snapshot: DomainWorkspaceCatalogSnapshot?,
        legacyIssue: DomainProjectionIssueWitness?
    ) -> WorkspaceChooserFailure {
        domainCatalogFailureReportVersion += 1
        let current = workspaceChooserPresentation.failure
        return WorkspaceChooserFailure(
            id: current.flatMap { $0.kind == kind ? $0.id : nil } ?? UUID(),
            kind: kind,
            publicationSequence: snapshot?.publicationSequence ?? lastDomainProjectionSequence,
            catalogRevision: snapshot?.catalogRevision ?? domainWorkspaceCatalogRevision,
            reportVersion: domainCatalogFailureReportVersion,
            legacyIssue: legacyIssue
        )
    }

    /// Marks the current failure retrying under the Bridge's refresh ID; false when nothing to retry.
    @discardableResult
    func beginWorkspaceChooserRetry(_ refreshID: UUID) -> Bool {
        guard !isPreparingForWindowClose, var failure = workspaceChooserPresentation.failure else { return false }
        if failure.recovery != .retrying(refreshID) {
            failure.recovery = .retrying(refreshID)
            setChooserFailure(failure)
        }
        return true
    }

    /// A finished or cancelled refresh returns its still-current retrying failure to idle, rows unchanged.
    func finishWorkspaceChooserRetry(_ refreshID: UUID) {
        guard !isPreparingForWindowClose, var failure = workspaceChooserPresentation.failure,
              failure.recovery == .retrying(refreshID)
        else { return }
        failure.recovery = .idle
        setChooserFailure(failure)
    }

    private func setChooserFailure(_ failure: WorkspaceChooserFailure) {
        switch workspaceChooserPresentation {
        case .loading, .failed: setWorkspaceChooserPresentation(.failed(failure))
        case let .ready(catalog, _): setWorkspaceChooserPresentation(.ready(catalog, refresh: .failed(failure)))
        }
    }

    /// Low-level reconciliation; returns whether it applied. Calling it directly never establishes
    /// chooser readiness: production catalog callers use `applyDomainWorkspaceCatalog`.
    @discardableResult
    func applyDomainWorkspaceProjection(
        _ projectedWorkspaces: [WorkspaceModel],
        canonicalRepoPathsByWorkspaceID: [UUID: [String]]? = nil,
        fileURLsByWorkspaceID: [UUID: URL],
        revisionsByWorkspaceID: [UUID: DomainRevisionState],
        digestsByWorkspaceID: [UUID: String],
        healthByWorkspaceID: [UUID: DomainAuthorityHealth],
        catalogRevision: UInt64,
        preferredActiveWorkspaceID: UUID?,
        publicationSequence: UInt64,
        unavailableWorkspaceIDs: Set<UUID> = []
    ) -> Bool {
        guard admitsDomainProjection(publicationSequence: publicationSequence, catalogRevision: catalogRevision) else {
            return false
        }
        lastDomainProjectionSequence = publicationSequence
        let persistedProjection = projectedWorkspaces.filter { !$0.isEphemeral }
        let decodedWorkspaceIDs = Set(persistedProjection.map(\.id))
        // Unavailable means authority still owns the member, not that it was removed. Retain
        // only a previously accepted model or an already-decoded established active model
        // (including restored selection), not other startup disk rows. Retained values must
        // not become fresh canonical/repair evidence.
        let retainedWorkspaces = workspaces.filter { workspace in
            !workspace.isEphemeral
                && unavailableWorkspaceIDs.contains(workspace.id)
                && !decodedWorkspaceIDs.contains(workspace.id)
                && (
                    domainWorkspaceRevisionsByID[workspace.id] != nil
                        || (hasEstablishedWorkspaceSelection && activeWorkspaceID == workspace.id)
                )
        }
        let retainedWorkspaceIDs = Set(retainedWorkspaces.map(\.id))
        let persistedWorkspaceIDs = decodedWorkspaceIDs.union(retainedWorkspaceIDs)
        let previousCanonicalManifests = canonicalRootStateByWorkspaceID.mapValues(\.manifest)
        let staleWorkspaceIDs = Set(revisionsByWorkspaceID.compactMap { id, revision in
            isOlderDomainRevision(revision, workspaceID: id) ? id : nil
        })
        var repairBaselines: [UUID: AgentSessionLifecycleAuthority.ProjectionRepairBaseline] = [:]
        for workspaceID in decodedWorkspaceIDs where !staleWorkspaceIDs.contains(workspaceID) {
            if let revision = revisionsByWorkspaceID[workspaceID], let digest = digestsByWorkspaceID[workspaceID] {
                repairBaselines[workspaceID] = .working(revision: revision.workingRevision, digest: digest)
            }
        }
        for workspace in workspaces where !workspace.isEphemeral && !persistedWorkspaceIDs.contains(workspace.id) {
            // A failed decode or a still-publishing creation is not canonical absence.
            if !unavailableWorkspaceIDs.contains(workspace.id),
               revisionsByWorkspaceID[workspace.id] == nil, digestsByWorkspaceID[workspace.id] == nil,
               workspaceCreationTasksByID[workspace.id] == nil,
               pendingPersistentWorkspaceCreationsByWorkspaceID[workspace.id] == nil
            {
                repairBaselines[workspace.id] = .absent
            }
        }
        let rootPreparedProjection = persistedProjection.map { presentation in
            if staleWorkspaceIDs.contains(presentation.id), let current = workspace(withID: presentation.id) {
                return current
            }
            var canonical = presentation
            // The bridge may retain a local overlay in its presentation cache after
            // suppressing self-echo. Only snapshot metadata supplies root authority.
            if let paths = canonicalRepoPathsByWorkspaceID?[presentation.id] {
                canonical.repoPaths = paths
            }
            var projected = presentation
            if let revisions = revisionsByWorkspaceID[canonical.id] {
                projected.repoPaths = observeCanonicalRoots(canonical, revisions: revisions, publishesRoots: false)
            }
            return projected
        }
        var localProjection = Self.preservingLocalEphemeralWorkspaces(
            in: rootPreparedProjection + retainedWorkspaces,
            currentWorkspaces: workspaces
        )
        // A confirmed deletion can time out while an explicitly created workspace is still
        // publishing its first authority record. Keep that local creation visible until its own
        // task finishes; otherwise the reload below would make the later create fail closed and
        // strand the user's new workspace after a deletion retry.
        localProjection.append(contentsOf: workspaces.filter { workspace in
            !workspace.isEphemeral
                && !persistedWorkspaceIDs.contains(workspace.id)
                && (
                    workspaceCreationTasksByID[workspace.id] != nil
                        || pendingPersistentWorkspaceCreationsByWorkspaceID[workspace.id] != nil
                )
        })
        if domainWorkspaceAuthorityClient != nil {
            // A projected canonical transition (external reload, cross-window commit, deletion)
            // can replace workspace content without touching this manager's dirty-tracking
            // versions, so confirmed read registrations keyed on those versions must be
            // re-validated against the projected digests.
            invalidateConfirmedDomainReadRegistrations(
                previousDigestsByWorkspaceID: domainWorkspaceDigestsByID,
                projectedDigestsByWorkspaceID: digestsByWorkspaceID.filter {
                    decodedWorkspaceIDs.contains($0.key) && !unavailableWorkspaceIDs.contains($0.key)
                }
            )
            let projectedFileURLs = fileURLsByWorkspaceID.filter { persistedWorkspaceIDs.contains($0.key) && !staleWorkspaceIDs.contains($0.key) }
            domainWorkspaceFileURLsByID = projectedFileURLs.merging(domainWorkspaceFileURLsByID.filter { staleWorkspaceIDs.contains($0.key) || retainedWorkspaceIDs.contains($0.key) }) { incoming, _ in incoming }
            applyDomainMetadataSnapshot(
                revisions: revisionsByWorkspaceID.filter { decodedWorkspaceIDs.contains($0.key) },
                digests: digestsByWorkspaceID, health: healthByWorkspaceID, catalogRevision: catalogRevision,
                retainingWorkspaceIDs: retainedWorkspaceIDs
            )
        } else {
            let trackedWorkspaceIDs = Set(confirmedDomainReadRegistrationsByWorkspaceID.keys)
                .union(pendingDomainReadRegistrationsByWorkspaceID.keys)
            for workspaceID in trackedWorkspaceIDs {
                invalidateDomainReadRegistration(for: workspaceID)
            }
        }
        let lifecycleProjection = agentSessionProjectionReconciler?(
            localProjection,
            workspaces,
            repairBaselines
        )
        let recoveryOverlay = applyingRecoveryBackupDraftOverlay(
            to: lifecycleProjection?.workspaces ?? localProjection,
            decodedWorkspaceIDs: decodedWorkspaceIDs,
            projectedDigestsByWorkspaceID: digestsByWorkspaceID
        )
        var reconciledWorkspaces = recoveryOverlay.workspaces
        preserveLocalUnpublishedComposeTabs(in: &reconciledWorkspaces)
        applyVisibleComposeTabSelection(to: &reconciledWorkspaces)
        for projected in reconciledWorkspaces
            where decodedWorkspaceIDs.contains(projected.id) && !staleWorkspaceIDs.contains(projected.id)
            && !recoveryOverlay.heldWorkspaceIDs.contains(projected.id)
            && workspace(withID: projected.id) != projected
        {
            // An unrelated catalog row or unchanged cached overlay is not a new local lineage.
            // Replacing a proposal with canonical bytes is, even at the same authority revision.
            invalidateFullDocumentAdoption(workspaceID: projected.id)
        }
        workspaces = reconciledWorkspaces
        adoptRecoveryBackupMerges(recoveryOverlay.adoptedWorkspaceIDs)
        scheduleAuthorityIncompleteRestoreClassification(
            workspaces: reconciledWorkspaces,
            fileURLsByWorkspaceID: domainWorkspaceFileURLsByID,
            revisionsByWorkspaceID: domainWorkspaceRevisionsByID,
            publicationSequence: publicationSequence,
            unavailableWorkspaceIDs: unavailableWorkspaceIDs
        )
        for workspaceID in decodedWorkspaceIDs {
            if let canonical = canonicalRootStateByWorkspaceID[workspaceID] {
                acceptRootReconciliationTarget(workspaceID: workspaceID, repoPaths: canonical.repoPaths)
                if previousCanonicalManifests[workspaceID] != canonical.manifest {
                    requestRootReconciliation(workspaceID: workspaceID)
                }
            }
        }
        for workspaceID in canonicalRootStateByWorkspaceID.keys where !persistedWorkspaceIDs.contains(workspaceID) {
            canonicalRootStateByWorkspaceID.removeValue(forKey: workspaceID)
            supersedeExplicitRootEdits(workspaceID: workspaceID)
            removeRootReconciliationTarget(workspaceID: workspaceID)
        }
        reconcileProjectedWorkspaceSelection(
            preferredActiveWorkspaceID: preferredActiveWorkspaceID
        )
        if !isSwitchingWorkspace,
           let active = activeWorkspace,
           promptViewModel.sidebarWorkspaceSnapshot?.workspaceID == active.id
        {
            let previousNamesByID = Dictionary(
                promptViewModel.currentComposeTabs.map { ($0.id, $0.name) },
                uniquingKeysWith: { first, _ in first }
            )
            if promptViewModel.currentComposeTabs != active.composeTabs
                || promptViewModel.currentStashedTabs != active.stashedTabs
            {
                promptViewModel.refreshComposeTabsFromWorkspace(active)
                for tab in active.composeTabs where previousNamesByID[tab.id] != nil && previousNamesByID[tab.id] != tab.name {
                    promptViewModel.notifyComposeTabRenamed(tab.id, to: tab.name)
                }
            }
        }
        if let protectedWorkspaceIDs = lifecycleProjection?.newlyRequiredRepairWorkspaceIDs {
            for workspaceID in protectedWorkspaceIDs {
                bumpStateVersion(for: workspaceID)
            }
        }
        presentAdoptedHostContextCommits(lifecycleProjection?.adoptedHostContextTabs ?? [:])
        // Projection-issue recovery is scoped by witness at `applyDomainWorkspaceCatalog`.
        synchronizeDomainAuthorityIssueForActiveWorkspace(operation: "authority_projection")
        return true
    }

    /// Host writes are not tab switches. Avoid replaying a stale editor, folder
    /// expansion or subview when only the canonical file selection has changed.
    func presentAdoptedHostContextCommits(
        _ commits: [WorkspaceSelectionIdentity: AgentSessionLifecycleAuthority.HostContextCommit]
    ) {
        for (identity, commit) in commits {
            guard let tab = composeTab(for: identity), tab.activeAgentSessionID == commit.after.sessionID else { continue }
            let changedSelection = commit.before.selection != commit.after.selection && tab.selection == commit.after.selection
            if changedSelection {
                selectionCoordinator?.protectCanonicalMCPSelectionFromDeferredUISnapshots(tab.selection, for: identity)
            }
            guard !isSwitchingWorkspace, activeWorkspaceID == identity.workspaceID,
                  promptViewModel.presentedComposeTabSelection?.workspaceID == identity.workspaceID,
                  promptViewModel.activeComposeTabID == identity.tabID
            else { continue }
            if commit.before.promptText != commit.after.promptText, tab.promptText == commit.after.promptText,
               promptViewModel.promptText == commit.before.promptText
            {
                promptViewModel.promptText = tab.promptText
            }
            guard changedSelection else { continue }
            Task { @MainActor [weak self] in
                guard let self, !isSwitchingWorkspace, activeWorkspaceID == identity.workspaceID,
                      promptViewModel.activeComposeTabID == identity.tabID,
                      let current = composeTab(for: identity), current.activeAgentSessionID == tab.activeAgentSessionID,
                      current.selection == tab.selection
                else { return }
                _ = await applyStoredSelectionMirror(for: identity)
            }
        }
    }

    /// Apply the window's tab selection after document and carrier reconciliation. This is a
    /// presentation overlay and never a reason to repair or publish a canonical document.
    func applyVisibleComposeTabSelection(to projection: inout [WorkspaceModel]) {
        guard let activeWorkspaceID, let index = projection.firstIndex(where: { $0.id == activeWorkspaceID }) else { return }
        let workspace = projection[index]
        let selected = projectedComposeTabSelection(in: workspace)
        if workspace.activeComposeTabID != selected { projection[index].activeComposeTabID = selected }
    }

    func projectedComposeTabSelection(in workspace: WorkspaceModel) -> UUID? {
        if !isSwitchingWorkspace, workspace.id == activeWorkspaceID,
           let selection = promptViewModel.presentedComposeTabSelection, selection.workspaceID == workspace.id
        {
            return resolvePresentableComposeTabSelection(in: workspace, preserving: selection)
        }
        if canPresentComposeTab(workspaceID: workspace.id, tabID: workspace.activeComposeTabID) {
            return workspace.activeComposeTabID
        }
        return resolvePresentableComposeTabSelection(in: workspace)
    }

    func canPresentComposeTab(workspaceID: UUID, tabID: UUID?) -> Bool {
        guard let tabID else { return true }
        return !workspaceActivityCoordinator.isComposeTabFencedForRetirement(workspaceID: workspaceID, tabID: tabID)
    }

    func resolvePresentableComposeTabSelection(
        in workspace: WorkspaceModel, preserving visible: WorkspaceComposeTabSelection? = nil
    ) -> UUID? {
        let excluded = workspaceActivityCoordinator.fencedComposeTabIDs(workspaceID: workspace.id)
        return WorkspaceComposeTabSelection.resolve(in: workspace, preserving: visible, excluding: excluded)
    }

    func hasPresentedComposeTab(workspaceID: UUID, tabIDs: Set<UUID>) -> Bool {
        if let selected = promptViewModel.presentedComposeTabSelection,
           selected.workspaceID == workspaceID, tabIDs.contains(selected.tabID)
        {
            return true
        }
        return inFlightComposeTabPresentations.values.contains {
            $0.workspaceID == workspaceID && tabIDs.contains($0.tabID)
        }
    }

    func hasUnpublishedArchiveTabEdits(workspaceID: UUID, canonicalTabs: [UUID: ComposeTabState]) -> Bool {
        for (tabID, canonical) in canonicalTabs {
            let identity = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID)
            guard let edit = unpublishedComposeTabEdits[identity],
                  let local = composeTab(for: identity),
                  local.activeAgentSessionID == canonical.activeAgentSessionID,
                  !Self.composeTabSnapshotHasMeaningfulChanges(local, comparedTo: edit, touchModified: false)
            else { continue }
            if Self.composeTabSnapshotHasMeaningfulChanges(local, comparedTo: canonical, touchModified: false) { return true }
            unpublishedComposeTabEdits.removeValue(forKey: identity)
        }
        return false
    }

    func recordUnpublishedComposeTabEdit(_ tab: ComposeTabState, replacing previous: ComposeTabState, workspaceID: UUID) {
        guard domainWorkspaceAuthorityClient != nil,
              let sessionID = tab.activeAgentSessionID, sessionID == previous.activeAgentSessionID,
              Self.composeTabSnapshotHasMeaningfulChanges(tab, comparedTo: previous, touchModified: false)
        else { return }
        let identity = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tab.id)
        unpublishedComposeTabEdits[identity] = tab
    }

    func pruneUnpublishedComposeTabEdits() {
        unpublishedComposeTabEdits = unpublishedComposeTabEdits.filter { identity, edit in
            guard let workspaceIndex = workspaceIndexMap[identity.workspaceID],
                  let tabIndex = modelRoutingTabIndexes[identity.workspaceID]?[identity.tabID],
                  workspaces[workspaceIndex].composeTabs.indices.contains(tabIndex)
            else { return false }
            return workspaces[workspaceIndex].composeTabs[tabIndex].activeAgentSessionID == edit.activeAgentSessionID
        }
    }

    func acknowledgeComposeTabEdits(_ write: PendingFullDocumentWrite) {
        for (tabID, edit) in write.acknowledgedComposeTabEdits {
            let identity = WorkspaceSelectionIdentity(workspaceID: write.workspaceID, tabID: tabID)
            if unpublishedComposeTabEdits[identity] == edit { unpublishedComposeTabEdits.removeValue(forKey: identity) }
        }
        for (tabID, revision) in write.acknowledgedDraftPresentations {
            let key = WorkspaceSelectionIdentity(workspaceID: write.workspaceID, tabID: tabID)
            if pendingDraftPresentations[key]?.revision == revision {
                pendingDraftPresentations.removeValue(forKey: key)
            }
        }
        if !write.acknowledgedLocalUnpublishedComposeTabIDs.isEmpty,
           var pendingTabIDs = localUnpublishedComposeTabIDs[write.workspaceID]
        {
            pendingTabIDs.subtract(write.acknowledgedLocalUnpublishedComposeTabIDs)
            if pendingTabIDs.isEmpty {
                localUnpublishedComposeTabIDs.removeValue(forKey: write.workspaceID)
            } else {
                localUnpublishedComposeTabIDs[write.workspaceID] = pendingTabIDs
            }
        }
    }

    /// Mirror committed archive rows without changing the editor of a different tab.
    func projectCommittedLaneArchive(canonical: WorkspaceModel, archived: [StashedTab], revision: UInt64) {
        let byTabID = Dictionary(uniqueKeysWithValues: archived.map { ($0.tab.id, $0) })
        guard !isPreparingForWindowClose, let index = workspaceIndex(for: canonical.id),
              !hasPresentedComposeTab(workspaceID: canonical.id, tabIDs: Set(byTabID.keys)),
              (domainWorkspaceRevisionsByID[canonical.id]?.workingRevision ?? 0) <= revision else { return }
        var local = workspaces[index]
        let moving = local.composeTabs.compactMap { tab -> StashedTab? in
            guard let stashed = byTabID[tab.id], stashed.tab.activeAgentSessionID == tab.activeAgentSessionID
            else { return nil }
            return stashed
        }
        guard !moving.isEmpty else { return }
        let ids = Set(moving.map(\.tab.id))
        local.composeTabs.removeAll { ids.contains($0.id) }
        local.stashedTabs.removeAll { ids.contains($0.tab.id) }
        local.stashedTabs.append(contentsOf: moving)
        if local.composeTabs.isEmpty { local.composeTabs = canonical.composeTabs }
        let visible = activeWorkspaceID == canonical.id ? promptViewModel.presentedComposeTabSelection : nil
        local.activeComposeTabID = resolvePresentableComposeTabSelection(in: local, preserving: visible)
        workspaces[index] = local
        if activeWorkspaceID == canonical.id, let current = workspace(withID: canonical.id) {
            promptViewModel.refreshComposeTabsFromWorkspace(current)
        }
    }

    /// Rejects before any mutation: closing, cancelled, older publication, or a catalog revision below
    /// the floor (including a newer baseline learned from a command outcome).
    private func admitsDomainProjection(publicationSequence: UInt64, catalogRevision: UInt64) -> Bool {
        !isPreparingForWindowClose
            && !Task.isCancelled
            && publicationSequence >= lastDomainProjectionSequence
            && catalogRevision >= domainWorkspaceCatalogRevision
    }

    /// Canonical projections intentionally exclude ephemeral records. Preserve locally owned
    /// ephemeral session state while replacing durable workspaces from authority or disk.
    static func preservingLocalEphemeralWorkspaces(
        in projectedWorkspaces: [WorkspaceModel],
        currentWorkspaces: [WorkspaceModel]
    ) -> [WorkspaceModel] {
        let localEphemeralWorkspaces = currentWorkspaces.filter(\.isEphemeral)
        let localEphemeralByID = Dictionary(
            localEphemeralWorkspaces.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let projectedWorkspaceIDs = Set(projectedWorkspaces.map(\.id))
        var localProjection = projectedWorkspaces.map { projected in
            localEphemeralByID[projected.id] ?? projected
        }
        localProjection.append(contentsOf: localEphemeralWorkspaces.filter {
            !projectedWorkspaceIDs.contains($0.id)
        })
        return localProjection
    }

    /// Selection-only reconciliation shared by full and metadata-only projection. Owns the
    /// "selection changed to non-nil → request root reconciliation" side effect.
    private func reconcileProjectedWorkspaceSelection(
        preferredActiveWorkspaceID: UUID?
    ) {
        // Also fences a late Bridge application after close begins.
        guard !isPreparingForWindowClose else { return }
        let previousActiveWorkspaceID = activeWorkspaceID
        if hasEstablishedWorkspaceSelection {
            reconcileEstablishedProjectedWorkspaceSelection(
                preferredActiveWorkspaceID: preferredActiveWorkspaceID
            )
        } else {
            reconcileFirstProjectedWorkspaceSelection()
        }
        if previousActiveWorkspaceID != activeWorkspaceID,
           !isPreparingForWindowClose, !isSwitchingWorkspace, activeWorkspaceSwitch == nil
        {
            onSettledProjectedWorkspaceSelection?(activeWorkspace)
        }
        if previousActiveWorkspaceID != activeWorkspaceID, let activeWorkspaceID {
            requestRootReconciliation(workspaceID: activeWorkspaceID)
        }
    }

    private func reconcileEstablishedProjectedWorkspaceSelection(
        preferredActiveWorkspaceID: UUID?
    ) {
        func isEligible(_ workspace: WorkspaceModel) -> Bool {
            !workspace.isSystemWorkspace
                && workspace.consolidatedIntoWorkspaceID == nil
                && !pendingConsolidatedRestoreIDs.contains(workspace.id)
        }

        if let preferred = workspace(withID: preferredActiveWorkspaceID), isEligible(preferred),
           preferred.id == activeWorkspaceID || domainWorkspaceRevisionsByID[preferred.id]?.dirtyRevision == nil
        {
            adoptProjectedActiveWorkspaceID(preferred.id)
            return
        }
        if let activeWorkspace, isEligible(activeWorkspace) { return }
        adoptProjectedActiveWorkspaceID(nil)
    }

    /// A never-established window stays at `activeWorkspaceID == nil` (workspace chooser)
    /// until explicit activation or window restoration selects a workspace.
    private func reconcileFirstProjectedWorkspaceSelection() {
        guard activeWorkspaceSwitch == nil else { return }
        if activeWorkspaceID != nil {
            // Never-established means any stored ID is dangling or ineligible.
            setActiveWorkspaceID(nil)
        }
    }

    private func adoptProjectedActiveWorkspaceID(_ workspaceID: UUID?) {
        guard let workspaceID else {
            setActiveWorkspaceID(nil)
            return
        }
        guard let workspace = workspace(withID: workspaceID),
              !workspace.isSystemWorkspace,
              workspace.consolidatedIntoWorkspaceID == nil,
              !pendingConsolidatedRestoreIDs.contains(workspaceID)
        else {
            setActiveWorkspaceID(nil)
            return
        }
        guard workspaceID != activeWorkspaceID else { return }
        guard let activationLease = workspaceActivityCoordinator.beginActivation(workspaceID: workspaceID) else {
            setActiveWorkspaceID(nil)
            return
        }
        defer { workspaceActivityCoordinator.endActivation(activationLease) }
        setActiveWorkspaceID(workspaceID)
    }

    @discardableResult
    func applyDomainAuthorityMetadataProjection(
        revisionsByWorkspaceID: [UUID: DomainRevisionState],
        digestsByWorkspaceID: [UUID: String],
        healthByWorkspaceID: [UUID: DomainAuthorityHealth],
        catalogRevision: UInt64,
        publicationSequence: UInt64,
        unavailableWorkspaceIDs: Set<UUID> = []
    ) -> Bool {
        guard admitsDomainProjection(publicationSequence: publicationSequence, catalogRevision: catalogRevision) else {
            return false
        }
        lastDomainProjectionSequence = publicationSequence
        invalidateConfirmedDomainReadRegistrations(
            previousDigestsByWorkspaceID: domainWorkspaceDigestsByID,
            projectedDigestsByWorkspaceID: digestsByWorkspaceID.filter { !unavailableWorkspaceIDs.contains($0.key) }
        )
        applyDomainMetadataSnapshot(
            revisions: revisionsByWorkspaceID, digests: digestsByWorkspaceID, health: healthByWorkspaceID,
            catalogRevision: catalogRevision, retainingWorkspaceIDs: unavailableWorkspaceIDs
        )
        scheduleAuthorityIncompleteRestoreClassification(
            workspaces: workspaces,
            fileURLsByWorkspaceID: domainWorkspaceFileURLsByID,
            revisionsByWorkspaceID: domainWorkspaceRevisionsByID,
            publicationSequence: publicationSequence,
            unavailableWorkspaceIDs: unavailableWorkspaceIDs
        )
        if !hasEstablishedWorkspaceSelection {
            reconcileProjectedWorkspaceSelection(preferredActiveWorkspaceID: nil)
        }
        synchronizeDomainAuthorityIssueForActiveWorkspace(operation: "authority_health_projection")
        return true
    }

    func collectComposeTabSnapshot(name: String, base: ComposeTabState? = nil) -> ComposeTabState {
        let resolvedName = name.isEmpty ? (base?.name ?? "Tab") : name
        var snapshot = base ?? ComposeTabState(name: resolvedName)
        snapshot.name = resolvedName
        snapshot.lastModified = Date()

        // Only apply live UI state if this is the currently active tab.
        // For inactive tabs (e.g., when switching workspaces), preserve the base's stored state.
        let isActiveTab = base?.id == promptViewModel.activeComposeTabID

        if isActiveTab {
            // Active tab: capture live state from view models unless a coordinator-driven
            // mirror apply is in progress. During mirror applies the compose-tab
            // StoredSelection is already authoritative; re-snapshotting the UI can
            // create selection feedback loops.
            if selectionCoordinator?.isApplyingSelectionMirror != true {
                let liveUISelection = fileManager.snapshotSelection()
                snapshot.selection = selectionCoordinator?.selectionForActiveUISnapshot(
                    liveUISelection,
                    tabID: snapshot.id
                ) ?? liveUISelection
            }
            // Expansion comes from a Set. Equal UI emissions and saves must retain the
            // stored order instead of treating incidental enumeration order as a content edit.
            let expandedFolders = fileManager.snapshotExpandedFolderFullPaths()
            if let base,
               expandedFolders == base.expandedFolders
               || Set(expandedFolders) == Set(base.expandedFolders)
            {
                snapshot.expandedFolders = base.expandedFolders
            } else {
                snapshot.expandedFolders = expandedFolders
            }
            snapshot.promptText = promptViewModel.promptText
            snapshot.selectedMetaPromptIDs = promptViewModel.getSelectedPromptIDsSnapshot()
            snapshot.activeSubView = promptViewModel.storedActiveSubView
            snapshot.contextOverrides = promptViewModel.currentContextBuilderOverridesSnapshot()
        }
        // else: keep base's values (already copied when snapshot = base)

        return snapshot
    }

    /// Builds the compose-tab state payload for an MCP tab-context snapshot.
    ///
    /// WorkspaceManager remains the source of persisted compose-tab data. When
    /// `flushPendingUISelection` is requested for the active tab, the selection
    /// coordinator is the only component asked to flush/return active selection;
    /// inactive tabs always return their stored `ComposeTabState` unchanged.
    @MainActor
    func collectMCPTabContextComposeSnapshot(
        tabID: UUID,
        workspaceID requestedWorkspaceID: UUID? = nil,
        captureActiveUIState: Bool,
        flushPendingUISelection: Bool
    ) -> (workspaceID: UUID, snapshot: ComposeTabState)? {
        guard let route = resolveComposeTabRoutingSnapshot(
            for: tabID, workspaceID: requestedWorkspaceID, captureActiveUIState: captureActiveUIState
        ) else { return nil }
        var snapshot = route.snapshot
        if route.usesLiveUIState, flushPendingUISelection,
           let activeSelectionSnapshot = selectionCoordinator?.activeSelectionSnapshot(flushPendingUI: true),
           activeSelectionSnapshot.tabID == tabID
        {
            snapshot.selection = activeSelectionSnapshot.selection
        }
        return (route.workspaceID, snapshot)
    }

    /// Returns the current expanded folder paths for creating a new tab.
    /// Inherits from live UI if active workspace, otherwise from stored tab state.
    @MainActor
    func expandedFoldersSnapshotForNewTab(workspaceIndex: Int) -> [String] {
        guard workspaces.indices.contains(workspaceIndex) else { return [] }

        let ws = workspaces[workspaceIndex]

        // Active workspace: use live snapshot from file manager
        if ws.id == activeWorkspaceID {
            return fileManager.snapshotExpandedFolderFullPaths()
        }

        // Inactive workspace: use stored tab state
        let activeID = ws.activeComposeTabID
        let tab = ws.composeTabs.first(where: { $0.id == activeID }) ?? ws.composeTabs.first
        return tab?.expandedFolders ?? []
    }

    /// Safely retrieve a tab snapshot by its ID from the active workspace
    /// Returns nil if the tab is not found in the active workspace
    func composeTabSnapshot(for tabID: UUID) -> ComposeTabState? {
        guard let workspaceID = activeWorkspaceID,
              let index = workspaceIndexMap[workspaceID],
              workspaces.indices.contains(index) else { return nil }
        return workspaces[index].composeTabs.first(where: { $0.id == tabID })
    }

    // MARK: - Domain Read Registration Seam

    /// Returns the registration token a scoped read must register with, or `nil` when the last
    /// confirmed registration already covers the workspace's current dirty-tracking state version
    /// and file URL (the common case for consecutive reads). An outstanding attempt for the same
    /// state is reused so retries after a failed registration stay idempotent.
    func domainReadRegistrationToken(
        for workspace: WorkspaceModel,
        fileURL: URL
    ) -> DomainReadRegistrationToken? {
        let stateVersion = stateVersionByWorkspaceID[workspace.id, default: 0]
        if let confirmed = confirmedDomainReadRegistrationsByWorkspaceID[workspace.id],
           confirmed.stateVersion == stateVersion,
           confirmed.fileURL == fileURL
        {
            return nil
        }
        if let pending = pendingDomainReadRegistrationsByWorkspaceID[workspace.id],
           pending.stateVersion == stateVersion,
           pending.fileURL == fileURL
        {
            return pending
        }
        nextDomainReadRegistrationAttemptID &+= 1
        let token = DomainReadRegistrationToken(
            workspaceID: workspace.id,
            stateVersion: stateVersion,
            attemptID: nextDomainReadRegistrationAttemptID,
            fileURL: fileURL
        )
        pendingDomainReadRegistrationsByWorkspaceID[workspace.id] = token
        return token
    }

    /// Confirms a successful awaited `registerForRead` for `token`. Confirmation requires the
    /// workspace's current dirty-tracking state version, current file URL, and exact pending
    /// attempt to still match: a state-version bump or a projection-driven invalidation that raced
    /// the awaited registration keeps the cache unconfirmed so the next scoped read re-registers.
    func confirmDomainReadRegistration(_ token: DomainReadRegistrationToken) {
        guard stateVersionByWorkspaceID[token.workspaceID, default: 0] == token.stateVersion,
              let workspace = workspace(withID: token.workspaceID),
              workspaceFileURL(for: workspace) == token.fileURL,
              pendingDomainReadRegistrationsByWorkspaceID[token.workspaceID] == token
        else { return }
        pendingDomainReadRegistrationsByWorkspaceID.removeValue(forKey: token.workspaceID)
        confirmedDomainReadRegistrationsByWorkspaceID[token.workspaceID] = token
    }

    /// Drops confirmed and pending read registrations whose workspace was removed, became
    /// unavailable, or whose projected digest moved. Retained presentation metadata is not proof
    /// that the authority still holds a read overlay for the window's last-known model.
    func invalidateConfirmedDomainReadRegistrations(
        previousDigestsByWorkspaceID: [UUID: String],
        projectedDigestsByWorkspaceID: [UUID: String]
    ) {
        for workspaceID in previousDigestsByWorkspaceID.keys
            where projectedDigestsByWorkspaceID[workspaceID] == nil
        {
            invalidateDomainReadRegistration(for: workspaceID)
        }
        for (workspaceID, projected) in projectedDigestsByWorkspaceID
            where previousDigestsByWorkspaceID[workspaceID] != projected
        {
            invalidateDomainReadRegistration(for: workspaceID)
        }
        // Defensive: tracked workspaces absent from the projected digest map cannot be validated.
        for workspaceID in Array(confirmedDomainReadRegistrationsByWorkspaceID.keys)
            where projectedDigestsByWorkspaceID[workspaceID] == nil
        {
            invalidateDomainReadRegistration(for: workspaceID)
        }
        for workspaceID in Array(pendingDomainReadRegistrationsByWorkspaceID.keys)
            where projectedDigestsByWorkspaceID[workspaceID] == nil
        {
            invalidateDomainReadRegistration(for: workspaceID)
        }
    }

    /// Removes one workspace's confirmed registration and outstanding pending attempt so an
    /// in-flight registration token issued before this point cannot be confirmed afterward.
    /// Both removals are complete: an invalidated or removed workspace retains no registration
    /// state at all.
    func invalidateDomainReadRegistration(for workspaceID: UUID) {
        confirmedDomainReadRegistrationsByWorkspaceID.removeValue(forKey: workspaceID)
        pendingDomainReadRegistrationsByWorkspaceID.removeValue(forKey: workspaceID)
    }

    #if DEBUG
        func debugDomainReadRegistrationStateExistsForWorkspace(_ workspaceID: UUID) -> Bool {
            confirmedDomainReadRegistrationsByWorkspaceID[workspaceID] != nil
                || pendingDomainReadRegistrationsByWorkspaceID[workspaceID] != nil
        }

        /// Exercises failed-save full-catalog reconciliation admission and fencing.
        func reconcileDuplicateCleanupAuthorityAfterFailedSaveForTesting() async -> Bool {
            await reconcileAuthorityAfterFailedSave()
        }
    #endif

    /// Re-projects the complete catalog after an uncertain failed save so local state never
    /// teaches the presentation bridge a false model for an authoritative digest.
    func reconcileAuthorityAfterFailedSave() async -> Bool {
        guard let domainWorkspaceAuthorityClient else { return false }
        setRequiresFullCatalogReconciliation(true)
        for refetchBudget in [1, 0] {
            let attempt = beginDomainCatalogAttempt()
            let snapshot = await domainWorkspaceAuthorityClient.snapshot()
            #if DEBUG
                beforeFailedSaveCatalogApplicationForTesting?(snapshot)
            #endif
            guard !Task.isCancelled, !isPreparingForWindowClose else { return false }
            guard snapshot.isBootstrapped else {
                reportDomainCatalogFailure(.notBootstrapped, error: NSError(
                    domain: "WorkspaceAuthorityReconciliation",
                    code: 7,
                    userInfo: [NSLocalizedDescriptionKey: "Runtime workspace catalog is not ready after a failed save."]
                ), snapshot: snapshot, attempt: attempt)
                return false
            }
            let result = await prepareAndApplyFullCatalog(snapshot, attempt: attempt, preserveLocalEdits: false)
            if result.receipt != nil { return true }
            guard let reason = result.rejection,
                  [.stalePublication, .staleCatalogRevision, .reentrant, .superseded].contains(reason),
                  requiresFullCatalogReconciliation
            else { return false }
            if refetchBudget == 0 {
                reportDomainCatalogFailure(.catalogChangedDuringRefresh, error: NSError(
                    domain: "WorkspaceAuthorityReconciliation",
                    code: 8,
                    userInfo: [NSLocalizedDescriptionKey: "Runtime workspace catalog changed during failed-save reconciliation."]
                ), snapshot: snapshot, attempt: attempt)
            }
        }
        return false
    }
}
