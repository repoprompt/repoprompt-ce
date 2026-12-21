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

@MainActor
class PromptViewModel: ObservableObject {
    static var debugLoggingEnabled = false
    var sendPromptAction: (() -> Void)?

    #if DEBUG
        var automaticReviewGitDiffProviderOverrideForTesting: ((AutomaticReviewGitDiffRequest) async -> AutomaticReviewGitDiffResult)?
        var agentAdmissionPersistenceReceiptHandlerForTesting:
            (@MainActor (AgentProvisionalAdmissionIdentity, AgentAdmissionPersistenceReceipt) async -> Void)?
        var agentAdmissionRecoveryCompletedHandlerForTesting:
            (@MainActor (AgentProvisionalAdmissionIdentity, AgentAdmissionRecoveryOutcome) async -> Void)?
        var agentAdmissionRecoveryRetryHandlerForTesting:
            (@MainActor (Int, AgentAdmissionRecoveryOutcome) async -> Void)?

        func setAutomaticReviewGitDiffProviderOverrideForTesting(
            _ override: ((AutomaticReviewGitDiffRequest) async -> AutomaticReviewGitDiffResult)?
        ) {
            automaticReviewGitDiffProviderOverrideForTesting = override
        }

        func testSetDirtyTabIDs(_ tabIDs: Set<UUID>) {
            dirtyTabIDs = tabIDs
        }

        func setAgentAdmissionPersistenceReceiptHandlerForTesting(
            _ handler: (@MainActor (AgentProvisionalAdmissionIdentity, AgentAdmissionPersistenceReceipt) async -> Void)?
        ) {
            agentAdmissionPersistenceReceiptHandlerForTesting = handler
        }

        func setAgentAdmissionRecoveryCompletedHandlerForTesting(
            _ handler: (@MainActor (AgentProvisionalAdmissionIdentity, AgentAdmissionRecoveryOutcome) async -> Void)?
        ) {
            agentAdmissionRecoveryCompletedHandlerForTesting = handler
        }

        func setAgentAdmissionRecoveryRetryHandlerForTesting(
            _ handler: (@MainActor (Int, AgentAdmissionRecoveryOutcome) async -> Void)?
        ) {
            agentAdmissionRecoveryRetryHandlerForTesting = handler
        }
    #endif

    // MARK: - Core Properties

    @Published private(set) var fileManager: WorkspaceFilesViewModel
    var workspaceFileContextStore: WorkspaceFileContextStore {
        fileManager.workspaceFileContextStore
    }

    @Published private(set) var gitViewModel: GitViewModel
    @Published private(set) var aiQueriesService: AIQueriesService?
    let windowID: Int
    var cancellables = Set<AnyCancellable>()
    var isDirty: Bool = false
    @Published private(set) var queryIdentifier = UUID()
    weak var workspaceManager: WorkspaceManagerViewModel?
    weak var selectionCoordinator: WorkspaceSelectionCoordinator?

    // MARK: - Compose Tabs

    @Published private(set) var currentComposeTabs: [ComposeTabState] = []
    @Published private(set) var sidebarWorkspaceSnapshot: SidebarWorkspaceSnapshot?
    @Published private(set) var activeComposeTabID: UUID? {
        didSet {
            guard oldValue != activeComposeTabID else { return }
            NotificationCenter.default.post(
                name: .activeComposeTabChanged,
                object: nil,
                userInfo: [
                    "tabID": activeComposeTabID as Any,
                    "windowID": windowID
                ]
            )
        }
    }

    @Published private(set) var dirtyTabIDs: Set<UUID> = []
    @Published private(set) var isSwitchingComposeTab: Bool = false
    var activeTabApplyTask: Task<Void, Never>?
    var activeTabApplyTaskTabID: UUID?
    var activeTabApplyTaskGeneration: UUID?
    var isDirtyStateUpdateScheduled = false

    // MARK: - Tab Close Listeners

    // Async listeners that are called before tabs are closed, allowing cleanup of running tasks.

    @Published private(set) var currentStashedTabs: [StashedTab] = []

    var composeTabsWillCloseListeners: [UUID: ComposeTabsWillCloseListener] = [:]
    var composeTabsDidRemoveListeners: [UUID: ComposeTabsDidRemoveListener] = [:]
    typealias ExactStashSettlement = @MainActor () async -> [ComposeTabPostRemovalIssue]
    typealias PrepareExactStashCleanup = @MainActor ([UUID: UUID?], UUID) -> ExactStashSettlement

    var composeTabsRemovalPreflight: (token: UUID, hook: ComposeTabsRemovalHook, prepareExactStash: PrepareExactStashCleanup?)?
    var hasActiveContextBuilderWorkForTab: (@MainActor (UUID) -> Bool)?
    var composeTabCascadeResolver: ComposeTabCascadeResolver?
    var stashedTabCascadeResolver: StashedTabCascadeResolver?
    var agentSessionCascadeSnapshotResolver: AgentSessionCascadeSnapshotResolver?
    /// Resolves a purge for the entire batch while the app window is registered.
    var resolveClosedTabMCPContextPurge: (@MainActor () -> (@MainActor (_ tabID: UUID) -> Void)?)?

    // MARK: - UI State Properties

    @Published var promptText: String = ""
    @Published var aiResponse: String = ""
    @Published private(set) var isQueryInProgress = false
    @Published private(set) var isCancellable = false
    @Published var instructionsHeight: CGFloat = 300
    @Published private(set) var activeFilesTab: FilesTab = .selected
    var filesTabSelection: FilesTabSelection = .followDefault
    @Published var selectedFileForPreview: FileViewModel?

    // MARK: - Files Tab Selection

    var storedActiveSubView: FilesTab? {
        if case let .explicit(tab) = filesTabSelection {
            return tab
        }
        return nil
    }

    func setFilesTabSelection(_ selection: FilesTabSelection, source: FilesTabChangeSource) {
        let previousSelection = filesTabSelection
        let previousResolved = activeFilesTab
        let resolved = resolveFilesTab(for: selection)

        filesTabSelection = selection
        if previousResolved != resolved {
            activeFilesTab = resolved
        }

        let didChange = previousSelection != selection || previousResolved != resolved
        if didChange {
            let shouldMarkDirty = (source == .user || source == .restore)
            if shouldMarkDirty {
                workspaceManager?.markWorkspaceDirty()
            }
            updateActiveTabDirtyState()
        }
    }

    func setActiveFilesTab(_ tab: FilesTab, source: FilesTabChangeSource) {
        setFilesTabSelection(.explicit(tab), source: source)
    }

    func resolveFilesTab(for selection: FilesTabSelection) -> FilesTab {
        switch selection {
        case let .explicit(tab):
            tab
        case .followDefault:
            .context
        }
    }

    /// Prompt Section Ordering State
    var promptSectionsOrderRaw: String {
        get { packagingSettings.promptSectionsOrderRaw() }
        set {
            guard newValue != promptSectionsOrderRaw else { return }
            packagingSettings.setPromptSectionsOrderRaw(newValue, commit: true)
            handlePromptPackagingSettingChanged()
        }
    }

    @Published var promptSectionsOrder: [PromptSection] = PromptAssemblyBuilder.defaultSectionOrder
    var duplicateUserInstructionsAtTop: Bool {
        get { packagingSettings.duplicateUserInstructionsAtTop() }
        set {
            guard newValue != duplicateUserInstructionsAtTop else { return }
            packagingSettings.setDuplicateUserInstructionsAtTop(newValue, commit: true)
            handlePromptPackagingSettingChanged()
        }
    }

    var disabledPromptSections: Set<PromptSection> {
        Set<PromptSection>()
    }

    // MARK: - File Display Properties

    var filePathDisplayOption: FilePathDisplay {
        get { FilePathDisplay(rawValue: packagingSettings.filePathDisplayOptionRaw()) ?? .full }
        set {
            guard newValue != filePathDisplayOption else { return }
            packagingSettings.setFilePathDisplayOptionRaw(newValue.rawValue, commit: true)
            handlePromptPackagingSettingChanged()
        }
    }

    var selectedFilesSortMethod: SortMethod {
        get { SortMethod(rawValue: packagingSettings.selectedFilesSortMethodRaw()) ?? .nameAscending }
        set {
            guard newValue != selectedFilesSortMethod else { return }
            packagingSettings.setSelectedFilesSortMethodRaw(newValue.rawValue, commit: true)
            handlePromptPackagingSettingChanged()
        }
    }

    @AppStorage("onlyIncludeRootsWithSelectedFiles") var onlyIncludeRootsWithSelectedFiles: Bool = true

    // MARK: - Model and Format Properties

    var fileEditFormat: FileEditFormat {
        get { FileEditFormat(rawValue: packagingSettings.fileEditFormatRaw()) ?? .diff }
        set {
            guard newValue != fileEditFormat else { return }
            packagingSettings.setFileEditFormatRaw(newValue.rawValue, commit: true)
            handlePromptPackagingSettingChanged()
        }
    }

    @Published var _preferredModel: String = ""
    var sessionPreferredModelOverrideRaw: String?
    @Published var _contextBuilderModel: String = "" // workspace-scoped (synced from ChatGlobalSettings)
    @Published var _planningModel: String = ""

    /// Returns the chosen planning model as an `AIModel` (falls back to preferredAIModel).
    var planningModel: AIModel {
        AIModel.fromModelName(planningModelName) ?? preferredAIModel
    }

    nonisolated static func mcpOraclePlanningModelResolution(
        rawValue: String,
        isModelAvailable: (AIModel) -> Bool
    ) -> MCPOraclePlanningModelResolution {
        let trimmedRawValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRawValue.isEmpty else {
            return .unconfigured
        }
        guard let model = AIModel.fromModelName(trimmedRawValue) else {
            return .invalid(rawValue: trimmedRawValue)
        }
        guard isModelAvailable(model) else {
            return .unavailable(model)
        }
        return .configured(model)
    }

    func mcpOraclePlanningModelResolution() -> MCPOraclePlanningModelResolution {
        Self.mcpOraclePlanningModelResolution(
            rawValue: planningModelName,
            isModelAvailable: { [weak self] model in
                self?.mcpOracleIsProviderConfigured(for: model) ?? false
            }
        )
    }

    func mcpOracleIsProviderConfigured(for model: AIModel) -> Bool {
        apiSettingsViewModel?.oracleModelIsAvailable(model) ?? false
    }

    nonisolated static func mcpOraclePlanningModelErrorMessage(
        for resolution: MCPOraclePlanningModelResolution,
        availabilityGuidance: ((AIModel) -> String)? = nil
    ) -> String? {
        switch resolution {
        case .configured:
            return nil
        case .unconfigured:
            return "MCP Oracle model is not configured. Select an Oracle model in the Models settings before using ask_oracle."
        case let .invalid(rawValue):
            return "MCP Oracle model raw value '\(rawValue)' is invalid. Select a valid Oracle model in the Models settings before using ask_oracle."
        case let .unavailable(model):
            let guidance = availabilityGuidance?(model)
            let suffix = guidance.map { " \($0)" } ?? ""
            return "MCP oracle model '\(model.displayName)' is not available.\(suffix)"
        }
    }

    /// String wrapper exposed to the UI for persistence.
    var planningModelName: String {
        get { _planningModel }
        set {
            setPlanningModelRaw(newValue, markDirty: true, reason: "prompt.model_selection.planning")
        }
    }

    func setPreferredModelRaw(_ rawValue: String, markDirty: Bool, reason _: String? = nil) {
        sessionPreferredModelOverrideRaw = nil
        var profile = currentAgentModelsProfile()
        let shouldSync = profile.syncChatModelWithOracle
        if _preferredModel != rawValue {
            _preferredModel = rawValue
        }
        profile.preferredComposeModelRaw = rawValue
        // Mirror the store-level Oracle guard in memory too: a blank/whitespace chat model
        // (pickDiffCapableFallback's empty branch) must not blank the in-memory Oracle, or the
        // Oracle dropdown briefly shows empty until the next settings sync re-reads it.
        if shouldSync, !rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            profile.planningModelRaw = rawValue
            if _planningModel != rawValue {
                _planningModel = rawValue
            }
        }
        persistCurrentAgentModelsProfile(profile)
        if markDirty {
            isDirty = true
        }
    }

    func setPlanningModelRaw(_ rawValue: String, markDirty: Bool, reason _: String? = nil) {
        var profile = currentAgentModelsProfile()
        let shouldSync = profile.syncChatModelWithOracle
        if _planningModel != rawValue {
            _planningModel = rawValue
        }
        profile.planningModelRaw = rawValue
        if shouldSync {
            profile.preferredComposeModelRaw = rawValue
            if _preferredModel != rawValue {
                sessionPreferredModelOverrideRaw = nil
                _preferredModel = rawValue
            }
        }
        persistCurrentAgentModelsProfile(profile)
        if markDirty {
            isDirty = true
        }
    }

    @Published private(set) var availableModels: [AIModel] = []
    @Published private(set) var apiSettingsViewModel: APISettingsViewModel?
    var apiSettingsObserver: AnyCancellable?
    var apiSettingsCancellables = Set<AnyCancellable>()

    @Published private(set) var availableAgentKinds: [AgentProviderKind] = AgentModelCatalog.selectableAgents(availability: .none, surface: .contextBuilder)

    /// Preferred context-builder agent from the effective Agent Models profile.
    @Published var contextBuilderAgent: AgentProviderKind = .claudeCode {
        didSet {
            guard oldValue != contextBuilderAgent else { return }
            if isSyncingSettings {
                return
            }
            if !isContextBuilderModelRawValidForAgent(contextBuilderAgentModelRaw, agent: contextBuilderAgent) {
                contextBuilderAgentModelRaw = defaultModelRaw(for: contextBuilderAgent)
            }
            persistContextBuilderSelectionToEffectiveProfile()
            postRecommendationsShouldRefresh(reason: "contextBuilderAgentChanged")
        }
    }

    /// Raw selected model for context builder agent.
    @Published var contextBuilderAgentModelRaw: String = AgentModel.defaultModel.rawValue {
        didSet {
            let normalized = contextBuilderAgentModelRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveRaw = normalized.isEmpty ? defaultModelRaw(for: contextBuilderAgent) : normalized
            guard oldValue.caseInsensitiveCompare(effectiveRaw) != .orderedSame else { return }
            if contextBuilderAgentModelRaw != effectiveRaw {
                contextBuilderAgentModelRaw = effectiveRaw
                return
            }
            if isSyncingSettings {
                return
            }
            if !isContextBuilderModelRawValidForAgent(effectiveRaw, agent: contextBuilderAgent) {
                contextBuilderAgentModelRaw = defaultModelRaw(for: contextBuilderAgent)
                return
            }
            persistContextBuilderSelectionToEffectiveProfile(modelRaw: effectiveRaw)
            postRecommendationsShouldRefresh(reason: "contextBuilderAgentModelChanged")
        }
    }

    /// Legacy enum wrapper over contextBuilderAgentModelRaw.
    var contextBuilderAgentModel: AgentModel {
        get { AgentModel.resolvedModel(forRaw: contextBuilderAgentModelRaw, agentKind: contextBuilderAgent) ?? .defaultModel }
        set { selectContextBuilderAgentModel(rawModel: newValue.rawValue) }
    }

    var contextBuilderAgentModelDisplayName: String {
        AgentModelCatalog.displayName(
            for: contextBuilderAgentModelRaw,
            agentKind: contextBuilderAgent,
            availability: agentAvailabilityContext
        )
    }

    func contextBuilderModelOptions(for agentKind: AgentProviderKind) -> [AgentModelOption] {
        AgentModelCatalog.options(for: agentKind, availability: agentAvailabilityContext, surface: .contextBuilder)
    }

    var agentAvailabilityContext: AgentModelCatalog.AvailabilityContext {
        apiSettingsViewModel?.agentModeAvailabilityContext ?? .none
    }

    func defaultModelRaw(for agentKind: AgentProviderKind) -> String {
        AgentModelCatalog.defaultModelRaw(for: agentKind, availability: agentAvailabilityContext, surface: .contextBuilder)
    }

    func refreshAvailableAgentKinds() {
        availableAgentKinds = AgentModelCatalog.selectableAgents(availability: agentAvailabilityContext, surface: .contextBuilder)
    }

    func resolvedPersistedContextBuilderSelection() -> AgentModelCatalog.NormalizedAgentSelection? {
        guard let apiSettingsViewModel,
              apiSettingsViewModel.isContextBuilderProviderValidationComplete
        else {
            return nil
        }
        let profile = currentAgentModelsProfile()
        let agentRaw = profile.contextBuilderAgentRaw
        let modelRaw = agentRaw.flatMap { profile.contextBuilderModelsByAgent?[$0] }
        return AutoRecommendationEngine.resolveContextBuilderSelection(
            persistedAgentRaw: agentRaw,
            persistedModelRaw: modelRaw,
            availability: apiSettingsViewModel.contextBuilderRestorationAvailabilityContext,
            enabledRecommendationProviders: modelSettings.globalRecommendationProviderFilter()
        )
    }

    func selectContextBuilderAgentModel(rawModel: String) {
        contextBuilderAgentModelRaw = rawModel
    }

    func isContextBuilderModelRawValidForAgent(_ rawModel: String, agent: AgentProviderKind) -> Bool {
        AgentModelCatalog.isValid(rawModel: rawModel, for: agent, availability: agentAvailabilityContext, surface: .contextBuilder)
    }

    func handleAgentProviderAvailabilityChanged(reason: String) {
        refreshAvailableAgentKinds()
        guard let normalizedContextBuilder = resolvedPersistedContextBuilderSelection() else { return }
        if normalizedContextBuilder.agent != contextBuilderAgent ||
            normalizedContextBuilder.modelRaw.caseInsensitiveCompare(contextBuilderAgentModelRaw) != .orderedSame
        {
            isSyncingSettings = true
            contextBuilderAgent = normalizedContextBuilder.agent
            contextBuilderAgentModelRaw = normalizedContextBuilder.modelRaw
            isSyncingSettings = false
            postRecommendationsShouldRefresh(reason: reason)
        }
    }

    /// Persist the visible Context Builder selection to the active Agent Models profile even
    /// when the user re-selects the same runtime fallback and observers do not fire.
    func commitContextBuilderSettings() {
        persistContextBuilderSelectionToEffectiveProfile()
        postRecommendationsShouldRefresh(reason: "contextBuilderSettingsCommitted")
    }

    func postRecommendationsShouldRefresh(reason: String) {
        var userInfo: [String: Any] = ["reason": reason]
        if case let .workspace(workspaceID) = currentAgentModelsEditingScope {
            userInfo["workspaceID"] = workspaceID
        }
        NotificationCenter.default.post(
            name: .recommendationsShouldRefresh,
            object: nil,
            userInfo: userInfo
        )
    }

    /// Temporary storage for customizations during preset transitions
    var preservedCustomizations: CopyCustomizations?

    /// Plan/Act mode persisted per workspace and mirrored into global chat settings.
    @Published var planActMode: PlanActMode = .chat {
        didSet {
            guard oldValue != planActMode else { return }
            if isSyncingSettings {
                return
            }
            guard let workspaceID = currentWorkspaceID else { return }

            var settings = settingsManager.chatSettings(for: workspaceID)
            if settings.planActMode != planActMode {
                settings.planActMode = planActMode
                settingsManager.updateChatSettings(settings, commit: nil)
            }
            isDirty = true
        }
    }

    var preferredAIModel: AIModel {
        // print("Preffered model: \(preferredModel)")
        AIModel.fromModelName(preferredModel) ?? .claude4Sonnet
        // print("model=\(model)")
    }

    var preferredModel: String {
        get { _preferredModel }
        set {
            setPreferredModelRaw(newValue, markDirty: true, reason: "prompt.model_selection.preferred_compose")
        }
    }

    /// Restores the model remembered by a chat session without changing the global compose default.
    func restorePreferredModelForSession(_ rawValue: String?) {
        guard let rawValue else {
            sessionPreferredModelOverrideRaw = nil
            syncModelSelectionFromSettingsManager()
            return
        }
        sessionPreferredModelOverrideRaw = rawValue
        if _preferredModel != rawValue {
            _preferredModel = rawValue
        }
    }

    var contextBuilderModel: AIModel {
        AIModel.fromModelName(_contextBuilderModel) ?? preferredAIModel // Fallback if stored value is invalid
    }

    var contextBuilderModelName: String {
        get { _contextBuilderModel }
        set {
            _contextBuilderModel = newValue
            isDirty = true
            // Persist to workspace settings
            guard let workspaceID = currentWorkspaceID else { return }
            var settings = settingsManager.chatSettings(for: workspaceID)
            settings.contextBuilderModelRaw = newValue
            settingsManager.updateChatSettings(settings, commit: true)
        }
    }

    var targetFileEditFormat: FileEditFormat {
        if fileEditFormat == .none {
            return .none
        }
        if preferredAIModel.isModelCapableOfDiff {
            return fileEditFormat
        }
        return .whole
    }

    func targetFileEditFormat(for model: AIModel) -> FileEditFormat {
        if fileEditFormat == .none {
            return .none
        }
        return model.isModelCapableOfDiff ? fileEditFormat : .whole
    }

    // MARK: - Model Settings

    var modelTemperature: Double {
        get { planningSettings.modelTemperature() }
        set {
            guard newValue != modelTemperature else { return }
            planningSettings.setModelTemperature(newValue, commit: true)
            handlePromptPackagingSettingChanged()
        }
    }

    var setModelTemperature: Bool {
        get { planningSettings.shouldSetModelTemperature() }
        set {
            guard newValue != setModelTemperature else { return }
            planningSettings.setShouldSetModelTemperature(newValue, commit: true)
            handlePromptPackagingSettingChanged()
        }
    }

    var customPlanningPrompt: String {
        get { planningSettings.customPlanningPrompt() }
        set {
            guard newValue != customPlanningPrompt else { return }
            planningSettings.setCustomPlanningPrompt(newValue, commit: true)
            handlePromptPackagingSettingChanged()
        }
    }

    // MARK: - File Tree Properties

    /// Workspace ID accessor
    var currentWorkspaceID: UUID? {
        fileManager.currentWorkspaceID
    }

    /// The active workspace's execution root, used by demand-scoped OpenCode effort probes on
    /// the Settings/popover surfaces (the composer's fallback tier). No worktree binding: these
    /// surfaces edit future configuration and only preview metadata.
    var activeWorkspaceRootPath: String? {
        workspaceManager?.activeWorkspace?.repoPaths.first
    }

    var currentAgentModelsEditingScope: AgentModelsEditingScope {
        guard let workspaceID = currentWorkspaceID,
              modelSettings.workspaceAgentModelsSettings(for: workspaceID).inheritanceMode == .useWorkspaceOverrides
        else {
            return .global
        }
        return .workspace(workspaceID)
    }

    func currentAgentModelsProfile() -> AgentModelsSettingsProfile {
        modelSettings.effectiveAgentModelsProfile(workspaceID: currentWorkspaceID)
    }

    func persistCurrentAgentModelsProfile(
        _ profile: AgentModelsSettingsProfile,
        contextBuilderWriteIntent: ContextBuilderSettingsWriteIntent = .preserveExistingOwnership
    ) {
        modelSettings.setAgentModelsProfile(profile, scope: currentAgentModelsEditingScope, contextBuilderWriteIntent: contextBuilderWriteIntent)
    }

    func persistContextBuilderSelectionToEffectiveProfile(modelRaw: String? = nil) {
        var profile = currentAgentModelsProfile()
        let rawModel = modelRaw ?? contextBuilderAgentModelRaw
        profile.contextBuilderAgentRaw = contextBuilderAgent.rawValue
        profile = profile.replacingContextBuilderModel(rawModel, for: contextBuilderAgent.rawValue)
        persistCurrentAgentModelsProfile(
            profile,
            contextBuilderWriteIntent: .userInitiated
        )
    }

    /// Set or clear the Context Builder agent's OpenCode effort pin, persisting the displayed
    /// agent+model choice atomically so the pin stays eligible in the effective profile.
    ///
    /// Guarded write: the captured scope/provider/model must still match the live selection
    /// resolved from the current effective profile, so a stale menu cannot revert a model changed
    /// by another surface before this view model's published cache receives its notification.
    func setContextBuilderModelParameter(
        _ selections: [ACPModelParameterSelection]?,
        expectedProviderID: ACPProviderID,
        expectedModelRaw: String,
        expectedScope: AgentModelsEditingScope
    ) {
        let scope = currentAgentModelsEditingScope
        guard scope == expectedScope,
              let liveSelection = resolvedPersistedContextBuilderSelection(),
              let providerID = liveSelection.agent.acpProviderID,
              providerID == expectedProviderID,
              ACPModelParameterIdentity.canonicalBaseModelRaw(
                  liveSelection.modelRaw,
                  providerID: providerID
              ) == ACPModelParameterIdentity.canonicalBaseModelRaw(
                  expectedModelRaw,
                  providerID: providerID
              )
        else { return }
        modelSettings.setAgentModelsContextBuilderModelParameter(
            selections,
            agentRaw: liveSelection.agent.rawValue,
            modelRaw: liveSelection.modelRaw,
            scope: scope
        )
    }

    /// The saved `.thinking` pin value for the current Context Builder selection, if any. The
    /// chip's saved-state input.
    func cursorContextBuilderMenuItems(options: [AgentModelOption], canApply: @escaping () -> Bool = { true }) -> [StableMenuItem] {
        let expectedScope = currentAgentModelsEditingScope
        let expectedAgent = contextBuilderAgent
        let expectedModel = contextBuilderAgentModelRaw
        let expectedPersisted = resolvedPersistedContextBuilderSelection()
        let pins = currentAgentModelsProfile().contextBuilderModelParametersByAgent?[AgentProviderKind.cursor.rawValue] ?? []
        return AgentModelStableMenuItems.cursorModelItems(
            options: options,
            selectedModelRaw: expectedAgent == .cursor ? expectedModel : "",
            selections: pins,
            onSelectModel: { [weak self] option in
                guard let self, canApply(), currentAgentModelsEditingScope == expectedScope,
                      resolvedPersistedContextBuilderSelection() == expectedPersisted,
                      contextBuilderAgent == expectedAgent, contextBuilderAgentModelRaw == expectedModel else { return }
                contextBuilderAgent = .cursor
                selectContextBuilderAgentModel(rawModel: option.rawValue)
                commitContextBuilderSettings()
            },
            onSelectParameter: { [weak self] option, parameter in
                guard let self, canApply(), currentAgentModelsEditingScope == expectedScope,
                      resolvedPersistedContextBuilderSelection() == expectedPersisted,
                      contextBuilderAgent == expectedAgent, contextBuilderAgentModelRaw == expectedModel else { return }
                let existing = currentAgentModelsProfile().contextBuilderModelParametersByAgent?[AgentProviderKind.cursor.rawValue] ?? []
                modelSettings.setAgentModelsContextBuilderModelParameter(
                    ACPModelParameterSelection.normalized(existing + [parameter]),
                    agentRaw: AgentProviderKind.cursor.rawValue, modelRaw: option.rawValue, scope: expectedScope
                )
            },
            onClearParameter: { [weak self] option, identity in
                guard let self, canApply(), currentAgentModelsEditingScope == expectedScope,
                      resolvedPersistedContextBuilderSelection() == expectedPersisted,
                      contextBuilderAgent == expectedAgent, contextBuilderAgentModelRaw == expectedModel else { return }
                let existing = currentAgentModelsProfile().contextBuilderModelParametersByAgent?[AgentProviderKind.cursor.rawValue] ?? []
                modelSettings.setAgentModelsContextBuilderModelParameter(
                    existing.filter { $0.identity != identity },
                    agentRaw: AgentProviderKind.cursor.rawValue, modelRaw: option.rawValue, scope: expectedScope
                )
            }
        )
    }

    var contextBuilderThinkingParameterValueRaw: String? {
        contextBuilderModelParameters.last { $0.kind == .thinking }?.valueRaw
    }

    /// The saved OpenCode effort pin for the current Context Builder agent+model selection,
    /// filtered to the persisted explicit choice's provider + canonical model.
    var contextBuilderModelParameters: [ACPModelParameterSelection] {
        currentAgentModelsProfile()
            .contextBuilderModelParameterSelections(
                for: contextBuilderAgent,
                modelRaw: contextBuilderAgentModelRaw
            )
    }

    var isSyncingSettings = false
    var suppressPromptPackagingSettingInvalidation = false
    @Published private(set) var codeMapsGloballyDisabled: Bool = false

    // MARK: - Copy Context Settings (used by Agent copy/export operations)

    @Published var fileTreeOption: FileTreeOption = .auto {
        didSet {
            guard oldValue != fileTreeOption else { return }
            // Recompute file-tree tokens regardless of sync state
            tokenCountingViewModel.markDirty(.fileTree)
            if isSyncingSettings {
                return
            }
            guard let workspaceID = currentWorkspaceID else { return }

            var settings = settingsManager.copySettings(for: workspaceID)
            if settings.fileTreeOption != fileTreeOption {
                settings.fileTreeOption = fileTreeOption
                settingsManager.updateCopySettings(settings, commit: nil)
            }

            // NEW: If we're in Manual preset, persist manual snapshot immediately
            if currentCopyPreset().builtInKind == .manual {
                snapshotManualCopySettings(commit: true)
            }

            isDirty = true
        }
    }

    @Published var codeMapUsage: CodeMapUsage = .auto {
        didSet {
            guard oldValue != codeMapUsage else { return }

            // Recompute code-map blobs/tokens regardless of sync state
            tokenCountingViewModel.markDirty(.codeMap)

            if currentCopyPreset().builtInKind == .manual,
               workingCopyCustomizations.codeMapUsage != nil
            {
                workingCopyCustomizations = workingCopyCustomizations.removingCodeMapUsageOverride()
            }

            if !isSyncingSettings {
                guard let workspaceID = currentWorkspaceID else { return }
                var settings = settingsManager.copySettings(for: workspaceID)
                if settings.codeMapUsage != codeMapUsage {
                    settings.codeMapUsage = codeMapUsage
                    settingsManager.updateCopySettings(settings, commit: nil)
                }

                if currentCopyPreset().builtInKind == .manual {
                    snapshotManualCopySettings(commit: true)
                }

                isDirty = true
            }
        }
    }

    @Published var gitDiffInclusionModeForCopy: GitDiffInclusionMode = .none {
        didSet {
            guard oldValue != gitDiffInclusionModeForCopy else { return }
            let gitViewModelWillPublishChange = gitViewModel.gitDiffInclusionMode != gitDiffInclusionModeForCopy
            if !gitViewModelWillPublishChange {
                tokenCountingViewModel.markGitDiffDirty()
            }
            if !isSyncingSettings {
                guard let workspaceID = currentWorkspaceID else { return }
                var settings = settingsManager.copySettings(for: workspaceID)
                if settings.gitInclusion != gitDiffInclusionModeForCopy {
                    settings.gitInclusion = gitDiffInclusionModeForCopy
                    settingsManager.updateCopySettings(settings, commit: nil)
                }

                // NEW: Persist Manual snapshot immediately
                if currentCopyPreset().builtInKind == .manual {
                    snapshotManualCopySettings(commit: true)
                }

                isDirty = true
            }
            gitViewModel.gitDiffInclusionMode = gitDiffInclusionModeForCopy
        }
    }

    // MARK: - Chat Context Settings (used in Chat views)

    @Published var fileTreeOptionForChat: FileTreeOption = .auto {
        didSet {
            guard oldValue != fileTreeOptionForChat else { return }
            if isSyncingSettings {
                return
            }
            guard let workspaceID = currentWorkspaceID else { return }

            var settings = settingsManager.chatSettings(for: workspaceID)
            if settings.fileTreeOption != fileTreeOptionForChat {
                settings.fileTreeOption = fileTreeOptionForChat
                settingsManager.updateChatSettings(settings, commit: nil)
            }

            // NEW: If chat preset is Manual, persist snapshot immediately
            if currentChatPreset().id == ChatPreset.BuiltIn.manual.id {
                snapshotManualChatSettings(commit: true)
            }

            isDirty = true
        }
    }

    @Published var codeMapUsageForChat: CodeMapUsage = .auto {
        didSet {
            guard oldValue != codeMapUsageForChat else { return }

            // Always refresh codemap tokens when chat usage changes
            tokenCountingViewModel.markDirty(.codeMap)

            if isSyncingSettings {
                return
            }
            guard let workspaceID = currentWorkspaceID else { return }

            var settings = settingsManager.chatSettings(for: workspaceID)
            if settings.codeMapUsage != codeMapUsageForChat {
                settings.codeMapUsage = codeMapUsageForChat
                settingsManager.updateChatSettings(settings, commit: nil)
            }

            // NEW: Persist Manual snapshot immediately for chat Manual preset
            if currentChatPreset().id == ChatPreset.BuiltIn.manual.id {
                snapshotManualChatSettings(commit: true)
            }

            isDirty = true
        }
    }

    @Published var gitDiffInclusionModeForChat: GitDiffInclusionMode = .none {
        didSet {
            guard oldValue != gitDiffInclusionModeForChat else { return }
            if isSyncingSettings {
                return
            }
            guard let workspaceID = currentWorkspaceID else { return }

            var settings = settingsManager.chatSettings(for: workspaceID)
            if settings.gitInclusion != gitDiffInclusionModeForChat {
                settings.gitInclusion = gitDiffInclusionModeForChat
                settingsManager.updateChatSettings(settings, commit: nil)
            }

            // NEW: Persist Manual snapshot immediately for chat Manual preset
            if currentChatPreset().id == ChatPreset.BuiltIn.manual.id {
                snapshotManualChatSettings(commit: true)
            }

            isDirty = true
        }
    }

    // MARK: - Auto-Switch to Manual Mode Wrapper Methods

    func syncModelSelectionFromSettingsManager() {
        let profile = currentAgentModelsProfile()
        _planningModel = Self.modelRawAfterSettingsSync(
            currentRaw: _planningModel,
            persistedRaw: profile.planningModelRaw
        )
        if sessionPreferredModelOverrideRaw == nil {
            _preferredModel = Self.modelRawAfterSettingsSync(
                currentRaw: _preferredModel,
                persistedRaw: profile.preferredComposeModelRaw
            )
        }
    }

    static func modelRawAfterSettingsSync(currentRaw _: String, persistedRaw: String?) -> String {
        guard let persistedRaw else { return "" }
        return persistedRaw
    }

    func syncAgentModelsSettingsFromSettingsManager() {
        refreshAvailableAgentKinds()
        if let normalizedContextBuilder = resolvedPersistedContextBuilderSelection() {
            if Self.debugLoggingEnabled {
                print("[PromptVM] syncSettings - normalized context builder agent: \(normalizedContextBuilder.agent.rawValue)")
            }
            contextBuilderAgent = normalizedContextBuilder.agent
            contextBuilderAgentModelRaw = normalizedContextBuilder.modelRaw
            if Self.debugLoggingEnabled {
                print("[PromptVM] syncSettings - contextBuilderAgentModelRaw set to: \(contextBuilderAgentModelRaw)")
            }
        }
        syncModelSelectionFromSettingsManager()
    }

    func syncSettingsFromSettingsManager() {
        guard let workspaceID = currentWorkspaceID else {
            isSyncingSettings = true
            syncAgentModelsSettingsFromSettingsManager()
            isSyncingSettings = false
            return
        }

        let copySettings = settingsManager.copySettings(for: workspaceID)
        let chatSettings = settingsManager.chatSettings(for: workspaceID)

        isSyncingSettings = true

        // NEW: Detect whether current presets are Manual
        let isCopyManual = (selectedCopyPresetID == BuiltInCopyPresets.manual.id)
        let isChatManual = (selectedChatPresetID == ChatPreset.BuiltIn.manual.id)

        // NEW: Prefer manual snapshots when in Manual; fallback to workspace defaults otherwise
        fileTreeOption = isCopyManual
            ? (copySettings.manualFileTreeOption ?? copySettings.fileTreeOption)
            : copySettings.fileTreeOption
        codeMapUsage = isCopyManual
            ? (copySettings.manualCodeMapUsage ?? copySettings.codeMapUsage)
            : copySettings.codeMapUsage

        // For non-Manual presets, apply the preset's git inclusion instead of persisted value
        if isCopyManual {
            gitDiffInclusionModeForCopy = copySettings.manualGitInclusion ?? copySettings.gitInclusion
        } else {
            // Apply the preset's git inclusion value
            let currentPreset = currentCopyPreset()
            let resolvedContext = resolvePromptContext(currentPreset, custom: nil)
            switch resolvedContext.gitInclusion {
            case .none: gitDiffInclusionModeForCopy = .none
            case .selected: gitDiffInclusionModeForCopy = .selectedFiles
            case .complete: gitDiffInclusionModeForCopy = .all
            }
        }

        fileTreeOptionForChat = isChatManual
            ? (chatSettings.manualFileTreeOption ?? chatSettings.fileTreeOption)
            : chatSettings.fileTreeOption
        codeMapUsageForChat = isChatManual
            ? (chatSettings.manualCodeMapUsage ?? chatSettings.codeMapUsage)
            : chatSettings.codeMapUsage
        planActMode = isChatManual
            ? (chatSettings.manualPlanActMode ?? chatSettings.planActMode)
            : chatSettings.planActMode

        // For non-Manual chat presets, apply the preset's git inclusion instead of persisted value
        if isChatManual {
            gitDiffInclusionModeForChat = chatSettings.manualGitInclusion ?? chatSettings.gitInclusion
        } else {
            // Apply the preset's git inclusion value
            let currentChatPreset = Self.resolvedWorkspaceChatPreset(for: selectedChatPresetID ?? ChatPreset.BuiltIn.chat.id)
            let presetGitInclusion = currentChatPreset.gitInclusion ?? .none
            switch presetGitInclusion {
            case .none: gitDiffInclusionModeForChat = .none
            case .selected: gitDiffInclusionModeForChat = .selectedFiles
            case .complete: gitDiffInclusionModeForChat = .all
            }
        }
        _contextBuilderModel = chatSettings.contextBuilderModelRaw ?? ""

        // Sync model and Context Builder selection from the effective Agent Models profile.
        syncAgentModelsSettingsFromSettingsManager()

        isSyncingSettings = false

        // NEW: pull persisted "restore previous preset" banner info
        lastNonManualCopyPresetID = copySettings.lastNonManualCopyPresetID
        lastNonManualChatPresetID = chatSettings.lastNonManualChatPresetID
        lastNonManualChatPresetName = chatSettings.lastNonManualChatPresetName ?? ""
        gitViewModel.gitDiffInclusionMode = gitDiffInclusionModeForCopy
    }

    /// Narrow re-sync of only the global-derived cache (Oracle model, preferred model,
    /// Context Builder agent/model), invoked when the shared global store is mutated from
    /// another window. Deliberately does NOT touch per-window copy/chat overlays.
    func syncGlobalDerivedSettingsFromStore() {
        isSyncingSettings = true
        defer { isSyncingSettings = false }

        // Sync Context Builder agent/model from global settings (single source of truth).
        if let normalizedContextBuilder = resolvedPersistedContextBuilderSelection() {
            contextBuilderAgent = normalizedContextBuilder.agent
            contextBuilderAgentModelRaw = normalizedContextBuilder.modelRaw
        }

        // Sync model selection (Oracle + preferred) from the global store.
        syncModelSelectionFromSettingsManager()
    }

    /// Updates fileTreeOption and auto-switches to Manual mode if needed
    func updateFileTreeOption(_ newValue: FileTreeOption) {
        // Check if we're in a non-manual preset
        if let currentID = selectedCopyPresetID,
           currentID != BuiltInCopyPresets.manual.id
        {
            // Switch to Manual without restoring prior manual overrides
            selectCopyPreset(BuiltInCopyPresets.manual.id, applySettings: false, restoreManualSnapshot: false)
        }

        // Now update the setting
        fileTreeOption = newValue
    }

    /// Updates codeMapUsage and auto-switches to Manual mode if needed
    func updateCodeMapUsage(_ newValue: CodeMapUsage) {
        // Check if we're in a non-manual preset
        if let currentID = selectedCopyPresetID,
           currentID != BuiltInCopyPresets.manual.id
        {
            // Switch to Manual without restoring prior manual overrides
            selectCopyPreset(BuiltInCopyPresets.manual.id, applySettings: false, restoreManualSnapshot: false)
        }

        // Now update the setting
        codeMapUsage = newValue
    }

    /// Updates gitDiffInclusionModeForCopy and auto-switches to Manual mode if needed
    func updateGitInclusion(_ newValue: GitDiffInclusionMode) {
        // Check if we're in a non-manual preset
        if let currentID = selectedCopyPresetID,
           currentID != BuiltInCopyPresets.manual.id
        {
            // Switch to Manual without restoring prior manual overrides
            selectCopyPreset(BuiltInCopyPresets.manual.id, applySettings: false, restoreManualSnapshot: false)
        }

        // Now update the setting
        gitDiffInclusionModeForCopy = newValue
    }

    /// Updates chat fileTreeOption and auto-switches to Manual mode if needed
    func updateFileTreeOptionForChat(_ newValue: FileTreeOption) {
        ensureManualPresetFor(context: .chat)

        fileTreeOptionForChat = newValue
    }

    /// Updates chat codeMapUsage and auto-switches to Manual mode if needed
    func updateCodeMapUsageForChat(_ newValue: CodeMapUsage) {
        ensureManualPresetFor(context: .chat)

        codeMapUsageForChat = newValue
    }

    /// Updates chat gitDiffInclusionMode and auto-switches to Manual mode if needed
    func updateGitInclusionForChat(_ newValue: GitDiffInclusionMode) {
        ensureManualPresetFor(context: .chat)

        gitDiffInclusionModeForChat = newValue
        gitViewModel.gitDiffInclusionMode = newValue
    }

    // MARK: - Clipboard Properties

    @AppStorage("includeFolderDirectory") var _includeFolderDirectory: Bool = false
    @AppStorage("includeFileTreeInAIQuery") var _includeFileTreeInAIQuery: Bool = true
    @AppStorage("includeSavedPromptsInClipboard") var includeSavedPromptsInClipboard: Bool = true
    @AppStorage("includeFilesInClipboard") var includeFilesInClipboard: Bool = true
    @AppStorage("includeUserPromptInClipboard") var includeUserPromptInClipboard: Bool = true
    var includeDatetimeInUserInstructions: Bool {
        get { packagingSettings.includeDatetimeInUserInstructions() }
        set {
            guard newValue != includeDatetimeInUserInstructions else { return }
            packagingSettings.setIncludeDatetimeInUserInstructions(newValue, commit: true)
            handlePromptPackagingSettingChanged()
        }
    }

    @AppStorage("spellCheckInstructions") var spellCheckInstructions: Bool = false

    var includeFolderDirectory: Bool {
        get { _includeFolderDirectory }
        set {
            if _includeFolderDirectory != newValue {
                _includeFolderDirectory = newValue
                isDirty = true
            }
        }
    }

    // MARK: - Token Counting

    /// Keep token updates isolated from PromptViewModel's objectWillChange.
    let tokenCountingViewModel = TokenCountingViewModel()

    /// Copy/Chat Preset Selection
    static var defaultCopyPresetID: UUID {
        BuiltInCopyPresets.standard.id
    }

    @Published var selectedCopyPresetID: UUID? = BuiltInCopyPresets.standard.id
    @Published var selectedChatPresetID: UUID? = ChatPreset.BuiltIn.chat.id
    @Published var workingCopyCustomizations: CopyCustomizations = .init()

    /// Track last non-manual copy preset for undo functionality
    @Published var lastNonManualCopyPresetID: UUID? = BuiltInCopyPresets.standard.id

    // --- NEW: persisted, per-workspace last non-manual chat preset ---
    @Published var lastNonManualChatPresetID: UUID? = nil
    @Published var lastNonManualChatPresetName: String = ""

    // Manual-by-intent support
    @Published var isApplyingPresetOverrides = false
    var isApplyingChatPreset = false

    var chatPromptEntriesCache: (key: ChatPromptEntriesCacheKey, entries: [PromptFileEntry])?
    var chatSelectionVersion: UInt64 = 0
    var chatSlicesVersion: UInt64 = 0
    var chatAutoCodemapVersion: UInt64 = 0
    var chatCodemapAuthorityVersion: UInt64 = 0
    var chatFileSystemDeltaVersion: UInt64 = 0
    var chatContextTokenBaselineCache: ChatContextTokenBaselineCache?

    // MARK: - Prompt Management Properties

    @Published var storedPrompts: [StoredPrompt] = []
    @Published var metaInstructions: [MetaInstruction] = []
    @Published var metaInstructionsForChat: [MetaInstruction] = []
    @Published var selectedInstructionsText: String = "" {
        didSet {
            // Any change to resolved instruction text should update totals
            if oldValue != selectedInstructionsText {
                tokenCountingViewModel.markInstructionsDirty()
            }
        }
    }

    @Published var selectedPromptIDs: Set<UUID> = [] {
        didSet {
            // Maintain a stable ordering for persistence, reduce unnecessary diffs
            selectedPromptIDsArraySnapshot = selectedPromptIDs.sorted { $0.uuidString < $1.uuidString }
            workspaceManager?.markWorkspaceDirty()
            updateActiveTabDirtyState()
            // Changing stored prompt selection changes instruction tokens
            tokenCountingViewModel.markInstructionsDirty()
        }
    }

    @Published var selectedPromptIDsForChat: Set<UUID> = []
    @Published private(set) var hasManualCopyPromptSelection = false
    @Published private(set) var hasManualChatPromptSelection = false

    /// Cached, stable-ordered snapshot to avoid Set→Array conversions on hot paths
    var selectedPromptIDsArraySnapshot: [UUID] = []

    // MARK: - Initialization

    let settingsManager: any WorkspaceOverlaySettingsManaging
    private let packagingSettings: any PromptPackagingSettingsManaging
    private let planningSettings: any OracleAndPlanningSettingsManaging
    private let modelSettings: any AgentModelsSettingsManaging
    let storedPromptPersistence: any StoredPromptPersistenceServing
    let promptClipboardPasteboard: NSPasteboard
    let perfRecorder: any AgentModePerfRecording

    #if DEBUG
        var clipboardContentBuilderOverrideForTesting: (() async -> String?)?
        var clipboardCommitCompletionForTesting: ((Bool) -> Void)?
    #endif

    var initialModelRefreshTask: Task<Void, Never>?

    #if DEBUG
        private(set) static var constructionCountForTesting = 0
    #endif

    init(
        fileManager: WorkspaceFilesViewModel,
        aiQueriesService: AIQueriesService? = nil,
        apiSettingsViewModel: APISettingsViewModel,
        windowID: Int,
        settingsManager: any WorkspaceOverlaySettingsManaging & PromptPackagingSettingsManaging & OracleAndPlanningSettingsManaging & AgentModelsSettingsManaging,
        storedPromptPersistence: (any StoredPromptPersistenceServing)? = nil,
        promptClipboardPasteboard: NSPasteboard = .general,
        refreshAvailableModelsOnInit: Bool = true,
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    ) {
        #if DEBUG
            Self.constructionCountForTesting += 1
        #endif
        self.fileManager = fileManager
        gitViewModel = GitViewModel(fileManager: fileManager)
        self.aiQueriesService = aiQueriesService
        self.apiSettingsViewModel = apiSettingsViewModel
        self.windowID = windowID
        self.settingsManager = settingsManager
        packagingSettings = settingsManager
        planningSettings = settingsManager
        modelSettings = settingsManager
        self.storedPromptPersistence = storedPromptPersistence ?? StoredPromptPersistenceService()
        self.promptClipboardPasteboard = promptClipboardPasteboard
        self.perfRecorder = perfRecorder
        codeMapsGloballyDisabled = GlobalSettingsStore.shared.globalCodeMapsDisabled()

        // Removed usage of workspaceManager to load an initial prompt
        // self.promptText = workspaceManager.activeWorkspace?.currentPromptText ?? ""

        setupObservers()
        setupAPISettingsObserver()
        configureTokenCountingViewModel()
        startTokenCountUpdateTimer()
        loadStoredPrompts()
        updateFileTree()

        if refreshAvailableModelsOnInit {
            initialModelRefreshTask = Task { [weak self] in
                guard let self else { return }
                await refreshAvailableModels()
            }
        }

        syncSettingsFromSettingsManager()

        // Initialize/migrate prompt-packaging settings without marking a new tab dirty on launch.
        suppressPromptPackagingSettingInvalidation = true
        upgradePlanningPromptIfNeeded()

        // Load the prompt section order from storage
        loadPromptSectionOrder()
        suppressPromptPackagingSettingInvalidation = false

        // Initialize chat preset with the read-only Chat default.
        selectChatPreset(ChatPreset.BuiltIn.chat.id)

        if selectedCopyPresetID == nil {
            selectCopyPreset(Self.defaultCopyPresetID)
        }
    }

    // MARK: - Setup and Observer Configuration

    func setupObservers() {
        // Live cross-window sync: when another window mutates the shared global store
        // (Oracle model, Context Builder agent, role defaults, …), re-seed this window's
        // global-derived cache. Dispatched to the main queue to avoid synchronous re-entry
        // during our own write-back, and guarded by `isSyncingSettings` to prevent loops.
        let settingsObservation = settingsManager.globalSettingsStore.observeChanges { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.isSyncingSettings else { return }
                    self.syncGlobalDerivedSettingsFromStore()
                }
            }
        }
        AnyCancellable { settingsObservation.cancel() }.store(in: &cancellables)

        // Sync prompt text with workspace manager after debounce
        $promptText
            .removeDuplicates()
            .dropFirst()
            .debounce(for: .seconds(0.4), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                isDirty = true
                // ⬇️ Only mark prompt-text dirty (light recalculation)
                tokenCountingViewModel.markPromptDirty()
                workspaceManager?.markWorkspaceDirty()
                updateActiveTabDirtyState()
            }
            .store(in: &cancellables)

        fileManager.$selectedFiles
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.isDirty = true
                // ⬇️ Heavy changes (selection impacts baseline)
                self?.tokenCountingViewModel.markDirty()
                self?.workspaceManager?.markWorkspaceDirty()
                self?.updateActiveTabDirtyState()
                self?.bumpChatPromptEntriesSelectionVersion()
            }
            .store(in: &cancellables)

        fileManager.selectionClearedPublisher
            .sink { [weak self] in
                self?.workspaceManager?.markWorkspaceDirty()
                self?.updateActiveTabDirtyState()
            }
            .store(in: &cancellables)

        fileManager.$autoCodemapFiles
            // Root/selection reconciliation can republish an unchanged list while a save is
            // being prepared; only a real change may invalidate it. Dedupe before dropFirst
            // so the initial value is the comparison baseline.
            .map { $0.map(\.fullPath) }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.workspaceManager?.markWorkspaceDirty()
                self?.updateActiveTabDirtyState()
                self?.bumpChatPromptEntriesAutoCodemapVersion()
            }
            .store(in: &cancellables)

        fileManager.$manualCodemapFiles
            // Root/selection reconciliation can republish an unchanged list while a save is
            // being prepared; only a real change may invalidate it. Dedupe before dropFirst
            // so the initial value is the comparison baseline.
            .map { $0.map(\.fullPath) }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.workspaceManager?.markWorkspaceDirty()
                self?.updateActiveTabDirtyState()
                self?.bumpChatPromptEntriesAutoCodemapVersion()
            }
            .store(in: &cancellables)

        let codeMapsObservation = GlobalSettingsStore.shared.observeCodeMapsGloballyDisabledChanges { [weak self] disabled in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.handleCodeMapsGloballyDisabledChanged(disabled) }
            }
        }
        AnyCancellable { codeMapsObservation.cancel() }.store(in: &cancellables)

        fileManager.$selectionSlicesByFileID
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.bumpChatPromptEntriesSlicesVersion()
            }
            .store(in: &cancellables)

        tokenCountingViewModel.tokenCalculationCompletedPublisher
            .sink { [weak self] in
                self?.bumpChatPromptEntriesCodemapAuthorityVersion()
            }
            .store(in: &cancellables)

        bumpChatPromptEntriesCodemapAuthorityVersion()

        fileManager.fileSystemDeltasAppliedPublisher
            .sink { [weak self] _ in
                // File content changes alter full-file prompt blocks even when selection and topology are unchanged.
                // Track them in the cache key so an in-flight cold rebuild cannot re-store stale content.
                guard let self else { return }
                chatFileSystemDeltaVersion &+= 1
                chatContextTokenBaselineCache = nil
            }
            .store(in: &cancellables)

        // Update git view model when root folders change
        fileManager.$rootFolders
            .receive(on: DispatchQueue.main)
            .sink { [weak self] rootFolders in
                let visibleRoots = rootFolders.filter { !$0.isSystemRoot }
                self?.gitViewModel.updateRootFolders(visibleRoots)
            }
            .store(in: &cancellables)

        // Observe git diff inclusion mode changes
        gitViewModel.$gitDiffInclusionMode
            // Workspace settings sync can reassign the current mode while a save is
            // being prepared. Only a changed mode may invalidate that capture.
            // Keep the initial value as the comparison baseline before dropping it.
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.isDirty = true
                // ⬇️ Only git diff tokens change (light recalculation)
                self?.tokenCountingViewModel.markGitDiffDirty()
                self?.workspaceManager?.markWorkspaceDirty()
                self?.updateActiveTabDirtyState()
            }
            .store(in: &cancellables)

        // Reload settings when recommendations are applied
        NotificationCenter.default.publisher(for: .recommendationsDidApply)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self else { return }
                // If notification includes a workspaceID, only sync if it matches this PromptVM's workspace
                if let targetWorkspaceID = notification.userInfo?["workspaceID"] as? UUID {
                    guard targetWorkspaceID == currentWorkspaceID else {
                        if Self.debugLoggingEnabled {
                            print("[PromptVM] Skipping sync - notification for workspace \(targetWorkspaceID), but this VM is for \(currentWorkspaceID?.uuidString ?? "nil")")
                        }
                        return
                    }
                    // Discard window overlay so we read fresh values from global store
                    // (recommendations are applied directly to GlobalSettingsStore, bypassing WindowSettingsManager overlay)
                    settingsManager.discardWindowOverrides(for: targetWorkspaceID)
                    if Self.debugLoggingEnabled {
                        print("[PromptVM] Discarded window overlays for workspace \(targetWorkspaceID) before sync")
                    }
                }
                syncSettingsFromSettingsManager()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .agentModelsSettingsDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                self?.handleAgentModelsSettingsDidChange(notification)
            }
            .store(in: &cancellables)
    }

    func handleAgentModelsSettingsDidChange(_ notification: Notification) {
        let scopeRaw = notification.userInfo?[AgentModelsSettingsNotification.scopeKey] as? String
        let workspaceID = notification.userInfo?[AgentModelsSettingsNotification.workspaceIDKey] as? UUID
        if scopeRaw == AgentModelsSettingsNotification.Scope.workspace.rawValue,
           workspaceID != currentWorkspaceID
        {
            return
        }
        isSyncingSettings = true
        syncAgentModelsSettingsFromSettingsManager()
        isSyncingSettings = false
    }

    func invalidateChatPromptEntriesCache() {
        chatPromptEntriesCache = nil
        chatContextTokenBaselineCache = nil
    }

    func bumpChatPromptEntriesSelectionVersion() {
        chatSelectionVersion &+= 1
        invalidateChatPromptEntriesCache()
    }

    func bumpChatPromptEntriesSlicesVersion() {
        chatSlicesVersion &+= 1
        invalidateChatPromptEntriesCache()
    }

    func bumpChatPromptEntriesAutoCodemapVersion() {
        chatAutoCodemapVersion &+= 1
        invalidateChatPromptEntriesCache()
    }

    func bumpChatPromptEntriesCodemapAuthorityVersion() {
        chatCodemapAuthorityVersion &+= 1
        invalidateChatPromptEntriesCache()
    }

    // MARK: - Compose Tab Management

    // MARK: - Encapsulated State Mutators (preserving private(set) boundaries)

    func setCurrentComposeTabs(_ tabs: [ComposeTabState]) {
        currentComposeTabs = tabs
    }

    func updateCurrentComposeTab(at index: Int, to tab: ComposeTabState) {
        currentComposeTabs[index] = tab
    }

    func setCurrentStashedTabs(_ tabs: [StashedTab]) {
        currentStashedTabs = tabs
    }

    func setSidebarWorkspaceSnapshot(_ snapshot: SidebarWorkspaceSnapshot?) {
        sidebarWorkspaceSnapshot = snapshot
    }

    func setActiveComposeTabID(_ id: UUID?) {
        activeComposeTabID = id
    }

    func setDirtyTabIDs(_ ids: Set<UUID>) {
        dirtyTabIDs = ids
    }

    func insertDirtyTabID(_ id: UUID) {
        dirtyTabIDs.insert(id)
    }

    func removeDirtyTabID(_ id: UUID) {
        dirtyTabIDs.remove(id)
    }

    func subtractDirtyTabIDs(_ ids: Set<UUID>) {
        dirtyTabIDs.subtract(ids)
    }

    func setIsSwitchingComposeTab(_ switching: Bool) {
        isSwitchingComposeTab = switching
    }

    func setAvailableModels(_ models: [AIModel]) {
        availableModels = models
    }

    func setAPISettingsViewModelRef(_ viewModel: APISettingsViewModel?) {
        apiSettingsViewModel = viewModel
    }

    func setAIQueriesService(_ service: AIQueriesService?) {
        aiQueriesService = service
    }

    func setIsQueryInProgress(_ inProgress: Bool) {
        isQueryInProgress = inProgress
    }

    func setIsCancellable(_ cancellable: Bool) {
        isCancellable = cancellable
    }

    func setCodeMapsGloballyDisabled(_ disabled: Bool) {
        codeMapsGloballyDisabled = disabled
    }

    func setHasManualCopyPromptSelection(_ value: Bool) {
        hasManualCopyPromptSelection = value
    }

    func setHasManualChatPromptSelection(_ value: Bool) {
        hasManualChatPromptSelection = value
    }

    @TaskLocal static var exactRemovalPreflightProof: (@MainActor @Sendable () -> Bool)?

    @TaskLocal static var stashedTabCleanupProof: (@MainActor @Sendable (UUID) -> Bool)?

    deinit {
        initialModelRefreshTask?.cancel()
        activeTabApplyTask?.cancel()
        cancellables.removeAll()
        /*
         // Stop any background timer/work owned by the token counter.
         let counter = tokenCountingViewModel
         Task { await counter.stopTokenCountUpdateTimer() }
         */
    }
}
