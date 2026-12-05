import Foundation

/// Configuration options for ``CodeMapEngine/extractDirectory(at:options:)``.
public struct CodeMapOptions: Equatable, Hashable, Sendable {
    /// Directory names excluded by default during directory traversal.
    public static let defaultExcludedDirectoryNames: Set<String> = [
        ".git",
        ".build",
        ".swiftpm",
        "node_modules",
        "DerivedData",
        "Pods",
        "Carthage",
        "__pycache__",
        ".venv",
        "target",
        "vendor"
    ]

    /// Default directory extraction options.
    public static let `default` = CodeMapOptions()

    /// Restrict extraction to specific languages. When `nil`, all supported languages are included.
    public var languages: Set<CodeMapLanguage>?
    /// Whether files and directories whose names begin with `.` are traversed.
    public var includeHidden: Bool
    /// Directory names skipped recursively during traversal.
    public var excludedDirectoryNames: Set<String>
    /// Whether supported files that parse cleanly with zero extracted symbols are included in ``CodeMapDirectorySummary/files``.
    public var includeEmptyFiles: Bool
    /// Optional cap on the number of supported files processed before stopping traversal.
    public var maxFiles: Int?
    /// Whether to follow symbolic links that resolve within the scan root.
    public var followSymlinks: Bool

    public init(
        languages: Set<CodeMapLanguage>? = nil,
        includeHidden: Bool = false,
        excludedDirectoryNames: Set<String> = Self.defaultExcludedDirectoryNames,
        includeEmptyFiles: Bool = false,
        maxFiles: Int? = nil,
        followSymlinks: Bool = false
    ) {
        self.languages = languages
        self.includeHidden = includeHidden
        self.excludedDirectoryNames = excludedDirectoryNames
        self.includeEmptyFiles = includeEmptyFiles
        self.maxFiles = maxFiles
        self.followSymlinks = followSymlinks
    }
}
