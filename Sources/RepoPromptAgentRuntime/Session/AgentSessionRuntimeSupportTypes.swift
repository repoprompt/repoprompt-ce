import CryptoKit
import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptVCS

package struct AgentComposerSubmitTarget: Equatable {
    package enum Route: String, Equatable {
        case existingAgentSession
        case createAgentSessionFromSourceTab
    }

    package let tabID: UUID
    package let route: Route
    package let expectedSourceTabSessionIdentity: ObjectIdentifier
    package let expectedSourceAgentSessionID: UUID?
    package let expectedPersistentBindingIdentity: AgentPersistentSessionBindingIdentity?
    package let expectedBindingTransitionGeneration: UInt64
    // Exact freshness guards for unlinked first-send targets. For an existing
    // persistent session, ordinary Send routes against live state. An explicit
    // steering shortcut only targets the run and attempt the user saw.
    package let expectedRunState: AgentSessionRunState
    package let expectedRunID: UUID?
    package let expectedRunAttemptID: UUID?
    package let expectedCodexTurn: CodexAuthoritativeTurnIdentity?
    /// One-shot render identity claimed before submission performs any async work.
    package let expectedSubmissionToken: UUID
    package let expectedInitialStartLocation: AgentInitialStartLocation?
    /// Persistent targets capture the writer incarnation as well as the binding generation.
    package var expectedWriterIdentity: AgentSessionRuntimeStore.WriterIdentity?

    package init(
        tabID: UUID,
        route: Route,
        expectedSourceTabSessionIdentity: ObjectIdentifier,
        expectedSourceAgentSessionID: UUID?,
        expectedPersistentBindingIdentity: AgentPersistentSessionBindingIdentity?,
        expectedBindingTransitionGeneration: UInt64,
        expectedRunState: AgentSessionRunState,
        expectedRunID: UUID?,
        expectedRunAttemptID: UUID?,
        expectedSubmissionToken: UUID,
        expectedInitialStartLocation: AgentInitialStartLocation?,
        expectedWriterIdentity: AgentSessionRuntimeStore.WriterIdentity? = nil,
        expectedCodexTurn: CodexAuthoritativeTurnIdentity? = nil
    ) {
        self.tabID = tabID
        self.route = route
        self.expectedSourceTabSessionIdentity = expectedSourceTabSessionIdentity
        self.expectedSourceAgentSessionID = expectedSourceAgentSessionID
        self.expectedPersistentBindingIdentity = expectedPersistentBindingIdentity
        self.expectedBindingTransitionGeneration = expectedBindingTransitionGeneration
        self.expectedRunState = expectedRunState
        self.expectedRunID = expectedRunID
        self.expectedRunAttemptID = expectedRunAttemptID
        self.expectedCodexTurn = expectedCodexTurn
        self.expectedSubmissionToken = expectedSubmissionToken
        self.expectedInitialStartLocation = expectedInitialStartLocation
        self.expectedWriterIdentity = expectedWriterIdentity
    }
}

package struct AgentComposerSubmitAttempt: Equatable {
    package let id: UUID
    package let target: AgentComposerSubmitTarget
    package let inputRevision: UInt64
    package let noticeRevision: UInt64
    /// An external editor has its own draft even when its text happens to equal
    /// the session composer's. Only the originating editor can consume that input.
    package enum DraftOrigin: Equatable {
        case session, commandCenter, peerWindow

        /// Command Center imports files into the destination before its first turn.
        /// The peer editor only supplies text and never owns the writer's staged files.
        package var usesSessionAttachments: Bool {
            switch self {
            case .session, .commandCenter: true
            case .peerWindow: false
            }
        }
    }

    package let draftOrigin: DraftOrigin
    package let rawDraftSnapshot: String
    package let requiresActiveSteering: Bool

    package init(
        id: UUID,
        target: AgentComposerSubmitTarget,
        inputRevision: UInt64,
        noticeRevision: UInt64,
        rawDraftSnapshot: String,
        draftOrigin: DraftOrigin = .session,
        requiresActiveSteering: Bool = false
    ) {
        self.id = id
        self.target = target
        self.inputRevision = inputRevision
        self.noticeRevision = noticeRevision
        self.draftOrigin = draftOrigin
        self.rawDraftSnapshot = rawDraftSnapshot
        self.requiresActiveSteering = requiresActiveSteering
    }

    package func permitsDelivery(runID: UUID?, runAttemptID: UUID?, routing: AgentSessionInputRouting) -> Bool {
        guard requiresActiveSteering else { return true }
        return target.expectedRunState == .running && runID != nil && target.expectedRunID == runID
            && target.expectedRunAttemptID == runAttemptID && routing.supportsExplicitSteering
    }

    package var sourceTabID: UUID {
        target.tabID
    }

    package var sourceTabSessionIdentity: ObjectIdentifier {
        target.expectedSourceTabSessionIdentity
    }

    package var capturedSubmissionToken: UUID {
        target.expectedSubmissionToken
    }
}

/// One execution-worktree change a session requested for itself, owned by the exact run attempt
/// whose `manage_worktree` call asked for it.
///
/// Runtime-only: a relaunch drops it, exactly as it drops the origin turn it belongs to.
package struct AgentSelfWorktreeRelocation: Equatable {
    package enum Phase: Equatable {
        /// Recorded during the origin turn; nothing about execution has changed yet.
        case scheduled
        /// The origin turn completed; the idle transition and continuation are in progress.
        case applying
    }

    package let id: UUID
    package let writer: AgentSessionRuntimeStore.WriterIdentity
    package let originRunID: UUID
    package let originRunAttemptID: UUID
    package let previousBindings: [AgentSessionWorktreeBinding]
    package let desiredBindings: [AgentSessionWorktreeBinding]
    /// Captured when the request is recorded. Only an explicit Stop (or a rebind) withdraws it
    /// (`permitsQueuedDelivery`); the switch's own provider retirement is an internal lifecycle
    /// cancellation and must not withdraw the continuation.
    package let stopFence: AgentRunStartStopFence
    package var phase: Phase = .scheduled

    package init(
        id: UUID,
        writer: AgentSessionRuntimeStore.WriterIdentity,
        originRunID: UUID,
        originRunAttemptID: UUID,
        previousBindings: [AgentSessionWorktreeBinding],
        desiredBindings: [AgentSessionWorktreeBinding],
        stopFence: AgentRunStartStopFence,
        phase: Phase = .scheduled
    ) {
        self.id = id
        self.writer = writer
        self.originRunID = originRunID
        self.originRunAttemptID = originRunAttemptID
        self.previousBindings = previousBindings
        self.desiredBindings = desiredBindings
        self.stopFence = stopFence
        self.phase = phase
    }
}

/// The continuation and its originating receipt are one runtime-owned wait, not UI state.
@MainActor
package struct AgentWorktreeMergeReviewWait {
    package let reviewID: UUID
    package let operationID: String
    package let originatingWriter: AgentSessionRuntimeStore.WriterIdentity
    package let runID: UUID?
    package let runAttemptID: UUID?
    package let runStateBeforeReview: AgentSessionRunState
    package let continuation: CheckedContinuation<WorktreeMergeReviewDecision, Never>
    package var timeoutTask: Task<Void, Never>?

    package init(
        reviewID: UUID,
        operationID: String,
        originatingWriter: AgentSessionRuntimeStore.WriterIdentity,
        runID: UUID?,
        runAttemptID: UUID?,
        runStateBeforeReview: AgentSessionRunState,
        continuation: CheckedContinuation<WorktreeMergeReviewDecision, Never>,
        timeoutTask: Task<Void, Never>? = nil
    ) {
        self.reviewID = reviewID
        self.operationID = operationID
        self.originatingWriter = originatingWriter
        self.runID = runID
        self.runAttemptID = runAttemptID
        self.runStateBeforeReview = runStateBeforeReview
        self.continuation = continuation
        self.timeoutTask = timeoutTask
    }
}

package struct AgentRunEpochTransitionIntent: Equatable {
    package let token: UUID
    package let kind: AgentRunEpochTransitionKind
    package let expectedCurrentEpoch: AgentRunTurnEpoch?

    package init(
        token: UUID,
        kind: AgentRunEpochTransitionKind,
        expectedCurrentEpoch: AgentRunTurnEpoch?
    ) {
        self.token = token
        self.kind = kind
        self.expectedCurrentEpoch = expectedCurrentEpoch
    }
}

package struct AgentMCPControlContext: Equatable {
    package let sessionID: UUID
    package let activationID: UUID
    package let writerIdentity: AgentSessionRuntimeStore.WriterIdentity
    package let registration: DomainAgentSessionRegistration
    package var currentEpoch: AgentRunTurnEpoch?
    package var preparedEpoch: AgentRunTurnEpoch?
    package var pendingEpochTransition: AgentRunEpochTransitionIntent?
    package let originatingConnectionID: UUID?
    package let interactionTransport: AgentRunInteractionTransport
    package let suppressUserNotifications: Bool
    package let forceAutoEditEnabled: Bool
    package let autoEditEnabledBeforeOverride: Bool
    /// The task label kind for this MCP-controlled run (e.g. explore, engineer).
    /// Used to customize tool advertisement and system prompts for role-specific behavior.
    package let taskLabelKind: AgentTaskLabelKind?
    package let autoEditOverride: AgentAutoEditOverride?

    package init(
        sessionID: UUID,
        activationID: UUID,
        writerIdentity: AgentSessionRuntimeStore.WriterIdentity,
        registration: DomainAgentSessionRegistration,
        currentEpoch: AgentRunTurnEpoch?,
        preparedEpoch: AgentRunTurnEpoch?,
        pendingEpochTransition: AgentRunEpochTransitionIntent? = nil,
        originatingConnectionID: UUID?,
        interactionTransport: AgentRunInteractionTransport,
        suppressUserNotifications: Bool,
        forceAutoEditEnabled: Bool,
        autoEditEnabledBeforeOverride: Bool,
        taskLabelKind: AgentTaskLabelKind?,
        autoEditOverride: AgentAutoEditOverride?
    ) {
        self.sessionID = sessionID
        self.activationID = activationID
        self.writerIdentity = writerIdentity
        self.registration = registration
        self.currentEpoch = currentEpoch
        self.preparedEpoch = preparedEpoch
        self.pendingEpochTransition = pendingEpochTransition
        self.originatingConnectionID = originatingConnectionID
        self.interactionTransport = interactionTransport
        self.suppressUserNotifications = suppressUserNotifications
        self.forceAutoEditEnabled = forceAutoEditEnabled
        self.autoEditEnabledBeforeOverride = autoEditEnabledBeforeOverride
        self.taskLabelKind = taskLabelKind
        self.autoEditOverride = autoEditOverride
    }

    package func replacingRegistration(_ registration: DomainAgentSessionRegistration) -> Self {
        Self(
            sessionID: sessionID,
            activationID: activationID,
            writerIdentity: writerIdentity,
            registration: registration,
            currentEpoch: currentEpoch,
            preparedEpoch: preparedEpoch,
            pendingEpochTransition: pendingEpochTransition,
            originatingConnectionID: originatingConnectionID,
            interactionTransport: interactionTransport,
            suppressUserNotifications: suppressUserNotifications,
            forceAutoEditEnabled: forceAutoEditEnabled,
            autoEditEnabledBeforeOverride: autoEditEnabledBeforeOverride,
            taskLabelKind: taskLabelKind,
            autoEditOverride: autoEditOverride
        )
    }
}

/// One transient wait, including its originating writer and run. Read projections on the payload
/// are not mutation authority; response and timeout paths must claim this exact record.
@MainActor
package final class AgentInstructionWait {
    package let id: UUID
    package let writer: AgentSessionRuntimeStore.WriterIdentity
    package let runOwnership: AgentRunOwnership?
    package let runID: UUID?
    package let runAttemptID: UUID?
    package let continuation: CheckedContinuation<UserInstructionResponse, Error>
    package var timeoutTask: Task<Void, Never>?
    package var timeoutClaimed = false

    package init(
        id: UUID,
        command: AgentSessionRuntimeStore.Command,
        continuation: CheckedContinuation<UserInstructionResponse, Error>
    ) {
        self.id = id
        writer = command.identity
        let session = command.writer.session
        runOwnership = session.activeRunOwnership
        runID = session.runID
        runAttemptID = session.activeRunAttemptID
        self.continuation = continuation
    }

    package func matchesRun(_ session: AgentTabSession) -> Bool {
        session.persistentSessionBindingIdentity == writer.restoration.bindingIdentity
            && session.activeRunOwnership == runOwnership && session.runID == runID
            && session.activeRunAttemptID == runAttemptID
    }
}

@MainActor
package final class AgentSessionLinkStartedAttempt {
    package let reference: DomainAgentSessionLinkReference
    package let writer: AgentSessionRuntimeStore.WriterIdentity
    package var ownership: AgentRunOwnership?
    package var isRevoked = false

    package init(
        reference: DomainAgentSessionLinkReference,
        writer: AgentSessionRuntimeStore.WriterIdentity
    ) {
        self.reference = reference
        self.writer = writer
    }
}

/// In-memory values only. Persisted session fields and dispatch authorities are unchanged.
package struct AgentPendingHandoffState: Equatable {
    package var payload: String?
    package var createdAt: Date?
    package var sourceItemID: UUID?
    /// True only for a freshly-created handoff tab. Keeps agent selection editable
    /// until the destination tab successfully sends its first real user turn.
    package var defersProviderLockUntilSend: Bool = false
    package var isStagedForSend: Bool = false
    package var awaitsLocalClaudeOverflowInput = false
    /// Durable failure/preparation marker; ordinary send cleanup must never clear it.
    package var executionLocationFailure: String?
    /// Nil retains the existing fork/resume-recovery delivery policy.
    package var providerSwitchDelivery: AgentProviderSwitchDelivery?
    /// Captured by the existing physical fence; never persisted or reused by another dispatch.
    package var providerSwitchDispatch: AgentProviderSwitchPhysicalDispatch?

    package init(
        payload: String? = nil,
        createdAt: Date? = nil,
        sourceItemID: UUID? = nil,
        defersProviderLockUntilSend: Bool = false,
        isStagedForSend: Bool = false,
        awaitsLocalClaudeOverflowInput: Bool = false,
        executionLocationFailure: String? = nil,
        providerSwitchDelivery: AgentProviderSwitchDelivery? = nil,
        providerSwitchDispatch: AgentProviderSwitchPhysicalDispatch? = nil
    ) {
        self.payload = payload
        self.createdAt = createdAt
        self.sourceItemID = sourceItemID
        self.defersProviderLockUntilSend = defersProviderLockUntilSend
        self.isStagedForSend = isStagedForSend
        self.awaitsLocalClaudeOverflowInput = awaitsLocalClaudeOverflowInput
        self.executionLocationFailure = executionLocationFailure
        self.providerSwitchDelivery = providerSwitchDelivery
        self.providerSwitchDispatch = providerSwitchDispatch
    }

    package var hasPayload: Bool {
        guard let payload else { return false }
        return !payload.isEmpty
    }

    package mutating func clearAfterSend() {
        payload = nil
        createdAt = nil
        sourceItemID = nil
        defersProviderLockUntilSend = false
        isStagedForSend = false
        awaitsLocalClaudeOverflowInput = false
        providerSwitchDelivery = nil
        providerSwitchDispatch = nil
    }
}

package struct AgentProviderSwitchPhysicalDispatch: Equatable {
    package let dispatchID: AgentSessionLinkPromptDispatchID?
    package let binding: AgentSessionRestorationBindingToken?
    package let admission: AgentProviderSwitchAdmissionEvidence
    package let acceptedInputID: UUID?
    package let composerAttemptID: UUID?
    package let autoWakeID: UUID?
    package let stopFence: AgentRunStartStopFence
    /// Value identities only: never retains a task, session, controller, or terminal resource.
    package let runOwnership: AgentRunOwnership?
    package let runID: UUID?

    package init(
        dispatchID: AgentSessionLinkPromptDispatchID?,
        binding: AgentSessionRestorationBindingToken?,
        admission: AgentProviderSwitchAdmissionEvidence,
        acceptedInputID: UUID?,
        composerAttemptID: UUID?,
        autoWakeID: UUID?,
        stopFence: AgentRunStartStopFence,
        runOwnership: AgentRunOwnership?,
        runID: UUID?
    ) {
        self.dispatchID = dispatchID
        self.binding = binding
        self.admission = admission
        self.acceptedInputID = acceptedInputID
        self.composerAttemptID = composerAttemptID
        self.autoWakeID = autoWakeID
        self.stopFence = stopFence
        self.runOwnership = runOwnership
        self.runID = runID
    }

    package func bindingDispatch(_ id: AgentSessionLinkPromptDispatchID, runID: UUID) -> Self {
        .init(
            dispatchID: id,
            binding: binding,
            admission: admission,
            acceptedInputID: acceptedInputID,
            composerAttemptID: composerAttemptID,
            autoWakeID: autoWakeID,
            stopFence: stopFence,
            runOwnership: runOwnership,
            runID: runID
        )
    }

    package func associatingRun(_ ownership: AgentRunOwnership) -> Self? {
        guard runOwnership == nil, runID == nil, dispatchID == nil,
              let binding,
              ownership.binding.tabID == binding.bindingIdentity.tabID,
              ownership.binding.persistentSessionID == binding.bindingIdentity.sessionID,
              ownership.binding.persistentBindingGeneration == binding.bindingIdentity.generation,
              ownership.binding.bindingTransitionGeneration == binding.bindingTransitionGeneration
        else { return nil }
        return .init(
            dispatchID: nil,
            binding: binding,
            admission: admission,
            acceptedInputID: acceptedInputID,
            composerAttemptID: composerAttemptID,
            autoWakeID: autoWakeID,
            stopFence: stopFence,
            runOwnership: ownership,
            runID: nil
        )
    }
}

package struct AgentProviderSwitchAdmissionEvidence: Equatable {
    package let writerIdentity: AgentSessionRuntimeStore.WriterIdentity
    package let agent: AgentProviderKind
    package let model: String
    package let catalogWindow: Int?
    package let computerUseArmed: Bool
    package let historyToolAllowed: Bool
    package let inputAlreadyIncludesSupplement: Bool
    package let instructionsDigest: SHA256.Digest

    package init(
        writerIdentity: AgentSessionRuntimeStore.WriterIdentity,
        agent: AgentProviderKind,
        model: String,
        catalogWindow: Int?,
        computerUseArmed: Bool,
        historyToolAllowed: Bool,
        inputAlreadyIncludesSupplement: Bool,
        instructionsDigest: SHA256.Digest
    ) {
        self.writerIdentity = writerIdentity
        self.agent = agent
        self.model = model
        self.catalogWindow = catalogWindow
        self.computerUseArmed = computerUseArmed
        self.historyToolAllowed = historyToolAllowed
        self.inputAlreadyIncludesSupplement = inputAlreadyIncludesSupplement
        self.instructionsDigest = instructionsDigest
    }

    package static func digest(_ strings: [String]) -> SHA256.Digest {
        var hash = SHA256()
        for string in strings {
            hash.update(data: Data("\(string.utf8.count):".utf8))
            hash.update(data: Data(string.utf8))
        }
        return hash.finalize()
    }
}

/// Storage selected for a turn, not the window's workspace when the provider finishes.
package struct AgentSessionAttachmentLocation: Equatable {
    package let workspaceDirectory: URL
    package let retainedRoot: URL?

    package let sessionLocation: WorkspaceSessionLocation?

    package init(workspaceDirectory: URL, retainedRoot: URL?, sessionLocation: WorkspaceSessionLocation? = nil) {
        self.sessionLocation = sessionLocation
        // URL's inferred directory flag can change when the first retention creates a folder.
        // These are directory capabilities even before they exist; freeze that representation
        // rather than treating creation of the same path as a storage-location change.
        self.workspaceDirectory = URL(fileURLWithPath: workspaceDirectory.standardizedFileURL.path, isDirectory: true)
        self.retainedRoot = retainedRoot.map { URL(fileURLWithPath: $0.standardizedFileURL.path, isDirectory: true) }
    }
}

package struct AgentSessionAttachmentPlacement {
    package let location: AgentSessionAttachmentLocation
    package let binding: AgentPersistentSessionBindingIdentity?
    /// The storage owner selected at reservation, not a replacement configuration at completion.
    package let validateLocation: @MainActor (AgentTabSession) async -> Bool
    package let requiresCurrentLocationBeforeIO: Bool

    package init(
        location: AgentSessionAttachmentLocation,
        binding: AgentPersistentSessionBindingIdentity?,
        validateLocation: @escaping @MainActor (AgentTabSession) async -> Bool,
        requiresCurrentLocationBeforeIO: Bool
    ) {
        self.location = location
        self.binding = binding
        self.validateLocation = validateLocation
        self.requiresCurrentLocationBeforeIO = requiresCurrentLocationBeforeIO
    }
}

/// UI-only callbacks. Never authoritative for run lifecycle decisions.
///
/// Authority: presentation projection.
package struct AgentRunPresentationHooks {
    package let setAgentRunActive: (AgentTabSession, Bool) -> Void
    package let requestUIRefresh: (AgentTabSession, Bool) -> Void
    package let notifyAgentTurnComplete: (AgentTabSession) -> Void
    /// Defaulted so hosts and test doubles that predate failure notifications stay source-compatible.
    package var notifyAgentTurnFailed: (AgentTabSession, String?) -> Void = { _, _ in }

    package init(
        setAgentRunActive: @escaping (AgentTabSession, Bool) -> Void,
        requestUIRefresh: @escaping (AgentTabSession, Bool) -> Void,
        notifyAgentTurnComplete: @escaping (AgentTabSession) -> Void,
        notifyAgentTurnFailed: @escaping (AgentTabSession, String?) -> Void = { _, _ in }
    ) {
        self.setAgentRunActive = setAgentRunActive
        self.requestUIRefresh = requestUIRefresh
        self.notifyAgentTurnComplete = notifyAgentTurnComplete
        self.notifyAgentTurnFailed = notifyAgentTurnFailed
    }
}

/// Recovery of queued, undelivered user work when a run settles before
/// delivery (restoring queued steering text back into the host composer).
///
/// Authority: queued-work recovery projection.
package struct AgentQueuedWorkRecoveryHooks {
    package let restoreDraftText: (_ session: AgentTabSession, _ text: String, _ message: String, _ strategy: AgentDraftRestorationStrategy) -> Void
    package var isCurrentSessionBinding: @MainActor (AgentTabSession, AgentRunStartStopFence) -> Bool = { session, fence in
        fence.binding == session.persistentSessionBindingIdentity
    }

    /// Withdraws a run's initial user row whose send was refused by route verification before
    /// any provider dispatch, restoring its text to an empty composer (see
    /// `AgentSessionDraftRuntime.restoreRouteRefusedUnsentTurn`). Recovery does not require a composer.
    package var restoreRouteRefusedUnsentTurn: @MainActor (
        _ session: AgentTabSession,
        _ userItemID: UUID,
        _ message: String
    ) -> Void = { _, _, _ in }

    package init(
        restoreDraftText: @escaping (_ session: AgentTabSession, _ text: String, _ message: String, _ strategy: AgentDraftRestorationStrategy) -> Void,
        isCurrentSessionBinding: @escaping @MainActor (AgentTabSession, AgentRunStartStopFence) -> Bool = { session, fence in
            fence.binding == session.persistentSessionBindingIdentity
        },
        restoreRouteRefusedUnsentTurn: @escaping @MainActor (
            _ session: AgentTabSession,
            _ userItemID: UUID,
            _ message: String
        ) -> Void = { _, _, _ in }
    ) {
        self.restoreDraftText = restoreDraftText
        self.isCurrentSessionBinding = isCurrentSessionBinding
        self.restoreRouteRefusedUnsentTurn = restoreRouteRefusedUnsentTurn
    }
}

/// Host persistence scheduling for session/tab state.
///
/// Authority: persistence projection.
package struct AgentRunPersistenceHooks {
    package let scheduleSave: (AgentTabSession) -> Void

    package init(scheduleSave: @escaping (AgentTabSession) -> Void) {
        self.scheduleSave = scheduleSave
    }
}
