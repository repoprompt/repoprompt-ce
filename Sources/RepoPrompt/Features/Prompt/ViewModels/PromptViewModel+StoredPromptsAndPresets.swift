import Combine
import Foundation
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
    // MARK: - Git Diff Artifact Publishing

    /// Publishes git diff artifacts to _git_data/ based on current UI settings.
    /// Always creates a fresh snapshot tagged with the current tab ID.
    /// - Parameters:
    ///   - inclusionMode: Which files to include (selected or all)
    ///   - vsBranch: Optional branch to compare against (defaults to gitViewModel.selectedDiffBranch)
    ///   - publishMode: How detailed the artifacts should be (.quick, .standard, .deep)
    /// - Returns: The snapshot manifest
    @MainActor
    func publishGitDiffArtifacts(
        inclusionMode: GitDiffInclusionMode,
        vsBranch: String? = nil,
        publishMode: GitDiffPublishMode = .standard,
        contextLines: Int = 3,
        detectRenames: Bool = true
    ) async throws -> GitDiffSnapshotManifest {
        // Validate prerequisites
        guard let workspace = workspaceManager?.activeWorkspace else {
            throw GitArtifactPublishError.noActiveWorkspace
        }
        guard let gitRootPath = gitViewModel.gitRootPath else {
            throw GitArtifactPublishError.noGitRepository
        }
        guard inclusionMode != .none else {
            throw GitArtifactPublishError.noDiffModeSelected
        }

        let repoURL = URL(fileURLWithPath: gitRootPath)
        let effectiveBranch = vsBranch ?? gitViewModel.selectedDiffBranch
        let compareSpec: GitDiffCompareSpec = effectiveBranch.caseInsensitiveCompare("HEAD") == .orderedSame
            ? .uncommitted(base: effectiveBranch)
            : .uncommittedMergeBase(base: effectiveBranch)

        // Determine scope and selected paths
        let scope: GitDiffScope
        let selectedAbsolutePaths: [String]

        switch inclusionMode {
        case .none:
            throw GitArtifactPublishError.noDiffModeSelected
        case .all:
            scope = .all
            selectedAbsolutePaths = []
        case .selectedFiles:
            scope = .selected
            selectedAbsolutePaths = gitViewModel.selectedChangedAbsolutePathsForGitArtifacts()
            guard !selectedAbsolutePaths.isEmpty else {
                throw GitArtifactPublishError.noFilesSelected
            }
        }

        // Get workspace directory for storing artifacts
        guard let workspaceManager else {
            throw GitArtifactPublishError.noActiveWorkspace
        }
        let workspaceDirectory = workspaceManager.workspaceDirectory(for: workspace)
        let compareDisplay = compareSpec.displayString

        // Publish the artifacts
        let result = try await GitDiffSnapshotPublisher.shared.publish(
            workspaceDirectory: workspaceDirectory,
            repoURL: repoURL,
            mode: publishMode,
            compareSpec: compareSpec,
            compareDisplay: compareDisplay,
            compareInput: effectiveBranch,
            scope: scope,
            selectedAbsolutePaths: selectedAbsolutePaths,
            contextLines: contextLines,
            detectRenames: detectRenames,
            snapshotIDOverride: nil,
            tabID: activeComposeTabID
        )

        // Ensure _git_data is visible and refreshed
        _ = try await fileManager.ensureGitDataRootLoaded(
            workspace: workspace,
            workspaceManager: workspaceManager
        )
        await fileManager.flushPendingDeltas(aggressive: true)

        return result
    }

    // MARK: - Computed Properties for Token Counting (Legacy Support)

    var tokenCount: String {
        tokenCountingViewModel.tokenCount
    }

    var tokenCountFilesOnly: String {
        tokenCountingViewModel.tokenCountFilesOnly
    }

    var charCount: Int {
        tokenCountingViewModel.charCount
    }

    var totalTokenCount: Int {
        tokenCountingViewModel.totalTokenCount
    }

    var totalTokenCountFilesOnly: Int {
        tokenCountingViewModel.totalTokenCountFilesOnly
    }

    var folderTokenInfo: [String: TokenInfo] {
        tokenCountingViewModel.folderTokenInfo
    }

    var fileTokenInfo: [UUID: TokenInfo] {
        tokenCountingViewModel.fileTokenInfo
    }

    var codeMapFileCount: Int {
        tokenCountingViewModel.codeMapFileCount
    }

    var codeMapTokenCount: Int {
        tokenCountingViewModel.codeMapTokenCount
    }

    var fileTreeContent: String {
        tokenCountingViewModel.fileTreeContent
    }

    var codeMapContent: String {
        tokenCountingViewModel.codeMapContent
    }

    var scannedLanguages: Set<LanguageType> {
        tokenCountingViewModel.scannedLanguages
    }

    var combinedTreeAndCodeMapContent: String {
        tokenCountingViewModel.combinedTreeAndCodeMapContent
    }

    var tokenCalculationCompletedPublisher: PassthroughSubject<Void, Never> {
        tokenCountingViewModel.tokenCalculationCompletedPublisher
    }

    var fileTreeTokenCount: Double {
        tokenCountingViewModel.fileTreeTokenCount
    }

    var tooManyFileTreeTokens: Bool {
        tokenCountingViewModel.tooManyFileTreeTokens
    }

    var gitDiffTokenCount: Int {
        tokenCountingViewModel.gitDiffTokenCount
    }

    var gitDiffTokenCountString: String {
        tokenCountingViewModel.gitDiffTokenCountString
    }

    var tokenBreakdownDescription: String {
        tokenCountingViewModel.tokenBreakdownDescription
    }

    // Codemap coverage meta-injection removed; handled by the Discover system prompt.

    // MARK: - Token Calculation Methods (Delegates to TokenCountingViewModel)

    func startTokenCountUpdateTimer() {
        tokenCountingViewModel.startTokenCountUpdateTimer()
    }

    func stopTokenCountUpdateTimer() async {
        await tokenCountingViewModel.stopTokenCountUpdateTimer()
    }

    func configureTokenCountingViewModel() {
        tokenCountingViewModel.configure(
            fileManager: fileManager,
            gitViewModel: gitViewModel,
            getPromptText: { [weak self] in self?.promptText ?? "" },
            getSelectedInstructionsText: { [weak self] in self?.selectedInstructionsText ?? "" },
            getSettings: { [weak self] in
                guard let self else {
                    return TokenCountingViewModel.TokenCalculationSettings(
                        fileTreeOption: .auto,
                        codeMapUsage: .none,
                        filePathDisplayOption: .full,
                        includeFilesInClipboard: true,
                        duplicateUserInstructionsAtTop: false,
                        onlyIncludeRootsWithSelectedFiles: true,
                        codeMapsGloballyDisabled: false
                    )
                }
                return TokenCountingViewModel.TokenCalculationSettings(
                    fileTreeOption: fileTreeOption,
                    codeMapUsage: effectiveCopyCodeMapUsage(),
                    filePathDisplayOption: filePathDisplayOption,
                    includeFilesInClipboard: includeFilesInClipboard,
                    duplicateUserInstructionsAtTop: duplicateUserInstructionsAtTop,
                    onlyIncludeRootsWithSelectedFiles: onlyIncludeRootsWithSelectedFiles,
                    codeMapsGloballyDisabled: codeMapsGloballyDisabled
                )
            },
            getCopyContext: { [weak self] in
                guard let self else { return .default }
                return currentCopyContextSnapshot()
            },
            getStoredSelection: { [weak self] in
                self?.currentActiveComposeTabStoredSelectionForTokenCounting()
            }
        )
    }

    func currentActiveComposeTabStoredSelectionForTokenCounting() -> StoredSelection? {
        if !isSwitchingComposeTab, let selectionCoordinator {
            return selectionCoordinator.activeSelectionSnapshot(flushPendingUI: true).selection
        }
        guard let workspaceManager else { return nil }
        let activeTabID = activeComposeTabID
            ?? workspaceManager.activeWorkspace?.activeComposeTabID
            ?? workspaceManager.activeWorkspace?.composeTabs.first?.id
        guard let activeTabID else { return nil }

        if !isSwitchingComposeTab {
            workspaceManager.publishActiveComposeTabSnapshot(commitToMemory: true)
        }
        return workspaceManager.composeTab(with: activeTabID)?.selection
    }

    func activeComposeTabStoredSelectionForPromptPackaging() -> StoredSelection {
        if let selection = activeComposeTabStoredSelectionSnapshot() {
            return selection
        }
        return legacyRFMSnapshotSelectionForPromptPackaging()
    }

    func activeComposeTabStoredSelectionSnapshot() -> StoredSelection? {
        if let selectionCoordinator {
            return selectionCoordinator.activeSelectionSnapshot(flushPendingUI: true).selection
        }
        guard let workspaceManager else { return nil }
        let activeTabID = activeComposeTabID
            ?? workspaceManager.activeWorkspace?.activeComposeTabID
            ?? workspaceManager.activeWorkspace?.composeTabs.first?.id
        guard let activeTabID else { return nil }
        return workspaceManager.composeTab(with: activeTabID)?.selection
    }

    func legacyRFMSnapshotSelectionForPromptPackaging() -> StoredSelection {
        // Legacy/test-only fallback for PromptViewModel instances that are not bound
        // to a WorkspaceManager/compose tab. Normal active copy/chat packaging reads
        // ComposeTabState.selection via activeComposeTabStoredSelectionSnapshot().
        fileManager.snapshotSelection()
    }

    func currentCopyContextSnapshot() -> TokenCountingViewModel.CopyContextSnapshot {
        let resolved = resolvePromptContext()
        let effectiveTreeMode = resolved.effectiveFileTreeMode
        return TokenCountingViewModel.CopyContextSnapshot(
            includeFiles: resolved.includeFiles,
            includeUserPrompt: resolved.includeUserPrompt,
            includeMetaPrompts: resolved.includeMetaPrompts,
            includeFileTree: resolved.rendersFileTree,
            fileTreeMode: effectiveTreeMode,
            codeMapUsage: resolved.codeMapUsage,
            gitInclusion: resolved.gitInclusion,
            duplicateUserInstructionsAtTop: duplicateUserInstructionsAtTop
        )
    }

    func gatherFileContents() async -> [(FileViewModel, String)] {
        await withTaskGroup(of: (FileViewModel, String)?.self) { group in
            // Capture selected files on main thread
            let selectedFiles = await MainActor.run { self.fileManager.selectedFiles }

            // Load file contents concurrently
            for file in selectedFiles where file.isChecked {
                group.addTask {
                    if let content = await file.latestContent {
                        return (file, "File: \(file.name)\n\(content)")
                    }
                    return nil
                }
            }

            // Gather results
            var contents: [(FileViewModel, String)] = []
            for await result in group {
                if let result {
                    contents.append(result)
                }
            }
            return contents
        }
    }

    func estimateTokens(for text: String) -> Int {
        // This is a simple estimation. For more accurate results, you might want to use a proper tokenizer.
        Int(Double(text.count) / 4.0)
    }

    // MARK: - Prompt Section Order Methods

    static func resolvedPromptSectionOrder(raw: String) -> [PromptSection] {
        if let d = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([PromptSection].self, from: d),
           Set(decoded) == Set(PromptSection.allCases)
        {
            return decoded
        }
        return PromptAssemblyBuilder.defaultSectionOrder
    }

    func loadPromptSectionOrder() {
        promptSectionsOrder = Self.resolvedPromptSectionOrder(raw: promptSectionsOrderRaw)
    }

    func savePromptSectionOrder() {
        if let d = try? JSONEncoder().encode(promptSectionsOrder) {
            promptSectionsOrderRaw = String(data: d, encoding: .utf8) ?? ""
        }
    }

    @MainActor
    func movePromptSection(from src: IndexSet, to dst: Int) {
        promptSectionsOrder.move(fromOffsets: src, toOffset: dst)
        savePromptSectionOrder()
    }

    // MARK: - Clipboard Operations

    func copyToClipboard() {
        _ = true
        // Capture all necessary properties before Task to minimize actor hopping
        let promptContext = resolvePromptContext()
        let selectionSnapshot = activeComposeTabStoredSelectionForPromptPackaging()
        let metaInstructions = metaInstructions
        let promptText = promptText
        let filePathDisplayOption = filePathDisplayOption
        let includeSavedPrompts = includeSavedPromptsInClipboard
        let includeUserPrompt = includeUserPromptInClipboard
        let includeDatetime = includeDatetimeInUserInstructions
        let promptSectionsOrder = promptSectionsOrder
        let disabledPromptSections = disabledPromptSections
        let duplicateUserInstructions = duplicateUserInstructionsAtTop
        let includeFilesInClipboard = includeFilesInClipboard

        // NEW: Determine active compose tab title (fallback to empty if unavailable)
        let tabTitleForClipboard: String = {
            if let tabID = self.activeComposeTabID,
               let snapshot = self.workspaceManager?.composeTabSnapshot(for: tabID)
            {
                return snapshot.name
            }
            return ""
        }()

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
                do {
                    return try await self.withPreassembledPromptContext(
                        cfg: promptContext,
                        selection: selectionSnapshot,
                        lookupContext: self.allLoadedWorkspaceLookupContext()
                    ) { preAssembly in
                        let includeFiles = includeFilesInClipboard && !preAssembly.entries.isEmpty
                        return await PromptPackagingService.generateClipboardContent(
                            metaInstructions: metaInstructions,
                            userInstructions: promptText,
                            files: preAssembly.entries,
                            fileTreeContent: preAssembly.fileTreeContent,
                            gitDiff: preAssembly.gitDiff,
                            includeSavedPrompts: includeSavedPrompts,
                            includeFiles: includeFiles,
                            includeUserPrompt: includeUserPrompt,
                            filePathDisplay: filePathDisplayOption,
                            codemapPresentation: preAssembly.codemapPresentation,
                            includeDatetimeInUserInstructions: includeDatetime,
                            promptSectionsOrder: promptSectionsOrder,
                            disabledPromptSections: disabledPromptSections,
                            duplicateUserInstructionsAtTop: duplicateUserInstructions,
                            tabTitle: tabTitleForClipboard
                        )
                    }
                } catch {
                    return nil
                }
            }
            #if DEBUG
                self.clipboardCommitCompletionForTesting?(didWrite)
            #endif
        }
    }

    // MARK: - Prompt Management Methods

    func promptSelection(for context: PromptSelectionContext) -> Set<UUID> {
        switch context {
        case .copy:
            selectedPromptIDs
        case .chat:
            selectedPromptIDsForChat
        }
    }

    func defaultPromptIDs(for context: PromptSelectionContext) -> Set<UUID> {
        switch context {
        case .copy:
            let preset = currentCopyPreset()
            let resolved = resolvePromptContext(preset, custom: workingCopyCustomizations)
            let ids = resolved.storedPromptIds ?? preset.storedPromptIds ?? []
            return Set(ids)
        case .chat:
            let preset = currentChatPreset()
            // When useStoredPromptsAsSystem is true with exactly one stored prompt,
            // that prompt is used as the system prompt, not as a meta prompt selection.
            // Return empty set so it doesn't appear in the Prompts button/overlay.
            if preset.useStoredPromptsAsSystem ?? false,
               let ids = preset.storedPromptIds,
               ids.count == 1
            {
                return Set()
            }
            let ids = preset.storedPromptIds ?? []
            return Set(ids)
        }
    }

    func syncPromptSelectionToPreset(for context: PromptSelectionContext, force: Bool = false) {
        let defaults = defaultPromptIDs(for: context)
        switch context {
        case .copy:
            guard force || !hasManualCopyPromptSelection else { return }
            if force || selectedPromptIDs != defaults {
                updatePromptSelection(defaults, for: .copy, markManual: false)
            }
        case .chat:
            guard force || !hasManualChatPromptSelection else { return }
            if force || selectedPromptIDsForChat != defaults {
                updatePromptSelection(defaults, for: .chat, markManual: false)
            }
        }
    }

    func updatePromptSelection(_ newValue: Set<UUID>, for context: PromptSelectionContext, markManual: Bool = true) {
        switch context {
        case .copy:
            let didChange = selectedPromptIDs != newValue
            if didChange {
                selectedPromptIDs = newValue
            }
            setHasManualCopyPromptSelection(markManual ? true : false)
            // Persist to GlobalSettings when in Manual mode so prompts survive workspace switching
            if didChange, currentCopyPreset().builtInKind == .manual {
                snapshotManualCopySettings(commit: true)
            }
        case .chat:
            let didChange = selectedPromptIDsForChat != newValue
            if didChange {
                selectedPromptIDsForChat = newValue
            }
            setHasManualChatPromptSelection(markManual ? true : false)
            // Persist to GlobalSettings when in Manual mode
            if didChange, currentChatPreset().id == ChatPreset.BuiltIn.manual.id {
                snapshotManualChatSettings(commit: true)
            }
        }
        updateSelectedInstructions()
    }

    /// Restores chat prompt selection from a chat session without triggering manual-mode persistence.
    /// Called when switching between chat sessions/tabs to ensure the UI reflects the correct session state.
    @MainActor
    func restoreChatPromptSelectionFromSession(_ ids: [UUID]) {
        let restored = Set(ids)
        selectedPromptIDsForChat = restored

        // Infer "manual" vs "defaults" based on whether restored matches current preset defaults
        let defaults = defaultPromptIDs(for: .chat)
        setHasManualChatPromptSelection(restored != defaults)

        updateSelectedInstructions()
    }

    func addStoredPrompt(title: String, content: String) -> StoredPromptCreateResult {
        let newPrompt = StoredPrompt(id: UUID(), title: title, content: content)
        switch storedPromptPersistence.createPrompt(newPrompt) {
        case let .success(result):
            adoptAuthoritativeStoredPrompts(result.prompts)
            return .created(newPrompt)
        case let .failure(error):
            print("Failed to create stored prompt: \(error)")
            return .persistenceFailed
        }
    }

    func removeStoredPrompt(matching expected: StoredPrompt) -> StoredPromptDeleteResult {
        switch storedPromptPersistence.deletePrompt(matching: expected, protectedIDs: builtInPromptIDs) {
        case let .failure(error):
            print("Failed to delete stored prompt: \(error)")
            return .persistenceFailed
        case let .success(result):
            adoptAuthoritativeStoredPrompts(result.prompts)
            switch result.status {
            case .deleted:
                return .deleted
            case .targetMissing:
                return .targetMissing
            case .targetChanged:
                return .targetChanged
            case .targetProtected:
                return .targetProtected
            case .created, .updated, .unchanged:
                assertionFailure("Unexpected stored prompt delete result: \(result.status)")
                return .persistenceFailed
            }
        }
    }

    func updateStoredPrompt(
        matching expected: StoredPrompt,
        title: String,
        content: String
    ) -> StoredPromptEditResult {
        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTitle.isEmpty else {
            return .invalidTitle
        }
        let replacement = StoredPrompt(
            id: expected.id,
            title: normalizedTitle,
            content: content,
            isUserEdited: expected.isUserEdited
        )

        switch storedPromptPersistence.updatePrompt(
            matching: expected,
            replacement: replacement,
            protectedIDs: builtInPromptIDs
        ) {
        case let .failure(error):
            print("Failed to update stored prompt: \(error)")
            return .persistenceFailed
        case let .success(result):
            adoptAuthoritativeStoredPrompts(result.prompts)
            switch result.status {
            case .updated:
                return .updated
            case .unchanged:
                return .unchanged
            case .targetMissing:
                return .targetMissing
            case .targetChanged:
                return .targetChanged
            case .targetProtected:
                return .targetProtected
            case .created, .deleted:
                assertionFailure("Unexpected stored prompt edit result: \(result.status)")
                return .persistenceFailed
            }
        }
    }

    func adoptAuthoritativeStoredPrompts(_ prompts: [StoredPrompt]) {
        storedPrompts = prompts
        let promptIDs = Set(prompts.map(\.id))
        let copySelection = selectedPromptIDs.intersection(promptIDs)
        let chatSelection = selectedPromptIDsForChat.intersection(promptIDs)
        if copySelection != selectedPromptIDs {
            updatePromptSelection(copySelection, for: .copy, markManual: hasManualCopyPromptSelection)
        }
        if chatSelection != selectedPromptIDsForChat {
            updatePromptSelection(chatSelection, for: .chat, markManual: hasManualChatPromptSelection)
        }
        updateSelectedInstructions()
    }

    /// Clears out all saved prompts and re-adds the default ones.
    /// This helps users fix corrupted data quickly.
    func resetUserPrompts() {
        // Clear in-memory prompts
        storedPrompts.removeAll()

        // Write the empty array to the file
        saveStoredPrompts()

        // Re-add the built-in defaults
        insertDefaultPromptsIfNeeded()

        // Save again with the defaults
        saveStoredPrompts()

        // Update selected instructions
        selectedPromptIDs.removeAll()
        updateSelectedInstructions()
    }

    func resetBuiltInPrompts() {
        let builtInDefaults = [architectPrompt, engineerPrompt, mcpPairProgramPrompt, mcpAgentPrompt, reviewPrompt]
        var didMutate = false

        for defaultPrompt in builtInDefaults {
            if let index = storedPrompts.firstIndex(where: { $0.id == defaultPrompt.id }) {
                if storedPrompts[index] != defaultPrompt {
                    storedPrompts[index] = defaultPrompt
                    didMutate = true
                }
            } else {
                storedPrompts.append(defaultPrompt)
                didMutate = true
            }
        }

        if didMutate {
            reorderBuiltInPrompts()
            saveStoredPrompts()
            updateSelectedInstructions()
        }
    }

    func reorderBuiltInPrompts() {
        let builtInOrder = [
            architectPrompt.id,
            engineerPrompt.id,
            mcpPairProgramPrompt.id,
            mcpAgentPrompt.id,
            reviewPrompt.id
        ]

        let orderedBuiltIns = builtInOrder.compactMap { id in
            storedPrompts.first(where: { $0.id == id })
        }

        let remainingPrompts = storedPrompts.filter { prompt in
            !builtInOrder.contains(prompt.id)
        }

        storedPrompts = orderedBuiltIns + remainingPrompts
    }

    func selectNewPrompt(_ prompt: StoredPrompt, context: PromptSelectionContext = .copy) {
        var next = promptSelection(for: context)
        next.insert(prompt.id)
        updatePromptSelection(next, for: context)
    }

    func togglePromptSelection(_ prompt: StoredPrompt, in context: PromptSelectionContext = .copy) {
        var next = promptSelection(for: context)
        if next.contains(prompt.id) {
            next.remove(prompt.id)
        } else {
            next.insert(prompt.id)
        }
        updatePromptSelection(next, for: context)
    }

    func updateMetaInstructions() {
        // Update regular meta instructions (stored prompts only, NOT system prompts)
        metaInstructions = storedPrompts
            .filter { selectedPromptIDs.contains($0.id) }
            .map { MetaInstruction(title: $0.title, content: $0.content) }

        // Update chat meta instructions
        metaInstructionsForChat = storedPrompts
            .filter { selectedPromptIDsForChat.contains($0.id) }
            .map { MetaInstruction(title: $0.title, content: $0.content) }

        // For token counting, include both stored prompts and live MCP system prompts.
        var allInstructionsForCounting = metaInstructions.map(\.content)

        selectedInstructionsText = allInstructionsForCounting.joined(separator: "\n\n")
        isDirty = true
    }

    func updateSelectedInstructions() {
        updateMetaInstructions()
    }

    func saveStoredPrompts() {
        storedPromptPersistence.savePrompts(storedPrompts)
    }

    func exportPrompts(to url: URL) throws {
        try storedPromptPersistence.exportPrompts(to: url, prompts: storedPrompts)
    }

    func importPrompts(from url: URL) throws -> Int {
        let result = try storedPromptPersistence.importPrompts(from: url)
        adoptAuthoritativeStoredPrompts(result.mergedPrompts)
        return result.addedCount
    }

    /// Checks if a persisted built-in prompt matches a known previous canonical version.
    /// Exact matches are preferred so we do not overwrite user-customized prompts.
    func isKnownPreviousCanonical(_ prompt: StoredPrompt) -> Bool {
        if let previousVariants = previousCanonicalBuiltIns[prompt.id],
           previousVariants.contains(where: { $0.title == prompt.title && $0.content == prompt.content })
        {
            return true
        }

        guard let fingerprintGroups = previousCanonicalFingerprints[prompt.id] else {
            return false
        }
        // Match if ALL phrases in ANY single fingerprint group are present
        return fingerprintGroups.contains { group in
            group.allSatisfy { prompt.content.contains($0) }
        }
    }

    /// Upgrades the planning prompt only when it still matches a known old built-in default.
    /// Prompts that do not match a known canonical snapshot or fingerprint are preserved as user-customized.
    func upgradePlanningPromptIfNeeded() {
        if customPlanningPrompt.isEmpty {
            customPlanningPrompt = architectPrompt.content
            return
        }

        if customPlanningPrompt == architectPrompt.content {
            return
        }

        let planningPromptCandidate = StoredPrompt(
            id: architectPrompt.id,
            title: architectPrompt.title,
            content: customPlanningPrompt
        )

        if isKnownPreviousCanonical(planningPromptCandidate) {
            customPlanningPrompt = architectPrompt.content
        }
    }

    /// Ensure the default prompts (Architect, Engineer, MCP Pair Program, MCP Agent, MCP Plan, and Review) are available
    func insertDefaultPromptsIfNeeded() {
        // If architectPrompt not found, add it
        if !storedPrompts.contains(where: { $0.id == architectPrompt.id }) {
            storedPrompts.append(architectPrompt)
        }

        // If engineerPrompt not found, add it
        if !storedPrompts.contains(where: { $0.id == engineerPrompt.id }) {
            storedPrompts.append(engineerPrompt)
        }

        // If mcpPairProgramPrompt not found, add it
        if !storedPrompts.contains(where: { $0.id == mcpPairProgramPrompt.id }) {
            storedPrompts.append(mcpPairProgramPrompt)
        }

        // If mcpAgentPrompt not found, add it
        if !storedPrompts.contains(where: { $0.id == mcpAgentPrompt.id }) {
            storedPrompts.append(mcpAgentPrompt)
        }

        // mcpDiscover is now a built-in system prompt; do not add as stored prompt

        // If reviewPrompt not found, add it
        if !storedPrompts.contains(where: { $0.id == reviewPrompt.id }) {
            storedPrompts.append(reviewPrompt)
        }
    }

    func loadStoredPrompts() {
        let loadResult = storedPromptPersistence.loadPrompts()

        // Handle the load result
        let loadedPrompts: [StoredPrompt]

        switch loadResult {
        case let .success(prompts):
            loadedPrompts = prompts
        case let .failure(error):
            // File exists but couldn't be loaded - DO NOT overwrite!
            print("⚠️ CRITICAL: Cannot load prompts file, aborting to prevent data loss")
            print("⚠️ Error details: \(error)")
            print("⚠️ Keeping current in-memory prompts. User should check file at:")
            print("⚠️ ~/Library/Application Support/com.pvncher.repoprompt/SavedPrompts.json")

            // Keep whatever prompts we have in memory, don't save
            updateMetaInstructions()
            return
        }

        // Separate built-in prompts from user prompts, upgrading unedited built-ins
        let builtInIds = Set(builtInCanonical.keys)
        var resolvedBuiltIns: [UUID: StoredPrompt] = [:]
        var userPrompts: [StoredPrompt] = []
        var needsSave = false

        for prompt in loadedPrompts {
            guard builtInIds.contains(prompt.id) else {
                userPrompts.append(prompt)
                continue
            }

            guard let canonical = builtInCanonical[prompt.id] else { continue }

            if prompt.content == canonical.content, prompt.title == canonical.title {
                // Already up to date
                resolvedBuiltIns[prompt.id] = prompt
            } else if isKnownPreviousCanonical(prompt) {
                // Content matches a known previous canonical version — safe to upgrade,
                // even if an earlier release incorrectly marked it as user-edited.
                resolvedBuiltIns[prompt.id] = canonical
                needsSave = true
            } else if prompt.isUserEdited {
                // User explicitly edited this prompt — keep their version
                resolvedBuiltIns[prompt.id] = prompt
            } else {
                // Content differs from canonical and all known previous versions.
                // This means the user edited it before we started tracking isUserEdited.
                var edited = prompt
                edited.isUserEdited = true
                resolvedBuiltIns[prompt.id] = edited
                needsSave = true
            }
        }

        // Add any built-ins that weren't in the persisted data at all
        let orderedBuiltIns: [StoredPrompt] = [architectPrompt, engineerPrompt, mcpPairProgramPrompt, mcpAgentPrompt, reviewPrompt].map { canonical in
            if let resolved = resolvedBuiltIns[canonical.id] {
                return resolved
            }
            needsSave = true
            return canonical
        }

        // Reorder: built-in prompts first, then user prompts
        storedPrompts = orderedBuiltIns + userPrompts

        if needsSave {
            print("✓ Built-in prompts updated, saving...")
            saveStoredPrompts()
        }

        updateMetaInstructions()
        syncPromptSelectionToPreset(for: .copy, force: false)
        syncPromptSelectionToPreset(for: .chat, force: false)
    }

    // MARK: - AI Query & Chat Methods

    func updateAIQueriesService(_ newService: AIQueriesService?) {
        setAIQueriesService(newService)
    }

    func cancelQuery() {
        guard isCancellable else { return }
        Task { @MainActor in
            aiQueriesService?.cancelQuery()
            setIsQueryInProgress(false)
            setIsCancellable(false)
        }
    }

    @MainActor
    func clearPrompt() {
        promptText = ""
        Task {
            await fileManager.clearSelection(persistWorkspace: true)
            // Selection cleared - heavy recalculation
            tokenCountingViewModel.markDirty(.selection)
        }
    }

    func sendPromptToChatView() {
        sendPromptAction?()
    }

    /// Current preset resolvers with fallbacks when managers are empty or IDs are nil
    func currentCopyPreset() -> CopyPreset {
        if let id = selectedCopyPresetID,
           let p = CopyPresetManager.shared.preset(with: id)
        {
            return p
        }
        return BuiltInCopyPresets.standard
    }

    func currentChatPreset() -> ChatPreset {
        if let id = selectedChatPresetID {
            return Self.resolvedWorkspaceChatPreset(for: id)
        }
        return ChatPreset.BuiltIn.chat
    }

    static func resolvedWorkspaceChatPreset(for id: UUID) -> ChatPreset {
        if let preset = ChatPresetManager.shared.preset(with: id) {
            return preset
        }
        // Fall back to built-in presets by stable IDs even if the manager
        // hasn't finished loading yet, to avoid mode/UI mismatches.
        if id == ChatPreset.BuiltIn.manual.id {
            return ChatPreset.BuiltIn.manual
        }
        if id == ChatPreset.BuiltIn.chat.id {
            return ChatPreset.BuiltIn.chat
        }
        if id == ChatPreset.BuiltIn.plan.id {
            return ChatPreset.BuiltIn.plan
        }
        if id == ChatPreset.BuiltIn.review.id {
            return ChatPreset.BuiltIn.review
        }
        let legacyEditID = UUID(uuidString: "A3333333-3333-3333-3333-333333333333")!
        let legacyDelegatedEditID = UUID(uuidString: "A3333334-3334-3334-3334-333333333334")!
        if id == legacyEditID || id == legacyDelegatedEditID {
            return ChatPreset.BuiltIn.chat
        }
        return ChatPreset.BuiltIn.chat
    }

    /// Selection mutators
    func selectCopyPreset(_ id: UUID, applySettings: Bool = true, restoreManualSnapshot: Bool = true) {
        let wasManual = (selectedCopyPresetID == BuiltInCopyPresets.manual.id)
        let willBeManual = (id == BuiltInCopyPresets.manual.id)

        // Preserve RESOLVED settings when leaving a non-Manual preset
        // Capture on ANY transition away from a non-Manual preset (to handle indirect paths via Standard)
        if restoreManualSnapshot, !wasManual, preservedCustomizations == nil {}

        if wasManual, !willBeManual {
            snapshotManualCopySettings(commit: true)
            preservedCustomizations = nil
        }

        guard selectedCopyPresetID != id else {
            // If toggling to Manual while already Manual, still restore snapshot (idempotent)
            if willBeManual, restoreManualSnapshot {
                restoreManualCopySettingsIfAvailable()
            }
            return
        }

        // Track the last non-manual preset before switching
        if let currentID = selectedCopyPresetID,
           currentID != BuiltInCopyPresets.manual.id,
           id == BuiltInCopyPresets.manual.id
        {
            // Switching TO manual from a non-manual preset - persist it
            persistLastNonManualCopyPreset(presetID: currentID)
        }
        selectedCopyPresetID = id

        // Apply preset settings if requested (but not when entering Manual)
        if applySettings, !willBeManual {
            let preset = CopyPresetManager.shared.preset(with: id) ?? BuiltInCopyPresets.standard
            // Clear ALL non-manual overrides to avoid leaking manual tweaks into built-in presets
            if workingCopyCustomizations.hasCustomizations {
                var overrides = workingCopyCustomizations
                overrides.gitInclusion = nil
                overrides.fileTreeMode = nil
                overrides.codeMapUsage = nil
                overrides.includeFiles = nil
                overrides.includeUserPrompt = nil
                overrides.includeMetaPrompts = nil
                overrides.includeFileTree = nil
                workingCopyCustomizations = overrides
            }

            let cfg = resolvePromptContext(preset, custom: workingCopyCustomizations)

            // Apply file tree setting
            fileTreeOption = cfg.fileTreeMode

            // Apply raw preset codemap setting. A global override affects effective output only.
            codeMapUsage = Self.resolveCopyCodeMapUsage(
                isManualPreset: false,
                customCodeMapUsage: nil,
                presetCodeMapUsage: preset.codeMapUsage,
                uiCodeMapUsage: codeMapUsage,
                globallyDisabled: false
            )

            // Apply git inclusion setting (3-way mapping)
            let gitMode: GitDiffInclusionMode = switch cfg.gitInclusion {
            case .none: .none
            case .selected: .selectedFiles
            case .complete: .all
            }
            gitDiffInclusionModeForCopy = gitMode
        }

        if willBeManual {
            if applySettings, restoreManualSnapshot {
                restoreManualCopySettingsIfAvailable()
            }
            if restoreManualSnapshot, let preserved = preservedCustomizations {
                workingCopyCustomizations = preserved
                preservedCustomizations = nil
                markSettingsDirty()
            }
        }

        // Only force-sync when switching to a non-manual preset
        if !willBeManual {
            syncPromptSelectionToPreset(for: .copy, force: true)
        }

        // Presets can toggle includes (files/user/meta/tree), xml/system flavor, etc.
        // Treat as settings change to rebuild baseline immediately.
        tokenCountingViewModel.markDirty(.settings)
    }

    @MainActor
    func selectChatPreset(_ id: UUID) {
        let preset = Self.resolvedWorkspaceChatPreset(for: id)
        applyChatPreset(preset, using: id)
    }

    // MARK: - Manual-by-Intent Methods

    /// Ensures manual mode is active when user attempts to customize settings
    /// Returns true if switched to manual, false if already manual or blocked
    @MainActor
    func ensureManualModeOnUserCustomization() -> Bool {
        guard !isApplyingPresetOverrides else { return false }
        if currentCopyPreset().builtInKind != .manual {
            // When user customizes in a non-manual preset, switch to Manual
            // but DON'T snapshot yet - the snapshot will happen when leaving Manual
            selectCopyPreset(BuiltInCopyPresets.manual.id, applySettings: false, restoreManualSnapshot: false)
            return true
        }
        return false
    }

    @MainActor
    func ensureManualChatPresetOnUserCustomization() {
        guard !isApplyingChatPreset else { return }
        if currentChatPreset().id != ChatPreset.BuiltIn.manual.id {
            // Same policy as copy: preserve current edited chat settings as Manual baseline
            snapshotManualChatSettings(commit: true)
            // also persist the "last non-manual" preset for banner/restore
            persistLastNonManualChatPreset(current: currentChatPreset())
            applyChatPreset(ChatPreset.BuiltIn.manual, using: ChatPreset.BuiltIn.manual.id)
        }
    }

    @MainActor
    func ensureManualPresetFor(context: PromptSelectionContext) {
        switch context {
        case .copy:
            _ = ensureManualModeOnUserCustomization()
        case .chat:
            ensureManualChatPresetOnUserCustomization()
        }
    }

    // MARK: - Manual snapshots (persisted)

    func snapshotManualCopySettings(commit: Bool) {
        guard let workspaceID = currentWorkspaceID else { return }
        var s = settingsManager.copySettings(for: workspaceID)
        let sanitizedManualCustomizations = workingCopyCustomizations.removingCodeMapUsageOverride()
        s.manualFileTreeOption = fileTreeOption
        s.manualCodeMapUsage = codeMapUsage
        s.manualGitInclusion = gitDiffInclusionModeForCopy
        s.manualSelectedPromptIDs = selectedPromptIDs
        s.manualHasManualPromptSelection = hasManualCopyPromptSelection
        s.manualWorkingCopyCustomizations = sanitizedManualCustomizations.hasCustomizations
            ? sanitizedManualCustomizations
            : nil
        settingsManager.updateCopySettings(s, commit: commit)
    }

    func restoreManualCopySettingsIfAvailable() {
        guard let workspaceID = currentWorkspaceID else { return }
        let s = settingsManager.copySettings(for: workspaceID)
        let sanitizedManualCustomizations = s.manualWorkingCopyCustomizations?
            .removingCodeMapUsageOverride()
        let persistedManualCustomizations = sanitizedManualCustomizations?.hasCustomizations == true
            ? sanitizedManualCustomizations
            : nil
        if let v = s.manualFileTreeOption {
            fileTreeOption = v
        }
        if let v = s.manualCodeMapUsage {
            codeMapUsage = v
        }
        if let v = s.manualGitInclusion {
            gitDiffInclusionModeForCopy = v
        }
        if let v = s.manualSelectedPromptIDs {
            selectedPromptIDs = v
        }
        if let v = s.manualHasManualPromptSelection {
            setHasManualCopyPromptSelection(v)
        }
        workingCopyCustomizations = persistedManualCustomizations ?? .init()
        if persistedManualCustomizations != s.manualWorkingCopyCustomizations {
            var updatedSettings = s
            updatedSettings.manualWorkingCopyCustomizations = persistedManualCustomizations
            settingsManager.updateCopySettings(updatedSettings, commit: true)
        }
        updateSelectedInstructions()
    }

    func snapshotManualChatSettings(commit: Bool) {
        guard let workspaceID = currentWorkspaceID else { return }
        var s = settingsManager.chatSettings(for: workspaceID)
        s.manualFileTreeOption = fileTreeOptionForChat
        s.manualCodeMapUsage = codeMapUsageForChat
        s.manualGitInclusion = gitDiffInclusionModeForChat
        s.manualPlanActMode = planActMode
        s.manualSelectedPromptIDs = selectedPromptIDsForChat
        s.manualHasManualPromptSelection = hasManualChatPromptSelection
        settingsManager.updateChatSettings(s, commit: commit)
    }

    func restoreManualChatSettingsIfAvailable() {
        guard let workspaceID = currentWorkspaceID else { return }
        let s = settingsManager.chatSettings(for: workspaceID)
        if let v = s.manualFileTreeOption {
            fileTreeOptionForChat = v
        }
        if let v = s.manualCodeMapUsage {
            codeMapUsageForChat = v
        }
        if let v = s.manualGitInclusion {
            gitDiffInclusionModeForChat = v
        }
        if let v = s.manualPlanActMode {
            planActMode = v == .edit ? .chat : v
        }
        if let v = s.manualSelectedPromptIDs {
            selectedPromptIDsForChat = v
        }
        if let v = s.manualHasManualPromptSelection {
            setHasManualChatPromptSelection(v)
        }
        updateSelectedInstructions()
    }

    func persistLastNonManualChatPreset(current: ChatPreset) {
        guard let workspaceID = currentWorkspaceID else { return }
        var s = settingsManager.chatSettings(for: workspaceID)
        s.lastNonManualChatPresetID = current.id
        s.lastNonManualChatPresetName = current.name
        settingsManager.updateChatSettings(s, commit: true)
        lastNonManualChatPresetID = current.id
        lastNonManualChatPresetName = current.name
    }

    func persistLastNonManualCopyPreset(presetID: UUID) {
        guard let workspaceID = currentWorkspaceID else { return }
        var s = settingsManager.copySettings(for: workspaceID)
        s.lastNonManualCopyPresetID = presetID
        settingsManager.updateCopySettings(s, commit: true)
        lastNonManualCopyPresetID = presetID
    }

    /// Switches to manual mode for editing (used by lock overlay)
    @MainActor
    func switchToManualForEditing() {
        selectCopyPreset(BuiltInCopyPresets.manual.id)
    }

    /// Applies preset overrides to the current settings
    @MainActor
    func applyCopyPresetOverridesFromSelection(_ preset: CopyPreset) {
        isApplyingPresetOverrides = true
        defer { isApplyingPresetOverrides = false }

        if let ft = preset.fileTreeMode {
            fileTreeOption = ft
            markSettingsDirty()
        }
        if let cm = preset.codeMapUsage {
            codeMapUsage = cm
            markSettingsDirty()
        }
        if let gi = preset.gitInclusion {
            switch gi {
            case .none:
                gitViewModel.gitDiffInclusionMode = .none
            case .selected:
                gitViewModel.gitDiffInclusionMode = .selectedFiles
            case .complete:
                gitViewModel.gitDiffInclusionMode = .all
            }
        } else {
            // New behavior: when a preset does not specify git inclusion,
            // reset to the safe default (.none) so git doesn't stay "sticky"
            gitViewModel.gitDiffInclusionMode = .none
        }
    }

    func captureOraclePromptConfiguration(
        chatPreset: ChatPreset,
        mode: OracleMode
    ) throws -> OraclePromptConfiguration {
        guard let resolved = resolvedPromptContext(from: chatPreset) else {
            throw ChatToolError.invalidParams("Chat Preset '\(chatPreset.name)' has no resolvable prompt context.")
        }
        let activeConfig = applyingGlobalCodeMapOverride(resolved)
        return OraclePromptConfiguration.capture(chatPreset: chatPreset, mode: mode, activeConfig: activeConfig, storedPrompts: storedPrompts, planningPrompt: customPlanningPrompt.isEmpty ? architectPrompt.content : customPlanningPrompt, chatPrompt: getChatPrompt(), metaInstructionsForChat: metaInstructionsForChat)
    }

    func packagePrompt(
        conversation: [ConversationEntry],
        overrideModel: AIModel? = nil,
        overridePromptConfig: PromptContextResolved? = nil,
        overrideChatPreset: ChatPreset? = nil,
        oraclePromptConfiguration: OraclePromptConfiguration? = nil,
        overrideMode: PlanActMode? = nil,
        gitInclusionOverride: GitInclusion? = nil,
        gitBaseOverride: String? = nil,
        selectionOverride: StoredSelection? = nil,
        lookupContextOverride: WorkspaceLookupContext? = nil,
        reviewGitContextOverride: FrozenPromptGitReviewContext? = nil
    ) async throws -> AIMessage {
        let preset = oraclePromptConfiguration?.chatPreset ?? overrideChatPreset ?? currentChatPreset()
        var resolvedConfig: PromptContextResolved = {
            if let oraclePromptConfiguration {
                return oraclePromptConfiguration.promptContext
            }
            if let overridePromptConfig {
                return overridePromptConfig
            }
            if let chatResolved = resolvedPromptContext(from: preset) {
                return chatResolved
            }
            return resolvePromptContext()
        }()
        if let gitInclusionOverride {
            resolvedConfig.gitInclusion = gitInclusionOverride
        }
        let activeConfig = oraclePromptConfiguration == nil
            ? applyingGlobalCodeMapOverride(resolvedConfig)
            : resolvedConfig
        let logicalSelection = selectionOverride ?? activeComposeTabStoredSelectionForPromptPackaging()
        let lookupContext = lookupContextOverride ?? allLoadedWorkspaceLookupContext()

        // Determine effective read-only mode. Legacy/manual edit settings are treated as Chat.
        let effectiveMode: PlanActMode = {
            if let mode = oraclePromptConfiguration?.mode {
                return switch mode {
                case .chat: .chat
                case .plan: .plan
                case .review: .review
                }
            }
            if let override = overrideMode {
                return override == .edit ? .chat : override
            }
            if preset.id == ChatPreset.BuiltIn.manual.id {
                return self.planActMode == .edit ? .chat : self.planActMode
            }
            switch preset.mode {
            case .chat: return .chat
            case .plan: return .plan
            case .review: return .review
            }
        }()

        // Resolve value-backed file entries before system/local-definition assembly so
        // active chat packaging no longer needs FileViewModel selection snapshots.
        let filePathDisplay = filePathDisplayOption
        let temperature = setModelTemperature ? modelTemperature : nil
        let frozenReviewGitContext = if let reviewGitContextOverride {
            reviewGitContextOverride
        } else {
            await freezePromptGitReviewContext(base: gitBaseOverride ?? gitViewModel.selectedDiffBranch)
        }
        let systemPrompt: String
        let metaForThisChat: [MetaInstruction]
        if let oraclePromptConfiguration {
            systemPrompt = oraclePromptConfiguration.systemPromptForSections(order: promptSectionsOrder, disabled: disabledPromptSections)
            metaForThisChat = oraclePromptConfiguration.metaInstructions
        } else {
            let idsCandidate = activeConfig.storedPromptIds ?? preset.storedPromptIds
            let systemStoredPrompt: StoredPrompt? = if preset.useStoredPromptsAsSystem ?? false,
                                                       let ids = idsCandidate,
                                                       ids.count == 1,
                                                       let only = ids.first
            {
                storedPrompts.first(where: { $0.id == only })
            } else {
                nil
            }
            switch effectiveMode {
            case .plan:
                var prompt = customPlanningPrompt.isEmpty ? architectPrompt.content : customPlanningPrompt
                prompt += "\n\nYou may include one chat-name tag on its own line near the top: <chatName=\\\"Unique name describing user request\\\"/>"
                prompt += "\n\nProvide your response in clean, well-formatted Markdown. Use proper headings, lists, code blocks, and other Markdown elements to make your response easy to read and understand. Do not emit machine-readable edit blocks."
                systemPrompt = prompt
            case .chat, .review, .edit:
                if let systemStoredPrompt {
                    var prompt = systemStoredPrompt.content
                    prompt += "\n\nYou may include one chat-name tag on its own line near the top: <chatName=\"Unique name describing user request\"/>"
                    prompt += "\n\nProvide your response in clean, well-formatted Markdown. Use proper headings, lists, code blocks, and other Markdown elements to make your response easy to read and understand. Do not emit machine-readable edit blocks."
                    systemPrompt = prompt
                } else {
                    systemPrompt = getChatPrompt()
                }
            }
            if let ids = activeConfig.storedPromptIds, !ids.isEmpty, systemStoredPrompt == nil {
                metaForThisChat = storedPrompts
                    .filter { ids.contains($0.id) }
                    .map { MetaInstruction(title: $0.title, content: $0.content) }
            } else if let systemStoredPrompt {
                metaForThisChat = metaInstructionsForChat.filter { $0.title != systemStoredPrompt.title }
            } else {
                metaForThisChat = metaInstructionsForChat
            }
        }

        // Captured Oracle configuration is the authority for fail-closed packaging.
        let requiresSelectedFileContent = oraclePromptConfiguration != nil
        let packaged: (message: AIMessage, preAssembly: PromptContextPreAssemblyResult)
        do {
            if requiresSelectedFileContent, activeConfig.includeFiles {
                try await PromptSelectedFileContentRequirement.awaitAppliedIngress(
                    selection: logicalSelection,
                    lookupContext: lookupContext,
                    store: workspaceFileContextStore
                )
            }
            packaged = try await withPreassembledPromptContext(
                cfg: activeConfig,
                selection: logicalSelection,
                lookupContext: lookupContext,
                reviewGitContext: frozenReviewGitContext
            ) { preAssembly in
                if requiresSelectedFileContent {
                    try PromptSelectedFileContentRequirement.validate(preAssembly, config: activeConfig)
                }
                let message = OraclePromptPackaging.message(from: preAssembly, filePathDisplay: filePathDisplay, systemPrompt: systemPrompt, metaInstructions: metaForThisChat, conversation: conversation, temperature: temperature, order: self.promptSectionsOrder, disabled: self.disabledPromptSections, duplicateUserInstructions: self.duplicateUserInstructionsAtTop)
                return (message, preAssembly)
            }
        } catch {
            if requiresSelectedFileContent { throw error }
            return AIMessage(systemPrompt: systemPrompt, userMessage: "")
        }
        #if DEBUG
            OracleReviewPackagingDiagnostics.recordPreassembly(
                mode: effectiveMode,
                model: overrideModel,
                chatPreset: preset,
                config: activeConfig,
                selectedArtifactPolicy: .includeBeforeGitInclusion,
                logicalSelection: logicalSelection,
                preassembly: packaged.preAssembly,
                message: packaged.message,
                disabledPromptSections: disabledPromptSections
            )
        #endif
        return packaged.message
    }

    func getSystemPrompt() -> String {
        if fileManager.visibleRootFolders.isEmpty {
            return "You are a helpful assistant operating in an app called Repo Prompt designed by the talented programmer Eric Provencher. His twitter handle is (@pvncher). The app works best if the user selects a folder. Chat with the user and answer any questions they may have to the best of your knowledge. Format responses in Markdown. You may include one chat-name tag on its own line near the top: <chatName=\"Unique name describing user request\"/>"
        }

        return "You are a helpful assistant operating in an app called Repo Prompt designed by the talented programmer Eric Provencher. His twitter handle is (@pvncher). Chat with the user and answer any questions they may have to the best of your knowledge. Format responses in Markdown. If file changes are needed, describe them in prose or Markdown code blocks rather than machine-readable edit blocks. You may include one chat-name tag on its own line near the top: <chatName=\"Unique name describing user request\"/>"
    }

    func getChatPrompt() -> String {
        Self.chatPrompt(hasRoots: !fileManager.visibleRootFolders.isEmpty)
    }

    static func chatPrompt(hasRoots: Bool) -> String {
        if !hasRoots {
            return """
            Answer clearly and directly. Format every response in markdown.

            If a question would benefit from repository context, suggest selecting a folder.

            You may include one descriptive chat-name tag on its own line near the top:

            <chatName=\"Brief description of chat topic\"/>
            """
        }

        return """
        Answer clearly and directly. Format every response in markdown.

        Ground repository-specific answers in the provided context.

        You may include one descriptive chat-name tag on its own line near the top:

        <chatName=\"Brief description of chat topic\"/>
        """
    }

    func getSystemPrompt(for model: AIModel) -> String {
        if fileManager.visibleRootFolders.isEmpty {
            return "You are a helpful assistant operating in an app called Repo Prompt designed by the talented programmer Eric Provencher. His twitter handle is (@pvncher). The app works best if the user selects a folder. Chat with the user and answer any questions they may have to the best of your knowledge. Format responses in Markdown. You may include one chat-name tag on its own line near the top: <chatName=\\\"Unique name describing user request\\\"/>"
        }

        return "You are a helpful assistant operating in an app called Repo Prompt designed by the talented programmer Eric Provencher. His twitter handle is (@pvncher). Chat with the user and answer any questions they may have to the best of your knowledge. Format responses in Markdown. If file changes are needed, describe them in prose or Markdown code blocks rather than machine-readable edit blocks. You may include one chat-name tag on its own line near the top: <chatName=\\\"Unique name describing user request\\\"/>"
    }

    // MARK: - Model and Settings Management

    /// Stop this prompt's constructor-owned refresh; the owner joins it before teardown completes.
    func cancelInitialModelRefreshForWindowClose() {
        initialModelRefreshTask?.cancel()
    }

    func awaitInitialModelRefreshCompletion() async {
        await initialModelRefreshTask?.value
        initialModelRefreshTask = nil
    }

    @MainActor
    func refreshAvailableModels() async {
        await apiSettingsViewModel?.loadStoredData {
            self.refreshModelSelectionState()
        }
    }

    @MainActor
    func refreshModelSelectionState() {
        // Only validate models AFTER they are fully updated and we have received the callback
        setAvailableModels(apiSettingsViewModel?.availableModels ?? [])
        syncModelSelectionFromSettingsManager()
        validatePreferredModel()
    }

    /// Checks if a model's provider has an API key configured.
    /// This is more stable than checking array membership, which can fail when enum definitions change.
    @MainActor
    func isProviderConfigured(for model: AIModel) -> Bool {
        apiSettingsViewModel?.isProviderConfigured(for: model) ?? false
    }

    /// Checks if a stored model rawValue is safe to preserve as a preference.
    /// Runtime CLI availability is intentionally not treated as a persistence invariant because
    /// launch-time provider probes can be transiently cold while the stored preference is valid.
    /// Returns true if:
    /// - The model can be parsed AND its provider has an API key configured, OR
    /// - The model is a CLI-backed preference whose provider may become available later, OR
    /// - The model is a custom model type (always considered available if parseable), OR
    /// - The rawValue is non-empty but can't be parsed (preserve for forward compatibility)
    @MainActor
    func isModelPreferencePreservable(_ rawValue: String) -> Bool {
        // Empty rawValue is invalid - needs fallback
        guard !rawValue.isEmpty else { return false }

        // Try to parse the rawValue
        if let model = AIModel.fromModelName(rawValue) {
            // Custom models are always valid (user explicitly configured them)
            if model.isCustom {
                return true
            }
            switch model.providerType {
            case .claudeCode, .codex, .openCode, .cursor, .grokBuild, .antigravity:
                return true
            default:
                // Check if the model's provider has an API key configured
                return isProviderConfigured(for: model)
            }
        }

        // If we can't parse the rawValue, it might be from a newer version or a renamed model.
        // Preserve it rather than resetting - only reset if there are no available models at all.
        // This prevents preferences from being reset when enum definitions change during development.
        return true
    }

    @MainActor
    func validatePreferredModel() {
        // Validate the persisted compose default using preservability, not transient runtime availability.
        if sessionPreferredModelOverrideRaw == nil, !isModelPreferencePreservable(preferredModel) {
            pickDiffCapableFallback()
        }

        // Validate context builder model
        if !isModelPreferencePreservable(_contextBuilderModel) {
            pickContextBuilderFallbackModel()
        }

        // Do not auto-heal the dedicated Oracle planning model here. MCP Oracle paths
        // resolve it strictly so empty, invalid, or unavailable explicit values surface
        // the same failure in ask_oracle and oracle_utils op=models instead of being
        // silently replaced by a preferred/default fallback during model refresh.
    }

    @MainActor
    func pickDiffCapableFallback() {
        // 1) High
        if let model = AIModel.findBestAvailableModel(
            in: availableModels,
            desiredFormat: .diff,
            priorities: AIModel.highDiffPriority
        ) {
            setPreferredModelRaw(model.rawValue, markDirty: false, reason: "prompt.validate_preferred_model.fallback.diff.high")
            return
        }
        // 2) Medium
        if let model = AIModel.findBestAvailableModel(
            in: availableModels,
            desiredFormat: .diff,
            priorities: AIModel.mediumDiffPriority
        ) {
            setPreferredModelRaw(model.rawValue, markDirty: false, reason: "prompt.validate_preferred_model.fallback.diff.medium")
            return
        }
        // 3) Simple
        if let model = AIModel.findBestAvailableModel(
            in: availableModels,
            desiredFormat: .diff,
            priorities: AIModel.simpleDiffPriority
        ) {
            setPreferredModelRaw(model.rawValue, markDirty: false, reason: "prompt.validate_preferred_model.fallback.diff.simple")
            return
        }

        // 4) Otherwise fallback to first available or empty
        if !availableModels.isEmpty {
            setPreferredModelRaw(availableModels[0].rawValue, markDirty: false, reason: "prompt.validate_preferred_model.fallback.first_available")
        } else {
            setPreferredModelRaw("", markDirty: false, reason: "prompt.validate_preferred_model.fallback.empty")
        }
    }

    @MainActor
    func pickContextBuilderFallbackModel() {
        // Priority: Simple Whole -> Medium Whole -> High Whole -> First Available
        if let model = AIModel.findBestAvailableModel(
            in: availableModels,
            desiredFormat: .whole, // Context builder prefers whole file models
            priorities: AIModel.simpleWholePriority
        ) {
            _contextBuilderModel = model.rawValue
            return
        }
        if let model = AIModel.findBestAvailableModel(
            in: availableModels,
            desiredFormat: .whole,
            priorities: AIModel.mediumWholePriority
        ) {
            _contextBuilderModel = model.rawValue
            return
        }
        if let model = AIModel.findBestAvailableModel(
            in: availableModels,
            desiredFormat: .whole,
            priorities: AIModel.highWholePriority
        ) {
            _contextBuilderModel = model.rawValue
            return
        }

        // Fallback to the first available model if no suitable 'whole' model found
        if !availableModels.isEmpty {
            _contextBuilderModel = preferredModel
        } else {
            _contextBuilderModel = "" // No models available
        }
    }

    func hasValidModelSelected() async -> Bool {
        await refreshAvailableModels()
        guard !preferredModel.isEmpty, !availableModels.isEmpty else { return false }
        return isModelCurrentlyUsable(preferredModel)
    }

    /// Checks if a model is available for use.
    /// Uses provider-based validation for stability when model definitions change.
    @MainActor
    func isModelCurrentlyUsable(_ rawValue: String) -> Bool {
        guard !rawValue.isEmpty else { return false }
        guard let model = AIModel.fromModelName(rawValue) else {
            return !availableModels.isEmpty
        }
        return isModelAvailable(model)
    }

    @MainActor
    func isModelAvailable(_ model: AIModel) -> Bool {
        // Custom models are always considered available if parseable
        if model.isCustom {
            return true
        }
        // Check if the model's provider has an API key configured
        // This is more stable than array membership which can fail when enum definitions change
        return isProviderConfigured(for: model)
    }

    // MARK: - Code Map Methods

    func handleCodeMapsGloballyDisabledChanged(_ disabled: Bool) {
        guard codeMapsGloballyDisabled != disabled else { return }
        setCodeMapsGloballyDisabled(disabled)
        tokenCountingViewModel.markDirty(.codeMap.union(.fileTree))
        isDirty = true
    }

    func resetPlanningPromptToDefault() {
        customPlanningPrompt = architectPrompt.content
    }

    // MARK: - Utility

    @MainActor
    func getSelectedPromptIDsSnapshot() -> [UUID] {
        // Keep snapshot in sync even if didSet didn't run during init-time
        if selectedPromptIDsArraySnapshot.count != selectedPromptIDs.count {
            selectedPromptIDsArraySnapshot = selectedPromptIDs.sorted { $0.uuidString < $1.uuidString }
        }
        return selectedPromptIDsArraySnapshot
    }

    func canonicalTabIndex(from name: String) -> Int? {
        ComposeTabState.defaultTitleIndex(name)
    }
}
