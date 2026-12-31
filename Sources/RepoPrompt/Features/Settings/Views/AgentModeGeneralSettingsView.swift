import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptSettingsCore
import RepoPromptSettingsUI
import RepoPromptShared
import SwiftUI

enum CodexHookApprovalWorkspaceSetting: CaseIterable, Hashable {
    case appDefault
    case alwaysRequireApproval
    case dontRequireApproval

    init(workspaceOverride: Bool?) {
        switch workspaceOverride {
        case true:
            self = .alwaysRequireApproval
        case false:
            self = .dontRequireApproval
        case nil:
            self = .appDefault
        }
    }

    var workspaceOverride: Bool? {
        switch self {
        case .appDefault:
            nil
        case .alwaysRequireApproval:
            true
        case .dontRequireApproval:
            false
        }
    }

    func label(globalStrictModeEnabled: Bool) -> String {
        switch self {
        case .appDefault:
            "App default (currently: \(globalStrictModeEnabled ? "required" : "not required"))"
        case .alwaysRequireApproval:
            "Always require approval"
        case .dontRequireApproval:
            "Don't require approval"
        }
    }
}

/// Consolidated settings view for Agent Mode — the "Overview" tab.
///
/// Model choices (Oracle, Context Builder Agent, Agent Role Defaults) are now
/// canonical in Agent Models. Sub-agent permissions (Safe Managed / Inherit /
/// Custom) are canonical in Agent Permissions. Context Builder budgets,
/// question timeout, and clarifying-question toggles live on the Context
/// Builder page. This page keeps compact summary/link rows that deep-link to
/// the canonical pages, and surfaces at-a-glance CLI provider connection
/// status so users can spot missing configuration without leaving Overview.
///
/// SEARCH-HELPER: Agent Mode Overview, Agent Mode Behavior, Agent Chats,
/// Follow-up Behavior, Queue Messages, Steer While Running,
/// Show MCP-created chats, Compose tabs without Agent sessions, Safe Managed summary, Oracle Model summary,
/// Context Builder summary, Agent Role Defaults summary, CLI provider status,
/// Direct-Agent Permissions deep link, Sub-Agent Permissions deep link
///
/// Related:
/// - Agent Models:      /RepoPrompt/Views/Settings/AgentModelsSettingsView.swift
/// - Agent Permissions: /RepoPrompt/Views/Settings/AgentPermissionsSettingsView.swift
/// - Context Builder:   /RepoPrompt/Views/Settings/ContextBuilderSettingsView.swift
/// - CLI Providers:     /RepoPrompt/Views/Settings/CLIProvidersSettingsView.swift
/// - Plan:              /docs/plans/settings-ui-agent-mode-progressive-disclosure-plan-2026-04-17.md
struct AgentModeGeneralSettingsView: View {
    let promptVM: PromptViewModel
    let apiSettingsVM: APISettingsViewModel
    var workspaceID: UUID?
    var onNavigate: ((SettingsTab) -> Void)?

    /// Observe secure permission-store changes so the read-only summary rebuilds
    /// without relying on @AppStorage for sensitive policy keys.
    @State private var subagentPolicyRevision = 0
    @AppStorage(SettingKeys.agentModeShowComposeTabsWithoutAgentSessions)
    private var showComposeTabsWithoutAgentSessions = false

    @State private var handoffInstructionsDraft = ""
    @State private var handoffInstructionsBaseline = ""
    @State private var handoffInstructionsLastObservedStoredValue = ""
    @State private var handoffInstructionsHaveExternalConflict = false
    @State private var handoffInstructionsAreInitialized = false
    @State private var handoffInstructionsExternalUpdateTick = 0

    // Observes GlobalSettingsStore so the workflow summary reflects cleanup-guidance
    // changes made on the Agent Workflows page or through the `app_settings` MCP tool.
    private let globalSettings = GlobalSettingsStore.shared
    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    private var currentSubagentPolicy: AgentSubagentPermissionPolicy {
        _ = subagentPolicyRevision
        return AgentModePermissionPreferences.subagentPermissionPolicy()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: fontPreset.scaledClamped(16, max: 24)) {
                headerSection

                configurationSummarySection

                Divider()

                Picker("Claude context compaction before Auto-wake", selection: Binding(
                    get: { globalSettings.claudeWakeCompactionThresholdPercent() },
                    set: { globalSettings.setClaudeWakeCompactionThresholdPercent($0) }
                )) {
                    Text("Off").tag(0)
                    ForEach(Array(70 ... 90), id: \.self) { percent in
                        Text("\(percent)%").tag(percent)
                    }
                }
                Text("Claude Code only. A measured high context load can trigger one native compaction before an automatic wake. RepoPrompt may start sooner to leave space for the wake and its reply.")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                    .foregroundStyle(.secondary)

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text("Wake settings").font(fontPreset.swiftUIFont(sizeAtNormal: 15, weight: .semibold))
                    SettingToggle(
                        title: "Pause all automatic wakes",
                        description: "Stops Keep-alive and Auto-wake in every chat until you turn this off. Updates from overseen sessions are kept for later. Wake now and your own messages still work.",
                        isOn: Binding(
                            get: { globalSettings.automaticWakesPaused() },
                            set: { globalSettings.setAutomaticWakesPaused($0) }
                        )
                    )
                    SettingToggle(
                        title: "Allow agents to change their own wake settings",
                        description: "Each agent can change only its own chat's Keep-alive; overseers can also change their Auto-wake settings. More frequent wakes can use more model turns and incur provider charges.",
                        isOn: Binding(
                            get: { globalSettings.allowsSelfWakeConfiguration() },
                            set: {
                                globalSettings.setAllowsSelfWakeConfiguration($0)
                                ServerNetworkManager.catalogAdvertisementDidChange()
                                Task { await ServerNetworkManager.shared.broadcastToolListChanged() }
                            }
                        )
                    )
                }
            }
            .padding(fontPreset.scaledClamped(20, max: 28))
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .onAppear {
            initializeHandoffInstructionsDraft()
        }
        .onChange(of: globalSettings.agentSessionHandoffInstructions()) { _, newValue in
            reconcileHandoffInstructionsStoreChange(newValue)
        }
        .onDisappear {
            handoffInstructionsAreInitialized = false
        }
        .onReceive(
            NotificationCenter.default
                .publisher(for: .agentPermissionSecureStoreDidChange)
                .receive(on: RunLoop.main)
        ) { notification in
            guard notification.userInfo?[AgentPermissionSecureStoreNotificationKey.domain] as? String == AgentPermissionSecureDomain.subagent.rawValue else {
                return
            }
            subagentPolicyRevision += 1
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: fontPreset.scaledClamped(4, max: 7)) {
            Text("Overview")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 22, weight: .bold))

            Text("Oracle reasons, Context Builder gathers files, and sub-agents do the work. Each row below links to the canonical page that owns those settings.")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Summary / link rows

    private var configurationSummarySection: some View {
        VStack(alignment: .leading, spacing: fontPreset.scaledClamped(8, max: 14)) {
            linkRow(
                icon: "brain",
                title: "Oracle Model",
                detail: "The analysis model for planning and review. Reasons over your current file selection and chat history — no tools, no file edits. Currently: \(promptVM.planningModel.displayName).",
                tab: .agentModels
            )

            linkRow(
                icon: "sparkles",
                title: "Context Builder Agent",
                detail: "Curates Oracle's file selection. Explores your codebase and aggregates the most relevant files so Oracle can reason efficiently when producing plans. Currently: \(promptVM.contextBuilderAgent.displayName) · \(promptVM.contextBuilderAgentModelDisplayName).",
                tab: .agentModels
            )

            linkRow(
                icon: "person.3",
                title: "Sub-Agent Role Defaults",
                detail: "Preset models per orchestration role. Pair is the primary worker — pick your smartest model here. Design handles UI and copy work. Explore and Engineer fill out the rest of the lineup.",
                tab: .agentModels
            )

            subAgentSupervisionCard

            followUpBehaviorCard

            providersLinkRow

            usageLimitsCard

            providerCleanupActionCard

            ProviderEnvironmentFilteringSettingsView(settings: globalSettings)

            codexHookApprovalStrictModeCard

            handoffInstructionsCard

            agentPermissionsCard

            linkRow(
                icon: "doc.text.magnifyingglass",
                title: "Context Builder Budgets & Timeouts",
                detail: "Token budgets, enhancement mode, and clarifying-question behavior for the Context Builder agent.",
                tab: .contextBuilder
            )

            agentWorkflowsLinkRow

            agentChatsCard
        }
    }

    // MARK: - Usage limits (presentation only)

    /// Master presentation switch. Enabling it shows usage only for sources that are already
    /// enabled or connected per provider (CLI Providers); it never enables a source or reads
    /// credentials by itself.
    private var usageLimitsCard: some View {
        HStack(alignment: .top, spacing: fontPreset.scaledClamped(12, max: 18)) {
            Image(systemName: "gauge.with.dots.needle.33percent")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 17))
                .frame(width: fontPreset.scaledClamped(22, max: 30), alignment: .center)
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: fontPreset.scaledClamped(6, max: 10)) {
                Text("Usage Limits")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))

                Toggle("Show usage limits when available", isOn: usageLimitsDisplayBinding)
                    .toggleStyle(.switch)

                Text("Shows provider plan usage in Settings and a compact indicator in Agent Mode. Read-only; never changes which model runs. Turn on each source in CLI Providers.")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let onNavigate {
                    Button("Usage sources in CLI Providers…") { onNavigate(.cliProviders) }
                        .buttonStyle(.link)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                }
            }

            Spacer(minLength: fontPreset.scaledClamped(10, max: 14))
        }
        .padding(.vertical, fontPreset.scaledClamped(6, max: 10))
    }

    private var usageLimitsDisplayBinding: Binding<Bool> {
        Binding(
            get: { globalSettings.usageLimitsDisplayEnabled() },
            set: { enabled in
                globalSettings.setUsageLimitsDisplayEnabled(enabled)
                UsageLimitsDisplayRuntimeBridge.applyEnabled(enabled)
            }
        )
    }

    // MARK: - Agent Chats

    private var agentChatsCard: some View {
        HStack(alignment: .top, spacing: fontPreset.scaledClamped(12, max: 18)) {
            Image(systemName: "bubble.left")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 17))
                .frame(width: fontPreset.scaledClamped(22, max: 30), alignment: .center)
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: fontPreset.scaledClamped(6, max: 10)) {
                Text("Agent Chats")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))

                Toggle("Show chats created by MCP tools", isOn: $showComposeTabsWithoutAgentSessions)
                    .toggleStyle(.switch)

                Text("Lists chats created by MCP tools before an agent has run in them, so you can observe and iterate on their selections, prompts, and Context Builder runs in Compose.")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: fontPreset.scaledClamped(10, max: 14))
        }
        .padding(.vertical, fontPreset.scaledClamped(6, max: 10))
    }

    // MARK: - Follow-up behavior

    private var followUpBehaviorCard: some View {
        HStack(alignment: .top, spacing: fontPreset.scaledClamped(12, max: 18)) {
            Image(systemName: "arrow.turn.down.right")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 17))
                .frame(width: fontPreset.scaledClamped(22, max: 30), alignment: .center)
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: fontPreset.scaledClamped(6, max: 10)) {
                Text("Follow-up Behavior")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))

                Picker("While agent is running", selection: followUpBehaviorBinding) {
                    Text("Steer").tag(AgentFollowUpBehavior.steer)
                    Text("Queue").tag(AgentFollowUpBehavior.queue)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 220)
                .accessibilityLabel("Follow-up behavior while agent is running")

                AgentFollowUpBehaviorDescription(
                    behavior: globalSettings.agentFollowUpBehavior(),
                    font: fontPreset.swiftUIFont(sizeAtNormal: 12)
                )
            }

            Spacer(minLength: fontPreset.scaledClamped(10, max: 14))
        }
        .padding(.vertical, fontPreset.scaledClamped(6, max: 10))
    }

    private var followUpBehaviorBinding: Binding<AgentFollowUpBehavior> {
        Binding(
            get: { globalSettings.agentFollowUpBehavior() },
            set: { globalSettings.setAgentFollowUpBehavior($0) }
        )
    }

    // MARK: - Provider cleanup

    private var subAgentSupervisionCard: some View {
        HStack(alignment: .top, spacing: fontPreset.scaledClamped(12, max: 18)) {
            Image(systemName: "clock.arrow.circlepath")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 17))
                .frame(width: fontPreset.scaledClamped(22, max: 30), alignment: .center)
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: fontPreset.scaledClamped(6, max: 10)) {
                Text("Sub-Agent Supervision")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))

                Picker("Default subagent wait", selection: subagentDefaultWaitBinding) {
                    ForEach(MCPTimeoutPolicy.supportedSubagentDefaultWaitSeconds, id: \.self) { seconds in
                        Text(subagentDefaultWaitMenuLabel(for: seconds)).tag(seconds)
                    }
                }
                .pickerStyle(.menu)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                .accessibilityLabel("Default subagent wait")

                Text("Shorter waits allow more frequent progress checks. Longer waits reduce routine model calls. Completion, questions, and your steering can end a wait early.")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("Agents can choose shorter or longer waits for individual tasks.")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: fontPreset.scaledClamped(10, max: 14))
        }
        .padding(.vertical, fontPreset.scaledClamped(6, max: 10))
    }

    private func subagentDefaultWaitMenuLabel(for seconds: Int) -> String {
        let minutes = seconds / 60
        if seconds == Int(MCPTimeoutPolicy.agentLifecycleDefaultWaitSeconds) {
            return "\(minutes) min (default)"
        }
        return "\(minutes) min"
    }

    private var subagentDefaultWaitBinding: Binding<Int> {
        Binding(
            get: { globalSettings.subagentDefaultWaitSeconds() },
            set: { globalSettings.setSubagentDefaultWaitSeconds($0) }
        )
    }

    private var providerCleanupActionCard: some View {
        VStack(alignment: .leading, spacing: fontPreset.scaledClamped(8, max: 12)) {
            HStack(alignment: .top, spacing: fontPreset.scaledClamped(12, max: 18)) {
                Image(systemName: "archivebox")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 17))
                    .frame(width: fontPreset.scaledClamped(22, max: 30), alignment: .center)
                    .foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: fontPreset.scaledClamped(6, max: 10)) {
                    Text("Provider Conversation Cleanup")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))
                    Text("When deleting Agent Mode sessions, RepoPrompt asks supported providers to archive or delete their remote conversation. Local cleanup still continues if a provider does not support cleanup.")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Picker("Cleanup action", selection: providerCleanupActionBinding) {
                        Text("Archive").tag(ProviderConversationCleanupAction.archive)
                        Text("Delete").tag(ProviderConversationCleanupAction.delete)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 220)
                }
                Spacer(minLength: fontPreset.scaledClamped(10, max: 14))
            }
            .padding(.vertical, fontPreset.scaledClamped(6, max: 10))
        }
    }

    private var providerCleanupActionBinding: Binding<ProviderConversationCleanupAction> {
        Binding(
            get: { globalSettings.providerConversationCleanupAction() },
            set: { globalSettings.setProviderConversationCleanupAction($0) }
        )
    }

    // MARK: - Codex hook approval

    private var codexHookApprovalStrictModeCard: some View {
        HStack(alignment: .top, spacing: fontPreset.scaledClamped(12, max: 18)) {
            Image(systemName: "checkmark.shield")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 17))
                .frame(width: fontPreset.scaledClamped(22, max: 30), alignment: .center)
                .foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: fontPreset.scaledClamped(6, max: 10)) {
                Toggle("Require Codex project-hook approval", isOn: codexHookApprovalStrictModeBinding)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))
                if workspaceID != nil {
                    Picker("In this workspace:", selection: codexHookApprovalWorkspaceSettingBinding) {
                        ForEach(CodexHookApprovalWorkspaceSetting.allCases, id: \.self) { setting in
                            Text(setting.label(
                                globalStrictModeEnabled: globalSettings.globalCodexHookApprovalStrictModeEnabled()
                            ))
                            .tag(setting)
                        }
                    }
                    .pickerStyle(.menu)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                }
                Text("When enabled, Continue Without Hooks is unavailable. Codex first turns remain blocked until the displayed project hooks are approved or become trusted externally.")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: fontPreset.scaledClamped(10, max: 14))
        }
        .padding(.vertical, fontPreset.scaledClamped(6, max: 10))
    }

    private var codexHookApprovalStrictModeBinding: Binding<Bool> {
        Binding(
            get: { globalSettings.globalCodexHookApprovalStrictModeEnabled() },
            set: { globalSettings.setGlobalCodexHookApprovalStrictModeEnabled($0) }
        )
    }

    private var codexHookApprovalWorkspaceSettingBinding: Binding<CodexHookApprovalWorkspaceSetting> {
        Binding(
            get: {
                guard let workspaceID else { return .appDefault }
                return CodexHookApprovalWorkspaceSetting(
                    workspaceOverride: globalSettings.codexHookApprovalStrictModeWorkspaceOverride(
                        workspaceID: workspaceID
                    )
                )
            },
            set: { setting in
                guard let workspaceID else { return }
                globalSettings.setCodexHookApprovalStrictModeOverride(
                    setting.workspaceOverride,
                    for: workspaceID
                )
            }
        )
    }

    // MARK: - Handoff Instructions

    private var handoffInstructionsCard: some View {
        HStack(alignment: .top, spacing: fontPreset.scaledClamped(12, max: 18)) {
            Image(systemName: "doc.on.clipboard")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 17))
                .frame(width: fontPreset.scaledClamped(22, max: 30), alignment: .center)
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: fontPreset.scaledClamped(8, max: 12)) {
                Text("Handoff Instructions")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))

                Text("This app-wide text is appended by the titlebar’s Handoff action.")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                TextKitView(
                    text: $handoffInstructionsDraft,
                    wrapLines: true,
                    externalUpdateTick: handoffInstructionsExternalUpdateTick
                )
                .frame(height: fontPreset.scaledClamped(150, max: 190))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                )
                .accessibilityLabel("Handoff instructions")

                Text(handoffInstructionsValidationMessage)
                    .font(fontPreset.captionFont)
                    .foregroundColor(handoffInstructionsAreValid ? .secondary : .red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(handoffInstructionsValidationMessage)

                if handoffInstructionsHaveExternalConflict {
                    Text("The saved default changed elsewhere. Saving will replace the newer saved value.")
                        .font(fontPreset.captionFont)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if globalSettings.persistenceBlockReason != nil {
                    Label(
                        "Changes are active for this launch, but global settings cannot be saved. Use the existing global settings recovery warning to restore persistence.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(fontPreset.captionFont)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
                }

                HStack(spacing: fontPreset.scaledClamped(8, max: 12)) {
                    Button("Save") {
                        saveHandoffInstructions()
                    }
                    .disabled(!handoffInstructionsCanSave)

                    Button("Clear Saved Instructions", role: .destructive) {
                        clearHandoffInstructions()
                    }
                    .disabled(!handoffInstructionsCanClear)
                }
            }

            Spacer(minLength: fontPreset.scaledClamped(10, max: 14))
        }
        .padding(.vertical, fontPreset.scaledClamped(6, max: 10))
    }

    private var handoffInstructionsValidation: AgentSessionHandoffInstructionsPolicy.Validation {
        AgentSessionHandoffInstructionsPolicy.validation(of: handoffInstructionsDraft)
    }

    private var handoffInstructionsAreValid: Bool {
        if case .valid = handoffInstructionsValidation {
            return true
        }
        return false
    }

    private var handoffInstructionsValidationMessage: String {
        switch handoffInstructionsValidation {
        case let .valid(count):
            "\(count.formatted()) / \(AgentSessionHandoffInstructionsPolicy.maximumCharacterCount.formatted()) characters"
        case let .tooLong(count, maximum):
            "\(count.formatted()) / \(maximum.formatted()) characters — shorten the instructions before saving."
        }
    }

    private var handoffInstructionsCanSave: Bool {
        handoffInstructionsAreInitialized
            && handoffInstructionsDraft != handoffInstructionsBaseline
            && handoffInstructionsAreValid
    }

    private var handoffInstructionsCanClear: Bool {
        handoffInstructionsAreInitialized
            && (!handoffInstructionsDraft.isEmpty || !handoffInstructionsLastObservedStoredValue.isEmpty)
    }

    private func initializeHandoffInstructionsDraft() {
        let storedValue = globalSettings.agentSessionHandoffInstructions()
        handoffInstructionsDraft = storedValue
        handoffInstructionsBaseline = storedValue
        handoffInstructionsLastObservedStoredValue = storedValue
        handoffInstructionsHaveExternalConflict = false
        handoffInstructionsAreInitialized = true
        handoffInstructionsExternalUpdateTick &+= 1
    }

    private func reconcileHandoffInstructionsStoreChange(_ storedValue: String) {
        guard handoffInstructionsAreInitialized,
              storedValue != handoffInstructionsLastObservedStoredValue
        else { return }

        handoffInstructionsLastObservedStoredValue = storedValue

        if storedValue == handoffInstructionsDraft {
            handoffInstructionsBaseline = storedValue
            handoffInstructionsHaveExternalConflict = false
            handoffInstructionsExternalUpdateTick &+= 1
        } else if handoffInstructionsDraft == handoffInstructionsBaseline {
            handoffInstructionsDraft = storedValue
            handoffInstructionsBaseline = storedValue
            handoffInstructionsHaveExternalConflict = false
            handoffInstructionsExternalUpdateTick &+= 1
        } else {
            handoffInstructionsHaveExternalConflict = true
        }
    }

    private func saveHandoffInstructions() {
        guard handoffInstructionsCanSave,
              globalSettings.setAgentSessionHandoffInstructions(handoffInstructionsDraft)
        else { return }

        handoffInstructionsBaseline = handoffInstructionsDraft
        handoffInstructionsLastObservedStoredValue = handoffInstructionsDraft
        handoffInstructionsHaveExternalConflict = false
    }

    private func clearHandoffInstructions() {
        guard handoffInstructionsCanClear,
              globalSettings.setAgentSessionHandoffInstructions("")
        else { return }

        handoffInstructionsDraft = ""
        handoffInstructionsBaseline = ""
        handoffInstructionsLastObservedStoredValue = ""
        handoffInstructionsHaveExternalConflict = false
        handoffInstructionsExternalUpdateTick &+= 1
    }

    // MARK: - Agent Workflows row

    /// Link row for the canonical Agent Workflows settings page. The cleanup-guidance
    /// toggle used to live inline on Overview; it now belongs to Agent Workflows so
    /// workflow-related settings have one owner.
    ///
    /// SEARCH-HELPER: Agent Workflows overview link, cleanup guidance summary,
    /// built-in workflow visibility, featured workflows, custom workflow markdown
    private var agentWorkflowsLinkRow: some View {
        let cleanupStatus = globalSettings.showBuiltInWorkflowCleanupGuidance() ? "On" : "Off"
        return linkRow(
            icon: "bolt.fill",
            title: "Agent Workflows",
            detail: "Manage built-in workflow visibility, featured workflows, custom markdown workflows, and cleanup guidance. Cleanup guidance is currently \(cleanupStatus).",
            tab: .agentWorkflows
        )
    }

    // MARK: - Providers row (CLI Providers + inline status lights)

    /// Row for the CLI Providers page with a compact horizontal strip of status
    /// lights — one per CLI provider binding — so users can tell at a glance
    /// which providers are connected without opening the CLI Providers tab.
    ///
    /// The lights use the same connection state as the full CLI Providers page.
    private var providersLinkRow: some View {
        Button {
            onNavigate?(.cliProviders)
        } label: {
            HStack(alignment: .top, spacing: fontPreset.scaledClamped(12, max: 18)) {
                Image(systemName: "terminal")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 17))
                    .frame(width: fontPreset.scaledClamped(22, max: 30), alignment: .center)
                    .foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: fontPreset.scaledClamped(6, max: 10)) {
                    Text("CLI Providers")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))
                        .foregroundColor(.primary)
                    Text(providersSummaryDetail)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    providerStatusStrip
                        .padding(.top, fontPreset.scaledClamped(2, max: 4))
                }
                Spacer(minLength: fontPreset.scaledClamped(10, max: 14))
                Image(systemName: "chevron.right")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, fontPreset.scaledClamped(6, max: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(onNavigate == nil)
    }

    private var providersSummaryDetail: String {
        let providers = cliStatusProviders
        let connected = providers.filter(isProviderConnected).count
        let total = providers.count
        if connected == 0 {
            if apiSettingsVM.antigravitySetupStatus == .installed {
                return "Google Antigravity is installed. Open CLI Providers to check sign-in."
            }
            return "Connect a CLI agent (Claude Code, Codex, OpenCode, Cursor) to run anything in Agent Mode."
        }
        return "\(connected) of \(total) CLI providers connected. Manage auth, installs, and models in CLI Providers."
    }

    /// Compact horizontal strip of per-provider status "lights". Uses the same
    /// green-dot / dim-dot vocabulary as `CLIProvidersSettingsView.connectionBadge`.
    private var cliStatusProviders: [AgentProviderBindingID] {
        AgentProviderBindingID.allCases
    }

    private var providerStatusStrip: some View {
        HStack(spacing: fontPreset.scaledClamped(10, max: 14)) {
            ForEach(cliStatusProviders, id: \.self) { provider in
                providerStatusChip(for: provider)
            }
        }
    }

    @ViewBuilder
    private func providerStatusChip(for provider: AgentProviderBindingID) -> some View {
        let connected = isProviderConnected(provider)
        let installed = provider == .antigravity && apiSettingsVM.antigravitySetupStatus == .installed
        let status = if provider == .antigravity {
            apiSettingsVM.antigravitySetupStatus.rawValue.lowercased()
        } else {
            connected ? "connected" : "not connected"
        }
        let detail = if installed {
            "Google Antigravity is installed. Open CLI Providers to check sign-in."
        } else {
            "\(provider.displayName) is \(status). Open CLI Providers to manage it."
        }
        HStack(spacing: fontPreset.scaledClamped(5, max: 8)) {
            Circle()
                .fill(connected ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: fontPreset.scaledClamped(7, max: 10), height: fontPreset.scaledClamped(7, max: 10))
            Text(provider.displayName)
                .font(fontPreset.captionFont)
                .foregroundColor(connected ? .primary : .secondary)
        }
        .padding(.horizontal, fontPreset.scaledClamped(8, max: 12))
        .padding(.vertical, fontPreset.scaledClamped(3, max: 5))
        .background(
            Capsule()
                .fill(connected ? Color.green.opacity(0.12) : Color.secondary.opacity(0.08))
        )
        .hoverTooltip(detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(provider.displayName): \(status)"))
    }

    private func isProviderConnected(_ provider: AgentProviderBindingID) -> Bool {
        switch provider {
        case .claude: apiSettingsVM.isClaudeCodeConnected
        case .codex: apiSettingsVM.isCodexConnected
        case .openCode: apiSettingsVM.isOpenCodeConnected
        case .antigravity: apiSettingsVM.antigravitySetupStatus == .connected
        case .cursor: apiSettingsVM.isCursorConnected
        case .grokBuild: apiSettingsVM.isGrokBuildConnected
        // Devin owns its own auth, so the installed CLI is the connection.
        case .devin: apiSettingsVM.isDevinRuntimeInstalled
        }
    }

    // MARK: - Sub-agent sandbox policy summary

    private var subagentPolicyShortLabel: String {
        switch currentSubagentPolicy {
        case .safeManaged:
            "Safe Managed"
        case .inheritProviderSettings:
            "Inherit Provider"
        case .custom:
            "Custom"
        }
    }

    private var subagentPolicyIconName: String {
        switch currentSubagentPolicy {
        case .safeManaged:
            "checkmark.shield"
        case .inheritProviderSettings:
            "exclamationmark.shield"
        case .custom:
            "slider.horizontal.below.rectangle"
        }
    }

    private var safeManagedSummaryDetail: String {
        switch currentSubagentPolicy {
        case .safeManaged:
            "Sub-agents launched through MCP run with Safe Managed overrides by default."
        case .inheritProviderSettings:
            "Sub-agents inherit your provider-configured permissions, including permissive modes."
        case .custom:
            "Per-provider overrides are active for sub-agents launched through MCP."
        }
    }

    // MARK: - Permissions card (grouped)

    /// Grouped "Agent Permissions" card that combines both scopes — Direct Agents and
    /// Sub-Agents — into a single Overview slot with two sub-links. Replaces the
    /// previous pair of sibling `linkRow`s so the Overview communicates that the
    /// two scopes live under a single Agent Permissions tab while still letting
    /// users deep-link straight into the scope they care about.
    ///
    /// SEARCH-HELPER: Agent Permissions card, Direct Agents sub-link,
    /// Sub-Agents sub-link, grouped permissions overview, Overview permissions card,
    /// two sub links, nested permissions card
    private var agentPermissionsCard: some View {
        VStack(alignment: .leading, spacing: fontPreset.scaledClamped(8, max: 12)) {
            HStack(alignment: .top, spacing: fontPreset.scaledClamped(12, max: 18)) {
                Image(systemName: "lock.shield")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 17))
                    .frame(width: fontPreset.scaledClamped(22, max: 30), alignment: .center)
                    .foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: fontPreset.scaledClamped(2, max: 5)) {
                    Text("Agent Permissions")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))
                        .foregroundColor(.primary)
                    Text("Permission controls for agents you run directly, plus the sandbox policy for sub-agents launched through MCP.")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: fontPreset.scaledClamped(10, max: 14))
            }

            // Sub-links. Indented beneath the parent icon column so the
            // hierarchy reads at a glance, with a subtle divider between
            // the two scopes to emphasize "two links, one parent".
            VStack(spacing: 0) {
                permissionsSubLinkRow(
                    icon: "person.crop.circle.badge.checkmark",
                    title: "Direct Agents",
                    detail: "Claude Bash, Codex sandbox, ACP session mode, and MCP strict mode for agents you run directly from RepoPrompt.",
                    scope: .directAgents
                )
                Divider()
                    .padding(.leading, fontPreset.scaledClamped(24, max: 34))
                permissionsSubLinkRow(
                    icon: subagentPolicyIconName,
                    title: "Sub-Agents (\(subagentPolicyShortLabel))",
                    detail: safeManagedSummaryDetail,
                    scope: .subagents
                )
            }
            .padding(.leading, fontPreset.scaledClamped(34, max: 48))
        }
        .padding(.vertical, fontPreset.scaledClamped(6, max: 10))
    }

    /// Single sub-link row inside the grouped Agent Permissions card. Behaves like
    /// `linkRow` — navigates to the Agent Permissions tab and posts the scope
    /// notification on the next main-queue tick so the destination view's
    /// `.onReceive` subscriber is listening when we deliver the scope.
    private func permissionsSubLinkRow(
        icon: String,
        title: String,
        detail: String,
        scope: AgentPermissionSettingsScope
    ) -> some View {
        Button {
            onNavigate?(.agentPermissions)
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .setAgentPermissionsScope,
                    object: nil,
                    userInfo: ["scope": scope.rawValue]
                )
            }
        } label: {
            HStack(alignment: .top, spacing: fontPreset.scaledClamped(10, max: 14)) {
                Image(systemName: icon)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                    .frame(width: fontPreset.scaledClamped(18, max: 24), alignment: .center)
                    .foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: fontPreset.scaledClamped(2, max: 4)) {
                    Text(title)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .semibold))
                        .foregroundColor(.primary)
                    Text(detail)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: fontPreset.scaledClamped(6, max: 10))
                Image(systemName: "chevron.right")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .semibold))
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, fontPreset.scaledClamped(5, max: 9))
            .padding(.horizontal, fontPreset.scaledClamped(2, max: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(onNavigate == nil)
    }

    // MARK: - Link row helper

    /// Single "card" row that deep-links to a settings tab. Permission-scope
    /// deep-linking lives in `permissionsSubLinkRow` inside the grouped Agent
    /// Permissions card — keeping that logic in one place avoids two slightly
    /// different routing paths drifting if the notification pattern changes.
    private func linkRow(
        icon: String,
        title: String,
        detail: String,
        tab: SettingsTab
    ) -> some View {
        Button {
            onNavigate?(tab)
        } label: {
            HStack(alignment: .top, spacing: fontPreset.scaledClamped(12, max: 18)) {
                Image(systemName: icon)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 17))
                    .frame(width: fontPreset.scaledClamped(22, max: 30), alignment: .center)
                    .foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: fontPreset.scaledClamped(2, max: 5)) {
                    Text(title)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))
                        .foregroundColor(.primary)
                    Text(detail)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: fontPreset.scaledClamped(10, max: 14))
                Image(systemName: "chevron.right")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, fontPreset.scaledClamped(6, max: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(onNavigate == nil)
    }
}

private struct AgentFollowUpBehaviorDescription: View {
    let behavior: AgentFollowUpBehavior
    let font: Font
    private let shortcutDisplay = GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay

    private var summaryText: String {
        guard shortcutDisplay.shortcutsEnabled else {
            return behavior == .queue
                ? "Return queues a follow-up. Enable keyboard shortcuts to use Tab or the alternate action."
                : "Return sends immediately when steering is available. Enable keyboard shortcuts to queue with Tab."
        }
        let alternateKey = shortcutDisplay.localLabel(for: .queueMessage)
        switch behavior {
        case .steer:
            let alternate = alternateKey.isEmpty ? "Tab" : "Tab or \(alternateKey)"
            return "Return steers the active turn when supported. Press \(alternate) to queue a follow-up instead."
        case .queue:
            let alternate = alternateKey.isEmpty
                ? "Use Send now on a queued item to steer when supported."
                : "Press \(alternateKey) (or Send now on a queued item) to steer when supported."
            return "Return queues your message until the current turn finishes. \(alternate)"
        }
    }

    var body: some View {
        Text(summaryText)
            .font(font)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
