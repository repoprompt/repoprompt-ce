import Foundation

public final class ReviewGitRepositoryFixture: Sendable {
    public let sandbox: URL

    public init(
        name: String = "ReviewGitRepositoryFixture",
        parentDirectory: URL? = nil
    ) throws {
        let parent = (parentDirectory ?? FileManager.default.temporaryDirectory).standardizedFileURL
        sandbox = parent
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
    }

    deinit {
        cleanup()
    }

    public func cleanup() {
        guard FileManager.default.fileExists(atPath: sandbox.path) else { return }
        try? FileManager.default.removeItem(at: sandbox)
    }

    public func makeRepository(named name: String, files: [String: String]) throws -> URL {
        let root = sandbox.appendingPathComponent(name, isDirectory: true).standardizedFileURL
        try initializeRepository(at: root)
        for (path, contents) in files {
            try write(contents, to: path, at: root)
        }
        _ = try runGit(["add", "-A"], at: root)
        try commit("Initial commit", at: root)
        return root
    }

    private static let resolvedGitURL: URL = {
        let env = ProcessInfo.processInfo.environment
        // Resolve the real git binary once so every fixture call avoids /usr/bin/env
        // and the macOS /usr/bin/git xcrun shim overhead.
        if let developerDir = env["DEVELOPER_DIR"], !developerDir.isEmpty {
            let candidate = URL(fileURLWithPath: developerDir)
                .appendingPathComponent("usr/bin/git")
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        let probe = Process()
        let pipe = Pipe()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        probe.arguments = ["--find", "git"]
        probe.standardOutput = pipe
        probe.standardError = FileHandle.nullDevice
        if (try? probe.run()) != nil {
            probe.waitUntilExit()
            if probe.terminationStatus == 0 {
                let path = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) {
                    return URL(fileURLWithPath: path)
                }
            }
        }
        for directory in (env["PATH"] ?? "").split(separator: ":") where directory.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent("git")
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return URL(fileURLWithPath: "/usr/bin/git")
    }()

    public func initializeRepository(at root: URL, separateGitDirectory: URL? = nil) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        for metadata in [root.appendingPathComponent(".git"), separateGitDirectory].compactMap(\.self) {
            do {
                _ = try manager.attributesOfItem(atPath: metadata.path)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                continue
            }
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: metadata.path])
        }

        // Let Git install the local settings during init and own the repository format.
        let template = sandbox.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: template, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: template) }
        let testConfig = """
        [user]
        \tname = RepoPrompt Test
        \temail = repoprompt@example.test
        [commit]
        \tgpgSign = false
        [core]
        \tautocrlf = false

        """
        try testConfig.write(to: template.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        var arguments = ["init", "-q", "-b", "main", "--template=\(template.path)"]
        if let separateGitDirectory {
            arguments.append("--separate-git-dir=\(separateGitDirectory.path)")
        }
        arguments.append(root.path)
        _ = try runGit(arguments, at: sandbox)
    }

    public func write(_ contents: String, to relativePath: String, at root: URL) throws {
        let file = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try contents.write(to: file, atomically: true, encoding: .utf8)
    }

    public func stage(_ relativePath: String, at root: URL) throws {
        _ = try runGit(["add", "--", relativePath], at: root)
    }

    public func commit(_ message: String, at root: URL) throws {
        _ = try runGit(["commit", "-q", "-m", message], at: root)
    }

    public func headBlobOID(for relativePath: String, at root: URL) throws -> String {
        try runGit(["rev-parse", "--verify", "HEAD:\(relativePath)"], at: root)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    @discardableResult
    public func runGit(_ arguments: [String], at root: URL) throws -> String {
        let process = Process()
        let standardOutput = Pipe()
        let standardError = Pipe()
        process.executableURL = Self.resolvedGitURL
        process.arguments = arguments
        process.currentDirectoryURL = root
        process.standardOutput = standardOutput
        process.standardError = standardError
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = sandbox.appendingPathComponent(".gitconfig").path
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["HOME"] = sandbox.path
        environment["LC_ALL"] = "C"
        process.environment = environment
        try process.run()
        process.waitUntilExit()
        let output = standardOutput.fileHandleForReading.readDataToEndOfFile()
        let error = standardError.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "ReviewGitRepositoryFixture.git",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: String(decoding: error, as: UTF8.self)]
            )
        }
        return String(decoding: output, as: UTF8.self)
    }
}
