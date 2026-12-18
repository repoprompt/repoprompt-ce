import Combine
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptHTTPProviders
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import SwiftUI

extension OracleViewModel {
    // MARK: - Externally Used Methods

    @MainActor
    func setupSendPromptAction() {
        promptViewModel.sendPromptAction = { [weak self] in
            Task { [weak self] in
                guard let self else { return }
                await sendPromptFromPromptViewModel()
            }
        }
    }

    /// Deletes the given session from disk and memory, mimicking the old logic.
    /// 1) If it has a file URL, we remove the file from disk via `chatData`.
    /// 2) Animate removal from `sessions`.
    /// 3) If this was the current session, switch to another or create a new one.
    @MainActor
    func deleteSession(_ session: ChatSession) async {
        await OracleBackgroundInvocationRegistry.shared.drainSingle(chatID: session.id)
        let admission = OracleHistoryAdmission.shared
        guard admission.close(.session(session.workspaceID, session.id), workspace: workspaceForOracleAdmission(session.workspaceID)) else { return }
        defer { admission.reopen(.session(session.workspaceID, session.id)) }
        let invalidateDeletedSnapshot = captureChatSessionCatalogDeletionFence(for: session.workspaceID, sessionID: session.id)
        do {
            if try await deleteOracleGroupIfNeeded(containing: session) { return }
        } catch {
            setSessionOperationError(error.asFriendlyString())
            return
        }
        setSessionOperationError(nil)
        sessionSwitchGeneration += 1
        if invalidateDeletedSnapshot.isCurrent(), isSessionStreaming(session.id) {
            await cancelAIResponse(
                in: session.id,
                skipPartialParseAndSave: true,
                cleanupOwnerIsCurrent: invalidateDeletedSnapshot.isCurrent
            )
        }
        if invalidateDeletedSnapshot.isCurrent() { clearMCPSessionUIState(for: session.id) }
        do {
            var target = session.fileURL
            if target == nil, let id = session.workspaceID, let workspace = workspaceManager.workspace(withID: id) {
                target = try await chatData.oracleSession(id: session.id, workspace: workspace)?.fileURL
            }
            if let target, invalidateDeletedSnapshot.isCurrent() {
                guard let workspace = workspaceForOracleAdmission(session.workspaceID) else { throw OracleGroupClaimError.conflict }
                try await chatData.deleteChatSessionFile(target, id: session.id, for: workspace)
            }
        } catch {
            setSessionOperationError(error.asFriendlyString())
            return
        }

        OracleBackgroundInvocationRegistry.shared.removeSettledSingles(chatID: session.id)
        // 2) Remove from in-memory list with animation on the main actor
        #if DEBUG
            await workspaceChatSessionDeletionBeforeCommitForTesting?(session.id)
        #endif
        guard invalidateDeletedSnapshot.isCurrent() else { return }
        invalidateDeletedSnapshot.invalidate()
        withAnimation {
            guard let idx = sessions.firstIndex(where: { $0.id == session.id }) else { return }
            purgeSessionStorage(session.id)
            sessions.remove(at: idx)

            if let tabID = session.composeTabID,
               workspaceManager.activeChatSessionID(forTabID: tabID) == session.id
            {
                let replacement = sessions
                    .filter { $0.composeTabID == tabID }
                    .sorted(by: { $0.savedAt > $1.savedAt })
                    .first
                workspaceManager.setActiveChatSessionID(replacement?.id, forTabID: tabID)
            }

            // If the deleted session was active, pick a new session or create one
            if session.id == currentSessionID {
                Task { [weak self] in
                    await self?.ensureActiveSessionForCurrentTab(createIfMissing: true)
                }
            }
        }
    }

    // MARK: - Clearing All Chats

    @MainActor
    func clearAllChats() async {
        // Capture the owner before any cancellation or disk suspension.
        guard let activeWS = workspaceManager.activeWorkspace else {
            print("No active workspace found; nothing to clear.")
            return
        }

        let admission = OracleHistoryAdmission.shared
        guard admission.close(.workspace(activeWS.id), workspace: activeWS) else { return }
        defer { admission.reopen(.workspace(activeWS.id)) }
        let invalidateDeletedSnapshot = captureChatSessionCatalogDeletionFence(for: activeWS.id)
        OracleConversationHistory.cancelSingles(workspaceID: activeWS.id)
        await OracleBackgroundInvocationRegistry.shared.closeAll(workspaceID: activeWS.id).value
        await admission.drainGroups(workspaceID: activeWS.id)
        await cancelAllActiveSessionStreams(cleanupOwnerIsCurrent: invalidateDeletedSnapshot.isCurrent)
        await drainTrackedAutosaves(for: activeWS.id)
        guard invalidateDeletedSnapshot.isCurrent(), isActiveChatWorkspace(activeWS) else { return }

        // 2) Delete chat JSON files only for this workspace
        do {
            _ = try await chatData.chatSessionFiles(for: activeWS, requiringCompleteHistory: true)
            guard invalidateDeletedSnapshot.isCurrent(), isActiveChatWorkspace(activeWS) else { return }
            let store = AppDomainRuntimeComposition.shared.oracleConversationStore
            try await store.deleteAllGroups(
                ownerKind: "app-tab",
                identifierPrefix: "workspace:\(activeWS.id.uuidString):tab:",
                validateDeletion: chatData.groupDeletionGuard(for: activeWS, requiringCompleteHistory: true)
            )
            let files = try await chatData.chatSessionFiles(for: activeWS, requiringCompleteHistory: true)
            for file in files {
                try await chatData.deleteChatSessionFile(file, id: nil, for: activeWS, requiringCompleteHistory: true)
            }
            guard try await chatData.chatSessionFiles(for: activeWS, requiringCompleteHistory: true).isEmpty
            else { throw WorkspaceSessionLocation.Failure.conflictingHistory }
        } catch {
            setSessionOperationError(error.asFriendlyString())
            return
        }
        setSessionOperationError(nil)
        OracleBackgroundInvocationRegistry.shared.removeSettledWorkspace(activeWS.id)

        // 3) An obsolete deletion must not clear a successor workspace/root's runtime state.
        guard invalidateDeletedSnapshot.isCurrent(), isActiveChatWorkspace(activeWS) else { return }
        invalidateDeletedSnapshot.invalidate()
        sessions.removeAll()
        dropMessagesSafely()
        cleanupShadowHolders()
        clearAllSessionStorage()
        currentSessionID = nil

        if let workspace = workspaceManager.activeWorkspace {
            for tab in workspace.composeTabs {
                workspaceManager.setActiveChatSessionID(nil, forTabID: tab.id)
            }
        }

        await startNewChatSession()
    }

    @MainActor
    func handleActiveComposeTabChanged(tabID: UUID?) async {
        refreshSessionLists()
        guard !isSwitchingTabsForSession else { return }
        guard tabID != nil else { return }
        _ = await ensureActiveSessionForCurrentTab(createIfMissing: true, fromPresentation: true)
    }

    @MainActor
    @discardableResult
    func ensureActiveSessionForCurrentTab(createIfMissing: Bool = true, fromPresentation: Bool = false) async -> UUID? {
        guard let tabID = promptViewModel.activeComposeTabID else { return nil }

        if let activeID = workspaceManager.activeChatSessionID(forTabID: tabID),
           sessions.contains(where: { $0.id == activeID })
        {
            await switchToSession(activeID, setActiveForTab: false)
            return activeID
        }

        if let candidate = sessions(forTabID: tabID)
            .sorted(by: { $0.savedAt > $1.savedAt })
            .first
        {
            workspaceManager.setActiveChatSessionID(candidate.id, forTabID: tabID)
            await switchToSession(candidate.id, setActiveForTab: false)
            return candidate.id
        }

        guard createIfMissing else { return nil }
        await startNewChatSession(tabID: tabID, fromPresentation: fromPresentation)
        return currentSessionID
    }

    @MainActor
    @discardableResult
    func ensureSessionLoadedForBackground(
        _ session: ChatSession,
        contextBuilderScope: ContextBuilderOracleLaneScope? = nil
    ) async -> ChatSession? {
        guard contextBuilderScope?.isLive != false else { return nil }
        let needsLoad = sessionNeedsMessageLoad(session)
        guard needsLoad else { return session }

        var resolved = session
        if session.isListStub {
            do {
                guard let workspace = workspaceManager.activeWorkspace,
                      session.workspaceID == nil || session.workspaceID == workspace.id,
                      let full = try await chatData.oracleSession(id: session.id, workspace: workspace),
                      full.composeTabID == session.composeTabID, isActiveChatWorkspace(workspace) else { return nil }
                resolved = full
            } catch {
                print("Warning: Failed to load full session for background use: \(error)")
                return nil
            }
        }

        guard contextBuilderScope?.isLive != false else { return nil }
        if let idx = sessions.firstIndex(where: { $0.id == resolved.id }) {
            sessions[idx] = resolved
        }
        await reloadSessionFromMemory(resolved, contextBuilderScope: contextBuilderScope)
        return resolved
    }

    @MainActor
    func ensureTabForSession(
        _ session: ChatSession,
        contextBuilderScope: ContextBuilderOracleLaneScope? = nil
    ) async -> UUID? {
        guard contextBuilderScope?.isLive != false else { return nil }
        if let tabID = session.composeTabID,
           workspaceManager.composeTab(with: tabID) != nil
        {
            return tabID
        }

        guard let newTab = await promptViewModel.createBackgroundComposeTab(
            strategy: .blank,
            name: session.name
        ) else { return nil }

        // The tab already exists: link it even if the lane expired meanwhile, rather than leave an
        // unlinked tab behind. Callers re-check the lane before any further work.
        var updatedTab = newTab
        updatedTab.selection = StoredSelection(
            selectedPaths: session.selectedFilePaths,
            slices: [:],
            codemapAutoEnabled: true
        )
        // Note: Chat session prompt IDs are managed separately from compose tab meta prompts.
        // Don't write session.selectedPromptIDs into tab.selectedMetaPromptIDs as they are
        // different concepts (chat prompts vs copy/clipboard meta prompts).
        updatedTab.activeSubView = nil
        workspaceManager.updateComposeTabStoredOnly(updatedTab)

        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[idx].composeTabID = updatedTab.id
            refreshSessionLists()
            let sessionToSave = sessions[idx]
            scheduleTrackedAutosave(for: sessionToSave) { [weak self] in
                guard let self else { return }
                _ = try? await autosaveSession(sessionToSave)
            }
        }

        return updatedTab.id
    }

    @MainActor
    func assignSession(_ sessionID: UUID, toTabID tabID: UUID, setActiveForTab: Bool) async {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[idx].composeTabID = tabID
        refreshSessionLists()
        if setActiveForTab {
            workspaceManager.setActiveChatSessionID(sessionID, forTabID: tabID)
        }
        let sessionToSave = sessions[idx]
        scheduleTrackedAutosave(for: sessionToSave) { [weak self] in
            guard let self else { return }
            _ = try? await autosaveSession(sessionToSave)
        }
    }

    // MARK: - Workspace Switch Handling

    /// Catalog ownership is bookkeeping, not permission authority. Same-owner hydration must
    /// retain live messages, queries and pins; explicit per-session reload still reads disk.
    func prepareChatSessionCatalog(for workspace: WorkspaceModel) {
        let storagePath = workspace.customStoragePath?.standardizedFileURL
        if chatSessionCatalogWorkspaceID != nil,
           chatSessionCatalogWorkspaceID != workspace.id || chatSessionCatalogStoragePath != storagePath
        {
            invalidateWorkspaceChatSessionLoads()
            sessions.removeAll()
            dropMessagesSafely()
            cleanupShadowHolders()
            clearAllSessionStorage()
            currentSessionID = nil
        }
        chatSessionCatalogWorkspaceID = workspace.id
        chatSessionCatalogStoragePath = storagePath
        hydrateActiveOracleTurns(workspaceID: workspace.id)
    }

    /// Logical deletion invalidates every older disk snapshot, including disk-only entries.
    func invalidateWorkspaceChatSessionLoads() {
        workspaceChatSessionLoadGeneration += 1
    }

    /// Capture before deletion suspends; an old owner must not invalidate a successor's restore.
    func captureChatSessionCatalogDeletionFence(
        for workspaceID: UUID?, sessionID: UUID? = nil
    ) -> (invalidate: @MainActor () -> Void, isCurrent: @MainActor () -> Bool) {
        let ownerID = chatSessionCatalogWorkspaceID
        let storagePath = chatSessionCatalogStoragePath
        // Legacy disk headers can omit workspaceID. Only exact current-catalog membership
        // supplies that bookkeeping fallback; it never grants continuation or routing authority.
        let belongsToOwner = workspaceID == ownerID ||
            (workspaceID == nil && sessions.contains { $0.id == sessionID })
        let isCurrent: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return chatSessionCatalogWorkspaceID == ownerID && chatSessionCatalogStoragePath == storagePath
        }
        return ({ [weak self] in
            guard let self, ownerID != nil, belongsToOwner, isCurrent() else { return }
            invalidateWorkspaceChatSessionLoads()
        }, isCurrent)
    }

    func isActiveChatWorkspace(_ workspace: WorkspaceModel?) -> Bool {
        workspace?.id == workspaceManager.activeWorkspace?.id &&
            workspace?.customStoragePath?.standardizedFileURL == workspaceManager.activeWorkspace?.customStoragePath?.standardizedFileURL &&
            workspace?.registeredDocumentURL?.standardizedFileURL == workspaceManager.activeWorkspace?.registeredDocumentURL?.standardizedFileURL
    }

    @MainActor
    func handleWorkspaceSwitched(to newWorkspace: WorkspaceModel?) async {
        // A delayed listener callback must not clear a newer workspace's runtime ownership.
        guard isActiveChatWorkspace(newWorkspace) else { return }
        if let newWorkspace { prepareChatSessionCatalog(for: newWorkspace) }
        invalidateWorkspaceChatSessionLoads()
        let chatSessionLoadGeneration = workspaceChatSessionLoadGeneration

        #if DEBUG
            let chatWorkspaceSwitchStartMS = restorePerfRecorder.timestampMSIfEnabled()
            restorePerfRecorder.event(
                "chat.workspaceSwitch.begin",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(newWorkspace?.id),
                    "hasWorkspace": "\(newWorkspace != nil)",
                    "sessionsBefore": "\(sessions.count)",
                    "currentSessionID": restorePerfRecorder.shortID(currentSessionID)
                ]
            )
        #endif
        // If there's no new workspace, clear sessions or do fallback
        guard let workspace = newWorkspace else {
            chatSessionCatalogWorkspaceID = nil
            chatSessionCatalogStoragePath = nil
            // Clear sessions
            #if DEBUG
                let clearStateStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            sessions.removeAll()
            dropMessagesSafely()
            cleanupShadowHolders()
            clearAllSessionStorage()
            currentSessionID = nil
            #if DEBUG
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.clearState",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(nil),
                        "duration": clearStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.end",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(nil),
                        "sessionsAfter": "\(sessions.count)",
                        "currentSessionID": restorePerfRecorder.shortID(currentSessionID),
                        "outcome": "clearedNoWorkspace",
                        "duration": chatWorkspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        // 1) Clear any current sessions
        #if DEBUG
            let clearStateStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        #if DEBUG
            restorePerfRecorder.event(
                "chat.workspaceSwitch.clearState",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "duration": clearStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        // 2) Load all sessions from the newly active workspace's Chats/ folder
        #if DEBUG
            var listedFiles: [URL] = []
            let listSessionsStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        do {
            let files = try await chatData.chatSessionFiles(for: workspace)
            #if DEBUG
                listedFiles = files
            #endif
            #if DEBUG
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.listSessions",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "fileCount": "\(files.count)",
                        "outcome": "success",
                        "duration": listSessionsStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            #if DEBUG
                let loadStubsStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            let batch = try await chatData.listedChatSessionStubs(
                from: files, for: workspace,
                maxConcurrent: workspaceSwitchChatStubLoadConcurrency
            )

            #if DEBUG
                await workspaceChatSessionLoadBeforePublicationForTesting?(workspace.id, chatSessionLoadGeneration)
            #endif

            guard chatSessionLoadGeneration == workspaceChatSessionLoadGeneration,
                  isActiveChatWorkspace(workspace)
            else {
                #if DEBUG
                    restorePerfRecorder.event(
                        "chat.workspaceSwitch.loadStubs",
                        fields: [
                            "workspaceID": restorePerfRecorder.shortID(workspace.id),
                            "fileCount": "\(files.count)",
                            "loaded": "\(batch.loadedCount)",
                            "failed": "\(batch.failedCount)",
                            "mode": "boundedConcurrent",
                            "concurrencyLimit": "\(workspaceSwitchChatStubLoadConcurrency)",
                            "outcome": "staleDiscarded",
                            "duration": loadStubsStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                        ]
                    )
                    restorePerfRecorder.event(
                        "chat.workspaceSwitch.end",
                        fields: [
                            "workspaceID": restorePerfRecorder.shortID(workspace.id),
                            "sessionsAfter": "\(sessions.count)",
                            "currentSessionID": restorePerfRecorder.shortID(currentSessionID),
                            "outcome": "staleDiscarded",
                            "duration": chatWorkspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                        ]
                    )
                #endif
                return
            }

            for failure in batch.failures {
                print("Could not load session at \(failure.fileURL): \(failure.message)")
            }
            // Live entries may have been admitted or updated after the disk snapshot began.
            // Never replace their authority, loaded messages or active query ownership with stubs.
            let liveIDs = Set(sessions.map(\.id))
            sessions.append(contentsOf: batch.sessions.filter { !liveIDs.contains($0.id) })
            #if DEBUG
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.loadStubs",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "fileCount": "\(batch.requestedCount)",
                        "loaded": "\(batch.loadedCount)",
                        "failed": "\(batch.failedCount)",
                        "mode": "boundedConcurrent",
                        "concurrencyLimit": "\(workspaceSwitchChatStubLoadConcurrency)",
                        "outcome": "success",
                        "duration": loadStubsStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
        } catch {
            #if DEBUG
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.listSessions",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "fileCount": "\(listedFiles.count)",
                        "outcome": "error",
                        "duration": listSessionsStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            print("Error listing chat sessions in new workspace: \(error)")
        }

        guard chatSessionLoadGeneration == workspaceChatSessionLoadGeneration,
              isActiveChatWorkspace(workspace)
        else {
            #if DEBUG
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.end",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "sessionsAfter": "\(sessions.count)",
                        "currentSessionID": restorePerfRecorder.shortID(currentSessionID),
                        "outcome": "staleBeforeEnsureActiveSession",
                        "duration": chatWorkspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        // Suppression belongs only to implicit restoration, never a retained live chat.
        skipAutosaveCurrentSessionOnce = currentSessionID == nil
        defer { skipAutosaveCurrentSessionOnce = false }

        #if DEBUG
            let ensureActiveSessionStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        await ensureActiveSessionForCurrentTab(createIfMissing: true, fromPresentation: true)
        #if DEBUG
            restorePerfRecorder.event(
                "chat.workspaceSwitch.ensureActiveSession",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "duration": ensureActiveSessionStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
            restorePerfRecorder.event(
                "chat.workspaceSwitch.end",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "sessionsAfter": "\(sessions.count)",
                    "currentSessionID": restorePerfRecorder.shortID(currentSessionID),
                    "outcome": "completed",
                    "duration": chatWorkspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
    }

    // MARK: - Session Management

    /// Creates a brand-new ChatSession object, clearing the in-memory messages.
    /// If there’s an old session with unsaved messages, tries to save it first.
    @MainActor
    @discardableResult
    func startNewChatSession(
        id: UUID = UUID(),
        name: String = "New Chat",
        workspaceID: UUID? = nil,
        tabID: UUID? = nil,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil,
        oracleGroupID: UUID? = nil,
        oracleLaneIndex: Int? = nil,
        oracleGroupSize: Int? = nil,
        oracleModelRaw: String? = nil,
        activateInUI: Bool = true,
        setActiveForTab: Bool = true,
        reuseBlankSession: Bool = true,
        fromPresentation: Bool = false
    ) async -> UUID? {
        _ = fromPresentation
        if let activeWorkspace = workspaceManager.activeWorkspace,
           workspaceID == nil || workspaceID == activeWorkspace.id
        {
            prepareChatSessionCatalog(for: activeWorkspace)
        }
        let resolvedTabID = tabID ?? promptViewModel.activeComposeTabID

        // If there's already a blank session with that name, just switch to it
        if reuseBlankSession, let existingIndex = sessions.firstIndex(where: {
            $0.name == name &&
                $0.effectiveMessageCount == 0 &&
                $0.composeTabID == resolvedTabID &&
                $0.agentModeSessionID == agentModeSessionID &&
                $0.agentModeRunID == agentModeRunID &&
                OracleBackgroundInvocationRegistry.shared.singleReservation(chatID: $0.id) == nil
        }) {
            let existingID = sessions[existingIndex].id
            if setActiveForTab, let resolvedTabID {
                workspaceManager.setActiveChatSessionID(existingID, forTabID: resolvedTabID)
            }
            if activateInUI {
                currentSessionID = existingID
                setDisplayedSession(existingID)
                promptViewModel.selectedPromptIDsForChat.removeAll()
                promptViewModel.updateSelectedInstructions()
                unloadNonCurrentSessions()
            }
            return existingID
        }

        // Attempt saving the existing session if we have unsaved messages
        if let existingSession = currentSession {
            let hasMessages = !(messageStore[existingSession.id]?.isEmpty ?? messages.isEmpty)
            if hasMessages, !isSessionStreaming(existingSession.id) {
                autosaveChatHistory(for: existingSession.id, force: true)
            }
        }

        if activateInUI {
            promptViewModel.selectedPromptIDsForChat.removeAll()
            promptViewModel.updateSelectedInstructions()
        }

        // Capture current selections so the session restores them later
        let currentSelectedPaths: [String]
        let currentSelectedPrompts: [UUID]
        if !activateInUI, let resolvedTabID,
           let tab = workspaceManager.composeTab(with: resolvedTabID)
        {
            currentSelectedPaths = tab.selection.selectedPaths
            currentSelectedPrompts = tab.selectedMetaPromptIDs
        } else {
            currentSelectedPaths = promptViewModel.fileManager.selectedFiles.map(\.fullPath)
            currentSelectedPrompts = Array(promptViewModel.selectedPromptIDs)
        }
        let preferredModelName = promptViewModel.preferredModel
        let selectedChatPresetId = promptViewModel.selectedChatPresetID

        let newSession = ChatSession(
            id: id,
            workspaceID: workspaceID ?? workspaceManager.activeWorkspace?.id,
            composeTabID: resolvedTabID,
            agentModeSessionID: agentModeSessionID,
            agentModeRunID: agentModeRunID,
            oracleGroupID: oracleGroupID,
            oracleLaneIndex: oracleLaneIndex,
            oracleGroupSize: oracleGroupSize,
            oracleModelRaw: oracleModelRaw,
            name: name,
            selectedFilePaths: currentSelectedPaths,
            selectedPromptIDs: currentSelectedPrompts,
            preferredAIModel: preferredModelName,
            selectedChatPresetID: selectedChatPresetId
        )
        sessions.append(newSession)
        if setActiveForTab, let resolvedTabID {
            workspaceManager.setActiveChatSessionID(newSession.id, forTabID: resolvedTabID)
        }
        ensureSessionStorage(newSession.id)
        if activateInUI {
            currentSessionID = newSession.id
            // Clear messages but preserve ephemeral state
            dropMessagesSafely()
            setDisplayedSession(newSession.id)
            updateLatestTokenCounts()
            // Unload non-current sessions to reduce memory pressure
            unloadNonCurrentSessions()
        }
        return newSession.id
    }

    // MARK: - Clone Sessions for Agent Fork

    /// Clone the captured history only while both handoff endpoints and selections still match.
    /// Read stubs without hydrating the live Oracle model across a workspace change.
    @MainActor
    func cloneChatSessions(
        _ sourceSessions: [ChatSession], activeID: UUID?, toTabID destTabID: UUID, isCurrent: @MainActor () -> Bool
    ) async -> UUID? {
        var firstClone: UUID?
        var activeClone: UUID?
        for sourceSession in sourceSessions {
            guard isCurrent() else { return nil }
            func matchesSource(_ chat: ChatSession) -> Bool {
                chat.id == sourceSession.id && chat.workspaceID == sourceSession.workspaceID
                    && chat.composeTabID == sourceSession.composeTabID && chat.agentModeSessionID == sourceSession.agentModeSessionID
            }
            let fullSession: ChatSession
            if sourceSession.isListStub {
                guard let workspace = workspaceManager.activeWorkspace,
                      sourceSession.workspaceID == nil || sourceSession.workspaceID == workspace.id,
                      let loaded = try? await chatData.oracleSession(id: sourceSession.id, workspace: workspace),
                      isActiveChatWorkspace(workspace), matchesSource(loaded) else { continue }
                fullSession = loaded
            } else {
                fullSession = sourceSession
            }
            guard isCurrent() else { return nil }
            // Disk saves apply their own timestamp, so compare the list revision to the
            // captured list entry and the disk identity to its requested owner.
            guard sessions.contains(where: { matchesSource($0) && $0.savedAt == sourceSession.savedAt }) else { continue }

            let clonedID = UUID()

            // StoredMessage is a value type — copy directly.
            // Use the fully-loaded session's messages (StoredMessage) rather than
            // the live messageStore (AIChatMessage) since we're creating a ChatSession.
            var cloned = ChatSession(
                id: clonedID,
                workspaceID: fullSession.workspaceID,
                composeTabID: destTabID,
                // Handoff clones become destination-tab legacy history. Keeping source
                // Agent Mode ownership would hide them from the destination owner-filtered UI.
                agentModeSessionID: nil,
                agentModeRunID: nil,
                name: fullSession.name,
                savedAt: Date(),
                fileURL: nil,
                messages: fullSession.messages,
                selectedFilePaths: fullSession.selectedFilePaths,
                selectedPromptIDs: fullSession.selectedPromptIDs,
                preferredAIModel: fullSession.preferredAIModel,
                selectedChatPresetID: fullSession.selectedChatPresetID,
                oracleExecutionAuthority: fullSession.oracleExecutionAuthority
            )

            // Persist the clone and capture the file URL so the stub can resolve it later
            do {
                let url = try await autosaveSession(cloned)
                cloned.fileURL = url
            } catch {
                print("[OracleVM] Warning: failed to persist cloned session \(clonedID): \(error)")
                continue
            }

            guard isCurrent() else { return nil }
            sessions.append(cloned.listStub())
            if firstClone == nil { firstClone = clonedID }
            if fullSession.id == activeID { activeClone = clonedID }
        }

        guard let selected = activeClone ?? firstClone, isCurrent() else { return nil }
        workspaceManager.setActiveChatSessionID(selected, forTabID: destTabID)
        refreshSessionLists()
        return selected
    }

    /// Forks the current chat session from the specified message ID.
    @MainActor
    @discardableResult
    func forkChatSession(from messageId: UUID, in sessionID: UUID) async -> UUID? {
        let generation = sessionSwitchGeneration
        let admission = OracleHistoryAdmission.shared
        guard !Task.isCancelled, sessionSwitchInProgressID == nil,
              let originalSession = currentSession, originalSession.id == sessionID,
              let workspace = workspaceManager.activeWorkspace, originalSession.workspaceID == workspace.id,
              let ticket = try? admission.capture(workspaceID: workspace.id), admission.isCurrent(ticket, sessionID: sessionID),
              let liveMessages = messageStore[sessionID],
              let forkMessageIndex = liveMessages.firstIndex(where: { $0.id == messageId }) else { return nil }

        // Create the list of messages for the new session (up to and including the fork point)
        let messagesToCopy = Array(liveMessages.prefix(through: forkMessageIndex)).map { msg in
            StoredMessage(
                id: msg.id,
                isUser: msg.isUser,
                rawText: msg.content,
                timestamp: Date(),
                sequenceIndex: msg.sequenceIndex,
                allowedFilePaths: msg.allowedFilePaths.isEmpty ? nil : msg.allowedFilePaths,
                fileAttachments: msg.fileAttachments.isEmpty ? nil : msg.fileAttachments,
                promptTokens: msg.promptTokens,
                completionTokens: msg.completionTokens,
                cost: msg.cost,
                modelName: msg.modelName
            )
        }

        // Determine a unique name for the forked session
        // First, extract the base name by removing any existing fork indicators
        let baseName: String
        let existingForkMatch = originalSession.name.range(of: #" \(Forked(?: \d+)?\)$"#, options: .regularExpression)
        if let match = existingForkMatch {
            baseName = String(originalSession.name[..<match.lowerBound])
        } else {
            baseName = originalSession.name
        }

        // Find the highest fork count for this base name
        var maxForkCount = 0
        for session in sessions {
            if session.name == baseName {
                // Base name exists without fork indicator
                maxForkCount = max(maxForkCount, 0)
            } else if session.name.hasPrefix(baseName + " (Forked") {
                // Extract the fork count from the name
                if session.name == baseName + " (Forked)" {
                    maxForkCount = max(maxForkCount, 1)
                } else if let countMatch = session.name.range(of: #"\(Forked (\d+)\)$"#, options: .regularExpression) {
                    let countStr = session.name[countMatch].dropFirst("(Forked ".count).dropLast(")".count)
                    if let count = Int(countStr) {
                        maxForkCount = max(maxForkCount, count)
                    }
                }
            }
        }

        // Create the new name with the next fork count
        let nextForkCount = maxForkCount + 1
        let newName = nextForkCount == 1 ? "\(baseName) (Forked)" : "\(baseName) (Forked \(nextForkCount))"

        // Create the new forked session
        var newSession = ChatSession(
            id: UUID(), // New unique ID
            workspaceID: originalSession.workspaceID,
            composeTabID: originalSession.composeTabID,
            name: newName,
            savedAt: Date(), // Will be updated on save
            fileURL: nil, // New session, no file yet
            messages: messagesToCopy,
            selectedFilePaths: originalSession.selectedFilePaths, // Or maybe capture current selection? Decide based on desired UX
            selectedPromptIDs: originalSession.selectedPromptIDs, // Same as above
            preferredAIModel: originalSession.preferredAIModel,
            selectedChatPresetID: originalSession.selectedChatPresetID,
            oracleExecutionAuthority: originalSession.oracleExecutionAuthority
        )

        // Persist the new transcript before switching. An unchanged in-memory
        // copy can otherwise pass autosave's no-change check without a first write.
        do {
            newSession.fileURL = try await autosaveSession(newSession)
        } catch {
            if currentSessionID == sessionID, sessionSwitchGeneration == generation, isActiveChatWorkspace(workspace) {
                setSessionOperationError(error.asFriendlyString())
            }
            return nil
        }
        guard !Task.isCancelled, currentSessionID == sessionID, sessionSwitchGeneration == generation,
              isActiveChatWorkspace(workspace), admission.isCurrent(ticket, sessionID: sessionID) else { return nil }
        setSessionOperationError(nil)
        sessions.append(newSession)
        await switchToSession(newSession.id)
        guard !Task.isCancelled, currentSessionID == newSession.id, sessionSwitchGeneration == generation + 1,
              sessionSwitchInProgressID == nil, isActiveChatWorkspace(workspace) else { return nil }
        return newSession.id
    }

    @MainActor
    func switchToSession(_ id: UUID, setActiveForTab: Bool = true) async {
        guard currentSessionID != id else {
            return
        }

        guard let existingSession = sessions.first(where: { $0.id == id }) else { return }

        sessionSwitchGeneration += 1
        let switchGeneration = sessionSwitchGeneration
        setSessionSwitchInProgressID(id)
        defer {
            if sessionSwitchGeneration == switchGeneration {
                setSessionSwitchInProgressID(nil)
            }
        }

        // Autosave – but *skip once* if this is the implicit blank chat that was
        // created right after a workspace switch.
        if skipAutosaveCurrentSessionOnce {
            skipAutosaveCurrentSessionOnce = false // consume the ticket
        } else {
            if let currentSessionID, !isSessionStreaming(currentSessionID) {
                autosaveChatHistory(for: currentSessionID)
            }
        }

        let targetTabID = await ensureTabForSession(existingSession)
        guard sessionSwitchGeneration == switchGeneration else { return }
        if setActiveForTab, let targetTabID {
            workspaceManager.setActiveChatSessionID(id, forTabID: targetTabID)
        }

        if let targetTabID,
           promptViewModel.activeComposeTabID != targetTabID
        {
            isSwitchingTabsForSession = true
            await promptViewModel.switchComposeTab(targetTabID, focusIntent: .preservesLiveText)
            isSwitchingTabsForSession = false
        }
        guard sessionSwitchGeneration == switchGeneration else { return }

        let shouldPreload = sessionNeedsMessageLoad(existingSession)
        let resolvedSession: ChatSession
        if shouldPreload {
            guard let loadedSession = await ensureSessionLoadedForBackground(existingSession) else { return }
            guard sessionSwitchGeneration == switchGeneration else { return }
            resolvedSession = loadedSession
        } else {
            resolvedSession = sessions.first(where: { $0.id == id }) ?? existingSession
        }

        currentSessionID = id
        setDisplayedSession(id)
        updateLatestTokenCounts()
        updateUpcomingInputTokenText()
        guard sessionSwitchGeneration == switchGeneration else { return }
        await workspaceManager.restoreChatSessionState(resolvedSession, restoreSelection: false)
        guard sessionSwitchGeneration == switchGeneration else { return }
        unloadNonCurrentSessions()
    }

    /// Selects a session by its short ID (e.g., "plan-ABC123")
    @MainActor
    func selectSession(byShortID shortID: String) {
        guard let session = sessions.first(where: { $0.shortID == shortID }) else { return }
        Task {
            await switchToSession(session.id)
        }
    }

    @MainActor
    func reloadCurrentSession() async {
        if let currentSessionID, isSessionStreaming(currentSessionID) {
            print("Cannot reload current session while AI streaming is in progress.")
            return
        }
        guard let session = currentSession else {
            print("No current session to reload.")
            return
        }

        if let fileURL = session.fileURL {
            await loadChatSession(from: fileURL)
        } else {
            dropMessagesSafely()
            await reloadSessionFromMemory(session)
        }
    }

    /// Recompute *all* prompt- vs. completion-token totals, divide by 1 000, and show "k" notation
    @MainActor
    func updateLatestTokenCounts() {
        // Cancel any in-flight calculation first
        latestTokenCountsTask?.cancel()

        // Snapshot the data we need on the main thread first
        let aiMessagesSnapshot = messages.filter { !$0.isUser }

        // Spawn the heavy work in background and keep a handle
        let task = Task.detached { [weak self] in
            guard let self else { return }

            // Filter only messages that already have counts
            let aiMessagesWithCounts = aiMessagesSnapshot.filter {
                $0.promptTokens != nil && $0.completionTokens != nil
            }

            // If nothing finalised yet – fallback quickly
            guard !aiMessagesWithCounts.isEmpty else {
                await MainActor.run {
                    self.setTokenDisplayText("")
                    // Clear handle – finished
                    self.latestTokenCountsTask = nil
                }
                return
            }

            // Sum tokens & costs
            let totalInput = aiMessagesWithCounts.reduce(0) { $0 + ($1.promptTokens ?? 0) }
            let totalOutput = aiMessagesWithCounts.reduce(0) { $0 + ($1.completionTokens ?? 0) }
            let totalCost = aiMessagesWithCounts.compactMap(\.cost).reduce(0, +)

            func fmt(_ n: Int) -> String {
                let k = Double(n) / 1000
                return k.truncatingRemainder(dividingBy: 1) == 0
                    ? String(format: "%.0f", k)
                    : String(format: "%.1f", k)
            }
            let display: String = {
                if totalCost > 0 {
                    let costStr = String(format: "%.3f", totalCost)
                    return "Total tok: \(fmt(totalInput))k in | \(fmt(totalOutput))k out | ~$\(costStr)"
                } else {
                    return "Total Tok: \(fmt(totalInput))k in | \(fmt(totalOutput))k out"
                }
            }()

            // Publish back on main thread
            await MainActor.run {
                self.setTokenDisplayText(display)
                // Clear handle – finished
                self.latestTokenCountsTask = nil
            }
        }
        latestTokenCountsTask = task
    }

    // MARK: - Message Cleanup Helpers

    @MainActor
    func clearMessagesGradually() {
        messageReaper.drain(&messages)
    }

    @MainActor
    func dropMessagesSafely() {
        isBatchLoadingMessages = true
        defer { isBatchLoadingMessages = false }
        let messageIds = Set(messages.map(\.id))
        clearMessagesGradually()
        for id in messageIds {
            if let sessionID = sessionIDByMessageId[id],
               streamingSessions.contains(sessionID)
            {
                continue
            }
        }
        // Reserve for upcoming load; avoids thrash on re-fill
        messages.reserveCapacity(512)
    }

    @MainActor
    func cleanupShadowHolders() {
        ephemeralState.clearAll()
    }

    @MainActor
    func unloadNonCurrentSessions() {
        guard let currentSessionID else { return }
        let pinnedSessions = Set(pinnedSessionRefCounts.keys)
        let recentSessions = Set(recentDisplayedSessionIDs.prefix(recentDisplayedSessionLimit))
        let finalizingSessions = Set(finalizingAIResponses.compactMap { sessionIDByMessageId[$0] })
        let protectedSessions = Set([currentSessionID])
            .union(streamingSessions)
            .union(pinnedSessions)
            .union(recentSessions)
            .union(finalizingSessions)

        for idx in sessions.indices {
            guard !protectedSessions.contains(sessions[idx].id) else { continue }
            // Only stub sessions that have a fileURL (so they can be reloaded)
            guard sessions[idx].fileURL != nil else { continue }
            // Skip sessions that are already stubs
            guard !sessions[idx].isListStub else { continue }

            sessions[idx] = sessions[idx].listStub()
        }

        for sessionID in messageStore.keys where !protectedSessions.contains(sessionID) {
            purgeSessionStorage(sessionID)
        }
    }

    // MARK: - Load/Save from Disk

    /// Loads the specified file (a ChatSession JSON) from disk, then updates in-memory.
    func loadChatSession(from fileURL: URL) async {
        do {
            let name = fileURL.deletingPathExtension().lastPathComponent
            guard let workspace = workspaceManager.activeWorkspace, name.hasPrefix("ChatSession-"),
                  let id = UUID(uuidString: String(name.dropFirst("ChatSession-".count))),
                  let session = try await chatData.oracleSession(id: id, workspace: workspace),
                  session.fileURL?.standardizedFileURL.resolvingSymlinksInPath().path == fileURL.standardizedFileURL.resolvingSymlinksInPath().path,
                  isActiveChatWorkspace(workspace)
            else { throw ChatSessionError.invalidFilename("Cannot reload a chat outside the active workspace.") }
            dropMessagesSafely()
            if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
                sessions[idx] = session
            } else {
                sessions.append(session)
            }
            currentSessionID = session.id
            await reloadSessionFromMemory(session)
            unloadNonCurrentSessions()
            promptViewModel.MarkDirty()
        } catch {
            print("Error loading chat session: \(error)")
        }
    }

    @MainActor
    func reloadSessionFromMemory(
        _ session: ChatSession,
        contextBuilderScope: ContextBuilderOracleLaneScope? = nil
    ) async {
        guard contextBuilderScope?.isLive != false else { return }
        let shouldAffectDisplayed = session.id == currentSessionID
        if shouldAffectDisplayed, contextBuilderScope == nil {
            // Scoped background loads stage their replacement until the post-await guard, so
            // expiry during parsing cannot leave an empty displayed transcript or loading flag.
            isBatchLoadingMessages = true
            clearMessagesGradually()
        }

        // Stable sorting preserves saved order when legacy messages share a sequence index.
        let sortedMessages = session.messages.sorted { $0.sequenceIndex < $1.sequenceIndex }
        var parsedMessages = [AIChatMessage?](repeating: nil, count: sortedMessages.count)
        await withTaskGroup(of: (Int, AIChatMessage).self) { group in
            for (index, storedMessage) in sortedMessages.enumerated() {
                group.addTask {
                    (index, Self.parseSingleRawMessage(storedMessage))
                }
            }
            for await (index, message) in group {
                parsedMessages[index] = message
            }
        }

        guard contextBuilderScope?.isLive != false else { return }
        installSessionMessages(parsedMessages.compactMap(\.self), for: session.id, shouldAffectDisplayed: shouldAffectDisplayed)
        // Batch finished – re-enable token updates and do a single refresh
        if shouldAffectDisplayed {
            isBatchLoadingMessages = false
            updateLatestTokenCounts()
            updateUpcomingInputTokenText()
            await workspaceManager.restoreChatSessionState(session, restoreSelection: false)
        }

        // (updateUpcomingInputTokenText already called above)
    }

    func installSessionMessages(_ replacement: [AIChatMessage], for sessionID: UUID, shouldAffectDisplayed: Bool) {
        if let existing = messageStore[sessionID] {
            for message in existing {
                sessionIDByMessageId.removeValue(forKey: message.id)
            }
        }
        // A reload can change the model label even when the message count is unchanged.
        objectWillChange.send()
        ensureSessionStorage(sessionID)
        nextSequenceIndexBySession[sessionID] = (replacement.last?.sequenceIndex ?? -1) + 1
        messageStore[sessionID] = replacement
        for msg in replacement {
            registerMessage(msg.id, sessionID: sessionID)
        }

        if shouldAffectDisplayed {
            setCurrentQueryId(nil)
            setDisplayedSession(sessionID)
        } else if currentSessionID == sessionID {
            messages = replacement
        }

        transcriptChanges.send(sessionID)
    }

    /*
     @MainActor
     func refreshSavedHistoryList() {
         _ = chatHistoryManager.listSavedHistories()
     }
     */

    /// Returns the newly saved file URL for a given session, if successful.
    /// If the session has no workspace assigned, fails.
    /// If the session is a stub (messages unloaded), loads the full session first
    /// to avoid overwriting disk content with empty messages.
    @discardableResult
    func autosaveSession(_ session: ChatSession) async throws -> URL {
        // Every app-managed Chat file save enters through this MainActor owner. Register
        // before hopping to storage so projection admission cannot race its submission.
        if let tabID = session.composeTabID {
            beginTabChatWork(for: tabID)
        }
        defer {
            if let tabID = session.composeTabID {
                endTabChatWork(for: tabID)
            }
        }
        // Must have a workspace
        guard let wsId = session.workspaceID,
              let ws = workspaceManager.workspaces.first(where: { $0.id == wsId })
        else {
            throw ChatSessionError.invalidFilename("Session is missing a valid workspaceID.")
        }

        var sessionToSave = session

        // Stub-safe: if the session is a stub (messages unloaded), we need to
        // load the full session from disk first to avoid wiping messages.
        if session.isListStub {
            do {
                guard let fullSession = try await chatData.oracleSession(id: session.id, workspace: ws)
                else { throw ChatSessionError.invalidFilename("Cannot locate the saved chat session.") }
                // Merge any updated metadata from the stub into the full session
                sessionToSave = fullSession
                sessionToSave.name = session.name
                sessionToSave.composeTabID = session.composeTabID
                sessionToSave.agentModeSessionID = session.agentModeSessionID
                sessionToSave.agentModeRunID = session.agentModeRunID
                sessionToSave.selectedFilePaths = session.selectedFilePaths
                sessionToSave.selectedPromptIDs = session.selectedPromptIDs
                sessionToSave.preferredAIModel = session.preferredAIModel
                sessionToSave.selectedChatPresetID = session.selectedChatPresetID
                sessionToSave.oracleExecutionAuthority = session.oracleExecutionAuthority
            } catch {
                print("Warning: Failed to load full session for stub-safe save, skipping save: \(error)")
                throw error
            }
        }

        return try await chatData.saveChatSession(sessionToSave, for: ws)
    }

    // MARK: - Loading All Sessions

    /// Load all chat sessions from all known workspaces.
    /// (Used once at init, or if you want to refresh everything.)
    @MainActor
    func loadSessionsFromWorkspace() async {
        await handleWorkspaceSwitched(to: workspaceManager.activeWorkspace)
    }

    // MARK: - Autosave

    func scheduleTrackedAutosave(
        for session: ChatSession,
        operation: @escaping @MainActor () async -> Void
    ) {
        guard let workspaceID = session.workspaceID else { return }
        let taskID = UUID()
        if let tabID = session.composeTabID {
            beginTabChatWork(for: tabID)
        }
        let task = Task { @MainActor [weak self] in
            defer {
                if let tabID = session.composeTabID {
                    OracleHistoryAdmission.shared.endTabWork(tabID)
                }
            }
            await operation()
            self?.finishTrackedAutosave(workspaceID: workspaceID, taskID: taskID)
        }
        autosaveTasksByWorkspaceID[workspaceID, default: [:]][taskID] = TrackedAutosave(sessionID: session.id, task: task)
    }

    func drainTrackedAutosaves(for workspaceID: UUID, sessionID: UUID? = nil) async {
        while let tasks = autosaveTasksByWorkspaceID[workspaceID]?.values.filter({ sessionID == nil || $0.sessionID == sessionID }),
              !tasks.isEmpty
        {
            for tracked in tasks {
                await tracked.task.value
            }
        }
    }

    func finishTrackedAutosave(workspaceID: UUID, taskID: UUID) {
        autosaveTasksByWorkspaceID[workspaceID]?.removeValue(forKey: taskID)
        if autosaveTasksByWorkspaceID[workspaceID]?.isEmpty == true {
            autosaveTasksByWorkspaceID.removeValue(forKey: workspaceID)
        }
    }

    /// Update the current session’s data from in-memory `messages` & tasks, then save to disk.
    @MainActor
    func autosaveChatHistory(force: Bool = false) {
        guard let currentSessionID else { return }
        autosaveChatHistory(for: currentSessionID, force: force)
    }

    @MainActor
    func autosaveChatHistory(
        for sessionID: UUID,
        force: Bool = false,
        completion: ((Bool) -> Void)? = nil
    ) {
        // ------------------------------------------------------------------
        // 0️⃣  Preconditions
        // ------------------------------------------------------------------
        guard let session = sessions.first(where: { $0.id == sessionID }), session.workspaceID != nil else {
            completion?(false)
            return
        }
        guard let liveMessages = messageStore[sessionID] ?? (sessionID == currentSessionID ? messages : nil) else {
            completion?(false)
            return
        }

        // ------------------------------------------------------------------
        // 1️⃣  Fast‑path: detect "no changes" and bail early
        // ------------------------------------------------------------------
        let isOracleControlled = oracleControlledResponseIDs.contains {
            sessionIDByMessageId[$0] == sessionID
        }
        let usesPromptSelections = !isOracleControlled && Self.shouldUseLivePromptStateForAutosave(
            sessionID: sessionID,
            currentSessionID: currentSessionID,
            sessionComposeTabID: session.composeTabID,
            activeComposeTabID: promptViewModel.activeComposeTabID
        )
        let selectedFilePaths = usesPromptSelections
            ? promptViewModel.fileManager.selectedFiles.map(\.fullPath)
            : session.selectedFilePaths
        let selectedPromptIDs = usesPromptSelections
            ? Array(promptViewModel.selectedPromptIDsForChat)
            : session.selectedPromptIDs

        // Did the last message itself change?
        let lastStored = session.messages.last
        let lastLive = liveMessages.last
        let lastMessageUnchanged: Bool = {
            guard let stored = lastStored,
                  let live = lastLive
            else { return true } // no messages → treat as unchanged
            return stored.id == live.id &&
                stored.rawText == live.content
        }()

        // NEW ▶︎ catch changes to the session‑level preferred model
        // Handle optional vs non-optional comparison properly
        let sessionModel = session.preferredAIModel ?? ""
        let modelChanged = usesPromptSelections
            ? sessionModel != promptViewModel.preferredModel
            : false

        // NEW: Chat preset change detection
        let presetChanged = usesPromptSelections
            ? session.selectedChatPresetID != promptViewModel.selectedChatPresetID
            : false

        // Compare file paths and prompt IDs as sets to ignore order
        let filePathsChanged = Set(session.selectedFilePaths) != Set(selectedFilePaths)
        let promptIDsChanged = Set(session.selectedPromptIDs) != Set(selectedPromptIDs)

        let shouldSkipChangeCheck = sessionID != currentSessionID || session.isListStub
        let nothingChanged =
            session.messages.count == liveMessages.count &&
            !filePathsChanged &&
            !promptIDsChanged &&
            lastMessageUnchanged &&
            !modelChanged && // ← NEW guard
            !presetChanged // ← NEW guard for preset

        /*
                 print("""
         Change Detection:
         - Message count changed: \(currentSession.messages.count != messages.count) (\(currentSession.messages.count) → \(messages.count))
         - File paths changed: \(filePathsChanged)
           - Current session files (\(currentSession.selectedFilePaths.count)): \(currentSession.selectedFilePaths)
           - New selected files (\(selectedFilePaths.count)): \(selectedFilePaths)
           - Added files: \(Set(selectedFilePaths).subtracting(Set(currentSession.selectedFilePaths)))
           - Removed files: \(Set(currentSession.selectedFilePaths).subtracting(Set(selectedFilePaths)))
         - Prompt IDs changed: \(promptIDsChanged)
         - Last message changed: \(!lastMessageUnchanged)
         - Model changed: \(modelChanged) (\(String(describing: currentSession.preferredAIModel)) → \(String(describing: promptViewModel.preferredModel)))
         - Nothing changed: \(nothingChanged)
         """)
                 */

        if !force && !shouldSkipChangeCheck && nothingChanged {
            oracleViewModelDebugLog("autosaveChatHistory -> skipped (no meaningful changes)")
            completion?(true)
            return
        }

        // ------------------------------------------------------------------
        // 2️⃣  Build StoredMessage array from live messages
        // ------------------------------------------------------------------
        let storedMessages: [StoredMessage] = liveMessages.map { msg in
            StoredMessage(
                id: msg.id,
                isUser: msg.isUser,
                rawText: msg.content,
                timestamp: Date(),
                sequenceIndex: msg.sequenceIndex,
                allowedFilePaths: msg.allowedFilePaths.isEmpty ? nil : msg.allowedFilePaths,
                fileAttachments: msg.fileAttachments.isEmpty ? nil : msg.fileAttachments,
                promptTokens: msg.promptTokens,
                completionTokens: msg.completionTokens,
                cost: msg.cost,
                modelName: msg.modelName
            )
        }

        // ------------------------------------------------------------------
        // 5️⃣  Capture current selections & preferred model
        // ------------------------------------------------------------------
        let sessionSelectedFilePaths = selectedFilePaths
        let sessionSelectedPromptIDs = selectedPromptIDs
        let selectedModelName = usesPromptSelections ? promptViewModel.preferredModel : session.preferredAIModel
        let selectedChatPresetId = usesPromptSelections ? promptViewModel.selectedChatPresetID : session.selectedChatPresetID

        // ------------------------------------------------------------------
        // 6️⃣  Build an updated copy of the session
        // ------------------------------------------------------------------
        var sessionCopy = session
        sessionCopy.messages = storedMessages
        sessionCopy.savedAt = Date()
        sessionCopy.selectedFilePaths = sessionSelectedFilePaths
        sessionCopy.selectedPromptIDs = sessionSelectedPromptIDs
        sessionCopy.preferredAIModel = selectedModelName
        sessionCopy.selectedChatPresetID = selectedChatPresetId

        // ------------------------------------------------------------------
        // 7️⃣  Persist to disk
        // ------------------------------------------------------------------
        scheduleTrackedAutosave(for: sessionCopy) { [weak self] in
            guard let self else { return }
            do {
                let fileURL = try await autosaveSession(sessionCopy)
                if let idx = sessions.firstIndex(where: { $0.id == sessionCopy.id }) {
                    var updated = sessionCopy
                    updated.fileURL = fileURL
                    updated.savedAt = sessionCopy.savedAt

                    // Keep only the active session loaded; list entries should be lightweight.
                    // Skip stubbing if a caller has pinned the session.
                    if sessionCopy.id != currentSessionID, !isSessionPinned(sessionCopy.id) {
                        updated = updated.listStub()
                        updated.fileURL = fileURL
                        updated.savedAt = sessionCopy.savedAt
                    }
                    sessions[idx] = updated
                }
                unloadNonCurrentSessions()
                workspaceManager.pollAndSaveState()
                completion?(true)
            } catch {
                print("Autosave failed: \(error)")
                completion?(false)
            }
        }
    }
}
