import Foundation
import RepoPromptTestSupport
import XCTest

/// Cross-window oversight carries another session's transcript text, display names, and delivered
/// message bodies through this surface. A single `debugLog("send \(message)")` added later would
/// republish that content, unredacted, into a log file that the sanitizer never sees and that no
/// response-shape test inspects.
///
/// The lane refusal diagnostic below is the only allowed use of these facilities. If another diagnostic is genuinely
/// needed here, add it deliberately and extend this test with the exact allowed call and the reason
/// its arguments cannot carry overseen content.
///
/// The debug-only, opt-in `WorkspaceRestorePerfLog` is also allowed. It is shared with
/// window/workspace restore. Its oversight call sites are compiled behind `#if DEBUG` and pass only
/// enum-like outcome labels, counts, window IDs, and `shortID` identifier prefixes — never a
/// transcript item, a session or workspace name, a delivered message, a worktree/backup path, or a
/// full session UUID. It is not listed above because a redacted structural counter is exactly the
/// diagnostic this surface needs; a new call site must keep those argument rules.
final class AgentSessionLinkDiagnosticsRedactionGuardTests: XCTestCase {
    /// Every logging facility used anywhere in this repository.
    ///
    /// Matched with a leading non-identifier boundary so `footprint`, `blueprint`, and
    /// `fingerprintLog` do not register as hits.
    private static let forbiddenCalls = [
        "print",
        "debugPrint",
        "dump",
        "NSLog",
        "os_log",
        "Logger",
        "debugLog",
        "steeringDebugLog",
        "logCodex",
        "logCodexDebug",
        "logHandoffDebug",
        "mcpServerViewModelDebugLog",
        "mcpRoutingInternalDebugLog"
    ]

    /// Directories whose entire contents are session-link owned, including future files.
    private static let guardedDirectories = [
        "Sources/RepoPrompt/Features/AgentMode/Runtime/SessionLinks",
        "Sources/RepoPromptAgentRuntime/SessionLinks"
    ]

    private static let laneRefusalDiagnostic = "Sources/RepoPromptAgentRuntime/SessionLinks/AgentSessionLaneModelRefusalDiagnostic.swift"

    /// Session-link files that live outside the guarded directories.
    private static let guardedFiles = [
        "Sources/RepoPromptDomainRuntime/DomainAgentSessionLinkAuthority.swift",
        "Sources/RepoPromptDomainRuntime/DomainAgentSessionLinkModels.swift",
        "Sources/RepoPromptDomainRuntime/DomainAgentSessionOperationAuthorizer.swift",
        "Sources/RepoPromptAgentRuntime/Models/AgentMCPInteractionResponsePayload.swift",
        "Sources/RepoPromptAgentRuntime/Models/AgentWorkflowReference.swift",
        "Sources/RepoPromptMCPToolOutput/AgentSessionLinkInteractionResponse.swift",
        "Sources/RepoPromptMCPToolOutput/AgentSessionLinkResponseRenderer.swift",
        "Sources/RepoPromptMCPToolOutput/AgentMCPToolHelpers.swift",
        "Sources/RepoPrompt/Features/Workspaces/Runtime/WorkspaceAgentFreshAdmission.swift",
        "Sources/RepoPrompt/Features/AgentMode/Runtime/AgentSessionInteractionRuntime+Oversight.swift",
        "Sources/RepoPrompt/Infrastructure/MCP/Agent/AgentSessionLinkMCPToolService.swift",
        "Sources/RepoPrompt/Infrastructure/MCP/Agent/AgentSessionLinkMCPToolService+SendAndParsing.swift",
        "Sources/RepoPrompt/Infrastructure/MCP/Agent/AgentWorkflowReference.swift",
        "Sources/RepoPrompt/Infrastructure/MCP/Agent/AgentSessionTargetOperationGuard.swift",
        "Sources/RepoPrompt/Infrastructure/AI/Prompts/SystemPromptService+SessionLinks.swift",
        "Sources/RepoPrompt/App/AppAgentSessionLinkHost.swift",
        "Sources/RepoPrompt/App/AppAgentSessionLinkHost+Lanes.swift",
        "Sources/RepoPrompt/Features/AgentMode/ViewModels/UI/AgentMonitorPillModels.swift",
        "Sources/RepoPrompt/Features/AgentMode/Views/Components/AgentMonitorPill.swift"
    ]

    func testMonitoringSurfaceEmitsNoLoggingThatCouldCarryMonitoredContent() throws {
        let root = try RepoRoot.url()
        let sources = try guardedSourceURLs(root: root)
        XCTAssertGreaterThan(sources.count, 12, "guard list resolved to too few files; paths likely moved")

        var violations: [String] = []
        var reviewedSinks = 0
        for url in sources {
            var code = try Self.strippingComments(String(contentsOf: url, encoding: .utf8))
            if RepoRoot.relativePath(for: url, relativeTo: root) == Self.laneRefusalDiagnostic {
                // Only the two closed categories can reach this sink. Keep scanning every other call.
                let allowed = #"""
                    package static func record(
                        stage: Stage, reason: Reason,
                        emit: (String) -> Void = { os_log("%{public}@", log: log, type: .default, $0) }
                    ) {
                        emit("Lane model refused stage=\(stage.rawValue) reason=\(reason.code)")
                    }
                """#
                if let range = code.range(of: allowed) {
                    code.removeSubrange(range)
                    reviewedSinks += 1
                } else {
                    XCTFail("Review the lane refusal diagnostic for content safety before changing its log format")
                }
            }
            for call in Self.forbiddenCalls where Self.containsCall(call, in: code) {
                violations.append("\(RepoRoot.relativePath(for: url, relativeTo: root)) calls \(call)(")
            }
        }
        XCTAssertEqual(reviewedSinks, 1, "The lane refusal diagnostic must be scanned exactly once")
        XCTAssertEqual(
            violations,
            [],
            """
            Cross-window oversight source emitted logging. Overseen transcript text, display names, \
            and delivered message bodies pass through here, so any log argument must be proven \
            content-free before this guard is relaxed.
            """
        )
    }

    /// A rename must fail loudly when it leaves an old guarded path.
    func testGuardedPathsAllExist() throws {
        let root = try RepoRoot.url()
        for path in Self.guardedDirectories {
            var isDirectory: ObjCBool = false
            let directory = root.appendingPathComponent(path, isDirectory: true)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory)
                    && isDirectory.boolValue,
                "missing guarded directory \(path)"
            )
        }
        for path in Self.guardedFiles {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path),
                "missing guarded file \(path)"
            )
        }
    }

    // MARK: - Helpers

    private func guardedSourceURLs(root: URL) throws -> [URL] {
        let inDirectories = try Self.guardedDirectories.flatMap { path in
            let directory = root.appendingPathComponent(path, isDirectory: true)
            return try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            ).filter { $0.pathExtension == "swift" }
        }
        return inDirectories + Self.guardedFiles.map { root.appendingPathComponent($0) }
    }

    /// Removes whole-line `//` comments so prose such as "never print the message body" cannot trip
    /// the scan. Trailing comments are deliberately left in place: keeping the scan conservative is
    /// preferable to mis-parsing a `//` inside a string literal.
    private static func strippingComments(_ source: String) -> String {
        source
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    private static func containsCall(_ name: String, in code: String) -> Bool {
        let pattern = "(?<![A-Za-z0-9_.])\(NSRegularExpression.escapedPattern(for: name))\\s*\\("
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(code.startIndex..., in: code)
        return regex.firstMatch(in: code, range: range) != nil
    }
}
