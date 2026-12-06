import Combine
import Foundation
import MCP
import OSLog
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDesignSystem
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
    func slashSkillSuggestions(for query: String, tabID explicitTabID: UUID? = nil) async -> [MentionSuggestion] {
        let sourceTabID = explicitTabID ?? currentTabID
        let sourceSession = explicitTabID.flatMap { sessions[$0] } ?? (explicitTabID == nil ? activeSession : nil)
        // Workspace search/catalog resources cannot serve a stashed project's tab. Never
        // borrow the foreground project's skills, or materialize a missing session to suggest.
        if explicitTabID != nil {
            guard let sourceSession else { return [] }
            if let bound = sourceSession.persistentSessionBindingIdentity,
               workspaceManager?.activeWorkspaceID != bound.workspaceID { return [] }
        }
        let sourceBinding = sourceSession?.persistentSessionBindingIdentity
        let sourceGeneration = sourceSession?.bindingTransitionGeneration
        let sourceControllerID = sourceSession?.claudeController.map(ObjectIdentifier.init)
        let slashSession: TabSession? = {
            if let sourceSession {
                return sourceSession
            }
            guard explicitTabID == nil, selectedAgent == .codexExec,
                  let tabID = currentTabID
            else {
                return nil
            }
            let ephemeralSession = TabSession(tabID: tabID, perfRecorder: perfRecorder)
            ephemeralSession.selectedAgent = selectedAgent
            ephemeralSession.runState = runState
            return ephemeralSession
        }()
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isExplicitSkillNamespaceQuery = normalizedQuery.hasPrefix("skill:")
        let skillQuery = isExplicitSkillNamespaceQuery
            ? String(query.dropFirst("skill:".count))
            : query
        let agentKind = slashSession?.selectedAgent ?? selectedAgent
        func requestIsCurrent() -> Bool {
            let ownsPresentation = explicitTabID == nil
                ? currentTabID == sourceTabID && activeSession === sourceSession
                : sourceTabID.flatMap { sessions[$0] } === sourceSession
                && sourceSession?.persistentSessionBindingIdentity == sourceBinding
                && sourceSession?.bindingTransitionGeneration == sourceGeneration
                && (sourceBinding == nil || workspaceManager?.activeWorkspaceID == sourceBinding?.workspaceID)
            return ownsPresentation
                && (sourceSession?.selectedAgent ?? selectedAgent) == agentKind
                && sourceSession?.claudeController.map(ObjectIdentifier.init) == sourceControllerID
        }
        var nativeSuggestions = isExplicitSkillNamespaceQuery ? [] : (slashSession.map {
            codexCoordinator.nativeSlashCommandSuggestions(
                for: $0,
                query: query,
                limit: Self.slashSkillSuggestionLimit
            )
        } ?? [])
        if agentKind == .claudeCode, !isExplicitSkillNamespaceQuery {
            let commands = await slashSession?.claudeController?.availableSlashCommands() ?? []
            guard requestIsCurrent() else { return [] }
            let canCompact: Bool = if let slashSession {
                await linkExecutionRuntime.agentSessionLinkCompactSupport(for: slashSession) == .claudeCode
            } else {
                false
            }
            nativeSuggestions = Self.claudeSlashCommandSuggestions(for: query, runtimeCommands: commands, canCompact: canCompact)
        }
        let nativeNames: Set<String> = switch agentKind {
        case .codexExec where slashSession != nil:
            Set(CodexAgentModeCoordinator.NativeSlashCommand.allCases.map { $0.rawValue.lowercased() })
        case .claudeCode:
            [AgentProviderControlCommand.Kind.compact.rawValue]
        default:
            []
        }
        guard requestIsCurrent() else { return [] }
        let nativeCommandOwner = agentKind == .claudeCode ? "Claude Code" : "Codex"
        if explicitTabID == nil {
            await refreshSkillCatalog(force: false, agentKind: agentKind)
        } else {
            await refreshSkillCatalog(force: false, agentKind: agentKind, shouldPublish: requestIsCurrent)
        }
        guard requestIsCurrent() else { return [] }
        // Preserve local-skill precedence for non-compact collisions, even an advertised
        // built-in such as /context. The local row describes what expansion will execute.
        // /compact is the reserved exception, with its skill available as /skill:compact.
        nativeSuggestions.removeAll {
            !nativeNames.contains($0.relativePath.lowercased()) && skillCatalog.contains(name: $0.relativePath)
        }
        let skillLimit = agentKind == .claudeCode
            ? Self.slashSkillSuggestionLimit
            : max(0, Self.slashSkillSuggestionLimit - nativeSuggestions.count)
        let skillSuggestions = skillCatalog.suggestions(prefix: skillQuery, limit: Self.slashSkillSuggestionLimit)
            .prefix(skillLimit)
            .map { suggestion in
                let description = suggestion.description?.trimmingCharacters(in: .whitespacesAndNewlines)
                let baseSubtitle = (description?.isEmpty == false) ? description : nil
                let collidesWithNativeCommand = nativeNames.contains(suggestion.name.lowercased())
                let relativePath = collidesWithNativeCommand ? "skill:\(suggestion.name)" : suggestion.name
                let displayName = collidesWithNativeCommand ? "/skill:\(suggestion.name)" : "/\(suggestion.name)"
                let subtitle = collidesWithNativeCommand
                    ? ["Slash skill — use /skill:\(suggestion.name) to bypass \(nativeCommandOwner) native /\(suggestion.name)", baseSubtitle]
                    .compactMap(\.self)
                    .joined(separator: " — ")
                    : baseSubtitle
                return MentionSuggestion(
                    displayName: displayName,
                    relativePath: relativePath,
                    kind: .skill,
                    subtitle: subtitle
                )
            }
        return agentKind == .claudeCode
            ? Self.mergeClaudeSlashSuggestions(native: nativeSuggestions, skills: skillSuggestions, query: query)
            : nativeSuggestions + skillSuggestions
    }

    /// Use advertised headless commands, not the interactive terminal's command catalog.
    /// A stored provider conversation permits /compact even without a live runtime.
    static func claudeSlashCommandSuggestions(
        for query: String,
        runtimeCommands: [NativeAgentRuntimeSlashCommand],
        canCompact: Bool
    ) -> [MentionSuggestion] {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let compact = NativeAgentRuntimeSlashCommand(
            name: AgentProviderControlCommand.Kind.compact.rawValue,
            description: "Compact Claude Code conversation context",
            argumentHint: "",
            builtin: true
        )
        // Honor the runtime's builtin marker when multiple rows share a name. Prefer
        // runtime metadata over the compact fallback so argument hints are not lost.
        let commands = runtimeCommands.filter(\.builtin) + runtimeCommands + (canCompact ? [compact] : [])
        let exactCommands = commands.filter {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedQuery
        }
        let compactCommands = commands.filter { $0.name.lowercased() == compact.name }
        var seen: Set<String> = []
        return (exactCommands + compactCommands + commands).compactMap { command -> MentionSuggestion? in
            let name = command.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedName = name.lowercased()
            guard !name.isEmpty, normalizedName.hasPrefix(normalizedQuery),
                  normalizedName != compact.name || canCompact,
                  seen.insert(normalizedName).inserted
            else { return nil }
            let subtitle = [command.description, command.argumentHint]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " — ")
            return MentionSuggestion(
                displayName: "/\(name)",
                relativePath: name,
                kind: .skill,
                subtitle: subtitle.isEmpty ? nil : subtitle,
                submitsOnExactEnter: (command.builtin || normalizedName == compact.name)
                    && command.argumentHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        }
        // Apply the cap only after merging with local skills.
    }

    static func mergeClaudeSlashSuggestions(
        native: [MentionSuggestion],
        skills: [MentionSuggestion],
        query: String
    ) -> [MentionSuggestion] {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var seen: Set<String> = []
        var merged: [MentionSuggestion] = []
        func append(_ suggestion: MentionSuggestion) {
            if seen.insert(suggestion.relativePath.lowercased()).inserted {
                merged.append(suggestion)
            }
        }
        // Exact matches stay first; interleaving then guarantees skills a share of the menu.
        for suggestion in native + skills where suggestion.relativePath.lowercased() == normalizedQuery {
            append(suggestion)
        }
        for index in 0 ..< max(native.count, skills.count) {
            if native.indices.contains(index) { append(native[index]) }
            if skills.indices.contains(index) { append(skills[index]) }
        }
        return Array(merged.prefix(Self.slashSkillSuggestionLimit))
    }

    func effectiveWorkspacePath(for session: TabSession) throws -> String? {
        try Self.effectiveWorkspacePath(
            for: session,
            fallbackWorkspacePath: workspacePathProvider()
        )
    }

    func codexRuntimeWorkspacePaths(for session: TabSession) throws -> CodexRuntimeWorkspacePaths {
        try Self.codexRuntimeWorkspacePaths(
            for: session,
            fallbackWorkspacePath: workspacePathProvider()
        )
    }

    func primaryExecutionBinding(for session: TabSession) -> AgentSessionWorktreeBinding? {
        Self.primaryExecutionBinding(in: session.worktreeBindings, fallbackWorkspacePath: workspacePathProvider())
    }

    func primaryExecutionWorktreeIndicator(forTabID tabID: UUID) -> AgentWorktreeIndicator? {
        if let session = sessions[tabID], let binding = primaryExecutionBinding(for: session) {
            return AgentWorktreeIndicatorResolver.indicator(for: binding.summary)
        }
        let indicators = AgentWorktreeIndicatorResolver.indicators(for: worktreeBindingSummaries(forTabID: tabID))
        let primaryWorkspacePath = AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(workspacePathProvider())
        return primaryWorkspacePath.flatMap { primaryPath in
            indicators.first { AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath($0.logicalRootPath) == primaryPath }
        } ?? (primaryWorkspacePath == nil && indicators.count == 1 ? indicators[0] : nil)
    }

    static func primaryExecutionBinding(
        in bindings: [AgentSessionWorktreeBinding],
        fallbackWorkspacePath: String?
    ) -> AgentSessionWorktreeBinding? {
        AgentWorktreeRuntimeWorkspaceResolver.primaryExecutionBinding(
            in: bindings,
            fallbackWorkspacePath: fallbackWorkspacePath
        )
    }

    static func effectiveWorkspacePath(
        for session: TabSession,
        fallbackWorkspacePath: String?
    ) throws -> String? {
        try AgentWorktreeRuntimeWorkspaceResolver.effectiveWorkspacePath(
            bindings: session.worktreeBindings,
            fallbackWorkspacePath: fallbackWorkspacePath
        )
    }

    private static func codexRuntimeWorkspacePaths(
        for session: TabSession,
        fallbackWorkspacePath: String?
    ) throws -> CodexRuntimeWorkspacePaths {
        try AgentWorktreeRuntimeWorkspaceResolver.codexRuntimeWorkspacePaths(
            bindings: session.worktreeBindings,
            fallbackWorkspacePath: fallbackWorkspacePath
        )
    }

    private func currentWorkspacePath() -> String? {
        AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(workspacePathProvider())
    }

    /// Returns all repo paths from the active workspace for skill discovery.
    /// Unlike `currentWorkspacePath()` which returns only the first root,
    /// this returns every loaded root so skills from all directories are discovered.
    func currentWorkspacePaths() -> [String] {
        guard let paths = workspaceManager?.activeWorkspace?.repoPaths else {
            return currentWorkspacePath().map { [$0] } ?? []
        }
        return paths.compactMap { rawPath in
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return URL(fileURLWithPath: trimmed).standardizedFileURL.path
        }
    }

    private func refreshSkillCatalog(force: Bool, agentKind: AgentProviderKind? = nil, shouldPublish: @MainActor () -> Bool = { true }) async {
        let paths = currentWorkspacePaths()
        let agent = agentKind ?? activeSession?.selectedAgent ?? selectedAgent
        if force {
            await skillCatalog.refresh(workspacePaths: paths, agentKind: agent, shouldPublish: shouldPublish)
            return
        }
        await skillCatalog.refreshIfNeeded(workspacePaths: paths, agentKind: agent, shouldPublish: shouldPublish)
    }

    func scheduleInitialSkillCatalogRefresh() {
        let catalog = skillCatalog
        let paths = currentWorkspacePaths()
        let agent = activeSession?.selectedAgent ?? selectedAgent
        Task {
            await catalog.refresh(workspacePaths: paths, agentKind: agent)
        }
    }

    func scheduleSkillCatalogRefresh(agentKind: AgentProviderKind? = nil) {
        let agent = agentKind ?? activeSession?.selectedAgent ?? selectedAgent
        skillCatalog.scheduleRefresh(workspacePaths: currentWorkspacePaths(), agentKind: agent)
    }

    // MARK: - Skill catalog FS-delta filtering

    /// Returns `true` when a workspace file-system delta touches a path relevant to skill discovery.
    func containsSkillPathDelta(_ event: WorkspaceFileSystemDeltaEvent) -> Bool {
        Self.isSkillCatalogRelevant(relativePath: FileSystemDeltaPreparation.standardizedRelativePath(for: event.delta))
    }

    /// Determines whether a relative path falls within a skill or command directory tree.
    ///
    /// Returns `true` for:
    /// - Any `SKILL.md` file (case-insensitive) under `.agents/skills/` or `.claude/skills/`
    /// - Any immediate child directory of those skill roots (covers directory add/remove
    ///   when the `SKILL.md` delta may arrive separately or be coalesced away)
    /// - Any `.md` file under `.claude/commands/` or `.agents/slash/` (legacy flat commands)
    /// - Any immediate child file/directory of those legacy roots
    static func isSkillCatalogRelevant(relativePath: String) -> Bool {
        AgentSkillCatalogPathFilter.isRelevant(relativePath: relativePath)
    }
}
