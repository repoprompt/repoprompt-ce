//
//  Tool.swift
//  RepoPrompt
//
//  Created by Eric Provencher on 2025-06-20.
//

import Foundation
import JSONSchema
import MCP
import Ontology
import RepoPromptDomainRuntime

public struct Tool: Sendable {
    let name: String
    let description: String
    let inputSchema: JSONSchema
    let annotations: MCP.Tool.Annotations
    public let isEnabledByDefault: Bool
    private let implementation: @Sendable ([String: Value]) async throws -> Value

    /// -----------------------------------------------------------------
    ///  Bridge the strongly-typed Swift return value → `Value`
    /// -----------------------------------------------------------------
    public init(
        name: String,
        description: String,
        inputSchema: JSONSchema,
        annotations: MCP.Tool.Annotations = .init(),
        isEnabledByDefault: Bool = true,
        implementation: @Sendable @escaping ([String: Value]) async throws -> some Encodable
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.annotations = annotations
        self.isEnabledByDefault = isEnabledByDefault
        self.implementation = { input in
            let result = try await implementation(input)

            let encoder = JSONEncoder()
            encoder.userInfo[Ontology.DateTime.timeZoneOverrideKey] = TimeZone.current
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]

            let data = try encoder.encode(result)
            let decoder = JSONDecoder()
            return try decoder.decode(Value.self, from: data)
        }
    }

    public init(
        name: String,
        description: String,
        inputSchema: JSONSchema,
        annotations: MCP.Tool.Annotations = .init(),
        isEnabledByDefault: Bool = true,
        returnsValue implementation: @Sendable @escaping ([String: Value]) async throws -> Value
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.annotations = annotations
        self.isEnabledByDefault = isEnabledByDefault
        self.implementation = implementation
    }

    public func callAsFunction(_ input: [String: Value]) async throws -> Value {
        try await implementation(input)
    }
}

enum MCPCanonicalToolSchemaCache {
    private static let schemasByName: [String: JSONSchema] = {
        var result: [String: JSONSchema] = [:]
        result.reserveCapacity(MCPDomainCanonicalToolDefinitions.definitions.count)
        for definition in MCPDomainCanonicalToolDefinitions.definitions {
            guard let schema = try? schema(from: definition.inputSchema) else { continue }
            result[definition.name] = schema
        }
        return result
    }()

    /// All entry points join one process-wide task. Only creating the task is synchronous
    /// so a main-actor consumer never waits on the catalog's static initializer (REPOPROMPT-1GW).
    private static let preparation = Task.detached(priority: .utility) {
        _ = MCPDomainCanonicalToolDefinitions.warmUp()
        _ = schemasByName.count
    }

    static func startPreparing() {
        _ = preparation
    }

    #if DEBUG
        @TaskLocal static var beforeFirstUseForTesting: (@Sendable () async -> Void)?
    #endif

    static func prepareForUse() async {
        await preparation.value
        #if DEBUG
            await beforeFirstUseForTesting?()
        #endif
    }

    static func schema(for definition: MCPDomainToolDefinition) throws -> JSONSchema {
        if let canonical = MCPDomainCanonicalToolDefinitions.definition(named: definition.name),
           canonical.inputSchema == definition.inputSchema,
           let cached = schemasByName[definition.name]
        {
            return cached
        }
        return try schema(from: definition.inputSchema)
    }

    static func canonicalDefinitionAndSchema(named name: String) -> (MCPDomainToolDefinition, JSONSchema) {
        guard let definition = MCPDomainCanonicalToolDefinitions.definition(named: name) else {
            preconditionFailure("Missing canonical MCP tool definition for '\(name)'")
        }
        if let cached = schemasByName[name] {
            return (definition, cached)
        }
        do {
            let schema = try schema(for: definition)
            return (definition, schema)
        } catch {
            preconditionFailure("Canonical MCP schema for '\(name)' failed to convert to JSONSchema: \(error)")
        }
    }
}

extension Tool {
    /// Builds a tool directly from its canonical definition in `MCPDomainCanonicalToolDefinitions`.
    init(
        canonicalName: String,
        implementation: @Sendable @escaping ([String: Value]) async throws -> some Encodable
    ) {
        let (definition, schema) = MCPCanonicalToolSchemaCache.canonicalDefinitionAndSchema(named: canonicalName)
        self.init(
            name: definition.name,
            description: definition.description,
            inputSchema: schema,
            annotations: definition.annotations.mcpAnnotations,
            isEnabledByDefault: definition.isEnabledByDefault,
            implementation: implementation
        )
    }

    /// Builds a `Value`-returning tool directly from its canonical definition in `MCPDomainCanonicalToolDefinitions`.
    init(
        canonicalName: String,
        returnsValue implementation: @Sendable @escaping ([String: Value]) async throws -> Value
    ) {
        let (definition, schema) = MCPCanonicalToolSchemaCache.canonicalDefinitionAndSchema(named: canonicalName)
        self.init(
            name: definition.name,
            description: definition.description,
            inputSchema: schema,
            annotations: definition.annotations.mcpAnnotations,
            isEnabledByDefault: definition.isEnabledByDefault,
            returnsValue: implementation
        )
    }

    /// Reprojects canonical schema metadata without adding another execution wrapper.
    /// The supplied tool already owns the app `runTool` envelope.
    init(canonicalizing implementation: Tool) throws {
        let binding = try implementation.domainBinding()
        let schema = try MCPCanonicalToolSchemaCache.schema(for: binding.definition)
        self.init(
            name: binding.definition.name,
            description: binding.definition.description,
            inputSchema: schema,
            annotations: binding.definition.annotations.mcpAnnotations,
            isEnabledByDefault: binding.definition.isEnabledByDefault,
            returnsValue: { arguments in
                try await implementation(arguments)
            }
        )
    }

    init(domainBinding: MCPDomainToolBinding) throws {
        let schema = try MCPCanonicalToolSchemaCache.schema(for: domainBinding.definition)
        self.init(
            name: domainBinding.definition.name,
            description: domainBinding.definition.description,
            inputSchema: schema,
            annotations: domainBinding.definition.annotations.mcpAnnotations,
            isEnabledByDefault: domainBinding.definition.isEnabledByDefault,
            returnsValue: { arguments in
                try await domainBinding(arguments)
            }
        )
    }

    @MainActor
    init(
        domainBinding: MCPDomainToolBinding,
        runtime: MCPAppToolBinder
    ) throws {
        let schema = try MCPCanonicalToolSchemaCache.schema(for: domainBinding.definition)
        self = runtime.tool(
            name: domainBinding.definition.name,
            freshnessPolicy: .providerManaged,
            description: domainBinding.definition.description,
            annotations: domainBinding.definition.annotations.mcpAnnotations,
            inputSchema: schema,
            isEnabledByDefault: domainBinding.definition.isEnabledByDefault
        ) { _, arguments in
            try await domainBinding(arguments)
        }
    }

    func domainBinding() throws -> MCPDomainToolBinding {
        let definition: MCPDomainToolDefinition = if let canonical = MCPDomainCanonicalToolDefinitions.definition(named: name) {
            canonical
        } else {
            try MCPDomainToolDefinition(
                name: name,
                description: description,
                inputSchema: Value(inputSchema),
                annotations: MCPDomainToolAnnotations(
                    title: annotations.title,
                    readOnlyHint: annotations.readOnlyHint,
                    destructiveHint: annotations.destructiveHint,
                    idempotentHint: annotations.idempotentHint,
                    openWorldHint: annotations.openWorldHint
                ),
                isEnabledByDefault: isEnabledByDefault
            )
        }
        return MCPDomainToolBinding(definition: definition) { arguments in
            try await self(arguments)
        }
    }
}

extension MCPDomainToolAnnotations {
    var mcpAnnotations: MCP.Tool.Annotations {
        .init(
            title: title,
            readOnlyHint: readOnlyHint,
            destructiveHint: destructiveHint,
            idempotentHint: idempotentHint,
            openWorldHint: openWorldHint
        )
    }
}

extension MCP.Tool.Annotations {
    static let repoPromptLocalReadOnly = Self(
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false
    )

    static let repoPromptLocalEphemeralState = Self(
        readOnlyHint: false,
        destructiveHint: false,
        openWorldHint: false
    )

    static let repoPromptLocalPersistentSettings = Self(
        readOnlyHint: false,
        destructiveHint: true,
        idempotentHint: true,
        openWorldHint: false
    )

    static let repoPromptLocalDestructive = Self(
        readOnlyHint: false,
        destructiveHint: true,
        openWorldHint: false
    )
}
