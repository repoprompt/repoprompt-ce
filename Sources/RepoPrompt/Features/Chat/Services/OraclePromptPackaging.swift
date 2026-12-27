import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptVCS
import RepoPromptWorkspaceContext

enum OraclePromptPackaging {
    @MainActor
    static func configuration(preset: ChatPreset, mode: OracleMode, workspace: WorkspaceModel, chatSelection: [UUID]?) throws -> OraclePromptConfiguration {
        let global = GlobalSettingsStore.shared
        let settings = global.chatSettings(for: workspace.id)
        let prompts = try storedPrompts()
        let manual = workspace.chatPresetId == ChatPreset.BuiltIn.manual.id
        let activePreset = PromptViewModel.resolvedWorkspaceChatPreset(for: workspace.chatPresetId ?? ChatPreset.BuiltIn.chat.id)
        let git: GitInclusion = if manual {
            switch settings.manualGitInclusion ?? settings.gitInclusion {
            case .none: .none
            case .all: .complete
            case .selectedFiles: .selected
            }
        } else { activePreset.gitInclusion ?? .none }
        let config = resolvedContext(
            preset: preset,
            tree: manual ? settings.manualFileTreeOption ?? settings.fileTreeOption : settings.fileTreeOption,
            codeMaps: manual ? settings.manualCodeMapUsage ?? settings.codeMapUsage : settings.codeMapUsage,
            codeMapsDisabled: global.globalCodeMapsDisabled(),
            git: git
        )
        let customPlan = global.customPlanningPrompt()
        let defaultChatIDs = activePreset.useStoredPromptsAsSystem == true && activePreset.storedPromptIds?.count == 1
            ? [] : activePreset.storedPromptIds ?? []
        let ids = chatSelection.map { Set($0) } ?? (manual ? settings.manualSelectedPromptIDs : nil) ?? Set(defaultChatIDs)
        return .capture(
            chatPreset: preset,
            mode: mode,
            activeConfig: config,
            storedPrompts: prompts,
            planningPrompt: customPlan.isEmpty ? PromptViewModel.defaultArchitectPrompt.content : customPlan,
            chatPrompt: PromptViewModel.chatPrompt(hasRoots: !workspace.repoPaths.isEmpty),
            metaInstructionsForChat: prompts.filter { ids.contains($0.id) }.map { .init(title: $0.title, content: $0.content) }
        )
    }

    static func storedPrompts() throws -> [StoredPromptRecord] {
        var prompts = try StoredPromptPersistenceService().loadPrompts().get()
        let defaults = [PromptViewModel.defaultArchitectPrompt, PromptViewModel.defaultReviewPrompt, PromptViewModel.defaultEngineerPrompt, PromptViewModel.defaultMcpAgentPrompt, PromptViewModel.defaultMcpPairProgramPrompt]
        prompts += defaults.filter { builtin in !prompts.contains(where: { $0.id == builtin.id }) }
        return prompts
    }

    static func resolvedContext(
        preset: ChatPreset,
        tree: FileTreeOption,
        codeMaps: CodeMapUsage,
        codeMapsDisabled: Bool,
        git: GitInclusion
    ) -> PromptContextResolved {
        PromptContextResolved(
            includeFiles: true,
            includeUserPrompt: true,
            includeMetaPrompts: true,
            includeFileTree: true,
            fileTreeMode: preset.fileTreeMode ?? tree,
            codeMapUsage: codeMapsDisabled ? .none : preset.codeMapUsage ?? codeMaps,
            gitInclusion: preset.gitInclusion ?? git,
            storedPromptIds: preset.storedPromptIds
        )
    }

    static func message(from preAssembly: PromptContextPreAssemblyResult, filePathDisplay: FilePathDisplay, systemPrompt: String, metaInstructions: [MetaInstruction], conversation: [ConversationEntry], temperature: Double?, order: [PromptSection], disabled: Set<PromptSection>, duplicateUserInstructions: Bool) -> AIMessage {
        let (_, codeEntries) = PromptPackagingService.partitionPromptEntriesForGitDiff(
            preAssembly.entries
        )
        let partitionedBlocks = PromptPackagingService.generatePartitionedFileBlocks(
            codeEntries,
            filePathDisplay: filePathDisplay,
            codemapPresentation: preAssembly.codemapPresentation,
            displayPathResolver: { entry in
                preAssembly.displayPath(for: entry)
            }
        )
        let fileTreeString = PromptPackagingService.combinedFileMapContent(
            fileTreeContent: preAssembly.fileTreeContent,
            codemapBlocks: partitionedBlocks.codemapBlocks
        ) ?? ""
        return PromptPackagingService.buildAIMessage(
            systemPrompt: systemPrompt,
            metaInstructions: metaInstructions,
            fileTree: fileTreeString,
            fileContents: partitionedBlocks.contentBlocks,
            gitDiff: preAssembly.gitDiff,
            conversation: conversation,
            temperature: temperature,
            promptSectionsOrder: order,
            disabledPromptSections: disabled,
            duplicateUserInstructionsAtTop: duplicateUserInstructions
        )
    }

    @concurrent
    static func resolveCompleteGitDiff(
        rootPath: String,
        compareIntent: ReviewGitCompareIntent,
        requiresExactRoot: Bool = false
    ) async -> String? {
        let capturedRoot = URL(fileURLWithPath: rootPath, isDirectory: true)
        let resolved = if requiresExactRoot {
            await VCSService.shared.resolveRepoForRead(at: capturedRoot, authorizedRoots: [capturedRoot])
        } else {
            await VCSService.shared.resolveRepo(from: capturedRoot)
        }
        guard let resolvedRepo = resolved,
              !requiresExactRoot || GitRepoRootAuthorization.canonicalPath(resolvedRepo.rootURL.path) == rootPath
        else { return PromptContextGitDiffPolicy.unavailableCompleteGitDiffMessage }
        let target: GitDiffTarget = switch compareIntent {
        case .uncommittedHEAD:
            .uncommitted(base: "HEAD")
        case let .uncommittedMergeBase(symbolicBase):
            .uncommittedMergeBase(base: symbolicBase)
        }
        do {
            let result = try await GitDiffEngine.shared.diffText(
                target: target,
                scope: .all,
                selectedAbsolutePaths: [],
                repoURL: requiresExactRoot ? capturedRoot : resolvedRepo.rootURL,
                allowCachedResult: false
            )
            return result.text.isEmpty ? nil : result.text
        } catch {
            return nil
        }
    }

    private struct PackagingSettingsSnapshot {
        let display: FilePathDisplay
        let onlyIncludeRootsWithSelectedFiles: Bool
        let showCodeMapMarkers: Bool
        let temperature: Double?
        let order: [PromptSection]
        let duplicateUserInstructions: Bool
    }

    @MainActor
    private static func capturePackagingSettings() -> PackagingSettingsSnapshot {
        let settings = GlobalSettingsStore.shared
        return PackagingSettingsSnapshot(
            display: FilePathDisplay(rawValue: settings.filePathDisplayOptionRaw()) ?? .full,
            onlyIncludeRootsWithSelectedFiles: UserDefaults.standard.object(forKey: "onlyIncludeRootsWithSelectedFiles") as? Bool ?? true,
            showCodeMapMarkers: !settings.globalCodeMapsDisabled(),
            temperature: settings.shouldSetModelTemperature() ? settings.modelTemperature() : nil,
            order: PromptViewModel.resolvedPromptSectionOrder(raw: settings.promptSectionsOrderRaw()),
            duplicateUserInstructions: settings.duplicateUserInstructionsAtTop()
        )
    }

    @concurrent
    static func package(_ configuration: OraclePromptConfiguration, source: OracleSendPackagingContext, store: WorkspaceFileContextStore, conversation: [ConversationEntry], contextBuilderMode: HeadlessMode? = nil, finalReviewAuthorization: ContextBuilderFinalReviewAuthorization? = nil) async throws -> AIMessage {
        if let prebuilt = source.prebuiltAIMessage { return prebuilt }
        guard let lookup = source.lookupContext else { throw ChatToolError.invalidParams("Oracle packaging requires a captured file context") }
        let capturedSettings = await capturePackagingSettings()
        var config = configuration.promptContext
        if let contextBuilderMode { config.gitInclusion = contextBuilderMode == .review ? .selected : .none }
        let git = AutomaticReviewGitDiffCoordinator(dependencies: .live(store: store))
        let roots = await store.rootRefs(scope: lookup.rootScope)
        let request = PromptContextPreAssemblyRequest(
            cfg: config, selection: source.selection, store: store, lookupContext: lookup,
            filePathDisplay: capturedSettings.display, onlyIncludeRootsWithSelectedFiles: capturedSettings.onlyIncludeRootsWithSelectedFiles,
            showCodeMapMarkers: capturedSettings.showCodeMapMarkers, selectedGitDiffFolderPolicy: .expandFolders,
            reviewGitContext: source.reviewGitContext, sourceTabID: source.sourceTabID, finalReviewAuthorization: finalReviewAuthorization,
            selectedGitDiffProvider: { await git.resolve($0) }, completeGitDiffProvider: {
                guard let root = source.reviewGitContext.completeDiffRootPath,
                      roots.contains(where: { $0.standardizedFullPath == root }) else { return PromptContextGitDiffPolicy.unavailableCompleteGitDiffMessage }
                return await resolveCompleteGitDiff(rootPath: root, compareIntent: source.reviewGitContext.compareIntent)
            }
        )
        if config.includeFiles {
            try await PromptSelectedFileContentRequirement.awaitAppliedIngress(selection: source.selection, lookupContext: lookup, store: store)
        }
        return try await PromptContextPreAssemblyService.withResolvedStrict(request) { assembly in
            try PromptSelectedFileContentRequirement.validate(assembly, config: config)
            return message(
                from: assembly,
                filePathDisplay: capturedSettings.display,
                systemPrompt: configuration.systemPrompt,
                metaInstructions: configuration.metaInstructions,
                conversation: conversation,
                temperature: capturedSettings.temperature,
                order: capturedSettings.order,
                disabled: [],
                duplicateUserInstructions: capturedSettings.duplicateUserInstructions
            )
        }
    }
}
