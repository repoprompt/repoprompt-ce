import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Canonical persistence adapter for the same provisional background-tab transaction used
/// by the presenter. It has no projection to flush, select, or restore. The caller supplies
/// a blocked writer and keeps it until first configured persistence or exact compensation.
@MainActor
final class WorkspaceAgentCanonicalFreshAdmission {
    @MainActor
    struct Adapters {
        let makeTab: (WorkspaceModel) -> ComposeTabState?
        let prepareWriter: (ComposeTabState) -> Bool
        let ownsWriter: () -> Bool
        let validateSource: () async -> Bool
        let sourceIsCurrent: () -> Bool
        var provesSourceInSnapshot: (DomainWorkspaceSnapshot) -> Bool = { _ in true }
        var retainedRecoveryDidSettle: @MainActor (AgentAdmissionRecoveryOutcome) async -> Void = { _ in }
    }

    private let authority: DomainWorkspaceAuthorityClient
    private let origin: DomainCommandOrigin
    private let coordinator: WorkspaceAgentAdmissionCoordinator
    private let bindingEmptyTabID: UUID?
    private let bindingEmptyTabName: String?
    private var emptyTabRestore = AgentProvisionalAdmissionClaim.EmptyTabRestore()
    private var recoveryMutation: AgentProvisionalAdmissionClaim.RecoveryMutation {
        bindingEmptyTabID == nil ? .removeTab : .clearBinding(emptyTabRestore)
    }

    private let lifecycleAuthority = AgentSessionLifecycleAuthority()
    private var claim: AgentProvisionalAdmissionClaim?
    private var preparedWriter: (owns: () -> Bool, sinceWorkingRevision: UInt64)?
    private var workingRecoveryCommit: AgentAdmissionRecoveryWorkingCommit?

    init(
        authority: DomainWorkspaceAuthorityClient,
        connectionID: UUID?,
        bindingEmptyTabID: UUID? = nil,
        bindingEmptyTabName: String? = nil,
        coordinator: WorkspaceAgentAdmissionCoordinator = .shared
    ) {
        self.authority = authority
        origin = .appMCP(connectionID: connectionID)
        self.coordinator = coordinator
        self.bindingEmptyTabID = bindingEmptyTabID
        if let trimmed = bindingEmptyTabName?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            self.bindingEmptyTabName = AgentSession.validatedName(trimmed)
        } else {
            self.bindingEmptyTabName = nil
        }
    }

    func publish(
        workspaceID: UUID, sessionID: UUID, adapters: Adapters
    ) async throws -> WorkspaceAgentFreshAdmission.Result {
        let timing = WorkspaceAgentAdmissionTiming()
        return try await coordinator.withAdmission(
            workspaceID: workspaceID, admissionID: UUID(), kind: bindingEmptyTabID == nil ? .freshTab : .existingTab,
            classifyOutcome: { (result: WorkspaceAgentFreshAdmission.Result) in
                if case .created = result { return .committed }
                return .rejected
            }, classifyError: { _ in .threw }, timing: timing
        ) {
            guard await adapters.validateSource(), claim == nil,
                  let baseline = await authority.canonicalWorkspaceSnapshot(workspaceID),
                  baseline.health.acceptsMutations,
                  let workspace = try? await Self.decodeOffMain(baseline.document), workspace.id == workspaceID, !workspace.isEphemeral,
                  !Task.isCancelled, adapters.sourceIsCurrent(), adapters.provesSourceInSnapshot(baseline)
            else { return WorkspaceAgentFreshAdmission.rejected("workspace_changed", reason: .workspaceChanged) }
            let preparation = WorkspaceAgentFreshAdmission.prepare(
                workspace: workspace, sessionID: sessionID, bindingEmptyTabID: bindingEmptyTabID,
                bindingEmptyTabName: bindingEmptyTabName,
                makeTab: { adapters.makeTab(workspace) }
            )
            switch preparation {
            case let .rejected(result): return result
            case let .ready(tab, claim):
                return try await publishPrepared(
                    tab: tab, claim: claim, workspace: workspace, baseline: baseline, adapters: adapters, timing: timing
                )
            }
        }
    }

    var hasRetainedRecovery: Bool {
        claim.map { coordinator.retainedRecoveryState(recoveryID: $0.identity.recoveryID) != nil } ?? false
    }

    /// Only the exact writer that acknowledged the complete initial session payload may accept.
    @discardableResult
    func acceptConfiguredCreation(_ expected: AgentProvisionalAdmissionClaim, writer: AgentSessionRuntimeStore.Writer) -> Bool {
        let identity = expected.identity
        guard claim === expected, preparedWriter?.owns() == true, writer.isCurrent, writer.identity.workspaceID == identity.workspaceID,
              writer.identity.sessionID == identity.sessionID, writer.session.tabID == identity.tabID,
              writer.session.qualifiedRestorationReadiness == .authoritative(writer.restoration, .freshBindingDurablyCreated),
              expected.markAccepted() else { return false }
        releaseReservation(expected.identity)
        return true
    }

    /// Lane allocation is externally real once its carrier is published. Configuration failure
    /// releases admission without issuing a configured-creation acknowledgement.
    func retainPublishedPlacement(_ expected: AgentProvisionalAdmissionClaim) {
        guard claim === expected, expected.markAccepted() else { return }
        releaseReservation(expected.identity)
    }

    /// Compensation may outlive requester cancellation, but may never acquire a new writer.
    func discard(
        _ expected: AgentProvisionalAdmissionClaim, ownsWriter: @escaping @MainActor () -> Bool,
        retainedRecoveryDidSettle: @escaping @MainActor (AgentAdmissionRecoveryOutcome) async -> Void = { _ in }
    ) async -> AgentAdmissionRecoveryOutcome {
        guard claim === expected, expected.state == .provisional else { return .ownershipChanged }
        guard ownsWriter() else {
            expected.markComplete()
            releaseReservation(expected.identity)
            return .ownershipChanged
        }
        guard expected.beginWorkspaceRecovery() else { return .ownershipChanged }
        return await Task { @MainActor in
            do {
                let outcome = try await self.withRecoveryLease(expected.identity) {
                    await self.settleRecovery(expected, ownsWriter: ownsWriter, retainedRecoveryDidSettle: retainedRecoveryDidSettle)
                }
                switch outcome {
                case .recovered, .alreadyRecovered, .localOnly:
                    expected.markWorkspaceRecovered()
                    expected.markComplete()
                case .ownershipChanged:
                    expected.markComplete()
                default: break
                }
                self.releaseReservationUnlessRetained(expected.identity)
                return outcome
            } catch {
                let outcome = await self.settleRecovery(
                    expected, ownsWriter: ownsWriter, initialOutcome: .failed(.durabilityUncertain),
                    retainedRecoveryDidSettle: retainedRecoveryDidSettle
                )
                self.releaseReservationUnlessRetained(expected.identity)
                return outcome
            }
        }.value
    }

    private func publishPrepared(
        tab: ComposeTabState, claim: AgentProvisionalAdmissionClaim, workspace: WorkspaceModel,
        baseline: DomainWorkspaceSnapshot, adapters: Adapters, timing: WorkspaceAgentAdmissionTiming
    ) async throws -> WorkspaceAgentFreshAdmission.Result {
        let identity = claim.identity
        guard await adapters.validateSource(), !Task.isCancelled, adapters.sourceIsCurrent(), self.claim == nil,
              coordinator.reserveProvisionalSession(workspaceID: identity.workspaceID, sessionID: identity.sessionID, ownerID: identity.recoveryID)
        else { return WorkspaceAgentFreshAdmission.rejected("creation_preparation_changed", reason: .sessionIdentityChanged) }
        self.claim = claim
        var committed = false
        defer { if !committed { releaseReservationUnlessRetained(identity) } }
        guard adapters.prepareWriter(tab), adapters.ownsWriter(), adapters.sourceIsCurrent() else {
            claim.markComplete()
            return WorkspaceAgentFreshAdmission.rejected("creation_preparation_changed", reason: .sessionIdentityChanged)
        }
        preparedWriter = (adapters.ownsWriter, baseline.revisions.workingRevision)
        let publication = try await persist(
            tab: tab, in: workspace, baseline: baseline, adapters: adapters, timing: timing
        )
        let sourceUnchanged = await adapters.validateSource()
        let carrier = await currentCarrier(identity, since: baseline.revisions.workingRevision)
        let currentCarrier = carrier?.tab
        let sourceSharesSnapshot = carrier.map {
            $0.snapshot.health.acceptsMutations && $0.snapshot.hasSamePlacement(as: baseline) && adapters.provesSourceInSnapshot($0.snapshot)
        } == true
        let receipt = Self.receipt(publication: publication, snapshot: carrier?.snapshot)
        let result = try await WorkspaceAgentFreshAdmission.settle(
            tab: currentCarrier ?? tab, claim: claim, receipt: receipt,
            bindingStillCurrent: sourceUnchanged && adapters.sourceIsCurrent() && adapters.ownsWriter()
                && currentCarrier != nil && sourceSharesSnapshot,
            isCancelled: Task.isCancelled, lifecycleAuthority: lifecycleAuthority, rollbackProjection: {}, recover: {
                // Cancellation of the publication waiter does not cancel compensation.
                await Task { @MainActor in
                    await self.settleRecovery(claim, ownsWriter: adapters.ownsWriter, retainedRecoveryDidSettle: adapters.retainedRecoveryDidSettle)
                }.value
            }
        )
        if case .created = result { committed = true }
        return result
    }

    private func currentCarrier(
        _ identity: AgentProvisionalAdmissionIdentity, since revision: UInt64
    ) async -> (tab: ComposeTabState, snapshot: DomainWorkspaceSnapshot)? {
        // Decoding can suspend. Do not authorize the launch with bytes that
        // changed during that suspension or a tab deleted and recreated under the same ID.
        guard let observed = await authority.canonicalWorkspaceSnapshot(identity.workspaceID),
              let workspace = try? await Self.decodeOffMain(observed.document),
              WorkspaceAgentAdmissionDocument.recoveryProjection(
                  in: workspace, identity: identity, mutation: recoveryMutation
              ).containsIdentity,
              let tab = workspace.composeTabs.first(where: { $0.id == identity.tabID }),
              let live = await authority.store.agentCarrierRebaseSnapshot(
                  workspaceID: identity.workspaceID, contextID: identity.tabID, sinceWorkingRevision: revision
              ),
              live.document.contentDigest == observed.document.contentDigest
        else { return nil }
        return (tab, live)
    }

    private struct Publication {
        let document: DomainWorkspaceDocument
        let write: DomainWorkspaceFailClosedSaveOutcome
        let journaled: Bool
    }

    /// Rebuild the proposed document on a newer revision only if the previous write
    /// lost its CAS before publication. Keep the blocked writer and original binding.
    private func persist(
        tab: ComposeTabState, in workspace: WorkspaceModel, baseline: DomainWorkspaceSnapshot,
        adapters: Adapters, timing: WorkspaceAgentAdmissionTiming
    ) async throws -> Publication? {
        let validateOrigin: @MainActor @Sendable () async -> Bool = {
            await adapters.validateSource() && adapters.sourceIsCurrent() && adapters.ownsWriter() && !Task.isCancelled
        }
        var current = baseline
        var model = workspace
        var last: Publication?
        timing.begin(.save)
        defer { timing.end() }
        for _ in 0 ..< 4 {
            guard adapters.provesSourceInSnapshot(current),
                  let plan = Self.insertionPlan(
                      tab, bindingEmptyTabID: bindingEmptyTabID, bindingEmptyTabName: bindingEmptyTabName, in: model
                  ) else { break }
            emptyTabRestore = plan.restore
            let document: DomainWorkspaceDocument
            do {
                document = try await WorkspaceFileDecodeCache.shared.documentPreparation.publishingCanonicalAgentCarrier(
                    in: current.document,
                    contextID: tab.id,
                    sessionID: plan.sessionID,
                    renameTo: plan.renameTo,
                    tabModified: plan.tabModified,
                    workspaceModified: plan.workspaceModified,
                    inserting: plan.insertingTab.map {
                        .init(draft: $0, legacyTab: current.document.metadata.contexts.isEmpty ? model.composeTabs.first : nil)
                    }
                )
            } catch is DomainWorkspaceDocumentError {
                break
            }
            guard await validateOrigin() else { break }
            timing.recordSaveAttempt()
            let working = await authority.store.replaceWorkingAgentCarrier(
                document: document, workspaceRevision: current.revisions.workingRevision,
                origin: origin, operationID: UUID(), validatesOrigin: validateOrigin
            )
            var useJournal = current.revisions.dirtyRevision != nil
            var saved: DomainCommandOutcome?
            if !useJournal, let revision = Self.acceptedRevision(working, for: document) {
                // Promote the carrier to the workspace file while this command is still the
                // exact owner of the working bytes. A newer working edit keeps its own save
                // schedule and the already committed carrier remains recoverable in the journal.
                saved = try? await authority.saveFailClosed(
                    document, expectedWorkspaceRevision: revision.workingRevision,
                    expectedContentDigest: document.contentDigest, origin: origin
                ).saved
                useJournal = saved?.errorCode == .stateConflict && saved?.diagnostic == "workspace_revision_mismatch"
            }
            let write = DomainWorkspaceFailClosedSaveOutcome(working: working, saved: saved)
            last = Publication(document: document, write: write, journaled: useJournal)
            guard !write.workingCommitted, write.finalOutcome?.errorCode == .stateConflict,
                  let latest = await authority.store.agentCarrierRebaseSnapshot(
                      workspaceID: workspace.id, contextID: tab.id, sinceWorkingRevision: baseline.revisions.workingRevision
                  ),
                  latest.revisions.workingRevision > current.revisions.workingRevision,
                  latest.health.acceptsMutations, latest.hasSamePlacement(as: baseline),
                  let decoded = try? await Self.decodeOffMain(latest.document)
            else { break }
            current = latest
            model = decoded
        }
        return last
    }

    private struct InsertionPlan {
        let sessionID: UUID
        let renameTo: String?
        let tabModified: Date
        let workspaceModified: Date
        let insertingTab: ComposeTabState?
        let restore: AgentProvisionalAdmissionClaim.EmptyTabRestore
    }

    private static func insertionPlan(
        _ tab: ComposeTabState, bindingEmptyTabID: UUID?, bindingEmptyTabName: String?, in workspace: WorkspaceModel
    ) -> InsertionPlan? {
        let carriers = workspace.composeTabs + workspace.stashedTabs.map(\.tab)
        guard let sessionID = tab.activeAgentSessionID, !carriers.contains(where: { $0.activeAgentSessionID == sessionID }) else { return nil }
        var restore = AgentProvisionalAdmissionClaim.EmptyTabRestore()
        if let bindingEmptyTabID {
            guard tab.id == bindingEmptyTabID,
                  carriers.count(where: { $0.id == tab.id }) == 1,
                  let index = workspace.composeTabs.firstIndex(where: { $0.id == tab.id && $0.activeAgentSessionID == nil })
            else { return nil }
            // Rebase the binding onto the latest tab; the prepared tab only identifies the writer.
            let carrier = workspace.composeTabs[index]
            restore.wasForegroundDraft = carrier.isForegroundAgentDraft
            var renameTo: String?
            if carrier.hasDefaultName, let bindingEmptyTabName, carrier.name != bindingEmptyTabName {
                restore.rename = .init(applied: bindingEmptyTabName, original: carrier.name)
                renameTo = bindingEmptyTabName
            }
            let tabModified = max(carrier.lastModified, tab.lastModified)
            let workspaceModified = max(workspace.dateModified, tabModified)
            return InsertionPlan(
                sessionID: sessionID,
                renameTo: renameTo,
                tabModified: tabModified,
                workspaceModified: workspaceModified,
                insertingTab: nil,
                restore: restore
            )
        }
        guard !carriers.contains(where: { $0.id == tab.id }) else { return nil }
        let workspaceModified = max(workspace.dateModified, tab.lastModified)
        return InsertionPlan(
            sessionID: sessionID,
            renameTo: nil,
            tabModified: tab.lastModified,
            workspaceModified: workspaceModified,
            insertingTab: tab,
            restore: restore
        )
    }

    private static func acceptedRevision(
        _ result: DomainCommandOutcome?, for proposed: DomainWorkspaceDocument
    ) -> DomainRevisionState? {
        guard let result, result.errorCode == nil, [.applied, .unchanged, .deduplicated].contains(result.disposition),
              (result.resultingDigest ?? result.workspace?.document.contentDigest) == proposed.contentDigest
        else { return nil }
        return result.after ?? result.workspace?.revisions
    }

    private static func receipt(
        publication: Publication?, snapshot: DomainWorkspaceSnapshot?
    ) -> AgentAdmissionPersistenceReceipt {
        guard let publication else {
            return .init(outcome: .rejected(reason: "workspace_changed", category: .workspaceChanged), commitEvidence: .none)
        }
        let write = publication.write
        let proposed = publication.document
        let saved = acceptedRevision(write.saved, for: proposed).flatMap { $0.dirtyRevision == nil ? $0 : nil }
        let journaled = publication.journaled ? acceptedRevision(write.working, for: proposed) : nil
        let evidence: AgentAdmissionPersistenceCommitEvidence = if let saved {
            // A later unrelated working edit cannot erase the completed save. Launch still
            // requires the originating binding and the exact carrier in the current snapshot.
            .saved(revision: saved.savedRevision, digest: proposed.contentDigest)
        } else if let snapshot {
            if snapshot.revisions.dirtyRevision == nil {
                .saved(revision: snapshot.revisions.savedRevision, digest: snapshot.document.contentDigest)
            } else if let journaled, snapshot.revisions.workingRevision >= journaled.workingRevision {
                .journaled(revision: journaled.workingRevision, digest: proposed.contentDigest)
            } else {
                .canonicalWorking(revision: snapshot.revisions.workingRevision, digest: snapshot.document.contentDigest)
            }
        } else if let working = acceptedRevision(write.working, for: proposed) {
            .canonicalWorking(revision: working.workingRevision, digest: proposed.contentDigest)
        } else { .none }
        let outcome: WorkspacePersistenceOutcome
        if let revision = saved?.savedRevision ?? journaled?.workingRevision {
            outcome = .persisted(workspaceID: proposed.workspaceID, stateVersion: Int(clamping: revision))
        } else {
            let final = write.finalOutcome
            let category = WorkspacePersistenceFailureCategory.classify(domainErrorCode: final?.errorCode)
            outcome = .rejected(
                reason: category.rawValue,
                category: category,
                domainDiagnostic: final?.diagnostic,
                domainErrorCode: final?.errorCode,
                workingCommitted: write.workingCommitted
            )
        }
        return .init(outcome: outcome, commitEvidence: evidence)
    }

    private func settleRecovery(
        _ claim: AgentProvisionalAdmissionClaim, ownsWriter: @escaping @MainActor () -> Bool,
        initialOutcome: AgentAdmissionRecoveryOutcome? = nil,
        retainedRecoveryDidSettle: @escaping @MainActor (AgentAdmissionRecoveryOutcome) async -> Void
    ) async -> AgentAdmissionRecoveryOutcome {
        let identity = claim.identity
        return await WorkspaceAgentAdmissionRecoveryRetention.settle(claim: claim, adapters: .init(
            attempt: {
                if let initialOutcome { return initialOutcome }
                return await self.recover(identity, ownsWriter: ownsWriter)
            },
            retryUnderLease: {
                try await self.withRecoveryLease(identity) { await self.recover(identity, ownsWriter: ownsWriter) }
            }, retain: { start, operation in
                self.coordinator.retainRecovery(
                    recoveryID: identity.recoveryID, workspaceID: identity.workspaceID, sessionID: identity.sessionID,
                    reservationOwnerID: identity.recoveryID, start: start, operation: operation
                )
            }, didRecover: retainedRecoveryDidSettle
        ))
    }

    private func withRecoveryLease(
        _ identity: AgentProvisionalAdmissionIdentity, operation: () async -> AgentAdmissionRecoveryOutcome
    ) async throws -> AgentAdmissionRecoveryOutcome {
        try await coordinator.withAdmission(
            workspaceID: identity.workspaceID, admissionID: UUID(), kind: .recovery,
            classifyOutcome: { (result: AgentAdmissionRecoveryOutcome) in
                switch result {
                case .recovered, .alreadyRecovered, .localOnly: .committed
                default: .rejected
                }
            }, classifyError: { _ in .threw }, timing: WorkspaceAgentAdmissionTiming(),
            operation: operation
        )
    }

    private func recover(
        _ identity: AgentProvisionalAdmissionIdentity, ownsWriter: @escaping @MainActor () -> Bool
    ) async -> AgentAdmissionRecoveryOutcome {
        guard ownsWriter(), let preparedWriter else { return .ownershipChanged }
        return await WorkspaceAgentAdmissionRecovery.recover(
            identity: identity, mutation: recoveryMutation, store: authority.store, origin: origin,
            preservePendingWorkingChanges: true, decode: Self.decode,
            carrierRecovery: .init(sinceWorkingRevision: preparedWriter.sinceWorkingRevision) { document, recovered in
                try await WorkspaceFileDecodeCache.shared.documentPreparation.recoveringAgentCarrier(
                    in: document, contextID: identity.tabID, sessionID: identity.sessionID, recovered: recovered
                )
            },
            workingCommit: .init(
                read: { self.workingRecoveryCommit },
                record: { self.workingRecoveryCommit = $0 },
                forget: { self.workingRecoveryCommit = nil }
            ),
            projection: .init(
                drainWrites: {}, remove: { ownsWriter() ? () : nil }, prepareWrite: { _ in .init() },
                observeOutcome: { _ in }, reconcile: { _, _ in }, resolveConflict: { _, _, _ in .ownershipChanged },
                canContinue: ownsWriter
            )
        )
    }

    private func releaseReservationUnlessRetained(_ identity: AgentProvisionalAdmissionIdentity) {
        if coordinator.retainedRecoveryState(recoveryID: identity.recoveryID) == nil { releaseReservation(identity) }
    }

    private func releaseReservation(_ identity: AgentProvisionalAdmissionIdentity) {
        preparedWriter = nil
        coordinator.releaseProvisionalSession(workspaceID: identity.workspaceID, sessionID: identity.sessionID, ownerID: identity.recoveryID)
    }

    private static func decodeOffMain(_ document: DomainWorkspaceDocument) async throws -> WorkspaceModel {
        try await WorkspaceFileDecodeCache.shared.documentPreparation.workspaceForAgentCreation(from: document)
    }

    private static func decode(_ document: DomainWorkspaceDocument) throws -> WorkspaceModel {
        let workspace = try WorkspaceFileDecodeCache.decodeWorkspace(documentBytes: document.documentBytes).workspace
        guard !workspace.composeTabsDecodeWasLossy, !workspace.discardedOverlappingStashDuringDecode else {
            throw WorkspaceAgentCanonicalAdmissionFailure.lossyWorkspace
        }
        return workspace
    }
}

private enum WorkspaceAgentCanonicalAdmissionFailure: Error { case lossyWorkspace }
