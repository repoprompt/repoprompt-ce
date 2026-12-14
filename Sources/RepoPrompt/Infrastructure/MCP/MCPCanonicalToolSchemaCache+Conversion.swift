import Foundation
import JSONSchema
import MCP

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

extension MCPCanonicalToolSchemaCache {
    private static let schemaKeys: Set<String> = [
        "enum", "const", "title", "description", "default", "deprecated", "readOnly", "writeOnly", "examples",
        "properties", "additionalProperties", "required", "items", "minItems", "maxItems", "uniqueItems",
        "minLength", "maxLength", "pattern", "format", "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf"
    ]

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
            // The schema decoder only sees keys represented by its CodingKeys.
            return schemaKeys.isDisjoint(with: object.keys) ? .empty : .any
        }
        let type = try requiredString(typeValue, key: "type")

        let title = try optionalString(object["title"], key: "title")
        let description = try optionalString(object["description"], key: "description")
        let defaultValue = try optionalJSONValue(object["default"])
        let examples = try optionalJSONValueArray(object["examples"], key: "examples")
        let enumValues = try optionalJSONValueArray(object["enum"], key: "enum")
        let constValue = try optionalJSONValue(object["const"])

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

    private static func optionalJSONValue(_ value: Value?) throws -> JSONValue? {
        guard let value, value != .null else { return nil }
        return try convertJSONValue(value)
    }

    private static func convertJSONValue(_ value: Value) throws -> JSONValue {
        switch value {
        case .null:
            .null
        case let .bool(flag):
            .bool(flag)
        case let .int(number):
            .int(number)
        case let .double(number) where !number.isFinite:
            throw MCPCanonicalSchemaConversionError.invalidFieldType(key: "value", expected: "a finite number")
        case let .double(number):
            Int(exactly: number).map(JSONValue.int) ?? .double(number)
        case let .string(text):
            .string(text)
        case let .array(elements):
            try .array(elements.map(convertJSONValue))
        case let .object(entries):
            try .object(entries.mapValues(convertJSONValue))
        case let .data(mimeType, data):
            .string(data.dataURLEncoded(mimeType: mimeType))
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
        case let .double(number) where number.isFinite:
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
        return try elements.map(convertJSONValue)
    }

    private static func requiredSchemaArray(_ value: Value, key: String) throws -> [JSONSchema] {
        guard case let .array(elements) = value else {
            throw MCPCanonicalSchemaConversionError.invalidFieldType(key: key, expected: "an array of schemas")
        }
        return try elements.map(schema(from:))
    }
}
