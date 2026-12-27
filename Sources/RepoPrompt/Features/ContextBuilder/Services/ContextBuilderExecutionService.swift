import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

@MainActor
enum ContextBuilderExecutionService {
    nonisolated static let missingConfiguredOracleModelMessage =
        "Context Builder requires an Oracle model for plan, question, or review responses. Select an Oracle model in Agent Models or use an exposed compatible Model Preset. To gather context and continue planning or review yourself, omit response_type, oracle_preset, and export_response."

    static func startDiscovery(
        runID: UUID, agent: AgentProviderKind, routeID: Int, tabID: UUID?, behavior: ContextBuilderRunBehavior,
        routingOwner: MCPHostRouteResources? = nil, contextSource: MCPHostRouteResources.ProviderContextSource? = nil,
        discoveryDeadline: ContinuousClock.Instant? = nil
    ) async throws -> MCPBootstrapLease {
        let spec = AgentRunSpec(
            type: .discover, runID: runID, agentKind: agent, modelString: nil, windowID: routeID,
            restrictedTools: DiscoverMCPToolPolicy.restrictedTools, connectionTTL: ContextBuilderDefaults.mcpBootstrapConnectionTTL
        )
        return try await AgentRunCoordinator.shared.prepareAndInstallPolicy(
            spec, tabID: tabID, additionalTools: behavior.allowClarifyingQuestions ? DiscoverMCPToolPolicy.grantedTools : nil,
            reason: "discover-run", gateID: runID
        ) { spec, recorder in
            MCPBootstrapLease(
                spec: spec, perfRecorder: recorder, routingOwner: routingOwner,
                originatingContextSource: contextSource, acquisitionDeadline: discoveryDeadline
            )
        }
    }

    static func discoverySelection(availability: AgentModelCatalog.AvailabilityContext, workspaceID: UUID?, settingsManager: any AgentModelSelectionProviding) -> AgentModelCatalog.NormalizedAgentSelection? {
        let profile = settingsManager.effectiveAgentModelsProfile(workspaceID: workspaceID)
        let agentRaw = profile.contextBuilderAgentRaw
        let modelRaw = agentRaw.flatMap { profile.contextBuilderModelsByAgent?[$0] }
        return AutoRecommendationEngine.resolveContextBuilderSelection(
            persistedAgentRaw: agentRaw,
            persistedModelRaw: modelRaw,
            availability: availability,
            enabledRecommendationProviders: settingsManager.globalRecommendationProviderFilter()
        )
    }

    static func resolveAuthority(
        identity: WorkspaceSelectionIdentity, nestedTabContext: MCPTabContextSnapshot, workspaceContext: ContextBuilderWorkspaceContext?,
        workspace: WorkspaceModel, settingsManager: any ContextBuilderSettingsProviding, validationComplete: Bool, availability: AgentModelCatalog.AvailabilityContext,
        reconciliationGuidance: String?, targetIsActive: Bool, responseType: String?, oraclePreset: String?, resolver: OracleExecutionResolver
    ) async throws -> ContextBuilderResolvedRunAuthority {
        guard validationComplete else {
            throw NSError(
                domain: "DiscoverAgent",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Context Builder provider validation is still in progress. Retry this request shortly."]
            )
        }

        let profile = settingsManager.effectiveAgentModelsProfile(workspaceID: identity.workspaceID)
        guard let selection = discoverySelection(availability: availability, workspaceID: identity.workspaceID, settingsManager: settingsManager) else {
            throw NSError(
                domain: "DiscoverAgent",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "The target workspace Context Builder provider is not available. Verify its Models settings and provider credentials."]
            )
        }
        let behaviorSettings = settingsManager.contextBuilderBehaviorSettings()
        let providerWorkspacePath = workspaceContext?.providerWorkspacePath ?? workspace.repoPaths.first
        guard let providerWorkspacePath else {
            throw NSError(
                domain: "DiscoverAgent",
                code: 7,
                userInfo: [NSLocalizedDescriptionKey: "The target workspace has no usable provider root. Open or repair that workspace before running Context Builder."]
            )
        }
        let directoryExists: Bool = if let workspaceContext {
            try await workspaceContext.isProviderWorkspaceAvailableForRunAuthority()
        } else {
            await directoryExistsOffMain(atPath: providerWorkspacePath)
        }
        try Task.checkCancellation()
        guard directoryExists else {
            throw NSError(
                domain: "DiscoverAgent",
                code: 8,
                userInfo: [NSLocalizedDescriptionKey: "The target workspace provider root is unavailable: \(providerWorkspacePath)"]
            )
        }
        let parsedResponseType = responseType.flatMap {
            ContextBuilderResponseType(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        let generatedResponseAuthority: ContextBuilderGeneratedResponseAuthority
        if let mode = parsedResponseType?.headlessMode {
            var oracleProfile = profile
            oracleProfile.oracleReconciliationGuidance = reconciliationGuidance
            let snapshot = OracleSelectionSnapshot.mcp(profile: oracleProfile)
            let execution = try resolver.resolve(
                choice: oraclePreset.map(OracleStartChoice.contextBuilderPreset) ?? .automatic,
                mode: mode.mcpModeName,
                snapshot: snapshot
            )
            generatedResponseAuthority = .generate(mode: mode, execution: execution)
        } else {
            guard oraclePreset == nil else {
                throw OracleExecutionResolutionError.invalidMode("clarify")
            }
            generatedResponseAuthority = .contextOnly
        }
        let runBehavior = ContextBuilderRunBehavior.mcp(
            settings: behaviorSettings,
            wantsResponse: parsedResponseType?.wantsResponse ?? false,
            targetIsActive: targetIsActive
        )
        let configuration = ContextBuilderMCPRunConfiguration(
            identity: identity,
            nestedTabContext: nestedTabContext,
            providerWorkspacePath: StandardizedPath.absolute(providerWorkspacePath),
            runBehavior: runBehavior,
            responseType: responseType,
            generatedResponseAuthority: generatedResponseAuthority,
            isSystemWorkspace: workspace.isSystemWorkspace
        )
        return ContextBuilderResolvedRunAuthority(
            configuration: configuration,
            agentKind: selection.agent,
            modelRaw: selection.modelRaw,
            modelParameterSelections: profile.contextBuilderModelParameterSelections(
                for: selection.agent,
                modelRaw: selection.modelRaw
            )
        )
    }

    @concurrent
    private nonisolated static func directoryExistsOffMain(atPath path: String) async -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    static func makeUserMessage(
        fileTree: String,
        userPrompt: String,
        discoverInstructions: String,
        adjustedBudget: Int,
        contextBuilderPromptIDs: Set<UUID> = []
    ) -> String {
        let metaPromptText = ContextBuilderPromptStorage.shared.promptText(for: contextBuilderPromptIDs)
        return assembleUserMessage(
            fileTree: fileTree,
            userPrompt: userPrompt,
            discoverInstructions: discoverInstructions,
            adjustedBudget: adjustedBudget,
            metaPromptText: metaPromptText
        )
    }

    nonisolated static func assembleUserMessage(
        fileTree: String,
        userPrompt: String,
        discoverInstructions: String,
        adjustedBudget: Int,
        metaPromptText: String?
    ) -> String {
        var message = ""

        if !fileTree.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            message += """
            <file_map>
            \(fileTree)
            </file_map>

            """
        }

        // Always include current prompt content if not empty - the system prompt controls what the agent does with it
        // (augment mode: preserve verbatim, preserve mode: don't touch, fullRewrite mode: rewrite completely)
        if !userPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            message += """
            <current_prompt_content>
            \(userPrompt)
            </current_prompt_content>

            """
        }

        // Include context builder custom prompts (meta prompts) before user instructions
        if let metaPromptText {
            message += """
            \(metaPromptText)

            """
        }

        if !discoverInstructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            message += """
            <discover_instructions>
            \(discoverInstructions)
            </discover_instructions>

            """
        }

        message += """
        <metadata>
        <token_budget>\(adjustedBudget)</token_budget>
        <token_budget_guidance>
        Make a best effort to ensure the complete prompt (including all selected files and context) fits within the prescribed token budget of \(adjustedBudget) tokens.

        Context Optimization Strategy:
        - For MCP modes (like the current context_builder mode), selected files are automatically compressed to show only their codemaps (API signatures) instead of full content, dramatically reducing token usage
        - Codemaps provide type definitions, function signatures, and structure without full implementation details
        - Additional codemaps may be automatically included for types referenced by selected files (in 'auto' mode)
        - Use the MCP tools to check current token counts and adjust selection as needed to stay within budget

        Prioritize including files most relevant to the user's task while staying within the token budget.
        For additional files that may not fit, but are important, mention them in the prompt, with a short description for what they contain that may be relevant to the task.
        </token_budget_guidance>
        <output_format>
        The final prompt should be written with clear formatting, isolating important concepts in xml tags, and making use of clean markdown where possible.
        Do not add any outer wrapping for the complete prompt, as it will already be wrapped in <user_instructions>.
        </output_format>
        </metadata>
        """

        return message
    }

    nonisolated static func generatedResponseFollowUpHint(
        modeLabel: String,
        chatID: String,
        oracleCount: Int?
    ) -> String {
        let continuation = "Continue this \(modeLabel) conversation with ask_oracle(chat_id: \"\(chatID)\", new_chat: false). In Agent Mode, continuation requires the run that created this chat; after that run changes, start a new chat instead."
        guard let reminder = OracleGroupDeliveryContract.followUpReminder(laneCount: oracleCount ?? 0) else {
            return continuation
        }
        return reminder + "\n\nOptional later follow-up: " + continuation
    }

    nonisolated static func budgetHandoffFollowUpHint(
        modeLabel: String?,
        modeName: String?,
        discoveryBudgetReached: Bool
    ) -> String {
        if discoveryBudgetReached {
            if let modeLabel, let modeName {
                return "Context Builder reached the client call budget during discovery, committed the selection gathered so far, and skipped synchronous \(modeLabel) generation so the client would not abort the call. Inspect the committed selection or continue with ask_oracle(mode: \"\(modeName)\", new_chat: true)."
            }
            return "Context Builder reached the client call budget during discovery and committed the selection gathered so far so the client would not abort the call. Inspect the committed selection or rerun context_builder to refine it."
        }
        let resolvedLabel = modeLabel ?? "response"
        let resolvedMode = modeName ?? "plan"
        return "Context Builder discovery completed and committed its selection, but remaining client call budget was below the threshold for synchronous \(resolvedLabel) generation. Continue directly with ask_oracle(mode: \"\(resolvedMode)\", new_chat: true) using the committed context."
    }

    nonisolated static func responseDisposition(
        responseType: ContextBuilderResponseType?,
        terminalDisposition: ContextBuilderRunTerminalOutcome,
        usedAgentOutputAsPrompt: Bool,
        effectivePrompt: String,
        callerInstructions: String
    ) -> ContextBuilderResponseDisposition {
        guard responseType?.wantsResponse == true else { return .contextOnly }

        switch terminalDisposition {
        case .cancelled, .failed:
            return .contextOnly
        case .completed:
            let prompt: String
            switch ContextBuilderTypedPromptResolver.resolve(
                effectivePrompt: effectivePrompt,
                usedAgentOutputAsPrompt: usedAgentOutputAsPrompt,
                callerInstructions: callerInstructions
            ) {
            case let .resolved(resolvedPrompt):
                prompt = resolvedPrompt
            case .missingCallerTask:
                return .failed(typedPromptFailure(
                    responseType,
                    reason: "the request included no caller task or context to answer"
                ))
            case .onlyCopiedDiscoveryOutput:
                return .failed(typedPromptFailure(
                    responseType,
                    reason: "only copied discovery output is available and no independent caller task was provided"
                ))
            case .discoveryGuidelinesOnly:
                return .failed(typedPromptFailure(
                    responseType,
                    reason: "the caller instructions contained only discovery guidelines, which are withheld from the follow-up model"
                ))
            case .malformedDiscoveryMarkup:
                return .failed(typedPromptFailure(
                    responseType,
                    reason: "the caller instructions used unsupported or malformed discovery-guideline markup"
                ))
            }
            guard let mode = responseType?.headlessMode else {
                return .failed("Context Builder requested response mode is unavailable")
            }
            return .generate(mode, prompt: prompt)
        }
    }

    /// Composes a safe typed-prompt failure message. `reason` names why resolution failed without echoing
    /// withheld caller instructions or discovery-guideline content; "without a prompt" stays the stable stem.
    private nonisolated static func typedPromptFailure(
        _ responseType: ContextBuilderResponseType?,
        reason: String
    ) -> String {
        "Context Builder completed without a prompt for the requested \(responseType?.rawValue ?? "response"): \(reason)"
    }
}

enum ContextBuilderResponseDisposition {
    case contextOnly
    case generate(HeadlessMode, prompt: String)
    case failed(String)
}

/// Typed-prompt resolution outcome for a completed Context Builder run. `resolved` carries the prompt
/// handed to the follow-up model; each failure case names a distinct reason the provider can report
/// safely, without echoing withheld caller instructions or discovery-guideline content.
enum ContextBuilderTypedPromptResolution: Equatable {
    case resolved(String)
    /// The request carried no caller task or context and no reusable committed prompt existed.
    case missingCallerTask
    /// Caller instructions consisted only of discovery guidelines, which are withheld from the follow-up model.
    case discoveryGuidelinesOnly
    /// Caller instructions used unsupported or malformed discovery-guideline markup, so resolution failed closed.
    case malformedDiscoveryMarkup
    /// Only copied discovery output was committed and no independent caller task exists to answer.
    case onlyCopiedDiscoveryOutput
}

enum ContextBuilderTypedPromptResolver {
    private static let openingTag = "<discovery_agent-guidelines>"
    private static let closingTag = "</discovery_agent-guidelines>"
    private static let reservedName = "discovery_agent-guidelines"

    /// Outcome of stripping reserved discovery-guideline markup from caller instructions. The empty and
    /// guidelines-only cases are kept distinct so resolution can tell "caller supplied nothing" apart from
    /// "caller supplied only withheld guidelines" without re-parsing.
    private enum SanitizedCallerInstructions {
        case prompt(String)
        case empty
        case onlyGuidelines
        case malformed
    }

    static func resolve(
        effectivePrompt: String,
        usedAgentOutputAsPrompt: Bool,
        callerInstructions: String
    ) -> ContextBuilderTypedPromptResolution {
        if !usedAgentOutputAsPrompt,
           !effectivePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return .resolved(effectivePrompt)
        }
        switch sanitizeCallerInstructions(callerInstructions) {
        case let .prompt(prompt):
            return .resolved(prompt)
        case .malformed:
            return .malformedDiscoveryMarkup
        case .onlyGuidelines:
            return .discoveryGuidelinesOnly
        case .empty:
            // A committed prompt flagged as copied discovery output is deliberately not reused, so an empty
            // caller fallback means only that copied output exists; otherwise no caller task was provided at all.
            return usedAgentOutputAsPrompt ? .onlyCopiedDiscoveryOutput : .missingCallerTask
        }
    }

    private static func sanitizeCallerInstructions(_ instructions: String) -> SanitizedCallerInstructions {
        var sanitized = ""
        var cursor = instructions.startIndex
        var insideGuidelines = false
        var removedGuidelines = false

        while cursor < instructions.endIndex {
            guard instructions[cursor] == "<" else {
                if !insideGuidelines {
                    sanitized.append(instructions[cursor])
                }
                cursor = instructions.index(after: cursor)
                continue
            }

            guard let closingAngle = closingAngleIndex(in: instructions, after: cursor) else {
                let remainder = instructions[cursor...]
                guard remainder.range(of: reservedName, options: .caseInsensitive) == nil else {
                    return .malformed
                }
                if !insideGuidelines {
                    sanitized.append(contentsOf: remainder)
                }
                break
            }

            let afterTag = instructions.index(after: closingAngle)
            let tag = instructions[cursor ..< afterTag]
            if tag == openingTag {
                guard !insideGuidelines else { return .malformed }
                insideGuidelines = true
                removedGuidelines = true
            } else if tag == closingTag {
                guard insideGuidelines else { return .malformed }
                insideGuidelines = false
            } else {
                // Quote-aware tokenization keeps reserved markup inside attributes from becoming removable blocks.
                guard tag.range(of: reservedName, options: .caseInsensitive) == nil else {
                    return .malformed
                }
                if !insideGuidelines {
                    sanitized.append(contentsOf: tag)
                }
            }
            cursor = afterTag
        }

        guard !insideGuidelines else { return .malformed }
        let result = sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
        if !result.isEmpty {
            return .prompt(result)
        }
        return removedGuidelines ? .onlyGuidelines : .empty
    }

    private static func closingAngleIndex(
        in instructions: String,
        after openingAngle: String.Index
    ) -> String.Index? {
        var cursor = instructions.index(after: openingAngle)
        var activeQuote: Character?

        while cursor < instructions.endIndex {
            let character = instructions[cursor]
            if let quote = activeQuote {
                if character == quote {
                    activeQuote = nil
                }
            } else if character == "\"" || character == "'" {
                activeQuote = character
            } else if character == ">" {
                return cursor
            }
            cursor = instructions.index(after: cursor)
        }
        return nil
    }
}
