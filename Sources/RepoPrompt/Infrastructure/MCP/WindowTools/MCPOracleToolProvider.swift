import Foundation
import JSONSchema
import MCP
import RepoPromptDomainRuntime

@MainActor
final class MCPOracleToolProvider: MCPAppToolProviding {
    let group: MCPAppToolGroup = .oracle

    static let oracleAttachmentsUsageDescription = OracleAttachmentContract.usageDescription()

    static var oracleAttachmentsSchema: JSONSchema {
        let schema = OracleAttachmentContract.schemaProperty()
        do {
            return try JSONDecoder().decode(JSONSchema.self, from: JSONEncoder().encode(schema))
        } catch {
            preconditionFailure("OracleAttachmentContract schema must decode as JSONSchema: \(error)")
        }
    }

    static let additionalOraclesSchema = OracleAdditionalOraclesContract.schemaProperty()

    private let runtime: MCPAppToolBinder
    private let dependencies: MCPAppPhysicalCapabilityAdapters.Execution

    init(runtime: MCPAppToolBinder, execution: MCPAppPhysicalCapabilityAdapters.Execution) {
        self.runtime = runtime
        dependencies = execution
    }

    func buildTools() -> [Tool] {
        [
            runtime.canonicalTool(name: MCPWindowToolName.oracleUtils, freshnessPolicy: .none) { [dependencies] _, args in
                try await dependencies.executeOracleUtils(args)
            },
            runtime.canonicalTool(name: MCPWindowToolName.askOracle, freshnessPolicy: .providerManaged) { [dependencies] _, args in
                try await dependencies.executeAskOracle(args)
            },
            runtime.canonicalTool(name: MCPWindowToolName.oracleSend, freshnessPolicy: .providerManaged) { [dependencies] _, args in
                try await dependencies.executeOracleSend(args)
            }
        ]
    }

    func executeDomainOracleChatLog(
        context _: DomainReadInvocationContext,
        args: [String: Value]
    ) async throws -> Value {
        try await dependencies.executeOracleChatLog(args)
    }
}
