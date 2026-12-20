import Foundation
import MCP
import RepoPromptShared

/// Single production schema authority for the complete MCP surface.
///
/// App and standalone hosts share the Swift definitions under CanonicalToolDefinitions.
/// Snapshot and fingerprint tests cover every catalog entry.
package enum MCPDomainCanonicalToolDefinitions {
    package static let appSettingsGroupNames = [
        "ui", "prompt_packaging", "models", "context_builder", "mcp", "code_maps", "file_system", "agent_mode", "notifications"
    ]

    package static let definitions: [MCPDomainToolDefinition] = {
        let tools = [
            appSettingsDefinition,
            bindContextDefinition,
            manageWorkspacesDefinition,
            manageSelectionDefinition,
            fileActionsDefinition,
            getCodeStructureDefinition,
            getFileTreeDefinition,
            readFileDefinition,
            fileSearchDefinition,
            workspaceContextDefinition,
            promptDefinition,
            applyEditsDefinition,
            oracleUtilsDefinition,
            askOracleDefinition,
            oracleSendDefinition,
            oracleChatLogDefinition,
            gitDefinition,
            manageWorktreeDefinition,
            contextBuilderDefinition,
            askUserDefinition,
            agentExploreDefinition,
            agentRunDefinition,
            agentManageDefinition(includeOwnedSubagentCleanup: true),
            agentSessionLinkDefinition,
            MCPDomainSessionAdminToolDefinition.definition,
            becomeOverseerDefinition,
            agentSelfDefinition,
            AgentSelfNoopTool.definition,
            selfConfigureWakeDefinition,
            shareThoughtsDefinition,
            setStatusDefinition,
            waitForNextInstructionDefinition,
            historyDefinition
        ]
        precondition(tools.map(\.name) == MCPDomainToolCatalog.orderedToolNames, "Invalid canonical MCP domain tool definitions")
        return tools
    }()

    package static let agentManageWithoutOwnedSubagentCleanup: MCPDomainToolDefinition =
        agentManageDefinition(includeOwnedSubagentCleanup: false)

    package static func definition(named name: String) -> MCPDomainToolDefinition? {
        definitionsByName[name]
    }

    /// Build the name index on the calling executor.
    /// Run off the main actor. Returns the number of indexed tools.
    package static func warmUp() -> Int {
        definitionsByName.count
    }

    /// Deterministic, human-readable review projection. Runtime composition never loads this
    /// representation; the checked-in generated artifact is guarded byte-for-byte by tests.
    package static func reviewSnapshotData() throws -> Data {
        struct Provenance: Encodable {
            let formatVersion: Int
            let authority: String
            let generatedFrom: String
            let regeneration: String
        }
        struct Snapshot: Encodable {
            let provenance: Provenance
            let tools: [MCPDomainToolDefinition]
        }

        let snapshot = Snapshot(
            provenance: Provenance(
                formatVersion: 1,
                authority: "generated-review-projection-only",
                generatedFrom: "Sources/RepoPromptDomainRuntime/MCPDomainCanonicalToolDefinitions.swift",
                regeneration: "mkdir -p .build && touch .build/update-mcp-domain-schema-review-snapshot && make dev-test FILTER=DirectHeadlessCompositionTests/testCanonicalDefinitionsMatchReadableGeneratedReviewSnapshot"
            ),
            tools: definitions
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(snapshot)
        data.append(0x0A)
        return data
    }

    private static let definitionsByName = Dictionary(
        uniqueKeysWithValues: definitions.map { ($0.name, $0) }
    )

    // MARK: Schema Builders

    static func objectSchema(
        description: String? = nil,
        properties: [String: Value],
        required: [String]? = nil,
        additionalProperties: Bool? = nil,
        minProperties: Int? = nil
    ) -> Value {
        var schema: [String: Value] = [
            "type": .string("object"),
            "properties": .object(properties)
        ]
        if let description { schema["description"] = .string(description) }
        if let required { schema["required"] = .array(required.map(Value.string)) }
        if let additionalProperties { schema["additionalProperties"] = .bool(additionalProperties) }
        if let minProperties { schema["minProperties"] = .int(minProperties) }
        return .object(schema)
    }

    static func stringProp(
        _ description: String? = nil,
        enum values: [String]? = nil,
        default defaultValue: String? = nil,
        format: String? = nil,
        minLength: Int? = nil,
        maxLength: Int? = nil,
        pattern: String? = nil
    ) -> Value {
        var property: [String: Value] = ["type": .string("string")]
        if let description { property["description"] = .string(description) }
        if let values { property["enum"] = .array(values.map(Value.string)) }
        if let defaultValue { property["default"] = .string(defaultValue) }
        if let format { property["format"] = .string(format) }
        if let minLength { property["minLength"] = .int(minLength) }
        if let maxLength { property["maxLength"] = .int(maxLength) }
        if let pattern { property["pattern"] = .string(pattern) }
        return .object(property)
    }

    static func boolProp(_ description: String? = nil, default defaultValue: Bool? = nil) -> Value {
        var property: [String: Value] = ["type": .string("boolean")]
        if let description { property["description"] = .string(description) }
        if let defaultValue { property["default"] = .bool(defaultValue) }
        return .object(property)
    }

    static func intProp(
        _ description: String? = nil,
        enum values: [Int]? = nil,
        default defaultValue: Int? = nil
    ) -> Value {
        var property: [String: Value] = ["type": .string("integer")]
        if let description { property["description"] = .string(description) }
        if let values { property["enum"] = .array(values.map(Value.int)) }
        if let defaultValue { property["default"] = .int(defaultValue) }
        return .object(property)
    }

    static func numberProp(_ description: String? = nil) -> Value {
        var property: [String: Value] = ["type": .string("number")]
        if let description { property["description"] = .string(description) }
        return .object(property)
    }

    static func arrayProp(_ description: String? = nil, items: Value, maxItems: Int? = nil) -> Value {
        var property: [String: Value] = ["type": .string("array"), "items": items]
        if let description { property["description"] = .string(description) }
        if let maxItems { property["maxItems"] = .int(maxItems) }
        return .object(property)
    }

    static func modelParametersProp(operations: String) -> Value {
        arrayProp(
            "[\(operations)] Exact provider parameters for app-backed Cursor sessions, advertised by agent_manage.list_agents for the selected model. Unknown config IDs or values are rejected before the session starts. Standalone headless sessions do not support parameter overrides.",
            items: objectSchema(
                properties: [
                    "config_id": stringProp("Exact provider config identifier from model_parameters[].config_id."),
                    "value": stringProp("Exact advertised choice value from model_parameters[].choices[].value.")
                ],
                required: ["config_id", "value"]
            )
        )
    }
}
