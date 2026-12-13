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

enum MCPCanonicalSchemaConversionError: Error, LocalizedError {
    case expectedObjectOrBool
    case invalidFieldType(key: String, expected: String)
    case unknownSchemaType(String)

    var errorDescription: String? {
        switch self {
        case .expectedObjectOrBool:
            "JSON schema must be an object or boolean"
        case let .invalidFieldType(key, expected):
            "JSON schema field '\(key)' must be \(expected)"
        case let .unknownSchemaType(type):
            "Unknown JSON schema type '\(type)'"
        }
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

    static func schema(for definition: MCPDomainToolDefinition) throws -> JSONSchema {
        if let canonical = MCPDomainCanonicalToolDefinitions.definition(named: definition.name),
           canonical.inputSchema == definition.inputSchema,
           let cached = schemasByName[definition.name]
        {
            return cached
        }
        return try schema(from: definition.inputSchema)
    }

    static func schema(from value: Value) throws -> JSONSchema {
        if case let .bool(flag) = value {
            return flag ? .any : .not(.any)
        }
        guard case let .object(object) = value else {
            throw MCPCanonicalSchemaConversionError.expectedObjectOrBool
        }

        if let refValue = object["$ref"] {
            return try .reference(requiredString(refValue, key: "$ref"))
        }
        if let anyOfValue = object["anyOf"] {
            return try .anyOf(requiredSchemaArray(anyOfValue, key: "anyOf"))
        }
        if let allOfValue = object["allOf"] {
            return try .allOf(requiredSchemaArray(allOfValue, key: "allOf"))
        }
        if let oneOfValue = object["oneOf"] {
            return try .oneOf(requiredSchemaArray(oneOfValue, key: "oneOf"))
        }
        if let notValue = object["not"] {
            return try .not(schema(from: notValue))
        }

        guard let typeValue = object["type"] else {
            return object.isEmpty ? .empty : .any
        }
        let type = try requiredString(typeValue, key: "type")

        let title = try optionalString(object["title"], key: "title")
        let description = try optionalString(object["description"], key: "description")
        let defaultValue = object["default"].map(convertJSONValue)
        let examples = try optionalJSONValueArray(object["examples"], key: "examples")
        let enumValues = try optionalJSONValueArray(object["enum"], key: "enum")
        let constValue = object["const"].map(convertJSONValue)

        switch type {
        case "object":
            let propertiesPairs: [(String, JSONSchema)] = try {
                guard let propertiesValue = object["properties"], propertiesValue != .null else {
                    return []
                }
                guard case let .object(propertiesObject) = propertiesValue else {
                    throw MCPCanonicalSchemaConversionError.invalidFieldType(key: "properties", expected: "an object")
                }
                var pairs: [(String, JSONSchema)] = []
                pairs.reserveCapacity(propertiesObject.count)
                for key in propertiesObject.keys.sorted() {
                    if let propertySchema = propertiesObject[key] {
                        try pairs.append((key, schema(from: propertySchema)))
                    }
                }
                return pairs
            }()
            let required = try optionalStringArray(object["required"], key: "required") ?? []
            let additionalProperties: AdditionalProperties? = try {
                guard let raw = object["additionalProperties"], raw != .null else {
                    return nil
                }
                if case let .bool(flag) = raw {
                    return .boolean(flag)
                }
                return try .schema(schema(from: raw))
            }()
            return .object(
                title: title,
                description: description,
                default: defaultValue,
                examples: examples,
                enum: enumValues,
                const: constValue,
                properties: .init(uniqueKeysWithValues: propertiesPairs),
                required: required,
                additionalProperties: additionalProperties
            )

        case "array":
            let items: JSONSchema? = try object["items"].flatMap { $0 == .null ? nil : try schema(from: $0) }
            let minItems = try optionalInt(object["minItems"], key: "minItems")
            let maxItems = try optionalInt(object["maxItems"], key: "maxItems")
            let uniqueItems = try optionalBool(object["uniqueItems"], key: "uniqueItems")
            return .array(
                title: title,
                description: description,
                default: defaultValue,
                examples: examples,
                enum: enumValues,
                const: constValue,
                items: items,
                minItems: minItems,
                maxItems: maxItems,
                uniqueItems: uniqueItems
            )

        case "string":
            let minLength = try optionalInt(object["minLength"], key: "minLength")
            let maxLength = try optionalInt(object["maxLength"], key: "maxLength")
            let pattern = try optionalString(object["pattern"], key: "pattern")
            let format = try optionalString(object["format"], key: "format").map(StringFormat.init(rawValue:))
            return .string(
                title: title,
                description: description,
                default: defaultValue,
                examples: examples,
                enum: enumValues,
                const: constValue,
                minLength: minLength,
                maxLength: maxLength,
                pattern: pattern,
                format: format
            )

        case "number":
            let minimum = try optionalDouble(object["minimum"], key: "minimum")
            let maximum = try optionalDouble(object["maximum"], key: "maximum")
            let exclusiveMinimum = try optionalDouble(object["exclusiveMinimum"], key: "exclusiveMinimum")
            let exclusiveMaximum = try optionalDouble(object["exclusiveMaximum"], key: "exclusiveMaximum")
            let multipleOf = try optionalDouble(object["multipleOf"], key: "multipleOf")
            return .number(
                title: title,
                description: description,
                default: defaultValue,
                examples: examples,
                enum: enumValues,
                const: constValue,
                minimum: minimum,
                maximum: maximum,
                exclusiveMinimum: exclusiveMinimum,
                exclusiveMaximum: exclusiveMaximum,
                multipleOf: multipleOf
            )

        case "integer":
            let minimum = try optionalInt(object["minimum"], key: "minimum")
            let maximum = try optionalInt(object["maximum"], key: "maximum")
            let exclusiveMinimum = try optionalInt(object["exclusiveMinimum"], key: "exclusiveMinimum")
            let exclusiveMaximum = try optionalInt(object["exclusiveMaximum"], key: "exclusiveMaximum")
            let multipleOf = try optionalInt(object["multipleOf"], key: "multipleOf")
            return .integer(
                title: title,
                description: description,
                default: defaultValue,
                examples: examples,
                enum: enumValues,
                const: constValue,
                minimum: minimum,
                maximum: maximum,
                exclusiveMinimum: exclusiveMinimum,
                exclusiveMaximum: exclusiveMaximum,
                multipleOf: multipleOf
            )

        case "boolean":
            return .boolean(
                title: title,
                description: description,
                default: defaultValue
            )

        case "null":
            return .null

        default:
            throw MCPCanonicalSchemaConversionError.unknownSchemaType(type)
        }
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

    private static func convertJSONValue(_ value: Value) -> JSONValue {
        switch value {
        case .null:
            .null
        case let .bool(flag):
            .bool(flag)
        case let .int(number):
            .int(number)
        case let .double(number):
            .double(number)
        case let .string(text):
            .string(text)
        case let .array(elements):
            .array(elements.map(convertJSONValue))
        case let .object(entries):
            .object(entries.mapValues(convertJSONValue))
        case let .data(_, data):
            .string(data.base64EncodedString())
        }
    }

    private static func requiredString(_ value: Value, key: String) throws -> String {
        guard case let .string(text) = value else {
            throw MCPCanonicalSchemaConversionError.invalidFieldType(key: key, expected: "a string")
        }
        return text
    }

    private static func optionalString(_ value: Value?, key: String) throws -> String? {
        guard let value, value != .null else { return nil }
        return try requiredString(value, key: key)
    }

    private static func optionalBool(_ value: Value?, key: String) throws -> Bool? {
        guard let value, value != .null else { return nil }
        guard case let .bool(flag) = value else {
            throw MCPCanonicalSchemaConversionError.invalidFieldType(key: key, expected: "a boolean")
        }
        return flag
    }

    private static func optionalInt(_ value: Value?, key: String) throws -> Int? {
        guard let value, value != .null else { return nil }
        switch value {
        case let .int(number):
            return number
        case let .double(number) where number.isFinite && number.rounded(.towardZero) == number:
            guard let exact = Int(exactly: number) else {
                throw MCPCanonicalSchemaConversionError.invalidFieldType(key: key, expected: "an integer")
            }
            return exact
        default:
            throw MCPCanonicalSchemaConversionError.invalidFieldType(key: key, expected: "an integer")
        }
    }

    private static func optionalDouble(_ value: Value?, key: String) throws -> Double? {
        guard let value, value != .null else { return nil }
        switch value {
        case let .double(number):
            return number
        case let .int(number):
            return Double(number)
        default:
            throw MCPCanonicalSchemaConversionError.invalidFieldType(key: key, expected: "a number")
        }
    }

    private static func optionalStringArray(_ value: Value?, key: String) throws -> [String]? {
        guard let value, value != .null else { return nil }
        guard case let .array(elements) = value else {
            throw MCPCanonicalSchemaConversionError.invalidFieldType(key: key, expected: "an array of strings")
        }
        return try elements.map { try requiredString($0, key: key) }
    }

    private static func optionalJSONValueArray(_ value: Value?, key: String) throws -> [JSONValue]? {
        guard let value, value != .null else { return nil }
        guard case let .array(elements) = value else {
            throw MCPCanonicalSchemaConversionError.invalidFieldType(key: key, expected: "an array")
        }
        return elements.map(convertJSONValue)
    }

    private static func requiredSchemaArray(_ value: Value, key: String) throws -> [JSONSchema] {
        guard case let .array(elements) = value else {
            throw MCPCanonicalSchemaConversionError.invalidFieldType(key: key, expected: "an array of schemas")
        }
        return try elements.map(schema(from:))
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
