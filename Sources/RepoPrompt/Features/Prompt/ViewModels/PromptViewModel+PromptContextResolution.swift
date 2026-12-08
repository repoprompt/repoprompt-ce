import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodeMapCore
import RepoPromptDesignSystem
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptVCS
import RepoPromptWorkspaceContext
import SwiftUI

extension PromptViewModel {
    nonisolated static func resolveCopyCodeMapUsage(
        isManualPreset: Bool,
        customCodeMapUsage: CodeMapUsage?,
        presetCodeMapUsage: CodeMapUsage?,
        uiCodeMapUsage: CodeMapUsage,
        globallyDisabled: Bool = false
    ) -> CodeMapUsage {
        guard !globallyDisabled else { return .none }
        if isManualPreset {
            return uiCodeMapUsage
        }
        return presetCodeMapUsage ?? uiCodeMapUsage
    }

    func resolvePromptContext() -> PromptContextResolved {
        let preset = currentCopyPreset()
        return resolvePromptContext(preset, custom: workingCopyCustomizations)
    }

    /// Returns the effective codeMapUsage after resolving presets, customizations, and CE availability.
    /// Use this instead of reading `codeMapUsage` directly to ensure UI and token pipeline stay in sync.
    func effectiveCopyCodeMapUsage() -> CodeMapUsage {
        resolvePromptContext().codeMapUsage
    }

    /// Returns the effective codeMapUsage for chat context.
    func effectiveChatCodeMapUsage() -> CodeMapUsage {
        // Mirror the copy resolver pattern for chat.
        if codeMapsGloballyDisabled {
            return .none
        }
        return codeMapUsageForChat
    }

    /// Internal resolver that merges a preset with working customizations and current UI defaults.
    func resolvePromptContext(_ preset: CopyPreset, custom: CopyCustomizations?) -> PromptContextResolved {
        Self.resolvePromptContext(
            preset,
            custom: custom,
            fileTreeOption: fileTreeOption,
            codeMapUsage: codeMapUsage,
            codeMapsGloballyDisabled: codeMapsGloballyDisabled,
            gitMode: gitViewModel.gitDiffInclusionMode
        )
    }

    static func resolvePromptContext(
        _ preset: CopyPreset,
        custom: CopyCustomizations?,
        fileTreeOption: FileTreeOption,
        codeMapUsage: CodeMapUsage,
        codeMapsGloballyDisabled: Bool,
        gitMode: GitDiffInclusionMode
    ) -> PromptContextResolved {
        // Manual preset is the only place where per-workspace overrides apply
        let isManualPreset = (preset.builtInKind == .manual) || (preset.id == BuiltInCopyPresets.manual.id)
        let effectiveCustom = isManualPreset ? custom : nil

        // Merge include flags (force to true since UI elements were removed)
        let includeFiles = (effectiveCustom?.includeFiles ?? preset.includeFiles) ?? true
        let includeUserPrompt = (effectiveCustom?.includeUserPrompt ?? preset.includeUserPrompt) ?? true
        let includeMetaPrompts = (effectiveCustom?.includeMetaPrompts ?? preset.includeMetaPrompts) ?? true
        let includeFileTree = (effectiveCustom?.includeFileTree ?? preset.includeFileTree) ?? true

        // File-tree and code-map behaviour (fallback to current UI)
        let desiredFileTreeMode = effectiveCustom?.fileTreeMode ?? preset.fileTreeMode ?? fileTreeOption

        let desiredCodeMapUsage = PromptViewModel.resolveCopyCodeMapUsage(
            isManualPreset: isManualPreset,
            customCodeMapUsage: effectiveCustom?.codeMapUsage,
            presetCodeMapUsage: preset.codeMapUsage,
            uiCodeMapUsage: codeMapUsage,
            globallyDisabled: codeMapsGloballyDisabled
        )

        let desiredGitInclusion = PromptViewModel.mapGitInclusion(
            custom: effectiveCustom?.gitInclusion,
            preset: preset.gitInclusion,
            uiMode: gitMode,
            isManualPreset: isManualPreset
        )

        return PromptContextResolved(
            includeFiles: includeFiles,
            includeUserPrompt: includeUserPrompt,
            includeMetaPrompts: includeMetaPrompts,
            includeFileTree: includeFileTree,
            fileTreeMode: desiredFileTreeMode,
            codeMapUsage: desiredCodeMapUsage,
            gitInclusion: desiredGitInclusion,
            storedPromptIds: preset.storedPromptIds
        )
    }

    func applyingGlobalCodeMapOverride(_ cfg: PromptContextResolved) -> PromptContextResolved {
        guard codeMapsGloballyDisabled else { return cfg }
        var copy = cfg
        copy.codeMapUsage = .none
        return copy
    }

    /// Returns a copy of `cfg` with `codeMapUsage` overridden when provided.
    /// Does not mutate any @Published/AppStorage state.
    /// Used by context builder to normalize selection to `.auto` mode without affecting user's preset.
    func contextWithCodeMapUsageOverride(
        _ cfg: PromptContextResolved,
        override: CodeMapUsage?
    ) -> PromptContextResolved {
        var copy = cfg
        if codeMapsGloballyDisabled {
            copy.codeMapUsage = .none
            return copy
        }
        guard let override else { return copy }
        copy.codeMapUsage = override
        return copy
    }
}

extension PromptViewModel {
    static func mapGitInclusion(
        custom: GitInclusion?,
        preset: GitInclusion?,
        uiMode: GitDiffInclusionMode,
        isManualPreset: Bool
    ) -> GitInclusion {
        if let c = custom {
            return c
        }
        if let p = preset {
            return p
        }
        if isManualPreset {
            switch uiMode {
            case .none:
                return .none
            case .selectedFiles:
                return .selected
            case .all:
                return .complete
            }
        }
        return .none
    }

    func metaInstructions(
        for cfg: PromptContextResolved,
        selectedPromptIDsOverride: [UUID]? = nil
    ) -> [MetaInstruction] {
        // Compose user-selected meta prompts when requested.
        var combinedMeta: [MetaInstruction] = []
        // Add stored prompts: preset's specific prompts OR manually selected for Manual mode
        if let promptIds = cfg.storedPromptIds, !promptIds.isEmpty {
            // Preset has specific stored prompts - use those
            let selectedPrompts = storedPrompts.filter { promptIds.contains($0.id) }
            let metaFromIds = selectedPrompts.map { MetaInstruction(title: $0.title, content: $0.content) }
            combinedMeta.append(contentsOf: metaFromIds)
        } else if cfg.includeMetaPrompts {
            if let overrideIds = selectedPromptIDsOverride {
                let selectedPrompts = storedPrompts.filter { overrideIds.contains($0.id) }
                let metaFromIds = selectedPrompts.map { MetaInstruction(title: $0.title, content: $0.content) }
                combinedMeta.append(contentsOf: metaFromIds)
            } else {
                // Manual mode or preset without specific prompts - use manually selected meta instructions
                combinedMeta.append(contentsOf: metaInstructions)
            }
        }
        // Discover is now a hardcoded system prompt; no need to append dynamic coverage meta here.
        return combinedMeta
    }

    func allLoadedWorkspaceLookupContext() -> WorkspaceLookupContext {
        WorkspaceLookupContext(rootScope: .allLoaded, bindingProjection: nil)
    }

    func preAssemblePromptContext(
        cfg: PromptContextResolved,
        selection: StoredSelection,
        lookupContext: WorkspaceLookupContext,
        includeLocalDefinitionsInFileTree: Bool = false,
        reviewGitContext: FrozenPromptGitReviewContext? = nil
    ) async -> PromptContextPreAssemblyResult {
        let request = await makePromptContextPreAssemblyRequest(
            cfg: cfg,
            selection: selection,
            lookupContext: lookupContext,
            includeLocalDefinitionsInFileTree: includeLocalDefinitionsInFileTree,
            reviewGitContext: reviewGitContext
        )
        return await PromptContextPreAssemblyService.resolve(request)
    }

    func withPreassembledPromptContext<Value>(
        cfg: PromptContextResolved,
        selection: StoredSelection,
        lookupContext: WorkspaceLookupContext,
        includeLocalDefinitionsInFileTree: Bool = false,
        reviewGitContext: FrozenPromptGitReviewContext? = nil,
        sourceTabID: UUID? = nil,
        finalReviewAuthorization: ContextBuilderFinalReviewAuthorization? = nil,
        operation: (PromptContextPreAssemblyResult) async throws -> Value
    ) async throws -> Value {
        let request = await makePromptContextPreAssemblyRequest(
            cfg: cfg,
            selection: selection,
            lookupContext: lookupContext,
            includeLocalDefinitionsInFileTree: includeLocalDefinitionsInFileTree,
            reviewGitContext: reviewGitContext,
            sourceTabID: sourceTabID,
            finalReviewAuthorization: finalReviewAuthorization
        )
        if finalReviewAuthorization != nil {
            return try await PromptContextPreAssemblyService.withResolvedStrict(
                request,
                operation: operation
            )
        }
        return try await PromptContextPreAssemblyService.withResolved(
            request,
            operation: operation
        )
    }

    private func makePromptContextPreAssemblyRequest(
        cfg: PromptContextResolved,
        selection: StoredSelection,
        lookupContext: WorkspaceLookupContext,
        includeLocalDefinitionsInFileTree: Bool,
        reviewGitContext: FrozenPromptGitReviewContext?,
        sourceTabID: UUID? = nil,
        finalReviewAuthorization: ContextBuilderFinalReviewAuthorization? = nil
    ) async -> PromptContextPreAssemblyRequest {
        let frozenReviewContext = if let reviewGitContext {
            reviewGitContext
        } else {
            await freezePromptGitReviewContext(base: gitViewModel.selectedDiffBranch)
        }
        let effectiveBase: String? = switch frozenReviewContext.compareIntent {
        case .uncommittedHEAD:
            "HEAD"
        case let .uncommittedMergeBase(symbolicBase):
            symbolicBase
        }
        let gitVM = gitViewModel
        let coordinator = AutomaticReviewGitDiffCoordinator(
            dependencies: .live(store: workspaceFileContextStore)
        )
        #if DEBUG
            let automaticReviewGitDiffProviderOverrideForTesting = automaticReviewGitDiffProviderOverrideForTesting
        #endif
        return PromptContextPreAssemblyRequest(
            cfg: cfg,
            selection: selection,
            store: workspaceFileContextStore,
            lookupContext: lookupContext,
            filePathDisplay: filePathDisplayOption,
            onlyIncludeRootsWithSelectedFiles: onlyIncludeRootsWithSelectedFiles,
            showCodeMapMarkers: !codeMapsGloballyDisabled,
            selectedGitDiffFolderPolicy: .expandFolders,
            selectedGitDiffLookupProfile: .uiAssisted,
            includeLocalDefinitionsInFileTree: includeLocalDefinitionsInFileTree,
            reviewGitContext: frozenReviewContext,
            sourceTabID: sourceTabID,
            finalReviewAuthorization: finalReviewAuthorization,
            selectedGitDiffProvider: { request in
                #if DEBUG
                    if let automaticReviewGitDiffProviderOverrideForTesting {
                        return await automaticReviewGitDiffProviderOverrideForTesting(request)
                    }
                #endif
                return await coordinator.resolve(request)
            },
            completeGitDiffProvider: { [gitVM] in
                await gitVM.getDiffUsing(inclusionMode: .all, vs: effectiveBase, forceRefreshStatus: true)
            }
        )
    }

    func preAssembleStrictPromptContext(
        cfg: PromptContextResolved,
        selection: StoredSelection,
        lookupContext: WorkspaceLookupContext,
        sourceTabID: UUID,
        reviewGitContext: FrozenPromptGitReviewContext,
        finalReviewAuthorization: ContextBuilderFinalReviewAuthorization
    ) async throws -> PromptContextPreAssemblyResult {
        let effectiveBase: String? = switch reviewGitContext.compareIntent {
        case .uncommittedHEAD:
            "HEAD"
        case let .uncommittedMergeBase(symbolicBase):
            symbolicBase
        }
        let gitVM = gitViewModel
        let coordinator = AutomaticReviewGitDiffCoordinator(
            dependencies: .live(store: workspaceFileContextStore)
        )
        #if DEBUG
            let automaticReviewGitDiffProviderOverrideForTesting = automaticReviewGitDiffProviderOverrideForTesting
        #endif
        return try await PromptContextPreAssemblyService.resolveStrict(
            PromptContextPreAssemblyRequest(
                cfg: cfg,
                selection: selection,
                store: workspaceFileContextStore,
                lookupContext: lookupContext,
                filePathDisplay: filePathDisplayOption,
                onlyIncludeRootsWithSelectedFiles: onlyIncludeRootsWithSelectedFiles,
                showCodeMapMarkers: !codeMapsGloballyDisabled,
                selectedGitDiffFolderPolicy: .expandFolders,
                selectedGitDiffLookupProfile: .uiAssisted,
                reviewGitContext: reviewGitContext,
                sourceTabID: sourceTabID,
                finalReviewAuthorization: finalReviewAuthorization,
                selectedGitDiffProvider: { request in
                    #if DEBUG
                        if let automaticReviewGitDiffProviderOverrideForTesting {
                            return await automaticReviewGitDiffProviderOverrideForTesting(request)
                        }
                    #endif
                    return await coordinator.resolve(request)
                },
                completeGitDiffProvider: { [gitVM] in
                    await gitVM.getDiffUsing(inclusionMode: .all, vs: effectiveBase, forceRefreshStatus: true)
                }
            )
        )
    }

    func freezePromptGitReviewContext(
        workspaceID: UUID? = nil,
        tabID: UUID? = nil,
        sessionID: UUID? = nil,
        bindings: [AgentSessionWorktreeBinding] = [],
        base: String? = nil
    ) async -> FrozenPromptGitReviewContext {
        let effectiveBase = base ?? gitViewModel.selectedDiffBranch
        guard let manager = workspaceManager else {
            return .automaticOnly(base: effectiveBase, bindings: bindings)
        }
        guard let workspace = Self.workspaceForFrozenPromptGitReviewContext(
            requestedWorkspaceID: workspaceID,
            workspaces: manager.workspaces,
            activeWorkspace: manager.activeWorkspace
        ),
            let creatorTabID = tabID ?? activeComposeTabID
        else {
            return .automaticOnly(
                base: effectiveBase,
                bindings: bindings
            )
        }
        return await FrozenPromptGitReviewContext.make(
            workspaceID: workspace.id,
            workspaceDirectoryPath: manager.workspaceDirectory(for: workspace).path,
            workspaceRootPaths: workspace.repoPaths,
            tabID: creatorTabID,
            sessionID: sessionID,
            bindings: bindings,
            base: effectiveBase,
            selectedRootPath: gitViewModel.selectedRootFolder?.standardizedFullPath,
            store: workspaceFileContextStore
        )
    }

    static func workspaceForFrozenPromptGitReviewContext(
        requestedWorkspaceID: UUID?,
        workspaces: [WorkspaceModel],
        activeWorkspace: WorkspaceModel?
    ) -> WorkspaceModel? {
        if let requestedWorkspaceID {
            return workspaces.first { $0.id == requestedWorkspaceID }
        }
        return activeWorkspace
    }

    /// Builds clipboard content using a resolved configuration without mutating any AppStorage/UI state.
    func buildClipboard(
        for inputConfig: PromptContextResolved,
        promptTextOverride: String? = nil,
        selectionOverride: StoredSelection? = nil,
        includeLocalDefinitionsInFileTree: Bool = false
    ) async -> String {
        let cfg = applyingGlobalCodeMapOverride(inputConfig)
        let promptText = promptTextOverride ?? promptText
        let effectiveSelection = selectionOverride ?? activeComposeTabStoredSelectionForPromptPackaging()
        let combinedMeta = metaInstructions(for: cfg)
        let includeMetaBlock = !combinedMeta.isEmpty
        do {
            return try await withPreassembledPromptContext(
                cfg: cfg,
                selection: effectiveSelection,
                lookupContext: allLoadedWorkspaceLookupContext(),
                includeLocalDefinitionsInFileTree: includeLocalDefinitionsInFileTree
            ) { preAssembly in
                await PromptPackagingService.generateClipboardContent(
                    metaInstructions: combinedMeta,
                    userInstructions: cfg.includeUserPrompt ? promptText : "",
                    files: preAssembly.entries,
                    fileTreeContent: preAssembly.fileTreeContent,
                    gitDiff: preAssembly.gitDiff,
                    includeSavedPrompts: includeMetaBlock,
                    includeFiles: cfg.includeFiles,
                    includeUserPrompt: cfg.includeUserPrompt,
                    filePathDisplay: self.filePathDisplayOption,
                    codemapPresentation: preAssembly.codemapPresentation,
                    includeDatetimeInUserInstructions: self.includeDatetimeInUserInstructions,
                    promptSectionsOrder: self.promptSectionsOrder,
                    disabledPromptSections: self.disabledPromptSections,
                    duplicateUserInstructionsAtTop: self.duplicateUserInstructionsAtTop
                )
            }
        } catch {
            return ""
        }
    }

    /// Estimates the token count for the current Copy context (what would be copied now)
    /// Uses the resolved copy preset (including manual overrides) and builds the exact clipboard payload.
    func calculateTokensForCopyContext() async -> Int {
        await calculateTokensForCopyContext(using: currentCopyPreset())
    }

    /// Estimates the token count for a specific Copy preset without mutating UI state.
    func calculateTokensForCopyContext(using preset: CopyPreset, promptTextOverride: String? = nil) async -> Int {
        let cfg = resolvePromptContext(preset, custom: workingCopyCustomizations)
        let text = await buildClipboard(for: cfg, promptTextOverride: promptTextOverride)
        return estimateTokens(for: text)
    }

    private func chatPresetTokenBaselineKey(_ preset: ChatPreset) -> ChatPresetTokenBaselineKey {
        ChatPresetTokenBaselineKey(
            id: preset.id,
            mode: preset.mode,
            modelPresetName: preset.modelPresetName,
            fileTreeMode: preset.fileTreeMode,
            codeMapUsage: preset.codeMapUsage,
            gitInclusion: preset.gitInclusion,
            storedPromptIds: preset.storedPromptIds ?? [],
            useStoredPromptsAsSystem: preset.useStoredPromptsAsSystem ?? false
        )
    }

    private func promptContextTokenBaselineKey(_ cfg: PromptContextResolved) -> PromptContextTokenBaselineKey {
        PromptContextTokenBaselineKey(
            includeFiles: cfg.includeFiles,
            includeUserPrompt: cfg.includeUserPrompt,
            includeMetaPrompts: cfg.includeMetaPrompts,
            includeFileTree: cfg.includeFileTree,
            fileTreeMode: cfg.fileTreeMode,
            codeMapUsage: cfg.codeMapUsage,
            gitInclusion: cfg.gitInclusion,
            storedPromptIds: cfg.storedPromptIds ?? []
        )
    }

    private func chatContextTokenBaselineCacheKey(
        chatPreset: ChatPreset,
        config cfg: PromptContextResolved
    ) -> ChatContextTokenBaselineCacheKey {
        let disabledSections = disabledPromptSections.sorted { $0.rawValue < $1.rawValue }
        let selectedPromptIDs = selectedPromptIDsForChat.sorted { $0.uuidString < $1.uuidString }
        let storedPromptKeys = storedPrompts.map {
            StoredPromptTokenBaselineKey(
                id: $0.id,
                title: $0.title,
                content: $0.content,
                isUserEdited: $0.isUserEdited
            )
        }
        let rootOrder = fileManager.visibleRootFolders.map {
            RootTokenBaselineKey(
                id: $0.id,
                fullPath: $0.fullPath,
                name: $0.name,
                isSystemRoot: $0.isSystemRoot
            )
        }

        return ChatContextTokenBaselineCacheKey(
            workspaceID: currentWorkspaceID,
            selectedChatPresetID: selectedChatPresetID,
            chatPreset: chatPresetTokenBaselineKey(chatPreset),
            resolvedContext: promptContextTokenBaselineKey(cfg),
            fileTreeOptionForChat: fileTreeOptionForChat,
            codeMapUsageForChat: codeMapUsageForChat,
            gitDiffInclusionModeForChat: gitDiffInclusionModeForChat,
            codeMapsGloballyDisabled: codeMapsGloballyDisabled,
            filePathDisplayOption: filePathDisplayOption,
            selectedFilesSortMethod: selectedFilesSortMethod,
            fileTreeSortMethod: fileManager.currentSortMethod,
            onlyIncludeRootsWithSelectedFiles: onlyIncludeRootsWithSelectedFiles,
            includeDatetimeInUserInstructions: includeDatetimeInUserInstructions,
            promptSectionsOrder: promptSectionsOrder,
            disabledPromptSections: disabledSections,
            duplicateUserInstructionsAtTop: duplicateUserInstructionsAtTop,
            selectedPromptIDsForChat: selectedPromptIDs,
            hasManualChatPromptSelection: hasManualChatPromptSelection,
            storedPrompts: storedPromptKeys,
            hierarchyGenerationSignature: fileManager.currentHierarchyGenerationSignature(),
            rootOrder: rootOrder,
            selectionVersion: chatSelectionVersion,
            slicesVersion: chatSlicesVersion,
            autoCodemapVersion: chatAutoCodemapVersion,
            codemapAuthorityVersion: chatCodemapAuthorityVersion,
            fileSystemDeltaVersion: chatFileSystemDeltaVersion
        )
    }

    private func promptTextDuplicateFactor(for cfg: PromptContextResolved) -> Int {
        guard cfg.includeUserPrompt else { return 0 }
        var factor = disabledPromptSections.contains(.userInstructions) ? 0 : 1
        if duplicateUserInstructionsAtTop {
            factor += 1
        }
        return factor
    }

    /// Estimates the token count for the current Chat context.
    /// If the chat preset references a specific copy preset, that configuration is used; otherwise falls back to current state.
    func calculateTokensForChatContext() async -> Int {
        let chatPreset = currentChatPreset()
        // Prefer the chat preset's resolved configuration (includes git/meta/system flavor overrides),
        // falling back to the current copy configuration only if unavailable.
        let cfg: PromptContextResolved = resolvedPromptContext(from: chatPreset) ?? resolvePromptContext()
        guard cfg.gitInclusion == .none else {
            let text = await buildClipboard(for: cfg)
            return estimateTokens(for: text)
        }
        let cacheKey = chatContextTokenBaselineCacheKey(chatPreset: chatPreset, config: cfg)
        let promptTextSnapshot = promptText
        let promptTextTokens = estimateTokens(for: promptTextSnapshot)
        let duplicateFactor = promptTextDuplicateFactor(for: cfg)
        let hasPromptText = !promptTextSnapshot.isEmpty

        if let cache = chatContextTokenBaselineCache, cache.key == cacheKey {
            if hasPromptText, cache.supportsPromptTextDeltas {
                return cache.baseTokensWithoutPromptText + (promptTextTokens * duplicateFactor)
            }
            if !hasPromptText, let emptyPromptTokenCount = cache.emptyPromptTokenCount {
                return emptyPromptTokenCount
            }
        }

        let text = await buildClipboard(
            for: cfg,
            promptTextOverride: promptTextSnapshot
        )
        let tokenCount = estimateTokens(for: text)

        let currentChatPreset = currentChatPreset()
        let currentCfg: PromptContextResolved = resolvedPromptContext(from: currentChatPreset) ?? resolvePromptContext()
        let currentCacheKey = chatContextTokenBaselineCacheKey(chatPreset: currentChatPreset, config: currentCfg)
        if currentCacheKey == cacheKey {
            chatContextTokenBaselineCache = ChatContextTokenBaselineCache(
                key: cacheKey,
                baseTokensWithoutPromptText: max(0, tokenCount - (promptTextTokens * duplicateFactor)),
                supportsPromptTextDeltas: hasPromptText && duplicateFactor > 0,
                emptyPromptTokenCount: hasPromptText ? nil : tokenCount
            )
        }

        return tokenCount
    }

    /// Resolve, build and place the clipboard content for a specific copy preset without mutating UI state.
    /// The `openApplyXMLTab` parameter is retained for existing Agent call sites but is ignored now that the Apply XML UI is removed.
    func performCopy(using preset: CopyPreset, promptTextOverride: String? = nil, openApplyXMLTab: Bool = true) {
        let cfg = resolvePromptContext(preset, custom: workingCopyCustomizations)
        let copyIntent = PromptClipboardIntentCoordinator.shared.begin()
        Task {
            let didWrite = await PromptClipboardIntentCoordinator.shared.buildAndWrite(
                intent: copyIntent,
                to: self.promptClipboardPasteboard
            ) {
                #if DEBUG
                    if let builder = self.clipboardContentBuilderOverrideForTesting {
                        return await builder()
                    }
                #endif
                return await self.buildClipboard(for: cfg, promptTextOverride: promptTextOverride)
            }
            #if DEBUG
                self.clipboardCommitCompletionForTesting?(didWrite)
            #endif
        }
    }

    /// Resolve, build and place the clipboard content.
    /// The `openApplyXMLTab` parameter is retained for existing Agent call sites but is ignored now that the Apply XML UI is removed.
    func performCopyUsingCurrentPreset(openApplyXMLTab: Bool = true) {
        performCopy(using: currentCopyPreset(), openApplyXMLTab: openApplyXMLTab)
    }

    /// Applies the selected chat preset's mode to the current plan/chat/edit state.
    func applyChatPresetMode(using presetOverride: ChatPreset? = nil) {
        let chatPreset = presetOverride ?? currentChatPreset()
        let desiredMode: PlanActMode = switch chatPreset.mode {
        case .chat:
            .chat
        case .plan:
            .plan
        case .review:
            .review
        }
        if planActMode != desiredMode {
            planActMode = desiredMode
        }
    }

    @MainActor
    func applyChatPreset(_ preset: ChatPreset, using identifier: UUID? = nil) {
        guard !isApplyingChatPreset else { return }
        isApplyingChatPreset = true
        defer { isApplyingChatPreset = false }

        let previousPreset = currentChatPreset() // capture BEFORE mutation
        let wasManual = (selectedChatPresetID == ChatPreset.BuiltIn.manual.id)
        let willBeManual = (preset.id == ChatPreset.BuiltIn.manual.id)
        if wasManual, !willBeManual {
            // Leaving Manual → persist snapshot of manual chat state
            snapshotManualChatSettings(commit: true)
        }

        let targetID = identifier ?? preset.id
        let didChangePreset = selectedChatPresetID != targetID
        selectedChatPresetID = targetID

        applyChatPresetMode(using: preset)

        // If we are entering Manual, restore the saved manual snapshot AFTER mode update
        if !wasManual, willBeManual {
            restoreManualChatSettingsIfAvailable()
            // Persist the previous (non-manual) preset *before* we lose it
            persistLastNonManualChatPreset(current: previousPreset)
            if didChangePreset {
                markSettingsDirty()
            }
            return
        }

        // Preset-specific configs are resolved on demand; avoid mutating manual defaults.
        if willBeManual {
            if didChangePreset {
                markSettingsDirty()
            }
            return
        }

        var appliedExplicitSettings = false

        if let fileTree = preset.fileTreeMode {
            if fileTreeOptionForChat != fileTree {
                fileTreeOptionForChat = fileTree
                appliedExplicitSettings = true
            }
        }

        if let codeMap = preset.codeMapUsage {
            if codeMapUsageForChat != codeMap {
                codeMapUsageForChat = codeMap
                appliedExplicitSettings = true
            }
        }

        if let gitSetting = preset.gitInclusion {
            let newMode: GitDiffInclusionMode = switch gitSetting {
            case .none:
                .none
            case .selected:
                .selectedFiles
            case .complete:
                .all
            }
            if gitDiffInclusionModeForChat != newMode {
                gitDiffInclusionModeForChat = newMode
            }
            gitViewModel.gitDiffInclusionMode = newMode
            appliedExplicitSettings = true
        } else if gitDiffInclusionModeForChat != .none {
            gitDiffInclusionModeForChat = .none
            gitViewModel.gitDiffInclusionMode = .none
            appliedExplicitSettings = true
        }

        if didChangePreset {
            markSettingsDirty()
        } else if appliedExplicitSettings {
            // Ensure dependent systems refresh even if preset ID was unchanged
            markSettingsDirty()
        }

        // Only force-sync when switching to a non-manual preset
        if !willBeManual {
            syncPromptSelectionToPreset(for: .chat, force: true)
        }
    }

    /// Build a resolved config from a ChatPreset when it does not reference a CopyPreset.
    func resolvedPromptContext(from chatPreset: ChatPreset) -> PromptContextResolved? {
        let git: GitInclusion = switch gitDiffInclusionModeForChat {
        case .none: .none
        case .selectedFiles: .selected
        case .all: .complete
        }
        return OraclePromptPackaging.resolvedContext(
            preset: chatPreset,
            tree: fileTreeOptionForChat,
            codeMaps: codeMapUsageForChat,
            codeMapsDisabled: codeMapsGloballyDisabled,
            git: git
        )
    }

    func modelFromChatPreset(_ preset: ChatPreset) -> AIModel? {
        guard let raw = preset.modelPresetName, !raw.isEmpty else { return nil }

        // First try direct AIModel rawValue lookup
        if let model = AIModel.fromModelName(raw) {
            return model
        }

        // If that fails, try looking up by ModelPreset name
        // (modelPresetName can be either a raw model string OR a ModelPreset name)
        if let modelPreset = ModelPresetsManager.shared.preset(named: raw) {
            return modelPreset.optionalPrimaryModel
        }

        return nil
    }

    func modelFromCurrentChatPreset() -> AIModel? {
        let preset = currentChatPreset()
        return modelFromChatPreset(preset)
    }
}
