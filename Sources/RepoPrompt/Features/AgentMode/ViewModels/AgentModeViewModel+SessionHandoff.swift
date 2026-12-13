import Combine
import Foundation
import MCP
import OSLog
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

@MainActor
extension AgentModeViewModel {
    // MARK: - Session Handoff

    /// Whether the current tab has enough transcript to be worth handing off.
    var canForkCurrentSession: Bool {
        guard let tabID = currentTabID,
              let session = sessions[tabID] else { return false }
        if session.transcript.turns.contains(where: { $0.request != nil }) {
            return true
        }
        return session.items.contains(where: { $0.kind == .user || $0.kind == .assistant || $0.kind == .assistantInline })
    }

    /// Build the handoff payload string for a given item cutoff (used for clipboard copy and handoff).
    @MainActor
    func buildHandoffPayload(upToItemID: UUID?) async -> String {
        guard let sourceTabID = currentTabID,
              let sourceSession = sessions[sourceTabID],
              let sourceTranscript = resolvedHandoffSourceTranscript(
                  for: sourceSession,
                  upToItemID: upToItemID
              ) else { return "" }

        return await buildHandoffPayload(
            sourceTabID: sourceTabID,
            sourceSession: sourceSession,
            sourceTranscript: sourceTranscript,
            upToItemID: upToItemID
        )
    }

    @MainActor
    private func buildHandoffPayload(
        sourceTabID: UUID,
        sourceSession: TabSession,
        sourceTranscript: AgentTranscript,
        upToItemID: UUID?
    ) async -> String {
        guard let workspaceManager else { return "" }

        if sourceTabID == currentTabID {
            workspaceManager.publishActiveComposeTabSnapshot(commitToMemory: true)
        }
        let sourceSelection = workspaceManager.composeTab(with: sourceTabID)?.selection ?? StoredSelection()
        let sourceTabName = workspaceManager.composeTabName(with: sourceTabID) ?? "Session"
        let sourceAgentName = sourceSession.selectedAgent.displayName
        let sourceModelName = modelDisplayName(
            rawModel: sourceSession.selectedModelRaw,
            agentKind: sourceSession.selectedAgent
        )
        let transcriptXML = buildForkTranscriptXML(from: sourceTranscript, upToItemID: upToItemID)
        let lookupContext = await agentWorkspaceLookupContext(tabID: sourceTabID, session: sourceSession)
        let fileContentsBlock = await buildForkFileContentsBlock(
            selection: sourceSelection,
            tokenCap: 60000,
            lookupContext: lookupContext
        )
        // delivery_id makes crash/restart retries best-effort idempotent at the prompt level.
        let deliveryID = UUID().uuidString

        return Self.composeSessionHandoffPayload(
            sourceTabName: sourceTabName,
            sourceAgentName: sourceAgentName,
            sourceModelName: sourceModelName,
            fileContentsBlock: fileContentsBlock,
            transcriptXML: transcriptXML,
            deliveryID: deliveryID
        )
    }

    /// Build the file-contents block used by handoff payload export for the current active tab.
    /// This intentionally snapshots only the current tab selection, matching the in-app handoff path.
    @MainActor
    func buildCurrentTabHandoffFileContentsBlock(
        tokenCap: Int = 60000,
        overTokenCapSummaryWillBegin: (() async -> Void)? = nil
    ) async -> String {
        guard let workspaceManager,
              let sourceTabID = currentTabID else { return "" }
        workspaceManager.publishActiveComposeTabSnapshot(commitToMemory: true)
        let sourceSelection = workspaceManager.composeTab(with: sourceTabID)?.selection ?? StoredSelection()
        let lookupContext = await agentWorkspaceLookupContext(tabID: sourceTabID, session: sessions[sourceTabID])
        return await buildForkFileContentsBlock(
            selection: sourceSelection,
            tokenCap: tokenCap,
            lookupContext: lookupContext,
            overTokenCapSummaryWillBegin: overTokenCapSummaryWillBegin
        )
    }

    @MainActor
    private func fallbackHandoffTranscript(from items: [AgentChatItem]) -> AgentTranscript {
        AgentTranscriptIO.buildTranscript(
            from: items,
            nextSequenceIndex: (items.map(\.sequenceIndex).max() ?? -1) + 1,
            policy: .canonical,
            compact: false
        )
    }

    /// Resolves the authoritative transcript used for handoff payloads and destination
    /// migration. Prefer the structured transcript because historical/compacted rows
    /// can be absent from the mutable `items` suffix.
    @MainActor
    func resolvedHandoffSourceTranscript(
        for session: TabSession,
        upToItemID: UUID?
    ) -> AgentTranscript? {
        let hasStructuredTranscript = !session.transcript.turns.isEmpty

        if let upToItemID {
            if hasStructuredTranscript {
                return AgentTranscriptIO.isValidHandoffExportCutoffRowID(upToItemID, in: session.transcript)
                    ? session.transcript
                    : nil
            }

            let itemTranscript = fallbackHandoffTranscript(from: session.items)
            if AgentTranscriptIO.isValidHandoffExportCutoffRowID(upToItemID, in: itemTranscript) {
                return itemTranscript
            }

            return nil
        }

        if !hasStructuredTranscript, !session.items.isEmpty {
            return fallbackHandoffTranscript(from: session.items)
        }

        return session.transcript
    }

    /// Build transcript items prefix for the destination session (copies items up through upToItemID,
    /// forces streaming off, drops thinking items).
    @MainActor
    func buildHandoffTranscriptItems(
        sourceTranscript: AgentTranscript,
        upToItemID: UUID
    ) -> [AgentChatItem] {
        AgentTranscriptIO.buildHandoffTranscriptItems(from: sourceTranscript, upToRowID: upToItemID)
    }

    /// Compatibility helper for legacy callers/tests that only have live items.
    @MainActor
    func buildHandoffTranscriptItems(
        sourceItems: [AgentChatItem],
        upToItemID: UUID
    ) -> [AgentChatItem] {
        buildHandoffTranscriptItems(
            sourceTranscript: fallbackHandoffTranscript(from: sourceItems),
            upToItemID: upToItemID
        )
    }

    /// Handoff the current session to a new tab with transcript migration and deferred payload injection.
    /// Creates a duplicate tab, migrates transcript items up to the cutoff, sets the pending handoff
    /// payload (delivered on the destination tab's first user send), and switches to the new tab.
    ///
    /// Delegation-scope `fork` passes an explicit `sourceTabID`, `activateDestination: false` (no
    /// focus change), and `inheritOversightLinks: false` (a scope may not mint links to sessions
    /// outside it). The defaults are the user Handoff/Fork behavior.
    ///
    /// - Returns: The destination tab ID on success.
    @MainActor
    @discardableResult
    func prepareHandoffToNewTab(
        upToItemID: UUID,
        destinationAgent: AgentProviderKind,
        destinationModelRaw: String,
        destinationReasoningEffortRaw: String?,
        sourceTabID explicitSourceTabID: UUID? = nil,
        activateDestination: Bool = true,
        inheritOversightLinks: Bool = true,
        missingImagePolicy: AgentSessionAttachmentStore.HandoffMissingImagePolicy = .strict,
        onImagesOmitted: (@MainActor (Int) -> Void)? = nil,
        isStillAuthorized: (@MainActor () -> Bool)? = nil,
        onConfiguredDestination: (@MainActor (AgentSessionRuntimeStore.WriterIdentity) -> Void)? = nil
    ) async throws -> UUID {
        guard let promptManager,
              let workspaceManager,
              let sourceTabID = explicitSourceTabID ?? currentTabID,
              let sourceSession = sessions[sourceTabID]
        else {
            throw AgentSessionError.noActiveWorkspace
        }

        if let message = sourceSession.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        guard let sourceWorkspaceID = workspaceManager.activeWorkspaceID else {
            throw AgentSessionError.noActiveWorkspace
        }
        let sourceHost = runtimeHost
        let sourceBindingToken = sourceSession.currentRestorationBindingToken
        let sourceTabName = workspaceManager.composeTabName(with: sourceTabID) ?? "Session"
        let sourceAgent = sourceSession.selectedAgent
        let sourceModel = sourceSession.selectedModelRaw
        let sourceParameters = sourceSession.acpModelParameterSelections
        let sourceAutoEditEnabled = sourceSession.autoEditEnabled
        // Capture the exact parent incarnation before the first suspension. If it cannot be resolved,
        // Handoff continues normally but inheritance is skipped; the parent is never rediscovered by
        // session UUID after async payload/tab work.
        let parentLinkEndpoint = linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: sourceTabID)

        guard let sourceTranscript = resolvedHandoffSourceTranscript(
            for: sourceSession,
            upToItemID: upToItemID
        ) else {
            throw AgentSessionError.invalidHandoffCutoff
        }

        // Capture the source's execution authority before the first suspension so the destination
        // receives the same mappings the payload describes. Unknown authority fails before any tab
        // exists; an unbound source keeps today's primary-checkout behavior.
        let sourceWorktreeSnapshot = try captureHandoffSourceWorktreeSnapshot(
            sourceTabID: sourceTabID,
            sourceSession: sourceSession
        )
        // Pin attachment authority alongside the transcript before payload/tab preparation can
        // suspend or the window can switch workspaces.
        let handoffLocation = workspaceManager.activeWorkspace.map {
            WorkspaceSessionLocation($0, root: AgentSessionDataService.defaultWorkspaceRootURL())
        }
        let handoffAttachmentStore = sessionAttachmentsRootURL().map {
            AgentSessionAttachmentStore(rootURL: $0, limits: sessionAttachmentLimits)
        }
        let handoffTemporaryRoot = attachmentWorkspaceDirectoryProvider().map {
            AgentAttachmentStore.managedStorageRootURL(for: $0)
        }

        // 1) Build the handoff payload from the same transcript universe used for migration.
        let payload = await buildHandoffPayload(
            sourceTabID: sourceTabID,
            sourceSession: sourceSession,
            sourceTranscript: sourceTranscript,
            upToItemID: upToItemID
        )

        // 2) Build migrated transcript items (prefix copy up to cutoff, no thinking, no streaming)
        var migratedItems = buildHandoffTranscriptItems(
            sourceTranscript: sourceTranscript,
            upToItemID: upToItemID
        )
        let localAttachments = migratedItems.flatMap(\.attachments).filter {
            if case .localFile = $0.source { true } else { false }
        }

        // Capture the destination through the actual creation owner, before a visible tab can
        // suspend in Oracle cloning or activation. Never claim its later occupant by tab UUID.
        guard runtimeHost === sourceHost,
              workspaceManager.activeWorkspaceID == sourceWorkspaceID,
              sessions[sourceTabID] === sourceSession,
              sourceSession.currentRestorationBindingToken == sourceBindingToken,
              sourceSession.operationAdmissionFailureMessage == nil
        else {
            throw PersistentBindingMutationError.staleTransition
        }
        let requiresCarrier = sourceHost.workspaceActivation != nil && workspaceManager.activeWorkspace?.isEphemeral == false
        let destinationClaim = AgentSessionCreationClaim(workspaceID: sourceWorkspaceID)
        var destinationCreation: FreshSessionCreation?
        guard isStillAuthorized?() ?? true else { throw SessionAdminHostError.authorityEnded }
        guard let destTab = await promptManager.createBackgroundForkComposeTab(
            sourceTabID: sourceTabID,
            named: "\(sourceTabName) (handoff)",
            freshAgentSessionID: destinationClaim.sessionID,
            schedulesWorkspaceSave: !requiresCarrier,
            isMutationContextCurrent: isStillAuthorized,
            onCreated: { [self] tab in
                destinationCreation = captureFreshSessionCreation(tab: tab, claim: destinationClaim)
                return destinationCreation != nil
            }
        ) else {
            if isStillAuthorized?() == false {
                throw SessionAdminHostError.authorityEnded
            }
            throw AgentSessionError.emptySession
        }
        // The visible tab creation is the delegated fork's commit boundary. After it commits,
        // finish the same fork and report its receipt even if authority later ends; never delete it
        // or create a replacement as compensation.
        let destTabID = destTab.id
        guard let destinationCreation,
              runtimeHost === sourceHost,
              freshSessionCreationIsCurrent(destinationCreation)
        else {
            throw SessionAdminPartialForkError(
                sessionID: destinationClaim.sessionID, code: "target_changed",
                detail: "The fork tab was created, but its initial binding changed before preparation."
            )
        }
        let destSession = destinationCreation.session
        let expectedChildBindingToken = destinationCreation.bindingToken
        defer {
            // Only an unfinished preparation is failed. A pinned retry or acknowledged payload
            // survives cancellation; no successor object or binding is ever changed here.
            failSessionCreation(
                destinationCreation,
                message:
                "This fork did not finish preparing its conversation. Create a new fork from the source."
            )
        }
        func destinationIsCurrent() -> Bool {
            // Storage placement can change without rebinding the tab. Copied paths must still
            // belong to the destination's current root at every later preparation boundary.
            runtimeHost === sourceHost && freshSessionCreationIsCurrent(destinationCreation)
                && (localAttachments.isEmpty || sessionAttachmentsRootURL() == handoffAttachmentStore?.rootURL)
        }
        if requiresCarrier {
            guard let command = try? sourceHost.scope.admit(
                session: destSession, expectedWorkspaceID: sourceWorkspaceID, requirement: .creation(destinationCreation)
            ) else {
                throw SessionAdminPartialForkError(
                    sessionID: destinationClaim.sessionID, code: "target_changed",
                    detail: "The fork was created, but its destination changed before the workspace save."
                )
            }
            // Canonical payload writes derive the title from the workspace carrier.
            let saved = await workspaceManager.persistAgentCarrier(expectedChildBindingToken.bindingIdentity)
            guard command.isCurrent, destinationIsCurrent() else {
                throw SessionAdminPartialForkError(
                    sessionID: destinationClaim.sessionID, code: "target_changed",
                    detail: "The fork was created, but its destination changed during the workspace save."
                )
            }
            guard !Task.isCancelled else {
                throw SessionAdminPartialForkError(
                    sessionID: destinationClaim.sessionID, code: "cancelled",
                    detail: "The fork was created, but preparation was cancelled during the workspace save."
                )
            }
            guard saved else {
                throw SessionAdminPartialForkError(
                    sessionID: destinationClaim.sessionID, code: "persist_failed",
                    detail: "The fork tab was created, but its workspace save could not be confirmed. It remains unavailable."
                )
            }
        }
        #if DEBUG
            await test_afterHandoffDestinationCreation?(destSession)
        #endif
        guard destinationIsCurrent() else {
            throw SessionAdminPartialForkError(
                sessionID: destinationClaim.sessionID, code: "target_changed",
                detail: "The fork was created, but its destination changed before chat cloning."
            )
        }

        // 4) Clone Oracle/chat sessions before switching tabs
        var clonedActiveChatSessionID: UUID?
        if let oracleViewModel {
            do {
                _ = try await oracleViewModel.cloneChatSessions(fromTabID: sourceTabID, toTabID: destTabID)
                clonedActiveChatSessionID = workspaceManager.activeChatSessionID(forTabID: destTabID)
            } catch {
                print("[AgentVM] Warning: failed to clone chat sessions for handoff: \(error)")
            }
        }

        #if DEBUG
            await test_afterHandoffChatClone?(destSession)
        #endif
        // Clone completion may arrive after tab replacement or a workspace switch.
        guard destinationIsCurrent(), !Task.isCancelled else {
            throw SessionAdminPartialForkError(
                sessionID: destinationClaim.sessionID, code: "target_changed",
                detail: "The fork was created, but its destination changed during chat cloning."
            )
        }
        var omittedImageCount = 0
        if !localAttachments.isEmpty {
            guard let handoffAttachmentStore else {
                throw SessionAdminPartialForkError(
                    sessionID: destinationClaim.sessionID, code: "attachment_copy_failed",
                    detail: "The fork could not keep its images because conversation attachment storage is unavailable."
                )
            }
            do {
                let copied = try await AgentSessionDataService.shared.copyHandoffAttachments(
                    localAttachments,
                    sourceSessionID: sourceWorktreeSnapshot.sourceSessionID,
                    destinationSessionID: destinationClaim.sessionID,
                    store: handoffAttachmentStore,
                    temporaryRoot: handoffTemporaryRoot,
                    location: handoffLocation,
                    missingImagePolicy: missingImagePolicy
                )
                guard destinationIsCurrent() else {
                    throw PersistentBindingMutationError.staleTransition
                }
                if Task.isCancelled {
                    // Nothing has published these paths or saved this payload yet. Only this
                    // still-current fresh generation may roll back its completed copy. A changed
                    // binding keeps its files, just as the existing failed-creation owner does.
                    handoffAttachmentStore.removeSessionFolder(sessionID: destinationClaim.sessionID)
                    throw CancellationError()
                }
                omittedImageCount = Set(localAttachments.map(\.id)).subtracting(copied.keys).count
                // Keep dead metadata for projection compatibility; omit bytes, not transcript references.
                migratedItems = migratedItems.map { item in
                    var item = item
                    item.attachments = item.attachments.map { attachment in
                        guard case .localFile = attachment.source, let copy = copied[attachment.id] else { return attachment }
                        return AgentFileAttachment(
                            id: attachment.id, source: copy.source,
                            title: attachment.title, createdAt: attachment.createdAt,
                            kind: attachment.kind, fileName: attachment.fileName, byteCount: attachment.byteCount
                        )
                    }
                    return item
                }
            } catch PersistentBindingMutationError.staleTransition {
                throw SessionAdminPartialForkError(
                    sessionID: destinationClaim.sessionID, code: "target_changed",
                    detail: "The fork was created, but its destination changed during image copying."
                )
            } catch {
                throw SessionAdminPartialForkError(
                    sessionID: destinationClaim.sessionID,
                    code: error is CancellationError ? "cancelled" : "attachment_copy_failed",
                    detail: "The fork could not keep its images: \(error.localizedDescription)"
                )
            }
        }
        // 5) Populate only the captured fresh destination.
        destSession.selectedAgent = destinationAgent
        destSession.selectedModelRaw = destinationModelRaw
        destSession.selectedReasoningEffortRaw = destinationReasoningEffortRaw
        if destinationAgent == sourceAgent,
           ACPAIModelCatalog.normalizedCursorModelAlias(destinationModelRaw)
           == ACPAIModelCatalog.normalizedCursorModelAlias(sourceModel)
        {
            destSession.acpModelParameterSelections = sourceParameters
        }
        destSession.autoEditEnabled = sourceAutoEditEnabled
        destSession.replaceItems(migratedItems)
        destSession.hasSentFirstMessage = migratedItems.contains { $0.kind == .user }
        destSession.pendingHandoff = PendingHandoffState(
            payload: payload,
            createdAt: Date(),
            sourceItemID: upToItemID,
            defersProviderLockUntilSend: true,
            isStagedForSend: false
        )
        guard destinationIsCurrent() else {
            throw SessionAdminPartialForkError(
                sessionID: destinationClaim.sessionID, code: "target_changed",
                detail: "The fork was created, but its binding changed before its first save."
            )
        }

        let needsDurableExecutionGate = isStillAuthorized != nil && !sourceWorktreeSnapshot.bindings.isEmpty
        if needsDurableExecutionGate {
            // Save the recovery marker before awaiting mapping installation. If installation or a
            // later write fails, the last acknowledged record already blocks sends after restart.
            destSession.pendingHandoff.executionLocationFailure = AgentSession.incompleteHandoffExecutionLocationMessage
            destSession.isDirty = true
            destSession.saveDebounceTask?.cancel()
            destSession.saveDebounceTask = nil
            let stagedSave = await persistenceRuntime.saveSessionCore(for: destTabID, creationSave: .recovery(destinationCreation))
            guard case let .durablySaved(token) = stagedSave,
                  token == expectedChildBindingToken,
                  destSession.currentRestorationBindingToken == expectedChildBindingToken,
                  destinationIsCurrent()
            else {
                throw SessionAdminPartialForkError(
                    sessionID: expectedChildBindingToken.bindingIdentity.sessionID, code: "persist_failed",
                    detail: "The fork exists, but its blocked recovery state could not be confirmed on disk. \(AgentSession.incompleteHandoffExecutionLocationMessage)"
                )
            }
        }

        // 5b) Install the captured source worktree mappings on the fresh destination through the
        // ordinary transition authority, before a runnable record, activation, or provider turn.
        // The destination gets its own projection ownership; provider identity, merge operations,
        // spawn parentage, and oversight provenance are not copied. A failed delegated fork retains
        // its durable blocker. Failed human Handoff also retains its blocked destination.
        if !sourceWorktreeSnapshot.bindings.isEmpty {
            // Transcript/payload mutation above already armed the ordinary autosave debounce.
            // Disarm it before awaiting installation; step 6 saves the installed mappings. The
            // delegated path already saved an inert recovery record with a durable send blocker.
            // The background tab is visible, so also hold the existing initial-worktree send gate:
            // the destination must not start a provider turn on the primary checkout mid-install.
            destSession.isInstallingHandoffWorktreeBindings = true
            destSession.isPreparingInitialWorktree = true
            destSession.saveDebounceTask?.cancel()
            destSession.saveDebounceTask = nil
            do {
                defer {
                    destSession.isInstallingHandoffWorktreeBindings = false
                    destSession.isPreparingInitialWorktree = false
                }
                try await installHandoffDestinationWorktreeBindings(
                    sourceWorktreeSnapshot,
                    sourceTabID: sourceTabID,
                    sourceSession: sourceSession,
                    destinationTabID: destTabID,
                    destinationSession: destSession,
                    creationHandle: destinationCreation
                )
            } catch {
                throw SessionAdminPartialForkError(
                    sessionID: expectedChildBindingToken.bindingIdentity.sessionID, code: "worktree_install_failed",
                    detail: "The fork is retained but unavailable because its worktree preparation failed: \(error.localizedDescription)"
                )
            }
            guard destinationIsCurrent() else {
                throw SessionAdminPartialForkError(
                    sessionID: expectedChildBindingToken.bindingIdentity.sessionID, code: "target_changed",
                    detail: "The fork was created, but its binding changed during worktree preparation."
                )
            }
        }

        if needsDurableExecutionGate {
            // The creation owner remains the runtime gate. A previously acknowledged recovery
            // record keeps restart blocked until this complete payload replaces it atomically.
            destSession.pendingHandoff.executionLocationFailure = nil
            destSession.isDirty = true
        }
        guard !Task.isCancelled else {
            throw SessionAdminPartialForkError(
                sessionID: destinationClaim.sessionID, code: "cancelled",
                detail: "The fork was created, but initial configuration was cancelled. It remains unavailable."
            )
        }
        let configuredSave = await commitConfiguredSessionCreationResult(handle: destinationCreation)
        guard case .durablySaved = configuredSave else {
            let reason: String = switch configuredSave {
            case let .failed(failure): failure.message
            case let .deferred(message): message
            case .durablySaved, .notRequired: "Its exact configuration did not acknowledge a durable first save."
            }
            throw SessionAdminPartialForkError(
                sessionID: expectedChildBindingToken.bindingIdentity.sessionID, code: "persist_failed",
                detail: "The fork exists, but its configured first save did not complete: \(reason)"
            )
        }
        guard destinationIsCurrent() else {
            throw SessionAdminPartialForkError(
                sessionID: destinationClaim.sessionID, code: "target_changed",
                detail: "The fork was saved, but its destination changed during its first save."
            )
        }
        if let onConfiguredDestination {
            // Return the exact creation receipt, not a tab ID that an awaiting administrator
            // could later resolve to a replacement. Query the writer without admitting new work:
            // retirement or late cancellation cannot undo an acknowledged configured save.
            guard let writer = try? runtimeWriter(sessionID: destinationClaim.sessionID),
                  writer.scope === runtimeSessionStore, writer.session === destSession,
                  writer.restoration == expectedChildBindingToken
            else {
                throw SessionAdminPartialForkError(
                    sessionID: destinationClaim.sessionID, code: "target_changed",
                    detail: "The fork was saved, but its exact destination writer changed before acknowledgement."
                )
            }
            onConfiguredDestination(writer.identity)
        }
        // Acknowledged configured durability cannot be undone by late cancellation. Keep the
        // saved session and omit optional inheritance/focus changes when its caller has ended.
        if Task.isCancelled {
            if omittedImageCount > 0 { onImagesOmitted?(omittedImageCount) }
            return destTabID
        }
        let childEndpoint = linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: destTabID)

        // Only the canonical user Handoff/Fork path invokes inheritance. It settles before the tab
        // switch and therefore before a destination composer can claim its first provider turn.
        if inheritOversightLinks,
           let parentLinkEndpoint,
           let childEndpoint,
           parentLinkEndpoint != childEndpoint,
           !Task.isCancelled
        {
            _ = await agentSessionLinkInheritanceHandler(parentLinkEndpoint, childEndpoint)
        }

        guard destinationIsCurrent() else {
            throw SessionAdminPartialForkError(
                sessionID: destinationClaim.sessionID, code: "target_changed",
                detail: "The fork was saved, but its destination changed before activation."
            )
        }
        guard activateDestination else {
            if omittedImageCount > 0 { onImagesOmitted?(omittedImageCount) }
            return destTabID
        }
        // 7) Switch to the destination tab, focus the cloned active Oracle chat if one
        //    exists, then update active bindings for the handoff session.
        await promptManager.switchComposeTab(destTabID)
        if let oracleViewModel,
           let clonedActiveChatSessionID
        {
            await oracleViewModel.focusSession(clonedActiveChatSessionID, forTab: destTabID)
        }
        guard destinationIsCurrent() else {
            throw SessionAdminPartialForkError(
                sessionID: destinationClaim.sessionID, code: "target_changed",
                detail: "The fork was saved, but its destination changed during activation."
            )
        }
        updateBindingsFromSession(destSession)
        if omittedImageCount > 0 { onImagesOmitted?(omittedImageCount) }

        return destTabID
    }

    /// Source execution authority captured by Handoff before any suspension. `sourceSessionID` pins
    /// the exact source incarnation so later revalidation never rediscovers bindings from another one.
    typealias HandoffSourceWorktreeSnapshot = AgentModeHandoffSourceWorktreeSnapshot

    private func captureHandoffSourceWorktreeSnapshot(
        sourceTabID: UUID,
        sourceSession: TabSession
    ) throws -> HandoffSourceWorktreeSnapshot {
        guard let sourceSessionID = sourceSession.activeAgentSessionID else {
            // Worktree bindings are only installed on a bound session identity, so a source without
            // one has never been bound and keeps the existing primary-checkout Handoff behavior.
            guard sourceSession.worktreeBindings.isEmpty else {
                throw AgentSessionError.handoffExecutionLocationUnavailable(
                    "The source conversation's worktree authority is unavailable."
                )
            }
            return HandoffSourceWorktreeSnapshot(sourceSessionID: nil, bindings: [])
        }
        guard !sourceSession.worktreeBindingTransitionInProgress,
              !sourceSession.isChangingExecutionLocation,
              !sourceSession.isPreparingInitialWorktree
        else {
            throw AgentSessionError.handoffExecutionLocationUnavailable(
                "The source conversation is changing its execution location. Try again after it settles."
            )
        }
        // Hydrated-empty is genuinely unbound; unhydrated or unresolvable authority is unknown and
        // must not be mistaken for the primary checkout.
        guard case let .hydrated(bindings) = worktreeBindingState(
            forAgentSessionID: sourceSessionID,
            tabID: sourceTabID
        ) else {
            throw AgentSessionError.handoffExecutionLocationUnavailable(
                "The source conversation's worktree authority could not be resolved."
            )
        }
        if !bindings.isEmpty {
            do {
                try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(bindings)
            } catch {
                throw AgentSessionError.handoffExecutionLocationUnavailable(
                    "The source worktree is no longer available: \(error.localizedDescription)"
                )
            }
        }
        return HandoffSourceWorktreeSnapshot(sourceSessionID: sourceSessionID, bindings: bindings)
    }

    /// Returns the source's current bindings when they still name the captured execution location.
    /// Comparison uses execution identity (logical root -> repository, worktree, path) rather than
    /// whole structs, so branch/head metadata refreshed while the source works in the same worktree
    /// does not abort Handoff.
    private func revalidateHandoffSourceWorktreeSnapshot(
        _ snapshot: HandoffSourceWorktreeSnapshot,
        sourceTabID: UUID,
        sourceSession: TabSession
    ) throws -> [AgentSessionWorktreeBinding] {
        guard let sourceSessionID = snapshot.sourceSessionID,
              sessions[sourceTabID] === sourceSession,
              sourceSession.activeAgentSessionID == sourceSessionID,
              !sourceSession.worktreeBindingTransitionInProgress,
              !sourceSession.isChangingExecutionLocation,
              !sourceSession.isPreparingInitialWorktree,
              case let .hydrated(currentBindings) = worktreeBindingState(
                  forAgentSessionID: sourceSessionID,
                  tabID: sourceTabID
              ),
              currentBindings.count == snapshot.bindings.count,
              Self.executionRootMappings(currentBindings) == Self.executionRootMappings(snapshot.bindings)
        else {
            throw AgentSessionError.handoffExecutionLocationUnavailable(
                "The source conversation's execution location changed during Handoff. Try again."
            )
        }
        do {
            try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(currentBindings)
        } catch {
            throw AgentSessionError.handoffExecutionLocationUnavailable(
                "The source worktree is no longer available: \(error.localizedDescription)"
            )
        }
        return currentBindings
    }

    /// Installs the captured source mappings on a fresh, never-activated Handoff destination through
    /// the established initial-start transition, which materializes the destination's own projection
    /// ownership before publishing its bindings.
    private func installHandoffDestinationWorktreeBindings(
        _ snapshot: HandoffSourceWorktreeSnapshot,
        sourceTabID: UUID,
        sourceSession: TabSession,
        destinationTabID: UUID,
        destinationSession: TabSession,
        creationHandle: AgentSessionCreationHandle
    ) async throws {
        #if DEBUG
            if let hook = test_beforeHandoffDestinationWorktreeInstall {
                await hook()
            }
        #endif
        try Task.checkCancellation()
        let installBindings = try revalidateHandoffSourceWorktreeSnapshot(
            snapshot,
            sourceTabID: sourceTabID,
            sourceSession: sourceSession
        )
        guard sessions[destinationTabID] === destinationSession,
              let destinationSessionID = destinationSession.activeAgentSessionID,
              destinationSessionID != snapshot.sourceSessionID,
              destinationSession.worktreeBindings.isEmpty
        else {
            throw ExecutionLocationTransitionError.stale
        }
        let stagedHandoff = destinationSession.pendingHandoff
        let destinationBindingToken = destinationSession.currentRestorationBindingToken
        _ = try await transitionWorktreeBindings(
            installBindings,
            forSessionID: destinationSessionID,
            intent: .initialSend,
            creationHandle: creationHandle
        )
        guard sessions[destinationTabID] === destinationSession,
              destinationSession.currentRestorationBindingToken == destinationBindingToken,
              destinationSession.activeAgentSessionID == destinationSessionID,
              destinationSession.worktreeBindings == installBindings
        else {
            throw ExecutionLocationTransitionError.stale
        }
        // The fresh destination has no provider runtime to recover; the transition's resume-recovery
        // staging must never replace the Handoff payload staged for its first send.
        if destinationSession.pendingHandoff != stagedHandoff {
            destinationSession.pendingHandoff = stagedHandoff
            destinationSession.isDirty = true
        }
        guard sessions[destinationTabID] === destinationSession,
              destinationSession.activeAgentSessionID == destinationSessionID,
              destinationSession.worktreeBindings == installBindings
        else {
            throw ExecutionLocationTransitionError.stale
        }
        // The transition awaited; the payload and mappings must still describe the same source.
        _ = try revalidateHandoffSourceWorktreeSnapshot(
            snapshot,
            sourceTabID: sourceTabID,
            sourceSession: sourceSession
        )
    }

    /// Builds a handoff transcript XML from the resolved source transcript using the shared
    /// priority-based budgeting policy from `AgentTranscriptIO.buildForkTranscriptXML`.
    /// Tool calls are dropped first, then intermediate assistant narration, then
    /// system/error context, and finally whole oldest essential turns if needed.
    private func buildForkTranscriptXML(
        from transcript: AgentTranscript,
        upToItemID: UUID? = nil,
        maxTranscriptItems: Int = 200,
        maxToolArgsCharacters: Int = 2000
    ) -> String {
        AgentTranscriptIO.buildForkTranscriptXML(
            from: transcript,
            upToRowID: upToItemID,
            maxTranscriptItems: maxTranscriptItems,
            maxToolArgsCharacters: maxToolArgsCharacters
        )
    }

    /// Compatibility wrapper for callers with a session; resolves historical rows against
    /// the structured transcript rather than the mutable working suffix.
    private func buildForkTranscriptXML(
        from source: TabSession,
        upToItemID: UUID? = nil,
        maxTranscriptItems: Int = 200,
        maxToolArgsCharacters: Int = 2000
    ) -> String {
        guard let transcript = resolvedHandoffSourceTranscript(for: source, upToItemID: upToItemID) else {
            return AgentTranscriptIO.buildForkTranscriptXML(
                from: .empty,
                upToRowID: nil,
                maxTranscriptItems: maxTranscriptItems,
                maxToolArgsCharacters: maxToolArgsCharacters
            )
        }
        return buildForkTranscriptXML(
            from: transcript,
            upToItemID: upToItemID,
            maxTranscriptItems: maxTranscriptItems,
            maxToolArgsCharacters: maxToolArgsCharacters
        )
    }

    /// Builds the file contents block for the fork payload.
    /// If the selection token count exceeds the cap, falls back to the formatted
    /// selection reply summary (same format as the manage_selection tool response).
    @MainActor
    private func buildForkFileContentsBlock(
        selection: StoredSelection,
        tokenCap: Int,
        lookupContext: WorkspaceLookupContext,
        overTokenCapSummaryWillBegin: (() async -> Void)? = nil
    ) async -> String {
        guard let promptManager else { return "" }
        let tokenCounter = promptManager.tokenCountingViewModel
        tokenCounter.suspendAutomaticRecounts()
        defer { tokenCounter.resumeAutomaticRecounts() }

        return await AgentProviderContextBuilder.forkFileContentsBlock(
            selection: selection,
            tokenCap: tokenCap,
            store: promptManager.workspaceFileContextStore,
            lookupContext: lookupContext,
            overTokenCapSummaryProvider: { [weak self] selection, lookupContext, presentation in
                guard let self, let mcp = mcpServer else { return nil }
                let reply = await mcp.buildBorrowedTabSelectionReply(
                    codemapPresentation: presentation,
                    from: selection,
                    includeBlocks: false,
                    display: .relative,
                    lookupContext: lookupContext
                )
                let summary = ToolOutputFormatter.formatSelectionReplyToString(reply)
                return """
                <selection_summary>
                \(summary)
                </selection_summary>
                """
            },
            overTokenCapSummaryWillBegin: overTokenCapSummaryWillBegin
        )
    }
}
