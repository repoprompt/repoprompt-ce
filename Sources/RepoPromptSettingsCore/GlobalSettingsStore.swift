import Foundation
import Observation
import os
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptShared

// MARK: - Codex Hook Approval Settings

@MainActor
package protocol CodexHookApprovalSettingsProviding {
    func codexHookApprovalStrictModeEnabled(workspaceID: UUID?) -> Bool
}

/// Synchronous provider helpers cannot hop to MainActor. Only the store publishes
/// here, at the same boundary as an initial load, replacement, or scalar edit.
package final class ModelOverrideReader: Sendable {
    private let storage = OSAllocatedUnfairLock(initialState: GlobalScalarPreferences.ModelOverrideSettingsData())

    package var snapshot: GlobalScalarPreferences.ModelOverrideSettingsData {
        storage.withLock { $0 }
    }

    fileprivate func install(_ overrides: GlobalScalarPreferences.ModelOverrideSettingsData?) {
        storage.withLock { $0 = overrides ?? .init() }
    }
}

// MARK: - Global Settings Store (Persistent)

package typealias SettingsObserver<Value> = @MainActor @Sendable (Value) -> Void

/// The store keeps this private so views observe only the exact scalar preference they read.
@Observable
private final class ObservedScalarPreferences {
    var showDates = false
    var showTooltips = true
    var commandCenterEnabled = false
    var toolbarButtons = Set(OptionalToolbarButton.allCases)
    var automaticWakesPaused = false
    var claudeWakeCompactionThresholdPercent = 80
    var agentFollowUpBehavior: AgentFollowUpBehavior = .steer
    var fileMentionPickerStyleRaw: String?
    var autoWorkflowEnabled = false
    var contextBuilder: GlobalScalarPreferences.ContextBuilderSettings?
}

/// This is the single source of truth for workspace default settings.
/// Primary persistence is the Application Support JSON document at
/// `~/Library/Application Support/RepoPrompt CE/Settings/globalSettings.json`.
/// Windows use WindowSettingsManager to maintain local overlays.
@MainActor
@Observable
package class GlobalSettingsStore: CodexHookApprovalSettingsProviding {
    package nonisolated static let sharedModelOverrides = ModelOverrideReader()
    package static let shared = GlobalSettingsStore(modelOverrideReader: sharedModelOverrides)
    package nonisolated let modelOverrideReader: ModelOverrideReader

    package typealias EventHandler = @MainActor (GlobalSettingsEvent, GlobalSettingsStore) -> Void

    /// App composition installs a synchronous adapter before settings-driven feature work.
    /// Events are emitted at the original memory/write boundary, including commit=false.
    package static var applicationEventHandler: EventHandler?
    @ObservationIgnored package var eventHandler: EventHandler?

    private func emit(_ event: GlobalSettingsEvent) {
        (eventHandler ?? Self.applicationEventHandler)?(event, self)
    }

    private static let defaultUserDefaults: UserDefaults = {
        if SettingsProcessEnvironment.isUnitTestProcess {
            return UserDefaults(suiteName: "RepoPromptCE.unit-settings.\(UUID().uuidString)")!
        }
        return .standard
    }()

    package let defaults: UserDefaults
    private let persistence: GlobalSettingsPersistence
    @ObservationIgnored private var pendingProfileSave: (id: UUID, hasPendingStartupMigration: Bool)?
    @ObservationIgnored private var acceptsDeferredProfileSaves = true
    private let invalidAgentModelsProfileAssertion: (String) -> Void

    package private(set) var copySettings: [UUID: CopyGlobalSettings] = [:] {
        didSet { notifySettingsDidChange() }
    }

    package private(set) var chatSettings: [UUID: ChatGlobalSettings] = [:] {
        didSet {
            if chatSettings != oldValue {
                notifySettingsDidChange()
            }
        }
    }

    package private(set) var agentModelsSettingsByWorkspaceID: [UUID: WorkspaceAgentModelsSettings] = [:] {
        didSet {
            if agentModelsSettingsByWorkspaceID != oldValue {
                notifySettingsDidChange()
            }
        }
    }

    package struct CodeMapSettingsSnapshot: Equatable {
        package let nonGitCodeMapsEnabled: Bool
        package let codeMapsGloballyDisabled: Bool
        package let globalSettingRevision: UInt64
        package let nonGitSettingRevision: UInt64

        package init(
            nonGitCodeMapsEnabled: Bool,
            codeMapsGloballyDisabled: Bool,
            globalSettingRevision: UInt64,
            nonGitSettingRevision: UInt64 = 1
        ) {
            self.nonGitCodeMapsEnabled = nonGitCodeMapsEnabled
            self.codeMapsGloballyDisabled = codeMapsGloballyDisabled
            self.globalSettingRevision = globalSettingRevision
            self.nonGitSettingRevision = nonGitSettingRevision
        }
    }

    private let codeMapSettingsLock = OSAllocatedUnfairLock(
        initialState: CodeMapSettingsSnapshot(
            nonGitCodeMapsEnabled: false,
            codeMapsGloballyDisabled: false,
            globalSettingRevision: 1
        )
    )

    package nonisolated func codeMapSettingsSnapshot() -> CodeMapSettingsSnapshot {
        codeMapSettingsLock.withLock { $0 }
    }

    package private(set) var codeMapsGloballyDisabled = false
    package private(set) var nonGitCodeMapsEnabled = false

    /// The runtime reads both flags together, including off the main actor.
    /// Install the whole pair before sending even a single-flag notification.
    private func installCodeMapSettings() {
        let disabled = globalDefaults.codeMapsGloballyDisabled ?? false
        let enabled = globalDefaults.nonGitCodeMapsEnabled ?? false
        let globalChanged = codeMapsGloballyDisabled != disabled
        let nonGitChanged = nonGitCodeMapsEnabled != enabled
        guard globalChanged || nonGitChanged else { return }

        codeMapSettingsLock.withLock { state in
            state = CodeMapSettingsSnapshot(
                nonGitCodeMapsEnabled: enabled,
                codeMapsGloballyDisabled: disabled,
                globalSettingRevision: globalChanged ? state.globalSettingRevision &+ 1 : state.globalSettingRevision,
                nonGitSettingRevision: nonGitChanged ? state.nonGitSettingRevision &+ 1 : state.nonGitSettingRevision
            )
        }
        if globalChanged { codeMapsGloballyDisabled = disabled }
        if nonGitChanged { nonGitCodeMapsEnabled = enabled }
        if globalChanged { codeMapsGloballyDisabledObservers.forEach { $0(codeMapsGloballyDisabled) } }
        if nonGitChanged { nonGitCodeMapsEnabledObservers.forEach { $0(nonGitCodeMapsEnabled) } }
        codeMapSettingsObservers.forEach { $0(codeMapSettingsSnapshot()) }
        notifySettingsDidChange()
    }

    package private(set) var modelRouterSettingsRevision: UInt64 = 0 {
        didSet {
            if modelRouterSettingsRevision != oldValue {
                notifySettingsDidChange()
            }
        }
    }

    /// Independent revision for Usage Balancing settings so toggling balancing or changing
    /// strategy never invalidates or cancels in-flight Model Router requests.
    package private(set) var usageBalancingSettingsRevision: UInt64 = 0 {
        didSet {
            if usageBalancingSettingsRevision != oldValue {
                notifySettingsDidChange()
            }
        }
    }

    package private(set) var autoEffortSettingsRevision: UInt64 = 0 {
        didSet {
            if autoEffortSettingsRevision != oldValue {
                notifySettingsDidChange()
            }
        }
    }

    package private(set) var autoWorkflowSettingsRevision: UInt64 = 0 {
        didSet {
            if autoWorkflowSettingsRevision != oldValue {
                notifySettingsDidChange()
            }
        }
    }

    @ObservationIgnored private var routerDemandObservers: [UUID: AsyncStream<RoutingSettingsSnapshot>.Continuation] = [:]
    /// Non-nil when the on-disk settings file is blocked (unreadable or a newer schema).
    /// UI surfaces this when the store cannot safely repair the document automatically.
    package private(set) var persistenceBlockReason: GlobalSettingsPersistenceBlockReason? {
        didSet {
            reconcilePersistenceBlockDismissal()
            if persistenceBlockReason != oldValue {
                notifySettingsDidChange()
            }
        }
    }

    /// True when a failed startup migration must be retried through the raw-preserving
    /// transaction instead of the ordinary typed save path.
    package var isPendingPreservingMigrationRetry: Bool {
        pendingProfileSave?.hasPendingStartupMigration ?? persistence.fileStore.hasPendingStartupMigration
    }

    package private(set) var sessionDismissedPersistenceBlockReason: GlobalSettingsPersistenceBlockReason? {
        didSet {
            if sessionDismissedPersistenceBlockReason != oldValue {
                notifySettingsDidChange()
            }
        }
    }

    package var globalDefaults = GlobalDefaults(discoverAgentRaw: nil, discoverModelsByAgent: nil)
    private var externalDefaultsRevision: UInt64 = 0
    private let changeObservers = SettingsObservers<Void>()
    private let automaticWakePauseObservers = SettingsObservers<Bool>()
    private let codeMapsGloballyDisabledObservers = SettingsObservers<Bool>()
    private let nonGitCodeMapsEnabledObservers = SettingsObservers<Bool>()
    private let codeMapSettingsObservers = SettingsObservers<CodeMapSettingsSnapshot>()
    @ObservationIgnored private var isInitialized = false
    @ObservationIgnored private var changeNotificationSuppressionDepth = 0
    @ObservationIgnored private var hasDeferredChangeNotification = false

    private let observedScalarPreferences = ObservedScalarPreferences()

    package func observeChanges(_ receive: @escaping SettingsObserver<Void>) -> SettingsSubscription {
        changeObservers.observe(receive)
    }

    package func observeAutomaticWakePauseChanges(
        _ receive: @escaping SettingsObserver<Bool>
    ) -> SettingsSubscription {
        automaticWakePauseObservers.observe(receive)
    }

    package func observeCodeMapsGloballyDisabledChanges(
        emitInitial: Bool = false,
        _ receive: @escaping SettingsObserver<Bool>
    ) -> SettingsSubscription {
        let subscription = codeMapsGloballyDisabledObservers.observe(receive)
        if emitInitial {
            receive(codeMapsGloballyDisabled)
        }
        return subscription
    }

    package func observeNonGitCodeMapsEnabledChanges(
        emitInitial: Bool = false,
        _ receive: @escaping SettingsObserver<Bool>
    ) -> SettingsSubscription {
        let subscription = nonGitCodeMapsEnabledObservers.observe(receive)
        if emitInitial {
            receive(nonGitCodeMapsEnabled)
        }
        return subscription
    }

    package func observeCodeMapSettingsChanges(
        _ receive: @escaping SettingsObserver<CodeMapSettingsSnapshot>
    ) -> SettingsSubscription {
        codeMapSettingsObservers.observe(receive)
    }

    package func trackExternalDefaultsAccess() {
        _ = externalDefaultsRevision
    }

    package func notifyExternalSettingDidChange() {
        externalDefaultsRevision &+= 1
        notifySettingsDidChange()
    }

    private func notifySettingsDidChange() {
        guard isInitialized else { return }
        if changeNotificationSuppressionDepth > 0 {
            hasDeferredChangeNotification = true
            return
        }
        changeObservers.forEach { $0(()) }
    }

    private func withCoalescedChangeNotification<T>(_ body: () throws -> T) rethrows -> T {
        changeNotificationSuppressionDepth += 1
        defer {
            changeNotificationSuppressionDepth -= 1
            if changeNotificationSuppressionDepth == 0, hasDeferredChangeNotification {
                hasDeferredChangeNotification = false
                notifySettingsDidChange()
            }
        }
        return try body()
    }

    package var scalarPreferences = GlobalScalarPreferences() {
        didSet {
            if scalarPreferences.modelOverrides != oldValue.modelOverrides {
                modelOverrideReader.install(scalarPreferences.modelOverrides)
            }
            let showDates = scalarPreferences.ui?.showDatesInMessageTimestamps ?? false
            if observedScalarPreferences.showDates != showDates {
                observedScalarPreferences.showDates = showDates
            }
            let paused = scalarPreferences.agentMode?.automaticWakesPaused ?? false
            if observedScalarPreferences.automaticWakesPaused != paused {
                observedScalarPreferences.automaticWakesPaused = paused
            }
            let threshold = Self.normalizedClaudeWakeCompactionThresholdPercent(
                scalarPreferences.agentMode?.claudeWakeCompactionThresholdPercent
            )
            if observedScalarPreferences.claudeWakeCompactionThresholdPercent != threshold {
                observedScalarPreferences.claudeWakeCompactionThresholdPercent = threshold
            }
            let followUpBehavior = Self.normalizedAgentFollowUpBehavior(
                scalarPreferences.agentMode?.agentFollowUpBehavior
            )
            if observedScalarPreferences.agentFollowUpBehavior != followUpBehavior {
                observedScalarPreferences.agentFollowUpBehavior = followUpBehavior
            }
            let fileMentionStyleRaw = scalarPreferences.ui?.fileMentionPickerStyle
            if observedScalarPreferences.fileMentionPickerStyleRaw != fileMentionStyleRaw {
                observedScalarPreferences.fileMentionPickerStyleRaw = fileMentionStyleRaw
            }
            let autoWorkflow = scalarPreferences.agentMode?.autoWorkflowEnabled == true
            if observedScalarPreferences.autoWorkflowEnabled != autoWorkflow {
                observedScalarPreferences.autoWorkflowEnabled = autoWorkflow
            }
            if scalarPreferences.contextBuilder != oldValue.contextBuilder {
                observedScalarPreferences.contextBuilder = scalarPreferences.contextBuilder
            }
            if scalarPreferences.ui != oldValue.ui {
                let tooltips = scalarPreferences.ui?.showTooltips ?? true
                if observedScalarPreferences.showTooltips != tooltips {
                    observedScalarPreferences.showTooltips = tooltips
                }
                let center = scalarPreferences.ui?.experimentalCommandCenter ?? false
                if observedScalarPreferences.commandCenterEnabled != center {
                    observedScalarPreferences.commandCenterEnabled = center
                }
                let buttons = Self.shownOptionalToolbarButtons(in: scalarPreferences)
                if observedScalarPreferences.toolbarButtons != buttons {
                    observedScalarPreferences.toolbarButtons = buttons
                }
            }
            if paused != (oldValue.agentMode?.automaticWakesPaused ?? false) {
                automaticWakePauseObservers.forEach { $0(paused) }
            }
        }
    }

    private static let defaultAppearanceModeRaw = "System"
    private static let defaultFilePathDisplayOptionRaw = "Full"
    private static let defaultSelectedFilesSortMethodRaw = "nameAscending"
    private static let defaultFileEditFormatRaw = "Diff"
    private static let defaultComplexEditStrategyRaw = "Sequential split"
    package static let telemetryEnabledDefaultsKey = "telemetry.enabled"
    private static let settingsWriteDiagnosticsLimit = 80

    @ObservationIgnored private var settingsWriteDiagnostics: [GlobalSettingsWriteDiagnostic] = []

    package init(
        defaults: UserDefaults? = nil,
        fileStore: GlobalSettingsFileStoring = GlobalSettingsFileStore(),
        modelOverrideReader: ModelOverrideReader? = nil,
        invalidAgentModelsProfileAssertion: @escaping (String) -> Void = { assertionFailure($0) }
    ) {
        self.modelOverrideReader = modelOverrideReader ?? ModelOverrideReader()
        self.defaults = defaults ?? Self.defaultUserDefaults
        persistence = GlobalSettingsPersistence(fileStore: fileStore)
        self.invalidAgentModelsProfileAssertion = invalidAgentModelsProfileAssertion
        load()
        reconcilePersistenceBlockDismissal()
        isInitialized = true
    }

    package func reloadFontScaleBodySizeFromDisk(normalize: (Double) -> Double) -> Double? {
        let fileStore = persistence.fileStore
        do {
            let document = try fileStore.readSnapshot()
            guard let diskRawValue = document?.scalarPreferences?.ui?.fontScaleBodySize else {
                return nil
            }
            let normalized = normalize(diskRawValue)
            var preferences = scalarPreferences
            var uiSettings = preferences.ui ?? GlobalScalarPreferences.UISettings()
            uiSettings.fontScaleBodySize = normalized
            preferences.ui = uiSettings
            guard preferences != scalarPreferences else {
                return normalized
            }

            scalarPreferences = preferences
            notifySettingsDidChange()
            return normalized
        } catch {
            print("⚠️ Failed to reload font scale from global settings JSON at \(fileStore.fileURL.path): \(error)")
            return nil
        }
    }

    package func dismissCurrentPersistenceBlockForSession() {
        sessionDismissedPersistenceBlockReason = persistenceBlockReason
    }

    package var isCurrentPersistenceBlockDismissedForSession: Bool {
        guard let persistenceBlockReason else { return false }
        return sessionDismissedPersistenceBlockReason == persistenceBlockReason
    }

    private func reconcilePersistenceBlockDismissal() {
        guard let persistenceBlockReason else {
            sessionDismissedPersistenceBlockReason = nil
            return
        }
        if sessionDismissedPersistenceBlockReason != persistenceBlockReason {
            sessionDismissedPersistenceBlockReason = nil
        }
    }

    package func recordSettingsWriteDiagnostic(
        key: String,
        oldValue: String?,
        newValue: String?,
        commit: Bool,
        markUserDefined: Bool? = nil,
        reason: String?,
        fileID: StaticString,
        line: UInt,
        function: StaticString
    ) {
        let fallbackReason = "\(function)"
        let trimmedReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let diagnostic = GlobalSettingsWriteDiagnostic(
            timestamp: Date(),
            key: key,
            oldValue: oldValue,
            newValue: newValue,
            commit: commit,
            markUserDefined: markUserDefined,
            reason: trimmedReason?.isEmpty == false ? trimmedReason! : fallbackReason,
            caller: "\(fileID):\(line) \(function)"
        )
        settingsWriteDiagnostics.append(diagnostic)
        if settingsWriteDiagnostics.count > Self.settingsWriteDiagnosticsLimit {
            settingsWriteDiagnostics.removeFirst(settingsWriteDiagnostics.count - Self.settingsWriteDiagnosticsLimit)
        }
    }

    // MARK: - Access Methods

    package func copySettings(for workspaceID: UUID) -> CopyGlobalSettings {
        if let existing = copySettings[workspaceID] {
            return existing
        }
        // Create default settings for new workspace
        let newSettings = CopyGlobalSettings(workspaceID: workspaceID)
        copySettings[workspaceID] = newSettings
        save()
        return newSettings
    }

    package func chatSettings(for workspaceID: UUID) -> ChatGlobalSettings {
        chatSettingsResult(for: workspaceID).settings
    }

    /// Returns chat settings for a workspace, along with whether they were newly created.
    /// Use this when you need to know if this is a brand new workspace (for auto-apply).
    package func chatSettingsResult(for workspaceID: UUID) -> (settings: ChatGlobalSettings, isNew: Bool) {
        if let existing = chatSettings[workspaceID] {
            return (existing, false)
        }
        // Create default settings for new workspace
        let newSettings = ChatGlobalSettings(workspaceID: workspaceID)
        chatSettings[workspaceID] = newSettings
        save()
        return (newSettings, true)
    }

    package func updateCopySettings(_ settings: CopyGlobalSettings) {
        copySettings[settings.workspaceID] = settings
        save()
    }

    package func updateCopySettings(_ settings: CopyGlobalSettings, commit: Bool) {
        copySettings[settings.workspaceID] = settings
        if commit {
            save()
        }
    }

    package func updateChatSettings(_ settings: ChatGlobalSettings) {
        chatSettings[settings.workspaceID] = settings
        // NOTE: We no longer sync workspace Context Builder agent/model to global defaults here.
        // Global Context Builder settings are now the single source of truth, updated only via
        // setGlobalContextBuilderAgentSelection() when the user explicitly changes them.
        save()
    }

    package func updateChatSettings(_ settings: ChatGlobalSettings, commit: Bool) {
        chatSettings[settings.workspaceID] = settings
        // NOTE: We no longer sync workspace Context Builder agent/model to global defaults here.
        // Global Context Builder settings are now the single source of truth.
        if commit {
            save()
        }
    }

    // MARK: - Scoped Agent Models Settings

    package func globalAgentModelsProfile() -> AgentModelsSettingsProfile {
        AgentModelsSettingsProfile(
            planningModelRaw: scalarPreferences.modelSelection?.planningModel,
            additionalOracleModelRaws: scalarPreferences.modelSelection?.additionalOracleModels ?? [],
            oracleReconciliationGuidance: scalarPreferences.modelSelection?.oracleReconciliationGuidance,
            agentRepromptGuidance: scalarPreferences.modelSelection?.agentRepromptGuidance,
            agentRepromptModelRaw: scalarPreferences.modelSelection?.agentRepromptModelRaw,
            agentRepromptMode: scalarPreferences.modelSelection?.agentRepromptMode,
            agentRepromptIncludesRecentChat: scalarPreferences.modelSelection?.agentRepromptIncludesRecentChat,
            preferredComposeModelRaw: scalarPreferences.modelSelection?.preferredComposeModel,
            syncChatModelWithOracle: resolvedSyncChatModelWithOracleFromCurrentPreferences(),
            contextBuilderAgentRaw: globalDefaults.discoverAgentRaw,
            contextBuilderModelsByAgent: globalDefaults.discoverModelsByAgent,
            mcpAgentRoleOverrides: globalDefaults.mcpAgentRoleOverrides,
            restrictMCPAgentDiscoveryToRoleLabels: restrictMCPAgentDiscoveryToRoleLabels(),
            mcpAgentRoleModelParameters: globalDefaults.mcpAgentRoleModelParameters,
            contextBuilderModelParametersByAgent: globalDefaults.contextBuilderModelParametersByAgent
        )
    }

    package func setGlobalAgentModelsProfile(
        _ profile: AgentModelsSettingsProfile,
        contextBuilderWriteIntent: ContextBuilderSettingsWriteIntent
    ) {
        updateGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: contextBuilderWriteIntent)
        notifySettingsDidChange()
        save()
        postAgentModelsSettingsDidChange(scope: .global)
    }

    /// Applies a UI edit immediately and submits its snapshot for ordered persistence.
    /// The return value reports admission of the live edit. Disk failures surface through
    /// `persistenceBlockReason` when the save completes.
    package func setGlobalAgentModelsProfileWithDeferredSave(
        _ profile: AgentModelsSettingsProfile,
        contextBuilderWriteIntent: ContextBuilderSettingsWriteIntent
    ) -> Bool {
        guard acceptsDeferredProfileSaves else { return false }
        updateGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: contextBuilderWriteIntent)
        let id = UUID()
        pendingProfileSave = (id, isPendingPreservingMigrationRetry)
        persistence.enqueueSave(makeDocument()) { [weak self] blockReason in
            self?.completeProfileSave(id: id, blockReason: blockReason)
        }
        notifySettingsDidChange()
        postAgentModelsSettingsDidChange(scope: .global)
        return true
    }

    private func updateGlobalAgentModelsProfile(
        _ profile: AgentModelsSettingsProfile,
        contextBuilderWriteIntent: ContextBuilderSettingsWriteIntent
    ) {
        let oldProfile = globalAgentModelsProfile()
        let normalized = normalizedAgentModelsProfile(profile)
        var modelSelection = scalarPreferences.modelSelection ?? GlobalScalarPreferences.ModelSelectionSettings()
        modelSelection.planningModel = normalized.planningModelRaw
        modelSelection.additionalOracleModels = normalized.additionalOracleModelRaws.isEmpty
            ? nil
            : normalized.additionalOracleModelRaws
        modelSelection.oracleReconciliationGuidance = normalized.oracleReconciliationGuidance
        modelSelection.agentRepromptGuidance = normalized.agentRepromptGuidance
        modelSelection.agentRepromptModelRaw = normalized.agentRepromptModelRaw
        modelSelection.agentRepromptMode = normalized.agentRepromptMode
        modelSelection.agentRepromptIncludesRecentChat = normalized.agentRepromptIncludesRecentChat
        modelSelection.preferredComposeModel = normalized.preferredComposeModelRaw
        modelSelection.syncChatModelWithOracle = normalized.syncChatModelWithOracle
        scalarPreferences.modelSelection = modelSelection

        var agentMode = scalarPreferences.agentMode ?? GlobalScalarPreferences.AgentModeSettings()
        agentMode.restrictMCPAgentDiscoveryToRoleLabels = normalized.restrictMCPAgentDiscoveryToRoleLabels
        scalarPreferences.agentMode = agentMode

        globalDefaults.discoverAgentRaw = normalized.contextBuilderAgentRaw
        globalDefaults.discoverModelsByAgent = normalized.contextBuilderModelsByAgent
        globalDefaults.mcpAgentRoleOverrides = normalized.mcpAgentRoleOverrides
        globalDefaults.mcpAgentRoleModelParameters = normalized.mcpAgentRoleModelParameters
        globalDefaults.contextBuilderModelParametersByAgent = normalized.contextBuilderModelParametersByAgent
        switch contextBuilderWriteIntent {
        case .preserveExistingOwnership:
            break
        case .userInitiated:
            globalDefaults.didUserSetDiscoverAgentDefaults = true
        case .automaticSeed:
            if globalDefaults.didUserSetDiscoverAgentDefaults != true {
                globalDefaults.didUserSetDiscoverAgentDefaults = false
            }
        }

        recordAgentModelsProfileWriteDiagnostic(
            scope: .global,
            workspaceID: nil,
            oldProfile: oldProfile,
            newProfile: normalized,
            attemptedProfile: profile
        )
    }

    package func workspaceAgentModelsSettings(for workspaceID: UUID) -> WorkspaceAgentModelsSettings {
        agentModelsSettingsByWorkspaceID[workspaceID] ?? WorkspaceAgentModelsSettings()
    }

    package func setWorkspaceAgentRepromptEnabled(workspaceID: UUID, enabled: Bool) {
        var settings = workspaceAgentModelsSettings(for: workspaceID)
        guard (settings.agentRepromptEnabled ?? false) != enabled else { return }
        settings.agentRepromptEnabled = enabled ? true : nil
        agentModelsSettingsByWorkspaceID[workspaceID] = settings
        save()
        postAgentModelsSettingsDidChange(scope: .workspace(workspaceID))
    }

    package func setWorkspaceAgentModelsInheritanceMode(
        workspaceID: UUID,
        mode: AgentModelsInheritanceMode
    ) {
        var settings = agentModelsSettingsByWorkspaceID[workspaceID] ?? WorkspaceAgentModelsSettings()
        let oldProfile = settings.profile
        settings.inheritanceMode = mode
        if mode == .useWorkspaceOverrides, settings.profile == nil {
            settings.profile = globalAgentModelsProfile()
        }
        agentModelsSettingsByWorkspaceID[workspaceID] = settings
        if oldProfile != settings.profile, let newProfile = settings.profile {
            recordAgentModelsProfileWriteDiagnostic(
                scope: .workspace,
                workspaceID: workspaceID,
                oldProfile: oldProfile,
                newProfile: newProfile
            )
        }
        save()
        postAgentModelsSettingsDidChange(scope: .workspace(workspaceID))
    }

    package func workspaceAgentModelsProfile(for workspaceID: UUID) -> AgentModelsSettingsProfile? {
        agentModelsSettingsByWorkspaceID[workspaceID]?.profile
    }

    package func setWorkspaceAgentModelsProfile(
        workspaceID: UUID,
        profile: AgentModelsSettingsProfile
    ) {
        let existing = agentModelsSettingsByWorkspaceID[workspaceID]
        let oldProfile = existing?.profile
        let normalized = normalizedAgentModelsProfile(profile)
        let settings = WorkspaceAgentModelsSettings(
            inheritanceMode: existing?.inheritanceMode ?? .useWorkspaceOverrides,
            profile: normalized,
            agentRepromptEnabled: existing?.agentRepromptEnabled
        )
        agentModelsSettingsByWorkspaceID[workspaceID] = settings
        recordAgentModelsProfileWriteDiagnostic(
            scope: .workspace,
            workspaceID: workspaceID,
            oldProfile: oldProfile,
            newProfile: normalized,
            attemptedProfile: profile
        )
        save()
        postAgentModelsSettingsDidChange(scope: .workspace(workspaceID))
    }

    package func effectiveAgentModelsProfile(workspaceID: UUID?) -> AgentModelsSettingsProfile {
        guard let workspaceID else { return globalAgentModelsProfile() }
        let settings = workspaceAgentModelsSettings(for: workspaceID)
        guard settings.inheritanceMode == .useWorkspaceOverrides,
              let profile = settings.profile
        else {
            return globalAgentModelsProfile()
        }
        return normalizedAgentModelsProfile(profile)
    }

    /// Removes hidden OpenAI service-tier wrappers from every Agent Models profile
    /// in one durable transaction. Notifications are synchronous and emitted only
    /// after the complete state has been installed and saved.
    package func normalizeDisabledOpenAIServiceTierVariants(normalizeModelRaw: (String) -> String) {
        func normalized(_ raw: String?) -> String? {
            guard let raw else { return nil }
            return normalizeModelRaw(raw)
        }

        func normalizedTieredRoleOverrides(_ overrides: [String: String]?) -> [String: String]? {
            overrides?.mapValues { raw in
                guard let selection = AgentModelSelectionID.parse(raw) else { return raw }
                let modelRaw = normalizeModelRaw(selection.modelRaw)
                guard modelRaw != selection.modelRaw,
                      !modelRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else {
                    return raw
                }
                return AgentModelSelectionID(agentRaw: selection.agentRaw, modelRaw: modelRaw).rawValue
            }
        }

        var globalChanged = false
        var modelSelection = scalarPreferences.modelSelection ?? GlobalScalarPreferences.ModelSelectionSettings()
        let planning = normalized(modelSelection.planningModel)
        let additional = modelSelection.additionalOracleModels?.compactMap(normalized)
        let compose = normalized(modelSelection.preferredComposeModel)
        if planning != modelSelection.planningModel
            || additional != modelSelection.additionalOracleModels
            || compose != modelSelection.preferredComposeModel
        {
            modelSelection.planningModel = planning
            modelSelection.additionalOracleModels = additional?.isEmpty == false ? additional : nil
            modelSelection.preferredComposeModel = compose
            scalarPreferences.modelSelection = modelSelection
            globalChanged = true
        }
        if let models = globalDefaults.discoverModelsByAgent {
            let next = models.mapValues { normalizeModelRaw($0) }
            if next != models {
                globalDefaults.discoverModelsByAgent = next
                globalChanged = true
            }
        }
        let roleOverrides = normalizedTieredRoleOverrides(globalDefaults.mcpAgentRoleOverrides)
        if roleOverrides != globalDefaults.mcpAgentRoleOverrides {
            globalDefaults.mcpAgentRoleOverrides = roleOverrides
            globalChanged = true
        }

        var changedWorkspaceIDs: [UUID] = []
        for workspaceID in agentModelsSettingsByWorkspaceID.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard var settings = agentModelsSettingsByWorkspaceID[workspaceID], var profile = settings.profile else { continue }
            let old = profile
            profile.planningModelRaw = normalized(profile.planningModelRaw)
            profile.additionalOracleModelRaws = profile.additionalOracleModelRaws.compactMap(normalized)
            profile.preferredComposeModelRaw = normalized(profile.preferredComposeModelRaw)
            if let models = profile.contextBuilderModelsByAgent {
                profile.contextBuilderModelsByAgent = models.mapValues { normalizeModelRaw($0) }
            }
            profile.mcpAgentRoleOverrides = normalizedTieredRoleOverrides(profile.mcpAgentRoleOverrides)
            guard profile != old else { continue }
            settings.profile = profile
            agentModelsSettingsByWorkspaceID[workspaceID] = settings
            changedWorkspaceIDs.append(workspaceID)
        }

        let legacyKey = "contextBuilderModel"
        if let raw = defaults.string(forKey: legacyKey) {
            let next = normalizeModelRaw(raw)
            if next != raw {
                defaults.set(next, forKey: legacyKey)
            }
        }

        guard globalChanged || !changedWorkspaceIDs.isEmpty else { return }
        notifySettingsDidChange()
        save()
        if globalChanged {
            postAgentModelsSettingsDidChange(scope: .global)
        }
        for workspaceID in changedWorkspaceIDs {
            postAgentModelsSettingsDidChange(scope: .workspace(workspaceID))
        }
    }

    package func setAgentModelsMCPAgentRoleOverrides(
        _ overrides: [String: String]?,
        scope: AgentModelsEditingScope
    ) {
        updateAgentModelsProfile(scope: scope) { profile in
            profile.mcpAgentRoleOverrides = overrides
        }
    }

    /// Atomic Context Builder pin write: persist the displayed agent+model choice and
    /// set/clear that agent's parameter bucket in one profile mutation.
    package func setAgentModelsContextBuilderModelParameter(
        _ selections: [ACPModelParameterSelection]?,
        agentRaw: String?,
        modelRaw: String,
        scope: AgentModelsEditingScope
    ) {
        // The write durably commits the displayed Context Builder agent+model alongside the pin,
        // so it must claim user ownership exactly as the existing Context Builder model setters
        // do. With `.preserveExistingOwnership` the global ownership flag stays false, automatic
        // recommendation application stays eligible, it moves the Context Builder model, and
        // profile coherence then drops the bucket — silently erasing the pin the user just set.
        // Skip a no-op. `.userInitiated` claims user ownership of the Context Builder defaults,
        // so writing it for a click that changes nothing would silently revoke automatic
        // recommendation eligibility.
        let current = agentModelsProfile(for: scope)
        let next = current.replacingContextBuilderModelParameter(
            selections,
            for: agentRaw,
            modelRaw: modelRaw
        )
        guard next != current else { return }
        updateAgentModelsProfile(scope: scope, contextBuilderWriteIntent: .userInitiated) { profile in
            profile = next
        }
    }

    /// Atomic role-pin write: persist the displayed model choice as the role override and
    /// set/clear the role's parameter bucket in one profile mutation, so the two never diverge.
    package func setAgentModelsRoleModelParameter(
        _ selections: [ACPModelParameterSelection]?,
        roleRawValue: String,
        displayedSelectionID: AgentModelSelectionID,
        scope: AgentModelsEditingScope
    ) {
        // Skip a no-op, matching the Context Builder setter. Now that clearing is scoped to the
        // displayed model, re-picking an already-checked "Default" on a recommendation-tracking
        // role produces an identical profile — writing and broadcasting it would be pure churn.
        let current = agentModelsProfile(for: scope)
        let next = current.replacingRoleModelParameter(
            selections,
            for: roleRawValue,
            displayedSelectionID: displayedSelectionID
        )
        guard next != current else { return }
        updateAgentModelsProfile(scope: scope) { profile in
            profile = next
        }
    }

    package func copyAgentModelsProfile(
        from source: AgentModelsEditingScope,
        to destination: AgentModelsEditingScope
    ) {
        let profile = agentModelsProfile(for: source)
        switch destination {
        case .global:
            setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .userInitiated)
        case let .workspace(workspaceID):
            let oldProfile = agentModelsSettingsByWorkspaceID[workspaceID]?.profile
            let normalized = normalizedAgentModelsProfile(profile)
            agentModelsSettingsByWorkspaceID[workspaceID] = WorkspaceAgentModelsSettings(
                inheritanceMode: .useWorkspaceOverrides,
                profile: normalized,
                agentRepromptEnabled: agentModelsSettingsByWorkspaceID[workspaceID]?.agentRepromptEnabled
            )
            recordAgentModelsProfileWriteDiagnostic(
                scope: .workspace,
                workspaceID: workspaceID,
                oldProfile: oldProfile,
                newProfile: normalized,
                attemptedProfile: profile
            )
            save()
            postAgentModelsSettingsDidChange(scope: .workspace(workspaceID))
        }
    }

    // MARK: - Scalar Preferences

    package func appearanceModeRaw() -> String {
        scalarPreferences.ui?.appearanceMode ?? Self.defaultAppearanceModeRaw
    }

    package func setAppearanceModeRaw(_ raw: String, commit: Bool = true) {
        updateUIScalar(commit: commit) { settings in
            settings.appearanceMode = raw
        }
    }

    package func useTransparency() -> Bool {
        scalarPreferences.ui?.useTransparency ?? true
    }

    package func setUseTransparency(_ enabled: Bool, commit: Bool = true) {
        updateUIScalar(commit: commit) { settings in
            settings.useTransparency = enabled
        }
    }

    package func collapseLatestFileChanges() -> Bool {
        scalarPreferences.ui?.collapseLatestFileChanges ?? false
    }

    package func setCollapseLatestFileChanges(_ enabled: Bool, commit: Bool = true) {
        updateUIScalar(commit: commit) { settings in
            settings.collapseLatestFileChanges = enabled
        }
    }

    package func showTooltips() -> Bool {
        observedScalarPreferences.showTooltips
    }

    package func setShowTooltips(_ enabled: Bool, commit: Bool = true) {
        updateUIScalar(commit: commit) { settings in
            settings.showTooltips = enabled
        }
    }

    package func showDatesInMessageTimestamps() -> Bool {
        observedScalarPreferences.showDates
    }

    package func fileMentionPickerStyleRaw() -> String? {
        observedScalarPreferences.fileMentionPickerStyleRaw
    }

    package func setShowDatesInMessageTimestamps(_ enabled: Bool, commit: Bool = true) {
        updateUIScalar(commit: commit) { settings in
            settings.showDatesInMessageTimestamps = enabled
        }
    }

    package var shownOptionalToolbarButtons: Set<OptionalToolbarButton> {
        observedScalarPreferences.toolbarButtons
    }

    private static func shownOptionalToolbarButtons(in preferences: GlobalScalarPreferences) -> Set<OptionalToolbarButton> {
        Set(OptionalToolbarButton.allCases.filter { button in
            preferences.ui?[keyPath: button.preference] ?? true
        })
    }

    package func setOptionalToolbarButton(_ button: OptionalToolbarButton, shown: Bool) {
        guard shownOptionalToolbarButtons.contains(button) != shown else { return }
        updateUIScalar(commit: true) { $0[keyPath: button.preference] = shown }
    }

    package func experimentalAttributedTextEditor() -> Bool {
        scalarPreferences.ui?.experimentalAttributedTextEditor ?? false
    }

    /// Opt-in presentation experiment. Missing preferences always leave Lookout disabled.
    package func experimentalCommandCenter() -> Bool {
        observedScalarPreferences.commandCenterEnabled
    }

    package func setExperimentalCommandCenter(_ enabled: Bool, commit: Bool = true) {
        updateUIScalar(commit: commit) { settings in
            settings.experimentalCommandCenter = enabled
        }
    }

    package func setExperimentalAttributedTextEditor(_ enabled: Bool, commit: Bool = true) {
        updateUIScalar(commit: commit) { settings in
            settings.experimentalAttributedTextEditor = enabled
        }
    }

    package func enableKeyboardShortcuts() -> Bool {
        scalarPreferences.ui?.enableKeyboardShortcuts ?? true
    }

    package func setEnableKeyboardShortcuts(_ enabled: Bool, commit: Bool = true) {
        updateUIScalar(commit: commit) { settings in
            settings.enableKeyboardShortcuts = enabled
        }
    }

    // MARK: - History

    package func contextBuilderBehaviorSettings() -> ContextBuilderBehaviorSettings {
        let settings = observedScalarPreferences.contextBuilder
        return ContextBuilderBehaviorSettings(
            contextTokenBudget: settings?.contextTokenBudget ?? ContextBuilderDefaults.contextTokenBudget,
            analysisTokenBudget: ContextBuilderDefaults.normalizedAnalysisTokenBudget(
                settings?.analysisTokenBudget ?? ContextBuilderDefaults.analysisTokenBudget
            ),
            enhancementMode: settings?.enhancementMode.flatMap(PromptEnhancementMode.init(rawValue:))
                ?? ContextBuilderDefaults.enhancementMode,
            questionTimeoutSeconds: settings?.questionTimeoutSeconds ?? ContextBuilderDefaults.questionTimeoutSeconds,
            allowUIClarifyingQuestions: settings?.allowUIClarifyingQuestions
                ?? ContextBuilderDefaults.allowUIClarifyingQuestions,
            allowMCPClarifyingQuestions: settings?.allowMCPClarifyingQuestions
                ?? ContextBuilderDefaults.allowMCPClarifyingQuestions,
            followUpAnalysisEnabled: settings?.followUpAnalysisEnabled
                ?? ContextBuilderDefaults.followUpAnalysisEnabled
        )
    }

    package func setContextBuilderBehaviorSettings(
        _ settings: ContextBuilderBehaviorSettings,
        commit: Bool = true
    ) {
        let persisted = GlobalScalarPreferences.ContextBuilderSettings(
            contextTokenBudget: settings.contextTokenBudget,
            analysisTokenBudget: ContextBuilderDefaults.normalizedAnalysisTokenBudget(settings.analysisTokenBudget),
            enhancementMode: settings.enhancementMode.rawValue,
            questionTimeoutSeconds: settings.questionTimeoutSeconds,
            allowUIClarifyingQuestions: settings.allowUIClarifyingQuestions,
            allowMCPClarifyingQuestions: settings.allowMCPClarifyingQuestions,
            followUpAnalysisEnabled: settings.followUpAnalysisEnabled
        )
        guard scalarPreferences.contextBuilder != persisted else { return }
        updateScalarPreferences(commit: commit) { preferences in
            preferences.contextBuilder = persisted
        }
    }

    package func promptSectionsOrderRaw() -> String {
        scalarPreferences.promptPackaging?.promptSectionsOrder ?? ""
    }

    package func setPromptSectionsOrderRaw(_ raw: String, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.promptSectionsOrder = raw
        }
    }

    package func duplicateUserInstructionsAtTop() -> Bool {
        scalarPreferences.promptPackaging?.duplicateUserInstructionsAtTop ?? false
    }

    package func setDuplicateUserInstructionsAtTop(_ enabled: Bool, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.duplicateUserInstructionsAtTop = enabled
        }
    }

    package func filePathDisplayOptionRaw() -> String {
        scalarPreferences.promptPackaging?.filePathDisplayOption ?? Self.defaultFilePathDisplayOptionRaw
    }

    package func setFilePathDisplayOptionRaw(_ raw: String, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.filePathDisplayOption = raw
        }
    }

    package func selectedFilesSortMethodRaw() -> String {
        scalarPreferences.promptPackaging?.selectedFilesSortMethod ?? Self.defaultSelectedFilesSortMethodRaw
    }

    package func setSelectedFilesSortMethodRaw(_ raw: String, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.selectedFilesSortMethod = raw
        }
    }

    package func fileEditFormatRaw() -> String {
        scalarPreferences.promptPackaging?.fileEditFormat ?? Self.defaultFileEditFormatRaw
    }

    package func setFileEditFormatRaw(_ raw: String, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.fileEditFormat = raw
        }
    }

    package func includeDatetimeInUserInstructions() -> Bool {
        scalarPreferences.promptPackaging?.includeDatetimeInUserInstructions ?? false
    }

    package func setIncludeDatetimeInUserInstructions(_ enabled: Bool, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.includeDatetimeInUserInstructions = enabled
        }
    }

    package func customPlanningPrompt() -> String {
        scalarPreferences.promptPackaging?.customPlanningPrompt ?? ""
    }

    package func setCustomPlanningPrompt(_ prompt: String, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.customPlanningPrompt = prompt
        }
    }

    package func modelTemperature() -> Double {
        scalarPreferences.promptPackaging?.modelTemperature ?? 0.0
    }

    package func setModelTemperature(_ temperature: Double, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.modelTemperature = temperature
        }
    }

    package func shouldSetModelTemperature() -> Bool {
        scalarPreferences.promptPackaging?.setModelTemperature ?? true
    }

    package func setShouldSetModelTemperature(_ enabled: Bool, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.setModelTemperature = enabled
        }
    }

    package func complexEditStrategyRaw() -> String {
        scalarPreferences.promptPackaging?.complexEditStrategy ?? Self.defaultComplexEditStrategyRaw
    }

    package func setComplexEditStrategyRaw(_ raw: String, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.complexEditStrategy = raw
        }
    }

    package func preferredComposeModelRaw() -> String? {
        scalarPreferences.modelSelection?.preferredComposeModel
    }

    package func setPreferredComposeModelRaw(
        _ raw: String?,
        commit: Bool = true,
        reason: String? = nil,
        honorSync: Bool = false,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        function: StaticString = #function
    ) {
        let oldAgentModelsProfile = globalAgentModelsProfile()
        let oldPreferred = scalarPreferences.modelSelection?.preferredComposeModel
        let oldPlanning = scalarPreferences.modelSelection?.planningModel
        let wasSynchronized = resolvedSyncChatModelWithOracleFromCurrentPreferences()
        let hasModel = Self.trimmedNonEmptyModelRaw(raw) != nil
        let shouldMirror = honorSync && wasSynchronized && hasModel
        updateModelSelectionScalar(commit: commit) { settings in
            settings.preferredComposeModel = raw
            if shouldMirror {
                settings.planningModel = raw
            }
            if settings.syncChatModelWithOracle == true,
               !Self.isValidSynchronizedModelTuple(
                   planning: settings.planningModel,
                   compose: settings.preferredComposeModel
               )
            {
                settings.syncChatModelWithOracle = false
            }
        }
        recordSettingsWriteDiagnostic(
            key: "preferredComposeModelRaw",
            oldValue: oldPreferred,
            newValue: raw,
            commit: commit,
            reason: reason,
            fileID: fileID,
            line: line,
            function: function
        )
        if shouldMirror, oldPlanning != raw {
            recordSettingsWriteDiagnostic(
                key: "planningModelRaw",
                oldValue: oldPlanning,
                newValue: raw,
                commit: commit,
                reason: syncSiblingReason(from: reason),
                fileID: fileID,
                line: line,
                function: function
            )
        }
        if globalAgentModelsProfile() != oldAgentModelsProfile {
            postAgentModelsSettingsDidChange(scope: .global)
        }
    }

    package func planningModelRaw() -> String? {
        scalarPreferences.modelSelection?.planningModel
    }

    package func setPlanningModelRaw(
        _ raw: String?,
        commit: Bool = true,
        reason: String? = nil,
        honorSync: Bool = false,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        function: StaticString = #function
    ) {
        let oldAgentModelsProfile = globalAgentModelsProfile()
        let oldPlanning = scalarPreferences.modelSelection?.planningModel
        let oldPreferred = scalarPreferences.modelSelection?.preferredComposeModel
        let wasSynchronized = resolvedSyncChatModelWithOracleFromCurrentPreferences()
        let hasModel = Self.trimmedNonEmptyModelRaw(raw) != nil
        let shouldMirror = honorSync && wasSynchronized && hasModel
        updateModelSelectionScalar(commit: commit) { settings in
            settings.planningModel = raw
            if shouldMirror {
                settings.preferredComposeModel = raw
            }
            if settings.syncChatModelWithOracle == true,
               !Self.isValidSynchronizedModelTuple(
                   planning: settings.planningModel,
                   compose: settings.preferredComposeModel
               )
            {
                settings.syncChatModelWithOracle = false
            }
        }
        recordSettingsWriteDiagnostic(
            key: "planningModelRaw",
            oldValue: oldPlanning,
            newValue: raw,
            commit: commit,
            reason: reason,
            fileID: fileID,
            line: line,
            function: function
        )
        if shouldMirror, oldPreferred != raw {
            recordSettingsWriteDiagnostic(
                key: "preferredComposeModelRaw",
                oldValue: oldPreferred,
                newValue: raw,
                commit: commit,
                reason: syncSiblingReason(from: reason),
                fileID: fileID,
                line: line,
                function: function
            )
        }
        if globalAgentModelsProfile() != oldAgentModelsProfile {
            postAgentModelsSettingsDidChange(scope: .global)
        }
    }

    package func additionalOracleModelRaws() -> [String] {
        scalarPreferences.modelSelection?.additionalOracleModels ?? []
    }

    package func setAdditionalOracleModelRaws(_ raws: [String], commit: Bool = true) throws {
        let normalized = try OracleRosterContract.normalizedAdditionalModelIDs(raws)
        guard normalized != additionalOracleModelRaws() else { return }
        updateModelSelectionScalar(commit: commit) { settings in
            settings.additionalOracleModels = normalized.isEmpty ? nil : normalized
        }
        postAgentModelsSettingsDidChange(scope: .global)
    }

    package func syncChatModelWithOracle() -> Bool {
        resolvedSyncChatModelWithOracleFromCurrentPreferences()
    }

    package func setSyncChatModelWithOracle(
        _ enabled: Bool,
        commit: Bool = true,
        reason: String? = nil,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        function: StaticString = #function
    ) {
        let oldAgentModelsProfile = globalAgentModelsProfile()
        let oldStoredValue = scalarPreferences.modelSelection?.syncChatModelWithOracle.map(String.init)
        let oldPreferred = scalarPreferences.modelSelection?.preferredComposeModel
        let planning = scalarPreferences.modelSelection?.planningModel
        let canEnable = enabled && Self.trimmedNonEmptyModelRaw(planning) != nil
        let shouldSnap = canEnable && planning != oldPreferred
        updateModelSelectionScalar(commit: commit) { settings in
            settings.syncChatModelWithOracle = canEnable
            if shouldSnap {
                settings.preferredComposeModel = planning
            }
        }
        recordSettingsWriteDiagnostic(
            key: "syncChatModelWithOracle",
            oldValue: oldStoredValue,
            newValue: String(canEnable),
            commit: commit,
            reason: reason,
            fileID: fileID,
            line: line,
            function: function
        )
        if shouldSnap {
            recordSettingsWriteDiagnostic(
                key: "preferredComposeModelRaw",
                oldValue: oldPreferred,
                newValue: planning,
                commit: commit,
                reason: syncSnapReason(from: reason),
                fileID: fileID,
                line: line,
                function: function
            )
        }
        if globalAgentModelsProfile() != oldAgentModelsProfile {
            postAgentModelsSettingsDidChange(scope: .global)
        }
    }

    package func mcpStrictConnectionApproval() -> Bool {
        scalarPreferences.mcp?.strictConnectionApproval ?? false
    }

    package func setMCPStrictConnectionApproval(_ enabled: Bool, commit: Bool = true) {
        updateMCPScalar(commit: commit) { settings in
            settings.strictConnectionApproval = enabled
        }
    }

    package func mcpAutoStart() -> Bool {
        scalarPreferences.mcp?.autoStart ?? false
    }

    package func setMCPAutoStart(_ enabled: Bool, commit: Bool = true) {
        updateMCPScalar(commit: commit) { settings in
            settings.autoStart = enabled
        }
    }

    package func mcpShowModelPresets() -> Bool {
        scalarPreferences.mcp?.showModelPresets ?? false
    }

    package func setMCPShowModelPresets(_ enabled: Bool, commit: Bool = true) {
        updateMCPScalar(commit: commit) { settings in
            settings.showModelPresets = enabled
        }
    }

    package func mcpTemporarilyDisablePresets() -> Bool {
        scalarPreferences.mcp?.temporarilyDisablePresets ?? false
    }

    package func setMCPTemporarilyDisablePresets(_ enabled: Bool, commit: Bool = true) {
        updateMCPScalar(commit: commit) { settings in
            settings.temporarilyDisablePresets = enabled
        }
    }

    package func respectGitignore() -> Bool {
        scalarPreferences.fileSystem?.respectGitignore ?? true
    }

    package func setRespectGitignore(_ enabled: Bool, commit: Bool = true) {
        updateFileSystemScalar(commit: commit) { settings in
            settings.respectGitignore = enabled
        }
    }

    package func respectRepoIgnore() -> Bool {
        scalarPreferences.fileSystem?.respectRepoIgnore ?? true
    }

    package func setRespectRepoIgnore(_ enabled: Bool, commit: Bool = true) {
        updateFileSystemScalar(commit: commit) { settings in
            settings.respectRepoIgnore = enabled
        }
    }

    package func respectCursorignore() -> Bool {
        scalarPreferences.fileSystem?.respectCursorignore ?? true
    }

    package func setRespectCursorignore(_ enabled: Bool, commit: Bool = true) {
        updateFileSystemScalar(commit: commit) { settings in
            settings.respectCursorignore = enabled
        }
    }

    package func globalIgnoreDefaults() -> String {
        if let stored = scalarPreferences.fileSystem?.globalIgnoreDefaults {
            return stored
        }
        return IgnoreSettingsDefaults.canonicalGlobalIgnoreDefaults
    }

    package func setGlobalIgnoreDefaults(_ content: String, commit: Bool = true) {
        updateFileSystemScalar(commit: commit) { settings in
            settings.globalIgnoreDefaults = content
        }
    }

    package func enableHierarchicalIgnores() -> Bool {
        scalarPreferences.fileSystem?.enableHierarchicalIgnores ?? true
    }

    package func setEnableHierarchicalIgnores(_ enabled: Bool, commit: Bool = true) {
        updateFileSystemScalar(commit: commit) { settings in
            settings.enableHierarchicalIgnores = enabled
        }
    }

    package func skipSymlinks() -> Bool {
        scalarPreferences.fileSystem?.skipSymlinks ?? true
    }

    package func setSkipSymlinks(_ enabled: Bool, commit: Bool = true) {
        updateFileSystemScalar(commit: commit) { settings in
            settings.skipSymlinks = enabled
        }
    }

    package func showEmptyFolders() -> Bool {
        scalarPreferences.fileSystem?.showEmptyFolders ?? false
    }

    package func fileSystemSettingsSnapshot() -> FileSystemSettingsSnapshot {
        let settings = scalarPreferences.fileSystem
        return FileSystemSettingsSnapshot(
            respectRepoIgnore: settings?.respectRepoIgnore ?? true,
            respectCursorignore: settings?.respectCursorignore ?? true,
            globalIgnoreDefaults: settings?.globalIgnoreDefaults ?? IgnoreSettingsDefaults.canonicalGlobalIgnoreDefaults,
            enableHierarchicalIgnores: settings?.enableHierarchicalIgnores ?? true,
            skipSymlinks: settings?.skipSymlinks ?? true,
            showEmptyFolders: settings?.showEmptyFolders ?? false
        )
    }

    package func setShowEmptyFolders(_ enabled: Bool, commit: Bool = true) {
        updateFileSystemScalar(commit: commit) { settings in
            settings.showEmptyFolders = enabled
        }
    }

    package func showBuiltInWorkflowCleanupGuidance() -> Bool {
        scalarPreferences.agentMode?.showBuiltInWorkflowCleanupGuidance ?? true
    }

    package func setShowBuiltInWorkflowCleanupGuidance(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { settings in
            settings.showBuiltInWorkflowCleanupGuidance = enabled
        }
    }

    /// Independent of Model Router. Missing settings retain the manual-effort path.
    package func routingSettingsSnapshot() -> RoutingSettingsSnapshot {
        .init(
            routerEnabled: scalarPreferences.modelRouter?.enabled == true,
            selectedBackendRawValue: scalarPreferences.modelRouter?.selectedBackendRawValue,
            autoEffortEnabled: autoEffortEnabled(),
            routerRevision: modelRouterSettingsRevision,
            autoEffortBackendRawValue: scalarPreferences.agentMode?.autoEffortBackendRawValue,
            autoEffortRevision: autoEffortSettingsRevision,
            autoWorkflowEnabled: autoWorkflowEnabled(),
            autoWorkflowRevision: autoWorkflowSettingsRevision
        )
    }

    package func routingSettingsUpdates() -> AsyncStream<RoutingSettingsSnapshot> {
        let id = UUID()
        return AsyncStream { continuation in
            routerDemandObservers[id] = continuation
            continuation.yield(routingSettingsSnapshot())
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.routerDemandObservers.removeValue(forKey: id) }
            }
        }
    }

    private func publishRouterDemand() {
        let snapshot = routingSettingsSnapshot()
        for continuation in routerDemandObservers.values {
            continuation.yield(snapshot)
        }
    }

    package func setAutoEffortBackendRaw(_ raw: String, commit: Bool = true) {
        guard scalarPreferences.agentMode?.autoEffortBackendRawValue != raw else { return }
        updateAgentModeScalar(commit: false) { $0.autoEffortBackendRawValue = raw }
        autoEffortSettingsRevision &+= 1
        publishRouterDemand()
        if commit { save() }
    }

    package func autoWorkflowEnabled() -> Bool {
        observedScalarPreferences.autoWorkflowEnabled
    }

    package func setAutoWorkflowEnabled(_ enabled: Bool, commit: Bool = true) {
        guard autoWorkflowEnabled() != enabled else { return }
        updateAgentModeScalar(commit: false) { $0.autoWorkflowEnabled = enabled ? true : nil }
        autoWorkflowSettingsRevision &+= 1
        publishRouterDemand()
        if commit { save() }
    }

    package func autoEffortEnabled() -> Bool {
        scalarPreferences.agentMode?.autoEffortEnabled == true
    }

    package func setAutoEffortEnabled(_ enabled: Bool, commit: Bool = true) {
        guard autoEffortEnabled() != enabled else { return }
        updateAgentModeScalar(commit: false) { settings in
            // Clearing returns to the baseline scalar shape for older CE builds.
            settings.autoEffortEnabled = enabled ? true : nil
        }
        autoEffortSettingsRevision &+= 1
        publishRouterDemand()
        if commit { save() }
    }

    package func setCodexMemoriesEnabled(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { settings in
            settings.codexMemoriesEnabled = enabled
        }
    }

    package func setCodexAppsEnabled(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { settings in
            settings.codexAppsEnabled = enabled
        }
    }

    package func setCodexPluginsEnabled(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { settings in
            settings.codexPluginsEnabled = enabled
        }
    }

    package func setCodexMCPElicitationEnabled(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { settings in
            settings.codexMCPElicitationEnabled = enabled
        }
    }

    package func setCodexToolSuggestionsEnabled(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { settings in
            settings.codexToolSuggestionsEnabled = enabled
        }
    }

    package func codexUsageQuotaEnabled() -> Bool {
        scalarPreferences.agentMode?.codexUsageQuotaEnabled ?? false
    }

    package func setCodexUsageQuotaEnabled(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { $0.codexUsageQuotaEnabled = enabled }
    }

    package func antigravityUsageQuotaEnabled() -> Bool {
        scalarPreferences.agentMode?.antigravityUsageQuotaEnabled ?? false
    }

    package func antigravityUsageAutomaticRefresh() -> Bool {
        antigravityUsageQuotaEnabled() && scalarPreferences.agentMode?.antigravityUsageAutomaticRefresh == true
    }

    package func setAntigravityUsageQuotaEnabled(_ enabled: Bool, automaticRefresh: Bool = false) {
        updateAgentModeScalar(commit: true) {
            $0.antigravityUsageQuotaEnabled = enabled
            $0.antigravityUsageAutomaticRefresh = enabled && automaticRefresh ? true : nil
        }
    }

    /// UI-only, separately disclosed opt-in for budgeted background Antigravity usage refreshes.
    package func antigravityBalancingRefreshEnabled() -> Bool {
        scalarPreferences.agentMode?.antigravityBalancingRefreshEnabled ?? false
    }

    package func setAntigravityBalancingRefreshEnabled(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { $0.antigravityBalancingRefreshEnabled = enabled ? true : nil }
    }

    package func claudeUsageQuotaEnabled() -> Bool {
        scalarPreferences.agentMode?.claudeUsageQuotaEnabled ?? false
    }

    package func setClaudeUsageQuotaEnabled(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { $0.claudeUsageQuotaEnabled = enabled }
    }

    /// Master presentation switch. An explicit choice wins; otherwise users who opted into
    /// either legacy per-provider surface keep seeing usage. This is a pure read: it neither
    /// persists the derived value nor authorizes any acquisition source.
    package func usageLimitsDisplayEnabled() -> Bool {
        Self.resolvedUsageLimitsDisplayEnabled(scalarPreferences.agentMode)
    }

    package nonisolated static func resolvedUsageLimitsDisplayEnabled(
        _ settings: GlobalScalarPreferences.AgentModeSettings?
    ) -> Bool {
        if let explicit = settings?.usageLimitsDisplayEnabled { return explicit }
        return settings?.codexUsageQuotaEnabled == true || settings?.claudeUsageQuotaEnabled == true
    }

    package func setUsageLimitsDisplayEnabled(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { $0.usageLimitsDisplayEnabled = enabled }
    }

    /// UI-only consent record. Deliberately has no MCP writer.
    package func claudeCLIUsageGrant() -> ClaudeCLIUsageGrant? {
        scalarPreferences.agentMode?.claudeCLIUsageGrant
    }

    package func setClaudeCLIUsageGrant(_ grant: ClaudeCLIUsageGrant?, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { $0.claudeCLIUsageGrant = grant }
    }

    /// The Claude usage display the user already set up: usage display on, and a ready CLI
    /// usage grant for this credential profile. This is the consent that lets passive run
    /// telemetry refresh the *displayed* Claude usage.
    package func claudeUsageDisplayConsented(profileID: String) -> Bool {
        guard usageLimitsDisplayEnabled(), let grant = claudeCLIUsageGrant() else { return false }
        return grant.isReady && grant.applies(toProfileID: profileID)
    }

    /// Whether first-party Claude runs record their own SDK `rate_limit_event` stream output.
    ///
    /// Either the diagnostics toggle (`claudeUsageQuotaEnabled`, unchanged meaning) or the
    /// connected Claude usage display is sufficient. The events are part of the run's own
    /// output: recording them starts no read, process, or request and touches no credential,
    /// so the display connection the user already granted covers showing them. They remain
    /// display-only; routing and balancing never consume SDK telemetry.
    package func claudeRunTelemetryRecordingEnabled(profileID: String) -> Bool {
        claudeUsageQuotaEnabled() || claudeUsageDisplayConsented(profileID: profileID)
    }

    /// UI-only, separately disclosed background acquisition consent. Not routing policy.
    package func setClaudeBalancingRefreshGrant(_ grant: ClaudeCLIUsageGrant?, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { $0.claudeBalancingRefreshGrant = grant }
    }

    package func claudeAccountUsageGrant() -> ClaudeAccountUsageGrant? {
        scalarPreferences.agentMode?.claudeAccountUsageGrant
    }

    package func setClaudeAccountUsageGrant(_ grant: ClaudeAccountUsageGrant?, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { $0.claudeAccountUsageGrant = grant }
    }

    package func globalCodexHookApprovalStrictModeEnabled() -> Bool {
        scalarPreferences.agentMode?.codexHookApprovalStrictModeEnabled ?? false
    }

    package func codexHookApprovalStrictModeWorkspaceOverride(workspaceID: UUID) -> Bool? {
        scalarPreferences.agentMode?.codexHookApprovalStrictModeWorkspaceOverrides?[workspaceID.uuidString]
    }

    package func codexHookApprovalStrictModeEnabled(workspaceID: UUID?) -> Bool {
        if let workspaceID,
           let workspaceOverride = codexHookApprovalStrictModeWorkspaceOverride(workspaceID: workspaceID)
        {
            return workspaceOverride
        }
        return globalCodexHookApprovalStrictModeEnabled()
    }

    package func setGlobalCodexHookApprovalStrictModeEnabled(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { settings in
            settings.codexHookApprovalStrictModeEnabled = enabled
        }
    }

    package func setCodexHookApprovalStrictModeOverride(
        _ override: Bool?,
        for workspaceID: UUID,
        commit: Bool = true
    ) {
        updateAgentModeScalar(commit: commit) { settings in
            var overrides = settings.codexHookApprovalStrictModeWorkspaceOverrides ?? [:]
            overrides[workspaceID.uuidString] = override
            settings.codexHookApprovalStrictModeWorkspaceOverrides = overrides.isEmpty ? nil : overrides
        }
    }

    package func providerEnvironmentWithheldNames() -> [String] {
        scalarPreferences.agentMode?.providerEnvironmentWithheldNames ?? []
    }

    package func providerEnvironmentPassthroughNames(for provider: String) -> [String] {
        scalarPreferences.agentMode?.providerEnvironmentPassthroughNames?[provider] ?? []
    }

    @discardableResult
    package func setProviderEnvironmentWithheldNames(_ names: [String], commit: Bool = true) -> Bool {
        guard let normalized = ProviderEnvironmentNames.normalized(names) else { return false }
        updateAgentModeScalar(commit: commit) {
            $0.providerEnvironmentWithheldNames = normalized.isEmpty ? nil : normalized
        }
        return true
    }

    @discardableResult
    package func setProviderEnvironmentPassthroughNames(_ names: [String], for provider: String, commit: Bool = true) -> Bool {
        guard !provider.isEmpty, let normalized = ProviderEnvironmentNames.normalized(names) else { return false }
        updateAgentModeScalar(commit: commit) {
            var providers = $0.providerEnvironmentPassthroughNames ?? [:]
            providers[provider] = normalized.isEmpty ? nil : normalized
            $0.providerEnvironmentPassthroughNames = providers.isEmpty ? nil : providers
        }
        return true
    }

    /// One in-memory mutation and one raw-preserving write for the UI's paired controls.
    @discardableResult
    package func setProviderEnvironmentFiltering(withheldNames: [String], passthroughNames: [String], for provider: String) -> Bool {
        guard !provider.isEmpty,
              let withheld = ProviderEnvironmentNames.normalized(withheldNames),
              let passthrough = ProviderEnvironmentNames.normalized(passthroughNames)
        else { return false }
        updateAgentModeScalar(commit: false) {
            $0.providerEnvironmentWithheldNames = withheld.isEmpty ? nil : withheld
            var providers = $0.providerEnvironmentPassthroughNames ?? [:]
            providers[provider] = passthrough.isEmpty ? nil : passthrough
            $0.providerEnvironmentPassthroughNames = providers.isEmpty ? nil : providers
        }
        return save()
    }

    package func providerEnvironmentRemovedNames(for provider: String) -> Set<String> {
        Set(providerEnvironmentWithheldNames()).subtracting(providerEnvironmentPassthroughNames(for: provider))
    }

    package func subagentDefaultWaitSeconds() -> Int {
        MCPTimeoutPolicy.resolvedSubagentDefaultWaitSeconds(
            scalarPreferences.agentMode?.subagentDefaultWaitSeconds
        )
    }

    @discardableResult
    package func setSubagentDefaultWaitSeconds(_ seconds: Int, commit: Bool = true) -> Bool {
        guard MCPTimeoutPolicy.isSupportedSubagentDefaultWaitSeconds(seconds) else {
            return false
        }

        let proposedValue = seconds == Int(MCPTimeoutPolicy.agentLifecycleDefaultWaitSeconds) ? nil : seconds
        guard scalarPreferences.agentMode?.subagentDefaultWaitSeconds != proposedValue else {
            return true
        }

        updateAgentModeScalar(commit: commit) { settings in
            settings.subagentDefaultWaitSeconds = proposedValue
        }
        return true
    }

    package func allowsSelfWakeConfiguration() -> Bool {
        scalarPreferences.agentMode?.allowsSelfWakeConfiguration ?? false
    }

    package func setAllowsSelfWakeConfiguration(_ allowed: Bool) {
        guard allowsSelfWakeConfiguration() != allowed else { return }
        updateAgentModeScalar(commit: true) { $0.allowsSelfWakeConfiguration = allowed }
    }

    package func automaticWakesPaused() -> Bool {
        observedScalarPreferences.automaticWakesPaused
    }

    package func setAutomaticWakesPaused(_ paused: Bool, commit: Bool = true) {
        guard automaticWakesPaused() != paused else { return }
        updateAgentModeScalar(commit: commit) { $0.automaticWakesPaused = paused }
    }

    private static func normalizedClaudeWakeCompactionThresholdPercent(_ raw: Int?) -> Int {
        let percent = raw ?? 80
        return percent == 0 || (70 ... 90).contains(percent) ? percent : 80
    }

    /// Zero disables proactive compaction. Invalid persisted values fall back to the default.
    package func claudeWakeCompactionThresholdPercent() -> Int {
        observedScalarPreferences.claudeWakeCompactionThresholdPercent
    }

    package func setClaudeWakeCompactionThresholdPercent(_ percent: Int) {
        guard percent == 0 || (70 ... 90).contains(percent) else { return }
        updateAgentModeScalar(commit: true) { $0.claudeWakeCompactionThresholdPercent = percent }
    }

    private static func normalizedAgentFollowUpBehavior(_ raw: String?) -> AgentFollowUpBehavior {
        raw.flatMap(AgentFollowUpBehavior.init(rawValue:)) ?? .steer
    }

    package func agentFollowUpBehavior() -> AgentFollowUpBehavior {
        observedScalarPreferences.agentFollowUpBehavior
    }

    package func setAgentFollowUpBehavior(_ behavior: AgentFollowUpBehavior, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { $0.agentFollowUpBehavior = behavior.rawValue }
    }

    package func agentSessionHandoffInstructions() -> String {
        scalarPreferences.agentMode?.agentSessionHandoffInstructions ?? ""
    }

    // MARK: - Model Router

    package func setModelRouterEnabled(_ enabled: Bool, commit: Bool = true) {
        updateModelRouterScalar(commit: commit) { $0.enabled = enabled }
    }

    @discardableResult
    package func setModelRouterCustomInstructions(_ instructions: String, commit: Bool = true) -> Bool {
        let normalized = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.count <= 1000, normalized.utf8.count <= 4096 else { return false }
        updateModelRouterScalar(commit: commit) { settings in
            settings.customInstructions = normalized.isEmpty ? nil : normalized
        }
        return true
    }

    #if DEBUG
        package func claudeRawEventLoggingEnabled() -> Bool {
            defaults.bool(forKey: "claudeRawEventLoggingEnabled")
        }

        package func setClaudeRawEventLoggingEnabled(_ enabled: Bool) {
            defaults.set(enabled, forKey: "claudeRawEventLoggingEnabled")
        }

        package func claudeRawEventLogFilePath() -> String {
            defaults.string(forKey: "claudeRawEventLogFilePath") ?? ""
        }

        package func setClaudeRawEventLogFilePath(_ path: String) {
            if path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                defaults.removeObject(forKey: "claudeRawEventLogFilePath")
            } else {
                defaults.set(path, forKey: "claudeRawEventLogFilePath")
            }
        }

        package func agentModePerfDiagnosticsEnabled() -> Bool {
            defaults.bool(forKey: "enableAgentModePerfDiagnostics")
        }

        package func setAgentModePerfDiagnosticsEnabled(_ enabled: Bool) {
            defaults.set(enabled, forKey: "enableAgentModePerfDiagnostics")
        }

        package func agentModePerfDiagnosticsOSLogEnabled() -> Bool {
            defaults.bool(forKey: "emitAgentModePerfDiagnosticsToOSLog")
        }

        package func setAgentModePerfDiagnosticsOSLogEnabled(_ enabled: Bool) {
            defaults.set(enabled, forKey: "emitAgentModePerfDiagnosticsToOSLog")
        }

    #endif

    package func restrictMCPAgentDiscoveryToRoleLabels() -> Bool {
        scalarPreferences.agentMode?.restrictMCPAgentDiscoveryToRoleLabels ?? false
    }

    package func modelDiffOverrides() -> [String: Bool] {
        scalarPreferences.modelOverrides?.diffOverrides ?? [:]
    }

    package func modelStreamOverrides() -> [String: Bool] {
        scalarPreferences.modelOverrides?.streamOverrides ?? [:]
    }

    package func setModelStreamOverrides(_ overrides: [String: Bool], commit: Bool = true) {
        updateModelOverridesScalar(commit: commit) { settings in
            settings.streamOverrides = overrides
        }
    }

    package func modelTemperatureOverrides() -> [String: Double] {
        scalarPreferences.modelOverrides?.temperatureOverrides ?? [:]
    }

    package func setModelTemperatureOverrides(_ overrides: [String: Double], commit: Bool = true) {
        updateModelOverridesScalar(commit: commit) { settings in
            settings.temperatureOverrides = overrides
        }
    }

    package func telemetryEnabled() -> Bool {
        trackExternalDefaultsAccess()
        if let mirrored = defaults.object(forKey: Self.telemetryEnabledDefaultsKey) as? Bool {
            return mirrored
        }
        return scalarPreferences.telemetry?.enabled ?? Self.defaultTelemetryEnabled
    }

    package func setTelemetryPreference(_ enabled: Bool, commit: Bool) {
        withCoalescedChangeNotification {
            setTelemetryMirror(enabled)
            updateTelemetryScalar(commit: commit) { $0.enabled = enabled }
        }
    }

    package func telemetryAppHangReportsEnabled() -> Bool {
        scalarPreferences.telemetry?.appHangReportsEnabled ?? false
    }

    package func telemetryPerformanceTracingEnabled() -> Bool {
        scalarPreferences.telemetry?.performanceTracingEnabled ?? false
    }

    package func modelResponsesOverrides() -> [String: Bool] {
        scalarPreferences.modelOverrides?.responsesOverrides ?? [:]
    }

    package func setModelResponsesOverrides(_ overrides: [String: Bool], commit: Bool = true) {
        updateModelOverridesScalar(commit: commit) { settings in
            settings.responsesOverrides = overrides
        }
    }

    package func updateModelOverrides(
        _ mutation: (inout GlobalScalarPreferences.ModelOverrideSettingsData) -> Void,
        commit: Bool = true
    ) {
        updateModelOverridesScalar(commit: commit, mutation)
    }

    // MARK: - Notifications

    package func updateNotificationSettings(
        commit: Bool = true,
        _ mutation: (inout GlobalScalarPreferences.NotificationSettings) -> Void
    ) {
        let before = scalarPreferences.notifications
        updateScalarPreferences(commit: commit) { preferences in
            var settings = preferences.notifications ?? GlobalScalarPreferences.NotificationSettings()
            mutation(&settings)
            preferences.notifications = settings
        }
        if before != scalarPreferences.notifications {
            emit(.notificationPreferencesChanged)
        }
    }

    package func updateUIScalar(
        commit: Bool,
        _ mutation: (inout GlobalScalarPreferences.UISettings) -> Void
    ) {
        updateScalarPreferences(commit: commit) { preferences in
            var settings = preferences.ui ?? GlobalScalarPreferences.UISettings()
            mutation(&settings)
            preferences.ui = settings
        }
    }

    private func updatePromptPackagingScalar(
        commit: Bool,
        _ mutation: (inout GlobalScalarPreferences.PromptPackagingSettings) -> Void
    ) {
        updateScalarPreferences(commit: commit) { preferences in
            var settings = preferences.promptPackaging ?? GlobalScalarPreferences.PromptPackagingSettings()
            mutation(&settings)
            preferences.promptPackaging = settings
        }
    }

    private func updateModelSelectionScalar(
        commit: Bool,
        _ mutation: (inout GlobalScalarPreferences.ModelSelectionSettings) -> Void
    ) {
        updateScalarPreferences(commit: commit) { preferences in
            var settings = preferences.modelSelection ?? GlobalScalarPreferences.ModelSelectionSettings()
            mutation(&settings)
            preferences.modelSelection = settings
        }
    }

    private func updateMCPScalar(
        commit: Bool,
        _ mutation: (inout GlobalScalarPreferences.MCPSettings) -> Void
    ) {
        updateScalarPreferences(commit: commit) { preferences in
            var settings = preferences.mcp ?? GlobalScalarPreferences.MCPSettings()
            mutation(&settings)
            preferences.mcp = settings
        }
    }

    private func updateFileSystemScalar(
        commit: Bool,
        _ mutation: (inout GlobalScalarPreferences.FileSystemSettings) -> Void
    ) {
        updateScalarPreferences(commit: commit) { preferences in
            var settings = preferences.fileSystem ?? GlobalScalarPreferences.FileSystemSettings()
            mutation(&settings)
            preferences.fileSystem = settings
        }
    }

    package func updateAgentModeScalar(
        commit: Bool,
        _ mutation: (inout GlobalScalarPreferences.AgentModeSettings) -> Void
    ) {
        updateScalarPreferences(commit: commit) { preferences in
            var settings = preferences.agentMode ?? GlobalScalarPreferences.AgentModeSettings()
            mutation(&settings)
            preferences.agentMode = settings
        }
    }

    package func updateUsageBalancingScalar(
        commit: Bool,
        _ mutation: (inout GlobalScalarPreferences.ModelRouterSettings) -> Void
    ) {
        let before = scalarPreferences.modelRouter
        updateScalarPreferences(commit: false) { preferences in
            var settings = preferences.modelRouter ?? GlobalScalarPreferences.ModelRouterSettings()
            mutation(&settings)
            preferences.modelRouter = settings
        }
        if before != scalarPreferences.modelRouter {
            usageBalancingSettingsRevision &+= 1
        }
        if commit {
            save()
        }
    }

    package func updateModelRouterScalar(
        commit: Bool,
        _ mutation: (inout GlobalScalarPreferences.ModelRouterSettings) -> Void
    ) {
        let before = scalarPreferences.modelRouter
        updateScalarPreferences(commit: false) { preferences in
            var settings = preferences.modelRouter ?? GlobalScalarPreferences.ModelRouterSettings()
            mutation(&settings)
            preferences.modelRouter = settings
        }
        if before?.selectedBackendRawValue != scalarPreferences.modelRouter?.selectedBackendRawValue {
            autoWorkflowSettingsRevision &+= 1
        }
        if before != scalarPreferences.modelRouter {
            modelRouterSettingsRevision &+= 1
            publishRouterDemand()
        }
        if commit {
            save()
        }
    }

    package func updateTelemetryScalar(
        commit: Bool,
        _ mutation: (inout GlobalScalarPreferences.TelemetrySettings) -> Void
    ) {
        updateScalarPreferences(commit: commit) { preferences in
            var settings = preferences.telemetry ?? GlobalScalarPreferences.TelemetrySettings()
            mutation(&settings)
            preferences.telemetry = settings
        }
    }

    private func updateModelOverridesScalar(
        commit: Bool,
        _ mutation: (inout GlobalScalarPreferences.ModelOverrideSettingsData) -> Void
    ) {
        updateScalarPreferences(commit: commit) { preferences in
            var settings = preferences.modelOverrides ?? GlobalScalarPreferences.ModelOverrideSettingsData()
            mutation(&settings)
            preferences.modelOverrides = settings
        }
    }

    package func updateScalarPreferences(commit: Bool, _ mutation: (inout GlobalScalarPreferences) -> Void) {
        var updated = scalarPreferences
        mutation(&updated)
        if updated != scalarPreferences {
            scalarPreferences = updated
            notifySettingsDidChange()
        }
        if commit {
            save()
        }
    }

    package enum SubscriptionCatalogPersistenceError: Error {
        case settingsUnavailable
        case writeFailed
    }

    package func subscriptionProfileCatalog() throws -> SubscriptionProfileCatalog {
        guard persistenceBlockReason == nil, !isPendingPreservingMigrationRetry else {
            throw SubscriptionCatalogPersistenceError.settingsUnavailable
        }
        return scalarPreferences.subscriptionProfileCatalog ?? SubscriptionProfileCatalog()
    }

    /// Commit via the canonical generation-checked settings writer before publishing the new catalog.
    /// This changes metadata only; it conveys no provider authorization.
    @discardableResult
    package func updateSubscriptionProfileCatalog<Result>(
        _ mutation: (inout SubscriptionProfileCatalog) throws -> Result
    ) throws -> Result {
        let before = try subscriptionProfileCatalog()
        var catalog = before
        let result = try mutation(&catalog)
        guard catalog != before else { return result }

        var preferences = scalarPreferences
        preferences.subscriptionProfileCatalog = catalog
        var document = makeDocument()
        document.scalarPreferences = preferences
        guard persist({ try $0.save(document) }) else {
            throw SubscriptionCatalogPersistenceError.writeFailed
        }
        scalarPreferences = preferences
        notifySettingsDidChange()
        return result
    }

    // MARK: - Worktree Visual Identity

    package enum WorktreeVisualIdentityError: Error, Equatable {
        case invalidColorHex(String)
        case emptyRepositoryID
        case emptyWorktreeID
    }

    package func worktreeVisualIdentitiesByRepositoryID() -> [String: WorktreeVisualIdentityRepositoryBucket] {
        globalDefaults.worktreeVisualIdentitiesByRepositoryID ?? [:]
    }

    package func worktreeVisualIdentity(repositoryID: String, worktreeID: String) -> WorktreeVisualIdentity? {
        let repositoryID = normalizedWorktreeIdentityKey(repositoryID)
        let worktreeID = normalizedWorktreeIdentityKey(worktreeID)
        guard !repositoryID.isEmpty, !worktreeID.isEmpty else { return nil }
        return globalDefaults.worktreeVisualIdentitiesByRepositoryID?[repositoryID]?.identitiesByWorktreeID[worktreeID]
    }

    package func fallbackWorktreeVisualIdentity(
        repositoryID: String,
        worktreeID: String,
        label: String? = nil,
        iconName: String? = nil,
        markerStyle: WorktreeVisualMarkerStyle? = nil
    ) -> WorktreeVisualIdentity {
        WorktreeVisualIdentity(
            label: normalizedWorktreeVisualLabel(label),
            colorHex: Self.deterministicWorktreeColorHex(repositoryID: repositoryID, worktreeID: worktreeID),
            iconName: normalizedWorktreeIconName(iconName) ?? WorktreeVisualIdentity.defaultIconName,
            markerStyle: markerStyle ?? WorktreeVisualIdentity.defaultMarkerStyle,
            updatedAt: nil
        )
    }

    package func resolvedWorktreeVisualIdentity(
        repositoryID: String,
        worktreeID: String,
        fallbackLabel: String? = nil,
        fallbackIconName: String? = nil,
        fallbackMarkerStyle: WorktreeVisualMarkerStyle? = nil
    ) -> WorktreeVisualIdentity {
        worktreeVisualIdentity(repositoryID: repositoryID, worktreeID: worktreeID)
            ?? fallbackWorktreeVisualIdentity(
                repositoryID: repositoryID,
                worktreeID: worktreeID,
                label: fallbackLabel,
                iconName: fallbackIconName,
                markerStyle: fallbackMarkerStyle
            )
    }

    @discardableResult
    package func ensureWorktreeVisualIdentity(
        repositoryID: String,
        worktreeID: String,
        label: String? = nil,
        colorHex: String? = nil,
        iconName: String? = nil,
        markerStyle: WorktreeVisualMarkerStyle? = nil,
        updatedAt: Date = Date(),
        commit: Bool = true
    ) throws -> WorktreeVisualIdentity {
        let repositoryID = normalizedWorktreeIdentityKey(repositoryID)
        let worktreeID = normalizedWorktreeIdentityKey(worktreeID)
        guard !repositoryID.isEmpty else { throw WorktreeVisualIdentityError.emptyRepositoryID }
        guard !worktreeID.isEmpty else { throw WorktreeVisualIdentityError.emptyWorktreeID }

        let existing = worktreeVisualIdentity(repositoryID: repositoryID, worktreeID: worktreeID)
        let requestedLabel = normalizedWorktreeVisualLabel(label)
        let requestedColor = try normalizedWorktreeColorHex(colorHex)
        let requestedIconName = normalizedWorktreeIconName(iconName)
        if let existing, requestedLabel == nil, requestedColor == nil, requestedIconName == nil, markerStyle == nil {
            return existing
        }
        let normalizedLabel = requestedLabel ?? existing?.label
        let normalizedColor = requestedColor
            ?? existing?.colorHex
            ?? Self.deterministicWorktreeColorHex(repositoryID: repositoryID, worktreeID: worktreeID)
        let identity = WorktreeVisualIdentity(
            label: normalizedLabel,
            colorHex: normalizedColor,
            iconName: requestedIconName ?? existing?.iconName ?? WorktreeVisualIdentity.defaultIconName,
            markerStyle: markerStyle ?? existing?.markerStyle ?? WorktreeVisualIdentity.defaultMarkerStyle,
            updatedAt: updatedAt
        )
        guard existing != identity else { return identity }
        setValidatedWorktreeVisualIdentity(identity, repositoryID: repositoryID, worktreeID: worktreeID, commit: commit)
        return identity
    }

    package func setWorktreeVisualIdentity(
        _ identity: WorktreeVisualIdentity,
        repositoryID: String,
        worktreeID: String,
        commit: Bool = true
    ) throws {
        let repositoryID = normalizedWorktreeIdentityKey(repositoryID)
        let worktreeID = normalizedWorktreeIdentityKey(worktreeID)
        guard !repositoryID.isEmpty else { throw WorktreeVisualIdentityError.emptyRepositoryID }
        guard !worktreeID.isEmpty else { throw WorktreeVisualIdentityError.emptyWorktreeID }
        let normalizedColor = try normalizedWorktreeColorHex(identity.colorHex) ?? identity.colorHex
        let normalizedIdentity = WorktreeVisualIdentity(
            label: normalizedWorktreeVisualLabel(identity.label),
            colorHex: normalizedColor,
            iconName: normalizedWorktreeIconName(identity.iconName) ?? WorktreeVisualIdentity.defaultIconName,
            markerStyle: identity.markerStyle,
            updatedAt: identity.updatedAt
        )
        setValidatedWorktreeVisualIdentity(
            normalizedIdentity,
            repositoryID: repositoryID,
            worktreeID: worktreeID,
            commit: commit
        )
    }

    private func setValidatedWorktreeVisualIdentity(
        _ identity: WorktreeVisualIdentity,
        repositoryID: String,
        worktreeID: String,
        commit: Bool
    ) {
        var repositories = globalDefaults.worktreeVisualIdentitiesByRepositoryID ?? [:]
        var bucket = repositories[repositoryID] ?? WorktreeVisualIdentityRepositoryBucket()
        let previousLabel = normalizedWorktreeVisualLabel(bucket.identitiesByWorktreeID[worktreeID]?.label)
        bucket.identitiesByWorktreeID[worktreeID] = identity
        repositories[repositoryID] = bucket
        globalDefaults.worktreeVisualIdentitiesByRepositoryID = repositories
        notifySettingsDidChange()
        if commit {
            save()
        }
        // Label only. Color, icon, marker style, and `updatedAt` cannot change any oversight row's
        // location text, so they must not schedule a repaint. Fired from the live assignment rather
        // than from `save()`: presentation follows memory, and a revert emits its own refresh.
        if previousLabel != normalizedWorktreeVisualLabel(identity.label) {
            emit(.worktreeLocationLabelsChanged)
        }
    }

    private func normalizedWorktreeIdentityKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func normalizedWorktreeVisualLabel(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func normalizedWorktreeIconName(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func normalizedWorktreeColorHex(_ value: String?) throws -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard Self.isValidWorktreeColorHex(trimmed) else {
            throw WorktreeVisualIdentityError.invalidColorHex(value)
        }
        return trimmed
    }

    package static func isValidWorktreeColorHex(_ value: String) -> Bool {
        let scalars = Array(value.unicodeScalars)
        guard scalars.count == 7, scalars.first == "#" else { return false }
        return scalars.dropFirst().allSatisfy { scalar in
            (48 ... 57).contains(scalar.value)
                || (65 ... 70).contains(scalar.value)
                || (97 ... 102).contains(scalar.value)
        }
    }

    private static func deterministicWorktreeColorHex(repositoryID: String, worktreeID: String) -> String {
        let palette = [
            "#2563EB", "#7C3AED", "#DB2777", "#DC2626", "#EA580C", "#CA8A04",
            "#16A34A", "#059669", "#0891B2", "#4F46E5", "#9333EA", "#C026D3"
        ]
        let seed = "\(repositoryID)\u{0}\(worktreeID)"
        let hash = seed.unicodeScalars.reduce(UInt64(14_695_981_039_346_656_037)) { result, scalar in
            (result ^ UInt64(scalar.value)).multipliedReportingOverflow(by: 1_099_511_628_211).partialValue
        }
        return palette[Int(hash % UInt64(palette.count))]
    }

    // MARK: - Global Code Maps Override

    package func globalCodeMapsDisabled() -> Bool {
        codeMapsGloballyDisabled
    }

    package func setCodeMapsGloballyDisabled(_ disabled: Bool, commit: Bool = true) {
        guard codeMapsGloballyDisabled != disabled || (globalDefaults.codeMapsGloballyDisabled ?? false) != disabled else {
            return
        }
        globalDefaults.codeMapsGloballyDisabled = disabled
        installCodeMapSettings()
        if commit {
            save()
        }
    }

    package func setNonGitCodeMapsEnabled(_ enabled: Bool, commit: Bool = true) {
        guard nonGitCodeMapsEnabled != enabled || (globalDefaults.nonGitCodeMapsEnabled ?? false) != enabled else {
            return
        }
        globalDefaults.nonGitCodeMapsEnabled = enabled
        installCodeMapSettings()
        if commit {
            save()
        }
    }

    /// Notifies settings observers when `globalDefaults` changed and persists if `commit`.
    /// Centralizes the publish-on-mutate contract for the global-defaults surface (Context
    /// Builder agent, MCP role overrides, recommendation provider filter) so any change
    /// propagates to every observing window; route all `globalDefaults` mutations through here.
    package func persistGlobalDefaultsChange(before: GlobalDefaults, commit: Bool) {
        // Direct `globalDefaults` writers (the legacy Context Builder selection setters, reached
        // from `app_settings` and window settings) bypass profile normalization. Normalization
        // only *masks* a pin whose model no longer matches, so the stale bucket would survive in
        // backing state and resurrect if the user later switched back to that model. Re-derive
        // the buckets through the profile, which is the single owner of the coherence rule —
        // rather than restating that rule here.
        let coherent = globalAgentModelsProfile()
        globalDefaults.mcpAgentRoleModelParameters = coherent.mcpAgentRoleModelParameters
        globalDefaults.contextBuilderModelParametersByAgent = coherent.contextBuilderModelParametersByAgent
        if before != globalDefaults {
            notifySettingsDidChange()
        }
        if commit {
            save()
        }
    }

    // MARK: - Global Context Builder Agent Selection (Single Source of Truth)

    /// Returns whether the user has explicitly set the global Context Builder agent defaults.
    /// Used by recommendation engine to determine if auto-apply should be allowed.
    /// NOTE: For existing installs, `didUserSetDiscoverAgentDefaults` will be nil but
    /// they may already have a configured selection. We treat nil + existing selection
    /// as "user-defined" to avoid overwriting their settings via auto-apply.
    package var hasUserSetGlobalContextBuilderAgentDefaults: Bool {
        // Explicit true = definitely user-set
        if globalDefaults.didUserSetDiscoverAgentDefaults == true {
            return true
        }
        // nil (legacy) + existing selection = treat as user-set to be safe
        if globalDefaults.didUserSetDiscoverAgentDefaults == nil,
           globalDefaults.discoverAgentRaw != nil
        {
            return true
        }
        // false (seeded/new) or nil + no selection = not user-set
        return false
    }

    // MARK: - Helper Methods

    // MARK: - Global MCP Agent Role Defaults (Single Source of Truth)

    /// Returns global MCP Agent Mode role-default overrides.
    /// nil means all roles use the recommended defaults.
    package func globalMCPAgentRoleOverrides() -> [String: String]? {
        normalizedRoleOverrides(globalDefaults.mcpAgentRoleOverrides)
    }

    /// Updates global MCP Agent Mode role-default overrides.
    /// Empty dictionaries are normalized to nil.
    // MARK: - Recommendation Provider Filter (Global)

    private func normalizedRoleOverrides(_ overrides: [String: String]?) -> [String: String]? {
        Self.normalizedMCPAgentRoleOverrides(overrides)
    }

    private static func normalizedMCPAgentRoleOverrides(_ overrides: [String: String]?) -> [String: String]? {
        guard let overrides else { return nil }
        let normalized = overrides.reduce(into: [String: String]()) { result, entry in
            let key = entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !value.isEmpty else { return }
            result[key] = value
        }
        return normalized.isEmpty ? nil : normalized
    }

    /// Check if recommendation schema version is current; if not, clear mutes across all workspaces.
    /// Returns true if schema was updated (mutes cleared).
    @discardableResult
    package func ensureLatestRecommendationSchema(currentVersion: Int) -> Bool {
        if globalDefaults.recommendationSchemaVersion != currentVersion {
            // Clear all mutedRecommendationIDs and completion timestamps across workspaces
            for (id, var s) in chatSettings {
                s.mutedRecommendationIDs = nil
                s.lastRecommendationWizardCompletedAt = nil
                chatSettings[id] = s
            }
            globalDefaults.recommendationSchemaVersion = currentVersion
            save()
            return true
        }
        return false
    }

    private func agentModelsProfile(for scope: AgentModelsEditingScope) -> AgentModelsSettingsProfile {
        switch scope {
        case .global:
            globalAgentModelsProfile()
        case let .workspace(workspaceID):
            workspaceAgentModelsProfile(for: workspaceID)
                ?? effectiveAgentModelsProfile(workspaceID: workspaceID)
        }
    }

    private func updateAgentModelsProfile(
        scope: AgentModelsEditingScope,
        contextBuilderWriteIntent: ContextBuilderSettingsWriteIntent = .preserveExistingOwnership,
        _ mutation: (inout AgentModelsSettingsProfile) -> Void
    ) {
        switch scope {
        case .global:
            var profile = globalAgentModelsProfile()
            mutation(&profile)
            setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: contextBuilderWriteIntent)
        case let .workspace(workspaceID):
            var settings = agentModelsSettingsByWorkspaceID[workspaceID] ?? WorkspaceAgentModelsSettings(
                inheritanceMode: .useWorkspaceOverrides,
                profile: globalAgentModelsProfile()
            )
            settings.inheritanceMode = .useWorkspaceOverrides
            let oldProfile = settings.profile
            var profile = settings.profile ?? globalAgentModelsProfile()
            mutation(&profile)
            let normalized = normalizedAgentModelsProfile(profile)
            settings.profile = normalized
            agentModelsSettingsByWorkspaceID[workspaceID] = settings
            recordAgentModelsProfileWriteDiagnostic(
                scope: .workspace,
                workspaceID: workspaceID,
                oldProfile: oldProfile,
                newProfile: normalized,
                attemptedProfile: profile
            )
            save()
            postAgentModelsSettingsDidChange(scope: .workspace(workspaceID))
        }
    }

    private func normalizedAgentModelsProfile(_ profile: AgentModelsSettingsProfile) -> AgentModelsSettingsProfile {
        var normalized = AgentModelsSettingsProfile(
            planningModelRaw: profile.planningModelRaw,
            additionalOracleModelRaws: profile.additionalOracleModelRaws,
            oracleReconciliationGuidance: profile.oracleReconciliationGuidance,
            agentRepromptGuidance: profile.agentRepromptGuidance,
            agentRepromptModelRaw: profile.agentRepromptModelRaw,
            agentRepromptMode: profile.agentRepromptMode,
            agentRepromptIncludesRecentChat: profile.agentRepromptIncludesRecentChat,
            preferredComposeModelRaw: profile.preferredComposeModelRaw,
            syncChatModelWithOracle: profile.syncChatModelWithOracle,
            contextBuilderAgentRaw: profile.contextBuilderAgentRaw,
            contextBuilderModelsByAgent: profile.contextBuilderModelsByAgent,
            mcpAgentRoleOverrides: profile.mcpAgentRoleOverrides,
            restrictMCPAgentDiscoveryToRoleLabels: profile.restrictMCPAgentDiscoveryToRoleLabels,
            mcpAgentRoleModelParameters: profile.mcpAgentRoleModelParameters,
            contextBuilderModelParametersByAgent: profile.contextBuilderModelParametersByAgent
        )
        if let invalidReason = invalidSynchronizedProfileReason(normalized) {
            invalidAgentModelsProfileAssertion(
                "Invalid sync-enabled Agent Models profile (\(invalidReason)): planning and compose must be equal and nonblank"
            )
            normalized.syncChatModelWithOracle = false
        }
        return normalized
    }

    private enum ProfileDiagnosticScope: String {
        case global
        case workspace
    }

    private func recordAgentModelsProfileWriteDiagnostic(
        scope: ProfileDiagnosticScope,
        workspaceID: UUID?,
        oldProfile: AgentModelsSettingsProfile?,
        newProfile: AgentModelsSettingsProfile,
        attemptedProfile: AgentModelsSettingsProfile? = nil,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        function: StaticString = #function
    ) {
        let invalidSyncTuple = attemptedProfile.flatMap { invalidSynchronizedProfileReason($0) }
            ?? invalidSynchronizedProfileReason(newProfile)
        let workspaceSuffix = workspaceID.map { ".\($0.uuidString)" } ?? ""
        recordSettingsWriteDiagnostic(
            key: "agentModelsProfile.\(scope.rawValue)\(workspaceSuffix)",
            oldValue: agentModelsProfileDiagnosticValue(oldProfile),
            newValue: agentModelsProfileDiagnosticValue(newProfile),
            commit: true,
            reason: invalidSyncTuple.map { "agent_models.profile.invalid_sync.\($0)" }
                ?? "agent_models.profile.\(scope.rawValue)",
            fileID: fileID,
            line: line,
            function: function
        )
    }

    private func invalidSynchronizedProfileReason(_ profile: AgentModelsSettingsProfile) -> String? {
        guard profile.syncChatModelWithOracle else { return nil }
        switch (profile.planningModelRaw, profile.preferredComposeModelRaw) {
        case (nil, nil):
            return "both_blank"
        case (nil, _), (_, nil):
            return "one_blank"
        case let (planning?, compose?) where planning != compose:
            return "divergent"
        default:
            return nil
        }
    }

    private func agentModelsProfileDiagnosticValue(_ profile: AgentModelsSettingsProfile?) -> String? {
        guard let profile else { return nil }
        let contextBuilderModelRaw = profile.contextBuilderAgentRaw.flatMap { profile.contextBuilderModelsByAgent?[$0] }
        return [
            "planning=\(profile.planningModelRaw ?? "nil")",
            "additionalOracles=\(profile.additionalOracleModelRaws.joined(separator: ","))",
            "compose=\(profile.preferredComposeModelRaw ?? "nil")",
            "sync=\(profile.syncChatModelWithOracle)",
            "contextBuilder=\(profile.contextBuilderAgentRaw ?? "nil"):\(contextBuilderModelRaw ?? "nil")",
            "roleOverrides=\(profile.mcpAgentRoleOverrides?.count ?? 0)",
            "restrictRoleDiscovery=\(profile.restrictMCPAgentDiscoveryToRoleLabels)"
        ].joined(separator: ";")
    }

    package func postAgentModelsSettingsDidChange(scope: AgentModelsEditingScope) {
        emit(.agentModelsSettingsChanged(scope: scope))
    }

    // MARK: - Persistence

    private func updateRoutingRevisions(afterLoadingFrom previous: GlobalScalarPreferences.ModelRouterSettings?) {
        var before = previous ?? .init()
        let current = scalarPreferences.modelRouter ?? .init()
        if before.usageBalancingEnabled != current.usageBalancingEnabled
            || before.usageBalancingPreset != current.usageBalancingPreset
            || before.usageBalancingOverride != current.usageBalancingOverride
        {
            usageBalancingSettingsRevision &+= 1
        }
        before.usageBalancingEnabled = current.usageBalancingEnabled
        before.usageBalancingPreset = current.usageBalancingPreset
        before.usageBalancingOverride = current.usageBalancingOverride
        if before != current { modelRouterSettingsRevision &+= 1 }
    }

    private func load(notifyAgentModelsChanges: Bool = false) {
        let oldRouterSettings = scalarPreferences.modelRouter
        let oldAutoWorkflowEnabled = autoWorkflowEnabled()
        let oldEnabled = autoEffortEnabled()
        let oldBackend = scalarPreferences.agentMode?.autoEffortBackendRawValue
        defer {
            if oldAutoWorkflowEnabled != autoWorkflowEnabled()
                || oldRouterSettings?.selectedBackendRawValue != scalarPreferences.modelRouter?.selectedBackendRawValue
            {
                autoWorkflowSettingsRevision &+= 1
            }
            updateRoutingRevisions(afterLoadingFrom: oldRouterSettings)
            if oldEnabled != autoEffortEnabled() || oldBackend != scalarPreferences.agentMode?.autoEffortBackendRawValue {
                autoEffortSettingsRevision &+= 1
            }
            publishRouterDemand()
        }

        let oldGlobalProfile = globalAgentModelsProfile()
        let oldWorkspaceSettings = agentModelsSettingsByWorkspaceID
        let fileStore = beginSynchronousPersistence()
        let fileExists = FileManager.default.fileExists(atPath: fileStore.fileURL.path)
        var loadedExistingDocument: GlobalSettingsDocument?
        var shouldSyncTelemetryMirror = false
        if !fileExists {
            setTelemetryMirror(nil)
        } else {
            do {
                loadedExistingDocument = try fileStore.load()
                shouldSyncTelemetryMirror = true
            } catch GlobalSettingsFileStore.GlobalSettingsFileStoreError.unsupportedFutureSchema,
                GlobalSettingsFileStore.GlobalSettingsFileStoreError.incompatibleSchema
            {
                if defaults.object(forKey: Self.telemetryEnabledDefaultsKey) == nil {
                    setTelemetryMirror(false)
                }
            } catch {
                setTelemetryMirror(false)
            }
        }
        let document = loadedExistingDocument ?? fileStore.loadOrCreateDefault()
        let blockReason = fileStore.blockReason
        let needsSchemaVersionUpgrade = document.requiredSchemaVersion > document.schemaVersion
        copySettings = document.copySettings
        let migratedContextBuilderState = Self.migratingLegacyContextBuilderState(
            chatSettings: document.chatSettings,
            globalDefaults: document.globalDefaults,
            scalarPreferences: document.scalarPreferences ?? GlobalScalarPreferences()
        )
        chatSettings = migratedContextBuilderState.chatSettings
        agentModelsSettingsByWorkspaceID = document.agentModelsSettings
        globalDefaults = migratedContextBuilderState.globalDefaults
        scalarPreferences = migratedContextBuilderState.scalarPreferences
        let seededFileSystemDefaults = Self.seedFileSystemGlobalIgnoreDefaults(in: &scalarPreferences)
        let disabledInvalidSync = disableInvalidLoadedAgentModelsSyncState()
        if shouldSyncTelemetryMirror {
            setTelemetryMirror(scalarPreferences.telemetry?.enabled)
        }
        installCodeMapSettings()
        persistenceBlockReason = blockReason
        if persistenceBlockReason == nil,
           migratedContextBuilderState.didChange
           || seededFileSystemDefaults
           || disabledInvalidSync
           || needsSchemaVersionUpgrade
        {
            saveStartupMigration(includeModelSelectionRepair: disabledInvalidSync)
        }
        if notifyAgentModelsChanges {
            postInstalledAgentModelsChanges(
                oldGlobalProfile: oldGlobalProfile,
                oldWorkspaceSettings: oldWorkspaceSettings
            )
            emit(.settingsInstalled)
        }
    }

    /// User-initiated recovery when `persistenceBlockReason` is non-nil. The file store backs
    /// up the offending on-disk file, writes the current in-memory settings as a fresh
    /// current-schema document, and clears the block on success. A failed replacement keeps
    /// the current in-memory document and the file store's blocked state intact.
    /// Returns true only when recovery completed successfully.
    @discardableResult
    package func recoverBlockedPersistenceAfterBackup() -> Bool {
        let requestedReason = persistenceBlockReason
        let fileStore = beginSynchronousPersistence()
        let currentReason = fileStore.blockReason
        guard let currentReason, currentReason == requestedReason else {
            // A queued save may have cleared or changed the block while recovery waited.
            updatePersistenceBlockReason(currentReason)
            return currentReason == nil
        }
        let recovered = fileStore.performUserInitiatedRecovery(replacementDocument: makeDocument())
        let blockReason = fileStore.blockReason
        withCoalescedChangeNotification {
            if recovered {
                load(notifyAgentModelsChanges: true)
            } else {
                // Recovery may have moved the original file before its replacement write failed.
                // Do not reload a missing primary file: that would install and persist defaults.
                // Keep the live document intact and surface the store's actionable blocked state so
                // the user can retry the intended settings after fixing the underlying failure.
                persistenceBlockReason = blockReason
            }
            notifySettingsDidChange()
        }
        return recovered
    }

    /// User-initiated compatible import from a blocked newer/different-schema settings file.
    /// The file store backs up the original, writes a current-schema document containing only
    /// CE-known fields, then this store reloads those imported settings.
    @discardableResult
    package func importBlockedPersistenceAfterBackup() -> Bool {
        let fileStore = beginSynchronousPersistence()
        let imported = fileStore.performUserInitiatedCompatibleImport()
        let blockReason = fileStore.blockReason
        withCoalescedChangeNotification {
            if imported {
                load(notifyAgentModelsChanges: true)
            } else {
                persistenceBlockReason = blockReason
            }
            notifySettingsDidChange()
        }
        return imported
    }

    /// Retries writing the current in-memory settings after a transient save failure, without
    /// backing up or resetting the user's settings. Returns true when persistence is unblocked.
    @discardableResult
    package func retryBlockedPersistenceSave() -> Bool {
        // Reload is an explicit, separate action: never overwrite another writer or
        // persist provisional defaults through the generic save retry.
        let fileStore = beginSynchronousPersistence()
        let blockReason = fileStore.blockReason
        guard blockReason != .changedOnDisk,
              blockReason != .missingOnDisk,
              blockReason != .loadFailed
        else {
            updatePersistenceBlockReason(blockReason)
            return false
        }
        if fileStore.hasPendingStartupMigration {
            return persist {
                try $0.retryStartupMigrationPreservingUnknownFields(makeDocument())
            }
        }
        return save()
    }

    @discardableResult
    package func reloadFromDisk() -> Bool {
        withCoalescedChangeNotification {
            let oldRouterSettings = scalarPreferences.modelRouter
            let oldAutoWorkflowEnabled = autoWorkflowEnabled()
            let oldEnabled = autoEffortEnabled()
            let oldBackend = scalarPreferences.agentMode?.autoEffortBackendRawValue
            defer {
                if oldAutoWorkflowEnabled != autoWorkflowEnabled()
                    || oldRouterSettings?.selectedBackendRawValue != scalarPreferences.modelRouter?.selectedBackendRawValue
                {
                    autoWorkflowSettingsRevision &+= 1
                }
                updateRoutingRevisions(afterLoadingFrom: oldRouterSettings)
                if oldEnabled != autoEffortEnabled() || oldBackend != scalarPreferences.agentMode?.autoEffortBackendRawValue {
                    autoEffortSettingsRevision &+= 1
                }
                publishRouterDemand()
            }

            let fileStore = beginSynchronousPersistence()
            do {
                let oldGlobalProfile = globalAgentModelsProfile()
                let oldWorkspaceSettings = agentModelsSettingsByWorkspaceID
                let document = try fileStore.load()
                let blockReason = fileStore.blockReason
                let needsSchemaVersionUpgrade = document.requiredSchemaVersion > document.schemaVersion
                copySettings = document.copySettings
                let migratedContextBuilderState = Self.migratingLegacyContextBuilderState(
                    chatSettings: document.chatSettings,
                    globalDefaults: document.globalDefaults,
                    scalarPreferences: document.scalarPreferences ?? GlobalScalarPreferences()
                )
                chatSettings = migratedContextBuilderState.chatSettings
                agentModelsSettingsByWorkspaceID = document.agentModelsSettings
                globalDefaults = migratedContextBuilderState.globalDefaults
                scalarPreferences = migratedContextBuilderState.scalarPreferences
                let seededFileSystemDefaults = Self.seedFileSystemGlobalIgnoreDefaults(in: &scalarPreferences)
                let disabledInvalidSync = disableInvalidLoadedAgentModelsSyncState()
                setTelemetryMirror(scalarPreferences.telemetry?.enabled)
                installCodeMapSettings()
                persistenceBlockReason = blockReason
                if persistenceBlockReason == nil,
                   migratedContextBuilderState.didChange
                   || seededFileSystemDefaults
                   || disabledInvalidSync
                   || needsSchemaVersionUpgrade
                {
                    saveStartupMigration(includeModelSelectionRepair: disabledInvalidSync)
                }
                postInstalledAgentModelsChanges(
                    oldGlobalProfile: oldGlobalProfile,
                    oldWorkspaceSettings: oldWorkspaceSettings
                )
                notifySettingsDidChange()
                emit(.settingsInstalled)
                return true
            } catch {
                print("⚠️ Failed to reload global settings JSON at \(fileStore.fileURL.path): \(error)")
                persistenceBlockReason = fileStore.blockReason
                return false
            }
        }
    }

    /// Disables invalid persisted sync flags without changing either stored model raw.
    /// This runs only after a document has passed the file store's schema/lineage checks;
    /// callers decide whether that compatible load may be repaired on disk.
    @discardableResult
    private func disableInvalidLoadedAgentModelsSyncState() -> Bool {
        var changed = false

        if var modelSelection = scalarPreferences.modelSelection,
           modelSelection.syncChatModelWithOracle == true,
           !Self.isValidSynchronizedModelTuple(
               planning: modelSelection.planningModel,
               compose: modelSelection.preferredComposeModel
           )
        {
            modelSelection.syncChatModelWithOracle = false
            scalarPreferences.modelSelection = modelSelection
            changed = true
        }

        for workspaceID in agentModelsSettingsByWorkspaceID.keys {
            guard var settings = agentModelsSettingsByWorkspaceID[workspaceID],
                  var profile = settings.profile,
                  invalidSynchronizedProfileReason(profile) != nil
            else {
                continue
            }
            profile.syncChatModelWithOracle = false
            settings.profile = profile
            agentModelsSettingsByWorkspaceID[workspaceID] = settings
            changed = true
        }

        return changed
    }

    private func postInstalledAgentModelsChanges(
        oldGlobalProfile: AgentModelsSettingsProfile,
        oldWorkspaceSettings: [UUID: WorkspaceAgentModelsSettings]
    ) {
        if oldGlobalProfile != globalAgentModelsProfile() {
            postAgentModelsSettingsDidChange(scope: .global)
        }
        let workspaceIDs = Set(oldWorkspaceSettings.keys).union(agentModelsSettingsByWorkspaceID.keys)
        for workspaceID in workspaceIDs.sorted(by: { $0.uuidString < $1.uuidString })
            where oldWorkspaceSettings[workspaceID] != agentModelsSettingsByWorkspaceID[workspaceID]
        {
            postAgentModelsSettingsDidChange(scope: .workspace(workspaceID))
        }
    }

    private static func seedFileSystemGlobalIgnoreDefaults(
        in scalarPreferences: inout GlobalScalarPreferences
    ) -> Bool {
        var fileSystemSettings = scalarPreferences.fileSystem ?? GlobalScalarPreferences.FileSystemSettings()
        guard fileSystemSettings.globalIgnoreDefaults == nil else { return false }
        fileSystemSettings.globalIgnoreDefaults = IgnoreSettingsDefaults.canonicalGlobalIgnoreDefaults
        scalarPreferences.fileSystem = fileSystemSettings
        return true
    }

    private static func migratingLegacyContextBuilderState(
        chatSettings: [UUID: ChatGlobalSettings],
        globalDefaults: GlobalDefaults,
        scalarPreferences: GlobalScalarPreferences
    ) -> (
        chatSettings: [UUID: ChatGlobalSettings],
        globalDefaults: GlobalDefaults,
        scalarPreferences: GlobalScalarPreferences,
        didChange: Bool
    ) {
        var migratedGlobalDefaults = globalDefaults
        if migratedGlobalDefaults.discoverAgentRaw == nil,
           let legacySelection = legacyContextBuilderSelection(
               chatSettings: chatSettings,
               globalDefaults: globalDefaults
           )
        {
            migratedGlobalDefaults.discoverAgentRaw = legacySelection.agentRaw
            if migratedGlobalDefaults.discoverModelsByAgent?[legacySelection.agentRaw] == nil,
               let modelRaw = legacySelection.modelRaw
            {
                if migratedGlobalDefaults.discoverModelsByAgent == nil {
                    migratedGlobalDefaults.discoverModelsByAgent = [:]
                }
                migratedGlobalDefaults.discoverModelsByAgent?[legacySelection.agentRaw] = modelRaw
            }
            migratedGlobalDefaults.didUserSetDiscoverAgentDefaults = true
        }
        migratedGlobalDefaults.contextBuilderAgentRaw = nil

        var migratedScalarPreferences = scalarPreferences
        if migratedScalarPreferences.contextBuilder == nil {
            let behavior = legacyContextBuilderBehaviorSettings(chatSettings: chatSettings)
            migratedScalarPreferences.contextBuilder = GlobalScalarPreferences.ContextBuilderSettings(
                contextTokenBudget: behavior.contextTokenBudget,
                analysisTokenBudget: ContextBuilderDefaults.normalizedAnalysisTokenBudget(behavior.analysisTokenBudget),
                enhancementMode: behavior.enhancementMode.rawValue,
                questionTimeoutSeconds: behavior.questionTimeoutSeconds,
                allowUIClarifyingQuestions: behavior.allowUIClarifyingQuestions,
                allowMCPClarifyingQuestions: behavior.allowMCPClarifyingQuestions,
                followUpAnalysisEnabled: behavior.followUpAnalysisEnabled
            )
        }
        if let analysisTokenBudget = migratedScalarPreferences.contextBuilder?.analysisTokenBudget {
            migratedScalarPreferences.contextBuilder?.analysisTokenBudget =
                ContextBuilderDefaults.normalizedAnalysisTokenBudget(analysisTokenBudget)
        }

        let migratedChatSettings = removingLegacyWorkspaceContextBuilderState(from: chatSettings)
        return (
            migratedChatSettings,
            migratedGlobalDefaults,
            migratedScalarPreferences,
            migratedChatSettings != chatSettings
                || migratedGlobalDefaults != globalDefaults
                || migratedScalarPreferences != scalarPreferences
        )
    }

    private static func legacyContextBuilderBehaviorSettings(
        chatSettings: [UUID: ChatGlobalSettings]
    ) -> ContextBuilderBehaviorSettings {
        let orderedSettings = chatSettings.sorted { $0.key.uuidString < $1.key.uuidString }
        let enhancementMode = orderedSettings.lazy.compactMap { entry -> PromptEnhancementMode? in
            guard let rawValue = entry.value.discoveryEnhancementMode else { return nil }
            guard let mode = PromptEnhancementMode(rawValue: rawValue) else {
                print(
                    "⚠️ Ignoring invalid legacy Context Builder enhancement mode for workspace "
                        + "\(entry.key.uuidString)"
                )
                return nil
            }
            return mode
        }.first

        return ContextBuilderBehaviorSettings(
            contextTokenBudget: orderedSettings.lazy.compactMap(\.value.discoveryTokenBudget).first
                ?? ContextBuilderDefaults.contextTokenBudget,
            analysisTokenBudget: orderedSettings.lazy.compactMap(\.value.discoveryPlanTokenBudget).first
                ?? ContextBuilderDefaults.analysisTokenBudget,
            enhancementMode: enhancementMode ?? ContextBuilderDefaults.enhancementMode,
            questionTimeoutSeconds: orderedSettings.lazy.compactMap(\.value.discoveryQuestionTimeoutSeconds).first
                ?? ContextBuilderDefaults.questionTimeoutSeconds,
            allowUIClarifyingQuestions: orderedSettings.lazy.compactMap(\.value.discoveryAllowClarifyingQuestions).first
                ?? ContextBuilderDefaults.allowUIClarifyingQuestions,
            allowMCPClarifyingQuestions: orderedSettings.lazy
                .compactMap(\.value.discoveryAllowClarifyingQuestionsForMCP).first
                ?? ContextBuilderDefaults.allowMCPClarifyingQuestions,
            followUpAnalysisEnabled: orderedSettings.lazy.compactMap(\.value.discoveryAutoGeneratePlan).first
                ?? ContextBuilderDefaults.followUpAnalysisEnabled
        )
    }

    private static func legacyContextBuilderSelection(
        chatSettings: [UUID: ChatGlobalSettings],
        globalDefaults: GlobalDefaults
    ) -> (agentRaw: String, modelRaw: String?)? {
        let orderedSettings = chatSettings
            .sorted { $0.key.uuidString < $1.key.uuidString }
            .map(\.value)

        if let agentRaw = validLegacyAgentRaw(globalDefaults.contextBuilderAgentRaw) {
            let modelRaw = orderedSettings.lazy
                .compactMap { legacyModelRaw(for: agentRaw, in: $0) }
                .first
            return (agentRaw, modelRaw)
        }

        for settings in orderedSettings {
            if settings.didUserSetContextBuilderDefaults != false,
               let agentRaw = validLegacyAgentRaw(settings.contextBuilderAgentRaw)
            {
                return (agentRaw, legacyModelRaw(for: agentRaw, in: settings))
            }
            if settings.didUserSetDiscoverAgentDefaults != false,
               let agentRaw = validLegacyAgentRaw(settings.lastUsedDiscoverAgentRaw)
            {
                return (agentRaw, legacyModelRaw(for: agentRaw, in: settings))
            }
        }
        return nil
    }

    private static func validLegacyAgentRaw(_ rawValue: String?) -> String? {
        guard let rawValue else { return nil }
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return SettingsAgentKind(rawValue: trimmed)?.rawValue
    }

    private static func legacyModelRaw(
        for agentRaw: String,
        in settings: ChatGlobalSettings
    ) -> String? {
        if validLegacyAgentRaw(settings.contextBuilderAgentRaw) == agentRaw,
           let modelRaw = nonEmptyTrimmed(settings.contextBuilderAgentModelRaw)
        {
            return modelRaw
        }
        return nonEmptyTrimmed(settings.lastUsedDiscoverModelsByAgent?[agentRaw])
    }

    private static func nonEmptyTrimmed(_ rawValue: String?) -> String? {
        guard let rawValue else { return nil }
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func removingLegacyWorkspaceContextBuilderState(
        from settingsByWorkspaceID: [UUID: ChatGlobalSettings]
    ) -> [UUID: ChatGlobalSettings] {
        settingsByWorkspaceID.mapValues { settings in
            var settings = settings
            settings.lastUsedDiscoverAgentRaw = nil
            settings.lastUsedDiscoverModelsByAgent = nil
            settings.discoveryTokenBudget = nil
            settings.discoveryEnhancementMode = nil
            settings.discoveryAutoGeneratePlan = nil
            settings.discoveryAllowClarifyingQuestions = nil
            settings.discoveryAllowClarifyingQuestionsForMCP = nil
            settings.discoveryQuestionTimeoutSeconds = nil
            settings.discoveryPlanTokenBudget = nil
            settings.contextBuilderAgentRaw = nil
            settings.contextBuilderAgentModelRaw = nil
            settings.didUserSetDiscoverAgentDefaults = nil
            settings.didUserSetContextBuilderDefaults = nil
            settings.didAutoApplyRecommendationsAt = nil
            return settings
        }
    }

    private func resolvedSyncChatModelWithOracleFromCurrentPreferences() -> Bool {
        let planning = scalarPreferences.modelSelection?.planningModel
        let compose = scalarPreferences.modelSelection?.preferredComposeModel
        if let stored = scalarPreferences.modelSelection?.syncChatModelWithOracle {
            return stored && Self.isValidSynchronizedModelTuple(planning: planning, compose: compose)
        }
        return Self.isValidSynchronizedModelTuple(planning: planning, compose: compose)
    }

    private static func isValidSynchronizedModelTuple(planning: String?, compose: String?) -> Bool {
        guard let planning = trimmedNonEmptyModelRaw(planning),
              let compose = trimmedNonEmptyModelRaw(compose)
        else {
            return false
        }
        return planning == compose
    }

    private static func trimmedNonEmptyModelRaw(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    private func syncSiblingReason(from reason: String?) -> String? {
        let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else { return nil }
        return "\(trimmed).sync_sibling"
    }

    private func syncSnapReason(from reason: String?) -> String? {
        let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else { return nil }
        return "\(trimmed).snap_to_planning"
    }

    private func setTelemetryMirror(_ enabled: Bool?) {
        let key = Self.telemetryEnabledDefaultsKey
        let previous = defaults.object(forKey: key) as? Bool
        if let enabled {
            defaults.set(enabled, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
        if previous != enabled { notifyExternalSettingDidChange() }
    }

    private static var defaultTelemetryEnabled: Bool {
        #if REPOPROMPT_SENTRY_ENABLED
            true
        #else
            false
        #endif
    }

    private func makeDocument() -> GlobalSettingsDocument {
        GlobalSettingsDocument(
            copySettings: copySettings,
            chatSettings: chatSettings,
            agentModelsSettings: agentModelsSettingsByWorkspaceID,
            globalDefaults: globalDefaults,
            scalarPreferences: scalarPreferences
        )
    }

    @discardableResult
    private func saveStartupMigration(includeModelSelectionRepair: Bool) -> Bool {
        persist {
            try $0.saveStartupMigrationPreservingUnknownFields(
                makeDocument(),
                includeModelSelectionRepair: includeModelSelectionRepair
            )
        }
    }

    @discardableResult
    private func save() -> Bool {
        persist { try $0.save(makeDocument()) }
    }

    private func persist(_ operation: (GlobalSettingsFileStoring) throws -> Void) -> Bool {
        let fileStore = beginSynchronousPersistence()
        do {
            try operation(fileStore)
            updatePersistenceBlockReason(fileStore.blockReason)
            return true
        } catch {
            print("⚠️ Failed to save global settings JSON at \(fileStore.fileURL.path): \(error)")
            updatePersistenceBlockReason(fileStore.blockReason)
            return false
        }
    }

    private func beginSynchronousPersistence() -> GlobalSettingsFileStoring {
        if pendingProfileSave != nil {
            persistence.waitForSaves()
            // This operation supersedes any queued publication of an older result.
            pendingProfileSave = nil
        }
        return persistence.fileStore
    }

    private func completeProfileSave(id: UUID, blockReason: GlobalSettingsPersistenceBlockReason?) {
        guard pendingProfileSave?.id == id else { return }
        pendingProfileSave = nil
        updatePersistenceBlockReason(blockReason)
    }

    private func updatePersistenceBlockReason(_ blockReason: GlobalSettingsPersistenceBlockReason?) {
        if persistenceBlockReason != blockReason {
            persistenceBlockReason = blockReason
        }
    }

    package func freezeDeferredProfileSavesForTermination() {
        acceptsDeferredProfileSaves = false
    }

    /// Awaits admitted transactions within the app's existing quit deadline. A failed
    /// transaction retains the normal persistence block reason.
    package func settleDeferredProfileSavesForTermination() async {
        guard let pendingProfileSave else { return }
        await persistence.drain()
        completeProfileSave(id: pendingProfileSave.id, blockReason: persistence.fileStore.blockReason)
    }
}

/// The main actor is the sole submitter. Synchronous mutations drain the queue before
/// accessing transaction state, preserving their write-through contracts. Deferred writes
/// coalesce intermediate snapshots to the latest pending document while a disk write is in
/// flight, using the same transaction state. Snapshot reads are stateless and skip the queue.
private final class GlobalSettingsPersistence: @unchecked Sendable {
    typealias SaveCompletion = @MainActor @Sendable (GlobalSettingsPersistenceBlockReason?) -> Void

    private struct PendingSave {
        let document: GlobalSettingsDocument
        let completion: SaveCompletion
    }

    private struct PendingState {
        var latest: PendingSave?
        var workerScheduled = false
    }

    let fileStore: GlobalSettingsFileStoring
    private let queue = DispatchQueue(label: "com.repoprompt.settings.profile-saves", qos: .userInitiated)
    private let pendingState = OSAllocatedUnfairLock(initialState: PendingState())

    init(fileStore: GlobalSettingsFileStoring) {
        self.fileStore = fileStore
    }

    @MainActor
    func enqueueSave(
        _ document: GlobalSettingsDocument,
        completion: @escaping SaveCompletion
    ) {
        let shouldSchedule = pendingState.withLock { state -> Bool in
            // Only the newest pending ID may publish a result in completeProfileSave.
            state.latest = PendingSave(document: document, completion: completion)
            if state.workerScheduled {
                return false
            }
            state.workerScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        queue.async { [self] in
            drainPendingSavesOnQueue()
        }
    }

    private func drainPendingSavesOnQueue() {
        while true {
            let batch = pendingState.withLock { state -> PendingSave? in
                guard let pending = state.latest else {
                    state.workerScheduled = false
                    return nil
                }
                state.latest = nil
                return pending
            }
            guard let batch else { return }
            do {
                try fileStore.save(batch.document)
            } catch {
                print("⚠️ Failed to save global settings JSON at \(fileStore.fileURL.path): \(error)")
            }
            let blockReason = fileStore.blockReason
            DispatchQueue.main.async { [completion = batch.completion] in
                completion(blockReason)
            }
        }
    }

    @MainActor
    func waitForSaves() {
        queue.sync {}
    }

    @MainActor
    func drain() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }
}
