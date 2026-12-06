import Foundation

/// Standalone, stateless Tree-sitter CodeMap extraction engine.
///
/// ``CodeMapEngine`` layers a small, stable `public` facade over `RepoPromptCodeMapCore`'s
/// deterministic parsing and symbol-extraction pipeline without exposing Tree-sitter types
/// or requiring any UI, MCP, or application dependencies.
public struct CodeMapEngine: Sendable {
    /// Shared stateless engine instance.
    public static let shared = CodeMapEngine()

    /// Maximum number of lines parsed before rejecting an input as oversize.
    public static let parseLineLimit: Int = CodeMapSyntaxEngine.parseLineLimit
    /// Maximum number of UTF-16 code units parsed before rejecting an input as oversize.
    public static let parseUTF16Limit: Int = CodeMapSyntaxEngine.parseUTF16Limit
    /// Maximum number of UTF-8 bytes parsed before rejecting an input as oversize.
    public static let parseUTF8Limit: Int = CodeMapSyntaxEngine.parseUTF8Limit

    /// All languages supported by this engine.
    public static var supportedLanguages: [CodeMapLanguage] {
        CodeMapLanguage.allCases
    }

    public init() {}

    /// Resolves a supported language for a file extension (with or without a leading `.`).
    public static func language(forFileExtension fileExtension: String) -> CodeMapLanguage? {
        CodeMapLanguage(fileExtension: fileExtension)
    }

    /// Resolves a supported language from a file URL's path extension.
    public static func language(for url: URL) -> CodeMapLanguage? {
        CodeMapLanguage(url: url)
    }

    /// Returns `true` when the given file extension maps to a supported CodeMap language.
    public static func isSupportedFileExtension(_ fileExtension: String) -> Bool {
        CodeMapLanguage(fileExtension: fileExtension) != nil
    }

    /// Extracts a CodeMap summary from in-memory source text.
    ///
    /// - Parameters:
    ///   - source: Source code text to parse.
    ///   - language: Programming language grammar to apply.
    ///   - path: Optional file or relative path stored on the returned summary.
    /// - Returns: A ``CodeMapFileSummary`` containing extracted symbols and formatted API description.
    ///   When the source parses cleanly but declares no symbols, ``CodeMapFileSummary/hasSymbols`` is `false`.
    public func extract(
        source: String,
        language: CodeMapLanguage,
        path: String? = nil
    ) throws -> CodeMapFileSummary {
        let internalLanguage = language.internalLanguage
        let syntaxOutcome: CodeMapSyntaxQueryOutcome
        do {
            syntaxOutcome = try CodeMapSyntaxEngine.shared.codeMap(
                content: source,
                language: internalLanguage
            )
        } catch let error as CodeMapSyntaxEngineError {
            throw Self.mapSyntaxEngineError(error)
        }

        switch syntaxOutcome {
        case let .captures(captures):
            guard let artifact = CodeMapGenerator.generateSyntaxArtifact(
                from: captures,
                content: source,
                language: internalLanguage
            ) else {
                return .empty(language: language, path: path)
            }
            return CodeMapFileSummary(language: language, path: path, artifact: artifact)
        case let .oversize(reason):
            throw CodeMapError.sourceTooLarge(CodeMapOversizeReason(reason))
        case let .parseFailed(failure):
            throw CodeMapError.parseFailed(reason: failure.rawValue)
        }
    }

    /// Reads and extracts a CodeMap summary for a single source file on disk.
    ///
    /// - Parameters:
    ///   - url: File URL to read.
    ///   - language: Explicit language override; when `nil`, inferred from `url.pathExtension`.
    ///   - relativePath: Optional display/relative path recorded on the returned summary (defaults to `url.path`).
    public func extractFile(
        at url: URL,
        language: CodeMapLanguage? = nil,
        relativePath: String? = nil
    ) throws -> CodeMapFileSummary {
        let resolvedLanguage: CodeMapLanguage
        if let language {
            resolvedLanguage = language
        } else if let inferred = CodeMapLanguage(url: url) {
            resolvedLanguage = inferred
        } else {
            throw CodeMapError.unsupportedLanguage(fileExtension: url.pathExtension)
        }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw CodeMapError.unreadableFile(path: url.path, reason: error.localizedDescription)
        }

        guard let content = Self.decodeText(data) else {
            throw CodeMapError.undecodableFile(path: url.path)
        }

        return try extract(
            source: content,
            language: resolvedLanguage,
            path: relativePath ?? url.path
        )
    }

    /// Recursively extracts CodeMap summaries for all supported files in a directory.
    ///
    /// Results are returned in deterministic lexicographical relative-path order. Per-file
    /// issues (empty files, oversize inputs, undecodable/unreadable files, parse failures)
    /// are recorded in ``CodeMapDirectorySummary/skippedFiles`` rather than aborting the walk.
    public func extractDirectory(
        at directoryURL: URL,
        options: CodeMapOptions = .default
    ) throws -> CodeMapDirectorySummary {
        let canonicalRoot = directoryURL.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonicalRoot.path, isDirectory: &isDirectory) else {
            throw CodeMapError.unreadableFile(path: directoryURL.path, reason: "Directory does not exist")
        }
        guard isDirectory.boolValue else {
            throw CodeMapError.notADirectory(path: directoryURL.path)
        }

        var files: [CodeMapFileSummary] = []
        var skippedFiles: [CodeMapSkippedFile] = []
        var visitedDirectories: Set<String> = [canonicalRoot.path]
        var processedCount = 0
        var truncated = false
        let fileLimit = options.maxFiles.map { max(0, $0) }

        try walkDirectory(
            at: canonicalRoot,
            relativePrefix: "",
            rootPathComponents: canonicalRoot.pathComponents,
            options: options,
            fileLimit: fileLimit,
            visitedDirectories: &visitedDirectories,
            processedCount: &processedCount,
            truncated: &truncated,
            files: &files,
            skippedFiles: &skippedFiles
        )

        return CodeMapDirectorySummary(
            rootPath: canonicalRoot.path,
            files: files,
            skippedFiles: skippedFiles,
            truncated: truncated
        )
    }

    private struct DirectoryEntry {
        enum Kind {
            case directory
            case source(CodeMapLanguage)
        }

        let name: String
        let url: URL
        let kind: Kind

        /// The first character after a directory's name in every descendant path is "/".
        /// Include it when ordering siblings so the walk and maxFiles use full path order.
        var sortKey: String {
            switch kind {
            case .directory: name + "/"
            case .source: name
            }
        }
    }

    private static func directoryEntry(
        _ url: URL,
        rootPathComponents: [String],
        options: CodeMapOptions
    ) -> DirectoryEntry? {
        let name = url.lastPathComponent
        guard options.includeHidden || !name.hasPrefix("."),
              let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
        else {
            return nil
        }

        let targetURL: URL
        let targetValues: URLResourceValues
        if values.isSymbolicLink == true {
            guard options.followSymlinks else { return nil }
            targetURL = url.standardizedFileURL.resolvingSymlinksInPath()
            guard targetURL.pathComponents.starts(with: rootPathComponents),
                  let resolvedValues = try? targetURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            else {
                return nil
            }
            targetValues = resolvedValues
        } else {
            targetURL = url
            targetValues = values
        }

        if targetValues.isDirectory == true {
            guard !options.excludedDirectoryNames.contains(name) else { return nil }
            return DirectoryEntry(name: name, url: targetURL, kind: .directory)
        }

        guard targetValues.isRegularFile == true,
              let language = CodeMapLanguage(url: url),
              options.languages?.contains(language) ?? true
        else {
            return nil
        }
        return DirectoryEntry(name: name, url: targetURL, kind: .source(language))
    }

    private func walkDirectory(
        at directoryURL: URL,
        relativePrefix: String,
        rootPathComponents: [String],
        options: CodeMapOptions,
        fileLimit: Int?,
        visitedDirectories: inout Set<String>,
        processedCount: inout Int,
        truncated: inout Bool,
        files: inout [CodeMapFileSummary],
        skippedFiles: inout [CodeMapSkippedFile]
    ) throws {
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: []
            )
        } catch {
            if relativePrefix.isEmpty {
                throw CodeMapError.unreadableFile(path: directoryURL.path, reason: error.localizedDescription)
            }
            return
        }

        let sortedEntries = entries
            .compactMap { Self.directoryEntry($0, rootPathComponents: rootPathComponents, options: options) }
            .sorted { $0.sortKey < $1.sortKey }

        for entry in sortedEntries {
            if truncated {
                return
            }

            let relativePath = relativePrefix.isEmpty ? entry.name : "\(relativePrefix)/\(entry.name)"
            let language: CodeMapLanguage
            switch entry.kind {
            case .directory:
                let canonicalSubdirPath = entry.url.standardizedFileURL.resolvingSymlinksInPath().path
                guard visitedDirectories.insert(canonicalSubdirPath).inserted else {
                    continue
                }
                try walkDirectory(
                    at: entry.url,
                    relativePrefix: relativePath,
                    rootPathComponents: rootPathComponents,
                    options: options,
                    fileLimit: fileLimit,
                    visitedDirectories: &visitedDirectories,
                    processedCount: &processedCount,
                    truncated: &truncated,
                    files: &files,
                    skippedFiles: &skippedFiles
                )
                continue
            case let .source(sourceLanguage):
                language = sourceLanguage
            }

            if let fileLimit, processedCount >= fileLimit {
                truncated = true
                return
            }

            processedCount += 1
            do {
                let summary = try extractFile(
                    at: entry.url,
                    language: language,
                    relativePath: relativePath
                )
                if summary.hasSymbols || options.includeEmptyFiles {
                    files.append(summary)
                } else {
                    skippedFiles.append(
                        CodeMapSkippedFile(
                            relativePath: relativePath,
                            language: language,
                            reason: .noSymbols
                        )
                    )
                }
            } catch let error as CodeMapError {
                switch error {
                case let .sourceTooLarge(reason):
                    skippedFiles.append(
                        CodeMapSkippedFile(
                            relativePath: relativePath,
                            language: language,
                            reason: .sourceTooLarge(reason)
                        )
                    )
                case .undecodableFile:
                    skippedFiles.append(
                        CodeMapSkippedFile(
                            relativePath: relativePath,
                            language: language,
                            reason: .undecodable
                        )
                    )
                case let .unreadableFile(_, reason):
                    skippedFiles.append(
                        CodeMapSkippedFile(
                            relativePath: relativePath,
                            language: language,
                            reason: .unreadable(reason)
                        )
                    )
                case let .parseFailed(reason):
                    skippedFiles.append(
                        CodeMapSkippedFile(
                            relativePath: relativePath,
                            language: language,
                            reason: .parseFailed(reason)
                        )
                    )
                case .grammarUnavailable, .queryCompilationFailed, .unsupportedLanguage, .notADirectory:
                    throw error
                }
            }
        }
    }

    private static func decodeText(_ data: Data) -> String? {
        if data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16BigEndian)
        }
        if data.starts(with: [0xFF, 0xFE]) {
            return String(data: data, encoding: .utf16LittleEndian)
        }
        return String(data: data, encoding: .utf8)
    }

    private static func mapSyntaxEngineError(_ error: CodeMapSyntaxEngineError) -> CodeMapError {
        switch error {
        case let .missingGrammar(language), let .invalidGrammarABI(language):
            .grammarUnavailable(language: CodeMapLanguage(internalLanguage: language))
        case let .queryCompilation(language, diagnostic):
            .queryCompilationFailed(
                language: CodeMapLanguage(internalLanguage: language),
                diagnostic: diagnostic
            )
        }
    }
}
