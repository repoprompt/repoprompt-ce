import Foundation
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

package struct AgentSessionPersistenceFailure: Error, Equatable {
    package enum Operation: String, Equatable { case save, delete }
    package let operation: Operation
    package let tabID: UUID
    package let message: String

    package init(operation: Operation, tabID: UUID, message: String) {
        self.operation = operation
        self.tabID = tabID
        self.message = message
    }
}

package enum AgentSessionSaveResult {
    case saved, notRequired
    case deferred(String)
    case failed(AgentSessionPersistenceFailure)
}

package enum AgentSessionSaveCoreResult {
    case durablySaved(AgentSessionRestorationBindingToken)
    case notRequired
    case deferred(String)
    case failed(AgentSessionPersistenceFailure)
}

/// Typed host composition delegate injected into `AgentSessionPersistenceRuntime`.
/// Supplies existing carrier/catalog admission without a per-host closure bag.
@MainActor
package protocol AgentSessionPersistenceComposition: AnyObject {
    func workspace() -> (any AgentSessionWorkspaceTarget)?
    func workspaceWithID(_ id: UUID) -> (any AgentSessionWorkspaceTarget)?
    func displayName(_ tabID: UUID) -> String
    func isSuppressed() -> Bool
    func bypassesSuppression() -> Bool
    func isPreparedSavedHost() -> Bool
    func saveAdmission(_ session: AgentTabSession) -> String?
    func creationIsCurrent(_ handle: AgentSessionCreationHandle) -> Bool
    func admitBinding(_ session: AgentTabSession) -> AgentSessionPersistenceRuntime.Admission?
    func isRestoringConfiguration() -> Bool
    var canonicalStorage: AgentSessionPersistenceRuntime.CanonicalStorage? { get set }
    var canonicalDisplayName: ((any AgentSessionWorkspaceTarget, UUID) -> String?)? { get set }
}

package extension AgentSessionPersistenceComposition {
    func saveAdmission(_: AgentTabSession) -> String? {
        nil
    }

    func isRestoringConfiguration() -> Bool {
        false
    }

    func displayName(for tabID: UUID, in workspace: any AgentSessionWorkspaceTarget) -> String {
        canonicalDisplayName?(workspace, tabID) ?? displayName(tabID)
    }

    var workspaceID: UUID? {
        canonicalStorage?.workspaceID ?? workspace()?.id
    }

    func readWorkspace() async -> (any AgentSessionWorkspaceTarget)? {
        if let canonicalStorage { return await readWorkspace(withID: canonicalStorage.workspaceID) }
        return workspace()
    }

    func readWorkspace(withID id: UUID) async -> (any AgentSessionWorkspaceTarget)? {
        if let canonicalStorage {
            guard id == canonicalStorage.workspaceID,
                  let workspace = await canonicalStorage.readWorkspace(id), workspace.id == id else { return nil }
            return workspace
        }
        return workspaceWithID(id)
    }
}

/// Owns the save transaction and scheduling independently of optional presentation.
/// Composition supplies existing carrier/catalog admission, never a callback that saves via a VM.
/// The prepared-host cutover replaces its UI catalog adapter with the domain catalog adapter.
@MainActor
package final class AgentSessionPersistenceRuntime {
    package typealias TabSession = AgentTabSession
    package typealias SessionSaveCommitToken = AgentSessionSaveCommitToken
    package typealias RequiredSavePhase = AgentSessionRequiredSavePhase

    /// Existing owner saves resolve their writer normally. A command's required write can only
    /// narrow that authority to the claim captured before any queue or preparation suspension.
    package enum WriterExpectation {
        case currentOwner
        case exact(AgentSessionRuntimeStore.Writer)
    }

    package enum SaveTrigger {
        case explicit
        case debounce
    }

    private func permits(_ expectation: WriterExpectation, tabID: UUID) -> Bool {
        switch expectation {
        case .currentOwner: true
        case let .exact(writer):
            writer.scope === scope && sessions[tabID] === writer.session
                && writer.session.tabID == tabID && writer.isCurrent
        }
    }

    package struct Admission {
        package let sessionID: UUID
        package let creation: AgentSessionCreationHandle?

        package init(sessionID: UUID, creation: AgentSessionCreationHandle?) {
            self.sessionID = sessionID
            self.creation = creation
        }
    }

    /// A point read from the existing canonical authority. No cached workspace or new catalog
    /// is kept here; IO placement is re-read before the write and before acknowledgment.
    package struct CanonicalStorage {
        package let workspaceID: UUID
        package let readWorkspace: (UUID) async -> (any AgentSessionWorkspaceTarget)?

        package init(workspaceID: UUID, readWorkspace: @escaping (UUID) async -> (any AgentSessionWorkspaceTarget)?) {
            self.workspaceID = workspaceID
            self.readWorkspace = readWorkspace
        }
    }

    package struct Presentation {
        package let currentTabID: () -> UUID?
        package let isActivelyPresenting: (AgentTabSession) -> Bool
        package let didRefreshDerivedState: (AgentTabSession) -> Void
        package let requestRefresh: (AgentTabSession) -> Void
        package let didCommit: (AgentTabSession, AgentSessionSaveRuntime.Receipt, Int) -> Void

        package init(
            currentTabID: @escaping () -> UUID?,
            isActivelyPresenting: @escaping (AgentTabSession) -> Bool,
            didRefreshDerivedState: @escaping (AgentTabSession) -> Void,
            requestRefresh: @escaping (AgentTabSession) -> Void,
            didCommit: @escaping (AgentTabSession, AgentSessionSaveRuntime.Receipt, Int) -> Void
        ) {
            self.currentTabID = currentTabID
            self.isActivelyPresenting = isActivelyPresenting
            self.didRefreshDerivedState = didRefreshDerivedState
            self.requestRefresh = requestRefresh
            self.didCommit = didCommit
        }
    }

    private weak var scope: AgentSessionRuntimeStore.Scope?
    package let queue = AgentSessionSaveQueue()
    package var composition: (any AgentSessionPersistenceComposition)?
    package var presentation: Presentation?
    package var observeRetainedVisibleDrainStorage: Any?
    package var retainDetachedFinalSaveFailure: (@MainActor (_ message: String, _ writer: AgentSessionRuntimeStore.Writer) -> Void)?
    private struct DetachedFinalSaveFailure {
        package let writer: AgentSessionRuntimeStore.WriterIdentity
        package let terminal: AgentRunTerminalCommitRevision
        package let message: String
    }

    private var detachedFinalSaveFailures: [UUID: DetachedFinalSaveFailure] = [:]
    package var perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    package var saver: AgentSessionPayloadWriter.Saver = { payload, workspace, count in
        try await AgentSessionDataService.shared.saveAgentSession(
            payload,
            for: AgentSessionWorkspaceDescriptor(workspace),
            preparation: .alreadyCanonicalTranscript,
            trustedCanonicalItemCount: count
        )
    }

    #if DEBUG
        package var test_afterConfiguredCreationAcknowledgement: (@MainActor (AgentSessionCreationHandle) async -> Void)?
    #endif

    package var debounce: () async throws -> Void = { try await Task.sleep(nanoseconds: 1_000_000_000) }
    private var sessions: [UUID: AgentTabSession] {
        scope?.sessions ?? [:]
    }

    package init(scope: AgentSessionRuntimeStore.Scope) {
        self.scope = scope
    }

    package func makeRunHooks() -> AgentRunPersistenceHooks {
        .init(scheduleSave: { [self] session in scheduleSave(for: session) })
    }

    private func currentOwner(for sessionID: UUID) -> AgentTabSession? {
        guard let workspaceID = composition?.workspaceID,
              case let .unique(writer) = scope?.resolveWriter(workspaceID: workspaceID, sessionID: sessionID),
              writer.scope === scope else { return nil }
        return writer.session
    }

    package func makeSaveCommitToken(
        for session: TabSession,
        workspace: any AgentSessionWorkspaceTarget
    ) -> SessionSaveCommitToken? {
        guard let binding = session.persistentSessionBindingIdentity,
              binding.sessionID == session.activeAgentSessionID,
              !session.bindingTransitionInProgress
        else {
            return nil
        }
        return SessionSaveCommitToken(
            tabID: session.tabID,
            sessionIdentity: ObjectIdentifier(session),
            workspaceID: workspace.id,
            workspaceDirectoryPath: sessionSaveWorkspaceDirectoryPath(for: workspace),
            binding: binding,
            bindingTransitionGeneration: session.bindingTransitionGeneration,
            sourceItemsRevision: session.sourceItemsRevision,
            persistenceMutationGeneration: session.persistenceMutationGeneration,
            saveRequestGeneration: session.saveRequestGeneration
        )
    }

    private func sessionSaveWorkspaceDirectoryPath(for workspace: any AgentSessionWorkspaceTarget) -> String {
        WorkspaceSessionSidecarMigration.workspaceDirectory(
            for: workspace, root: AgentSessionDataService.defaultWorkspaceRootURL()
        ).standardizedFileURL.path
    }

    package func isSaveCommitTokenCurrent(
        _ token: SessionSaveCommitToken,
        requireWorkspaceMatch: Bool = true,
        creationHandle: AgentSessionCreationHandle? = nil
    ) -> Bool {
        if requireWorkspaceMatch {
            // A storage move can preserve every session/binding identity. The completed write
            // only acknowledges the placement captured from the workspace passed to its saver.
            guard let workspace = composition?.workspace(),
                  workspace.id == token.workspaceID,
                  sessionSaveWorkspaceDirectoryPath(for: workspace) == token.workspaceDirectoryPath
            else { return false }
        }
        guard let session = sessions[token.tabID] else { return false }
        return token.matches(session, creationHandle: creationHandle)
    }

    private func requestFreshSaveForCurrentOwner(
        sessionID: UUID,
        fallbackSession: TabSession
    ) {
        let currentOwner = currentOwner(for: sessionID)
        if let currentOwner {
            currentOwner.isDirty = true
            queue.requestFollowUp(sessionID: sessionID)
        } else if fallbackSession.activeAgentSessionID == sessionID {
            fallbackSession.isDirty = true
            queue.requestFollowUp(sessionID: sessionID)
        }
    }

    private func detachedFinalSaveFailure(for session: AgentTabSession) -> DetachedFinalSaveFailure? {
        guard let failure = detachedFinalSaveFailures[session.tabID], session.isDirty, !session.runState.isActive,
              session.lastTerminalCommitRevision == failure.terminal,
              scope?.originatingWriter(identity: failure.writer, session: session) != nil
        else { return nil }
        return failure
    }

    /// A passive settlement signal may transfer a known failure, but never starts a save.
    package func retainDetachedFinalSaveFailureIfReady() {
        guard !detachedFinalSaveFailures.isEmpty, let retainDetachedFinalSaveFailure, let scope,
              scope.executableHostHandle != nil, !scope.isRetiring, scope.saveQueue.inFlightSessionIDs.isEmpty,
              scope.sessions.values.allSatisfy({ !scope.presentation.hasPresenter(for: $0) && scope.settlement(for: $0).canJoinHostDrain })
        else { return }
        for session in scope.sessions.values {
            guard let failure = detachedFinalSaveFailure(for: session),
                  let writer = scope.originatingWriter(identity: failure.writer, session: session), writer.isCurrent else { continue }
            retainDetachedFinalSaveFailure(failure.message, writer)
            return
        }
    }

    package func scheduleSave(for tabID: UUID) {
        guard composition?.isSuppressed() == false else { return }
        guard let session = sessions[tabID], session.creationState == nil,
              detachedFinalSaveFailure(for: session) == nil else { return }
        session.saveRequestGeneration &+= 1
        guard !session.isInstallingHandoffWorktreeBindings else {
            // Handoff saves the destination explicitly once its inherited bindings are installed.
            session.saveDebounceTask?.cancel()
            session.saveDebounceTask = nil
            return
        }
        #if DEBUG
            let replacedPendingSave = session.saveDebounceTask != nil
            perfRecorder.increment("save.schedule", tabID: tabID)
            if replacedPendingSave {
                perfRecorder.increment("save.schedule.replaced", tabID: tabID)
            }
            perfRecorder.event("save.schedule", tabID: tabID, fields: ["replaced": String(replacedPendingSave), "dirty": String(session.isDirty)])
        #endif
        session.saveDebounceTask?.cancel()
        let capturedScope = scope
        let binding = session.persistentSessionBindingIdentity
        let transition = session.bindingTransitionGeneration
        let requestID = UUID()
        session.saveDebounceRequestID = requestID
        session.saveDebounceTask = Task { [self, session, capturedScope] in
            defer {
                if session.saveDebounceRequestID == requestID {
                    session.saveDebounceRequestID = nil
                    session.saveDebounceTask = nil
                }
            }
            do { try await debounce() } catch { return }
            guard !Task.isCancelled, capturedScope?.sessions[tabID] === session,
                  !session.isInstallingHandoffWorktreeBindings else { return }
            guard session.persistentSessionBindingIdentity == binding,
                  session.bindingTransitionGeneration == transition
            else {
                // Requalification of the same live object must not lose a coalesced save.
                // The new timer captures the new incarnation, but a recycled tab's different
                // object never inherits this predecessor's request. Admission still applies.
                if session.isDirty { scheduleSave(for: session) }
                return
            }
            guard detachedFinalSaveFailure(for: session) == nil else { return }
            // The debounce follows source changes. A timed flush can still be waiting
            // for a live refresh and will schedule its own save when that text lands.
            _ = await saveSessionCore(for: tabID, trigger: .debounce)
        }
    }

    /// Schedules persistence only while the supplied object is still the live
    /// owner of its tab identifier. Stale predecessors must not save successors.
    package func scheduleSave(for session: TabSession) {
        guard sessions[session.tabID] === session else { return }
        scheduleSave(for: session.tabID)
    }

    package func scheduleSaveForCommandOutput(session: TabSession, minInterval: TimeInterval = 5.0) {
        guard sessions[session.tabID] === session else { return }
        scheduleSaveForCommandOutput(tabID: session.tabID, minInterval: minInterval)
    }

    package func scheduleSaveForCommandOutput(tabID: UUID, minInterval: TimeInterval = 5.0) {
        guard let session = sessions[tabID] else { return }
        let now = Date()
        if let lastSaveAt = session.lastCommandOutputSaveAt,
           now.timeIntervalSince(lastSaveAt) < minInterval
        {
            #if DEBUG
                perfRecorder.increment("save.commandOutput.skipped", tabID: tabID)
                perfRecorder.event(
                    "save.commandOutput.skipped",
                    tabID: tabID,
                    fields: [
                        "elapsed": String(format: "%.2fs", now.timeIntervalSince(lastSaveAt)),
                        "minInterval": String(format: "%.2fs", minInterval)
                    ]
                )
            #endif
            return
        }
        session.lastCommandOutputSaveAt = now
        #if DEBUG
            perfRecorder.increment("save.commandOutput.scheduled", tabID: tabID)
            perfRecorder.event("save.commandOutput.scheduled", tabID: tabID, fields: ["minInterval": String(format: "%.2fs", minInterval)])
        #endif
        scheduleSave(for: tabID)
    }

    @discardableResult
    package func saveSession(
        for tabID: UUID, writer expectation: WriterExpectation = .currentOwner,
        operationIsCurrent: (() -> Bool)? = nil, observingPhase: ((RequiredSavePhase) -> Void)? = nil
    ) async -> AgentSessionSaveResult {
        switch await saveSessionCore(for: tabID, writer: expectation, operationIsCurrent: operationIsCurrent, observingPhase: observingPhase) {
        case .durablySaved:
            .saved
        case .notRequired:
            .notRequired
        case let .deferred(message):
            .deferred(message)
        case let .failed(failure):
            .failed(failure)
        }
    }

    package typealias SessionCreationSave = AgentSessionCreationSave

    package func saveSessionCore(
        for tabID: UUID, creationSave: SessionCreationSave? = nil,
        writer expectation: WriterExpectation = .currentOwner,
        trigger: SaveTrigger = .explicit,
        operationIsCurrent: (() -> Bool)? = nil, observingPhase: ((RequiredSavePhase) -> Void)? = nil
    ) async -> AgentSessionSaveCoreResult {
        #if DEBUG
            let diagnosticsStartMS = perfRecorder.timestampMSIfEnabled()
            perfRecorder.increment("save.session.invoked", tabID: tabID)
        #endif
        guard permits(expectation, tabID: tabID) else {
            return .deferred("The originating writer changed before persistence.")
        }
        let composition = composition
        guard composition != nil else { return .deferred("The runtime persistence composition is unavailable.") }
        guard let session = sessions[tabID] else {
            #if DEBUG
                perfRecorder.event("save.session.skipped", tabID: tabID, fields: ["reason": "missing"])
            #endif
            return .notRequired
        }
        var effectiveCreationSave = creationSave
        /// The canonical read can suspend. Reuse the save owner's admission rules at each
        /// storage boundary; these are not fresh command admission or cleanup authority.
        func admissionFailure() -> AgentSessionSaveCoreResult? {
            guard operationIsCurrent?() != false, permits(expectation, tabID: tabID) else {
                return .deferred("The originating writer changed before persistence.")
            }
            guard composition?.isSuppressed() == false || composition?.bypassesSuppression() == true else {
                return .notRequired
            }
            if composition?.isPreparedSavedHost() == true,
               let id = session.activeAgentSessionID, scope?.store.deletionStatus(id) != .live
            {
                return .deferred("The saved target is being deleted or has been deleted; its retired runtime cannot write it back.")
            }
            if scope?.appDelegate?.providerSwitchBlocksSave(for: session) == true {
                return .deferred(AgentSessionLinkSendFailure.targetBusy.rawValue)
            }
            if let refusal = composition?.saveAdmission(session) { return .deferred(refusal) }
            if let handle = effectiveCreationSave?.handle {
                guard handle.session === session, composition?.creationIsCurrent(handle) == true,
                      session.creationHandleIsCurrent(handle)
                else { return .deferred("The session creation owner changed before persistence.") }
            } else if let message = session.restorationAdmissionFailureMessage {
                return .failed(.init(operation: .save, tabID: tabID, message: message))
            }
            guard !session.isInstallingHandoffWorktreeBindings else {
                return .deferred("Handoff is still preparing this chat's worktree execution location.")
            }
            return nil
        }
        let deltaOwner = trigger == .explicit && !session.pendingAssistantDelta.isEmpty
            ? scope?.membership(of: session) : nil
        if let failure = admissionFailure() { return failure }
        // A fired timer may be suspended behind the display worker. An explicit save
        // must include its bytes even if the last committed source is still clean.
        if trigger == .explicit, !session.pendingAssistantDelta.isEmpty {
            guard let scope, let owner = deltaOwner, owner.isCurrent else {
                return .deferred("The session changed before buffered text could be saved.")
            }
            session.flushPendingAssistantDelta(in: scope, presentation: scope.presentation)
            // Publishing the delta can synchronously rebind the tab or install a successor.
            if let failure = admissionFailure() { return failure }
            guard owner.isCurrent, session.pendingAssistantDelta.isEmpty else {
                return .deferred("The session changed while applying buffered text.")
            }
        }
        guard session.isDirty || session.activeAgentSessionID == nil else {
            #if DEBUG
                perfRecorder.event("save.session.skipped", tabID: tabID, fields: ["reason": "clean"])
            #endif
            return .notRequired
        }
        let hasConversationContent = !session.items.isEmpty || !session.transcript.turns.isEmpty || session.runState.isActive || session.hasPendingQuestionUI || session.pendingApproval != nil || session.hasPendingCodexHookReviewWait || session.pendingPermissionsRequest != nil || session.pendingApplyEditsReview != nil || session.pendingWorktreeMergeReview != nil || session.worktreeMergeOperations.contains { $0.status.isActive }
        if session.activeAgentSessionID == nil, !hasConversationContent {
            return .notRequired
        }
        guard let admission = composition?.admitBinding(session) else {
            return .failed(.init(operation: .save, tabID: tabID, message: "A required session binding could not be established."))
        }
        let sessionID = admission.sessionID
        if let creation = admission.creation { effectiveCreationSave = .configured(creation) }
        let saveQueue = queue
        let admitted = saveQueue.begin(sessionID: sessionID)
        // An explicit flush supersedes the current write even if it has to queue.
        // A coalesced timer already advanced the generation when its edit was scheduled.
        if admitted || trigger == .explicit {
            session.saveRequestGeneration &+= 1
        }
        guard admitted else {
            return .deferred("A save for this session is already in flight.")
        }
        let creationOwnerID = effectiveCreationSave?.handle.ownerID
        if let creationOwnerID { session.activeCreationSaveOwnerID = creationOwnerID }
        defer {
            if let creationOwnerID, session.activeCreationSaveOwnerID == creationOwnerID {
                session.activeCreationSaveOwnerID = nil
            }
            defer { scope?.noteSettlementChanged() }
            if saveQueue.finish(sessionID: sessionID) {
                if let currentOwner = currentOwner(for: sessionID) {
                    scheduleSave(for: currentOwner.tabID)
                } else if sessions[tabID] === session,
                          session.activeAgentSessionID == sessionID
                {
                    scheduleSave(for: tabID)
                }
            }
        }
        // Queue admission and its completion owner precede the first suspension, including
        // required/configured saves which temporarily preserve the owner's debounce task.
        guard let membership = scope?.membership(of: session) else {
            return .deferred("The originating writer changed before persistence.")
        }
        // A rejected first save must not leave the current chat preparing forever.
        // Once sealed, a failed write keeps the original stamp for Retry Saving.
        defer {
            if case let .configured(handle)? = effectiveCreationSave, case .preparing? = session.creationState?.phase,
               membership.isCurrent, permits(expectation, tabID: tabID), self.composition?.creationIsCurrent(handle) == true
            {
                session.failCreationPreparation(handle, message: "Couldn’t finish preparing this chat. Start a new session.")
            }
        }
        let workspace = await composition?.readWorkspace()
        guard membership.isCurrent else {
            return .deferred("The originating writer changed before persistence.")
        }
        if let failure = admissionFailure() { return failure }
        guard let workspace else {
            return .failed(.init(operation: .save, tabID: tabID, message: "Active workspace is unavailable."))
        }
        let preparation = await AgentSessionTranscriptRefreshRuntime.prepareSaveAsync(
            for: session,
            isActiveOwnedForSave: { [self] in presentation?.isActivelyPresenting(session) == true },
            scope: scope,
            perfRecorder: perfRecorder, diagnosticPresentationID: { [self] in perfRecorder.shortID(presentation?.currentTabID()) },
            admissionIsCurrent: { membership.isCurrent && admissionFailure() == nil },
            didRefreshDerivedState: { [self] session in
                presentation?.didRefreshDerivedState(session)
                scope?.presentation.transcriptSnapshotChanged(session)
            }
        )
        guard membership.isCurrent, let preparation else {
            return .deferred("The originating writer changed before persistence.")
        }
        if let failure = admissionFailure() { return failure }
        let persistableSnapshot = preparation.snapshot
        let shouldRefreshAfterPreparation = preparation.shouldRefreshPresentation
        if shouldRefreshAfterPreparation {
            // Only refresh sessions that can publish active bindings now. Inactive
            // persistence-only saves must not feed back into UI projection work.
            if presentation?.isActivelyPresenting(session) == true {
                #if DEBUG
                    perfRecorder.increment("save.session.innerRefresh", tabID: tabID)
                    perfRecorder.event("save.session.innerRefresh", tabID: tabID)
                #endif
                presentation?.requestRefresh(session)
            } else {
                #if DEBUG
                    perfRecorder.increment("save.session.innerRefreshSkippedInactive", tabID: tabID)
                    perfRecorder.event(
                        "save.session.innerRefreshSkipped",
                        tabID: tabID,
                        fields: [
                            "reason": "inactiveTab",
                            "currentTabID": perfRecorder.shortID(presentation?.currentTabID())
                        ]
                    )
                #endif
            }
        }

        // Build the persisted session only for the binding generation captured below.
        let canonicalItemCount = persistableSnapshot.canonicalVisibleRowCount
        func displayName(in workspace: any AgentSessionWorkspaceTarget) -> String {
            if let pending = session.unpublishedCarrier, pending.ownerID == creationOwnerID {
                return composition?.canonicalDisplayName?(workspace, tabID)
                    ?? AgentSessionRestoreSupport.normalizedSessionTitle(pending.displayName)
            }
            return composition?.displayName(for: tabID, in: workspace) ?? AgentSessionRestoreSupport.normalizedSessionTitle(nil)
        }
        let sessionName = displayName(in: workspace)
        var lastValidatedWorkspace = workspace
        let agentSession = AgentSessionPayloadBuilder.makePayload(
            session: session, sessionID: sessionID, workspaceID: workspace.id,
            name: sessionName, snapshot: persistableSnapshot
        )
        guard let saveToken = makeSaveCommitToken(for: session, workspace: workspace),
              saveToken.sourceItemsRevision == preparation.sourceItemsRevision,
              isSaveCommitTokenCurrent(saveToken, requireWorkspaceMatch: composition?.canonicalStorage == nil, creationHandle: effectiveCreationSave?.handle)
        else {
            if operationIsCurrent?() != false, permits(expectation, tabID: tabID) {
                requestFreshSaveForCurrentOwner(sessionID: sessionID, fallbackSession: session)
            }
            return .deferred("The session or its storage location changed before persistence could commit.")
        }

        guard case let .unique(writer) = scope?.resolveWriter(
            workspaceID: workspace.id, sessionID: sessionID
        ), writer.session === session else {
            // Unknown placement and conflicting identities are not transient save retries.
            // Keep dirty state and fail required flushes honestly; do not guess a workspace,
            // bypass writer admission, or spin a debounce loop while the conflict remains.
            return .deferred("The session does not have a unique runtime writer for this workspace.")
        }
        if case let .exact(expected) = expectation {
            guard expected.identity == writer.identity, expected.session === writer.session,
                  permits(expectation, tabID: tabID)
            else {
                return .deferred("The originating writer changed before persistence could commit.")
            }
        }
        let terminalAtSave = session.runState.isActive ? nil : session.lastTerminalCommitRevision
        let preparedWrite: AgentSessionSaveRuntime.PreparedWrite
        do {
            preparedWrite = try await AgentSessionSaveRuntime.prepare(
                payload: agentSession, session: session, creation: effectiveCreationSave
            )
        } catch {
            return .failed(.init(operation: .save, tabID: tabID, message: error.localizedDescription))
        }
        do {
            let outcome = try await AgentSessionSaveRuntime.commit(
                preparedWrite,
                workspace: workspace,
                canonicalItemCount: canonicalItemCount,
                writer: writer,
                token: saveToken,
                storageIsCurrent: { [self] in
                    guard let current = await composition?.readWorkspace(withID: workspace.id),
                          current.id == workspace.id, admissionFailure() == nil,
                          isSaveCommitTokenCurrent(saveToken, requireWorkspaceMatch: composition?.canonicalStorage == nil, creationHandle: effectiveCreationSave?.handle)
                    else { return false }
                    guard WorkspaceSessionSidecarMigration.workspaceDirectory(
                        for: current, root: AgentSessionDataService.defaultWorkspaceRootURL()
                    ).standardizedFileURL.path == saveToken.workspaceDirectoryPath,
                        composition?.canonicalDisplayName == nil || displayName(in: current) == sessionName
                    else { return false }
                    lastValidatedWorkspace = current
                    return true
                },
                currentName: { displayName(in: lastValidatedWorkspace) },
                observingPhase: observingPhase,
                saver: saver
            )
            let receipt: AgentSessionSaveRuntime.Receipt
            switch outcome {
            case let .deferred(message, requestFreshSave):
                // A stale exact operation cannot dirty or request a retry through its successor.
                // Independently queued owner saves still drain through the existing queue defer.
                if requestFreshSave, operationIsCurrent?() != false, permits(expectation, tabID: tabID) {
                    requestFreshSaveForCurrentOwner(sessionID: sessionID, fallbackSession: session)
                }
                return .deferred(message)
            case let .committed(committed):
                receipt = committed
            }
            guard permits(expectation, tabID: tabID) else {
                return .deferred("The originating writer changed after persistence committed.")
            }
            if let presentation {
                presentation.didCommit(session, receipt, canonicalItemCount)
            } else {
                scope?.presentation.sessionSaveCommitted(session, receipt: receipt, canonicalItemCount: canonicalItemCount)
            }
            #if DEBUG
                if let diagnosticsStartMS {
                    perfRecorder.event(
                        "save.session.complete",
                        tabID: tabID,
                        fields: [
                            "duration": perfRecorder.formatElapsedMS(since: diagnosticsStartMS),
                            "itemCount": String(canonicalItemCount)
                        ]
                    )
                }
            #endif
            writer.scope.store.publishIndexCommit(receipt, writer: writer, count: canonicalItemCount)
            let durableBindingToken = receipt.binding
            guard permits(expectation, tabID: tabID), session.currentRestorationBindingToken == durableBindingToken else {
                if operationIsCurrent?() != false, permits(expectation, tabID: tabID) {
                    requestFreshSaveForCurrentOwner(sessionID: sessionID, fallbackSession: session)
                }
                return .deferred("The session binding changed after persistence committed.")
            }
            detachedFinalSaveFailures.removeValue(forKey: tabID)
            observingPhase?(.durablySaved(durableBindingToken))
            return .durablySaved(durableBindingToken)
        } catch {
            #if DEBUG
                perfRecorder.event("save.session.error", tabID: tabID, fields: ["error": String(describing: error)])
            #endif
            let failure = AgentSessionPersistenceFailure(
                operation: .save,
                tabID: tabID,
                message: String(describing: error)
            )
            print("[AgentSessionPersistenceRuntime] Failed to save session: \(failure.message)")
            if retainDetachedFinalSaveFailure != nil, !Task.isCancelled, writer.isCurrent, let scope,
               !scope.isRetiring, !scope.presentation.hasPresenter(for: session),
               let terminal = terminalAtSave, session.lastTerminalCommitRevision == terminal, !session.runState.isActive,
               isSaveCommitTokenCurrent(saveToken, requireWorkspaceMatch: false, creationHandle: effectiveCreationSave?.handle)
            {
                detachedFinalSaveFailures[tabID] = .init(writer: writer.identity, terminal: terminal, message: failure.message)
            }
            return .failed(failure)
        }
    }

    package func waitForInFlightSave(sessionID: UUID) async {
        await queue.waitForInFlightSave(sessionID: sessionID)
    }

    package func flushSave(for tabID: UUID) async {
        guard let session = sessions[tabID] else { return }
        session.saveDebounceTask?.cancel()
        _ = await saveSession(for: tabID)
    }

    /// Internal rather than private because the cross-session send transaction uses required
    /// persistence as its delivery linearization point: the attributed row must be durable before a
    /// provider turn starts, and a debounced `scheduleSave` cannot provide that guarantee.
    package func flushSaveRequired(
        writer: AgentSessionRuntimeStore.Writer,
        observingSavePhase: ((RequiredSavePhase) -> Void)? = nil
    ) async -> Result<Void, AgentSessionPersistenceFailure> {
        await flushSaveRequired(
            for: writer.binding.tabID, workspaceID: writer.identity.workspaceID,
            writer: .exact(writer), observingSavePhase: observingSavePhase
        )
    }

    /// Bound tab ingress must capture its writer before callbacks or queue suspension.
    /// Missing and unbound tabs retain their existing no-obligation/creation policy until
    /// those callers move to explicit classification and binding admission.
    private func requiredSaveExpectation(
        _ requested: WriterExpectation, tabID: UUID, workspaceID: UUID
    ) -> WriterExpectation? {
        guard case .currentOwner = requested, let session = sessions[tabID],
              let sessionID = session.activeAgentSessionID else { return requested }
        guard let scope,
              case let .unique(writer) = scope.resolveWriter(workspaceID: workspaceID, sessionID: sessionID),
              writer.scope === scope, writer.session === session else { return nil }
        return .exact(writer)
    }

    /// Removal may discard a clean local projection without asking an unowned writer to
    /// acknowledge durability. This is not a save result and must be rechecked after awaits.
    package func canRemoveWithoutRequiredSave(for tabID: UUID, workspaceID: UUID) -> Bool {
        guard let session = sessions[tabID], let sessionID = session.activeAgentSessionID,
              !session.isDirty, session.pendingAssistantDelta.isEmpty, session.saveDebounceTask == nil, session.saveDebounceRequestID == nil,
              session.creationState == nil, !session.bindingTransitionInProgress,
              !session.isInstallingHandoffWorktreeBindings, session.persistedLoadTask == nil,
              requiredSaveExpectation(.currentOwner, tabID: tabID, workspaceID: workspaceID) == nil
        else { return false }
        return !queue.hasPendingSave(sessionID: sessionID)
    }

    package func flushSaveRequired(
        for tabID: UUID,
        workspaceID: UUID,
        writer requestedExpectation: WriterExpectation = .currentOwner,
        admissionIsCurrent: (() -> Bool)? = nil, operationIsCurrent: (() -> Bool)? = nil,
        observingSavePhase: ((RequiredSavePhase) -> Void)? = nil
    ) async -> Result<Void, AgentSessionPersistenceFailure> {
        guard admissionIsCurrent?() != false, operationIsCurrent?() != false else {
            return .failure(.init(operation: .save, tabID: tabID, message: "The target binding changed before required persistence."))
        }
        let entrySession = sessions[tabID]
        let entryExpectation = requiredSaveExpectation(requestedExpectation, tabID: tabID, workspaceID: workspaceID)
        observingSavePhase?(.beforeWrite)
        guard let retainedScope = scope, composition != nil else {
            return .failure(.init(operation: .save, tabID: tabID, message: "The runtime persistence owner is unavailable."))
        }
        defer { withExtendedLifetime(retainedScope) {} }
        guard let expectation = entryExpectation else {
            return .failure(.init(operation: .save, tabID: tabID, message: "The session does not have a unique runtime writer for this workspace."))
        }
        if case .currentOwner = expectation {
            guard sessions[tabID] === entrySession, entrySession?.activeAgentSessionID == nil else {
                return .failure(.init(operation: .save, tabID: tabID, message: "The session binding changed before required persistence."))
            }
        }
        guard permits(expectation, tabID: tabID) else {
            return .failure(.init(operation: .save, tabID: tabID, message: "The originating writer changed before required persistence."))
        }
        guard let capturedSession = sessions[tabID] else { return .success(()) }
        let capturedBinding = capturedSession.persistentSessionBindingIdentity
        let capturedRestorationToken = capturedSession.currentRestorationBindingToken
        if let message = capturedSession.restorationAdmissionFailureMessage {
            return .failure(.init(operation: .save, tabID: tabID, message: message))
        }
        if case .currentOwner = expectation { capturedSession.saveDebounceTask?.cancel() }

        if let sessionID = capturedSession.activeAgentSessionID {
            while queue.inFlightSessionIDs.contains(sessionID) {
                // Deadline-scoped removal must not join another writer's unbounded drain.
                guard operationIsCurrent == nil else {
                    return .failure(.init(operation: .save, tabID: tabID, message: "A save for this session is already in flight."))
                }
                await waitForInFlightSave(sessionID: sessionID)
            }
        }

        guard composition?.workspaceID == workspaceID else {
            return .failure(.init(
                operation: .save,
                tabID: tabID,
                message: "The owning workspace changed during required persistence."
            ))
        }
        guard permits(expectation, tabID: tabID), sessions[tabID] === capturedSession,
              capturedSession.persistentSessionBindingIdentity == capturedBinding,
              capturedSession.currentRestorationBindingToken == capturedRestorationToken,
              capturedSession.restorationAdmissionFailureMessage == nil
        else {
            return .failure(.init(
                operation: .save,
                tabID: tabID,
                message: "The live session owner changed during required persistence."
            ))
        }

        // Archive admission can expire while the writer is still current. Leave the
        // independent debounce alone rather than inheriting its save obligation.
        if case let .exact(writer) = expectation, operationIsCurrent == nil {
            return await withPreservedOwnerDebounce(for: capturedSession, writer: writer) {
                await finishRequiredSave(for: tabID, session: capturedSession, writer: expectation, operationIsCurrent: operationIsCurrent, observingSavePhase: observingSavePhase)
            }
        }
        return await finishRequiredSave(for: tabID, session: capturedSession, writer: expectation, operationIsCurrent: operationIsCurrent, observingSavePhase: observingSavePhase)
    }

    /// Call after the in-flight wait and exact-owner guard, without suspending before the
    /// operation reaches saveSessionCore's queue admission. Preserve an independently pending
    /// ordinary save, never invent a retry on behalf of a stale exact operation.
    private func withPreservedOwnerDebounce<Value>(
        for session: TabSession, writer: AgentSessionRuntimeStore.Writer,
        operation: () async -> Value
    ) async -> Value {
        let binding = session.persistentSessionBindingIdentity
        let hadPendingDebounce = session.saveDebounceRequestID != nil
            && session.saveDebounceTask?.isCancelled == false
        session.saveDebounceTask?.cancel()
        session.saveDebounceTask = nil
        session.saveDebounceRequestID = nil
        defer {
            if hadPendingDebounce, !permits(.exact(writer), tabID: session.tabID),
               sessions[session.tabID] === session, session.persistentSessionBindingIdentity == binding,
               session.isDirty, session.saveDebounceRequestID == nil
            {
                scheduleSave(for: session)
            }
        }
        return await operation()
    }

    /// Receipt-based ingress captures the writer synchronously; all awaited work retains it.
    /// A creation handle is not permission to resolve a different writer after queueing.
    package func commitConfiguredCreation(_ handle: AgentSessionCreationHandle) async -> AgentSessionSaveCoreResult {
        guard let scope,
              case let .unique(writer) = scope.resolveWriter(
                  workspaceID: handle.workspaceID, sessionID: handle.bindingToken.bindingIdentity.sessionID
              ), writer.scope === scope
        else {
            return .deferred("The session does not have a unique runtime writer for this workspace.")
        }
        return await commitConfiguredCreation(handle, writer: writer)
    }

    package func commitConfiguredCreation(
        _ handle: AgentSessionCreationHandle, writer: AgentSessionRuntimeStore.Writer
    ) async -> AgentSessionSaveCoreResult {
        let session = handle.session
        guard writer.session === session, writer.restoration == handle.bindingToken,
              writer.identity.workspaceID == handle.workspaceID,
              permits(.exact(writer), tabID: session.tabID), composition?.creationIsCurrent(handle) == true
        else { return .deferred("The session creation owner changed.") }
        if session.hasConfiguredCreationReceipt(handle) {
            return .durablySaved(handle.bindingToken)
        }
        guard !Task.isCancelled, session.creationHandleIsCurrent(handle) else {
            session.failCreationPreparation(handle, message: "Initial session creation was cancelled or replaced.")
            return .deferred("Initial session creation was cancelled or replaced.")
        }
        while queue.inFlightSessionIDs.contains(writer.identity.sessionID) {
            await waitForInFlightSave(sessionID: writer.identity.sessionID)
            guard !Task.isCancelled, permits(.exact(writer), tabID: session.tabID),
                  composition?.creationIsCurrent(handle) == true
            else { return .deferred("Initial session creation changed while an earlier save completed.") }
            if session.hasConfiguredCreationReceipt(handle) {
                return .durablySaved(handle.bindingToken)
            }
            guard session.creationHandleIsCurrent(handle) else {
                return .deferred("Initial session creation changed while an earlier save completed.")
            }
        }
        guard permits(.exact(writer), tabID: session.tabID),
              session.currentRestorationBindingToken == handle.bindingToken,
              composition?.creationIsCurrent(handle) == true
        else { return .deferred("The originating writer changed before persistence.") }
        let result = await withPreservedOwnerDebounce(for: session, writer: writer) {
            session.isDirty = true
            return await saveSessionCore(for: session.tabID, creationSave: .configured(handle), writer: .exact(writer))
        }
        guard case let .durablySaved(token) = result else { return result }
        guard token == handle.bindingToken, permits(.exact(writer), tabID: session.tabID),
              composition?.creationIsCurrent(handle) == true, session.hasConfiguredCreationReceipt(handle)
        else { return .deferred("The session creation owner changed after persistence.") }
        #if DEBUG
            await test_afterConfiguredCreationAcknowledgement?(handle)
        #endif
        // Cancellation alone after acknowledgement does not erase the persistence fact. Loss of
        // the exact writer still refuses this operation, even if the same object reacquires it.
        guard permits(.exact(writer), tabID: session.tabID), composition?.creationIsCurrent(handle) == true,
              session.hasConfiguredCreationReceipt(handle)
        else { return .deferred("The saved session was replaced before completion.") }
        return .durablySaved(token)
    }

    private func finishRequiredSave(
        for tabID: UUID, session capturedSession: TabSession, writer expectation: WriterExpectation,
        operationIsCurrent: (() -> Bool)?, observingSavePhase: ((RequiredSavePhase) -> Void)?
    ) async -> Result<Void, AgentSessionPersistenceFailure> {
        let result = await saveSession(for: tabID, writer: expectation, operationIsCurrent: operationIsCurrent, observingPhase: observingSavePhase)
        guard permits(expectation, tabID: tabID) else {
            return .failure(.init(operation: .save, tabID: tabID, message: "The originating writer changed during required persistence."))
        }
        switch result {
        case .saved:
            guard !capturedSession.isDirty, capturedSession.pendingAssistantDelta.isEmpty else {
                return .failure(.init(
                    operation: .save,
                    tabID: tabID,
                    message: "The session changed while required persistence was committing."
                ))
            }
            return .success(())
        case .notRequired:
            // Suppression can skip a dirty save. An exact-writer caller requires an
            // acknowledgment, not merely the absence of an attempted write. Remaining
            // unbound/missing tab ingress keeps its legacy notRequired behavior until callers
            // classify no-persistence obligations and binding admission explicitly.
            if case .exact = expectation {
                guard !capturedSession.isDirty, capturedSession.pendingAssistantDelta.isEmpty,
                      capturedSession.qualifiedRestorationReadiness.isAuthoritative,
                      capturedSession.restorationAdmissionFailureMessage == nil
                else {
                    return .failure(.init(
                        operation: .save,
                        tabID: tabID,
                        message: "Required persistence was skipped without a clean, restored session."
                    ))
                }
            }
            return .success(())
        case let .deferred(message):
            return .failure(.init(operation: .save, tabID: tabID, message: message))
        case let .failed(failure):
            return .failure(failure)
        }
    }
}
