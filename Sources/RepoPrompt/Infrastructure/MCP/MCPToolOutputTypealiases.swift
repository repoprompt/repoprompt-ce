import MCP
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptMCPToolOutput

typealias AgentMCPModelParameterSupport = RepoPromptMCPToolOutput.AgentMCPModelParameterSupport
typealias AgentMCPToolHelpers = RepoPromptMCPToolOutput.AgentMCPToolHelpers
typealias AgentOracleExport = RepoPromptMCPToolOutput.AgentOracleExport
typealias AgentSessionLinkInteractionDisposition = RepoPromptMCPToolOutput.AgentSessionLinkInteractionDisposition
typealias AgentSessionLinkInteractionManualOnlyReason = RepoPromptMCPToolOutput.AgentSessionLinkInteractionManualOnlyReason
typealias AgentSessionLinkInteractionResponseOutcome = RepoPromptMCPToolOutput.AgentSessionLinkInteractionResponseOutcome
typealias AgentSessionLinkInteractionResponseRequest = RepoPromptMCPToolOutput.AgentSessionLinkInteractionResponseRequest
typealias AgentSessionLinkPendingInteractionInspection = RepoPromptMCPToolOutput.AgentSessionLinkPendingInteractionInspection
typealias AgentSessionLinkResponseRenderer = RepoPromptMCPToolOutput.AgentSessionLinkResponseRenderer
typealias AppSettingValueFormatter = RepoPromptMCPToolOutput.AppSettingValueFormatter
typealias AutoSliceSelection = RepoPromptMCPToolOutput.AutoSliceSelection
typealias OracleExportDestination = RepoPromptMCPToolOutput.OracleExportDestination
typealias OracleExportFile = RepoPromptMCPToolOutput.OracleExportFile
typealias OracleExportRequest = RepoPromptMCPToolOutput.OracleExportRequest
typealias OracleLaneMarkdownFormatter = RepoPromptMCPToolOutput.OracleLaneMarkdownFormatter
typealias OracleLaneMarkdownPayload = RepoPromptMCPToolOutput.OracleLaneMarkdownPayload
typealias SessionAdminToolOutputFormatter = RepoPromptMCPToolOutput.SessionAdminToolOutputFormatter
typealias ToolOutputFormatter = RepoPromptMCPToolOutput.ToolOutputFormatter
typealias ToolResultDTOs = RepoPromptMCPToolOutput.ToolResultDTOs

extension AgentMCPModelParameterSupport {
    /// The live provider resolves through the app's shared demand-scoped polling service.
    static let liveOneShotObservationProvider: OneShotObservationProvider = { workspacePath, modelRaw, forceRefresh in
        try await OpenCodeACPModelPollingService.shared.discoverModelParametersOnce(
            workspacePath: workspacePath,
            modelRaw: modelRaw,
            forceRefresh: forceRefresh
        )
    }

    static func definitions(agent: AgentProviderKind, modelRaw: String) -> [ACPModelParameterDefinition] {
        definitions(
            agent: agent,
            modelRaw: modelRaw,
            cursorParameterSet: { ACPModelParameterResolver.parameterSet(providerID: .cursor, selectedModelRaw: $0) }
        )
    }

    static func definitions(
        agent: AgentProviderKind,
        modelRaw: String,
        workspacePath: String?,
        oneShot provider: OneShotObservationProvider = liveOneShotObservationProvider
    ) async throws -> [ACPModelParameterDefinition] {
        try await definitions(
            agent: agent,
            modelRaw: modelRaw,
            workspacePath: workspacePath,
            oneShot: provider,
            cursorParameterSet: { ACPModelParameterResolver.parameterSet(providerID: .cursor, selectedModelRaw: $0) }
        )
    }

    static func definitionValues(agent: AgentProviderKind, modelRaw: String) -> [Value] {
        definitionValues(
            agent: agent,
            modelRaw: modelRaw,
            cursorParameterSet: { ACPModelParameterResolver.parameterSet(providerID: .cursor, selectedModelRaw: $0) }
        )
    }

    static func definitionValues(
        agent: AgentProviderKind,
        modelRaw: String,
        workspacePath: String?,
        oneShot provider: OneShotObservationProvider = liveOneShotObservationProvider
    ) async throws -> [Value] {
        try await definitionValues(
            agent: agent,
            modelRaw: modelRaw,
            workspacePath: workspacePath,
            oneShot: provider,
            cursorParameterSet: { ACPModelParameterResolver.parameterSet(providerID: .cursor, selectedModelRaw: $0) }
        )
    }

    static func resolve(
        value: Value?,
        agent: AgentProviderKind?,
        modelRaw: String?
    ) throws -> [ACPModelParameterSelection] {
        try resolve(
            value: value,
            agent: agent,
            modelRaw: modelRaw,
            cursorParameterSet: { ACPModelParameterResolver.parameterSet(providerID: .cursor, selectedModelRaw: $0) }
        )
    }

    static func resolve(
        value: Value?,
        agent: AgentProviderKind?,
        modelRaw: String?,
        workspacePath: String?,
        oneShot provider: OneShotObservationProvider = liveOneShotObservationProvider
    ) async throws -> [ACPModelParameterSelection] {
        try await resolve(
            value: value,
            agent: agent,
            modelRaw: modelRaw,
            workspacePath: workspacePath,
            oneShot: provider,
            cursorParameterSet: { ACPModelParameterResolver.parameterSet(providerID: .cursor, selectedModelRaw: $0) }
        )
    }

    static func effectiveSelections(
        _ selections: [ACPModelParameterSelection],
        agentRaw: String?,
        modelRaw: String?
    ) -> [ACPModelParameterSelection] {
        effectiveSelections(
            selections,
            agentRaw: agentRaw,
            modelRaw: modelRaw,
            resolver: ACPModelParameterResolver.effectiveSelections
        )
    }
}

extension ToolOutputFormatter {
    static func buildContentBlocks(
        toolName: String,
        args: [String: Value],
        result: Value,
        emitResources: Bool
    ) -> [MCP.Tool.Content] {
        buildContentBlocks(
            toolName: toolName,
            args: args,
            result: result,
            emitResources: emitResources,
            devinCatalog: { DevinModelCatalog.current },
            codexCatalogRecords: { CodexDynamicModelStore.load() },
            oracleModelID: AIModel.readableOracleModelID
        )
    }

    static func formatAgentManage(args: [String: Value], value: Value) -> [MCP.Tool.Content] {
        formatAgentManage(
            args: args,
            value: value,
            devinCatalog: { DevinModelCatalog.current },
            codexCatalogRecords: { CodexDynamicModelStore.load() }
        )
    }
}
