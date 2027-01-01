import Foundation
import os
import RepoPromptACPProviders
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptProcess
import RepoPromptProviderQuota
import RepoPromptSettingsCore
import XCTest

final class ACPProviderSessionIdentityTests: XCTestCase {
    func testAntigravityPollingKeepsLastGoodRegistryForEmptyDiscovery() async throws {
        struct Client: AntigravityACPModelDiscoveryClient {
            let models: ACPDiscoveredSessionModels
            func discoverModels(workspacePath _: String?) async throws -> ACPDiscoveredSessionModels? {
                models
            }
        }
        let registry = AgentACPModelRegistry(dependencies: .init(loadAll: { [:] }, load: { _ in nil }, save: { _, _ in }, remove: { _ in }, invalidate: { _ in }))
        let model = AgentModelOption(rawValue: "antigravity-fixture", displayName: "Fixture", description: nil, isPlaceholderDefault: false, isProviderDefault: false)
        let populated = AntigravityACPModelPollingService(client: Client(models: .init(options: [model], currentModelRaw: model.rawValue)), registry: registry, logFailure: { _ in })
        let first = try await populated.discoverOnce(workspacePath: nil)
        XCTAssertEqual(first?.models.options.map(\.rawValue), ["antigravity-fixture"])
        await populated.shutdown()
        let empty = AntigravityACPModelPollingService(client: Client(models: .init(options: [], currentModelRaw: nil)), registry: registry, logFailure: { _ in })
        let refreshed = await empty.refreshNow(workspacePath: nil)
        let latest = await empty.latestSnapshot()
        XCTAssertEqual(refreshed.connectionError, "No models received. Confirm your Google sign-in, then test again.")
        XCTAssertEqual(latest?.models.options.map(\.rawValue), ["antigravity-fixture"])
        XCTAssertEqual(latest?.isLiveDiscovery, true)
        await empty.shutdown()
    }

    func testAntigravitySurfacesTypedTrustAndSpawnFailuresWithoutSignInHint() async {
        struct Client: AntigravityACPModelDiscoveryClient {
            let error: any Error
            func discoverModels(workspacePath _: String?) async throws -> ACPDiscoveredSessionModels? {
                throw error
            }
        }
        let registry = AgentACPModelRegistry(dependencies: .init(loadAll: { [:] }, load: { _ in nil }, save: { _, _ in }, remove: { _ in }, invalidate: { _ in }))
        let directory = "/opt/homebrew/Caskroom"
        let trustError = ExecutableFileIdentityError.untrustedWritableDirectory(directory, 0o775)
        let service = AntigravityACPModelPollingService(client: Client(error: trustError), registry: registry, logFailure: { _ in })
        let outcome = await service.refreshNow(workspacePath: nil)
        XCTAssertEqual(outcome.connectionError, trustError.localizedDescription)
        XCTAssertEqual(AntigravityCLIUsageSource.launchFailure(for: trustError).message, trustError.localizedDescription)
        await service.shutdown()

        let spawnError = ProcessLauncherError.spawnFailed(errno: Int32(EACCES))
        let expected = "Could not start Antigravity: \(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)).localizedDescription)"
        XCTAssertEqual(AntigravityACPModelPollingService.RefreshOutcome.failed(spawnError).connectionError, expected)
        XCTAssertEqual(AntigravityCLIUsageSource.launchFailure(for: spawnError).message, expected)
    }

    func testAntigravitySignInHintDoesNotExposeUnclassifiedProviderErrors() {
        typealias Outcome = AntigravityACPModelPollingService.RefreshOutcome
        XCTAssertEqual(Outcome.signInRequired.connectionError, "No models received. Confirm your Google sign-in, then test again.")
        let unrelated = AIProviderError.invalidResponse(detail: "raw provider data")
        XCTAssertEqual(Outcome.failed(unrelated).connectionError, "Antigravity could not complete model discovery. Try again.")
        XCTAssertNil(Outcome.cancelled.connectionError)
    }

    func testAntigravityPropagatesSessionHomePreparationFailure() {
        let names = ACPToolNameResolution(isRepoPromptServerIdentifier: { _ in false }, canonicalRepoPromptToolName: { _ in nil }, isRepoPromptToolNameWithServerPrefix: { _ in false })
        let provider = AntigravityACPAgentProvider(
            executablePath: "fallback", harnessPath: nil, installedRuntime: { nil },
            prepareSessionHome: { throw NSError(domain: "fixture-home", code: 7) }, toolNames: names
        )
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        XCTAssertThrowsError(try provider.makeLaunchConfiguration(for: request)) { error in
            XCTAssertEqual((error as NSError).domain, "fixture-home")
        }
    }

    func testAntigravityReadsRuntimeFreshForSupportAndLaunch() async throws {
        final class RuntimeSequence: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func next() -> (command: String, harness: String)? {
                lock.withLock {
                    count += 1
                    return count == 1 ? ("/usr/bin/true", "first") : ("/second/runtime", "second")
                }
            }
        }
        let sequence = RuntimeSequence()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("antigravity-seam-home")
        let names = ACPToolNameResolution(isRepoPromptServerIdentifier: { _ in false }, canonicalRepoPromptToolName: { _ in nil }, isRepoPromptToolNameWithServerPrefix: { _ in false })
        let provider = AntigravityACPAgentProvider(
            executablePath: "fallback", harnessPath: "explicit-harness", installedRuntime: { sequence.next() },
            prepareSessionHome: { home }, toolNames: names
        )
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: "/tmp/workspace", resumeSessionID: "resume", attachments: [], taskLabelKind: nil)
        let support = try await provider.support(for: request)
        XCTAssertEqual(support, .supported)
        let launch = try provider.makeLaunchConfiguration(for: request)
        XCTAssertEqual(launch.command, "/second/runtime")
        XCTAssertEqual(launch.environment["ANTIGRAVITY_HARNESS_PATH"], "explicit-harness")
        XCTAssertEqual(launch.environment["GEMINI_HOME"], home.path)
        XCTAssertEqual(launch.environment["AGY_ACP_FORCE_FILE_STORAGE"], "1")
        XCTAssertEqual(launch.workingDirectory, "/tmp/workspace")
        let server = RepoPromptMCPServerConfiguration(command: "/usr/bin/true")
        let session = try provider.makeSessionConfiguration(for: request, mcpServer: server)
        XCTAssertEqual(session.mode, .load(existingSessionID: "resume"))
        XCTAssertEqual(session.mcpServers, [server])
    }

    func testAppAuthorityRejectsLookalikeServer() {
        XCTAssertNil(ACPRuntimeEventParsing.repoPromptToolName(from: ["title": "read_file (NotRepoPromptCE)"]))
        XCTAssertEqual(ACPRuntimeEventParsing.repoPromptToolName(from: ["title": "read_file (RepoPromptCE)"]), "mcp__RepoPromptCE__read_file")
    }

    func testDevinKnownUpdatesDuringRealNewBootstrapKeepForeignFence() async throws {
        try await assertDevinBootstrapUpdates(resumeID: nil)
    }

    func testDevinKnownUpdatesDuringRealLoadBootstrapKeepReplayAndForeignFences() async throws {
        try await assertDevinBootstrapUpdates(resumeID: "bootstrap-session-id")
    }

    private func assertDevinBootstrapUpdates(resumeID: String?) async throws {
        let workspace = try makeTemporaryDirectory()
        let recordURL = workspace.appendingPathComponent("requests.jsonl")
        let provider = try FakeACPProvider(
            providerID: .devin,
            commandPath: makeFakeACPServerScript().path,
            environment: [
                "ACP_RECORD_PATH": recordURL.path,
                "ACP_RUNTIME_SESSION_ID": "bootstrap-session-id",
                "ACP_BOOTSTRAP_UPDATE_PROBE": "1"
            ]
        )
        let request = makeRunRequest(agentKind: .devin, workspacePath: workspace.path, resumeSessionID: resumeID)
        let controller = try ACPAgentSessionController(
            provider: provider, runRequest: request,
            requestTimeouts: .init(bootstrapSeconds: 5, operationalSeconds: 5),
            allowsProviderProcessLaunchForTesting: true
        )
        let stream = await controller.currentEventsStream()
        do {
            let bootstrap = try await controller.bootstrap()
            XCTAssertEqual(bootstrap.sessionID, "bootstrap-session-id")
            XCTAssertEqual(bootstrap.providerSessionIdentity.runtimeSessionID, "bootstrap-session-id")
            // This real prompt request can only run after bootstrap has installed sessionID.
            // Its fake response is preceded by foreign then current tagged known-kind updates.
            try await controller.prompt(AgentMessage(userMessage: "probe after bootstrap"), request: request)
        } catch {
            await controller.shutdown()
            throw error
        }
        await controller.shutdown()
        var content: [String] = []
        for await event in stream {
            if case let .stream(result) = event, result.type == "content", let text = result.text {
                content.append(text)
            }
        }
        let expected = resumeID == nil
            ? ["before-initialize-reply", "before-new-reply", "current-after-open"]
            : ["before-initialize-reply", "current-after-open"]
        XCTAssertEqual(content, expected, "\(resumeID == nil ? "new" : "load"): nil identity permits known bootstrap updates; load replay and installed foreign identity remain fenced")
        let records = try String(contentsOf: recordURL, encoding: .utf8).split(whereSeparator: \.isNewline).map { line in
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
        let methods = records.compactMap { $0["method"] as? String }.filter { $0 != "session/cancel" }
        XCTAssertEqual(methods, ["initialize", resumeID == nil ? "session/new" : "session/load", "session/prompt"], "Fake emissions are gated by the real RPC exchange, not a timer")
        if resumeID != nil { XCTAssertEqual(recordedSessionLoadIDs(at: recordURL), ["bootstrap-session-id"]) }
    }

    func testCursorNewSessionPublishesRuntimeIDAsVerifiedLoadID() async throws {
        let workspace = try makeTemporaryDirectory()
        let scriptURL = try makeFakeACPServerScript()
        let request = makeRunRequest(agentKind: .cursor, workspacePath: workspace.path)
        let provider = FakeACPProvider(
            providerID: .cursor,
            commandPath: scriptURL.path,
            environment: ["ACP_RUNTIME_SESSION_ID": "cursor-runtime-id"]
        )
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, allowsProviderProcessLaunchForTesting: true)
        let stream = await controller.currentEventsStream()

        let bootstrap = try await controller.bootstrap()
        XCTAssertEqual(bootstrap.sessionID, "cursor-runtime-id")
        XCTAssertEqual(bootstrap.providerSessionIdentity.runtimeSessionID, "cursor-runtime-id")
        XCTAssertEqual(bootstrap.providerSessionIdentity.loadSessionID, "cursor-runtime-id")
        XCTAssertEqual(bootstrap.providerSessionIdentity.loadSessionIDConfidence, .verified)

        try await controller.prompt(AgentMessage(userMessage: "Hello Cursor"), request: request)
        let messageStop = await firstMessageStop(in: stream)
        await controller.shutdown()

        XCTAssertEqual(messageStop?.providerSessionID, "cursor-runtime-id")
    }

    func testOpenCodeColdResumeUsesPersistedSessionIDForLoad() async throws {
        let workspace = try makeTemporaryDirectory()
        let scriptURL = try makeFakeACPServerScript()
        let recordURL = try makeTemporaryDirectory().appendingPathComponent("record.jsonl")
        let request = makeRunRequest(
            agentKind: .openCode,
            workspacePath: workspace.path,
            resumeSessionID: "persisted-session-id"
        )
        let provider = FakeACPProvider(
            providerID: .openCode,
            commandPath: scriptURL.path,
            environment: ["ACP_RECORD_PATH": recordURL.path]
        )
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, allowsProviderProcessLaunchForTesting: true)

        let bootstrap = try await controller.bootstrap()
        await controller.shutdown()

        XCTAssertEqual(bootstrap.sessionID, "persisted-session-id")
        XCTAssertEqual(bootstrap.providerSessionIdentity.runtimeSessionID, "persisted-session-id")
        XCTAssertEqual(bootstrap.providerSessionIdentity.loadSessionID, "persisted-session-id")
        XCTAssertEqual(bootstrap.providerSessionIdentity.loadSessionIDConfidence, .verified)
        XCTAssertEqual(recordedSessionLoadIDs(at: recordURL), ["persisted-session-id"])
    }

    func testGenericLoadFailureFallbackInvalidatesStaleResumeID() async throws {
        let workspace = try makeTemporaryDirectory()
        let scriptURL = try makeFakeACPServerScript()
        let recordURL = try makeTemporaryDirectory().appendingPathComponent("record.jsonl")
        let request = makeRunRequest(
            agentKind: .cursor,
            workspacePath: workspace.path,
            resumeSessionID: "stale-session-id"
        )
        let provider = FakeACPProvider(
            providerID: .cursor,
            commandPath: scriptURL.path,
            environment: [
                "ACP_RECORD_PATH": recordURL.path,
                "ACP_FAIL_LOAD": "1",
                "ACP_RUNTIME_SESSION_ID": "fresh-runtime-id"
            ]
        )
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, allowsProviderProcessLaunchForTesting: true)

        let bootstrap = try await controller.bootstrap()
        await controller.shutdown()

        XCTAssertTrue(bootstrap.didFallbackToNewSessionAfterLoadFailure)
        XCTAssertEqual(bootstrap.invalidatedResumeSessionID, "stale-session-id")
        XCTAssertEqual(bootstrap.sessionID, "fresh-runtime-id")
        XCTAssertEqual(bootstrap.providerSessionIdentity.runtimeSessionID, "fresh-runtime-id")
        XCTAssertEqual(bootstrap.providerSessionIdentity.loadSessionID, "fresh-runtime-id")
        XCTAssertEqual(bootstrap.providerSessionIdentity.loadSessionIDConfidence, .verified)
        XCTAssertEqual(recordedSessionLoadIDs(at: recordURL), ["stale-session-id"])
    }

    func testNegotiatedImagesRequireLiteralTrueAndRefusalKeepsTextUsable() async throws {
        for capability in ["{\"image\":true}", "{}", "{\"image\":false}", "{\"image\":null}", "{\"image\":1}", "{\"image\":\"true\"}", "[]", "{\"image\":0}"] {
            let workspace = try makeTemporaryDirectory()
            let record = workspace.appendingPathComponent("requests.jsonl")
            let builds = BuildObserver()
            let provider = try FakeACPProvider(
                providerID: .cursor,
                commandPath: makeFakeACPServerScript().path,
                environment: ["ACP_RECORD_PATH": record.path, "ACP_PROMPT_CAPABILITIES": capability, "ACP_COMMAND": "compact"],
                builds: builds
            )
            let request = makeRunRequest(agentKind: .cursor, workspacePath: workspace.path)
            let controller = try ACPAgentSessionController(provider: provider, runRequest: request, requestTimeouts: .init(bootstrapSeconds: 5, operationalSeconds: 5), allowsProviderProcessLaunchForTesting: true)
            let bootstrap = try await controller.bootstrap()
            let image = OracleAttachment(payload: .image(.png, Data([1, 2, 3])), fileName: "image.png", title: nil)
            let supported = capability == "{\"image\":true}"
            do {
                try await controller.prompt(AgentMessage(userMessage: "image", attachments: [image]))
                XCTAssertTrue(supported)
            } catch {
                XCTAssertFalse(supported)
                guard case AIProviderError.invalidConfiguration = error else { XCTFail("Unexpected error: \(error)")
                    await controller.shutdown()
                    continue
                }
            }
            if !supported {
                let attachmentRequest = ACPRunRequest(
                    agentKind: .cursor,
                    modelString: nil,
                    workspacePath: workspace.path,
                    resumeSessionID: nil,
                    attachments: [AgentFileAttachment(source: .localFile(path: "/nonexistent-must-not-read.png"))],
                    taskLabelKind: nil
                )
                do {
                    try await controller.prompt(AgentMessage(userMessage: "attachment override"), request: attachmentRequest)
                    XCTFail("Effective override attachments must be gated")
                } catch {
                    guard case AIProviderError.invalidConfiguration = error else { XCTFail("Unexpected error: \(error)")
                        await controller.shutdown()
                        continue
                    }
                }
            }
            XCTAssertEqual(builds.count, supported ? 1 : 0)
            let beforeText = recordedPrompts(at: record)
            XCTAssertEqual(beforeText.count, supported ? 1 : 0)
            if supported {
                let blocks = try XCTUnwrap(beforeText.first?["prompt"] as? [[String: Any]])
                XCTAssertEqual(blocks.map { $0["type"] as? String }, ["text", "image"])
                XCTAssertEqual(blocks.last?["data"] as? String, "AQID")
                XCTAssertEqual(blocks.last?["mimeType"] as? String, "image/png")
            }
            try await controller.prompt(AgentMessage(userMessage: "next text"))
            XCTAssertEqual(recordedPrompts(at: record).count, supported ? 2 : 1)
            let deadline = Date().addingTimeInterval(5)
            while !controller.advertisesCommand("compact", inProviderSession: bootstrap.sessionID), Date() < deadline {
                await Task.yield()
            }
            XCTAssertTrue(controller.advertisesCommand("compact", inProviderSession: bootstrap.sessionID))
            let inheritedAttachments = ACPRunRequest(
                agentKind: .cursor,
                modelString: nil,
                workspacePath: workspace.path,
                resumeSessionID: nil,
                attachments: [AgentFileAttachment(source: .localFile(path: "/must-not-read.png"))],
                taskLabelKind: nil
            )
            try await controller.promptAdvertisedCommand("compact", expectedSessionID: bootstrap.sessionID, request: inheritedAttachments)
            let commandBlocks = try XCTUnwrap(recordedPrompts(at: record).last?["prompt"] as? [[String: Any]])
            XCTAssertEqual(commandBlocks.count, 1)
            XCTAssertEqual(commandBlocks.first?["text"] as? String, "/compact")
            XCTAssertEqual(builds.count, supported ? 2 : 1)
            await controller.shutdown()
        }
    }

    func testAntigravityOneShotRefusesOversizeTextBeforeTransport() async throws {
        let workspace = try makeTemporaryDirectory()
        let record = workspace.appendingPathComponent("requests.jsonl")
        let provider = try FakeACPProvider(
            providerID: .antigravity,
            commandPath: makeFakeACPServerScript().path,
            environment: ["ACP_RECORD_PATH": record.path, "ACP_PROMPT_CAPABILITIES": "{}"],
            builds: BuildObserver()
        )
        let bridge = ACPHeadlessAgentProviderBridge(
            providerName: "Antigravity",
            makeProvider: { provider },
            makeRequest: { _, _ in self.makeRunRequest(agentKind: .antigravity, workspacePath: workspace.path) },
            makeController: { provider, request, _ in
                try ACPAgentSessionController(
                    provider: provider,
                    runRequest: request,
                    requestTimeouts: .init(bootstrapSeconds: 5, operationalSeconds: 5),
                    allowsProviderProcessLaunchForTesting: true
                )
            },
            approvalPolicy: .declineUnsupported
        )
        let boundary = String(repeating: "🧪", count: 48000)
        do {
            let stream = try await bridge.streamAgentMessage(AgentMessage(userMessage: boundary + "!"))
            for try await _ in stream {}
            XCTFail("Oversized Antigravity text must be refused")
        } catch {
            XCTAssertEqual(error.localizedDescription, AIProviderError.invalidConfiguration(detail: "Antigravity prompt exceeds 192,000 UTF-8 bytes.").localizedDescription)
        }
        XCTAssertTrue(recordedPrompts(at: record).isEmpty)
        let stream = try await bridge.streamAgentMessage(AgentMessage(userMessage: boundary))
        for try await _ in stream {}
        XCTAssertEqual(recordedPrompts(at: record).count, 1)
        await bridge.dispose()
    }

    func testExplicitTextBudgetRefusesBeforeWritingAndLeavesControllerReusable() async throws {
        let workspace = try makeTemporaryDirectory()
        let record = workspace.appendingPathComponent("requests.jsonl")
        let provider = try FakeACPProvider(
            providerID: .cursor,
            commandPath: makeFakeACPServerScript().path,
            environment: ["ACP_RECORD_PATH": record.path, "ACP_PROMPT_CAPABILITIES": "{}"],
            builds: BuildObserver()
        )
        let controller = try ACPAgentSessionController(
            provider: provider,
            runRequest: makeRunRequest(agentKind: .cursor, workspacePath: workspace.path),
            requestTimeouts: .init(bootstrapSeconds: 5, operationalSeconds: 5),
            allowsProviderProcessLaunchForTesting: true
        )
        _ = try await controller.bootstrap()
        do {
            try await controller.prompt(AgentMessage(userMessage: "🧪!"), maximumTextBytes: 4)
            XCTFail("An over-budget prompt must be refused before transport")
        } catch is ACPAgentSessionController.PromptTextBudgetExceeded {
            XCTAssertTrue(recordedPrompts(at: record).isEmpty)
        }
        try await controller.prompt(AgentMessage(userMessage: "🧪"), maximumTextBytes: 4)
        XCTAssertEqual(recordedPrompts(at: record).count, 1)
        await controller.shutdown()
    }

    func testNonImageAttachmentsDoNotNeedImageInputAndReachThePromptAsText() async throws {
        let workspace = try makeTemporaryDirectory()
        let record = workspace.appendingPathComponent("requests.jsonl")
        let builds = BuildObserver()
        let provider = try FakeACPProvider(
            providerID: .cursor,
            commandPath: makeFakeACPServerScript().path,
            environment: ["ACP_RECORD_PATH": record.path, "ACP_PROMPT_CAPABILITIES": "{}"],
            builds: builds
        )
        let controller = try ACPAgentSessionController(
            provider: provider,
            runRequest: makeRunRequest(agentKind: .cursor, workspacePath: workspace.path),
            requestTimeouts: .init(bootstrapSeconds: 5, operationalSeconds: 5),
            allowsProviderProcessLaunchForTesting: true
        )
        _ = try await controller.bootstrap()
        let csvBytes = Data("a,b\n1,2\n".utf8)
        let csv = AgentFileAttachment(
            source: .localFile(path: "/nonexistent-must-not-read.csv"),
            kind: .text,
            fileName: "table.csv",
            byteCount: csvBytes.count
        )
        let request = ACPRunRequest(
            agentKind: .cursor,
            modelString: nil,
            workspacePath: workspace.path,
            resumeSessionID: nil,
            attachments: [csv],
            taskLabelKind: nil
        )
        try await controller.prompt(AgentMessage(userMessage: "see @table.csv"), request: request)
        let oracleText = OracleAttachment(payload: .text("a,b\n1,2\n", csvBytes), fileName: "table.csv", title: nil)
        try await controller.prompt(AgentMessage(userMessage: "inline", attachments: [oracleText]), request: request)

        XCTAssertEqual(builds.count, 2)
        let prompts = recordedPrompts(at: record)
        XCTAssertEqual(prompts.count, 2)
        for prompt in prompts {
            let blocks = try XCTUnwrap(prompt["prompt"] as? [[String: Any]])
            XCTAssertEqual(blocks.map { $0["type"] as? String }, ["text"])
        }
        await controller.shutdown()
    }

    func testInheritedAttachmentsRejectBeforeReadingAndTextOverrideRecovers() async throws {
        let workspace = try makeTemporaryDirectory()
        let record = workspace.appendingPathComponent("requests.jsonl")
        let builds = BuildObserver()
        let provider = try FakeACPProvider(
            providerID: .cursor,
            commandPath: makeFakeACPServerScript().path,
            environment: ["ACP_RECORD_PATH": record.path],
            builds: builds
        )
        let request = ACPRunRequest(
            agentKind: .cursor,
            modelString: nil,
            workspacePath: workspace.path,
            resumeSessionID: nil,
            attachments: [AgentFileAttachment(source: .localFile(path: "/nonexistent-must-not-read.png"))],
            taskLabelKind: nil
        )
        let controller = try ACPAgentSessionController(
            provider: provider,
            runRequest: request,
            requestTimeouts: .init(bootstrapSeconds: 5, operationalSeconds: 5),
            allowsProviderProcessLaunchForTesting: true
        )
        _ = try await controller.bootstrap()
        do {
            try await controller.prompt(AgentMessage(userMessage: "inherited attachment"))
            XCTFail("Expected local rejection")
        } catch {
            guard case AIProviderError.invalidConfiguration = error else { XCTFail("Unexpected error: \(error)")
                await controller.shutdown()
                return
            }
        }
        XCTAssertEqual(builds.count, 0)
        XCTAssertTrue(recordedPrompts(at: record).isEmpty)
        try await controller.prompt(
            AgentMessage(userMessage: "text override"),
            request: makeRunRequest(agentKind: .cursor, workspacePath: workspace.path)
        )
        XCTAssertEqual(builds.count, 1)
        XCTAssertEqual(recordedPrompts(at: record).count, 1)
        await controller.shutdown()
    }

    func testRealPromptRPCFailureStillRetiresController() async throws {
        let workspace = try makeTemporaryDirectory()
        let provider = try FakeACPProvider(
            providerID: .cursor,
            commandPath: makeFakeACPServerScript().path,
            environment: ["ACP_FAIL_PROMPT": "1"]
        )
        let controller = try ACPAgentSessionController(
            provider: provider,
            runRequest: makeRunRequest(agentKind: .cursor, workspacePath: workspace.path),
            requestTimeouts: .init(bootstrapSeconds: 5, operationalSeconds: 5),
            allowsProviderProcessLaunchForTesting: true
        )
        _ = try await controller.bootstrap()
        do { try await controller.prompt(AgentMessage(userMessage: "transport failure"))
            XCTFail("Expected RPC failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("real RPC failure"))
        }
        do { try await controller.prompt(AgentMessage(userMessage: "must not reuse"))
            XCTFail("Failed controller must refuse")
        } catch {
            XCTAssertEqual(error.localizedDescription, "ACP controller expected sessionOpen or promptRunning, but was failed.")
        }
        await controller.shutdown()
    }

    private func recordedPrompts(at url: URL) -> [[String: Any]] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            guard let object = try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any],
                  object["method"] as? String == "session/prompt" else { return nil }
            return object["params"] as? [String: Any]
        }
    }

    private func makeRunRequest(
        agentKind: AgentProviderKind,
        workspacePath: String,
        resumeSessionID: String? = nil
    ) -> ACPRunRequest {
        ACPRunRequest(
            agentKind: agentKind,
            modelString: nil,
            workspacePath: workspacePath,
            resumeSessionID: resumeSessionID,
            attachments: [],
            taskLabelKind: nil
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        try makeTestDirectory(name: "ACPProviderSessionIdentityTests")
    }

    private func makeFakeACPServerScript() throws -> URL {
        let directory = try makeTemporaryDirectory()
        let scriptURL = directory.appendingPathComponent("fake_acp_server.py")
        let script = #"""
        #!/usr/bin/env python3
        import json
        import os
        import sys

        record_path = os.environ.get("ACP_RECORD_PATH")
        runtime_session_id = os.environ.get("ACP_RUNTIME_SESSION_ID", "runtime-session-id")
        fail_load = os.environ.get("ACP_FAIL_LOAD") == "1"
        load_error_code = int(os.environ.get("ACP_LOAD_ERROR_CODE", "-32602"))
        load_error_message = os.environ.get("ACP_LOAD_ERROR_MESSAGE")

        def record(method, params):
            if not record_path:
                return
            with open(record_path, "a", encoding="utf-8") as handle:
                handle.write(json.dumps({"method": method, "params": params}) + "\n")

        def probe_update(session_id, text):
            print(json.dumps({"jsonrpc":"2.0", "method":"session/update", "params":{"sessionId":session_id, "update":{"sessionUpdate":"agent_message_chunk", "content":{"type":"text", "text":text}}}}), flush=True)

        def respond(request_id, result=None, error=None):
            payload = {"jsonrpc": "2.0", "id": request_id}
            if error is not None:
                payload["error"] = error
            else:
                payload["result"] = result or {}
            print(json.dumps(payload), flush=True)

        for line in sys.stdin:
            try:
                request = json.loads(line)
            except Exception:
                continue
            method = request.get("method")
            params = request.get("params") or {}
            record(method, params)
            if method == "initialize":
                if os.environ.get("ACP_BOOTSTRAP_UPDATE_PROBE") == "1":
                    probe_update(runtime_session_id, "before-initialize-reply")
                respond(request.get("id"), {"agentCapabilities": {"loadSession": True, "promptCapabilities": json.loads(os.environ.get("ACP_PROMPT_CAPABILITIES", "{}"))}, "authMethods": []})
            elif method == "session/new":
                if os.environ.get("ACP_BOOTSTRAP_UPDATE_PROBE") == "1":
                    probe_update(runtime_session_id, "before-new-reply")
                if os.environ.get("ACP_COMMAND"):
                    print(json.dumps({"jsonrpc":"2.0", "method":"session/update", "params":{"sessionId":runtime_session_id, "update":{"sessionUpdate":"available_commands_update", "availableCommands":[{"name":os.environ["ACP_COMMAND"], "description":"command"}]}}}), flush=True)
                respond(request.get("id"), {"sessionId": runtime_session_id})
            elif method == "session/load":
                session_id = params.get("sessionId")
                if os.environ.get("ACP_BOOTSTRAP_UPDATE_PROBE") == "1":
                    probe_update(session_id, "during-load-replay")
                if fail_load:
                    message = load_error_message or ("session not found: " + str(session_id))
                    respond(request.get("id"), error={"code": load_error_code, "message": message})
                else:
                    respond(request.get("id"), {"sessionId": session_id})
            elif method == "session/prompt":
                if os.environ.get("ACP_BOOTSTRAP_UPDATE_PROBE") == "1":
                    probe_update("foreign-session-id", "foreign-after-open")
                    probe_update(params.get("sessionId"), "current-after-open")
                if os.environ.get("ACP_FAIL_PROMPT"):
                    respond(request.get("id"), error={"code":-32603, "message":"real RPC failure"})
                    continue
                respond(request.get("id"), {"stopReason": "end_turn", "usage": {"inputTokens": 1, "outputTokens": 2}})
            else:
                respond(request.get("id"), {})
        """#
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        return scriptURL
    }

    private func firstMessageStop(in stream: AsyncStream<NormalizedAgentRuntimeEvent>) async -> AIStreamResult? {
        for await event in stream {
            switch event {
            case let .stream(result) where result.type == "message_stop":
                return result
            case .terminal:
                return nil
            default:
                continue
            }
        }
        return nil
    }

    private func recordedSessionLoadIDs(at url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: { $0.isNewline }).compactMap { line in
            guard let data = String(line).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["method"] as? String == "session/load",
                  let params = object["params"] as? [String: Any]
            else {
                return nil
            }
            return params["sessionId"] as? String
        }
    }
}

private struct FakeACPProvider: ACPAgentProvider {
    let providerID: ACPProviderID
    let commandPath: String
    let environment: [String: String]
    var builds: BuildObserver?

    func support(for request: ACPRunRequest) async -> ACPSupportResult {
        .supported
    }

    func makeLaunchConfiguration(for request: ACPRunRequest) throws -> ACPLaunchConfiguration {
        ACPLaunchConfiguration(
            providerID: providerID,
            command: commandPath,
            arguments: [],
            environment: environment,
            workingDirectory: request.workspacePath,
            additionalPathHints: [],
            enableDebugLogging: false
        )
    }

    func makeSessionConfiguration(
        for request: ACPRunRequest,
        mcpServer: RepoPromptMCPServerConfiguration
    ) throws -> ACPSessionConfiguration {
        let workingDirectory = request.workspacePath ?? FileManager.default.temporaryDirectory.path
        let mode: ACPSessionConfiguration.Mode = if let resume = request.resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !resume.isEmpty {
            .load(existingSessionID: resume)
        } else {
            .new
        }
        return ACPSessionConfiguration(mode: mode, workingDirectory: workingDirectory, mcpServers: [])
    }

    func buildPromptBlocks(
        for message: AgentMessage,
        request: ACPRunRequest
    ) throws -> [[String: Any]] {
        builds?.increment()
        return try ACPPromptContentBuilder.blocks(text: message.userMessage, attachments: request.attachments, oracleAttachments: message.attachments)
    }

    func normalizeSessionUpdate(
        _ payload: [String: Any],
        sessionID: String
    ) -> [NormalizedAgentRuntimeEvent] {
        providerID == .devin ? ACPDefaultSessionUpdateNormalizer.normalize(payload, providerID: providerID) : []
    }

    func normalizeError(_ error: Error) -> Error {
        error
    }
}

private final class BuildObserver: Sendable {
    private let value = OSAllocatedUnfairLock(initialState: 0)
    var count: Int {
        value.withLock { $0 }
    }

    func increment() {
        value.withLock { $0 += 1 }
    }
}

final class AntigravityCLIUsageSourceTests: XCTestCase {
    private func readFixture(_ script: String) async throws -> ProviderQuotaSnapshot {
        try await AntigravityCLIUsageSource.read(using: CLIProcessConfiguration(
            command: "/bin/sh", processPurpose: .tool,
            commandSuffix: ["-c", script, "agy"], shellLookupMode: .disabled
        ))
    }

    func testLaunchFailureDoesNotExposeProcessPaths() {
        XCTAssertEqual(AntigravityCLIUsageSource.launchFailure(for: CLIProcessRunnerError.commandNotFound("/Users/private/agy")), .antigravityCLIUnavailable)
        XCTAssertEqual(AntigravityCLIUsageSource.launchFailure(for: CLIProcessRunnerError.waitFailed("private detail")), .antigravityUsageNotReported)
        let error = CLIProcessRunnerError.spawnFailed("Failed to launch /Users/private/agy in /private/tmp/secret")
        XCTAssertEqual(AntigravityCLIUsageSource.launchFailure(for: error).message, "Could not start Antigravity.")
    }

    func testManualRefreshUsesHeadlessCommandWithClosedInputAndIgnoresStderr() async throws {
        let snapshot = try await readFixture("""
        if [ "$*" = "--help" ]; then
            /usr/bin/touch .help-marker || exit 1
            echo 'Available subcommands:' >&2
            echo '  usage           Show account quota usage' >&2
            exit 0
        fi
        [ ! -f .help-marker ] || exit 3
        [ "$#" = 4 ] && [ "$*" = "--log-file /dev/null usage --json" ] || exit 1
        if read -r input; then exit 2; fi
        echo 'unrelated warning' >&2
        echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.42}]}]}}}'
        """)
        XCTAssertEqual(snapshot.buckets.first?.windows.first?.percent?.rawValue, 42)
        XCTAssertNil(snapshot.accountKey.opaqueAccountID)
    }

    func testOldCLIDoesNotReceivePositionalUsageArgument() async throws {
        do {
            _ = try await readFixture("""
            [ "$*" = "--help" ] || exit 1
            echo 'usage information is available in /usage' >&2
            echo 'Available subcommands:'
            echo '  conversations   List disk usage'
            """)
            XCTFail("Expected an upgrade hint")
        } catch let error as ProviderQuotaReadError {
            XCTAssertEqual(error, .antigravityUsageUnsupported)
        }
    }

    func testFailedCommandCannotPublishValidLookingOutput() async throws {
        do {
            _ = try await readFixture("""
            if [ "$*" = "--help" ]; then echo 'Available subcommands:'; echo '  usage   Show account quota usage'; exit 0; fi
            echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":1}]}]}}}'
            echo 'Please sign in as private@example.invalid' >&2
            exit 1
            """)
            XCTFail("Expected a sanitized sign-in error")
        } catch let error as ProviderQuotaReadError {
            XCTAssertEqual(error, .signInRequired)
        }
    }

    func testExcessiveDiagnosticOutputInvalidatesOtherwiseValidResponse() async throws {
        do {
            _ = try await readFixture("""
            if [ "$*" = "--help" ]; then echo 'Available subcommands:'; echo '  usage   Show account quota usage'; exit 0; fi
            /usr/bin/head -c 65536 /dev/zero >&2
            echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":1}]}]}}}'
            """)
            XCTFail("Expected bounded output")
        } catch let error as ProviderQuotaReadError {
            XCTAssertEqual(error, .antigravityUsageNotReported)
        }
    }

    func testAdvisoryReadWithoutConsentRefusedBeforeProviderLaunch() async throws {
        do {
            _ = try await AntigravityCLIUsageSource.read(.init(userInitiated: false, isAdvisory: true), allowAdvisoryRead: false)
            XCTFail("Expected advisory read without consent to be refused")
        } catch let error as ProviderQuotaReadError {
            XCTAssertEqual(error, .needsConsent)
        }
    }
}
