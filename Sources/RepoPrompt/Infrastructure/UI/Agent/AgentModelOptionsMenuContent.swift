import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptSettingsCore
import SwiftUI

enum AgentModelSelectionWarningVisuals {
    static let iconSystemName = "bolt.fill"
    static let warningTooltip = "Fast Codex model selected: uses your usage limits about 2× faster."
    static let warningColor = Color.orange

    static func showsWarning(agent: AgentProviderKind, rawModel: String?) -> Bool {
        agent == .codexExec && (
            CodexServiceTierVariantCatalog.isFastVariant(rawModel: rawModel)
                || isUltrafast(agent: agent, rawModel: rawModel)
        )
    }

    static func isUltrafast(agent: AgentProviderKind, rawModel: String?) -> Bool {
        agent == .codexExec && CodexModelSpecifier(raw: rawModel).appServerServiceTierParam
            == CodexServiceTierVariantCatalog.ultrafastServiceTier
    }

    static func color(agent: AgentProviderKind, rawModel: String?) -> Color {
        isUltrafast(agent: agent, rawModel: rawModel) ? .purple : warningColor
    }

    static func tooltip(agent: AgentProviderKind, rawModel: String?) -> String {
        isUltrafast(agent: agent, rawModel: rawModel) ? "Ultrafast Codex model selected." : warningTooltip
    }

    static func stableMenuImageSystemName(agent: AgentProviderKind, rawModel: String?) -> String? {
        showsWarning(agent: agent, rawModel: rawModel) ? iconSystemName : nil
    }

    static func stableMenuStyle(agent: AgentProviderKind, rawModel: String?) -> StableMenuItemStyle {
        if isUltrafast(agent: agent, rawModel: rawModel) { return .tinted(.systemPurple) }
        return showsWarning(agent: agent, rawModel: rawModel) ? .warning : .normal
    }

    static func codexGroupShowsWarning(_ group: AgentModelCatalog.CodexMenuGroup) -> Bool {
        showsWarning(agent: .codexExec, rawModel: group.baseModelID) ||
            group.options.contains { showsWarning(agent: .codexExec, rawModel: $0.rawValue) }
    }
}

struct AgentModelSpeedIcon: View {
    let agent: AgentProviderKind
    let rawModel: String
    var font: Font = .caption

    var body: some View {
        Image(systemName: AgentModelSelectionWarningVisuals.iconSystemName)
            .font(font)
            .foregroundStyle(AgentModelSelectionWarningVisuals.color(agent: agent, rawModel: rawModel))
            .accessibilityHidden(true)
    }
}

struct AgentModelSelectionSummaryLabel: View {
    let agentKind: AgentProviderKind
    let rawModel: String
    let title: String
    var iconFont: Font = .caption

    var body: some View {
        let showsWarning = AgentModelSelectionWarningVisuals.showsWarning(agent: agentKind, rawModel: rawModel)
        HStack(spacing: 4) {
            if showsWarning {
                AgentModelSpeedIcon(agent: agentKind, rawModel: rawModel, font: iconFont)
            }
            if showsWarning {
                Text(title)
                    .foregroundStyle(AgentModelSelectionWarningVisuals.color(agent: agentKind, rawModel: rawModel))
            } else {
                Text(title)
            }
        }
    }
}

/// Reusable menu content for agent model selection.
/// For Codex and OpenCode, renders nested groups: base model -> variant/reasoning level.
struct AgentModelOptionsMenuContent: View {
    let agentKind: AgentProviderKind
    let options: [AgentModelOption]
    let selectedAgent: AgentProviderKind
    let selectedModelRaw: String
    let onSelect: (AgentProviderKind, AgentModelOption) -> Void

    var body: some View {
        if agentKind == .codexExec {
            let codexMenu = AgentModelCatalog.codexMenu(for: options)
            if let defaultOption = codexMenu.defaultOption {
                modelOptionButton(defaultOption)
            }
            ForEach(codexMenu.groups) { group in
                Menu {
                    ForEach(group.options, id: \.rawValue) { option in
                        modelOptionButton(option)
                    }
                } label: {
                    warningAwareMenuLabel(
                        title: group.displayName,
                        showsWarning: AgentModelSelectionWarningVisuals.codexGroupShowsWarning(group),
                        rawModel: group.baseModelID
                    )
                }
            }
        } else if agentKind.usesClaudeTooling {
            let claudeMenu = AgentModelCatalog.claudeMenu(for: options, agentKind: agentKind)
            if let defaultOption = claudeMenu.defaultOption {
                modelOptionButton(defaultOption)
            }
            ForEach(claudeMenu.groups) { group in
                if group.rendersAsSubmenu {
                    Menu(group.displayName) {
                        ForEach(group.options, id: \.rawValue) { option in
                            modelOptionButton(option, title: claudeEffortMenuTitle(for: option))
                        }
                    }
                } else if let option = group.options.first {
                    modelOptionButton(option)
                }
            }
        } else if agentKind == .cursor {
            ForEach(options, id: \.rawValue) { option in
                if let definition = ACPModelParameterResolver.parameterSet(providerID: .cursor, selectedModelRaw: option.rawValue)?.definition(kind: .thinking) {
                    Menu(option.displayName) {
                        modelOptionButton(option, title: "Use Runtime Default")
                        ForEach(definition.choices, id: \.rawValue) { choice in
                            if let effortOption = AgentModelCatalog.cursorEffortOption(option, configID: definition.configID, valueRaw: choice.rawValue) {
                                modelOptionButton(effortOption, title: choice.displayName)
                            }
                        }
                    }
                } else {
                    modelOptionButton(option)
                }
            }
        } else if agentKind == .devin {
            ForEach(Array(DevinModelCatalog.current.menuGroups(for: options).enumerated()), id: \.offset) { _, group in
                if group.rendersAsSubmenu {
                    Menu(group.displayName) {
                        ForEach(group.entries, id: \.option.rawValue) { entry in
                            modelOptionButton(entry.option, title: entry.effortDisplayName)
                        }
                    }
                } else {
                    ForEach(group.entries, id: \.option.rawValue) { entry in
                        modelOptionButton(entry.option)
                    }
                }
            }
        } else if agentKind == .openCode {
            ForEach(AgentModelCatalog.openCodeMenu(for: options).providerGroups) { providerGroup in
                if providerGroup.rendersAsSubmenu {
                    Menu(providerGroup.displayName) {
                        openCodeModelGroupContent(providerGroup.groups)
                    }
                } else {
                    openCodeModelGroupContent(providerGroup.groups)
                }
            }
        } else {
            ForEach(options, id: \.rawValue) { option in
                modelOptionButton(option)
            }
        }
    }

    private func openCodeModelGroupContent(_ groups: [AgentModelCatalog.OpenCodeMenuGroup]) -> some View {
        ForEach(groups) { group in
            if group.rendersAsSubmenu {
                Menu(group.modelDisplayName) {
                    ForEach(group.options) { menuOption in
                        modelOptionButton(menuOption.option, title: menuOption.displayName)
                    }
                }
            } else if let menuOption = group.options.first {
                modelOptionButton(menuOption.option, title: menuOption.displayName)
            }
        }
    }

    private func modelOptionButton(_ option: AgentModelOption, title: String? = nil) -> some View {
        Button {
            if agentKind == .cursor, !AgentModelCatalog.cursorSelectionIsAvailable(option.rawValue) { return }

            AgentModelCatalog.updateLastUsedEffortIfEncoded(
                agentKind: agentKind,
                rawModel: option.rawValue
            )
            onSelect(agentKind, option)
        } label: {
            let showsWarning = AgentModelSelectionWarningVisuals.showsWarning(agent: agentKind, rawModel: option.rawValue)
            HStack {
                warningAwareMenuLabel(title: title ?? option.displayName, showsWarning: showsWarning, rawModel: option.rawValue)
                if selectedAgent == agentKind, AgentModelCatalog.modelOptionIsSelected(
                    optionRaw: option.rawValue,
                    selectedRaw: selectedModelRaw,
                    agentKind: agentKind
                ) {
                    Spacer()
                    Image(systemName: "checkmark")
                }
            }
        }
    }

    private func claudeEffortMenuTitle(for option: AgentModelOption) -> String {
        ClaudeModelSpecifier(raw: option.rawValue).effortLevel?.displayName ?? option.displayName
    }

    private func warningAwareMenuLabel(title: String, showsWarning: Bool, rawModel: String) -> some View {
        HStack(spacing: 4) {
            if showsWarning {
                AgentModelSpeedIcon(agent: agentKind, rawModel: rawModel)
            }
            if showsWarning {
                Text(title)
                    .foregroundStyle(AgentModelSelectionWarningVisuals.color(agent: agentKind, rawModel: rawModel))
            } else {
                Text(title)
            }
        }
    }
}

/// Reusable AppKit-backed menu item builder for agent model selection.
/// Mirrors `AgentModelOptionsMenuContent`, but produces `StableMenuItem`s for
/// long-lived pickers where SwiftUI `Menu` tracking can be interrupted by view updates.
enum AgentModelStableMenuItems {
    static func agentSubmenu(
        agentKind: AgentProviderKind,
        options: [AgentModelOption],
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        includePlaceholderDefault: Bool = true,
        flattenSingleCodexGroups: Bool = false,
        groupOpenCode: Bool = true,
        cursorSelections: [ACPModelParameterSelection] = [],
        onSelectCursorParameter: ((AgentModelOption, ACPModelParameterSelection) -> Void)? = nil,
        onClearCursorParameter: ((AgentModelOption, ACPModelParameterIdentity) -> Void)? = nil,
        onSelect: @escaping (AgentProviderKind, AgentModelOption) -> Void
    ) -> StableMenuItem {
        StableMenuItem.submenu(
            agentKind.displayName,
            items: modelItems(
                agentKind: agentKind,
                options: options,
                selectedAgent: selectedAgent,
                selectedModelRaw: selectedModelRaw,
                includePlaceholderDefault: includePlaceholderDefault,
                flattenSingleCodexGroups: flattenSingleCodexGroups,
                groupOpenCode: groupOpenCode,
                cursorSelections: cursorSelections,
                onSelectCursorParameter: onSelectCursorParameter,
                onClearCursorParameter: onClearCursorParameter,
                onSelect: onSelect
            )
        )
    }

    static func modelItems(
        agentKind: AgentProviderKind,
        options: [AgentModelOption],
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        includePlaceholderDefault: Bool = true,
        flattenSingleCodexGroups: Bool = false,
        groupOpenCode: Bool = true,
        cursorSelections: [ACPModelParameterSelection] = [],
        onSelectCursorParameter: ((AgentModelOption, ACPModelParameterSelection) -> Void)? = nil,
        onClearCursorParameter: ((AgentModelOption, ACPModelParameterIdentity) -> Void)? = nil,
        onSelect: @escaping (AgentProviderKind, AgentModelOption) -> Void
    ) -> [StableMenuItem] {
        if agentKind == .codexExec {
            return codexModelItems(
                agentKind: agentKind,
                options: options,
                selectedAgent: selectedAgent,
                selectedModelRaw: selectedModelRaw,
                includePlaceholderDefault: includePlaceholderDefault,
                flattenSingleGroups: flattenSingleCodexGroups,
                onSelect: onSelect
            )
        }

        let visibleOptions = visibleOptions(options, includePlaceholderDefault: includePlaceholderDefault)
        if agentKind.usesClaudeTooling {
            return claudeModelItems(
                agentKind: agentKind,
                options: visibleOptions,
                selectedAgent: selectedAgent,
                selectedModelRaw: selectedModelRaw,
                onSelect: onSelect
            )
        }
        if agentKind == .cursor, let onSelectCursorParameter {
            return cursorModelItems(
                options: visibleOptions,
                selectedModelRaw: selectedAgent == .cursor ? selectedModelRaw : "",
                selections: cursorSelections,
                onSelectModel: { onSelect(.cursor, $0) },
                onSelectParameter: onSelectCursorParameter,
                onClearParameter: onClearCursorParameter
            )
        }
        if agentKind == .devin {
            return DevinModelCatalog.current.menuGroups(for: visibleOptions).flatMap { group -> [StableMenuItem] in
                let items = group.entries.map { entry in
                    modelItem(
                        entry.option,
                        title: group.rendersAsSubmenu ? entry.effortDisplayName : nil,
                        agentKind: agentKind,
                        selectedAgent: selectedAgent,
                        selectedModelRaw: selectedModelRaw,
                        onSelect: onSelect
                    )
                }
                return group.rendersAsSubmenu ? [.submenu(group.displayName, items: items)] : items
            }
        }
        if agentKind == .openCode, groupOpenCode {
            return AgentModelCatalog.openCodeMenu(for: visibleOptions).providerGroups.flatMap { providerGroup -> [StableMenuItem] in
                let modelItems = providerGroup.groups.map { group in
                    openCodeModelItem(
                        agentKind: agentKind,
                        group: group,
                        selectedAgent: selectedAgent,
                        selectedModelRaw: selectedModelRaw,
                        onSelect: onSelect
                    )
                }
                guard providerGroup.rendersAsSubmenu else { return modelItems }
                return [.submenu(providerGroup.displayName, items: modelItems)]
            }
        }

        return visibleOptions.map { option in
            modelItem(
                option,
                agentKind: agentKind,
                selectedAgent: selectedAgent,
                selectedModelRaw: selectedModelRaw,
                onSelect: onSelect
            )
        }
    }

    /// Base model → advertised effort. The owner applies the model and pin together;
    /// menu construction never synthesizes wire values or changes saved intent.
    static func cursorModelItems(
        options: [AgentModelOption],
        selectedModelRaw: String,
        selections: [ACPModelParameterSelection],
        onSelectModel: @escaping (AgentModelOption) -> Void,
        onSelectParameter: @escaping (AgentModelOption, ACPModelParameterSelection) -> Void,
        onClearParameter: ((AgentModelOption, ACPModelParameterIdentity) -> Void)? = nil
    ) -> [StableMenuItem] {
        options.map { option in
            guard let resolved = ACPModelParameterResolver.resolve(
                providerID: .cursor,
                selectedModelRaw: option.rawValue,
                persistedSelections: selections
            ).first(where: { $0.definition.kind == .thinking }) else {
                return .action(option.displayName, isSelected: option.rawValue == selectedModelRaw) {
                    onSelectModel(option)
                }
            }
            let identity = ACPModelParameterIdentity(providerID: .cursor, baseModelRaw: resolved.baseModelRaw, kind: .thinking)
            let saved = selections.last { $0.identity == identity }
            var items: [StableMenuItem] = [.action("Select Model", isSelected: option.rawValue == selectedModelRaw) {
                onSelectModel(option)
            }]
            if let onClearParameter {
                items.append(.action("Use Runtime Default", isSelected: option.rawValue == selectedModelRaw && saved == nil) {
                    onClearParameter(option, identity)
                })
            }
            items.append(contentsOf: resolved.definition.choices.map { choice in
                .action(
                    choice.displayName,
                    isSelected: option.rawValue == selectedModelRaw && choice.rawValue == saved?.valueRaw
                ) {
                    guard let current = ACPModelParameterResolver.parameterSet(providerID: .cursor, selectedModelRaw: option.rawValue)?.definition(kind: .thinking),
                          current.configID == resolved.definition.configID,
                          current.choices.contains(where: { $0.rawValue == choice.rawValue }) else { return }
                    onSelectParameter(option, ACPModelParameterSelection(
                        providerID: .cursor,
                        baseModelRaw: resolved.baseModelRaw,
                        kind: .thinking,
                        configID: resolved.definition.configID,
                        valueRaw: choice.rawValue
                    ))
                }
            })
            return .submenu(option.displayName, items: items)
        }
    }

    private static func codexModelItems(
        agentKind: AgentProviderKind,
        options: [AgentModelOption],
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        includePlaceholderDefault: Bool,
        flattenSingleGroups: Bool,
        onSelect: @escaping (AgentProviderKind, AgentModelOption) -> Void
    ) -> [StableMenuItem] {
        let codexMenu = AgentModelCatalog.codexMenu(for: options)
        var items: [StableMenuItem] = []
        if includePlaceholderDefault, let defaultOption = codexMenu.defaultOption {
            items.append(
                modelItem(
                    defaultOption,
                    agentKind: agentKind,
                    selectedAgent: selectedAgent,
                    selectedModelRaw: selectedModelRaw,
                    onSelect: onSelect
                )
            )
        }
        items.append(contentsOf: codexMenu.groups.map { group in
            if flattenSingleGroups, group.options.count == 1, let only = group.options.first {
                return modelItem(
                    only,
                    agentKind: agentKind,
                    selectedAgent: selectedAgent,
                    selectedModelRaw: selectedModelRaw,
                    onSelect: onSelect
                )
            }
            let showsWarning = AgentModelSelectionWarningVisuals.codexGroupShowsWarning(group)
            return StableMenuItem.submenu(
                group.displayName,
                imageSystemName: showsWarning ? AgentModelSelectionWarningVisuals.iconSystemName : nil,
                style: AgentModelSelectionWarningVisuals.stableMenuStyle(agent: agentKind, rawModel: group.baseModelID),
                items: group.options.map { option in
                    modelItem(
                        option,
                        agentKind: agentKind,
                        selectedAgent: selectedAgent,
                        selectedModelRaw: selectedModelRaw,
                        onSelect: onSelect
                    )
                }
            )
        })
        return items
    }

    private static func claudeModelItems(
        agentKind: AgentProviderKind,
        options: [AgentModelOption],
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        onSelect: @escaping (AgentProviderKind, AgentModelOption) -> Void
    ) -> [StableMenuItem] {
        let claudeMenu = AgentModelCatalog.claudeMenu(for: options, agentKind: agentKind)
        var items: [StableMenuItem] = []
        if let defaultOption = claudeMenu.defaultOption {
            items.append(
                modelItem(
                    defaultOption,
                    agentKind: agentKind,
                    selectedAgent: selectedAgent,
                    selectedModelRaw: selectedModelRaw,
                    onSelect: onSelect
                )
            )
        }
        items.append(contentsOf: claudeMenu.groups.map { group in
            if group.rendersAsSubmenu {
                return StableMenuItem.submenu(
                    group.displayName,
                    items: group.options.map { option in
                        modelItem(
                            option,
                            title: claudeEffortMenuTitle(for: option),
                            agentKind: agentKind,
                            selectedAgent: selectedAgent,
                            selectedModelRaw: selectedModelRaw,
                            onSelect: onSelect
                        )
                    }
                )
            }
            if let option = group.options.first {
                return modelItem(
                    option,
                    agentKind: agentKind,
                    selectedAgent: selectedAgent,
                    selectedModelRaw: selectedModelRaw,
                    onSelect: onSelect
                )
            }
            return .separator
        })
        return items
    }

    private static func openCodeModelItem(
        agentKind: AgentProviderKind,
        group: AgentModelCatalog.OpenCodeMenuGroup,
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        onSelect: @escaping (AgentProviderKind, AgentModelOption) -> Void
    ) -> StableMenuItem {
        if group.rendersAsSubmenu {
            return StableMenuItem.submenu(
                group.modelDisplayName,
                items: group.options.map { menuOption in
                    modelItem(
                        menuOption.option,
                        title: menuOption.displayName,
                        agentKind: agentKind,
                        selectedAgent: selectedAgent,
                        selectedModelRaw: selectedModelRaw,
                        onSelect: onSelect
                    )
                }
            )
        }
        if let menuOption = group.options.first {
            return modelItem(
                menuOption.option,
                title: menuOption.displayName,
                agentKind: agentKind,
                selectedAgent: selectedAgent,
                selectedModelRaw: selectedModelRaw,
                onSelect: onSelect
            )
        }
        return .separator
    }

    private static func modelItem(
        _ option: AgentModelOption,
        title: String? = nil,
        agentKind: AgentProviderKind,
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        onSelect: @escaping (AgentProviderKind, AgentModelOption) -> Void
    ) -> StableMenuItem {
        StableMenuItem.action(
            title ?? option.displayName,
            isSelected: selectedAgent == agentKind && AgentModelCatalog.modelOptionIsSelected(
                optionRaw: option.rawValue,
                selectedRaw: selectedModelRaw,
                agentKind: agentKind
            ),
            imageSystemName: AgentModelSelectionWarningVisuals.stableMenuImageSystemName(agent: agentKind, rawModel: option.rawValue),
            style: AgentModelSelectionWarningVisuals.stableMenuStyle(agent: agentKind, rawModel: option.rawValue)
        ) {
            AgentModelCatalog.updateLastUsedEffortIfEncoded(
                agentKind: agentKind,
                rawModel: option.rawValue
            )
            onSelect(agentKind, option)
        }
    }

    private static func claudeEffortMenuTitle(for option: AgentModelOption) -> String {
        ClaudeModelSpecifier(raw: option.rawValue).effortLevel?.displayName ?? option.displayName
    }

    private static func visibleOptions(
        _ options: [AgentModelOption],
        includePlaceholderDefault: Bool
    ) -> [AgentModelOption] {
        guard !includePlaceholderDefault else { return options }
        let filtered = options.filter { !$0.isPlaceholderDefault }
        return filtered.isEmpty ? options : filtered
    }
}
