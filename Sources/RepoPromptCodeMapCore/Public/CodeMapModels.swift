import Foundation

// MARK: - Extracted symbol values

/// A function or method parameter extracted by ``CodeMapEngine``.
public struct CodeMapParameter: Codable, Equatable, Hashable, Sendable {
    public let externalName: String?
    public let localName: String
    public let typeName: String?

    public init(externalName: String? = nil, localName: String, typeName: String? = nil) {
        self.externalName = externalName
        self.localName = localName
        self.typeName = typeName
    }

    init(_ info: ParameterInfo) {
        externalName = info.externalName
        localName = info.localName
        typeName = info.typeName
    }
}

/// A stored or declared property on a type extracted by ``CodeMapEngine``.
public struct CodeMapProperty: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let typeName: String?

    public init(name: String, typeName: String? = nil) {
        self.name = name
        self.typeName = typeName
    }

    init(_ info: PropertyInfo) {
        name = info.name
        typeName = info.typeName
    }
}

/// A function or method declaration extracted by ``CodeMapEngine``.
public struct CodeMapFunction: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let parameters: [CodeMapParameter]
    public let returnType: String?
    public let definitionLine: String
    public let lineNumber: Int?

    public init(
        name: String,
        parameters: [CodeMapParameter] = [],
        returnType: String? = nil,
        definitionLine: String,
        lineNumber: Int? = nil
    ) {
        self.name = name
        self.parameters = parameters
        self.returnType = returnType
        self.definitionLine = definitionLine
        self.lineNumber = lineNumber
    }

    init(_ info: FunctionInfo) {
        name = info.name
        parameters = info.parameters.map(CodeMapParameter.init)
        returnType = info.returnType
        definitionLine = info.definitionLine
        lineNumber = info.lineNumber
    }
}

/// A class, struct, or equivalent nominal type extracted by ``CodeMapEngine``.
public struct CodeMapClass: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let methods: [CodeMapFunction]
    public let properties: [CodeMapProperty]

    public init(
        name: String,
        methods: [CodeMapFunction] = [],
        properties: [CodeMapProperty] = []
    ) {
        self.name = name
        self.methods = methods
        self.properties = properties
    }

    init(_ info: ClassInfo) {
        name = info.name
        methods = info.methods.map(CodeMapFunction.init)
        properties = info.properties.map(CodeMapProperty.init)
    }
}

/// An interface, protocol, or trait extracted by ``CodeMapEngine``.
public struct CodeMapInterface: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let methods: [CodeMapFunction]
    public let properties: [CodeMapProperty]

    public init(
        name: String,
        methods: [CodeMapFunction] = [],
        properties: [CodeMapProperty] = []
    ) {
        self.name = name
        self.methods = methods
        self.properties = properties
    }

    init(_ info: InterfaceInfo) {
        name = info.name
        methods = info.methods.map(CodeMapFunction.init)
        properties = info.properties.map(CodeMapProperty.init)
    }
}

/// A type alias declaration extracted by ``CodeMapEngine``.
public struct CodeMapTypeAlias: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let definitionLine: String

    public init(name: String, definitionLine: String) {
        self.name = name
        self.definitionLine = definitionLine
    }

    init(_ info: TypeAliasInfo) {
        name = info.name
        definitionLine = info.definitionLine
    }
}

/// An enumeration declaration extracted by ``CodeMapEngine``.
public struct CodeMapEnum: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let cases: [String]

    public init(name: String, cases: [String] = []) {
        self.name = name
        self.cases = cases
    }

    init(_ info: EnumInfo) {
        name = info.name
        cases = info.cases
    }
}

/// A top-level variable or constant declaration extracted by ``CodeMapEngine``.
public struct CodeMapVariable: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let typeName: String?
    public let definitionLine: String

    public init(name: String, typeName: String? = nil, definitionLine: String) {
        self.name = name
        self.typeName = typeName
        self.definitionLine = definitionLine
    }

    init(_ info: VariableInfo) {
        name = info.name
        typeName = info.typeName
        definitionLine = info.definitionLine
    }
}

// MARK: - File and directory summaries

/// Structured and formatted CodeMap summary for a single source file or snippet.
public struct CodeMapFileSummary: Codable, Equatable, Hashable, Sendable {
    /// Language used to parse the source.
    public let language: CodeMapLanguage
    /// Optional path (or relative path) associated with the source.
    public let path: String?
    /// Whether extraction produced any symbols or declarations.
    public let hasSymbols: Bool
    public let imports: [String]
    public let exports: [String]
    public let classes: [CodeMapClass]
    public let interfaces: [CodeMapInterface]
    public let typeAliases: [CodeMapTypeAlias]
    public let literalUnions: [String]
    public let functions: [CodeMapFunction]
    public let enums: [CodeMapEnum]
    public let globalVariables: [CodeMapVariable]
    public let macros: [String]
    public let referencedTypes: [String]
    /// Types this source declares. A Swift extension does not define the type it extends; that name is
    /// in ``referencedTypes`` instead.
    public let definedTypeNames: Set<String>
    /// Canonical path-free textual CodeMap description (`""` when ``hasSymbols`` is `false`).
    public let apiDescription: String

    public init(
        language: CodeMapLanguage,
        path: String? = nil,
        hasSymbols: Bool,
        imports: [String] = [],
        exports: [String] = [],
        classes: [CodeMapClass] = [],
        interfaces: [CodeMapInterface] = [],
        typeAliases: [CodeMapTypeAlias] = [],
        literalUnions: [String] = [],
        functions: [CodeMapFunction] = [],
        enums: [CodeMapEnum] = [],
        globalVariables: [CodeMapVariable] = [],
        macros: [String] = [],
        referencedTypes: [String] = [],
        definedTypeNames: Set<String> = [],
        apiDescription: String = ""
    ) {
        self.language = language
        self.path = path
        self.hasSymbols = hasSymbols
        self.imports = imports
        self.exports = exports
        self.classes = classes
        self.interfaces = interfaces
        self.typeAliases = typeAliases
        self.literalUnions = literalUnions
        self.functions = functions
        self.enums = enums
        self.globalVariables = globalVariables
        self.macros = macros
        self.referencedTypes = referencedTypes
        self.definedTypeNames = definedTypeNames
        self.apiDescription = apiDescription
    }

    init(language: CodeMapLanguage, path: String?, artifact: CodeMapSyntaxArtifact) {
        self.language = language
        self.path = path
        hasSymbols = true
        imports = artifact.imports
        exports = artifact.exports
        classes = artifact.classes.map(CodeMapClass.init)
        interfaces = artifact.interfaces.map(CodeMapInterface.init)
        typeAliases = artifact.aliases.map(CodeMapTypeAlias.init)
        literalUnions = artifact.literalUnions
        functions = artifact.functions.map(CodeMapFunction.init)
        enums = artifact.enums.map(CodeMapEnum.init)
        globalVariables = artifact.globalVars.map(CodeMapVariable.init)
        macros = artifact.macros
        referencedTypes = artifact.referencedTypes
        definedTypeNames = artifact.definedTypeNames
        apiDescription = artifact.apiDescription
    }

    static func empty(language: CodeMapLanguage, path: String?) -> CodeMapFileSummary {
        CodeMapFileSummary(language: language, path: path, hasSymbols: false)
    }

    /// Renders a textual CodeMap block including optional file header, imports, and API summary.
    public func render() -> String {
        var headerLines: [String] = []
        if let path, !path.isEmpty {
            headerLines.append("File: \(path)")
        }
        if !imports.isEmpty {
            headerLines.append("Imports:")
            headerLines.append(contentsOf: imports.map { "  - \($0)" })
        }

        if headerLines.isEmpty {
            return apiDescription
        }
        let header = headerLines.joined(separator: "\n")
        if apiDescription.isEmpty {
            return header + "\n"
        }
        return header + apiDescription
    }
}

/// Reason a supported source file was skipped during ``CodeMapEngine/extractDirectory(at:options:)``.
public enum CodeMapSkipReason: Codable, Equatable, Hashable, Sendable {
    case noSymbols
    case sourceTooLarge(CodeMapOversizeReason)
    case undecodable
    case unreadable(String)
    case parseFailed(String)
}

/// Record of a supported source file skipped during directory extraction.
public struct CodeMapSkippedFile: Codable, Equatable, Hashable, Sendable {
    public let relativePath: String
    public let language: CodeMapLanguage
    public let reason: CodeMapSkipReason

    public init(relativePath: String, language: CodeMapLanguage, reason: CodeMapSkipReason) {
        self.relativePath = relativePath
        self.language = language
        self.reason = reason
    }
}

/// Result of extracting CodeMaps for a directory tree.
public struct CodeMapDirectorySummary: Codable, Equatable, Hashable, Sendable {
    /// Canonical path of the scanned root directory.
    public let rootPath: String
    /// Extracted file summaries sorted deterministically by relative path.
    public let files: [CodeMapFileSummary]
    /// Supported files encountered that were skipped, sorted deterministically by relative path.
    public let skippedFiles: [CodeMapSkippedFile]
    /// `true` when ``CodeMapOptions/maxFiles`` stopped traversal before all supported files were processed.
    public let truncated: Bool

    public init(
        rootPath: String,
        files: [CodeMapFileSummary],
        skippedFiles: [CodeMapSkippedFile] = [],
        truncated: Bool = false
    ) {
        self.rootPath = rootPath
        self.files = files
        self.skippedFiles = skippedFiles
        self.truncated = truncated
    }

    /// Renders all extracted file summaries in deterministic order.
    public func render() -> String {
        files.map { $0.render() }.joined(separator: "\n")
    }
}

// MARK: - Errors and size limits

/// Reason a source input exceeded ``CodeMapEngine``'s parse limits.
public enum CodeMapOversizeReason: Codable, Equatable, Hashable, Sendable {
    case utf8Bytes(actual: Int, limit: Int)
    case utf16Units(actual: Int, limit: Int)
    case lines(actual: Int, limit: Int)

    init(_ reason: CodeMapSyntaxOversizeReason) {
        switch reason {
        case let .utf8Bytes(actual, limit):
            self = .utf8Bytes(actual: actual, limit: limit)
        case let .utf16Units(actual, limit):
            self = .utf16Units(actual: actual, limit: limit)
        case let .lines(actual, limit):
            self = .lines(actual: actual, limit: limit)
        }
    }
}

/// Errors thrown by ``CodeMapEngine``.
public enum CodeMapError: Error, Equatable, Sendable, LocalizedError {
    case unsupportedLanguage(fileExtension: String)
    case sourceTooLarge(CodeMapOversizeReason)
    case parseFailed(reason: String)
    case grammarUnavailable(language: CodeMapLanguage)
    case queryCompilationFailed(language: CodeMapLanguage, diagnostic: String)
    case notADirectory(path: String)
    case unreadableFile(path: String, reason: String)
    case undecodableFile(path: String)

    public var errorDescription: String? {
        switch self {
        case let .unsupportedLanguage(fileExtension):
            "Unsupported CodeMap language for file extension '\(fileExtension)'."
        case let .sourceTooLarge(reason):
            switch reason {
            case let .utf8Bytes(actual, limit):
                "Source exceeds CodeMap UTF-8 byte limit (\(actual) > \(limit))."
            case let .utf16Units(actual, limit):
                "Source exceeds CodeMap UTF-16 code-unit limit (\(actual) > \(limit))."
            case let .lines(actual, limit):
                "Source exceeds CodeMap line limit (\(actual) > \(limit))."
            }
        case let .parseFailed(reason):
            "CodeMap parsing failed: \(reason)."
        case let .grammarUnavailable(language):
            "Tree-sitter grammar unavailable for \(language.displayName)."
        case let .queryCompilationFailed(language, diagnostic):
            "CodeMap query compilation failed for \(language.displayName): \(diagnostic)"
        case let .notADirectory(path):
            "Expected a directory at '\(path)'."
        case let .unreadableFile(path, reason):
            "Could not read '\(path)': \(reason)"
        case let .undecodableFile(path):
            "Could not decode text file as UTF-8 or UTF-16 at '\(path)'."
        }
    }
}
