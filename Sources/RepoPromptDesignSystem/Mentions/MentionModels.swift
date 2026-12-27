import AppKit
import Foundation

/// Type of entity referenced by a mention: a file, folder, skill, or model.
public enum MentionKind: String, Codable {
    case folder
    case file
    case skill
    case model
}

/// Single suggestion row.
public struct MentionSuggestion: Identifiable, Equatable {
    public let id = UUID()
    public let displayName: String // Text shown in UI
    public let relativePath: String // Repo-relative path or canonical identifier (unique key)
    public let kind: MentionKind
    public var children: [MentionSuggestion]?
    public var subtitle: String? // Optional secondary text (e.g. skill description or model provider)
    public var commitDisplayText: String? // Text inserted after resolving a plain-text @ tag
    /// Optional SF Symbol override (e.g. provider icon for model mentions).
    public var iconSystemName: String?
    /// Opt-in for verified Claude built-ins that do not need argument completion.
    public var submitsOnExactEnter: Bool = false

    public init(
        displayName: String,
        relativePath: String,
        kind: MentionKind,
        children: [MentionSuggestion]? = nil,
        subtitle: String? = nil,
        commitDisplayText: String? = nil,
        iconSystemName: String? = nil,
        submitsOnExactEnter: Bool = false
    ) {
        self.displayName = displayName
        self.relativePath = relativePath
        self.kind = kind
        self.children = children
        self.subtitle = subtitle
        self.commitDisplayText = commitDisplayText
        self.iconSystemName = iconSystemName
        self.submitsOnExactEnter = submitsOnExactEnter
    }
}

/// Payload attached to the attributed token inside the editor.
public struct MentionTokenPayload: Codable, Equatable, Hashable {
    public let relativePath: String
    public let kind: MentionKind

    public init(relativePath: String, kind: MentionKind) {
        self.relativePath = relativePath
        self.kind = kind
    }
}

/// Convenience key so we can tag an attributed range with a payload.
public extension NSAttributedString.Key {
    static let mentionToken = NSAttributedString.Key("MentionTokenAttribute")
}
