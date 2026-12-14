import Darwin
import Foundation
import os
@testable import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptProcess
import XCTest

final class GrokBuildDevinProviderTests: XCTestCase {
    func testOneShotLaunchIsolatesImportsAndSessionStorageAndPreservesAPIKey() {
        for apiKey in [nil, "xai-test-key-123"] as [String?] {
            let environment = GrokBuildOneShotHeadlessAgentProvider.launchEnvironment(apiKey: apiKey)
            XCTAssertEqual(environment["GROK_CLAUDE_MCPS_ENABLED"], "0")
            XCTAssertEqual(environment["GROK_CURSOR_MCPS_ENABLED"], "0")
            XCTAssertEqual(environment["GROK_CLAUDE_HOOKS_ENABLED"], "0")
            XCTAssertEqual(environment["GROK_CURSOR_HOOKS_ENABLED"], "0")
            XCTAssertEqual(environment["GROK_SESSION_SEARCH"], "0")
            XCTAssertEqual(environment["GROK_STORAGE_MODE"], "local")
            XCTAssertEqual(environment["XAI_API_KEY"], apiKey)
            XCTAssertNil(environment["HOME"])
            XCTAssertNil(environment["GROK_HOME"])
        }
    }

    func testOneShotCleanupUsesEffectiveHomeAndRemovesEntireOwnedFolder() async throws {
        for homeSelection in ["default", "empty override", "absolute override", "relative override"] {
            let root = try makeOneShotFixtureRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let promptDirectory = root.appendingPathComponent("rp-grok-oneshot-request", isDirectory: true)
            try FileManager.default.createDirectory(at: promptDirectory, withIntermediateDirectories: true)
            let home = root.appendingPathComponent("home", isDirectory: true)
            let defaultGrokHome = home.appendingPathComponent(".grok", isDirectory: true)
            var environment = ["HOME": home.path]
            let grokHome: URL
            switch homeSelection {
            case "empty override":
                environment["GROK_HOME"] = ""
                grokHome = defaultGrokHome
            case "absolute override":
                grokHome = root.appendingPathComponent("custom-grok", isDirectory: true)
                environment["GROK_HOME"] = grokHome.path
            case "relative override":
                environment["GROK_HOME"] = "relative-grok"
                grokHome = promptDirectory.appendingPathComponent("relative-grok", isDirectory: true)
            default:
                grokHome = defaultGrokHome
            }
            let encodedCWD = try encodedOneShotCWD(resolvedOneShotCWD(promptDirectory))
            let owned = grokHome.appendingPathComponent("sessions/\(encodedCWD)", isDirectory: true)
            try makeStoredOneShotSession(at: owned)
            let neighborDirectory = grokHome.appendingPathComponent("sessions/rp-grok-oneshot-request-fedcba9876543210")
            let neighbor = neighborDirectory.appendingPathComponent("prompt_history.jsonl")
            let configFile = grokHome.appendingPathComponent("config.toml")
            try writeOneShotFixture("existing config", to: configFile)
            let unselectedSession = defaultGrokHome.appendingPathComponent("sessions/\(encodedCWD)")
            if homeSelection == "absolute override" {
                try makeStoredOneShotSession(at: unselectedSession)
            }

            try await GrokBuildOneShotHeadlessAgentProvider.withRequestCleanup(
                promptDirectory: promptDirectory,
                environment: environment
            ) {
                // A newly appeared, similarly named folder with incomplete metadata
                // is not owned by this request, even when it shares the cwd basename.
                try writeOneShotFixture("neighbor prompt", to: neighbor)
                try writeOneShotFixture("/incomplete", to: neighborDirectory.appendingPathComponent(".cwd"))
            }

            XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path), homeSelection)
            XCTAssertFalse(FileManager.default.fileExists(atPath: promptDirectory.path), homeSelection)
            // A relative Grok home lives inside the request cwd and is request-owned too.
            if homeSelection != "relative override" {
                XCTAssertEqual(try String(contentsOf: neighbor, encoding: .utf8), "neighbor prompt", homeSelection)
                XCTAssertEqual(try String(contentsOf: configFile, encoding: .utf8), "existing config", homeSelection)
            }
            if homeSelection == "absolute override" {
                XCTAssertTrue(FileManager.default.fileExists(atPath: unselectedSession.path))
            }
        }
    }

    func testOneShotCleanupUsesResolvedWorkingDirectoryIdentity() async throws {
        let root = try makeOneShotFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let physicalParent = root.appendingPathComponent("physical", isDirectory: true)
        let physicalCWD = physicalParent.appendingPathComponent("rp-grok-oneshot-request", isDirectory: true)
        try FileManager.default.createDirectory(at: physicalCWD, withIntermediateDirectories: true)
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: physicalParent)
        let promptDirectory = alias.appendingPathComponent(physicalCWD.lastPathComponent, isDirectory: true)
        let grokHome = root.appendingPathComponent("grok-home", isDirectory: true)
        let owned = try grokHome.appendingPathComponent(
            "sessions/\(encodedOneShotCWD(resolvedOneShotCWD(promptDirectory)))"
        )
        let logicalPathSession = grokHome.appendingPathComponent(
            "sessions/\(encodedOneShotCWD(promptDirectory.path))"
        )
        XCTAssertNotEqual(owned, logicalPathSession)
        try makeStoredOneShotSession(at: owned)
        try makeStoredOneShotSession(at: logicalPathSession)

        try await GrokBuildOneShotHeadlessAgentProvider.withRequestCleanup(
            promptDirectory: promptDirectory,
            environment: ["GROK_HOME": grokHome.path]
        ) {}

        XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: physicalCWD.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: logicalPathSession.path))
    }

    func testOneShotCleanupPreservesSymlinkThenParentHomePaths() async throws {
        for key in ["GROK_HOME", "HOME"] {
            for absolute in [false, true] {
                let label = "\(key), \(absolute ? "absolute" : "relative")"
                let root = try makeOneShotFixtureRoot()
                defer { try? FileManager.default.removeItem(at: root) }
                let requests = root.appendingPathComponent("requests", isDirectory: true)
                let promptDirectory = requests.appendingPathComponent("rp-grok-oneshot-request", isDirectory: true)
                let actual = root.appendingPathComponent("actual", isDirectory: true)
                try FileManager.default.createDirectory(at: promptDirectory, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: actual.appendingPathComponent("child"), withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(
                    atPath: requests.appendingPathComponent("grok-link").path,
                    withDestinationPath: "../actual/child"
                )
                let physicalCWD = try resolvedOneShotCWD(promptDirectory)
                let relativeHome = "../grok-link/../grok-home"
                let homePath = absolute ? try resolvedOneShotCWD(requests) + "/grok-link/../grok-home" : relativeHome
                let suffix = key == "HOME" ? "grok-home/.grok/sessions" : "grok-home/sessions"
                let encoded = encodedOneShotCWD(physicalCWD)
                // The symlink points into actual/child: the following .. reaches
                // actual, not requests. Expected storage is outside the private cwd.
                let owned = actual.appendingPathComponent("\(suffix)/\(encoded)")
                let decoy = requests.appendingPathComponent("\(suffix)/\(encoded)")
                try makeStoredOneShotSession(at: decoy)

                try await GrokBuildOneShotHeadlessAgentProvider.withRequestCleanup(
                    promptDirectory: promptDirectory,
                    environment: [key: homePath]
                ) {
                    // Home does not exist when cleanup addressing is captured.
                    try makeStoredOneShotSession(at: owned)
                    let filesystemHome = try XCTUnwrap(realpath(physicalCWD + "/" + relativeHome, nil))
                    defer { free(filesystemHome) }
                    XCTAssertEqual(String(cString: filesystemHome), try resolvedOneShotCWD(actual.appendingPathComponent("grok-home")), label)
                }

                XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path), label)
                XCTAssertEqual(try? String(contentsOf: decoy.appendingPathComponent("prompt_history.jsonl"), encoding: .utf8), "fixture prompt", label)
                XCTAssertFalse(FileManager.default.fileExists(atPath: promptDirectory.path), label)
            }
        }
    }

    func testOneShotRefusesOverLongPhysicalCWDBeforeLaunchWithoutDeletingSessions() async throws {
        let root = try makeOneShotFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let promptDirectory = root
            .appendingPathComponent(String(repeating: "中", count: 30), isDirectory: true)
            .appendingPathComponent("rp-grok-oneshot-request", isDirectory: true)
        try FileManager.default.createDirectory(at: promptDirectory, withIntermediateDirectories: true)
        let resolvedCWD = try resolvedOneShotCWD(promptDirectory)
        XCTAssertGreaterThan(encodedOneShotCWD(resolvedCWD).utf8.count, 255)
        let grokHome = root.appendingPathComponent("grok-home", isDirectory: true)
        let neighbor = grokHome.appendingPathComponent("sessions/rp-grok-oneshot-request-fedcba9876543210")
        try makeStoredOneShotSession(at: neighbor)
        var operationInvoked = false
        var removedItems: [URL] = []

        do {
            try await GrokBuildOneShotHeadlessAgentProvider.withRequestCleanup(
                promptDirectory: promptDirectory,
                environment: ["GROK_HOME": grokHome.path],
                removeItem: { url in
                    removedItems.append(url)
                    try FileManager.default.removeItem(at: url)
                }
            ) {
                operationInvoked = true
            }
            XCTFail("Expected pre-launch refusal for a hashed cwd")
        } catch let AIProviderError.invalidConfiguration(detail) {
            XCTAssertTrue(detail.contains("255 bytes"))
            XCTAssertTrue(detail.contains("shorter temporary directory"))
        } catch {
            XCTFail("Expected actionable pre-launch refusal, got \(error)")
        }

        XCTAssertFalse(operationInvoked, "The request operation must not reach process launch")
        XCTAssertEqual(removedItems, [promptDirectory], "Only the unused request cwd may be removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: promptDirectory.path))
        XCTAssertEqual(try String(contentsOf: neighbor.appendingPathComponent("prompt_history.jsonl"), encoding: .utf8), "fixture prompt")
    }

    func testOneShotCleanupWithoutStoredSessionDoesNotCreateGrokHome() async throws {
        let root = try makeOneShotFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let promptDirectory = root.appendingPathComponent("rp-grok-oneshot-request", isDirectory: true)
        try FileManager.default.createDirectory(at: promptDirectory, withIntermediateDirectories: true)
        let grokHome = root.appendingPathComponent("absent-grok-home", isDirectory: true)

        try await GrokBuildOneShotHeadlessAgentProvider.withRequestCleanup(
            promptDirectory: promptDirectory,
            environment: ["GROK_HOME": grokHome.path]
        ) {}

        XCTAssertFalse(FileManager.default.fileExists(atPath: promptDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: grokHome.path))
    }

    func testOneShotCleanupFailureReportsBoundedDiagnosticWithoutReplacingOutcome() async throws {
        for outcome in ["completed", "failed", "timed out", "cancelled"] {
            let root = try makeOneShotFixtureRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let promptDirectory = root.appendingPathComponent("rp-grok-oneshot-request", isDirectory: true)
            try FileManager.default.createDirectory(at: promptDirectory, withIntermediateDirectories: true)
            let grokHome = root.appendingPathComponent("grok-home", isDirectory: true)
            let owned = try grokHome.appendingPathComponent("sessions/\(encodedOneShotCWD(resolvedOneShotCWD(promptDirectory)))")
            try makeStoredOneShotSession(at: owned)
            let deletionError = NSError(
                domain: "private-prompt-domain",
                code: NSFileWriteNoPermissionError,
                userInfo: [NSLocalizedDescriptionKey: String(repeating: "SECRET_PROMPT_CONTENT", count: 100)]
            )
            let requestError = NSError(domain: "GrokBuildCLI", code: 7, userInfo: [NSLocalizedDescriptionKey: outcome])
            var diagnostics: [String] = []

            do {
                let response = try await GrokBuildOneShotHeadlessAgentProvider.withRequestCleanup(
                    promptDirectory: promptDirectory,
                    environment: ["GROK_HOME": grokHome.path],
                    removeItem: { url in
                        if url.standardizedFileURL.path == owned.standardizedFileURL.path { throw deletionError }
                        try FileManager.default.removeItem(at: url)
                    },
                    reportFailure: { diagnostics.append($0) }
                ) {
                    if outcome == "completed" { return "fixture response" }
                    if outcome == "cancelled" { throw CancellationError() }
                    throw requestError
                }
                XCTAssertEqual(outcome, "completed")
                XCTAssertEqual(response, "fixture response")
            } catch {
                if outcome == "cancelled" {
                    XCTAssertTrue(error is CancellationError)
                } else {
                    XCTAssertNotEqual(outcome, "completed")
                    XCTAssertTrue(error as NSError === requestError, "Original request error must remain primary")
                }
            }

            XCTAssertEqual(diagnostics.count, 1, outcome)
            let diagnostic = try XCTUnwrap(diagnostics.first)
            XCTAssertTrue(diagnostic.contains("cleanup failed"))
            XCTAssertTrue(diagnostic.contains("\(NSFileWriteNoPermissionError)"))
            XCTAssertLessThanOrEqual(diagnostic.utf8.count, 160)
            XCTAssertFalse(diagnostic.contains("SECRET_PROMPT_CONTENT"))
            XCTAssertFalse(diagnostic.contains(deletionError.domain))
            XCTAssertFalse(diagnostic.contains(owned.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: owned.path), outcome)
            XCTAssertFalse(FileManager.default.fileExists(atPath: promptDirectory.path), outcome)
        }
    }

    func testNonAgentAdapterMapsNonSuccessfulStopsToIncomplete() {
        let incompleteStopReasons = [
            "max_tokens",
            "max_turn_requests",
            "cancelled",
            "refusal",
            "future_reason"
        ]
        for stopReason in incompleteStopReasons {
            let normalized = GrokBuildCLIProvider.test_normalizedTerminalResult(
                AIStreamResult(
                    type: "message_stop",
                    text: nil,
                    promptTokens: 11,
                    completionTokens: 7,
                    providerSessionID: "session-1",
                    stopReason: stopReason,
                    contextUsedTokens: 13
                )
            )

            XCTAssertEqual(normalized.type, AIStreamResult.incompleteType, stopReason)
            XCTAssertEqual(normalized.stopReason, stopReason, stopReason)
            XCTAssertEqual(normalized.promptTokens, 11, stopReason)
            XCTAssertEqual(normalized.completionTokens, 7, stopReason)
            XCTAssertEqual(normalized.providerSessionID, "session-1", stopReason)
            XCTAssertEqual(normalized.contextUsedTokens, 13, stopReason)
        }
    }

    func testNonAgentAdapterKeepsSuccessfulStopsCompleted() {
        let successfulStopReasons = [
            "end_turn",
            "stop",
            "stop_sequence",
            "completed",
            "complete"
        ]
        for stopReason in successfulStopReasons {
            let normalized = GrokBuildCLIProvider.test_normalizedTerminalResult(
                AIStreamResult(
                    type: "message_stop",
                    text: nil,
                    stopReason: stopReason
                )
            )

            XCTAssertEqual(normalized.type, "message_stop", stopReason)
            XCTAssertEqual(normalized.stopReason, stopReason, stopReason)
        }

        let missingReason = GrokBuildCLIProvider.test_normalizedTerminalResult(
            AIStreamResult(type: "message_stop", text: nil)
        )
        XCTAssertEqual(missingReason.type, "message_stop")
    }

    func testNonAgentCompletionPrefersAuthoritativeFinalContent() {
        XCTAssertEqual(
            GrokBuildCLIProvider.test_resolvedCompletionText(
                streamedParts: ["draft ", "answer"],
                finalContent: "final answer"
            ),
            "final answer"
        )
        XCTAssertEqual(
            GrokBuildCLIProvider.test_resolvedCompletionText(
                streamedParts: ["streamed ", "answer"],
                finalContent: nil
            ),
            "streamed answer"
        )
    }

    private func makeOneShotFixtureRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GrokOneShotCleanup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func resolvedOneShotCWD(_ directory: URL) throws -> String {
        guard let path = realpath(directory.path, nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { free(path) }
        return String(cString: path)
    }

    private func encodedOneShotCWD(_ cwd: String) -> String {
        cwd.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"))!
    }

    private func makeStoredOneShotSession(at directory: URL) throws {
        try writeOneShotFixture("fixture prompt", to: directory.appendingPathComponent("prompt_history.jsonl"))
        try writeOneShotFixture("fixture system", to: directory.appendingPathComponent("session-id/system_prompt.txt"))
        try writeOneShotFixture("opaque artifact", to: directory.appendingPathComponent("session-id/attachments/opaque.txt"))
    }

    private func writeOneShotFixture(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func testOracleAgentMessageAndConfigPreserveAttachmentsAndDisableMCP() {
        let image = OracleAttachment(payload: .image(.png, Data([1, 2, 3])), fileName: "image.png", title: "Diagram")
        let message = DevinCLIProvider.test_makeAgentMessage(from: AIMessage(
            systemPrompt: "Return Markdown.",
            conversationMessages: [.init(role: .user, content: "Describe the image.")],
            attachments: [image],
            temperature: nil,
            promptSectionsOrder: PromptAssemblyBuilder.defaultSectionOrder,
            disabledPromptSections: []
        ))

        XCTAssertEqual(message.attachments, [image])
        XCTAssertTrue(message.systemPrompt.contains("Return Markdown."))
        XCTAssertTrue(message.systemPrompt.contains("Do not use any tools"))
        XCTAssertTrue(message.userMessage.contains("Describe the image."))
        XCTAssertFalse(message.userMessage.contains("Do not use any tools"))
        XCTAssertNil(message.resumeSessionID)

        let config = DevinCLIProvider(
            host: FixtureDevinCLIHost(),
            config: DevinAgentConfig(commandName: "custom-devin", additionalPathHints: ["/custom/bin"]),
            launchResolver: makeDevinResolver(environment: [:])
        ).test_makeOracleConfig(modelName: "claude-opus-4-6")
        XCTAssertEqual(config.commandName, "custom-devin")
        XCTAssertEqual(config.additionalPathHints, ["/custom/bin"])
        XCTAssertEqual(config.modelString, "claude-opus-4-6")
        XCTAssertFalse(config.includeRepoPromptMCPServer)
    }
}

extension GrokBuildDevinProviderTests {
    func testGrokSelectionFailurePrecedesLaunchProbeAndKeyRead() async throws {
        let events = FixtureEvents()
        let host = FixtureGrokOneShotHost(events: events, rejectSelection: true)
        let provider = GrokBuildOneShotHeadlessAgentProvider(
            host: host,
            config: GrokBuildAgentConfig(commandName: "/never-launch/grok", additionalPathHints: [], modelString: "rejected"),
            launchResolver: GrokBuildACPLaunchResolver(
                launchEnvironmentProvider: { _ in events.append("unexpected-probe")
                    return .init(environment: [:])
                },
                supplementalPathProvider: { $0 },
                environmentFilter: { environment, _ in environment },
                failureRecorder: { _, _ in events.append("unexpected-resolution-failure") }
            ),
            apiKeyProvider: { events.append("unexpected-key")
                return "unused"
            }
        )
        do {
            let stream = try await provider.streamAgentMessage(AgentMessage(userMessage: "prompt"))
            for try await _ in stream {}
            XCTFail("Expected selection refusal")
        } catch {
            XCTAssertEqual(error as? FixtureProviderError, .selection)
        }
        await provider.dispose()
        XCTAssertEqual(events.values, ["selection:rejected"])
    }

    func testGrokKeyReadFollowsProbeAndFilterUsesItsExactResult() async throws {
        for configuredKey in [nil, "  configured-key  "] as [String?] {
            let root = try makeOneShotFixtureRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let executable = root.appendingPathComponent("grok")
            let supportFile = root.appendingPathComponent("support-probed")
            let script = """
            #!/bin/sh
            if [ "$1" = agent ] && [ "$2" = --help ]; then
                printf 'probed' > '\(supportFile.path)'
                printf 'stdio\\n'
                exit 0
            fi
            printf '%s' "$PWD" > '\(root.appendingPathComponent("request-cwd").path)'
            printf '%s\\n' '{"text":"'"$XAI_API_KEY"'","stopReason":"end_turn"}'
            """
            try installFixtureScript(script, at: executable)
            let events = FixtureEvents()
            let host = FixtureGrokOneShotHost(events: events, rejectSelection: false)
            let provider = GrokBuildOneShotHeadlessAgentProvider(
                host: host,
                config: GrokBuildAgentConfig(commandName: executable.path, additionalPathHints: [], modelString: "opaque-selection", apiKey: configuredKey),
                launchResolver: makeGrokResolver(environment: ["PATH": "/usr/bin:/bin", "HOME": root.path, "GROK_HOME": root.appendingPathComponent("grok-home").path]),
                apiKeyProvider: {
                    XCTAssertEqual(try String(contentsOf: supportFile, encoding: .utf8), "probed")
                    events.append("key")
                    return "fresh-key"
                }
            )
            var content: [String] = []
            var terminal = 0
            try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
                let stream = try await provider.streamAgentMessage(AgentMessage(userMessage: "prompt"))
                for try await value in stream {
                    if value.type == "content", let text = value.text { content.append(text) }
                    if value.type == "message_stop" { terminal += 1 }
                }
            }
            await provider.dispose()
            XCTAssertEqual(content, [configuredKey == nil ? "fresh-key" : "configured-key"])
            XCTAssertEqual(terminal, 1)
            XCTAssertEqual(
                events.values,
                configuredKey == nil
                    ? ["selection:opaque-selection", "key", "filter:fresh-key"]
                    : ["selection:opaque-selection", "filter:configured-key"]
            )
            let cwd = try String(contentsOf: root.appendingPathComponent("request-cwd"), encoding: .utf8)
            XCTAssertFalse(FileManager.default.fileExists(atPath: cwd), "Request artifacts must be removed after physical completion")
        }
    }

    func testDevinOracleNormalStreamDeliversReasoningContentUsageAndSingleStopWithoutSessionHandle() async throws {
        let root = try makeOneShotFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try installFakeDevinACPExecutable(at: root, mode: "normal")
        let host = FixtureDevinCLIHost()
        let provider = makeACPDevinProvider(executable: executable, root: root, host: host)

        var results: [AIStreamResult] = []
        try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
            let stream = try await provider.streamMessage(
                AIMessage(systemPrompt: "Be concise.", userMessage: "Explain x."),
                model: .devinCustom(name: "fixture-model")
            )
            for try await item in stream {
                results.append(item)
            }
        }
        await provider.dispose()

        let reasoning = results.filter { $0.type == "reasoning" }.compactMap(\.reasoning).joined()
        let content = results.filter { $0.type == "content" }.compactMap(\.text).joined()
        let stops = results.filter { $0.type == "message_stop" }
        XCTAssertEqual(reasoning, "checking step 1")
        XCTAssertEqual(content, "final answer")
        XCTAssertEqual(stops.count, 1)
        XCTAssertEqual(stops[0].promptTokens, 120)
        XCTAssertEqual(stops[0].completionTokens, 34)
        XCTAssertNil(stops[0].providerSessionID, "Private Oracle session ID must not escape")
        XCTAssertNil(stops[0].cleanupHandle)
        // Session title status updates must never leak as assistant content.
        XCTAssertFalse(content.contains("Status Title"))

        let sessionsDir = try XCTUnwrap(host.lastSessionsDirectory)
        let workDir = try XCTUnwrap(host.lastWorkDirectory)
        XCTAssertNotEqual(sessionsDir, workDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionsDir), "Owned sessions dir must be cleaned up")
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir), "Owned work dir must be cleaned up")
        let observedSessionsEnv = try String(contentsOf: root.appendingPathComponent("observed_sessions_dir"), encoding: .utf8)
        XCTAssertEqual(observedSessionsEnv, sessionsDir)
        let launchArguments = try JSONDecoder().decode(
            [String].self,
            from: Data(contentsOf: root.appendingPathComponent("launch_arguments.json"))
        )
        XCTAssertEqual(launchArguments, ["--permission-mode", "auto", "acp"])
    }

    func testDevinOracleEmptyResponseWithStreamedNotesContinuesOnceOnSameSession() async throws {
        let root = try makeOneShotFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try installFakeDevinACPExecutable(at: root, mode: "recover_after_notes")
        let host = FixtureDevinCLIHost()
        let provider = makeACPDevinProvider(executable: executable, root: root, host: host)

        var results: [AIStreamResult] = []
        try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
            let stream = try await provider.streamMessage(
                AIMessage(systemPrompt: "Original system prompt.", userMessage: "ORIGINAL_USER_MARKER"),
                model: .devinCustom(name: "fixture-model")
            )
            for try await item in stream {
                results.append(item)
            }
        }
        await provider.dispose()

        let reasoning = results.filter { $0.type == "reasoning" }.compactMap(\.reasoning).joined()
        let content = results.filter { $0.type == "content" }.compactMap(\.text).joined()
        let stops = results.filter { $0.type == "message_stop" }
        XCTAssertTrue(reasoning.contains("NOTE_CANARY_9876"))
        XCTAssertEqual(content, "recovered final answer")
        XCTAssertEqual(stops.count, 1)

        let wireLog = try readRecordedJSONLines(at: root.appendingPathComponent("wire.jsonl"))
        let methods = wireLog.compactMap { $0["method"] as? String }
        XCTAssertEqual(methods.count(where: { $0 == "initialize" }), 1)
        XCTAssertEqual(methods.count(where: { $0 == "session/new" }), 1)
        XCTAssertEqual(methods.count(where: { $0 == "session/load" }), 0)
        let promptEntries = wireLog.filter { ($0["method"] as? String) == "session/prompt" }
        XCTAssertEqual(promptEntries.count, 2, "Must send exactly one continuation prompt on the same session")
        // Verify no session/cancel occurred between prompt 1 and prompt 2.
        let firstPromptIndex = try XCTUnwrap(wireLog.firstIndex { ($0["method"] as? String) == "session/prompt" })
        let secondPromptIndex = try XCTUnwrap(wireLog.lastIndex { ($0["method"] as? String) == "session/prompt" })
        let betweenMethods = wireLog[(firstPromptIndex + 1) ..< secondPromptIndex].compactMap { $0["method"] as? String }
        XCTAssertFalse(betweenMethods.contains("session/cancel"))

        // Second prompt must contain captured notes, not a replay of the original prompt.
        let secondParams = try XCTUnwrap(promptEntries[1]["params"] as? [String: Any])
        XCTAssertEqual(secondParams["sessionId"] as? String, "oracle-session-1")
        let secondBlocks = try XCTUnwrap(secondParams["prompt"] as? [[String: Any]])
        let secondText = secondBlocks.compactMap { $0["text"] as? String }.joined()
        XCTAssertTrue(secondText.contains("NOTE_CANARY_9876"))
        XCTAssertTrue(secondText.contains("<working_notes"))
        XCTAssertFalse(secondText.contains("ORIGINAL_USER_MARKER"))
        XCTAssertFalse(secondText.contains("Original system prompt."))
    }

    func testDevinOracleRecoveryGuardsPreventLoopsAndPreservePartialAnswers() async throws {
        // 1. Second empty_response fails without a third prompt.
        do {
            let root = try makeOneShotFixtureRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let executable = try installFakeDevinACPExecutable(at: root, mode: "empty_twice")
            let provider = makeACPDevinProvider(executable: executable, root: root, host: FixtureDevinCLIHost())
            do {
                _ = try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
                    try await provider.completeMessage(AIMessage(systemPrompt: "", userMessage: "go"), model: .devinCustom(name: "fixture-model"))
                }
                XCTFail("Expected second empty_response to fail")
            } catch let AIProviderError.invalidResponse(detail) {
                XCTAssertTrue(detail.contains("continuation also produced no answer"), detail)
            }
            await provider.dispose()
            let prompts = try readRecordedJSONLines(at: root.appendingPathComponent("wire.jsonl"))
                .filter { ($0["method"] as? String) == "session/prompt" }
            XCTAssertEqual(prompts.count, 2)
        }

        // 2. Empty response with no working notes does not send a continuation.
        do {
            let root = try makeOneShotFixtureRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let executable = try installFakeDevinACPExecutable(at: root, mode: "empty_no_notes")
            let provider = makeACPDevinProvider(executable: executable, root: root, host: FixtureDevinCLIHost())
            do {
                _ = try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
                    try await provider.completeMessage(AIMessage(systemPrompt: "", userMessage: "go"), model: .devinCustom(name: "fixture-model"))
                }
                XCTFail("Expected empty_response without notes to fail")
            } catch let AIProviderError.invalidResponse(detail) {
                XCTAssertTrue(detail.contains("no working notes were available"), detail)
            }
            await provider.dispose()
            let prompts = try readRecordedJSONLines(at: root.appendingPathComponent("wire.jsonl"))
                .filter { ($0["method"] as? String) == "session/prompt" }
            XCTAssertEqual(prompts.count, 1)
        }

        // 3. Partial answer streamed before empty_response emits message_incomplete without splicing turn 2.
        do {
            let root = try makeOneShotFixtureRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let executable = try installFakeDevinACPExecutable(at: root, mode: "empty_after_partial_answer")
            let provider = makeACPDevinProvider(executable: executable, root: root, host: FixtureDevinCLIHost())
            let completion = try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
                try await provider.completeMessage(AIMessage(systemPrompt: "", userMessage: "go"), model: .devinCustom(name: "fixture-model"))
            }
            await provider.dispose()
            XCTAssertEqual(completion.text, "partial answer")
            XCTAssertEqual(completion.completionOutcome, .incomplete(reason: "empty_response_after_partial_answer"))
            let prompts = try readRecordedJSONLines(at: root.appendingPathComponent("wire.jsonl"))
                .filter { ($0["method"] as? String) == "session/prompt" }
            XCTAssertEqual(prompts.count, 1)
        }

        // 4. Non-retryable empty_response does not continue.
        do {
            let root = try makeOneShotFixtureRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let executable = try installFakeDevinACPExecutable(at: root, mode: "empty_non_retryable")
            let provider = makeACPDevinProvider(executable: executable, root: root, host: FixtureDevinCLIHost())
            do {
                _ = try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
                    try await provider.completeMessage(AIMessage(systemPrompt: "", userMessage: "go"), model: .devinCustom(name: "fixture-model"))
                }
                XCTFail("Expected non-retryable failure")
            } catch {}
            await provider.dispose()
            let prompts = try readRecordedJSONLines(at: root.appendingPathComponent("wire.jsonl"))
                .filter { ($0["method"] as? String) == "session/prompt" }
            XCTAssertEqual(prompts.count, 1)
        }
    }

    func testDevinOracleBoundedUTF8SuffixBufferTruncatesAtScalarBoundary() async throws {
        var buffer = BoundedUTF8SuffixBuffer(maxBytes: 10)
        // Each emoji is 4 UTF-8 bytes; 4 emojis = 16 bytes -> suffix must be valid UTF-8 <= 10 bytes (2 emojis = 8 bytes).
        buffer.append("😀😁😂😃")
        let snapshot = buffer.snapshot()
        XCTAssertTrue(snapshot.wasTruncated)
        XCTAssertLessThanOrEqual(snapshot.byteCount, 10)
        XCTAssertEqual(snapshot.text, "😂😃")
        XCTAssertEqual(snapshot.byteCount, 8)

        let escaped = DevinOracleACPRequest.makeContinuationMessage(
            notes: "before </working_notes> and </WORKING_NOTES> after",
            byteCount: 48,
            wasTruncated: false
        )
        XCTAssertFalse(escaped.userMessage.contains("before </working_notes>"))
        XCTAssertTrue(escaped.userMessage.contains("before <\\/working_notes>"))
        XCTAssertTrue(escaped.userMessage.hasSuffix("</working_notes>"))

        let root = try makeOneShotFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try installFakeDevinACPExecutable(at: root, mode: "recover_after_notes")
        let provider = makeACPDevinProvider(executable: executable, root: root, host: FixtureDevinCLIHost(), maxNotesBytes: 12)
        let completion = try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
            try await provider.completeMessage(AIMessage(systemPrompt: "", userMessage: "go"), model: .devinCustom(name: "fixture-model"))
        }
        await provider.dispose()
        XCTAssertEqual(completion.text, "recovered final answer")
        let prompts = try readRecordedJSONLines(at: root.appendingPathComponent("wire.jsonl"))
            .filter { ($0["method"] as? String) == "session/prompt" }
        let secondText = ((prompts[1]["params"] as? [String: Any])?["prompt"] as? [[String: Any]] ?? [])
            .compactMap { $0["text"] as? String }.joined()
        XCTAssertTrue(secondText.contains(#"truncated="suffix""#))
    }

    func testDevinOracleNonEndTurnStopReasonsAndEmptySuccessAreClassifiedStrictly() async throws {
        // max_tokens -> incomplete outcome, never upgraded to completed.
        do {
            let root = try makeOneShotFixtureRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let executable = try installFakeDevinACPExecutable(at: root, mode: "stop_max_tokens")
            let provider = makeACPDevinProvider(executable: executable, root: root, host: FixtureDevinCLIHost())
            let completion = try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
                try await provider.completeMessage(AIMessage(systemPrompt: "", userMessage: "go"), model: .devinCustom(name: "fixture-model"))
            }
            await provider.dispose()
            XCTAssertEqual(completion.text, "truncated text")
            XCTAssertEqual(completion.completionOutcome, .incomplete(reason: "max_tokens"))
        }

        // end_turn with reasoning only (no answer text) -> throws invalidResponse.
        do {
            let root = try makeOneShotFixtureRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let executable = try installFakeDevinACPExecutable(at: root, mode: "reasoning_only_end_turn")
            let provider = makeACPDevinProvider(executable: executable, root: root, host: FixtureDevinCLIHost())
            do {
                _ = try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
                    try await provider.completeMessage(AIMessage(systemPrompt: "", userMessage: "go"), model: .devinCustom(name: "fixture-model"))
                }
                XCTFail("Reasoning alone must not satisfy answer requirement")
            } catch let AIProviderError.invalidResponse(detail) {
                XCTAssertTrue(detail.contains("without an answer"), detail)
            }
            await provider.dispose()
        }
    }

    func testDevinOracleSilentLiveChildEmitsLivenessThenCompletesAndCancellationReapsChild() async throws {
        // 1. Silent live child emits transport activity, then completes.
        do {
            let root = try makeOneShotFixtureRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let go = root.appendingPathComponent("go")
            let executable = try installFakeDevinACPExecutable(at: root, mode: "gated_silent", gateFile: go)
            let host = FixtureDevinCLIHost()
            let provider = makeACPDevinProvider(executable: executable, root: root, host: host, livenessHeartbeatInterval: 0.05)
            let collector = StreamCollector()

            let consumer = Task {
                try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
                    let stream = try await provider.streamMessage(AIMessage(systemPrompt: "", userMessage: "prompt"), model: .devinCustom(name: "fixture-model"))
                    for try await result in stream {
                        collector.append(result.type)
                    }
                }
            }
            try await waitUntil { collector.types.count(where: { $0 == AIStreamResult.transportActivityType }) >= 2 }
            XCTAssertEqual(collector.types.filter { $0 != AIStreamResult.transportActivityType }, [])
            try "go".write(to: go, atomically: true, encoding: .utf8)
            try await consumer.value
            await provider.dispose()

            XCTAssertEqual(Array(collector.types.suffix(2)), ["content", "message_stop"])
            let pid = try XCTUnwrap(pid_t(String(contentsOf: root.appendingPathComponent("pid"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
            XCTAssertNotEqual(kill(pid, 0), 0, "Child must be reaped before stream finishes")
        }

        // 2. Cancellation stops liveness and reaps child.
        do {
            let root = try makeOneShotFixtureRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let go = root.appendingPathComponent("go")
            let executable = try installFakeDevinACPExecutable(at: root, mode: "gated_silent", gateFile: go)
            let host = FixtureDevinCLIHost()
            let provider = makeACPDevinProvider(executable: executable, root: root, host: host, livenessHeartbeatInterval: 0.05)
            let collector = StreamCollector()

            let consumer = Task {
                try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
                    let stream = try await provider.streamMessage(AIMessage(systemPrompt: "", userMessage: "prompt"), model: .devinCustom(name: "fixture-model"))
                    for try await result in stream {
                        collector.append(result.type)
                    }
                }
            }
            try await waitUntil {
                collector.types.count >= 1
                    && FileManager.default.fileExists(atPath: root.appendingPathComponent("launch_arguments.json").path)
            }
            consumer.cancel()
            _ = await consumer.result
            await provider.dispose()

            let countAfterCancel = collector.types.count
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(collector.types.count, countAfterCancel)
            let pid = try XCTUnwrap(pid_t(String(contentsOf: root.appendingPathComponent("pid"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
            try await waitUntil { kill(pid, 0) != 0 }
            let workDir = try XCTUnwrap(host.lastWorkDirectory)
            XCTAssertFalse(FileManager.default.fileExists(atPath: workDir))
        }
    }

    func testDevinOracleDeclinesToolApprovalAndFailsWithoutRecovery() async throws {
        let root = try makeOneShotFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try installFakeDevinACPExecutable(at: root, mode: "request_permission")
        let host = FixtureDevinCLIHost()
        let provider = makeACPDevinProvider(executable: executable, root: root, host: host)

        do {
            _ = try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
                try await provider.completeMessage(AIMessage(systemPrompt: "", userMessage: "go"), model: .devinCustom(name: "fixture-model"))
            }
            XCTFail("Expected tool approval request to fail tool-less Oracle request")
        } catch let AIProviderError.invalidConfiguration(detail) {
            XCTAssertTrue(detail.contains("tool approval"), detail)
        }
        await provider.dispose()

        let wire = try readRecordedJSONLines(at: root.appendingPathComponent("wire.jsonl"))
        let permissionReplies = wire.filter { ($0["id"] as? String) == "perm-wire-99" }
        XCTAssertEqual(permissionReplies.count, 1)
        let reply = try XCTUnwrap(permissionReplies.first?["result"] as? [String: Any])
        let outcome = try XCTUnwrap(reply["outcome"] as? [String: String])
        XCTAssertEqual(outcome, ["outcome": "selected", "optionId": "reject_once"])
        let prompts = wire.filter { ($0["method"] as? String) == "session/prompt" }
        XCTAssertEqual(prompts.count, 1)
        let workDir = try XCTUnwrap(host.lastWorkDirectory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir))
    }

    func testDevinOracleRefusesSpawnWhenRequiredEnvironmentIsMissing() async throws {
        let root = try makeOneShotFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try installFakeDevinACPExecutable(at: root, mode: "normal")
        let host = FixtureDevinCLIHost(preserveSessionsDirectoryInEnvironment: false)
        let provider = makeACPDevinProvider(executable: executable, root: root, host: host)

        do {
            _ = try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
                try await provider.completeMessage(AIMessage(systemPrompt: "", userMessage: "go"), model: .devinCustom(name: "fixture-model"))
            }
            XCTFail("Expected missing DEVIN_SESSIONS_DIR to fail closed before spawn")
        } catch let AIProviderError.invalidConfiguration(detail) {
            XCTAssertTrue(detail.contains("DEVIN_SESSIONS_DIR"), detail)
        }
        await provider.dispose()

        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("pid").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("wire.jsonl").path))
    }

    func testDevinOracleTimeoutEnforcesDeadlineAndReapsChild() async throws {
        let root = try makeOneShotFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let go = root.appendingPathComponent("go")
        let executable = try installFakeDevinACPExecutable(at: root, mode: "gated_silent", gateFile: go)
        let provider = makeACPDevinProvider(executable: executable, root: root, host: FixtureDevinCLIHost(), requestTimeout: 1)

        do {
            _ = try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
                try await provider.completeMessage(AIMessage(systemPrompt: "", userMessage: "go"), model: .devinCustom(name: "fixture-model"))
            }
            XCTFail("Expected timeout error")
        } catch let AIProviderError.apiError(source) {
            let error = try XCTUnwrap(source as NSError?)
            XCTAssertEqual(error.localizedDescription, "Devin timed out after 1s.")
        }
        await provider.dispose()
        let pid = try XCTUnwrap(pid_t(String(contentsOf: root.appendingPathComponent("pid"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        try await waitUntil { kill(pid, 0) != 0 }
    }

    private func makeACPDevinProvider(
        executable: URL,
        root: URL,
        host: FixtureDevinCLIHost,
        requestTimeout: TimeInterval = 6000,
        livenessHeartbeatInterval: TimeInterval = 30,
        maxNotesBytes: Int = BoundedUTF8SuffixBuffer.defaultMaxBytes
    ) -> DevinCLIProvider {
        DevinCLIProvider(
            host: host,
            config: DevinAgentConfig(commandName: executable.path, additionalPathHints: [], includeRepoPromptMCPServer: false),
            launchResolver: makeDevinResolver(environment: ["PATH": "/usr/bin:/bin", "HOME": root.path]),
            requestTimeout: requestTimeout,
            livenessHeartbeatInterval: livenessHeartbeatInterval,
            maxNotesBytes: maxNotesBytes
        )
    }

    private func installFakeDevinACPExecutable(at root: URL, mode: String, gateFile: URL? = nil) throws -> URL {
        let serverPy = root.appendingPathComponent("fake_devin_acp.py")
        let wirePath = root.appendingPathComponent("wire.jsonl").path
        let pidPath = root.appendingPathComponent("pid").path
        let obsSessionsPath = root.appendingPathComponent("observed_sessions_dir").path
        let gatePath = gateFile?.path ?? ""
        try #"""
        import json, os, signal, sys, time

        mode = os.environ["FAKE_ACP_MODE"]
        wire_path = os.environ["FAKE_ACP_WIRE"]
        obs_sessions = os.environ["FAKE_ACP_OBS_SESSIONS"]
        gate_path = os.environ.get("FAKE_ACP_GATE", "")

        with open(obs_sessions, "w") as f:
            f.write(os.environ.get("DEVIN_SESSIONS_DIR", ""))
        with open(os.path.join(os.path.dirname(wire_path), "launch_arguments.json"), "w") as f:
            json.dump(sys.argv[1:], f)

        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\n")
            sys.stdout.flush()

        def emit_update(update):
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {"sessionId": "oracle-session-1", "update": update}
            })

        def empty_err(retryable=True):
            return {
                "code": -32021,
                "message": "The model ended its turn without a response. Send a message to continue.",
                "data": {"cognition.ai/errorKind": "empty_response", "cognition.ai/retryable": retryable}
            }

        prompts = 0
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            with open(wire_path, "a") as wf:
                wf.write(json.dumps(msg) + "\n")
            if "method" not in msg:
                continue
            method = msg["method"]
            if "id" not in msg:
                continue
            rid = msg["id"]
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": rid, "result": {"agentCapabilities": {"loadSession": True, "promptCapabilities": {"image": True}}}})
            elif method == "session/new":
                send({
                    "jsonrpc": "2.0",
                    "id": rid,
                    "result": {
                        "sessionId": "oracle-session-1",
                        "configOptions": [
                            {
                                "id": "model",
                                "category": "model",
                                "type": "select",
                                "currentValue": "fixture-model",
                                "options": [{"value": "fixture-model", "name": "Fixture Model"}]
                            }
                        ]
                    }
                })
            elif method == "session/set_config_option":
                send({"jsonrpc": "2.0", "id": rid, "result": {}})
            elif method == "session/prompt":
                prompts += 1
                if mode == "normal":
                    emit_update({"sessionUpdate": "session_info_update", "title": "Status Title"})
                    emit_update({"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "checking step 1"}})
                    emit_update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "final answer"}})
                    send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn", "usage": {"inputTokens": 120, "outputTokens": 34}}})
                elif mode == "recover_after_notes":
                    if prompts == 1:
                        # Flush final thought and correlated error together.
                        t = {"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "oracle-session-1", "update": {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "deep reasoning NOTE_CANARY_9876"}}}}
                        e = {"jsonrpc": "2.0", "id": rid, "error": empty_err(True)}
                        sys.stdout.write(json.dumps(t) + "\n" + json.dumps(e) + "\n")
                        sys.stdout.flush()
                    else:
                        emit_update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "recovered final answer"}})
                        send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn", "usage": {"inputTokens": 50, "outputTokens": 12}}})
                elif mode == "empty_twice":
                    emit_update({"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "some reasoning notes"}})
                    send({"jsonrpc": "2.0", "id": rid, "error": empty_err(True)})
                elif mode == "empty_no_notes":
                    send({"jsonrpc": "2.0", "id": rid, "error": empty_err(True)})
                elif mode == "empty_after_partial_answer":
                    emit_update({"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "thought before answer"}})
                    emit_update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "partial answer"}})
                    send({"jsonrpc": "2.0", "id": rid, "error": empty_err(True)})
                elif mode == "empty_non_retryable":
                    emit_update({"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "notes"}})
                    send({"jsonrpc": "2.0", "id": rid, "error": empty_err(False)})
                elif mode == "stop_max_tokens":
                    emit_update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "truncated text"}})
                    send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "max_tokens"}})
                elif mode == "reasoning_only_end_turn":
                    emit_update({"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "only thoughts"}})
                    send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
                elif mode == "gated_silent":
                    for _ in range(600):
                        if gate_path and os.path.exists(gate_path):
                            break
                        time.sleep(0.05)
                    emit_update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "after silence"}})
                    send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
                elif mode == "request_permission":
                    # Drain buffered replies through stdin EOF even if teardown signals the child immediately.
                    signal.signal(signal.SIGTERM, signal.SIG_IGN)
                    send({
                        "jsonrpc": "2.0",
                        "id": "perm-wire-99",
                        "method": "session/request_permission",
                        "params": {
                            "sessionId": "oracle-session-1",
                            "toolCall": {"toolCallId": "tc-1", "title": "Run shell"},
                            "options": [
                                {"optionId": "allow_once", "name": "Allow", "kind": "allow_once"},
                                {"optionId": "reject_once", "name": "Deny", "kind": "reject_once"}
                            ]
                        }
                    })
                    # The main loop records the reply and exits when the controller closes stdin.
        """#.write(to: serverPy, atomically: true, encoding: .utf8)

        let executable = root.appendingPathComponent("devin")
        try installFixtureScript("""
        #!/bin/sh
        if [ "$1" = acp ] && [ "$2" = --help ]; then
            printf 'Run as an ACP server over stdio\\n'
            exit 0
        fi
        # Record the child before cold Python startup can consume the request deadline.
        # exec preserves the PID. The help probe above is a separate process.
        printf '%s\\n' "$$" > '\(pidPath)' || exit 1
        FAKE_ACP_MODE='\(mode)' FAKE_ACP_WIRE='\(wirePath)' FAKE_ACP_OBS_SESSIONS='\(obsSessionsPath)' FAKE_ACP_GATE='\(gatePath)' exec /usr/bin/python3 -u '\(serverPy.path)' "$@"
        """, at: executable)
        return executable
    }

    private func readRecordedJSONLines(at url: URL) throws -> [[String: Any]] {
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n").compactMap { line in
            guard let data = String(line).data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private enum FixtureProviderError: Error, Equatable {
    case selection, image, unexpectedController
}

private final class StreamCollector: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [String]())
    func append(_ value: String) {
        state.withLock { $0.append(value) }
    }

    var types: [String] {
        state.withLock { $0 }
    }
}

private final class FixtureEvents: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [String]())
    func append(_ value: String) {
        state.withLock { $0.append(value) }
    }

    var values: [String] {
        state.withLock { $0 }
    }
}

private struct FixtureGrokOneShotHost: GrokBuildOneShotHost {
    let events: FixtureEvents
    let rejectSelection: Bool

    func resolveModelSelection(modelString: String?) async throws -> (model: String?, effort: String?) {
        events.append("selection:" + (modelString ?? "nil"))
        if rejectSelection { throw FixtureProviderError.selection }
        return (modelString, nil)
    }

    func filterEnvironment(_ environment: [String: String], explicitOverrides: [String: String], removedNamesProvider: ProviderRemovedEnvironmentNames?) async -> [String: String] {
        events.append("filter:" + (explicitOverrides["XAI_API_KEY"] ?? "nil"))
        return environment.merging(explicitOverrides) { _, explicit in explicit }
    }
}

private final class FixtureDevinCLIHost: DevinCLIHost {
    let events = FixtureEvents()
    private let preserveSessionsDirectoryInEnvironment: Bool
    private let state = OSAllocatedUnfairLock(initialState: (work: String?.none, sessions: String?.none))

    init(preserveSessionsDirectoryInEnvironment: Bool = true) {
        self.preserveSessionsDirectoryInEnvironment = preserveSessionsDirectoryInEnvironment
    }

    var lastWorkDirectory: String? {
        state.withLock { $0.work }
    }

    var lastSessionsDirectory: String? {
        state.withLock { $0.sessions }
    }

    func modelName(for _: AIModel) -> String? {
        events.append("model")
        return "fixture-model"
    }

    func isDefaultModel(_ modelName: String) -> Bool {
        events.append("default:" + modelName)
        return modelName.caseInsensitiveCompare("default") == .orderedSame
    }

    func makeOracleProvider(
        config: DevinAgentConfig,
        launchResolver: DevinACPLaunchResolver,
        sessionsDirectory: URL
    ) -> DevinACPAgentProvider {
        let sessionsPath = sessionsDirectory.standardizedFileURL.path
        let preserve = preserveSessionsDirectoryInEnvironment
        state.withLock { $0.sessions = sessionsPath }
        return DevinACPAgentProvider(
            config: config,
            repoPromptMCPConfiguration: RepoPromptMCPServerConfiguration(command: "/bin/false", args: []),
            launchResolver: launchResolver,
            isolateForeignMCPImports: true,
            toolNames: ACPToolNameResolution(
                isRepoPromptServerIdentifier: { _ in false },
                canonicalRepoPromptToolName: { _ in nil },
                isRepoPromptToolNameWithServerPrefix: { _ in false }
            ),
            permissionArguments: { mode in mode.map { ["--permission-mode", $0] } ?? [] },
            prepareIntegration: { workingDirectory, _, _, _ in
                self.state.withLock { $0.work = workingDirectory }
                return DevinACPAgentProvider.PreparedIntegration(
                    environment: preserve ? ["DEVIN_SESSIONS_DIR": sessionsPath] : [:],
                    cleanupArtifact: ACPLaunchCleanupArtifact(providerID: .devin, id: UUID(), kind: "fixture-oracle")
                )
            },
            cleanupIntegration: { _ in }
        )
    }

    func makeOracleController(
        provider: DevinACPAgentProvider,
        request: ACPRunRequest,
        context: ACPAgentSessionController.OracleRequestContext
    ) throws -> ACPAgentSessionController {
        try ACPAgentSessionController(
            provider: provider,
            runRequest: request,
            host: FixtureOracleACPSessionHost(),
            allowsProviderProcessLaunchForTesting: true,
            oracleRequestContext: context
        )
    }
}

private struct FixtureOracleACPSessionHost: ACPAgentSessionHost {
    var applicationVersion: String {
        "test"
    }

    var repoPromptMCPConfiguration: RepoPromptMCPServerConfiguration {
        RepoPromptMCPServerConfiguration(command: "/bin/false", args: [])
    }

    var cursorAutoModelRaw: String {
        "auto"
    }

    func preflightInjectedMCPServers(in _: ACPSessionConfiguration) throws {}
    func preflightInjectedMCPServers(in _: ACPSessionConfiguration, environment _: [String: String]) throws {}
    func mcpClientNameHint(for _: AgentProviderKind) -> String? {
        nil
    }

    func displayName(for kind: AgentProviderKind) -> String {
        kind.rawValue
    }

    func normalizedModelParameterSelections(_ selections: [ACPModelParameterSelection]) -> [ACPModelParameterSelection] {
        selections
    }

    func canonicalParameterModelRaw(_ raw: String, providerID _: ACPProviderID) -> String {
        raw
    }

    func parameterIdentityMatches(_: ACPModelParameterSelection, providerID _: ACPProviderID, baseModelRaw _: String, kind _: ACPModelParameterKind) -> Bool {
        false
    }

    func recognizedDevinPermissionMode(_: String?) -> Bool {
        true
    }

    func normalizedDevinPermissionMode(_ mode: String?) -> String? {
        mode
    }

    func devinThinkingSelection(for _: String) -> ACPDevinThinkingSelection? {
        nil
    }

    func grokDecomposition(raw _: String, options _: [AgentModelOption]) -> ACPGrokModelDecomposition? {
        nil
    }

    func grokCompoundRaw(base: String, effort _: CodexReasoningEffort?) -> String {
        base
    }

    func resolvedModelSnapshot(for _: ACPProviderID) -> ACPDiscoveredSessionModels? {
        nil
    }

    func publishDiscoveredModels(_: ACPDiscoveredSessionModels, for _: ACPProviderID) {}

    func filterEnvironment(_ environment: [String: String], launchConfiguration _: ACPLaunchConfiguration, kind _: AgentProviderKind) async -> [String: String] {
        environment
    }

    func mergingCurrentCarrier(into environment: [String: String]) -> [String: String] {
        environment
    }

    func registerExpectedAgentPID(_: pid_t, clientName _: String, runID _: UUID?) async {}
    func clearExpectedAgentPID(_: pid_t, clientName _: String, runID _: UUID?) async {}
    func finishControllerResources() async {}
    func permissionIsAutoSelectable(optionID _: String?, providerID _: ACPProviderID) -> Bool {
        false
    }

    func permissionOneTimeAllow(options _: [(optionID: String, kind: String)], providerID _: ACPProviderID) -> String? {
        nil
    }

    func permissionOneTimeReject(options: [(optionID: String, kind: String)]) -> String? {
        options.first { $0.kind == "reject_once" }?.optionID
    }

    #if DEBUG
        func diagnosticErrorKind(_: Error) -> String {
            "other"
        }

        func recordRunRoutingEvent(runID _: UUID, event _: String, fields _: [String: String]) async {}
    #endif
}

private func makeGrokResolver(environment: [String: String]) -> GrokBuildACPLaunchResolver {
    GrokBuildACPLaunchResolver(
        launchEnvironmentProvider: { _ in .init(environment: environment) },
        supplementalPathProvider: { $0 },
        environmentFilter: { environment, overrides in environment.merging(overrides) { _, runtime in runtime } },
        failureRecorder: { _, _ in XCTFail("Synthetic Grok resolution should succeed") }
    )
}

private func makeDevinResolver(environment: [String: String]) -> DevinACPLaunchResolver {
    DevinACPLaunchResolver(
        launchEnvironmentProvider: { _ in .init(environment: environment) },
        supplementalPathProvider: { $0 },
        environmentFilter: { environment, overrides in environment.merging(overrides) { _, runtime in runtime } },
        failureRecorder: { _, _ in XCTFail("Synthetic Devin resolution should succeed") }
    )
}

private func installFixtureScript(_ script: String, at executable: URL) throws {
    try script.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
}
