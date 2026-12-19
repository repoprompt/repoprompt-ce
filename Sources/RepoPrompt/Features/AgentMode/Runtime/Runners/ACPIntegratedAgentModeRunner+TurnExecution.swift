import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

@MainActor
extension ACPIntegratedAgentModeRunner {
    func runPromptTurn(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        initialUserMessage: String = "",
        initialMessageForRun: String,
        attachments: [AgentFileAttachment],
        controller: ACPAgentSessionController,
        runRequest: ACPRunRequest,
        attachmentReservationID: UUID?,
        events: AsyncStream<NormalizedAgentRuntimeEvent>,
        receipt: AgentSessionRuntimeStore.WriterReceipt,
        providerLaunchInput: AgentProviderLaunchInput?,
        retainsControllerOnRefusal: Bool,
        phase: inout PromptPhase,
        dedicatedNoteID: AgentSelfCompactionDispatchID? = nil,
        freshSessionID: String? = nil,
        startOutcome: AgentRunStartOutcomeRecorder? = nil,
        localComposerCandidate: UUID? = nil
    ) async -> TransientOperationResult {
        // Canonical resource IO precedes decoration/proof. The original writer, controller,
        // and attempt are checked again after the await; no resource await follows proof.
        guard await admitStartupTask(
            .providerInputPreparing, session: session, runID: runID, runAttemptID: runAttemptID,
            controller: controller, receipt: receipt, providerLaunchInput: providerLaunchInput,
            attachmentReservationID: attachmentReservationID, retainsController: retainsControllerOnRefusal,
            dedicatedNoteID: dedicatedNoteID
        ) else { return .superseded }
        let antigravityPermissionAtDispatch: AgentProviderRuntimePermissionBinding? = runRequest.agentKind == .antigravity
            && runRequest.sessionModeID != nil ? antigravityPermission(session.permissionProfile) : nil
        let antigravityPermissionIsCurrent = { [self] in
            antigravityPermissionAtDispatch.map { antigravityPermission(session.permissionProfile) == $0 } ?? true
        }
        if let permission = antigravityPermissionAtDispatch {
            let mode = permission.acpSessionModeID ?? runRequest.sessionModeID
            guard await controller.hasConfiguredAntigravityPermissionMode(mode, yolo: permission.autoApproveAllACPToolPermissions),
                  antigravityPermissionIsCurrent(), receipt.disposition(for: session) == .current,
                  isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID), session.acpController === controller
            else { return .cancelled }
        }
        log("prompt turn begin", runID: runID)
        setRunningStatus("Thinking…", source: .transport, session: session, urgent: true)
        var carry = AgentSelfCompactParkedPrefix.prepare(initialMessageForRun, session: session) {
            hooks.persistence.scheduleSave(session)
        }
        if let dispatchID = carry.dispatchID,
           !session.selfCompactNoteDispatchIsCurrent(dispatchID)
        {
            if dedicatedNoteID != nil { return .cancelled }
            carry = .init(text: initialMessageForRun, dispatchID: nil)
        }
        // This run was created only to send the captured note. If an ordinary local turn
        // consumed or superseded it while ACP setup suspended, never reinterpret its frame
        // as an ordinary prompt (which could send the already-accepted note twice).
        if let dedicatedNoteID,
           !carry.exactNote || carry.dispatchID != dedicatedNoteID
        {
            return .cancelled
        }
        let agentMessage = carry.exactNote
            ? AgentMessage(systemPrompt: "", userMessage: carry.text, resumeSessionID: session.providerSessionID)
            : hooks.providerInput.buildHeadlessAgentMessage(
                session,
                carry.text,
                runID,
                attachments
            )
        if !carry.exactNote {
            hooks.providerInput.recordPendingHandoffSendOutcome(session, true)
        }
        AgentSessionAttachmentRuntime.consumeUnlessQueued(attachments, session: session, reservationID: attachmentReservationID, startOutcome: startOutcome, hooks: hooks.attachments)

        // The callers prepare the controller and acquire its event stream before admitting
        // prompt entry. Compose after those awaits and after message construction: membership
        // may have changed during preparation or synchronous input projection. This covers the initial, resumed, reusable-session, and follow-up
        // routes, which all converge here. Resumed providers still omit `AgentMessage.systemPrompt`;
        // the supplement rides the user-message channel precisely because a resumed thread cannot
        // refresh system text.
        let oversightDispatch = AgentSessionLinkPromptDispatchID.acpPromptTurn(runAttemptID: runAttemptID)
        var monitoring: AgentModeRunService.AgentSessionLinkDecoratedAgentMessage?
        defer { withExtendedLifetime(monitoring?.quietMarkerProducerLifetime) {} }
        var inputProof: AgentSessionLinkProviderInputRelease.Proof?
        // The exact framed note is the whole provider input and must not be decorated.
        if !carry.exactNote {
            ACPQuietTurnPreflight.validateProvider(session: session, runAttemptID: runAttemptID, runRequest: runRequest, controller: controller)
            let decorated = hooks.providerInput.decoratedAgentMessage(
                agentMessage,
                session: session,
                dispatchID: oversightDispatch
            )
            // Required lane content is the turn's only new provider input. Refusal is a quiet
            // pre-acceptance cancellation, not an ACP prompt failure.
            guard !decorated.mustAbortDispatch else {
                hooks.providerInput.recordAgentSessionLinkPhysicalDispatchNotAttempted(
                    session,
                    oversightDispatch
                )
                return .cancelled
            }
            inputProof = await hooks.providerInput.proveAgentSessionLinkProviderInput(session, decorated.claim)
            #if DEBUG
                testAtStartupBoundary?(.providerInputProved)
            #endif
            let disposition = receipt.disposition(for: session)
            guard disposition != .claimLost else { return .superseded }
            guard !Task.isCancelled, session.runID == runID,
                  session.activeRunAttemptID == runAttemptID, session.acpController === controller
            else {
                // Cleanup hooks address the session's wake namespace. They are not permission
                // to cancel a later attempt merely because the writer itself stayed the same.
                guard ownsOriginalAttemptOrTerminal(session, runID: runID, runAttemptID: runAttemptID) else { return .superseded }
                hooks.providerInput.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, oversightDispatch)
                return .cancelled
            }
            // Managed rollover authority can change while provider startup or proof suspends.
            let currentInput = startOutcome?.acpInitialProvenance?.allSatisfy { intent in
                intent.managed.map { session.admitsManagedACPSteering($0) } != false && intent.runtimeInputAdmission?.isCurrent() != false
            }
            guard disposition == .current, providerLaunchInput?.isCurrent(for: session) != false,
                  currentInput != false, antigravityPermissionIsCurrent()
            else {
                hooks.providerInput.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, oversightDispatch)
                return retainsControllerOnRefusal ? .cancelledBeforeSend : .cancelled
            }
            ACPQuietTurnPreflight.validateProvider(session: session, runAttemptID: runAttemptID, runRequest: runRequest, controller: controller)
            guard hooks.providerInput.acquireAgentSessionLinkPhysicalDispatch(
                session,
                oversightDispatch
            ) else {
                hooks.providerInput.recordAgentSessionLinkPhysicalDispatchNotAttempted(
                    session,
                    oversightDispatch
                )
                return .cancelled
            }
            monitoring = decorated
        }
        if let dispatchID = carry.dispatchID {
            guard session.selfCompactNoteDispatchIsCurrent(dispatchID),
                  AgentSelfCompactParkedPrefix.markAttempted(dispatchID, session: session)
            else {
                // Another sender may already own this note's one-shot attempt. A stale dedicated
                // sender has no marker to clear and must not re-park an ordinary in-flight send.
                if !carry.exactNote {
                    hooks.providerInput.recordAgentSessionLinkPhysicalDispatchFailure(
                        session,
                        oversightDispatch
                    )
                }
                return .cancelled
            }
            hooks.persistence.scheduleSave(session)
        }

        ACPQuietTurnPreflight.validateZeroToolDispatch(
            session: session,
            hostIsDrained: { antigravityHostIsDrained(runID) },
            isTrackingAttempt: {
                toolTrackingState.tracker(for: session.tabID, ownership: $0, runID: runID)?
                    .isTracking(runID: runID, attemptID: $0.attemptID) == true
            }
        )
        ACPQuietTurnPreflight.validateProvider(session: session, runAttemptID: runAttemptID, runRequest: runRequest, controller: controller)
        if let owner = session.activeRunOwnership, owner.attemptID == runAttemptID {
            session.quietLedger.noteTokenProviderInputHandoff(owner: owner)
        }
        log("controller.prompt begin", runID: runID)
        let released = inputProof.map { hooks.providerInput.handoffAgentSessionLinkProviderInput(session, oversightDispatch, monitoring?.claim, $0) }
        guard released?.mustAbortDispatch != true else {
            recordUnwrittenPrompt(session: session, carry: carry, oversightDispatch: oversightDispatch)
            return .cancelled
        }
        // The stream buffers bootstrap/preparation events. Start its consumer only after every
        // pre-dispatch refusal, so an unsent turn cannot leave a task awaiting a terminal event.
        #if DEBUG
            testPromptConsumerCreated?()
        #endif
        let consumeTask = makeEventConsumer(events, session: session, runID: runID, runAttemptID: runAttemptID)
        let carriesSwitchHandover = session.pendingHandoff.providerSwitchDelivery == .sending
            && session.pendingHandoff.isStagedForSend
        do {
            let oracle = carry.exactNote ? nil : session.oracleBackgroundAwareness.reserve(session: session, providerID: ObjectIdentifier(controller))
            defer { session.oracleBackgroundAwareness.release(oracle) }
            let outbound = released?.message(agentMessage) ?? agentMessage
            let maximumTextBytes = runRequest.agentKind == .antigravity
                && (carriesSwitchHandover || released?.claim?.overseerMessage != nil)
                ? AgentProviderHandover.antigravityMaximumPromptBytes : nil
            phase = .providerDispatch
            let dispatchObservation = providerLaunchInput?.dispatchObservation
            let activeLedger = session.acpSteeringAttemptLedger?.ownership.attemptID == runAttemptID
                ? session.acpSteeringAttemptLedger : nil
            activeLedger?.markConsumerReady()
            let isRowlessSystemOrWakeTurn = dedicatedNoteID != nil
                || session.oversight.pendingAutoWakeOwnsTransportBoundary
            let trimmedInitialUserMessage = initialUserMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            let initialProvenance: [AgentACPSteeringAttemptLedger.ReplayableUserIntent] = if isRowlessSystemOrWakeTurn {
                []
            } else if let explicit = startOutcome?.acpInitialProvenance {
                explicit
            } else if !trimmedInitialUserMessage.isEmpty {
                [AgentACPSteeringAttemptLedger.ReplayableUserIntent(sourceID: UUID(), providerText: initialUserMessage)]
            } else {
                []
            }
            let writeReceipt = ACPAgentSessionController.PromptWriteReceipt { [weak session, weak activeLedger, weak delivery = startOutcome?.acpInitialDelivery] in
                Task { @MainActor in
                    // Confirm dispatch once the complete prompt frame is written, not at turn completion.
                    dispatchObservation?.confirmDispatch()
                    delivery?.finish()
                    guard let session, let activeLedger, session.acpSteeringAttemptLedger === activeLedger else { return }
                    activeLedger.noteInitialPromptWritten(provenance: initialProvenance)
                }
            }
            startOutcome?.acpInitialDelivery?.receipt = writeReceipt
            dispatchObservation?.beginAttempt()
            let acknowledge = reserveWakeMarkerAcknowledgment(session: session, monitoring: monitoring, claim: released?.claim)
            do {
                try await controller.prompt(
                    oracle?.decorating(outbound) ?? outbound, request: runRequest, writeReceipt: writeReceipt,
                    maximumTextBytes: maximumTextBytes, acknowledgeBeforeTerminal: acknowledge
                )
            } catch ACPAgentSessionController.SupersededPromptFailure.acknowledgedSuccessor {
                // The successor's acceptance settles the written predecessor even without its own
                // response. Publish its captured wake placement through the same acceptance seam.
                acknowledge?()
                log("controller.prompt written and superseded by acknowledged Antigravity steering", runID: runID)
            } catch {
                if error is ACPAgentSessionController.PromptTextBudgetExceeded || !writeReceipt.mayHaveBeenWritten {
                    // No terminal event follows a cancellation or local refusal before
                    // the write. Release this prompt's consumer so its receipt can settle.
                    consumeTask.cancel()
                    dispatchObservation?.confirmNotAttempted()
                    recordUnwrittenPrompt(session: session, carry: carry, oversightDispatch: oversightDispatch)
                } else {
                    // A fast failure can reach the main actor before the write callback above.
                    if writeReceipt.wasWritten {
                        dispatchObservation?.confirmDispatch()
                    } else {
                        dispatchObservation?.finish()
                    }
                    await recordPromptFailure(session: session, controller: controller, carry: carry, oversightDispatch: oversightDispatch)
                }
                throw error
            }
            dispatchObservation?.confirmDispatch()
            // Settle this dispatch's input before using the active prompt's terminal as the run outcome.
            session.oracleBackgroundAwareness.accept(oracle)
            session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained)
            acceptPromptInput(session: session, monitoring: acknowledge == nil ? monitoring : nil, claim: released?.claim, carry: carry)
            let identity = await controller.currentProviderSessionIdentity()
            applyProviderSessionIdentity(identity, session: session)
            log("controller.prompt returned; awaiting event consumer", runID: runID)
        } catch is ACPAgentSessionController.PromptTextBudgetExceeded {
            // An empty session loaded on retry would omit Antigravity's inline first-turn instructions.
            // Clear only the identity installed by this exact fresh attempt, before saving ready.
            if let freshSessionID, session.providerSessionID == freshSessionID,
               session.selectedAgent == .antigravity, session.acpController === controller,
               isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID),
               receipt.disposition(for: session) == .current
            {
                session.providerSessionID = nil
                session.providerCleanupHandle = nil
                session.isDirty = true
                hooks.persistence.scheduleSave(session)
                hooks.bindingObservation.updateBindings(session)
            }
            if carriesSwitchHandover {
                let recover = startOutcome?.recoverUnwrittenProviderSwitch
                startOutcome?.recoverUnwrittenProviderSwitch = nil
                if let recover {
                    await recover(oversightDispatch)
                } else {
                    await hooks.providerInput.recoverUnwrittenProviderSwitch(session, oversightDispatch)
                }
                return .unwrittenProviderSwitch(errorText: AgentProviderHandover.antigravityBudgetRefusalMessage)
            }
            return .failed(errorText: "Prompt is too long for Antigravity's \(AgentProviderHandover.antigravityMaximumPromptBytes)-byte limit.")
        } catch {
            let normalizedError = await controller.normalizeError(error)
            let normalizedText = displayText(for: normalizedError)
            log("controller.prompt failed raw=\(String(describing: error)) normalized=\(normalizedText)", runID: runID)
            let outcome = await consumeTask.value
            if error is ACPAgentSessionController.SupersededPromptFailure {
                return await retainingPreservedSession(outcome, controller: controller, agentKind: runRequest.agentKind)
            }
            return await retainingPreservedSession(
                .failed(errorText: promptFailureErrorText(outcome: outcome, fallback: normalizedText)),
                controller: controller, agentKind: runRequest.agentKind
            )
        }

        // A steering prompt's provider failure ends the run here, through the consumer's terminal.
        let outcome = await retainingPreservedSession(
            consumeTask.value, controller: controller, agentKind: runRequest.agentKind
        )
        log("event consumer completed \(outcome.debugDescription)", runID: runID)
        return outcome
    }

    /// Keeps the controller when the turn's failure left the provider session open, as the provider
    /// attested; every other outcome passes through unchanged. Only providers whose MCP routing
    /// settles before the prompt qualify: a deferred lease's failure cleanup would revoke routing for
    /// the run ID the kept controller goes on using.
    private func retainingPreservedSession(
        _ outcome: TransientOperationResult,
        controller: ACPAgentSessionController,
        agentKind: AgentProviderKind
    ) async -> TransientOperationResult {
        guard case let .failed(errorText) = outcome,
              agentKind.requiresPrePromptAgentModeMCPRouting,
              await controller.retainsSessionAfterLastPromptFailure
        else { return outcome }
        return .failedRetainingController(errorText: errorText)
    }

    /// One provider control command turn: exactly `/<command>` as the whole prompt, sent only while
    /// the admitted session still advertises it.
    ///
    /// Nothing RepoPrompt normally adds reaches the provider — no handoff, oversight supplement, lane
    /// content, dispatch claim, attachments, or system prompt — so there is no oversight dispatch to
    /// fence or accept; the supplement it skips stays owed to the next ordinary turn. The session's
    /// identity facts are re-proven here, and the controller re-proves its own (open, idle, same
    /// provider session, still advertised) in the same synchronous step as the write. A refusal from
    /// either sent nothing and leaves the controller in place.
    /// A control command's controller that cannot take a turn now: retired as after any failed turn
    /// when it can never run another, left in place (nothing was sent) when it is merely busy.
    static func controlCommandUnreusableOutcome(
        isRetired: Bool,
        runRequest: ACPRunRequest
    ) -> TransientOperationResult {
        ACPExecutionPolicy.controlCommandUnreusableOutcome(
            isRetired: isRetired,
            agentDisplayName: runRequest.agentKind.displayName
        )
    }

    /// Preserve the existing orphan cleanup when a control admission gate refuses identity.
    /// Cleanup owns only the detached controller; terminal publication still needs this claim
    /// and attempt after shutdown's await, and must never adopt a replacement writer.
    private func controlPromptAdmissionRefusal(
        session: AgentTabSession, runID: UUID, runAttemptID: UUID,
        controller: ACPAgentSessionController, receipt: AgentSessionRuntimeStore.WriterReceipt,
        displayName: String
    ) async -> TransientOperationResult {
        guard isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID),
              session.acpController !== controller else { return .superseded }
        await controller.shutdown()
        guard isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID),
              receipt.disposition(for: session) != .claimLost else { return .superseded }
        return .refusedBeforeSend(errorText: "\(displayName) could not run the requested command because the session changed before it was sent.")
    }

    func runProviderControlCommandTurn(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        command: AgentProviderControlCommand,
        controller: ACPAgentSessionController,
        runRequest: ACPRunRequest,
        receipt: AgentSessionRuntimeStore.WriterReceipt,
        providerLaunchInput: AgentProviderLaunchInput?,
        attachmentReservationID: UUID?,
        phase: inout PromptPhase
    ) async -> TransientOperationResult {
        let displayName = runRequest.agentKind.displayName
        log("provider control command turn begin kind=\(command.kind.rawValue)", runID: runID)
        let statusText = switch command.kind {
        case .compact: "Compacting context…"
        }
        setRunningStatus(statusText, source: .transport, session: session, urgent: true)

        let prepared = await controller.prepareForNextTurn()
        let retired = prepared ? false : await controller.isRetired
        guard await admitStartupTask(
            .controlPromptPrepared, session: session, runID: runID, runAttemptID: runAttemptID,
            controller: controller, receipt: receipt, providerLaunchInput: providerLaunchInput, attachmentReservationID: attachmentReservationID,
            retainsController: !retired
        ) else {
            return await controlPromptAdmissionRefusal(session: session, runID: runID, runAttemptID: runAttemptID, controller: controller, receipt: receipt, displayName: displayName)
        }
        guard prepared else {
            return Self.controlCommandUnreusableOutcome(isRetired: retired, runRequest: runRequest)
        }
        let events = await controller.events
        guard await admitStartupTask(
            .controlPromptAdmission, session: session, runID: runID, runAttemptID: runAttemptID,
            controller: controller, receipt: receipt, providerLaunchInput: providerLaunchInput, attachmentReservationID: attachmentReservationID,
            retainsController: true
        ) else {
            return await controlPromptAdmissionRefusal(session: session, runID: runID, runAttemptID: runAttemptID, controller: controller, receipt: receipt, displayName: displayName)
        }

        // This run attempt and the admitted app-session incarnation and provider conversation, after
        // every await above. A cancelled or superseded attempt must never reach the write.
        guard isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID) else {
            return .superseded
        }
        guard !Task.isCancelled else {
            return .cancelled
        }
        guard session.persistentSessionBindingIdentity == command.expectedBinding,
              !session.bindingTransitionInProgress,
              session.providerSessionID == command.expectedProviderConversation,
              command.selfCompactDispatchID == nil || session.selfCompactDispatchIsCurrent?() != false
        else {
            return .refusedBeforeSend(
                errorText: "\(displayName) could not run the requested command because the session changed before it was sent."
            )
        }

        // At dispatch, the count stops describing the context. ACP carries no verified compaction
        // signal, so only a later occupancy report (`usage_update`) may vouch for a count again; this
        // turn's billed prompt count cannot. The suspension ends on every exit from here.
        let withdrawnVouch = session.beginCompactionContextCountSuspension()
        defer { session.endCompactionContextCountSuspension() }
        // An ACP slash command can be fire-and-forget (Devin `/compact`): the provider ends the
        // turn instantly with no output while it keeps compacting in the background, where the
        // session's next prompt cancels the work. `dispatchedAt`/`transcriptItemsAtDispatch` detect
        // that signature so the transcript can name the invisible work rather than show a silent
        // empty turn.
        let dispatchedAt = Date()
        let transcriptItemsAtDispatch = session.items.count
        if command.selfCompactDispatchID?.stage == .compact {
            // Defensive recheck after withdrawing the count vouch; no await has intervened.
            guard session.selfCompactDispatchIsCurrent?() != false else {
                session.restoreContextCountVouchAfterUnsentCompaction(withdrawnVouch)
                return .refusedBeforeSend(
                    errorText: "\(displayName) did not run the requested command because self-compaction was no longer admissible."
                )
            }
            session.selfCompactACPCommandItemIDs = Set(session.items.map(\.id))
        }
        // As with an ordinary prompt, buffered events belong to a dispatched turn. Refusal
        // above must not create a consumer that advances shared state before admission.
        #if DEBUG
            testPromptConsumerCreated?()
        #endif
        let consumeTask = makeEventConsumer(events, session: session, runID: runID, runAttemptID: runAttemptID)
        /// Actor-side refusal still needs to cancel and join its dispatched consumer.
        func abandonConsumer() async {
            consumeTask.cancel()
            _ = await consumeTask.value
        }
        do {
            log("controller.promptAdvertisedCommand begin", runID: runID)
            phase = .providerDispatch
            try await controller.promptAdvertisedCommand(
                command.kind.rawValue,
                expectedSessionID: command.expectedProviderConversation,
                request: runRequest
            )
            let identity = await controller.currentProviderSessionIdentity()
            applyProviderSessionIdentity(identity, session: session)
        } catch let refusal as ACPAgentSessionController.ProviderCommandRefusal {
            // Nothing was sent, so the count still describes the context.
            await abandonConsumer()
            session.restoreContextCountVouchAfterUnsentCompaction(withdrawnVouch)
            log("provider control command refused: \(refusal.reason)", runID: runID)
            let errorText = "\(displayName) did not run the requested command: \(refusal.reason)"
            return refusal.sessionIsUsable ? .refusedBeforeSend(errorText: errorText) : .failed(errorText: errorText)
        } catch is ACPAgentSessionController.ProviderCommandCancelledBeforeSend {
            await abandonConsumer()
            session.restoreContextCountVouchAfterUnsentCompaction(withdrawnVouch)
            return .cancelled
        } catch is CancellationError {
            await abandonConsumer()
            return .cancelled
        } catch {
            // `submitPromptTurn` emits a terminal event for every non-cancellation failure it throws, so
            // the consumer is awaited uncancelled here for its verdict; a new throw path that skips the
            // terminal event must cancel the consumer instead.
            let identity = await controller.refreshProviderSessionIdentityAfterPromptInterruption()
            applyProviderSessionIdentity(identity, session: session)
            let normalizedText = await displayText(for: controller.normalizeError(error))
            log("provider control command failed normalized=\(normalizedText)", runID: runID)
            let outcome = await consumeTask.value
            return await retainingPreservedSession(
                .failed(errorText: promptFailureErrorText(outcome: outcome, fallback: normalizedText)),
                controller: controller, agentKind: runRequest.agentKind
            )
        }

        let outcome = await retainingPreservedSession(
            consumeTask.value, controller: controller, agentKind: runRequest.agentKind
        )
        if case .completed = outcome,
           command.kind == .compact,
           session.items.count == transcriptItemsAtDispatch,
           // Buffered assistant chunks land as an item only after a debounce flush; a pending
           // buffer means the turn did emit output, so it was not silent.
           session.pendingAssistantDelta.isEmpty,
           Date().timeIntervalSince(dispatchedAt) < Self.acpFireAndForgetCommandWindow
        {
            session.appendItem(AgentChatItem(
                kind: .system,
                text: AgentChatItem.acpBackgroundCompactionNoteText,
                sequenceIndex: session.nextSequenceIndex
            ))
            // Enforced, not only advised: overseer sends and compactions, parked `when_sendable`
            // sends, and automatic wakes all see this session as not idle until the span ends.
            session.beginACPBackgroundCompactionSettle(duration: Self.acpBackgroundCompactionSettleDuration)
            toolTrackingHooks.requestUIRefresh(session, false)
            toolTrackingHooks.scheduleSave(session)
        }
        log("provider control command turn completed \(outcome.debugDescription)", runID: runID)
        return outcome
    }

    func applyProviderSessionIdentity(
        _ identity: ACPProviderSessionIdentity,
        invalidatedResumeSessionID: String? = nil,
        session: AgentTabSession
    ) {
        let providerSessionID = identity.loadSessionID ?? identity.runtimeSessionID
        var changed = false
        let invalidated = invalidatedResumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let invalidated,
           !invalidated.isEmpty,
           session.providerSessionID?.trimmingCharacters(in: .whitespacesAndNewlines) == invalidated,
           providerSessionID != invalidated
        {
            session.providerSessionID = nil
            session.providerCleanupHandle = nil
            changed = true
        }
        if session.providerSessionID != providerSessionID {
            session.providerSessionID = providerSessionID
            session.providerCleanupHandle = ProviderConversationCleanupHandle.resolved(
                provider: session.selectedAgent.rawValue,
                explicit: nil,
                providerSessionID: providerSessionID,
                codexConversationID: session.codexConversationID,
                codexRolloutPath: session.codexRolloutPath
            )
            changed = true
        }
        guard changed else { return }
        session.isDirty = true
        hooks.persistence.scheduleSave(session)
        hooks.bindingObservation.updateBindings(session)
    }

    func configureControllerForRun(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        controller: ACPAgentSessionController,
        runRequest: ACPRunRequest,
        admission: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> Bool {
        try await Self.performConfigurationSequenceIfCurrent(
            isCurrent: admission,
            operations: [
                { [self] in
                    try await applyExplicitSelectedModelIfNeeded(runRequest, controller: controller, runID: runID)
                },
                {
                    var selections = runRequest.modelParameterSelections
                    if runRequest.agentKind == .cursor, let raw = runRequest.modelString {
                        let specifier = try CursorAIModelCatalog.ModelSpecifier(raw: raw)
                        let explicit = ACPModelParameterSelection.selections(for: .cursor, activeBaseModelRaw: specifier.baseModelRaw, from: selections)
                        // New explicit intent replaces inherited pins before fresh validation.
                        let encoded = try await specifier.selections(in: controller.currentDiscoveredSessionModels(), excludingConfigIDs: Set(explicit.map(\.configID)), supersededKinds: Set(explicit.map(\.kind)))
                        guard admission() else { throw ConfigurationInterrupted() }
                        selections = ACPModelParameterSelection.normalized(encoded.map { ACPModelParameterSelection(providerID: .cursor, baseModelRaw: $0.baseModelRaw, kind: $0.kind, configID: $0.configID, valueRaw: $0.valueRaw) } + selections)
                    }
                    let report = try await controller.applySessionModelParameterSelections(selections)
                    try report.validateNoSkippedSelections()
                },
                {
                    guard runRequest.agentKind != .antigravity else { return }
                    await controller.setAutoApproveAllToolPermissions(
                        runRequest.autoApproveAllToolPermissions
                    )
                },
                { [self] in
                    if runRequest.agentKind == .antigravity, let capturedMode = runRequest.sessionModeID {
                        let profile = session.permissionProfile
                        let permission = antigravityPermission(profile)
                        let mode = permission.acpSessionModeID ?? capturedMode
                        let yolo = permission.autoApproveAllACPToolPermissions
                        let isCurrent: @MainActor @Sendable () -> Bool = { [self] in
                            admission() && session.permissionProfile == profile && antigravityPermission(profile) == permission
                        }
                        try await controller.applyAntigravityPermissionMode(
                            mode, yolo: yolo, allowPrivilegeIncrease: false, isCurrent: isCurrent
                        )
                        guard isCurrent(), await controller.hasConfiguredAntigravityPermissionMode(mode, yolo: yolo), isCurrent() else {
                            throw ConfigurationInterrupted()
                        }
                    } else {
                        try await applyRequestedSessionModeIfNeeded(runRequest.sessionModeID, controller: controller)
                    }
                }
            ]
        )
    }

    private typealias ConfigurationInterrupted = ACPConfigurationInterruptedError

    static func performConfigurationSequenceIfCurrent(
        isCurrent: () -> Bool,
        operations: [() async throws -> Void]
    ) async throws -> Bool {
        try await ACPExecutionPolicy.performConfigurationSequenceIfCurrent(
            isCurrent: isCurrent,
            operations: operations
        )
    }

    private func applyRequestedSessionModeIfNeeded(
        _ requestedMode: String?,
        controller: ACPAgentSessionController
    ) async throws {
        if let requestedMode = requestedMode?.trimmingCharacters(in: .whitespacesAndNewlines), !requestedMode.isEmpty {
            try await controller.setSessionMode(requestedMode)
        }
    }

    private func applyExplicitSelectedModelIfNeeded(
        _ runRequest: ACPRunRequest,
        controller: ACPAgentSessionController,
        runID: UUID
    ) async throws {
        guard let model = try Self.explicitSelectedModel(
            agentKind: runRequest.agentKind,
            modelString: runRequest.modelString
        ) else {
            return
        }
        log("applying \(runRequest.agentKind.displayName) selected model=\(model)", runID: runID)
        // OpenCode advertises model-scoped parameter metadata (`effort`) only after a real model
        // set. When a pin is inherited, the ordinary same-model no-op skip would leave `effort`
        // unadvertised, the pin would land in `skipped`, and validation would throw before the
        // prompt. Force the selector RPC for OpenCode whenever selections are pending; other ACP
        // providers keep the skip. Covers fresh and continue runs (shared helper).
        try await controller.setSessionModel(
            runRequest.agentKind == .cursor ? CursorAIModelCatalog.ModelSpecifier(raw: model).baseModelRaw : model,
            forceRPC: runRequest.agentKind == .openCode && !runRequest.modelParameterSelections.isEmpty
        )
    }

    static func explicitSelectedModel(
        agentKind: AgentProviderKind,
        modelString: String?
    ) throws -> String? {
        guard agentKind == .openCode || agentKind == .cursor || agentKind == .grokBuild || agentKind == .antigravity || agentKind == .devin else { return nil }
        guard let model = modelString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !model.isEmpty,
              model.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) != .orderedSame
        else {
            return nil
        }
        if agentKind == .grokBuild || agentKind == .antigravity,
           let providerID = agentKind.acpProviderID,
           AgentModelCatalogRuntime.shared.acpRegistry.resolvedSnapshot(for: providerID)?.contains(rawModel: model) != true
        {
            // These ACP providers have no provider-side alias surface: an unknown
            // concrete model fails instead of silently running the provider's default.
            throw AIProviderError.invalidConfiguration(
                detail: "\(agentKind.displayName) model `\(model)` is not in the discovered model set. Refresh its models and retry."
            )
        }
        return model
    }

    private func promptFailureErrorText(
        outcome: TransientOperationResult,
        fallback: String
    ) -> String {
        ACPExecutionPolicy.promptFailureErrorText(outcome: outcome, fallback: fallback)
    }

    func retainPhysicalDispatchAfterProof(
        session: AgentTabSession, runID: UUID, runAttemptID: UUID,
        controller: ACPAgentSessionController, dispatch: AgentSessionLinkPromptDispatchID
    ) -> Bool {
        guard !Task.isCancelled, session.runID == runID,
              session.activeRunAttemptID == runAttemptID, session.acpController === controller
        else {
            hooks.providerInput.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, dispatch)
            return false
        }
        return true
    }

    func reserveWakeMarkerAcknowledgment(
        session: AgentTabSession,
        monitoring: AgentModeRunService.AgentSessionLinkDecoratedAgentMessage?,
        claim: AgentSessionLinkOutboundPromptClaim?
    ) -> (@MainActor @Sendable () -> Void)? {
        guard var context = monitoring?.dispatchContext, !context.isPeriodic,
              let claim, claim.passive != nil, let wakeID = claim.dispatchID.autoWakeID,
              let owner = session.activeRunOwnership,
              var wake = session.oversight.pendingAutoWake, wake.wakeID == wakeID,
              !session.liveItemIDs.contains(wakeID) else { return nil }
        if wake.acpMarkerPlacement?.owner != owner
            || wake.acpMarkerPlacement?.placement.generation != session.hostMarkerSequenceGeneration
        {
            // Reserve only ordering. Refused overlapping prompts must not end the current text segment.
            wake.acpMarkerPlacement = (owner, session.reserveHostMarkerPlacement())
            session.oversight.pendingAutoWake = wake
        }
        context.markerPlacement = wake.acpMarkerPlacement?.placement
        let placement = context
        return { [hooks] in
            hooks.providerInput.acceptAgentSessionLinkPrompt(session, placement, claim)
        }
    }

    /// Only the sender that acquired the note marker can release it after a proven prewrite veto.
    func recordUnwrittenPrompt(
        session: AgentTabSession,
        carry: AgentSelfCompactParkedPrefix.Carry,
        oversightDispatch: AgentSessionLinkPromptDispatchID
    ) {
        if let dispatchID = carry.dispatchID {
            var state = session.selfCompactState
            if state.active?.noteDispatchStarted == true, state.noteDefinitivelyNotAttempted(dispatchID) {
                session.selfCompactState = state
                hooks.persistence.scheduleSave(session)
            }
        }
        if !carry.exactNote {
            hooks.providerInput.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, oversightDispatch)
        }
    }

    func acceptPromptInput(
        session: AgentTabSession,
        monitoring: AgentModeRunService.AgentSessionLinkDecoratedAgentMessage?,
        claim: AgentSessionLinkOutboundPromptClaim?,
        carry: AgentSelfCompactParkedPrefix.Carry
    ) {
        if let monitoring {
            hooks.providerInput.acceptAgentSessionLinkPrompt(
                session, monitoring.dispatchContext, claim
            )
        }
        if let dispatchID = carry.dispatchID {
            if AgentSelfCompactParkedPrefix.markAccepted(dispatchID, session: session) {
                hooks.presentation.requestUIRefresh(session, true)
                hooks.bindingObservation.updateBindings(session)
            }
            hooks.persistence.scheduleSave(session)
        }
    }

    func recordPromptFailure(
        session: AgentTabSession,
        controller: ACPAgentSessionController,
        carry: AgentSelfCompactParkedPrefix.Carry,
        oversightDispatch: AgentSessionLinkPromptDispatchID
    ) async {
        if let dispatchID = carry.dispatchID {
            AgentSelfCompactParkedPrefix.markTransportFailed(dispatchID, session: session)
            hooks.persistence.scheduleSave(session)
        }
        if !carry.exactNote {
            hooks.providerInput.recordAgentSessionLinkPhysicalDispatchFailure(
                session,
                oversightDispatch
            )
        }
        let identity = await controller.refreshProviderSessionIdentityAfterPromptInterruption()
        applyProviderSessionIdentity(identity, session: session)
    }

    private func makeEventConsumer(
        _ events: AsyncStream<NormalizedAgentRuntimeEvent>,
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID
    ) -> Task<TransientOperationResult, Never> {
        Task { @MainActor [weak self, weak session] in
            guard let self, let session else {
                return TransientOperationResult.failed(errorText: "ACP event consumer deallocated.")
            }
            return await consumeEvents(
                events,
                session: session,
                runID: runID,
                runAttemptID: runAttemptID
            )
        }
    }

    func consumeEvents(
        _ events: AsyncStream<NormalizedAgentRuntimeEvent>,
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID
    ) async -> TransientOperationResult {
        if let ownership = session.activeRunOwnership, ownership.attemptID == runAttemptID {
            session.recordRunProgress(ownership: ownership, kind: .stageTransition, stage: .running)
        }
        for await event in events {
            guard session.runID == runID,
                  session.activeRunAttemptID == runAttemptID,
                  let ingressOwner = session.activeRunOwnership,
                  session.isCurrentRunAttemptForCurrentBinding(ingressOwner)
            else {
                return .superseded
            }

            if let ownership = session.activeRunOwnership, ownership.attemptID == runAttemptID {
                session.recordRunProgress(ownership: ownership, kind: .providerEvent, stage: .running)
            }
            switch event {
            case let .stream(result):
                await hooks.transcript.handleHeadlessStreamResult(result, session, runID, runAttemptID)
            case let .approvalRequested(request):
                if let owner = session.activeRunOwnership, owner.attemptID == runAttemptID {
                    session.recordRunProgress(ownership: owner, kind: .interaction, stage: .waitingForInteraction)
                }
                let previousHead = session.pendingApproval
                session.enqueuePendingApproval(request)
                session.runState = .waitingForApproval
                if session.pendingApproval != previousHead {
                    hooks.interactions.publishPendingApprovalChange(session)
                }
                setRunningStatus(nil, source: nil, session: session, urgent: true)
            case let .approvalCancelled(requestID):
                let previousHead = session.pendingApproval
                guard session.removePendingApproval(requestID: requestID) != nil else { continue }
                let wasWaitingForApproval = session.runState == .waitingForApproval
                AgentSessionInteractionRuntime.reconcileInteractiveRunState(session)
                if session.pendingApproval != previousHead {
                    hooks.interactions.publishPendingApprovalChange(session)
                }
                if wasWaitingForApproval, session.runState == .running {
                    setRunningStatus("Thinking…", source: .transport, session: session, urgent: true)
                } else {
                    hooks.bindingObservation.updateBindings(session)
                }
            case let .terminal(state, errorText):
                switch state {
                case .completed:
                    return .completed
                case .cancelled:
                    return .cancelled
                case .failed:
                    return .failed(errorText: errorText)
                default:
                    assertionFailure("ACP terminal event must carry a terminal run state")
                    return .failed(errorText: errorText)
                }
            }
        }

        return .failed(errorText: "ACP events stream ended unexpectedly.")
    }

    func handleAcquireFailure(
        tabID _: UUID,
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        controller: ACPAgentSessionController,
        lease: MCPBootstrapLease,
        receipt: AgentSessionRuntimeStore.WriterReceipt,
        providerLaunchInput: AgentProviderLaunchInput?,
        attachmentReservationID: UUID?
    ) async {
        let outcome = await lease.acquireFailureOutcome
        guard await admitStartupTask(
            .acquireFailureOutcome, session: session, runID: runID, runAttemptID: runAttemptID,
            controller: controller, receipt: receipt, providerLaunchInput: providerLaunchInput, attachmentReservationID: attachmentReservationID,
            retainsController: false
        ), let ownership = session.activeRunOwnership,
        ownership.attemptID == runAttemptID else { return }
        hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
        onACPSteeringTerminalCut?(session, ownership, controller, .failed)
        await hooks.commitAcquireFailure(
            session: session, outcome: outcome, runID: runID, ownership: ownership,
            attachmentReservationID: attachmentReservationID,
            source: "acp.acquireFailure", supportsFollowUp: false,
            barrier: terminalCommitBarrier,
            prepareProviderState: {
                if session.acpController === controller {
                    session.acpController = nil
                }
                AgentModeProcessRunIdentity.clearProcessRunID(for: session)
                return { await controller.shutdown() }
            }
        )
    }

    func settleTransientExecution(
        _ classification: TransientExecutionClassification,
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        controller: ACPAgentSessionController,
        attachmentReservationID: UUID?
    ) async {
        guard case let .terminal(outcome) = classification.report.result else { return }
        let terminalState: AgentSessionRunState = switch outcome.kind {
        case .completed:
            .completed
        case .cancelled:
            .cancelled
        case .failed:
            .failed
        }
        await finalize(
            session: session,
            runID: runID,
            runAttemptID: runAttemptID,
            controller: controller,
            attachmentReservationID: attachmentReservationID,
            terminalState: terminalState,
            errorText: classification.errorText,
            notifyTurnComplete: terminalState == .completed,
            shouldShutdownController: terminalState != .completed && !classification.retainsController,
            retainsController: classification.retainsController,
            attachmentDisposition: classification.attachmentDisposition
        )
    }

    func finalize(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        controller: ACPAgentSessionController?,
        attachmentReservationID: UUID?,
        terminalState: AgentSessionRunState,
        errorText: String?,
        notifyTurnComplete: Bool,
        shouldShutdownController: Bool,
        retainsController: Bool = false,
        attachmentDisposition: DomainAgentRunAttachmentTurnDisposition = .deleteFiles
    ) async {
        let finalizeErrorDescription = errorText ?? "nil"
        log("finalize requested state=\(terminalState.rawValue) error=\(finalizeErrorDescription)", runID: runID)
        guard let ownership = session.activeRunOwnership,
              ownership.attemptID == runAttemptID
        else {
            log("finalize ignored; session no longer owns run", runID: runID)
            return
        }
        // Drain already-enqueued MCP tool result callbacks while this attempt's tracker is still
        // current so retiring the tracker at terminal commit does not drop final tool results.
        if terminalState == .completed,
           let tracker = toolTrackingState.tracker(for: session.tabID, ownership: ownership, runID: runID)
        {
            await tracker.waitForPendingEventDeliveries()
            guard session.activeRunOwnership == ownership else {
                log("finalize ignored after tracker drain; session no longer owns run", runID: runID)
                return
            }
        }
        // Synchronously close the ACP steering attempt owner and settle unwritten same-attempt
        // steering BEFORE terminalCommitBarrier.commit reserves any completed follow-up.
        onACPSteeringTerminalCut?(session, ownership, controller, terminalState)
        let supportsSessionResume = terminalState == .completed && controller != nil
        let binding = hooks.bindTerminalSession(session)
        let classifiesQuiet = supportsSessionResume && errorText == nil && session.quietLedger.quietMode(owner: ownership) == .exactZeroToolToken
            && session.quietLedger.candidateStartKey(owner: ownership) != nil
        if classifiesQuiet {
            let tracker = toolTrackingState.tracker(for: session.tabID, ownership: ownership, runID: runID)
            binding.terminalObservations = ACPTerminalObservationDelegate(
                runner: self,
                session: session,
                tracker: tracker,
                ownership: ownership,
                runID: runID
            )
        }
        await terminalCommitBarrier.commit(.init(
            binding: binding,
            ownership: ownership,
            expectedRunID: runID,
            terminalState: terminalState,
            source: "acp.finalize",
            errorText: errorText,
            attachmentReservationID: attachmentReservationID,
            attachmentDisposition: attachmentDisposition,
            finalizeNonCodexUsage: true,
            supportsFollowUp: supportsSessionResume,
            notifyTurnComplete: notifyTurnComplete,
            classifiesQuietCheckIn: classifiesQuiet,
            prepareProviderState: {
                if retainsController {
                    // Nothing reached the provider, or the provider kept its session open after
                    // failing the turn; the session's controller and run identity stand.
                } else if terminalState != .completed {
                    if let controller, session.acpController === controller {
                        session.acpController = nil
                    }
                    AgentModeProcessRunIdentity.clearProcessRunID(for: session)
                } else if session.acpController == nil {
                    AgentModeProcessRunIdentity.clearProcessRunID(for: session)
                }
                return {
                    if shouldShutdownController, let controller {
                        await controller.shutdown()
                    }
                }
            }
        ))
    }
}

@MainActor
private enum ACPQuietTurnPreflight {
    static func validateProvider(
        session: AgentTabSession,
        runAttemptID: UUID,
        runRequest: ACPRunRequest,
        controller: ACPAgentSessionController
    ) {
        guard let owner = session.activeRunOwnership, owner.attemptID == runAttemptID,
              session.quietLedger.quietMode(owner: owner) != nil else { return }
        if session.quietLedger.provider(owner: owner) != .init(agentKind: runRequest.agentKind)
            || controller.providerID != runRequest.agentKind.acpProviderID || session.acpController !== controller
        {
            session.quietLedger.noteOccurrence(owner: owner, reason: .provider)
        }
    }

    static func validateZeroToolDispatch(
        session: AgentTabSession,
        hostIsDrained: @MainActor () -> Bool,
        isTrackingAttempt: @MainActor (AgentRunOwnership) -> Bool
    ) {
        guard let owner = session.activeRunOwnership, session.isCurrentRunAttemptForCurrentBinding(owner),
              session.quietLedger.quietMode(owner: owner) == .exactZeroToolToken else { return }
        if !hostIsDrained() {
            session.quietLedger.noteOccurrence(owner: owner, reason: .hostBusy)
        } else if !isTrackingAttempt(owner) {
            session.quietLedger.noteOccurrence(owner: owner, reason: .tracker)
        }
    }
}

@MainActor
private final class ACPTerminalObservationDelegate: AgentRunTerminalObservationDelegate {
    private weak var runner: ACPIntegratedAgentModeRunner?
    private weak var session: AgentTabSession?
    private let tracker: AgentToolTrackingController?
    private let ownership: AgentRunOwnership
    private let runID: UUID

    init(
        runner: ACPIntegratedAgentModeRunner,
        session: AgentTabSession,
        tracker: AgentToolTrackingController?,
        ownership: AgentRunOwnership,
        runID: UUID
    ) {
        self.runner = runner
        self.session = session
        self.tracker = tracker
        self.ownership = ownership
        self.runID = runID
    }

    var canFlushQuietToolObservations: Bool {
        true
    }

    func flushQuietToolObservations() async -> Bool {
        guard let session, let tracker, session.activeRunOwnership == ownership,
              tracker.isTracking(runID: runID, attemptID: ownership.attemptID) else { return false }
        await tracker.waitForPendingEventDeliveries()
        return true
    }

    func quietToolObservationsAreComplete() -> Bool {
        guard let runner, let session, let tracker, runner.antigravityHostIsDrained(runID),
              session.activeRunOwnership == ownership,
              runner.toolTrackingState.tracker(for: session.tabID, ownership: ownership, runID: runID) === tracker,
              tracker.isTracking(runID: runID, attemptID: ownership.attemptID) else { return false }
        return tracker.eventDeliveriesAreDrained
    }
}
