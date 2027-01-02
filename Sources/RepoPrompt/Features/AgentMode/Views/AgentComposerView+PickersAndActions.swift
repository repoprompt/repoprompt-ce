import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

//
//  AgentInputBar.swift
//  RepoPrompt
//
//  Input bar for Agent Mode with shared send/cancel controls.
//  Uses ComposerChrome for the floating bubble container.
//

import AppKit
import RepoPromptInstrumentation
import SwiftUI
import UniformTypeIdentifiers

extension AgentComposerView {
    // MARK: - Agent Pickers

    var automaticRouterTargetChip: some View {
        let serviceName = props.automaticRouterServiceName
        return Button {
            openAgentDecisionsSettings(section: .modelRouter)
        } label: {
            accentChipLabel(
                icon: "arrow.triangle.branch",
                title: serviceName.map { "Model Router · \($0)" } ?? "Model Router",
                iconWeight: .medium
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Model Router")
        .accessibilityValue(serviceName.map { "Using \($0)" } ?? "On")
        .hoverTooltip("Model Router asks \(serviceName ?? "the selected service") to choose a model and reasoning effort for this new task. Click to open Model Router settings.")
        .fixedSize(horizontal: true, vertical: false)
    }

    func automaticEffortChip(serviceName: String) -> some View {
        Button {
            openAgentDecisionsSettings(section: .autoEffort)
        } label: {
            accentChipLabel(icon: "gauge.open.with.lines.needle.33percent", title: "Auto Effort · \(serviceName)")
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Auto Effort")
        .accessibilityValue("Using \(serviceName)")
        .hoverTooltip("Auto Effort uses \(serviceName) before eligible turns; otherwise, your current effort applies. Click to open Auto Effort settings.")
        .fixedSize(horizontal: true, vertical: false)
    }

    func effortPickerLabel(_ manualDisplayName: String) -> some View {
        Text(manualDisplayName)
            .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
            .foregroundColor(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(pickerChipColor)
            .cornerRadius(4)
    }

    enum LayoutMetrics {
        static let providerChipMaxWidth: CGFloat = 250
    }

    var providerChipMaxWidth: CGFloat {
        fontPreset.scaledClamped(LayoutMetrics.providerChipMaxWidth, max: 340)
    }

    var approvalPopoverWidth: CGFloat {
        fontPreset.scaledClamped(280, max: 380)
    }

    var codexToolsPopoverWidth: CGFloat {
        fontPreset.scaledClamped(300, max: 400)
    }

    var claudeToolsPopoverWidth: CGFloat {
        fontPreset.scaledClamped(280, max: 380)
    }

    var pickerChipColor: Color {
        Color.secondary.opacity(0.1)
    }

    var providerChipTitle: String {
        let modelDisplayName = props.selectedModelDisplayName
        let truncatedModelName = String.truncateModelName(
            modelDisplayName,
            maxLength: 28
        )
        return "\(props.selectedAgent.displayName) · \(truncatedModelName)"
    }

    var isSelectedCodexSpeedTier: Bool {
        AgentModelSelectionWarningVisuals.showsWarning(
            agent: props.selectedAgent,
            rawModel: props.selectedModelRaw
        )
    }

    func providerChipTooltip(isLocked: Bool, lockedMessage: String?) -> String {
        let baseTooltip: String = if modelControlsDisabled {
            modelControlsDisabledTooltip
        } else if isLocked {
            lockedMessage ?? "This chat is limited to this agent family."
        } else {
            "Choose agent and model"
        }
        guard isSelectedCodexSpeedTier else { return baseTooltip }
        return "\(baseTooltip)\n\(AgentModelSelectionWarningVisuals.tooltip(agent: props.selectedAgent, rawModel: props.selectedModelRaw))"
    }

    var connectAgentProvidersButton: some View {
        Button(action: actions.openCLIProvidersSettings) {
            accentChipLabel(icon: "terminal", title: "Connect CLI Providers")
        }
        .buttonStyle(.plain)
        .hoverTooltip("Open Settings to connect Claude Code, Codex, OpenCode, or Grok Build for Agent Mode")
        .fixedSize(horizontal: true, vertical: false)
    }

    func accentChipLabel(icon: String, title: String, iconWeight: Font.Weight = .regular) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: iconWeight))
            Text(title)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
        }
        .foregroundColor(.accentColor)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.accentColor.opacity(0.10))
        .cornerRadius(6)
    }

    func openAgentDecisionsSettings(section: SettingsWindowCoordinator.AgentDecisionsSection) {
        NotificationCenter.default.post(
            name: .showModelRouterSettingsTab,
            object: nil,
            userInfo: [
                "windowID": windowID,
                "agentDecisionsSection": section
            ]
        )
    }

    @ViewBuilder
    var agentProviderModelPicker: some View {
        let isLocked = false
        let lockedMessage: String? = nil
        StableMenuButton(
            items: agentProviderModelMenuItems,
            triggerStyle: .plain,
            onOpen: captureModelMenuSnapshot
        ) {
            HStack(spacing: 4) {
                Image(systemName: props.selectedAgent.iconName)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                if isSelectedCodexSpeedTier {
                    AgentModelSpeedIcon(
                        agent: props.selectedAgent, rawModel: props.selectedModelRaw,
                        font: fontPreset.swiftUIFont(sizeAtNormal: 9, weight: .semibold)
                    )
                }
                Text(providerChipTitle)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if isLocked {
                    Image(systemName: "lock.fill")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 9))
                }
                Image(systemName: "chevron.down")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 8, weight: .semibold))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: providerChipMaxWidth, alignment: .leading)
            .foregroundColor(isSelectedCodexSpeedTier ? AgentModelSelectionWarningVisuals.color(agent: props.selectedAgent, rawModel: props.selectedModelRaw) : .primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .hoverTooltip(providerChipTooltip(isLocked: isLocked, lockedMessage: lockedMessage))
        .frame(maxWidth: providerChipMaxWidth, alignment: .leading)
        .fixedSize(horizontal: true, vertical: false)
    }

    func agentProviderModelMenuItems() -> [StableMenuItem] {
        var items: [StableMenuItem] = []
        items.append(.header("Model"))
        for agent in props.availableAgents {
            let canSelectAgent = actions.canSelectAgentInCurrentChat(agent)
            let modelItems = inputBarModelMenuItems(for: agent)
            items.append(.submenu(agent.displayName, imageSystemName: canSelectAgent ? nil : "arrow.left.arrow.right", items: modelItems))
        }
        AgentProviderSettingsMenuAction.appendStableMenuItem(
            to: &items,
            windowID: windowID,
            availableAgents: props.availableAgents
        )
        return items
    }

    func inputBarModelMenuItems(for agent: AgentProviderKind) -> [StableMenuItem] {
        if actions.submitDraft != nil, props.canUseLinkedAgentSession, agent != props.selectedAgent {
            return [.message("Change provider in workspace")]
        }
        let options = inputBarModelOptions(for: agent)
        if options.isEmpty {
            return [.action("Use \(agent.displayName)", isEnabled: true, imageSystemName: agent.iconName) {
                actions.selectAgentModel(agent, "")
            }]
        }
        if agent == .cursor, actions.submitDraft == nil {
            return AgentModelStableMenuItems.cursorModelItems(
                options: options,
                selectedModelRaw: props.selectedAgent == .cursor ? ((try? CursorAIModelCatalog.ModelSpecifier(raw: props.selectedModelRaw).baseModelRaw) ?? props.selectedModelRaw) : "",
                selections: props.acpModelParameterControls.filter { $0.providerID == .cursor }.compactMap {
                    guard let savedValueRaw = $0.savedValueRaw else { return nil }
                    return ACPModelParameterSelection(
                        providerID: .cursor,
                        baseModelRaw: $0.baseModelRaw,
                        kind: $0.kind,
                        configID: $0.configID,
                        valueRaw: savedValueRaw
                    )
                },
                onSelectModel: { model in
                    if actions.reviewAgentModel(.cursor, model.rawValue, nil) { return }
                    guard !modelControlsDisabled, actions.canMutateCursorModel(props.currentTabID), actions.canSelectAgentInCurrentChat(.cursor) else { return }
                    actions.selectAgentModel(.cursor, model.rawValue)
                },
                onSelectParameter: { model, parameter in
                    if actions.reviewAgentModel(.cursor, model.rawValue, .select(parameter)) { return }
                    guard !modelControlsDisabled, actions.canMutateCursorModel(props.currentTabID), actions.canSelectAgentInCurrentChat(.cursor) else { return }
                    if props.selectedAgent != .cursor || (try? CursorAIModelCatalog.ModelSpecifier(raw: props.selectedModelRaw).baseModelRaw) != model.rawValue {
                        actions.selectAgentModel(.cursor, model.rawValue)
                    }
                    actions.selectACPModelParameter(parameter, nil)
                },
                onClearParameter: { model, identity in
                    if actions.reviewAgentModel(.cursor, model.rawValue, .clear(identity)) { return }
                    guard !modelControlsDisabled, actions.canMutateCursorModel(props.currentTabID), actions.canSelectAgentInCurrentChat(.cursor) else { return }
                    if props.selectedAgent != .cursor || (try? CursorAIModelCatalog.ModelSpecifier(raw: props.selectedModelRaw).baseModelRaw) != model.rawValue {
                        actions.selectAgentModel(.cursor, model.rawValue)
                    }
                    actions.clearCursorModelParameter(identity)
                }
            )
        }
        if agent == .devin {
            return DevinModelCatalog.current.menuGroups(for: options).flatMap { group -> [StableMenuItem] in
                guard group.rendersAsSubmenu else {
                    return group.entries.map { inputBarModelMenuItem(agent: agent, model: $0.option) }
                }
                return [.submenu(group.displayName, items: group.entries.map {
                    inputBarModelMenuItem(agent: agent, model: $0.option, title: $0.effortDisplayName)
                })]
            }
        }
        guard agent == .openCode else {
            return options.map { inputBarModelMenuItem(agent: agent, model: $0) }
        }
        return AgentModelCatalog.openCodeMenu(for: options).providerGroups.flatMap { providerGroup -> [StableMenuItem] in
            let modelItems = providerGroup.groups.map { inputBarOpenCodeModelMenuItem(agent: agent, group: $0) }
            guard providerGroup.rendersAsSubmenu else { return modelItems }
            return [.submenu(providerGroup.displayName, items: modelItems)]
        }
    }

    func inputBarOpenCodeModelMenuItem(agent: AgentProviderKind, group: AgentModelCatalog.OpenCodeMenuGroup) -> StableMenuItem {
        if group.rendersAsSubmenu {
            return StableMenuItem.submenu(
                group.modelDisplayName,
                items: group.options.map { menuOption in
                    inputBarModelMenuItem(agent: agent, model: menuOption.option, title: menuOption.displayName)
                }
            )
        }
        if let menuOption = group.options.first {
            return inputBarModelMenuItem(agent: agent, model: menuOption.option, title: menuOption.displayName)
        }
        return .separator
    }

    func inputBarModelMenuItem(agent: AgentProviderKind, model: AgentModelOption, title: String? = nil) -> StableMenuItem {
        let isSelected = props.selectedAgent == agent && AgentModelCatalog.modelOptionIsSelected(
            optionRaw: model.rawValue,
            selectedRaw: props.selectedModelRaw,
            agentKind: agent
        )
        return StableMenuItem.action(
            title ?? model.displayName,
            isEnabled: true,
            isSelected: isSelected,
            imageSystemName: AgentModelSelectionWarningVisuals.stableMenuImageSystemName(agent: agent, rawModel: model.rawValue),
            style: AgentModelSelectionWarningVisuals.stableMenuStyle(agent: agent, rawModel: model.rawValue)
        ) {
            actions.selectAgentModel(agent, model.rawValue)
        }
    }

    func inputBarModelOptions(for agent: AgentProviderKind) -> [AgentModelOption] {
        let sourceOptions: [AgentModelOption]
        let includeClaudeEffortVariants = !agent.usesClaudeTooling
        if let snapshot = modelMenuSnapshotByAgent?[agent] {
            sourceOptions = snapshot
        } else {
            sourceOptions = actions.modelOptions(agent, includeClaudeEffortVariants)
        }
        let filtered = sourceOptions.filter { !$0.isPlaceholderDefault }
        return filtered.isEmpty ? sourceOptions : filtered
    }

    @MainActor
    func captureModelMenuSnapshot() {
        modelMenuSnapshotReleaseTask?.cancel()
        var snapshot: [AgentProviderKind: [AgentModelOption]] = [:]
        for agent in props.availableAgents {
            snapshot[agent] = actions.modelOptions(agent, !agent.usesClaudeTooling)
        }
        modelMenuSnapshotByAgent = snapshot
        modelMenuSnapshotReleaseTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            modelMenuSnapshotByAgent = nil
            modelMenuSnapshotReleaseTask = nil
        }
    }

    @ViewBuilder
    var reasoningEffortPicker: some View {
        if props.manualEffortControl == .codex {
            let efforts = actions.reasoningEffortOptionsForCurrentSelection()
            Menu {
                ForEach(efforts, id: \.rawValue) { effort in
                    Button {
                        actions.selectReasoningEffort(effort)
                    } label: {
                        HStack {
                            Text(effort.displayName)
                            if props.selectedReasoningEffortRaw == effort.rawValue {
                                Spacer()
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                effortPickerLabel(props.selectedReasoningEffortDisplayName)
            }
            .menuStyle(.borderlessButton)
            .disabled(efforts.isEmpty || modelControlsDisabled)
            .opacity(modelControlsDisabled ? 0.55 : 1.0)
            .hoverTooltip(modelControlsDisabled ? modelControlsDisabledTooltip : "Codex reasoning effort")
            .fixedSize()
        }
    }

    var acpModelParameterPickers: some View {
        ForEach(props.acpModelParameterControls) { control in
            Menu {
                ForEach(control.choices, id: \.rawValue) { choice in
                    Button {
                        actions.selectACPModelParameter(
                            ACPModelParameterSelection(
                                providerID: control.providerID,
                                baseModelRaw: control.baseModelRaw,
                                kind: control.kind,
                                configID: control.configID,
                                valueRaw: choice.rawValue
                            ),
                            control.openCodeDiscoveryKey
                        )
                    } label: {
                        HStack {
                            Text(choice.displayName)
                            if choice.rawValue == control.selectedValueRaw {
                                Spacer()
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(control.selectedDisplayName)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                }
                .foregroundColor(
                    control.isSavedValueUnavailable || (
                        control.kind == .speed
                            && control.selectedDisplayName.caseInsensitiveCompare("fast") == .orderedSame
                    )
                        ? .orange
                        : .secondary
                )
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(pickerChipColor)
                .cornerRadius(4)
            }
            .menuStyle(.borderlessButton)
            .accessibilityLabel(Text(control.accessibilityLabel))
            .accessibilityValue(Text(control.accessibilityValue))
            .disabled(modelControlsDisabled || control.choices.isEmpty)
            .opacity(modelControlsDisabled ? 0.55 : 1.0)
            .hoverTooltip(modelControlsDisabled ? modelControlsDisabledTooltip : control.tooltip)
            .fixedSize()
        }
    }

    @ViewBuilder
    var claudeEffortPicker: some View {
        if props.manualEffortControl == .claude,
           let claudeTools = props.providerControls?.claudeTools
        {
            let efforts = AgentModelCatalog.supportedClaudeEfforts(
                forSelectedModelRaw: props.selectedModelRaw,
                agentKind: props.selectedAgent
            )
            Menu {
                ForEach(efforts, id: \.rawValue) { level in
                    Button {
                        actions.setClaudeEffortLevel(level)
                    } label: {
                        HStack {
                            Text(level.displayName)
                            if claudeTools.effortLevel == level {
                                Spacer()
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                effortPickerLabel(claudeTools.effortLevel.displayName)
            }
            .menuStyle(.borderlessButton)
            .disabled(modelControlsDisabled || efforts.isEmpty)
            .opacity(modelControlsDisabled ? 0.55 : 1.0)
            .fixedSize()
            .hoverTooltip(modelControlsDisabled ? modelControlsDisabledTooltip : "Claude effort level")
        }
    }

    var toolsButtonLabel: some View {
        HStack(spacing: 4) {
            Image(systemName: "slider.horizontal.3")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
            Text("Tools")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
            Image(systemName: "chevron.down")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 8, weight: .semibold))
        }
        .foregroundColor(.primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    var codexToolsButton: some View {
        if props.selectedAgent == .codexExec {
            toolsButtonLabel
                .onTapGesture {
                    guard !isCodexRunActive else { return }
                    showCodexToolsPopover.toggle()
                }
                .popover(isPresented: $showCodexToolsPopover, arrowEdge: .bottom) {
                    codexToolsPopoverContent
                }
                .opacity(isCodexRunActive ? 0.4 : 1.0)
                .hoverTooltip(isCodexRunActive ? "Tool controls locked during active run" : "Configure Codex tools & MCP servers")
                .fixedSize()
        }
    }

    @ViewBuilder
    var claudeToolsButton: some View {
        if props.selectedAgent.usesClaudeTooling {
            toolsButtonLabel
                .onTapGesture {
                    showClaudeToolsPopover.toggle()
                }
                .popover(isPresented: $showClaudeToolsPopover, arrowEdge: .bottom) {
                    claudeToolsPopoverContent
                }
                .hoverTooltip("Configure Claude tools")
                .fixedSize()
        }
    }

    var permissionChipIconName: String {
        permissionBinding?.iconName ?? "shield"
    }

    var permissionChipDisplayName: String {
        permissionBinding?.displayName ?? "Default"
    }

    var permissionChipIsWarning: Bool {
        permissionBinding?.isWarning ?? false
    }

    @ViewBuilder
    var approvalPopoverChip: some View {
        let warn = permissionChipIsWarning
        Button {
            showPermissionPopover.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: permissionChipIconName)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                Text("Permissions · \(permissionChipDisplayName)")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 8, weight: .semibold))
            }
            .foregroundColor(warn ? .orange : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .hoverTooltip("Permissions & approval settings")
        .popover(isPresented: $showPermissionPopover, arrowEdge: .bottom) {
            approvalPopoverContent
        }
    }

    @ViewBuilder
    var managedPermissionInfoBlock: some View {
        if let reason = permissionBinding?.externallyManagedReason {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "info.circle")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(reason)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
            .background(Color.secondary.opacity(0.08))
            .cornerRadius(6)
        }
    }

    var approvalPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Permissions")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))
                .padding(.bottom, 2)

            managedPermissionInfoBlock

            VStack(alignment: .leading, spacing: 6) {
                Text("Sandbox Level")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                if let permissionBinding {
                    ForEach(permissionBinding.options) { option in
                        permissionRow(
                            title: option.title,
                            icon: option.iconName,
                            isSelected: option.isSelected,
                            disabled: !option.isEnabled
                        ) {
                            actions.setProviderPermissionLevel(option.id)
                        }
                    }

                    if let detailText = permissionBinding.options.first(where: { $0.isSelected })?.detailText,
                       !detailText.isEmpty
                    {
                        Text(detailText)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                            .foregroundStyle(permissionBinding.isWarning ? .orange : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("Permission settings are unavailable until a session is active.")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            Toggle(isOn: Binding(
                get: { props.autoEditEnabled },
                set: { actions.setAutoEditEnabled($0) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto Edit")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .medium))
                    Text("Apply file edits without approval")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(permissionControlsDisabled)
        }
        .padding(14)
        .frame(width: approvalPopoverWidth)
    }

    func permissionRow(
        title: String,
        icon: String,
        isSelected: Bool,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                    .frame(width: fontPreset.scaledClamped(16, max: 22))
                Text(title)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                Spacer()
                if isSelected {
                    agentSelectionCheckmark(fontPreset: fontPreset)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .foregroundStyle(disabled ? .tertiary : .primary)
    }

    @ViewBuilder
    var codexToolsPopoverContent: some View {
        if let codexTools = props.providerControls?.codexTools {
            Form {
                if isCodexRunActive {
                    Section {
                        HStack(spacing: 6) {
                            Image(systemName: "lock.fill")
                                .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                            Text("Tool settings are locked during an active run")
                                .font(fontPreset.captionFont)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Section {
                    Toggle("Bash", isOn: Binding(
                        get: { codexTools.bashToolEnabled },
                        set: { newValue in
                            actions.applyCodexToolSettingMutation(.bashTool(enabled: newValue))
                        }
                    ))

                    Toggle("Search", isOn: Binding(
                        get: { codexTools.searchToolEnabled },
                        set: { newValue in
                            actions.applyCodexToolSettingMutation(.searchTool(enabled: newValue))
                        }
                    ))

                    Toggle("Goals", isOn: Binding(
                        get: { codexTools.goalSupportEnabled },
                        set: { newValue in
                            actions.applyCodexToolSettingMutation(.goalSupport(enabled: newValue))
                        }
                    ))
                    .hoverTooltip("Codex /goal support is enabled by default. Turn this off to stop RepoPrompt from enabling features.goals for Codex app-server launch and thread config.")

                    Toggle("Reasoning Summaries", isOn: Binding(
                        get: { codexTools.reasoningSummariesEnabled },
                        set: { newValue in
                            actions.applyCodexToolSettingMutation(.reasoningSummaries(enabled: newValue))
                        }
                    ))
                    .hoverTooltip("Controls model_reasoning_summary for Codex Agent Mode app-server thread start/resume. Off sends none; on sends auto.")

                    Toggle("Local Memories", isOn: Binding(
                        get: { codexTools.memoriesEnabled },
                        set: { newValue in
                            actions.applyCodexToolSettingMutation(.memories(enabled: newValue))
                        }
                    ))
                    .hoverTooltip("Let Codex generate and reuse local memories across Agent Mode chats. Generation may perform model-backed background or startup work and use Codex quota. A new or restarted Codex session may be required.")
                } header: {
                    Text("Tools")
                }

                Section {
                    if codexTools.mcpServerEntries.isEmpty {
                        Text("No servers in RepoPrompt's isolated Codex config")
                            .foregroundStyle(.tertiary)
                    } else {
                        ForEach(codexTools.mcpServerEntries, id: \.normalizedName) { entry in
                            let isRepoPromptServer = entry.normalizedName.compare(MCPIntegrationHelper.repoPromptMCPServerName, options: .caseInsensitive) == .orderedSame
                            Toggle(
                                isOn: Binding(
                                    get: {
                                        codexTools.mcpServerStatesByNormalizedName[normalizedServerToggleKey(entry.normalizedName)] ?? isRepoPromptServer
                                    },
                                    set: { newValue in
                                        actions.applyCodexToolSettingMutation(
                                            .mcpServer(normalizedName: entry.normalizedName, enabled: newValue)
                                        )
                                    }
                                )
                            ) {
                                HStack(spacing: 4) {
                                    Text(entry.normalizedName)
                                    if isRepoPromptServer {
                                        Text("(required)")
                                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                            }
                            .disabled(isRepoPromptServer)
                        }
                    }
                } header: {
                    Text("MCP Servers")
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(width: codexToolsPopoverWidth)
            .disabled(isCodexRunActive)
        } else {
            Text("Codex tool settings are unavailable until a session is active.")
                .font(fontPreset.captionFont)
                .foregroundStyle(.secondary)
                .padding(14)
                .frame(width: codexToolsPopoverWidth)
        }
    }

    @ViewBuilder
    var claudeToolsPopoverContent: some View {
        if let claudeTools = props.providerControls?.claudeTools {
            Form {
                ClaudeToolSettingsActiveRunNotice(
                    isVisible: props.selectedAgent.usesClaudeTooling && props.runState.isActive,
                    fontPreset: fontPreset
                )

                Section {
                    Toggle("Bash", isOn: Binding(
                        get: { claudeTools.bashToolEnabled },
                        set: { newValue in
                            actions.applyClaudeToolSettingMutation(.bashTool(enabled: newValue))
                        }
                    ))
                } header: {
                    Text("Tools")
                }

                Section {
                    Toggle("RepoPrompt Only", isOn: Binding(
                        get: { claudeTools.mcpStrictModeEnabled },
                        set: { newValue in
                            actions.applyClaudeToolSettingMutation(.mcpStrictMode(enabled: newValue))
                        }
                    ))
                } header: {
                    Text("MCP Servers")
                } footer: {
                    Text(
                        claudeTools.mcpStrictModeEnabled
                            ? "Only RepoPrompt MCP is active. Other MCP servers are ignored."
                            : "Other MCP servers from your Claude config will also be loaded."
                    )
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                    .foregroundStyle(.secondary)
                }

                Section {
                    Toggle("Lazy Tool Loading", isOn: Binding(
                        get: { claudeTools.toolSearchEnabled },
                        set: { newValue in
                            actions.applyClaudeToolSettingMutation(.toolSearch(enabled: newValue))
                        }
                    ))
                } header: {
                    Text("Tool Search")
                } footer: {
                    Text(
                        claudeTools.toolSearchEnabled
                            ? "Claude searches for each tool before using it. Uses less context but adds latency."
                            : "All tools are preloaded into context. Faster but uses more tokens."
                    )
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                    .foregroundStyle(.secondary)
                }

                Section {
                    Picker(selection: Binding(
                        get: { claudeTools.agentModePromptDelivery },
                        set: { newValue in
                            actions.applyClaudeToolSettingMutation(
                                .agentModePromptDelivery(delivery: newValue)
                            )
                        }
                    )) {
                        ForEach(ClaudeAgentToolPreferences.AgentModePromptDelivery.allCases, id: \.rawValue) { delivery in
                            Text(delivery.displayName).tag(delivery)
                        }
                    } label: {
                        EmptyView()
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                } header: {
                    Text("Sys Prompt Packaging")
                } footer: {
                    Text(claudeTools.agentModePromptDelivery.detailText)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(width: claudeToolsPopoverWidth)
        } else {
            Text("Claude tool settings are unavailable until a session is active.")
                .font(fontPreset.captionFont)
                .foregroundStyle(.secondary)
                .padding(14)
                .frame(width: claudeToolsPopoverWidth)
        }
    }

    // MARK: - Actions

    func sendRepromptOriginal(expectedID: UUID) {
        guard let operation = repromptViewModel?.repromptOperation, operation.id == expectedID,
              let tabID = currentTabID, operation.sourceTabID == tabID else { return }
        operation.useOriginal()
        guard operation.phase == .completed else { return }
        loadDraftFromSession(for: tabID)
        submitMessage(rawDraftSnapshot: localInputText, restoreFocus: true)
    }

    func undoRepromptDraft(expectedID: UUID?) {
        guard let expectedID, let viewModel = repromptViewModel, let operation = viewModel.repromptOperation,
              operation.id == expectedID, viewModel.currentTabID == operation.sourceTabID,
              operation.validate() else { return }
        // Flush a last keystroke even if SwiftUI's onChange has not run yet.
        if let tabID = currentTabID {
            actions.storeDraft(tabID, localInputText, acknowledgedDraftRestorationSequenceByTab[tabID] ?? 0)
        }
        repromptViewModel?.undoReprompt()
    }

    func repromptAgain() -> Bool {
        retireUnownedSubmissionLatch()
        if repromptViewModel?.repromptOperation?.phase.isBusy == true || isSubmissionPending { return true }
        guard props.canSendWithCurrentProvider,
              let target = renderedSubmitTarget, let repromptViewModel else { return false }
        guard let native = nativeComposerEditor.snapshot(matching: AnyHashable(target.tabID)), !native.hasMarkedText else { return true }
        setLocalInputText(native.text)
        actions.storeDraft(target.tabID, localInputText, acknowledgedDraftRestorationSequenceByTab[target.tabID] ?? 0)
        return repromptViewModel.requestComposerRepromptAgain(target: target, text: localInputText)
    }

    func sendMessage() {
        guard let tabID = currentTabID,
              let native = nativeComposerEditor.snapshot(matching: AnyHashable(tabID)), !native.hasMarkedText else { return }
        submitMessage(rawDraftSnapshot: native.text, restoreFocus: true, trigger: .send)
    }

    enum SubmitTrigger {
        case automatic, send, steerOverride
    }

    func submitMessage(rawDraftSnapshot: String, restoreFocus: Bool, trigger: SubmitTrigger = .automatic) {
        retireUnownedSubmissionLatch()
        guard !isSubmissionPending else {
            logViewSubmitRejection(reason: "local_attempt_latched", target: renderedSubmitTarget)
            return
        }
        guard props.canSendWithCurrentProvider else {
            if props.hasAvailableAgentProviders {
                showSteeringUnsupportedNotice(props.unavailableSelectedAgentMessage ?? "Connect this agent provider in Settings before sending.")
            } else {
                actions.openCLIProvidersSettings()
            }
            return
        }
        let trimmed = rawDraftSnapshot.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefersQueue = trigger == .send && actions.submitDraft == nil && repromptPresentation == nil
            && props.followUpAction(
                for: .returnKey, behavior: globalSettings.agentFollowUpBehavior(), shortcutsEnabled: LocalKeyboardShortcut.isEnabled
            ) == .queue
        let hasContent = !trimmed.isEmpty || hasPendingAttachments
        guard hasContent || (prefersQueue && props.hasSelectedWorkflow) else { return }
        if let submitDraft = actions.submitDraft, let tabID = currentTabID {
            draftSubmissionPending = true
            setLocalInputText(rawDraftSnapshot)
            draftSubmittedText = rawDraftSnapshot
            draftSubmittedRevision = submissionLatch.inputRevision
            let noticeRevision = submissionLatch.noticeRevision
            actions.storeDraft(tabID, rawDraftSnapshot, acknowledgedDraftRestorationSequenceByTab[tabID] ?? 0)
            Task { @MainActor in
                let result = await submitDraft(rawDraftSnapshot)
                draftSubmissionPending = false
                guard currentTabID == tabID else { return }
                switch result {
                case .submitted:
                    // Never clear typing that happened while admission or provider dispatch awaited.
                    if localInputText == rawDraftSnapshot {
                        // The independent model owns clearing/restoration and allocation-time
                        // transfer. Its published canonical draft may already contain newer typing.
                        loadDraftFromSession(for: tabID)
                    }
                case let .blocked(message):
                    guard noticeRevision == submissionLatch.noticeRevision else { return }
                    showSteeringUnsupportedNotice(message, blockedSend: true)
                }
            }
            return
        }
        guard let submitTarget = renderedSubmitTarget else {
            logViewSubmitRejection(reason: "view_nil_target", target: props.submitTarget)
            showSteeringUnsupportedNotice(props.submitDisabledReason ?? Self.staleSubmitTargetMessage)
            return
        }
        setLocalInputText(rawDraftSnapshot)
        actions.storeDraft(submitTarget.tabID, rawDraftSnapshot, acknowledgedDraftRestorationSequenceByTab[submitTarget.tabID] ?? 0)
        if prefersQueue, queueComposerSnapshot(submitTarget, text: rawDraftSnapshot, intent: .returnPreference) { return }
        guard hasContent else { return }
        if actions.prepareReprompt(submitTarget, rawDraftSnapshot, trigger != .steerOverride) {
            return
        }
        if trigger == .send, submitTarget.route == .existingAgentSession, hasPendingAttachments || !props.queuedMessages.isEmpty,
           queueComposerSnapshot(submitTarget, text: rawDraftSnapshot, intent: .providerFollowUp) { return }
        guard let attempt = submissionLatch.begin(
            target: submitTarget,
            rawDraftSnapshot: rawDraftSnapshot,
            requiresActiveSteering: trigger == .steerOverride
        ) else {
            logViewSubmitRejection(reason: "local_attempt_latched", target: submitTarget)
            return
        }

        switch actions.send(attempt, trimmed) {
        case let .accepted(submission):
            // The editor only observes this submission after handing off its input.
            setLocalInputText("", isExternalUpdate: true)
            resetTextFieldTrigger.toggle()
            if restoreFocus { composerFocusRestoreRequest = UUID() }
            Task { @MainActor in
                let submissionResult = await submission.value
                let effects = submissionLatch.complete(
                    attempt,
                    result: submissionResult,
                    currentTabID: currentTabID,
                    currentRawDraft: localInputText
                )
                guard effects.matchedAttempt else {
                    logViewSubmitRejection(reason: "stale_completion", target: attempt.target)
                    return
                }
                if effects.shouldClearInput {
                    setLocalInputText("", isExternalUpdate: true)
                    resetTextFieldTrigger.toggle()
                }
                if let blockedMessage = effects.blockedMessage {
                    showSteeringUnsupportedNotice(blockedMessage, blockedSend: true)
                }
            }
        case let .rejected(rejection):
            submissionLatch.cancel(attempt)
            if case .activeAttemptExists = rejection {
                return
            }
            showSteeringUnsupportedNotice(Self.staleSubmitTargetMessage)
        }
    }

    func showSteeringUnsupportedNotice(_ message: String, blockedSend: Bool = false) {
        withAnimation(.easeInOut(duration: 0.15)) {
            submissionLatch.presentNotice(message, for: currentTabID, blockedSend: blockedSend)
        }
    }

    func logViewSubmitRejection(reason: String, target: AgentComposerSubmitTarget?) {
        #if DEBUG
            perfRecorder.event(
                "agent.composer.submit.rejected",
                tabID: currentTabID,
                fields: [
                    "reason": reason,
                    "currentTabID": perfRecorder.shortID(currentTabID),
                    "propsTabID": perfRecorder.shortID(props.currentTabID),
                    "targetTabID": perfRecorder.shortID(target?.tabID),
                    "attemptID": perfRecorder.shortID(submissionLatch.activeAttemptID(for: currentTabID)),
                    "inputRevision": String(submissionLatch.inputRevision),
                    "expectedSubmissionToken": perfRecorder.shortID(target?.expectedSubmissionToken),
                    "expectedSourceAgentSessionID": perfRecorder.shortID(target?.expectedSourceAgentSessionID),
                    "expectedPersistentBindingGeneration": perfRecorder.shortID(target?.expectedPersistentBindingIdentity?.generation),
                    "expectedBindingTransitionGeneration": target.map { String($0.expectedBindingTransitionGeneration) } ?? "nil"
                ]
            )
        #endif
    }

    func cancelRun(_ target: AgentRunCancelTarget) {
        Task {
            await actions.cancelRun(target)
        }
    }

    func canMutateAttachments(tabID: UUID) -> Bool {
        let liveTabID: UUID? = if let repromptViewModel, subject.isCurrent { repromptViewModel.currentTabID }
        else { currentTabID }
        return !pendingSubmissionStore.hasPendingSubmission(tabID: tabID)
            && repromptStore.allowsAttachmentMutation(tabID: tabID, currentTabID: liveTabID)
    }

    func pickFiles() {
        guard canAttachFiles, let tabID = currentTabID, let attach = actions.prepareFileAttachment(tabID) else { return }
        Task { @MainActor in
            let targetWindow = !subject.isCurrent ? NSApp.keyWindow : WindowStatesManager.shared.allWindows.first { $0.windowID == windowID }?.nsWindow
            let urls = await OpenPanelService.shared.pickFiles(
                title: "Choose Files",
                message: "Attach one or more files for the next turn.",
                attachedTo: targetWindow
            )
            await attach(urls)
        }
    }

    func handleFileTagCommitted(_ suggestion: MentionSuggestion) {
        guard suggestion.kind != .model else { return }
        guard let tabID = currentTabID, canMutateAttachments(tabID: tabID) else { return }
        let attachmentDisplayName = AgentFileMentionText.attachmentDisplayName(for: suggestion)
        actions.commitTaggedFile(tabID, suggestion, attachmentDisplayName)
    }

    func removeAttachment(_ attachmentID: UUID) {
        guard let tabID = currentTabID, canMutateAttachments(tabID: tabID) else { return }
        actions.removePendingAttachment(tabID, attachmentID)
    }

    func removeTaggedFileAttachment(_ attachmentID: UUID) {
        guard let tabID = currentTabID, canMutateAttachments(tabID: tabID) else { return }
        let attachment = props.attachments.taggedFileAttachments
            .first(where: { $0.id == attachmentID })
        actions.removeTaggedFile(tabID, attachmentID)
        if let attachment {
            setLocalInputText(
                AgentFileMentionText.removingTaggedMention(
                    displayName: attachment.displayName,
                    relativePath: attachment.relativePath,
                    from: localInputText,
                    isEligibleModel: { id in
                        actions.modelMentionCandidates(props.selectedAgent).contains { $0.compoundID == id }
                    }
                ),
                isExternalUpdate: true
            )
        }
    }

    func handleAttachmentPaste(pasteboard: NSPasteboard) -> Bool {
        guard let tabID = currentTabID, canMutateAttachments(tabID: tabID) else {
            return false
        }
        guard attachmentIntake.shouldConsumePasteAsAttachment(from: pasteboard) else {
            return false
        }
        guard let attach = actions.prepareFileAttachment(tabID) else { return false }
        let prepared = attachmentIntake.preparedAttachments(from: pasteboard)
        guard !prepared.isEmpty else {
            return false
        }
        attachPreparedAttachments(prepared, tabID: tabID, attach: attach)
        return true
    }

    func attachPreparedAttachments(_ prepared: [AgentAttachmentIntake.Prepared], tabID: UUID, attach: @escaping ([URL]) async -> Void) {
        let urls = prepared.map(\.url)
        let intake = attachmentIntake
        let hold = actions.beginAttachmentPaste(tabID)
        Task { @MainActor in
            defer {
                intake.cleanupTemporaryFiles(prepared)
                hold?.cancel()
            }
            guard canMutateAttachments(tabID: tabID) else { return }
            await attach(urls)
        }
    }

    func normalizedServerToggleKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func setLocalInputText(
        _ newValue: String,
        forceRevision: Bool = false,
        isExternalUpdate: Bool = false
    ) {
        if isExternalUpdate {
            externalTextUpdateTick &+= 1
        }
        guard forceRevision || localInputText != newValue else {
            isInputEmpty = newValue.isEmpty
            return
        }
        submissionLatch.advanceInputRevision()
        localInputText = newValue
        isInputEmpty = newValue.isEmpty
    }

    func loadDraftFromSession(for tabID: UUID) {
        isSyncingDraftFromSession = true
        let snapshot = actions.loadDraft(tabID)
        acknowledgedRepromptPublicationsByTab[tabID] = repromptStore.draftPublications[tabID]
        acknowledgedDraftRestorationSequenceByTab[tabID] = snapshot.restorationSequence
        setLocalInputText(
            snapshot.text,
            forceRevision: true,
            isExternalUpdate: true
        )
        DispatchQueue.main.async {
            isSyncingDraftFromSession = false
        }
    }
}
