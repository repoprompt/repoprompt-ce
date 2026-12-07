import Foundation

/// Programming languages supported by ``CodeMapEngine``.
public enum CodeMapLanguage: String, CaseIterable, Comparable, Codable, Hashable, Sendable {
    case swift
    case javascript
    case typescript
    case tsx
    case python
    case rust
    case go
    case java
    case c
    case cpp
    case cSharp = "c-sharp"
    case php
    case ruby

    /// Human-readable display name for the language.
    public var displayName: String {
        switch self {
        case .swift: "Swift"
        case .javascript: "JavaScript"
        case .typescript: "TypeScript"
        case .tsx: "TSX"
        case .python: "Python"
        case .rust: "Rust"
        case .go: "Go"
        case .java: "Java"
        case .c: "C"
        case .cpp: "C++"
        case .cSharp: "C#"
        case .php: "PHP"
        case .ruby: "Ruby"
        }
    }

    /// Lowercase file extensions (without leading dot) mapped to this language.
    public var fileExtensions: [String] {
        switch self {
        case .swift: ["swift"]
        case .javascript: ["js"]
        case .typescript: ["ts"]
        case .tsx: ["tsx"]
        case .python: ["py"]
        case .rust: ["rs"]
        case .go: ["go"]
        case .java: ["java"]
        case .c: ["c"]
        case .cpp: ["cpp"]
        case .cSharp: ["cs"]
        case .php: ["php"]
        case .ruby: ["rb"]
        }
    }

    /// Resolves a supported language from a file extension (with or without a leading `.`).
    public init?(fileExtension: String) {
        let normalized = Self.normalizedExtension(fileExtension)
        guard !normalized.isEmpty,
              let internalLanguage = CodeMapSyntaxEngine.extensionToLanguage[normalized]
        else {
            return nil
        }
        self.init(internalLanguage: internalLanguage)
    }

    /// Resolves a supported language from a file URL's path extension.
    public init?(url: URL) {
        self.init(fileExtension: url.pathExtension)
    }

    public static func < (lhs: CodeMapLanguage, rhs: CodeMapLanguage) -> Bool {
        lhs.displayName.localizedCompare(rhs.displayName) == .orderedAscending
    }

    var internalLanguage: LanguageType {
        switch self {
        case .swift: .swift
        case .javascript: .js
        case .typescript: .ts
        case .tsx: .tsx
        case .python: .python
        case .rust: .rust
        case .go: .go
        case .java: .java
        case .c: .c
        case .cpp: .cpp
        case .cSharp: .c_sharp
        case .php: .php
        case .ruby: .ruby
        }
    }

    init(internalLanguage: LanguageType) {
        switch internalLanguage {
        case .swift: self = .swift
        case .js: self = .javascript
        case .ts: self = .typescript
        case .tsx: self = .tsx
        case .python: self = .python
        case .rust: self = .rust
        case .go: self = .go
        case .java: self = .java
        case .c: self = .c
        case .cpp: self = .cpp
        case .c_sharp: self = .cSharp
        case .php: self = .php
        case .ruby: self = .ruby
        }
    }

    private static func normalizedExtension(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(".") {
            return String(trimmed.dropFirst()).lowercased()
        }
        return trimmed.lowercased()
    }
}
