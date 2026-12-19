import MCP
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptMCPToolOutput

typealias AgentOracleExport = RepoPromptMCPToolOutput.AgentOracleExport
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
