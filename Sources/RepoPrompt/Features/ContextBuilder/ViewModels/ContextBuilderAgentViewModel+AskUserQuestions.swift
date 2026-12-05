import AppKit
import Combine
import MCP
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

// AgentLogEntry and AgentLogEntryType are defined in Models/Agent/AgentLogModels.swift

extension ContextBuilderAgentViewModel {
    var questionTimeout: TimeInterval {
        questionTimeoutSeconds
    }

    /// Ask the user a clarifying question and wait for their response.
    /// Called by the ask_user tool implementation in MCPServerViewModel.
    ///
    /// Legacy single-question adapter retained for existing in-process callers during migration.
    @MainActor
    func askUserQuestion(
        tabID: UUID,
        question: String,
        options: [String]?,
        context: String?,
        multiSelect: Bool = false,
        timeout: TimeInterval? = nil
    ) async throws -> UserQuestionResponse {
        let questionID = "response"
        let interaction = AgentAskUserInteraction(
            title: "Question",
            context: context,
            timeoutSeconds: timeout ?? questionTimeout,
            questions: [
                AgentAskUserQuestion(
                    id: questionID,
                    question: question,
                    options: (options ?? []).map { AgentAskUserOption(label: $0) },
                    allowsMultiple: multiSelect,
                    allowsCustom: true
                )
            ]
        )
        let response = try await askUser(tabID: tabID, interaction: interaction, expectedRunID: nil)
        if response.timedOut {
            return .timeout(elapsedSeconds: response.elapsedSeconds)
        }
        if response.skipped {
            return .skipped(elapsedSeconds: response.elapsedSeconds)
        }
        let answer = response.answersByQuestionID[questionID]
        if answer?.skipped == true {
            return .skipped(elapsedSeconds: response.elapsedSeconds)
        }
        return .answered(answer?.answers.joined(separator: "\n") ?? "", elapsedSeconds: response.elapsedSeconds)
    }

    /// Ask the user one structured ask_user interaction and wait for their response.
    @MainActor
    func canPresentAskUserInteraction(tabID: UUID, runID: UUID) -> Bool {
        guard sessions[tabID] != nil,
              let record = runRegistry.activeRecord(tabID: tabID)
        else {
            return false
        }
        return record.runID == runID
    }

    func capturedQuestionTimeoutSeconds(tabID: UUID, runID: UUID) -> TimeInterval? {
        guard let record = runRegistry.activeRecord(tabID: tabID),
              record.runID == runID,
              acceptsEvents(from: record)
        else {
            return nil
        }
        return record.session.runStartBehavior?.questionTimeoutSeconds
    }

    func askUserInteraction(
        tabID: UUID,
        interaction: AgentAskUserInteraction,
        runID: UUID? = nil
    ) async throws -> AgentAskUserResponse {
        try await askUser(tabID: tabID, interaction: interaction, expectedRunID: runID)
    }

    /// Ask the user one structured ask_user interaction and wait for their response.
    @MainActor
    func askUser(
        tabID: UUID,
        interaction: AgentAskUserInteraction,
        expectedRunID: UUID? = nil
    ) async throws -> AgentAskUserResponse {
        guard let session = sessions[tabID],
              let record = runRegistry.activeRecord(tabID: tabID),
              expectedRunID == nil || record.runID == expectedRunID,
              acceptsEvents(from: record)
        else {
            throw CancellationError()
        }
        try interaction.validate()
        guard session.pendingAskUser == nil else {
            throw ContextBuilderGenerationError.askUserAlreadyPending
        }

        let deadline = DomainInteractionPresentationContext.deadline
        try Task.checkCancellation()
        if let deadline, deadline.acceptanceDeadline() == nil { throw CancellationError() }
        let anchor = deadline?.countdownAnchor() ?? interaction.askedAt
        let pending = AgentAskUserPendingState(
            interaction: interaction,
            timeoutStartedAt: anchor
        )
        session.pendingAskUser = pending
        session.pendingAskUserRunID = record.runID

        // Auto-focus the window and switch to the correct compose tab when question is pending.
        // Await to ensure tab switch completes and UI bindings are updated before continuing.
        let didFocusAndPublish = await focusWindowForQuestion(tabID: tabID)
        guard sessions[tabID] === session,
              session.pendingAskUser?.interaction.id == interaction.id,
              session.pendingAskUserRunID == record.runID,
              acceptsEvents(from: record)
        else {
            if session.pendingAskUserRunID == record.runID {
                session.pendingAskUser = nil
                session.pendingAskUserRunID = nil
            }
            throw CancellationError()
        }
        if !didFocusAndPublish {
            // Fallback: ensure pendingAskUser is published even when we cannot focus/switch.
            updateRuntimeBindings(from: session)
        }

        let logQuestion = interaction.questions.count == 1
            ? interaction.questions[0].question
            : "\(interaction.questions.count) questions"
        session.appendLogEntry(
            AgentLogEntry(
                timestamp: Date(),
                type: .system,
                message: "🤔 Agent is asking: \(logQuestion)"
            )
        )
        updateAgentLogBinding(from: session)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled, deadline?.acceptanceDeadline() != nil || deadline == nil else {
                    session.pendingAskUser = nil
                    session.pendingAskUserRunID = nil
                    updateRuntimeBindings(from: session)
                    continuation.resume(throwing: CancellationError())
                    return
                }
                session.askUserDeadline = deadline
                session.askUserContinuation = continuation
                schedulePendingAskUserTimeout(
                    for: session,
                    interactionID: interaction.id,
                    runID: record.runID,
                    timeoutSeconds: interaction.timeoutSeconds,
                    startedAt: anchor
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelAskUserInteraction(
                    tabID: tabID,
                    interactionID: interaction.id,
                    runID: record.runID
                )
            }
        }
    }

    func updateAskUserDraft(tabID: UUID, interactionID: UUID, questionID: String, draft: AgentAskUserDraft) {
        guard let session = sessions[tabID],
              pendingAskUserIsOwnedByActiveRun(session, interactionID: interactionID),
              var pending = session.pendingAskUser,
              pending.interaction.id == interactionID,
              pending.interaction.questions.contains(where: { $0.id == questionID })
        else { return }
        guard pending.draftsByQuestionID[questionID] != draft else { return }
        pending.draftsByQuestionID[questionID] = draft
        session.pendingAskUser = pending
        updateRuntimeBindings(from: session)
    }

    func updateAskUserQuestionIndex(tabID: UUID, interactionID: UUID, index: Int) {
        guard let session = sessions[tabID],
              pendingAskUserIsOwnedByActiveRun(session, interactionID: interactionID),
              var pending = session.pendingAskUser,
              pending.interaction.id == interactionID,
              pending.interaction.questions.indices.contains(index)
        else { return }
        guard pending.currentQuestionIndex != index else { return }
        pending.currentQuestionIndex = index
        session.pendingAskUser = pending
        updateRuntimeBindings(from: session)
    }

    /// Reset the pending Context Builder ask_user timeout after visible card activity.
    func noteAskUserCardActivity(tabID: UUID, interactionID: UUID) {
        guard let session = sessions[tabID],
              pendingAskUserIsOwnedByActiveRun(session, interactionID: interactionID),
              let pending = session.pendingAskUser,
              pending.interaction.id == interactionID,
              let runID = session.pendingAskUserRunID,
              session.askUserContinuation != nil
        else { return }

        let anchor: Date
        if let deadline = session.askUserDeadline {
            guard deadline.renew() != nil, let renewedAnchor = deadline.countdownAnchor() else { return }
            anchor = renewedAnchor
        } else {
            anchor = Date()
        }
        schedulePendingAskUserTimeout(
            for: session,
            interactionID: interactionID,
            runID: runID,
            timeoutSeconds: pending.interaction.timeoutSeconds,
            startedAt: anchor
        )
        updateRuntimeBindings(from: session)
    }

    func schedulePendingAskUserTimeout(
        for session: TabSession,
        interactionID: UUID,
        runID: UUID,
        timeoutSeconds: TimeInterval,
        startedAt: Date
    ) {
        session.askUserTimeoutTask?.cancel()
        session.pendingAskUserTimeoutGeneration &+= 1
        let generation = session.pendingAskUserTimeoutGeneration
        if var pending = session.pendingAskUser, pending.interaction.id == interactionID {
            pending.timeoutStartedAt = startedAt
            session.pendingAskUser = pending
        }
        let delay = session.askUserDeadline == nil
            ? max(0, timeoutSeconds)
            : max(0, startedAt.addingTimeInterval(timeoutSeconds).timeIntervalSinceNow)

        session.askUserTimeoutTask = Task { @MainActor [weak self, weak session] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }

            guard let self,
                  let session,
                  session.pendingAskUserTimeoutGeneration == generation,
                  session.pendingAskUserRunID == runID,
                  pendingAskUserIsOwnedByActiveRun(session, interactionID: interactionID),
                  let pending = session.pendingAskUser,
                  pending.interaction.id == interactionID,
                  let continuation = session.askUserContinuation
            else { return }

            if let deadline = session.askUserDeadline {
                guard let anchor = deadline.countdownAnchor() else { return }
                if anchor.addingTimeInterval(timeoutSeconds) > Date() {
                    schedulePendingAskUserTimeout(
                        for: session, interactionID: interactionID, runID: runID,
                        timeoutSeconds: timeoutSeconds, startedAt: anchor
                    )
                    updateRuntimeBindings(from: session)
                    return
                }
            }
            invalidatePendingAskUserTimeout(for: session)
            session.pendingAskUser = nil
            session.pendingAskUserRunID = nil
            session.askUserContinuation = nil

            let elapsedSeconds = max(0, Int(Date().timeIntervalSince(pending.interaction.askedAt)))
            let response = pending.interaction.buildTimedOutResponse(
                drafts: pending.draftsByQuestionID,
                elapsedSeconds: elapsedSeconds
            )
            logAskUserResponse(response, in: session)
            updateRuntimeBindings(from: session)
            continuation.resume(returning: response)
        }
    }

    func invalidatePendingAskUserTimeout(for session: TabSession) {
        session.pendingAskUserTimeoutGeneration &+= 1
        session.askUserTimeoutTask?.cancel()
        session.askUserTimeoutTask = nil
        session.askUserDeadline = nil
        if var pending = session.pendingAskUser {
            pending.timeoutStartedAt = nil
            session.pendingAskUser = pending
        }
    }

    @discardableResult
    func cancelAskUserInteraction(
        tabID: UUID,
        interactionID: UUID,
        runID: UUID
    ) -> Bool {
        guard let session = sessions[tabID],
              session.pendingAskUserRunID == runID,
              session.pendingAskUser?.interaction.id == interactionID,
              let continuation = session.askUserContinuation
        else { return false }
        invalidatePendingAskUserTimeout(for: session)
        session.pendingAskUser = nil
        session.pendingAskUserRunID = nil
        session.askUserContinuation = nil
        updateRuntimeBindings(from: session)
        continuation.resume(throwing: CancellationError())
        return true
    }

    func submitAskUserResponse(tabID: UUID, interactionID: UUID) {
        guard let session = sessions[tabID],
              pendingAskUserIsOwnedByActiveRun(session, interactionID: interactionID)
        else { return }
        do {
            try resolveAskUserResponse(for: session, interactionID: interactionID, skipAll: false)
        } catch {
            debugLog("submitAskUserResponse failed: \(error.localizedDescription)")
        }
    }

    func submitAskUserResponse(tabID: UUID, interactionID: UUID, draftsByQuestionID: [String: AgentAskUserDraft]) throws {
        guard let session = sessions[tabID],
              pendingAskUserIsOwnedByActiveRun(session, interactionID: interactionID),
              var pending = session.pendingAskUser,
              pending.interaction.id == interactionID
        else { return }
        pending.draftsByQuestionID = draftsByQuestionID
        session.pendingAskUser = pending
        try resolveAskUserResponse(for: session, interactionID: interactionID, skipAll: false)
    }

    func skipAskUser(tabID: UUID, interactionID: UUID) {
        guard let session = sessions[tabID],
              pendingAskUserIsOwnedByActiveRun(session, interactionID: interactionID)
        else { return }
        try? resolveAskUserResponse(for: session, interactionID: interactionID, skipAll: true)
    }

    /// Legacy single-question UI shim retained for tests and old call sites during migration.
    func noteQuestionCardActivity(tabID: UUID, questionID: UUID) {
        noteAskUserCardActivity(tabID: tabID, interactionID: questionID)
    }

    /// Legacy single-question UI shim retained for tests and old call sites during migration.
    func submitQuestionResponse(tabID: UUID, interactionID: UUID, response: String) {
        guard let session = sessions[tabID],
              let pending = session.pendingAskUser,
              pending.interaction.id == interactionID,
              let question = pending.interaction.questions.first
        else {
            debugLog("submitQuestionResponse: no pending question for tab \(tabID)")
            return
        }
        var draft = AgentAskUserDraft(customResponse: response)
        if let matchedOption = question.optionLabels.first(where: { $0 == response }) {
            draft = AgentAskUserDraft(selectedOptionLabels: [matchedOption])
        }
        try? submitAskUserResponse(tabID: tabID, interactionID: interactionID, draftsByQuestionID: [question.id: draft])
    }

    /// Legacy single-question UI shim retained for tests and old call sites during migration.
    func skipQuestion(tabID: UUID, interactionID: UUID) {
        skipAskUser(tabID: tabID, interactionID: interactionID)
    }

    /// Get pending structured ask_user interaction for a specific tab (for UI to query).
    @MainActor
    func pendingAskUser(for tabID: UUID?) -> AgentAskUserPendingState? {
        guard let tabID, let session = sessions[tabID] else { return nil }
        return session.pendingAskUser
    }

    /// Legacy single-question snapshot shim retained for tests and old call sites during migration.
    @MainActor
    func pendingQuestion(for tabID: UUID?) -> DiscoveryQuestion? {
        pendingAskUser(for: tabID)?.legacyDiscoveryQuestion
    }

    /// Cancel any pending question for a session (internal helper).
    func cancelPendingQuestion(for session: TabSession, expectedRunID: UUID? = nil) {
        if let expectedRunID, session.pendingAskUserRunID != expectedRunID { return }
        invalidatePendingAskUserTimeout(for: session)
        let continuation = session.askUserContinuation
        session.askUserContinuation = nil
        session.pendingAskUser = nil
        session.pendingAskUserRunID = nil
        updateRuntimeBindings(from: session)
        continuation?.resume(throwing: CancellationError())
    }

    /// Focus the window and reveal the appropriate question surface when a clarifying question is pending.
    func focusWindowForQuestion(tabID: UUID) async -> Bool {
        let windowID = mcpServer.windowID
        guard let windowState = WindowStatesManager.shared.allWindows.first(where: { $0.windowID == windowID }) else {
            debugLog("focusWindowForQuestion: no window found for windowID=\(windowID)")
            return false
        }

        let didReveal = await windowState.revealPendingInteraction(
            tabID: tabID,
            surface: .contextualQuestion
        )
        guard didReveal else { return false }

        if let session = sessions[tabID] {
            updateRuntimeBindings(from: session)
            return true
        }

        return false
    }

    func resolveAskUserResponse(for session: TabSession, interactionID: UUID, skipAll: Bool) throws {
        guard pendingAskUserIsOwnedByActiveRun(session, interactionID: interactionID),
              let pending = session.pendingAskUser,
              pending.interaction.id == interactionID,
              let continuation = session.askUserContinuation
        else { return }

        let elapsedSeconds = max(0, Int(Date().timeIntervalSince(pending.interaction.askedAt)))
        let response = if skipAll {
            pending.interaction.buildSkippedResponse(elapsedSeconds: elapsedSeconds)
        } else {
            try pending.interaction.buildSubmittedResponse(
                drafts: pending.draftsByQuestionID,
                elapsedSeconds: elapsedSeconds
            )
        }

        invalidatePendingAskUserTimeout(for: session)
        session.pendingAskUser = nil
        session.pendingAskUserRunID = nil
        session.askUserContinuation = nil
        logAskUserResponse(response, in: session)
        updateRuntimeBindings(from: session)

        continuation.resume(returning: response)
    }

    func pendingAskUserIsOwnedByActiveRun(_ session: TabSession, interactionID: UUID) -> Bool {
        guard let runID = session.pendingAskUserRunID,
              session.pendingAskUser?.interaction.id == interactionID,
              let record = runRegistry.activeRecord(tabID: session.tabID),
              record.runID == runID
        else { return false }
        return acceptsEvents(from: record)
    }

    func logAskUserResponse(_ response: AgentAskUserResponse, in session: TabSession) {
        let message: String
        let type: AgentLogEntryType
        if response.timedOut {
            message = "⏱️ Question timed out after \(response.elapsedSeconds) seconds"
            type = .system
        } else if response.skipped {
            message = "⏭️ Question skipped by user"
            type = .system
        } else {
            let answered = response.answersByQuestionID
                .sorted { $0.key < $1.key }
                .flatMap(\.value.answers)
                .joined(separator: "; ")
            message = answered.isEmpty ? "💬 User submitted answers" : "💬 User response: \(answered)"
            type = .user
        }
        session.appendLogEntry(
            AgentLogEntry(
                timestamp: Date(),
                type: type,
                message: message
            )
        )
    }
}
