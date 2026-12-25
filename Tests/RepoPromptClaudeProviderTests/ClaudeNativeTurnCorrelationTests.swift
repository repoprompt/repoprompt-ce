import Darwin
import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptDomainRuntime
import RepoPromptProcess
import XCTest

private struct OwnerResolver: ClaudeCodeLaunchEnvironmentResolving {
    func resolve(variant _: ClaudeCodeRuntimeVariant, requestedModel: String?) async throws -> ClaudeCompatiblePluginLaunchEnvironment {
        ClaudeCompatiblePluginLaunchEnvironment(effectiveModel: requestedModel, environmentOverrides: [:], backendID: nil)
    }
}

private struct OwnerLaunchLease: ClaudeNativeConfigLease {
    let url: URL
    func release() {
        try? FileManager.default.removeItem(at: url)
    }
}

private struct OwnerHost: ClaudeNativeSessionHosting {
    var routeWitness = false
    var approvedToolName: String?
    var launchLease: OwnerLaunchLease?
    var onValidatedReader: (@Sendable (Int32) -> Void)?

    func repoPromptPermissionMatch(toolName: String, requestPayload _: [String: Any]) -> ClaudeNativePermissionMatch? {
        guard toolName == approvedToolName else { return nil }
        return .init(source: "owner-fixture", normalizedToolName: toolName, serverIdentifier: nil)
    }

    func filterEnvironment(_ environment: [String: String], variant _: ClaudeCodeRuntimeVariant) async -> [String: String] {
        environment
    }

    func mergeCurrentCarrier(into environment: [String: String]) -> [String: String] {
        environment
    }

    func processEnvironmentOverrides(for _: AgentCLIToolContext) -> [String: String] {
        routeWitness ? ["OWNER_ROUTE_WITNESS": "host"] : [:]
    }

    func hasModelSpecifier(_ model: String?) -> Bool {
        model != nil
    }

    func explicitEffortLevel(for _: String?) -> ClaudeCodeEffortLevel? {
        routeWitness ? .high : nil
    }

    func isDefaultModel(_ model: String) -> Bool {
        routeWitness && model == "host-default"
    }

    func shouldSuppressAbortArtifact(_ message: String) -> Bool {
        routeWitness && message == "host-abort"
    }

    func validateReadSourceFD(_ fd: Int32, label: String) throws {
        guard fcntl(fd, F_GETFL) >= 0 else { throw NSError(domain: label, code: Int(errno)) }
        onValidatedReader?(fd)
    }

    func supplementedPathHints(_ hints: [String]) -> [String] {
        hints
    }

    func expectedAgentClientName(for _: ClaudeCodeRuntimeVariant) -> String? {
        launchLease == nil ? nil : "originating-claude-process"
    }

    func isRawEventFileLoggingEnabled() -> Bool {
        false
    }

    func makeRawEventLogFileURL(workspacePath _: String?, sessionID _: String) -> URL? {
        nil
    }

    func recordLastRawEventLogFileURL(_: URL) {}
    func isReasoningExtractionEnabled() -> Bool {
        false
    }

    func appendReasoningDebug(_: String) {}
    func isRepoPromptToolName(_: String) -> Bool {
        false
    }

    #if DEBUG
        func debugStatusLineArguments(launchArguments _: [String], isFirstParty _: Bool, providerArguments: [String]) -> [String] {
            providerArguments
        }
    #endif
    func isMCPServerRunning() async -> Bool {
        launchLease != nil
    }

    func prepareMCPLaunchConfig() async throws -> any ClaudeNativeConfigLease {
        guard let launchLease else { throw NSError(domain: "owner fixture", code: 1) }
        return launchLease
    }

    func registerExpectedAgentPID(_: pid_t, clientName _: String, runID _: UUID) async {}
    func clearExpectedAgentPID(_: pid_t, clientName _: String, runID _: UUID) async {}
}

private func ownerConfig(
    command: String = "/usr/bin/false", toolContext: AgentCLIToolContext = .discoverRun, permissionMode: String = "default"
) -> ClaudeCodeAgentConfig {
    ClaudeCodeAgentConfig(
        commandName: command,
        additionalPathHints: [],
        modelString: nil,
        runtimeVariant: .standard,
        enableDebugLogging: false,
        sdkConnectTimeoutSeconds: 10,
        sdkRelaunchMaxAttempts: 1,
        permissionMode: permissionMode,
        allowNativeBashTool: false,
        toolContext: toolContext,
        disallowedBuiltInTools: [],
        mcpStrictMode: true,
        toolSearchEnabled: false,
        effortLevel: nil
    )
}

final class ClaudeNativeTurnCorrelationTests: XCTestCase {
    func testStdoutEOFReapsLiveChildAndRetiresBothReadersBeforeRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("claude-eof-fixture")
        try """
        #!/bin/sh
        IFS= read -r line || exit 1
        exec 1>&-
        while IFS= read -r line; do :; done
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let config = root.appendingPathComponent("mcp.json")
        let endpoints = OSAllocatedUnfairLock(initialState: [Int32: ino_t]())
        let host = OwnerHost(launchLease: .init(url: config), onValidatedReader: { fd in
            var info = Darwin.stat()
            XCTAssertEqual(fstat(fd, &info), 0)
            let inode = info.st_ino
            endpoints.withLock { $0[fd] = inode }
        })
        let controller = ClaudeNativeProcessSessionController(
            host: host, runID: UUID(), tabID: UUID(), windowID: 1,
            workspacePath: root.path, config: ownerConfig(command: executable.path, toolContext: .agentRun),
            environmentResolver: OwnerResolver()
        )
        let cleared = OwnerWrittenLines()
        let registrar = ClaudeNativeProcessSessionController.ExpectedAgentPIDRegistrar(
            register: { _, _, _ in }, clear: { pid, _, _ in
                XCTAssertEqual(kill(pid, 0), -1, "EOF must not discard an unreaped process")
                XCTAssertEqual(errno, ESRCH)
                cleared.append(Data())
            }
        )
        for launch in 1 ... 2 {
            try "{}".write(to: config, atomically: true, encoding: .utf8)
            endpoints.withLock { $0.removeAll() }
            do {
                _ = try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
                    try await controller.startOrResume(
                        existingSessionID: nil, model: nil, effortLevel: nil,
                        systemPromptOverride: nil, expectedAgentPIDRegistrar: registrar
                    )
                }
                XCTFail("The fixture closes stdout instead of initializing")
            } catch {
                await controller.shutdown()
            }
            XCTAssertEqual(cleared.count, launch)
            let descriptors = endpoints.withLock { $0 }
            XCTAssertEqual(descriptors.count, 2)
            func remaining() -> Int {
                descriptors.count(where: { fd, inode in
                    var info = Darwin.stat()
                    return fstat(fd, &info) == 0 && info.st_ino == inode
                })
            }
            // DispatchIO owns the last read callback and closes the FD asynchronously.
            let deadline = ContinuousClock.now + .seconds(2)
            while remaining() > 0, ContinuousClock.now < deadline {
                await Task.yield()
            }
            XCTAssertEqual(remaining(), 0)
        }
    }

    func testDirectExitWithInheritedStdoutSettlesPendingInitialization() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("claude-descendant-fixture")
        // The descendant inherits stdout and blocks on stdin until the controller
        // retires this launch. Waiting for EOF before noticing the direct exit deadlocks.
        try """
        #!/bin/sh
        IFS= read -r line || exit 1
        exec 3<&0
        /bin/cat <&3 &
        exit 7
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let config = root.appendingPathComponent("mcp.json")
        try "{}".write(to: config, atomically: true, encoding: .utf8)
        let controller = ClaudeNativeProcessSessionController(
            host: OwnerHost(launchLease: .init(url: config)), runID: UUID(), tabID: UUID(), windowID: 1,
            workspacePath: root.path, config: ownerConfig(command: executable.path, toolContext: .agentRun),
            environmentResolver: OwnerResolver()
        )
        let cleared = expectation(description: "direct child reaped and PID retired despite inherited stdout")
        let registrar = ClaudeNativeProcessSessionController.ExpectedAgentPIDRegistrar(
            register: { _, _, _ in }, clear: { pid, _, _ in
                XCTAssertEqual(kill(pid, 0), -1)
                XCTAssertEqual(errno, ESRCH)
                cleared.fulfill()
            }
        )
        let start = Task {
            try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
                try await controller.startOrResume(
                    existingSessionID: nil, model: nil, effortLevel: nil,
                    systemPromptOverride: nil, expectedAgentPIDRegistrar: registrar
                )
            }
        }
        await fulfillment(of: [cleared], timeout: 5)
        await controller.shutdown()
        if case .success = await start.result { XCTFail("The exited child cannot complete initialization") }
    }

    func testShutdownJoinsOriginatingPIDRegistrationAndActualProcessExit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("claude-fixture")
        try "#!/bin/sh\nwhile IFS= read -r line; do :; done\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let config = root.appendingPathComponent("mcp.json")
        try "{}".write(to: config, atomically: true, encoding: .utf8)
        let controller = ClaudeNativeProcessSessionController(
            host: OwnerHost(launchLease: .init(url: config)), runID: UUID(), tabID: UUID(), windowID: 1,
            workspacePath: root.path, config: ownerConfig(command: executable.path, toolContext: .agentRun),
            environmentResolver: OwnerResolver()
        )
        let registrationGate = AsyncStream<Void>.makeStream()
        let cleanupGate = AsyncStream<Void>.makeStream()
        defer {
            registrationGate.continuation.finish()
            cleanupGate.continuation.finish()
        }
        let registered = expectation(description: "original PID registration entered")
        let clearing = expectation(description: "original PID cleanup entered")
        let journal = OwnerWrittenLines()
        let returned = OwnerWrittenLines()
        let registrar = ClaudeNativeProcessSessionController.ExpectedAgentPIDRegistrar(
            register: { pid, _, _ in
                journal.append(Data(String(pid).utf8))
                registered.fulfill()
                for await _ in registrationGate.stream {}
                journal.append(Data("registered".utf8))
            },
            clear: { pid, _, _ in
                XCTAssertEqual(journal.count, 2, "PID cleanup must join the original registration producer")
                XCTAssertEqual(kill(pid, 0), -1, "Shutdown must positively reap the original process before PID cleanup")
                XCTAssertEqual(errno, ESRCH)
                clearing.fulfill()
                for await _ in cleanupGate.stream {}
                journal.append(Data("cleared".utf8))
            }
        )
        let start = Task {
            await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
                do {
                    _ = try await controller.startOrResume(
                        existingSessionID: nil,
                        model: nil,
                        effortLevel: nil,
                        systemPromptOverride: nil,
                        expectedAgentPIDRegistrar: registrar
                    )
                    XCTFail("A retired startup cannot initialize")
                } catch {}
            }
        }
        addTeardownBlock {
            registrationGate.continuation.finish()
            cleanupGate.continuation.finish()
            start.cancel()
            await controller.shutdown()
            await start.value
        }
        await fulfillment(of: [registered], timeout: 10)
        let pid = try XCTUnwrap(journal.line(at: 0).flatMap { String(data: $0, encoding: .utf8) }.flatMap(Int32.init))
        let shutdown = Task {
            await controller.shutdown()
            returned.append(Data())
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while kill(pid, 0) == 0, ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
        XCTAssertEqual(journal.count, 1, "Retirement cannot skip the held registration")
        XCTAssertEqual(returned.count, 0)
        registrationGate.continuation.finish()
        await fulfillment(of: [clearing], timeout: 10)
        let repeated = Task {
            await controller.shutdown()
            XCTAssertEqual(journal.count, 3, "Even a cancelled waiter must join actual PID cleanup")
        }
        repeated.cancel()
        cleanupGate.continuation.finish()
        await repeated.value
        await shutdown.value
        await start.value
        await controller.shutdown()
        XCTAssertEqual(journal.count, 3, "Repeated teardown must not replay registration cleanup")
        XCTAssertEqual(returned.count, 1)
    }

    func testInjectedHostRoutesLaunchAndModelPoliciesWithoutApp() async throws {
        let controller = ClaudeNativeProcessSessionController(
            host: OwnerHost(routeWitness: true), runID: UUID(), tabID: UUID(), windowID: 1,
            workspacePath: nil, config: ownerConfig(), environmentResolver: OwnerResolver()
        )
        let environment = await controller.test_effectiveLaunchEnvironment(base: [:])
        XCTAssertEqual(environment["OWNER_ROUTE_WITNESS"], "host")
        let defaultRequest = await controller.test_buildApplyFlagSettingsRequest(model: "host-default")
        XCTAssertNil(defaultRequest)
        let request = try await controller.test_resolveApplyFlagSettingsRequest(model: "owner-model")
        XCTAssertEqual((request?["settings"] as? [String: Any])?["effortLevel"] as? String, "high")
        let suppressed = await controller.shouldSuppressUserFacingStreamResult(AIStreamResult(type: "error", text: "host-abort"))
        XCTAssertTrue(suppressed)
        await controller.shutdown()
    }

    func testNewProviderActivityInvalidatesIdleRetirementBeforeListenerDelivery() async throws {
        let controller = await controller()
        try await feed(initFrame, to: controller)
        let sampled = await controller.claimIdleRetirement()
        let idle = try XCTUnwrap(sampled)
        XCTAssertEqual(idle.sessionID, "application-proof-session")
        try await feed(permissionFrame(id: "new-turn", tool: "Bash"), to: controller)
        XCTAssertFalse(idle.claim.commit())
        let busy = await controller.claimIdleRetirement()
        XCTAssertNil(busy)
        _ = try await nextApproval(controller)
        await controller.shutdown()
    }

    func testCommittedIdleRetirementRejectsProviderWorkAndUserWritesBeforeShutdown() async throws {
        let controller = await controller()
        try await feed(initFrame, to: controller)
        let sampled = await controller.claimIdleRetirement()
        let idle = try XCTUnwrap(sampled)
        XCTAssertTrue(idle.claim.commit())
        XCTAssertFalse(idle.claim.commit())
        try await feed(permissionFrame(id: "late-turn", tool: "Bash"), to: controller)
        let busy = await controller.hasTurnInFlight
        XCTAssertFalse(busy)
        do {
            _ = try await controller.sendUserMessage("late send")
            XCTFail("A retired controller cannot accept input")
        } catch NativeAgentRuntimeControllerError.configurationNotCurrent {}
        await controller.shutdown()
    }

    func testFullAccessAnswersToolPermissionOnlyAfterHostAdmission() async throws {
        let controller = ClaudeNativeProcessSessionController(
            host: OwnerHost(), runID: UUID(), tabID: UUID(), windowID: 1,
            workspacePath: nil, config: ownerConfig(permissionMode: "bypassPermissions"), environmentResolver: OwnerResolver()
        )
        let writes = OwnerWrittenLines()
        await controller.test_installConfigurationTransport(write: { writes.append($0) })
        try await feed(initFrame, to: controller)
        try await feed(permissionFrame(id: "full-access", tool: "Bash"), to: controller)
        let request = try await nextApproval(controller)
        XCTAssertEqual(writes.count, 0)
        let receipt = request.requestID.displayValue
        let refused = await controller.autoApproveAdmittedPermissionRequest(id: receipt, admission: { _ in .stale })
        XCTAssertTrue(refused, "An unowned receipt must not surface as a manual prompt")
        XCTAssertEqual(writes.count, 0, "An unowned receipt must not be answered")
        let stopped = await Task {
            await controller.autoApproveAdmittedPermissionRequest(id: receipt, admission: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return .automatic
            })
        }.value
        XCTAssertTrue(stopped)
        XCTAssertEqual(writes.count, 0, "Stop must block a write even if ownership has not been detached")
        let admitted = await controller.autoApproveAdmittedPermissionRequest(id: receipt, admission: { _ in .automatic })
        XCTAssertTrue(admitted)
        XCTAssertEqual(writes.count, 1)
        await controller.shutdown()
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 0))) as? [String: Any])
        let envelope = try XCTUnwrap(frame["response"] as? [String: Any])
        XCTAssertEqual((envelope["response"] as? [String: Any])?["behavior"] as? String, "allow")
    }

    func testExplicitSessionApprovalMatchesOnlyThatToolAndController() async throws {
        let controller = await controller()
        let writes = OwnerWrittenLines()
        await controller.test_installConfigurationTransport(write: { writes.append($0) })
        addTeardownBlock { await controller.shutdown() }
        try await feed(initFrame, to: controller)
        try await feed(permissionFrame(id: "first", tool: "Bash"), to: controller)
        let first = try await nextApproval(controller)
        await controller.respondToPermissionRequest(id: first.requestID.displayValue, decision: .accept)
        try await feed(permissionFrame(id: "second", tool: "Bash", suggestions: [["type": "addRules", "destination": "userSettings"]]), to: controller)
        let second = try await nextApproval(controller)
        XCTAssertEqual(second.sessionApprovalScope, .toolSession)
        let oneTimeDidNotPersist = await controller.autoApproveAdmittedPermissionRequest(
            id: second.requestID.displayValue, admission: { _ in .automatic }
        )
        XCTAssertFalse(oneTimeDidNotPersist)
        XCTAssertEqual(writes.count, 1)
        await controller.respondToPermissionRequest(id: second.requestID.displayValue, decision: .acceptForSession, rememberExplicitSessionApproval: true)
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 1))) as? [String: Any])
        let envelope = try XCTUnwrap(frame["response"] as? [String: Any])
        let response = try XCTUnwrap(envelope["response"] as? [String: Any])
        XCTAssertEqual(response["behavior"] as? String, "allow")
        XCTAssertNil(response["updatedPermissions"], "A local grant must not forward provider persistence suggestions")
        try await feed(permissionFrame(id: "third", tool: "Bash"), to: controller)
        let third = try await nextApproval(controller)
        XCTAssertEqual(writes.count, 2, "A remembered grant must wait for host admission")
        let admitted = await controller.autoApproveAdmittedPermissionRequest(
            id: third.requestID.displayValue, admission: { _ in .automatic }
        )
        XCTAssertTrue(admitted)
        XCTAssertEqual(writes.count, 3)
        try await feed(permissionFrame(id: "other", tool: "Write"), to: controller)
        let other = try await nextApproval(controller, expectedCancellations: [third.requestID.displayValue])
        let otherWasApproved = await controller.autoApproveAdmittedPermissionRequest(
            id: other.requestID.displayValue, admission: { _ in .automatic }
        )
        XCTAssertFalse(otherWasApproved)
        XCTAssertEqual(writes.count, 3)
        await controller.shutdown()

        let replacement = await self.controller()
        let replacementWrites = OwnerWrittenLines()
        await replacement.test_installConfigurationTransport(write: { replacementWrites.append($0) })
        addTeardownBlock { await replacement.shutdown() }
        try await feed(initFrame, to: replacement)
        try await feed(permissionFrame(id: "replacement", tool: "Bash"), to: replacement)
        let replacementRequest = try await nextApproval(replacement)
        let replacementWasApproved = await replacement.autoApproveAdmittedPermissionRequest(
            id: replacementRequest.requestID.displayValue, admission: { _ in .automatic }
        )
        XCTAssertFalse(replacementWasApproved)
        XCTAssertEqual(replacementWrites.count, 0)
    }

    func testNativeSessionAndAmendmentDecisionsReplyOnceWithoutProviderPermissionUpdates() async throws {
        let controller = await controller()
        let writes = OwnerWrittenLines()
        await controller.test_installConfigurationTransport(write: { writes.append($0) })
        addTeardownBlock { await controller.shutdown() }
        try await feed(initFrame, to: controller)
        let decisions: [AgentApprovalDecision] = [.acceptForSession, .acceptWithExecpolicyAmendment(#"["echo","fixture"]"#)]
        for (index, decision) in decisions.enumerated() {
            let id = "synthetic-allow-\(index)"
            try await feed(permissionFrame(id: id, tool: "Read", suggestions: [["type": "addRules", "destination": "userSettings"]]), to: controller)
            let request = try await nextApproval(controller)
            let alreadyAllowed = await controller.autoApproveAdmittedPermissionRequest(
                id: request.requestID.displayValue, admission: { _ in .automatic }
            )
            XCTAssertFalse(alreadyAllowed, "The prior non-card response did not remember the tool")
            await controller.respondToPermissionRequest(id: request.requestID.displayValue, decision: decision)
            XCTAssertEqual(writes.count, index + 1)
            let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: index))) as? [String: Any])
            let envelope = try XCTUnwrap(frame["response"] as? [String: Any])
            XCTAssertEqual(envelope["request_id"] as? String, id)
            let response = try XCTUnwrap(envelope["response"] as? [String: Any])
            XCTAssertEqual(response["behavior"] as? String, "allow")
            XCTAssertEqual((response["updatedInput"] as? [String: Any])?["command"] as? String, "echo fixture")
            XCTAssertNil(response["updatedPermissions"])
        }
    }

    func testSafeDefaultsRevokesRememberedGrantAndFencesOldCard() async throws {
        let controller = await controller()
        let writes = OwnerWrittenLines()
        await controller.test_installConfigurationTransport(write: { writes.append($0) })
        addTeardownBlock { await controller.shutdown() }
        try await feed(initFrame, to: controller)
        try await feed(permissionFrame(id: "explicit", tool: "Read"), to: controller)
        let explicit = try await nextApproval(controller)
        await controller.respondToPermissionRequest(
            id: explicit.requestID.displayValue, decision: .acceptForSession, rememberExplicitSessionApproval: true
        )
        try await feed(permissionFrame(id: "old-card", tool: "Read", suggestions: [["type": "addRules", "destination": "userSettings"]]), to: controller)
        let oldCard = try await nextApproval(controller)

        let safe = try XCTUnwrap(controller.stagePermissionPolicy(.init(mode: "default", allowsSessionToolGrants: false)))
        let allowedWhileChanging = await controller.autoApproveAdmittedPermissionRequest(
            id: oldCard.requestID.displayValue, admission: { _ in .automatic }
        )
        XCTAssertFalse(allowedWhileChanging)
        XCTAssertEqual(writes.count, 1)
        let safeApplied = await controller.applyStagedPermissionPolicy(revision: safe)
        XCTAssertTrue(safeApplied)
        await controller.respondToPermissionRequest(
            id: oldCard.requestID.displayValue, decision: .acceptForSession, rememberExplicitSessionApproval: true
        )
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 1))) as? [String: Any])
        let envelope = try XCTUnwrap(frame["response"] as? [String: Any])
        let response = try XCTUnwrap(envelope["response"] as? [String: Any])
        XCTAssertEqual(response["behavior"] as? String, "allow")
        XCTAssertNil(response["updatedPermissions"])

        try await feed(permissionFrame(id: "safe-card", tool: "Read"), to: controller)
        let safeCard = try await nextApproval(controller)
        XCTAssertEqual(safeCard.sessionApprovalScope, .oneTime)
        let safeAuto = await controller.autoApproveAdmittedPermissionRequest(
            id: safeCard.requestID.displayValue, admission: { _ in .automatic }
        )
        XCTAssertFalse(safeAuto)
        let configured = try XCTUnwrap(controller.stagePermissionPolicy(.init(mode: "default", allowsSessionToolGrants: true)))
        let configuredApplied = await controller.applyStagedPermissionPolicy(revision: configured)
        XCTAssertTrue(configuredApplied)
        let oldToolGrantSurvived = await controller.autoApproveAdmittedPermissionRequest(
            id: safeCard.requestID.displayValue, admission: { _ in .automatic }
        )
        XCTAssertFalse(oldToolGrantSurvived)
        XCTAssertEqual(writes.count, 2)
    }

    func testLivePermissionDowngradeRequiresItsNativeAcknowledgment() async throws {
        for accepted in [true, false] {
            let controller = ClaudeNativeProcessSessionController(
                host: OwnerHost(), runID: UUID(), tabID: UUID(), windowID: 1,
                workspacePath: nil, config: ownerConfig(permissionMode: "bypassPermissions"), environmentResolver: OwnerResolver()
            )
            let writes = OwnerWrittenLines()
            let modeSent = expectation(description: "Live permission mode request written")
            await controller.test_installConfigurationTransport(controlRequest: nil, write: { data in
                writes.append(data)
                if writes.count == 1 { modeSent.fulfill() }
            })
            addTeardownBlock { await controller.shutdown() }
            try await feed(initFrame, to: controller)
            try await feed(permissionFrame(id: "restricted", tool: "Read"), to: controller)
            let request = try await nextApproval(controller)
            let receipt = request.requestID.displayValue

            let revision = try XCTUnwrap(controller.stagePermissionPolicy(.init(mode: "default", allowsSessionToolGrants: true)))
            let change = Task { await controller.applyStagedPermissionPolicy(revision: revision) }
            await fulfillment(of: [modeSent], timeout: 2)
            let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 0))) as? [String: Any])
            let command = try XCTUnwrap(frame["request"] as? [String: Any])
            XCTAssertEqual(frame["type"] as? String, "control_request")
            XCTAssertEqual(command["subtype"] as? String, "set_permission_mode")
            XCTAssertEqual(command["mode"] as? String, "default")
            try await feed([
                "type": "control_response",
                "response": ["request_id": "unrelated-control", "subtype": "error", "error": "Unrelated fixture request"]
            ], to: controller)
            let deniedBeforeAck = await controller.autoApproveAdmittedPermissionRequest(
                id: receipt, admission: { _ in .automatic }
            )
            XCTAssertFalse(deniedBeforeAck)
            XCTAssertEqual(writes.count, 1)
            let requestID = try XCTUnwrap(frame["request_id"] as? String)
            var ack: [String: Any] = ["request_id": requestID, "subtype": accepted ? "success" : "error"]
            if !accepted { ack["error"] = "Fixture rejected permission change" }
            try await feed(["type": "control_response", "response": ack], to: controller)
            let applied = await change.value
            XCTAssertEqual(applied, accepted)
            if accepted {
                let deniedAfterAck = await controller.autoApproveAdmittedPermissionRequest(
                    id: receipt, admission: { _ in .automatic }
                )
                XCTAssertFalse(deniedAfterAck, "Full Access no longer authorizes new writes")
                XCTAssertEqual(writes.count, 1)
            } else {
                let denial = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 1))) as? [String: Any])
                let envelope = try XCTUnwrap(denial["response"] as? [String: Any])
                XCTAssertEqual(envelope["request_id"] as? String, "restricted")
                XCTAssertEqual((envelope["response"] as? [String: Any])?["behavior"] as? String, "deny")
                await controller.respondToPermissionRequest(id: receipt, decision: .accept)
                XCTAssertEqual(writes.count, 2, "The retired request cannot be accepted")
            }
        }
    }

    private func permissionFrame(id: String, tool: String, suggestions: [[String: String]]? = nil) -> [String: Any] {
        var request: [String: Any] = ["subtype": "can_use_tool", "tool_name": tool, "input": ["command": "echo fixture"]]
        request["permission_suggestions"] = suggestions
        return ["type": "control_request", "request_id": id, "request": request]
    }

    func testCancelledPermissionReceiptCannotAnswerReusedNativeID() async throws {
        let controller = await controller()
        let writes = OwnerWrittenLines()
        await controller.test_installConfigurationTransport(write: { writes.append($0) })
        addTeardownBlock { await controller.shutdown() }
        try await feed(initFrame, to: controller)
        let nativeID = "reused-permission"
        let request: [String: Any] = [
            "type": "control_request", "request_id": nativeID,
            "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo fixture"]]
        ]
        try await feed(request, to: controller)
        let first = try await nextApproval(controller)
        guard case let .claudeControl(firstID) = first.requestID else { return XCTFail("Expected Claude approval") }
        try await feed(["type": "control_cancel_request", "request_id": nativeID], to: controller)
        try await feed(request, to: controller)
        let second = try await nextApproval(controller, expectedCancellations: [firstID])
        guard case let .claudeControl(secondID) = second.requestID else { return XCTFail("Expected Claude approval") }
        XCTAssertNotEqual(firstID, secondID, "Reused native IDs must get new response authority")
        await controller.respondToPermissionRequest(id: firstID, decision: .accept)
        XCTAssertEqual(writes.count, 0, "A late decision cannot answer the successor's wire request")
        await controller.respondToPermissionRequest(id: secondID, decision: .accept)
        XCTAssertEqual(writes.count, 1)
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 0))) as? [String: Any])
        let response = try XCTUnwrap(frame["response"] as? [String: Any])
        XCTAssertEqual(response["request_id"] as? String, nativeID, "Opaque app receipts must not leak into the wire protocol")
        await controller.respondToPermissionRequest(id: secondID, decision: .cancel)
        XCTAssertEqual(writes.count, 1)
    }

    func testPendingPermissionReplayPreservesReceiptButChangedPayloadRevokesIt() async throws {
        let controller = await controller()
        let writes = OwnerWrittenLines()
        await controller.test_installConfigurationTransport(write: { writes.append($0) })
        addTeardownBlock { await controller.shutdown() }
        try await feed(initFrame, to: controller)
        func request(_ command: String) -> [String: Any] {
            [
                "type": "control_request",
                "request_id": "same-native-id",
                "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": command]]
            ]
        }
        try await feed(request("echo original"), to: controller)
        let first = try await nextApproval(controller)
        guard case let .claudeControl(firstID) = first.requestID else { return XCTFail("Expected Claude approval") }
        try await feed(request("echo original"), to: controller)
        let replay = try await nextApproval(controller)
        XCTAssertEqual(replay.requestID, first.requestID)
        XCTAssertEqual(replay.id, first.id, "Pending protocol redelivery must not manufacture a new prompt")
        try await feed(request("echo changed"), to: controller)
        let changed = try await nextApproval(controller, expectedCancellations: [firstID])
        guard case let .claudeControl(changedID) = changed.requestID else { return XCTFail("Expected Claude approval") }
        XCTAssertNotEqual(changedID, firstID)
        XCTAssertNotEqual(changed.id, first.id)
        XCTAssertEqual(changed.command, "echo changed")
        await controller.respondToPermissionRequest(id: firstID, decision: .accept)
        XCTAssertEqual(writes.count, 0, "The old prompt cannot authorize changed content")
        await controller.respondToPermissionRequest(id: changedID, decision: .accept)
        XCTAssertEqual(writes.count, 1)
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 0))) as? [String: Any])
        let envelope = try XCTUnwrap(frame["response"] as? [String: Any])
        XCTAssertEqual(envelope["request_id"] as? String, "same-native-id")
        let response = try XCTUnwrap(envelope["response"] as? [String: Any])
        XCTAssertEqual((response["updatedInput"] as? [String: Any])?["command"] as? String, "echo changed")
        try await feed(request("echo changed"), to: controller)
        let afterSettlement = try await nextApproval(controller)
        XCTAssertNotEqual(afterSettlement.requestID, changed.requestID, "Settled receipts cannot authorize a later identical request")
        await controller.respondToPermissionRequest(id: changedID, decision: .accept)
        XCTAssertEqual(writes.count, 1)
    }

    func testAutoApprovedReplacementRevokesEarlierPromptReceipt() async throws {
        let controller = ClaudeNativeProcessSessionController(
            host: OwnerHost(approvedToolName: "approved-fixture-tool"), runID: UUID(), tabID: UUID(), windowID: 1,
            workspacePath: nil, config: ownerConfig(), environmentResolver: OwnerResolver()
        )
        let writes = OwnerWrittenLines()
        await controller.test_installConfigurationTransport(write: { writes.append($0) })
        addTeardownBlock { await controller.shutdown() }
        try await feed(initFrame, to: controller)
        try await feed([
            "type": "control_request", "request_id": "changing-policy-request",
            "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo original"]]
        ], to: controller)
        let original = try await nextApproval(controller)
        guard case let .claudeControl(receipt) = original.requestID else { return XCTFail("Expected Claude approval") }
        try await feed([
            "type": "control_request", "request_id": "changing-policy-request",
            "request": ["subtype": "can_use_tool", "tool_name": "approved-fixture-tool", "input": [:]]
        ], to: controller)
        XCTAssertEqual(writes.count, 1)
        await controller.respondToPermissionRequest(id: receipt, decision: .accept)
        XCTAssertEqual(writes.count, 1, "Automatic approval must also revoke the previous prompt")
        let events = await finish(controller)
        XCTAssertEqual(events.compactMap { event -> String? in
            if case let .approvalCancelled(id) = event { return id }
            return nil
        }, [receipt])
        XCTAssertEqual(writes.count, 1, "Retirement must not deny an automatically settled replacement")
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 0))) as? [String: Any])
        let envelope = try XCTUnwrap(frame["response"] as? [String: Any])
        XCTAssertEqual(envelope["request_id"] as? String, "changing-policy-request")
        XCTAssertEqual((envelope["response"] as? [String: Any])?["behavior"] as? String, "allow")
    }

    func testShutdownDeniesUnconsumedPermissionsExactlyOnce() async throws {
        let controller = await controller()
        let writes = OwnerWrittenLines()
        await controller.test_installConfigurationTransport(write: { writes.append($0) })
        try await feed(initFrame, to: controller)
        for id in ["resolved", "pending-a", "pending-b"] {
            try await feed([
                "type": "control_request", "request_id": id,
                "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo fixture"]]
            ], to: controller)
        }
        let resolved = try await nextApproval(controller)
        guard case let .claudeControl(resolvedID) = resolved.requestID else { return XCTFail("Expected Claude approval") }
        await controller.respondToPermissionRequest(id: resolvedID, decision: .accept)
        XCTAssertEqual(writes.count, 1)

        // No listener has consumed the remaining approval events: controller retirement must not
        // depend on an app-side snapshot of requests that made it through the stream.
        let events = await finish(controller)
        let approvals = [resolvedID] + events.compactMap { event -> String? in
            guard case let .approvalRequest(request) = event,
                  case let .claudeControl(id) = request.requestID else { return nil }
            return id
        }
        XCTAssertEqual(approvals.count, 3)
        XCTAssertEqual(Set(approvals).count, 3)
        XCTAssertTrue(approvals.allSatisfy { UUID(uuidString: $0) != nil })
        XCTAssertEqual(writes.count, 3)
        var decisions: [String: String] = [:]
        for index in 0 ..< writes.count {
            let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: index))) as? [String: Any])
            XCTAssertEqual(frame["type"] as? String, "control_response")
            let envelope = try XCTUnwrap(frame["response"] as? [String: Any])
            let id = try XCTUnwrap(envelope["request_id"] as? String)
            let response = try XCTUnwrap(envelope["response"] as? [String: Any])
            XCTAssertNil(try decisions.updateValue(XCTUnwrap(response["behavior"] as? String), forKey: id))
            if id != "resolved" { XCTAssertEqual(response["interrupt"] as? Bool, true) }
        }
        XCTAssertEqual(decisions, ["resolved": "allow", "pending-a": "deny", "pending-b": "deny"])
        await controller.shutdown()
        try await controller.respondToPermissionRequest(id: XCTUnwrap(approvals.dropFirst().first), decision: .accept)
        XCTAssertEqual(writes.count, 3, "Retirement and late decisions cannot write duplicate responses")
    }

    func testShutdownFinishesWhenPendingPermissionDenialsCannotBeWritten() async throws {
        let controller = await controller()
        let writes = OwnerWrittenLines()
        await controller.test_installConfigurationTransport(write: { line in
            writes.append(line)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE))
        })
        try await feed(initFrame, to: controller)
        for id in ["pending-a", "pending-b"] {
            try await feed([
                "type": "control_request", "request_id": id,
                "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo fixture"]]
            ], to: controller)
        }
        let events = await finish(controller)
        XCTAssertEqual(events.count(where: { if case .approvalRequest = $0 { return true }
            return false
        }), 2)
        XCTAssertEqual(writes.count, 2, "Every pending denial is attempted even if the pipe is already closed")
        await controller.shutdown()
        let lateReceipt = try XCTUnwrap(events.compactMap { event -> String? in
            guard case let .approvalRequest(request) = event,
                  case let .claudeControl(id) = request.requestID else { return nil }
            return id
        }.first)
        await controller.respondToPermissionRequest(id: lateReceipt, decision: .accept)
        XCTAssertEqual(writes.count, 2)
    }

    func testRetirementWritesDoNotBlockOnFullOrClosedPipes() throws {
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        let writer = pipe.fileHandleForWriting
        defer { try? reader.close()
            try? writer.close()
        }
        let fd = writer.fileDescriptor
        let frame = Data("denial\n".utf8)
        try ClaudeNativeProcessSessionController.writeRetirementFrame(frame, to: fd)
        XCTAssertEqual(try reader.read(upToCount: frame.count), frame)

        let flags = fcntl(fd, F_GETFL)
        XCTAssertNotEqual(flags & O_NONBLOCK, 0)
        let buffer = Data(repeating: 0x61, count: 4096)
        while buffer.withUnsafeBytes({ Darwin.write(fd, $0.baseAddress, $0.count) }) > 0 {}
        XCTAssertEqual(errno, EAGAIN)
        XCTAssertNotEqual(fcntl(fd, F_SETFL, flags & ~O_NONBLOCK), -1)
        let finished = expectation(description: "Retirement does not wait for a child to drain stdin")
        DispatchQueue.global().async {
            do {
                try ClaudeNativeProcessSessionController.writeRetirementFrame(frame, to: fd)
                XCTFail("A full stdin pipe cannot accept a retirement frame")
            } catch {
                XCTAssertEqual(error as? FDWriteError, .system(errno: EAGAIN))
            }
            finished.fulfill()
        }
        wait(for: [finished], timeout: 2)

        try reader.close()
        XCTAssertThrowsError(try ClaudeNativeProcessSessionController.writeRetirementFrame(frame, to: fd)) {
            XCTAssertEqual($0 as? FDWriteError, .brokenPipe(errno: EPIPE))
        }
    }

    func testEOFDiscardsPermissionsBeforeLateDecisions() async throws {
        let controller = await controller()
        let writes = OwnerWrittenLines()
        await controller.test_installConfigurationTransport(write: { writes.append($0) })
        try await feed(initFrame, to: controller)
        try await feed([
            "type": "control_request", "request_id": "retired",
            "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo fixture"]]
        ], to: controller)
        let pending = try await nextApproval(controller)
        guard case let .claudeControl(receipt) = pending.requestID else { return XCTFail("Expected Claude approval") }
        await controller.test_handleStdoutEOF()
        await controller.respondToPermissionRequest(id: receipt, decision: .accept)
        await controller.shutdown()
        XCTAssertEqual(writes.count, 0, "An EOF-retired request cannot authorize work or leak into a later process")
    }

    private func controller(fallback: TimeInterval = 1) async -> ClaudeNativeProcessSessionController {
        let controller = ClaudeNativeProcessSessionController(
            host: OwnerHost(),
            runID: UUID(), tabID: UUID(), windowID: 1, workspacePath: nil,
            config: ownerConfig(), environmentResolver: OwnerResolver(),
            authoritativeTurnIdleFallbackSeconds: fallback
        )
        await controller.test_installConfigurationTransport(write: { _ in })
        return controller
    }

    private let initFrame: [String: Any] = [
        "type": "system", "subtype": "init", "claude_code_version": "2.1.292",
        "capabilities": ["msg_lifecycle_v1"]
    ]

    private func nextApproval(
        _ controller: ClaudeNativeProcessSessionController, expectedCancellations: [String] = []
    ) async throws -> AgentApprovalRequest {
        let received = expectation(description: "Native approval event received")
        let reader = Task { () -> (request: AgentApprovalRequest, cancellations: [String])? in
            var cancellations: [String] = []
            for await event in await controller.events {
                if case let .approvalCancelled(id) = event { cancellations.append(id) }
                if case let .approvalRequest(request) = event {
                    received.fulfill()
                    return (request, cancellations)
                }
            }
            return nil
        }
        await fulfillment(of: [received], timeout: 3)
        reader.cancel()
        let receivedValue = await reader.value
        let value = try XCTUnwrap(receivedValue)
        XCTAssertEqual(value.cancellations, expectedCancellations)
        return value.request
    }

    private func feed(_ payload: [String: Any], to controller: ClaudeNativeProcessSessionController) async throws {
        let data = try JSONSerialization.data(withJSONObject: payload)
        await controller.test_receiveConfigurationResponseLine(data)
    }

    func testObservedUnkeyedLocalCompactResultAnswersOnlyItsExactIdleCommand() async throws {
        let controller = await controller()
        let conversation = "application-proof-session"
        try await feed(initFrame.merging(["claude_code_version": "2.1.330", "session_id": conversation]) { _, new in new }, to: controller)
        do {
            _ = try await controller.compactContext(expectedConversationID: "other")
            XCTFail("The atomic write must refuse a different conversation")
        } catch {}
        let command = try await controller.compactContext(expectedConversationID: conversation)
        try await feed([
            "type": "system", "subtype": "compact_boundary", "session_id": conversation,
            "compact_metadata": ["trigger": "manual", "pre_tokens": 979_016, "post_tokens": 12329]
        ], to: controller)
        try await feed(result(text: "").merging([
            "session_id": conversation, "local_command": "compact", "queued_turn_count": 0, "is_error": false
        ]) { _, new in new }, to: controller)
        let events = await finish(controller)
        let terminals = completions(events)
        XCTAssertEqual(terminals.count, 1)
        XCTAssertEqual(terminals.first?.0, [command])
        XCTAssertEqual(terminals.first?.1, .completed)
        let evidence = events.compactMap { event in
            if case let .stream(result) = event { return result.claudeCompactEvidence }
            return nil
        }
        XCTAssertEqual(evidence.map(\.turnID), [command])
        XCTAssertEqual(evidence.map(\.postTokens), [12329])
    }

    func testCompactReceiptRejectsMissingOrUnrelatedBoundaryAndTerminal() {
        let conversation = "fixture-conversation"
        let turn = UUID()
        let valid: [String: Any] = ["trigger": "manual", "pre_tokens": 979_016, "post_tokens": 12329]
        var boundary: [String: Any] = ["type": "system", "subtype": "compact_boundary", "session_id": conversation]
        var terminal = result(text: "")
        terminal["session_id"] = conversation
        terminal["local_command"] = "compact"
        terminal["queued_turn_count"] = 0
        terminal["is_error"] = false
        for metadata in [
            ["trigger": "manual", "pre_tokens": 979_016],
            valid.merging(["post_tokens": true]) { _, new in new },
            valid.merging(["post_tokens": 979_016]) { _, new in new },
            valid.merging(["trigger": "auto"]) { _, new in new }
        ] {
            var receipt = ClaudeNativeCompactReceipt(conversationID: conversation, turnID: turn)
            boundary["compact_metadata"] = metadata
            receipt.observeBoundary(boundary)
            XCTAssertNil(receipt.finish(terminal, answeredIDs: [turn], isKeyed: true, currentConversation: conversation))
        }
        var receipt = ClaudeNativeCompactReceipt(conversationID: conversation, turnID: turn)
        boundary["compact_metadata"] = valid
        receipt.observeBoundary(boundary)
        XCTAssertNil(receipt.finish(terminal, answeredIDs: [UUID()], isKeyed: true, currentConversation: conversation))
        XCTAssertNil(receipt.finish(terminal, answeredIDs: [turn], isKeyed: true, currentConversation: "replacement"))
        XCTAssertNil(receipt.finish(terminal.merging(["is_error": true]) { _, new in new }, answeredIDs: [turn], isKeyed: true, currentConversation: conversation))
        XCTAssertNil(receipt.unkeyedCommandAnswer(terminal.merging(["local_command": "other"]) { _, new in new }, currentConversation: conversation))
        XCTAssertNil(receipt.unkeyedCommandAnswer(terminal.merging(["queued_turn_count": 1]) { _, new in new }, currentConversation: conversation))
    }

    func testLocalSizeRejectionSettlesOnlyTheCorrelatedInput() async throws {
        for keyed in [false, true] {
            let controller = await controller()
            if keyed { try await feed(initFrame, to: controller) }
            let host = try await controller.sendUserMessage("host input")
            var rejected = result(keyed ? [host] : nil, text: "Prompt is too long")
            rejected["session_id"] = "overfull"
            rejected["is_error"] = true
            rejected["duration_api_ms"] = 0
            rejected["api_error_status"] = NSNull()
            rejected["terminal_reason"] = "blocking_limit"
            try await feed(syntheticSizeRejection(), to: controller)
            var subordinate = rejected
            subordinate["parent_tool_use_id"] = "helper"
            try await feed(subordinate, to: controller)
            try await feed(rejected, to: controller)
            let events = await finish(controller)
            let terminal = completions(events)
            XCTAssertEqual(terminal.count, 1)
            XCTAssertEqual(terminal.first?.0, [host])
            XCTAssertEqual(terminal.first?.1, .claudeSizeFailure(.init(
                kind: .inputContextRejected, source: .localCLIRejection, conversationID: "overfull"
            )))
            XCTAssertFalse(events.contains { event in
                if case let .stream(value) = event { return value.text == "Prompt is too long" }
                return false
            })
        }
    }

    func testUnkeyedSizeRejectionAfterKeyedNegotiationFailsClosedWithoutAdoptingProviderTurn() async throws {
        let controller = await controller()
        try await feed(initFrame, to: controller)
        let host = try await controller.sendUserMessage("host input")
        try await feed(syntheticSizeRejection(), to: controller)
        var rejected = result(text: "Prompt is too long")
        rejected["is_error"] = true
        rejected["duration_api_ms"] = 0
        rejected["api_error_status"] = NSNull()
        rejected["terminal_reason"] = "blocking_limit"
        try await feed(rejected, to: controller)
        let events = await failureEvents(controller)
        let terminal = completions(events)
        XCTAssertEqual(terminal.count, 1)
        XCTAssertEqual(terminal.first?.0, [host])
        XCTAssertEqual(terminal.first?.1, .failed)
        XCTAssertFalse(events.contains { if case .providerTurnStarted = $0 { return true }
            return false
        })
    }

    private func syntheticSizeRejection() -> [String: Any] {
        ["type": "assistant", "error": "invalid_request", "session_id": "overfull", "message": [
            "model": "<synthetic>", "content": [["type": "text", "text": "Prompt is too long"]]
        ]]
    }

    private func result(_ ids: [UUID]? = nil, text: String = "answer") -> [String: Any] {
        var frame: [String: Any] = ["type": "result", "subtype": "success", "num_turns": 0, "result": text]
        if let ids {
            frame["user_message_uuids"] = ids.map(\.uuidString)
            frame["user_message_uuid"] = ids.last?.uuidString
        }
        return frame
    }

    private func assistant(_ id: UUID? = nil, text: String = "") -> [String: Any] {
        var frame: [String: Any] = [
            "type": "assistant", "message": ["id": "synthetic-message", "role": "assistant", "content": [["type": "text", "text": text]]]
        ]
        if let id { frame["user_message_uuid"] = id.uuidString }
        return frame
    }

    private func completions(_ events: [ClaudeNativeProcessSessionController.Event]) -> [([UUID], ClaudeNativeProcessSessionController.TurnStatus)] {
        let providerIDs = Set(events.compactMap { event -> UUID? in
            if case let .providerTurnStarted(id) = event { return id }
            return nil
        })
        return events.compactMap {
            let ids: [UUID]
            let status: ClaudeNativeProcessSessionController.TurnStatus
            switch $0 {
            case let .turnCompleted(id, value): (ids, status) = ([id], value)
            case let .turnsCompleted(group, value): (ids, status) = (group, value)
            default: return nil
            }
            let hostIDs = ids.filter { !providerIDs.contains($0) }
            return hostIDs.isEmpty ? nil : (hostIDs, status)
        }
    }

    private func finish(_ controller: ClaudeNativeProcessSessionController) async -> [ClaudeNativeProcessSessionController.Event] {
        await controller.shutdown()
        var events: [ClaudeNativeProcessSessionController.Event] = []
        for await event in await controller.events {
            events.append(event)
        }
        return events
    }

    private func failureEvents(_ controller: ClaudeNativeProcessSessionController) async -> [ClaudeNativeProcessSessionController.Event] {
        let stream = await controller.events
        let finished = expectation(description: "Protocol failure closes its event stream")
        let reader = Task {
            var events: [ClaudeNativeProcessSessionController.Event] = []
            for await event in stream {
                events.append(event)
            }
            finished.fulfill()
            return events
        }
        await fulfillment(of: [finished], timeout: 2)
        await controller.shutdown()
        return await reader.value
    }

    func testProviderOnlyInterruptReachesTransportAndCannotCancelFollowingHostInput() async throws {
        let controller = await controller()
        let controls = OwnerWrittenLines()
        await controller.test_installConfigurationTransport(controlRequest: { request in
            try controls.append(JSONSerialization.data(withJSONObject: request))
            return [:]
        }, write: { _ in })
        try await feed(initFrame, to: controller)
        try await feed(assistant(text: "provider work"), to: controller)
        let outcome = await controller.test_interruptRunningTurn(reason: "host supersedes provider")
        XCTAssertEqual(outcome, .acknowledged)
        XCTAssertEqual(controls.count, 1)
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(controls.line(at: 0))) as? [String: Any])
        XCTAssertEqual(request["subtype"] as? String, "interrupt")
        let hostID = try await controller.sendUserMessage("replacement")
        try await feed(result(text: "interrupted provider"), to: controller)
        try await feed(result([hostID]), to: controller)
        let events = await finish(controller)
        let providerID = try XCTUnwrap(events.compactMap { event -> UUID? in
            if case let .providerTurnStarted(id) = event { return id }
            return nil
        }.first)
        XCTAssertTrue(events.contains { event in
            switch event {
            case let .turnCompleted(id, status): id == providerID && status == .cancelled
            case let .turnsCompleted(ids, status): ids == [providerID] && status == .cancelled
            default: false
            }
        })
        XCTAssertEqual(completions(events).map(\.0), [[hostID]])
        XCTAssertEqual(completions(events).map(\.1), [.completed])
    }

    func testFirstInputAndZeroTurnCommandsUseExactEchoWithoutAnEchoLatch() async throws {
        let controller = await controller()
        let first = try await controller.sendUserMessage("baseline")
        try await feed(initFrame, to: controller)
        try await feed(result([first]), to: controller)
        let cost = try await controller.sendUserMessage("/cost")
        let compact = try await controller.sendUserMessage("/compact")
        try await feed(result([compact]), to: controller)
        try await feed(result([cost]), to: controller)
        let pending = await controller.hasTurnInFlight
        XCTAssertFalse(pending)
        let events = await finish(controller)
        XCTAssertEqual(completions(events).map(\.0), [[first], [compact], [cost]])
    }

    func testUnsolicitedResultCannotStealNewHostInputOrItsOutputAndApprovalsStillFlow() async throws {
        let controller = await controller()
        try await feed(initFrame, to: controller)
        try await feed(assistant(text: "unowned text"), to: controller)
        let host = try await controller.sendUserMessage("B")
        try await feed([
            "type": "control_request", "request_id": "approval-U",
            "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo synthetic"]]
        ], to: controller)
        await controller.test_receiveConfigurationResponseLine(Data("Unsolicited background work completed while another input waited for service.".utf8))
        try await feed(result(text: "unowned final"), to: controller)
        let pending = await controller.hasTurnInFlight
        XCTAssertTrue(pending)
        var subagent = assistant(host, text: "child answer")
        subagent["parent_tool_use_id"] = "synthetic-parent-tool"
        try await feed(subagent, to: controller)
        try await feed(assistant(text: "subagent ownership probe"), to: controller)
        try await feed(assistant(host, text: "owned text"), to: controller)
        try await feed(assistant(UUID(), text: "stale answer"), to: controller)
        try await feed(result([host], text: "owned final"), to: controller)
        try await feed(result([host], text: "duplicate"), to: controller)
        let events = await finish(controller)
        XCTAssertEqual(completions(events).map(\.0), [[host]])
        let text = events.compactMap { event -> String? in
            if case let .stream(result) = event { return result.text }
            return nil
        }.joined()
        XCTAssertTrue(text.contains("unowned"), "C2 routes provider output under its own start boundary")
        let starts = events.compactMap { event -> UUID? in
            if case let .providerTurnStarted(id) = event { return id }
            return nil
        }
        XCTAssertEqual(starts.count, 2, "The later unstamped main-thread probe is a second live provider execution")
        XCTAssertTrue(events.contains { if case let .turnsCompleted(ids, _) = $0 { return ids.contains(starts[0]) && !ids.contains(host) }
            return false
        })
        XCTAssertFalse(text.contains("duplicate"))
        XCTAssertFalse(text.contains("stale answer"))
        XCTAssertFalse(text.contains("child answer"), "A subagent frame cannot establish main-thread ownership")
        XCTAssertTrue(text.contains("subagent ownership probe"))
        XCTAssertTrue(text.contains("Unsolicited background"), "Plaintext salvage now belongs to the live provider execution")
        XCTAssertTrue(text.contains("owned text"))
        XCTAssertTrue(events.contains { if case .approvalRequest = $0 { return true }
            return false
        })
    }

    private func streamEvent(_ event: [String: Any], inputID: UUID? = nil, parentKey: String? = nil) -> [String: Any] {
        var frame: [String: Any] = ["type": "stream_event", "event": event]
        if let inputID { frame["user_message_uuid"] = inputID.uuidString }
        if let parentKey { frame[parentKey] = "synthetic-parent-tool" }
        return frame
    }

    func testCommandLifecycleStartedAdoptsProviderOutputAndMatchingResult() async throws {
        let controller = await controller()
        try await feed(initFrame, to: controller)
        let providerInput = UUID()
        try await feed(["type": "command_lifecycle", "state": "started", "command_uuid": providerInput.uuidString], to: controller)
        try await feed(assistant(text: "provider start"), to: controller)
        try await feed(streamEvent([
            "type": "content_block_delta", "delta": ["type": "text_delta", "text": "provider continuation"]
        ]), to: controller)
        try await feed(result([providerInput], text: "provider final"), to: controller)
        let events = await finish(controller)
        let providerIDs = events.compactMap { event -> UUID? in
            if case let .providerTurnStarted(id) = event { return id }
            return nil
        }
        XCTAssertEqual(providerIDs.count, 1)
        XCTAssertTrue(events.contains { event in
            if case let .turnsCompleted(ids, status) = event, ids == providerIDs {
                if case .completed = status { return true }
            }
            return false
        })
        let text = events.compactMap { event -> String? in
            if case let .stream(value) = event { return value.text }
            return nil
        }.joined()
        XCTAssertTrue(text.contains("provider continuation"))
        XCTAssertTrue(text.contains("provider final"))
    }

    func testProviderPickupRejectsForeignDeltasWithoutHidingHostOutput() async throws {
        let controller = await controller()
        try await feed(initFrame, to: controller)
        try await feed(assistant(text: "provider start"), to: controller)
        let host = try await controller.sendUserMessage("B")
        try await feed(assistant(host), to: controller)
        let foreign = UUID()
        try await feed(streamEvent([
            "type": "message_start", "message": ["id": foreign.uuidString, "role": "assistant"]
        ], inputID: foreign), to: controller)
        try await feed(streamEvent([
            "type": "content_block_delta", "delta": ["type": "text_delta", "text": "stale foreign delta"]
        ]), to: controller)
        try await feed(streamEvent([
            "type": "message_start", "message": ["id": host.uuidString, "role": "assistant"]
        ], inputID: host), to: controller)
        try await feed(streamEvent([
            "type": "content_block_delta", "delta": ["type": "text_delta", "text": "host delta"]
        ]), to: controller)
        try await feed(result([host]), to: controller)
        let events = await finish(controller)
        let providerIDs = events.compactMap { event -> UUID? in
            if case let .providerTurnStarted(id) = event { return id }
            return nil
        }
        XCTAssertEqual(providerIDs.count, 1)
        let completed = events.compactMap { event -> [UUID]? in
            if case let .turnsCompleted(ids, status) = event, case .completed = status { return ids }
            return nil
        }
        XCTAssertEqual(completed.count, 1)
        XCTAssertEqual(Set(completed.first ?? []), Set([host] + providerIDs))
        let output = events.compactMap { event -> String? in
            if case let .stream(value) = event { return value.text ?? value.reasoning }
            return nil
        }.joined()
        XCTAssertFalse(output.contains("stale foreign delta"))
        XCTAssertTrue(output.contains("host delta"))
    }

    func testForeignMessageRejectionPersistsAcrossDeltasWithoutRetiringHostInput() async throws {
        let controller = await controller()
        try await feed(initFrame, to: controller)
        let retired = try await controller.sendUserMessage("previous input")
        try await feed(result([retired]), to: controller)
        let host = try await controller.sendUserMessage("host input")
        try await feed(assistant(host), to: controller)
        for foreign in [retired, UUID()] {
            try await feed(streamEvent([
                "type": "message_start", "message": ["id": host.uuidString, "role": "assistant"]
            ], inputID: host), to: controller)
            try await feed(streamEvent([
                "type": "content_block_delta", "delta": ["type": "text_delta", "text": "accepted host delta"]
            ]), to: controller)
            try await feed(streamEvent([
                "type": "message_start", "message": ["id": foreign.uuidString, "role": "assistant"]
            ], inputID: foreign), to: controller)
            try await feed(streamEvent([
                "type": "content_block_delta", "delta": ["type": "text_delta", "text": "rejected foreign text"]
            ]), to: controller)
            try await feed(streamEvent([
                "type": "content_block_delta", "delta": ["type": "thinking_delta", "thinking": "rejected foreign reasoning"]
            ]), to: controller)
            try await feed(streamEvent(["type": "message_stop"]), to: controller)
            let pending = await controller.hasTurnInFlight
            XCTAssertTrue(pending, "Rejecting a message must not retire the host execution")
        }
        // A keyed result still settles A even while the latest message is rejected.
        try await feed(result([host], text: "host final"), to: controller)
        let pending = await controller.hasTurnInFlight
        XCTAssertFalse(pending)
        let events = await finish(controller)
        XCTAssertEqual(completions(events).map(\.0), [[retired], [host]])
        let output = events.compactMap { event -> String? in
            guard case let .stream(value) = event, ["content", "final_content", "reasoning"].contains(value.type) else { return nil }
            return value.text ?? value.reasoning
        }
        XCTAssertFalse(output.joined().contains("rejected foreign"))
        XCTAssertEqual(output.count(where: { $0 == "accepted host delta" }), 2)
        XCTAssertTrue(output.joined().contains("host final"))
    }

    func testSubagentDeltasCannotBorrowOrReplaceMainThreadOutputOwnership() async throws {
        let controller = await controller()
        try await feed(initFrame, to: controller)
        let host = try await controller.sendUserMessage("host input")
        try await feed(streamEvent([
            "type": "message_start", "message": ["id": host.uuidString, "role": "assistant"]
        ], inputID: host), to: controller)
        for parentKey in ["parent_tool_use_id", "parentToolUseId"] {
            try await feed(streamEvent([
                "type": "message_start", "message": ["id": "child-message", "role": "assistant"]
            ], inputID: UUID(), parentKey: parentKey), to: controller)
            try await feed(streamEvent([
                "type": "content_block_delta", "delta": ["type": "text_delta", "text": "rejected child text"]
            ], parentKey: parentKey), to: controller)
            try await feed(streamEvent([
                "type": "content_block_delta", "delta": ["type": "thinking_delta", "thinking": "rejected child reasoning"]
            ], parentKey: parentKey), to: controller)
            try await feed(streamEvent(["type": "message_stop"], parentKey: parentKey), to: controller)
            // The main stream resumes without a new message_start; child frames must
            // neither inherit its output owner nor overwrite it with their own.
            try await feed(streamEvent([
                "type": "content_block_delta", "delta": ["type": "text_delta", "text": "resumed host delta"]
            ]), to: controller)
        }
        let pending = await controller.hasTurnInFlight
        XCTAssertTrue(pending)
        try await feed(result([host]), to: controller)
        let events = await finish(controller)
        XCTAssertEqual(completions(events).map(\.0), [[host]])
        let output = events.compactMap { event -> String? in
            guard case let .stream(value) = event, ["content", "final_content", "reasoning"].contains(value.type) else { return nil }
            return value.text ?? value.reasoning
        }
        XCTAssertFalse(output.joined().contains("rejected child"))
        XCTAssertEqual(output.count(where: { $0 == "resumed host delta" }), 2)
    }

    func testGroupedPickupAndForeignIDsDoNotConsumeOtherPendingInputs() async throws {
        let controller = await controller()
        try await feed(initFrame, to: controller)
        try await feed(assistant(), to: controller)
        let b = try await controller.sendUserMessage("B")
        let c = try await controller.sendUserMessage("C")
        let d = try await controller.sendUserMessage("D")
        try await feed(result([UUID()]), to: controller)
        var grouped = result([b, c])
        grouped["origin"] = ["type": "task-notification"]
        try await feed(grouped, to: controller)
        let pending = await controller.hasTurnInFlight
        XCTAssertTrue(pending)
        try await feed(result([d]), to: controller)
        let events = await finish(controller)
        XCTAssertEqual(completions(events).map(\.0), [[b, c], [d]])
    }

    func testResolvedDeferredTargetsSurviveNewSendAndEOFDrainsOnlyUnresolved() async throws {
        let controller = await controller()
        try await feed(initFrame, to: controller)
        try await feed(["type": "system", "subtype": "session_state_changed", "state": "busy"], to: controller)
        let a = try await controller.sendUserMessage("A")
        let b = try await controller.sendUserMessage("B")
        try await feed(result([b]), to: controller)
        await controller.test_handleStdoutEOF()
        await controller.test_handleStdoutEOF()
        let events = await finish(controller)
        let completed = completions(events)
        XCTAssertEqual(completed.map(\.0), [[b], [a]])
        guard completed.count == 2 else { return }
        if case .completed = completed[0].1 {} else { XCTFail("Preserve resolved status") }
        if case .failed = completed[1].1 {} else { XCTFail("Fail only unresolved A") }
    }

    func testIdleAndFallbackUseResolvedTargetsRatherThanLaterSend() async throws {
        for useIdle in [true, false] {
            let controller = await controller(fallback: useIdle ? 10 : 0.01)
            let stream = await controller.events
            let completed = expectation(description: "Resolved A completes via idle or fallback")
            let a = try await controller.sendUserMessage("A")
            let b = try await controller.sendUserMessage("B")
            let reader = Task {
                var events: [ClaudeNativeProcessSessionController.Event] = []
                for await event in stream {
                    events.append(event)
                    if case let .turnsCompleted(ids, _) = event, ids == [b] { completed.fulfill() }
                }
                return events
            }
            try await feed(initFrame, to: controller)
            try await feed(["type": "system", "subtype": "session_state_changed", "state": "busy"], to: controller)
            try await feed(result([b]), to: controller)
            try await feed(result(), to: controller) // U's result cannot steal A or alter B's resolved status.
            if useIdle {
                try await feed(["type": "system", "subtype": "session_state_changed", "state": "idle"], to: controller)
            }
            await fulfillment(of: [completed], timeout: 2)
            let pending = await controller.hasTurnInFlight
            XCTAssertTrue(pending, "B's completion must leave A pending")
            try await feed(result([a]), to: controller)
            await controller.test_handleStdoutEOF()
            let events = await reader.value
            XCTAssertEqual(completions(events).map(\.0), [[b], [a]])
            await controller.shutdown()
        }
    }

    func testNativeCompactBoundaryVouchesOnlyForTheIsolatedHostInput() async throws {
        for usesKeyedProtocol in [false, true] {
            let controller = await controller()
            let stream = await controller.events
            if usesKeyedProtocol { try await feed(initFrame, to: controller) }
            let ref = await controller.currentSessionRef()
            let conversation = try XCTUnwrap(ref.sessionID)
            do {
                _ = try await controller.sendIsolatedCompact(expectedConversation: "wrong-conversation")
                XCTFail("A different conversation must not be compacted")
            } catch NativeAgentRuntimeControllerError.configurationNotCurrent {}
            let turn = try await controller.sendIsolatedCompact(expectedConversation: conversation)
            do {
                _ = try await controller.sendIsolatedCompact(expectedConversation: conversation)
                XCTFail("An outstanding input must prevent a second maintenance write")
            } catch NativeAgentRuntimeControllerError.configurationNotCurrent {}
            let boundary: [String: Any] = ["type": "system", "subtype": "compact_boundary"]
            try await feed(boundary.merging(["user_message_uuid": UUID().uuidString]) { _, new in new }, to: controller)
            try await feed(boundary.merging(["parent_tool_use_id": "nested-tool"]) { _, new in new }, to: controller)
            try await feed(boundary.merging(["session_id": "another-conversation"]) { _, new in new }, to: controller)
            try await feed(boundary, to: controller)
            try await feed(result(usesKeyedProtocol ? [turn] : nil), to: controller)
            try await feed(boundary, to: controller)
            await controller.shutdown()
            var proof: [UUID] = []
            for await event in stream {
                if case let .stream(report) = event, let input = report.nativeCompactInputID { proof.append(input) }
            }
            XCTAssertEqual(proof, [turn])
        }
    }

    func testProviderStartPrecedesDeferredHostCompletionOnIdleAndFallback() async throws {
        for useIdle in [true, false] {
            let controller = await controller(fallback: useIdle ? 10 : 0.01)
            let stream = await controller.events
            try await feed(initFrame, to: controller)
            let host = try await controller.sendUserMessage("host A")
            let completed = expectation(description: "A completes after U starts")
            let reader = Task {
                var events: [ClaudeNativeProcessSessionController.Event] = []
                for await event in stream {
                    events.append(event)
                    switch event {
                    case let .turnsCompleted(ids, _) where ids == [host]: completed.fulfill()
                    case let .turnCompleted(id, _) where id == host: completed.fulfill()
                    default: break
                    }
                }
                return events
            }
            try await feed(["type": "system", "subtype": "session_state_changed", "state": "busy"], to: controller)
            let provider = UUID()
            let batched = try [
                result([host], text: "host answer"),
                ["type": "command_lifecycle", "state": "started", "command_uuid": provider.uuidString]
            ].map { try JSONSerialization.data(withJSONObject: $0) + Data([10]) }.reduce(Data(), +)
            await controller.test_handleConfigurationStdoutChunk(batched)
            if useIdle {
                try await feed(["type": "system", "subtype": "session_state_changed", "state": "idle"], to: controller)
            } else {
                try await Task.sleep(for: .milliseconds(30))
            }
            await fulfillment(of: [completed], timeout: 2)
            try await feed(assistant(provider, text: "provider output"), to: controller)
            try await feed([
                "type": "control_request", "request_id": "provider-approval",
                "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo fixture"]]
            ], to: controller)
            await controller.shutdown()
            let events = await reader.value
            let startIndex = try XCTUnwrap(events.firstIndex { event in
                if case .providerTurnStarted = event { return true }
                return false
            })
            let completionIndex = try XCTUnwrap(events.firstIndex { event in
                switch event {
                case let .turnsCompleted(ids, _): ids == [host]
                case let .turnCompleted(id, _): id == host
                default: false
                }
            })
            XCTAssertLessThan(startIndex, completionIndex)
            let hostAnswerIndex = try XCTUnwrap(events.firstIndex { event in
                if case let .stream(value) = event { return value.text == "host answer" }
                return false
            })
            XCTAssertLessThan(hostAnswerIndex, startIndex, "Host final text precedes U's start, even when A's completion is deferred")
            XCTAssertEqual(events.count { event in
                if case let .stream(value) = event { return value.text == "provider output" }
                return false
            }, 1)
            XCTAssertEqual(events.count { event in
                guard case let .approvalRequest(request) = event,
                      case let .claudeControl(receipt) = request.requestID else { return false }
                return UUID(uuidString: receipt) != nil && request.itemID == "provider-approval"
            }, 1)
        }
    }

    func testUnsupportedVersionRetainsLegacySettlement() async throws {
        let controller = await controller()
        var old = initFrame
        old["claude_code_version"] = "2.1.291"
        try await feed(old, to: controller)
        let host = try await controller.sendUserMessage("B")
        try await feed(result(), to: controller)
        let events = await finish(controller)
        XCTAssertEqual(completions(events).map(\.0), [[host]])
    }

    func testResultWithTurnOpeningSingularResolvesAllConsumedInputsInOrder() throws {
        let a = UUID(), b = UUID(), c = UUID()
        var state = ClaudeNativeTurnCorrelation()
        state.observeInit(initFrame)
        state.register(a)
        try state.observeActivity(assistant(a))
        state.register(b)
        state.register(c)

        var frame = result([a, b, c])
        frame["user_message_uuid"] = a.uuidString
        XCTAssertEqual(try state.resolve(frame).inputIDs, [a, b, c])
        XCTAssertFalse(state.hasOutstanding)
    }

    func testMalformedGroupsFailAtomicallyAndInterruptBindingCannotMoveToLaterInput() throws {
        let a = UUID(), b = UUID()
        var state = ClaudeNativeTurnCorrelation()
        state.observeInit(initFrame)
        state.register(a)
        try state.observeActivity(assistant(a))
        let target = state.beginInterrupt()
        state.register(b)
        let resolved = try state.resolve(result([a]))
        XCTAssertTrue(resolved.interrupted, "Result-before-ACK is cancelled at the captured target")
        XCTAssertFalse(state.isInterruptPending(target), "A later ACK/failure is safe even with B outstanding")
        state.abandonInterrupt(target) // A late failure/timeout cannot modify B; success needs no mutation.
        XCTAssertFalse(try state.resolve(result([b])).interrupted)

        state.register(a)
        try state.observeActivity(assistant(a))
        let failedTarget = state.beginInterrupt()
        state.abandonInterrupt(failedTarget) // failed/timed-out interrupt before result
        XCTAssertFalse(try state.resolve(result([a])).interrupted)
        state.register(b)
        for malformed: [String: Any] in [
            ["user_message_uuids": [b.uuidString, "invalid"]],
            ["user_message_uuids": Array(repeating: b.uuidString, count: 65)],
            ["user_message_uuids": [b.uuidString], "user_message_uuid": a.uuidString],
            ["user_message_uuids": [String](), "user_message_uuid": b.uuidString],
            ["user_message_uuids": [b.uuidString], "user_message_uuid": "invalid"]
        ] {
            XCTAssertThrowsError(try state.resolve(malformed))
            XCTAssertTrue(state.hasOutstanding)
        }
        XCTAssertEqual(try state.resolve(result([b])).inputIDs, [b])
    }

    func testPreEvidenceInterruptDoesNotAssignQueuedInputToUnsolicitedExecution() throws {
        var state = ClaudeNativeTurnCorrelation()
        state.observeInit(initFrame)
        let b = UUID()
        state.register(b)
        let token = state.beginInterrupt()
        XCTAssertTrue(try state.observeActivity(assistant(text: "U")), "Provider output is visible in C2 without acquiring B")
        XCTAssertFalse(state.ownsOutput)
        var interruptedResult = result()
        interruptedResult["is_error"] = true
        let completion = try state.resolve(interruptedResult)
        XCTAssertTrue(completion.inputIDs.isEmpty)
        XCTAssertTrue(completion.interrupted)
        XCTAssertFalse(state.isInterruptPending(token))
        XCTAssertEqual(try state.resolve(result([b])).inputIDs, [b])
        let c = UUID()
        state.register(c)
        let noEvidence = state.beginInterrupt()
        state.acknowledgeInterrupt(noEvidence)
        try state.observeActivity(assistant(c))
        XCTAssertFalse(try state.resolve(result([c])).interrupted, "A no-op ACK must not cancel a future execution")
    }

    func testSilentAbortDoesNotRetireQueuedHostInEitherACKOrdering() throws {
        for response in ["ack", "result-first", "timeout"] {
            var state = ClaudeNativeTurnCorrelation()
            state.observeInit(initFrame)
            let b = UUID()
            state.register(b)
            let token = state.beginInterrupt()
            if response == "ack" { state.acknowledgeInterrupt(token) }
            if response == "timeout" { state.abandonInterrupt(token) }
            var aborted = result()
            aborted["subtype"] = "error_during_execution"
            aborted["is_error"] = true
            XCTAssertTrue(try state.resolve(aborted).inputIDs.isEmpty)
            XCTAssertTrue(state.hasOutstanding)
            XCTAssertEqual(try state.resolve(result([b])).inputIDs, [b])
        }
    }

    func testProtocolFailureFencesFollowingSuccessInSameRecoveredBurst() async throws {
        let controller = await controller()
        try await feed(initFrame, to: controller)
        let b = try await controller.sendUserMessage("B")
        var malformed = result([b])
        malformed["user_message_uuids"] = [b.uuidString, "invalid"]
        var burst = try JSONSerialization.data(withJSONObject: malformed)
        try burst.append(JSONSerialization.data(withJSONObject: result([b], text: "must not appear")))
        await controller.test_receiveConfigurationResponseLine(burst)
        do {
            _ = try await controller.sendUserMessage("queued after correlation failure")
            XCTFail("A failed correlation must refuse the next input before writing")
        } catch NativeAgentRuntimeControllerError.configurationNotCurrent {}
        let events = await failureEvents(controller)
        let answers = completions(events)
        XCTAssertEqual(answers.map(\.0), [[b]])
        guard let answer = answers.first else { return }
        if case .failed = answer.1 {} else { XCTFail("Protocol failure cannot later become success") }
        XCTAssertFalse(events.contains { if case let .stream(value) = $0 { return value.text == "must not appear" }
            return false
        })
    }

    func testMissingAnswerIdentityFailsKnownCommandAndSessionErrorWithoutHanging() async throws {
        for knownCommand in [true, false] {
            let controller = await controller()
            try await feed(initFrame, to: controller)
            let b = try await controller.sendUserMessage("synthetic input")
            if knownCommand {
                try await feed(["type": "command_lifecycle", "state": "started", "command_uuid": b.uuidString], to: controller)
            }
            var missing = result()
            missing["is_error"] = !knownCommand
            try await feed(missing, to: controller)
            let events = await failureEvents(controller)
            XCTAssertEqual(completions(events).map(\.0), [[b]])
            if case .failed = completions(events).first?.1 {} else { XCTFail("Missing answer identity is finite protocol failure") }
        }
    }

    func testAbsentIdentityFormsAndTransportResetDoNotCreateAHostOwner() async throws {
        for payload: [String: Any] in [
            ["user_message_uuid": NSNull()], ["user_message_uuids": NSNull()], ["user_message_uuids": []]
        ] {
            XCTAssertNil(try ClaudeNativeTurnCorrelation.inputIDs(payload))
        }
        let controller = await controller()
        try await feed(initFrame, to: controller)
        _ = await finish(controller)
        await controller.test_installConfigurationTransport(write: { _ in })
        await controller.ensureEventsStreamReady()
        var prooflessInit = initFrame
        prooflessInit.removeValue(forKey: "capabilities")
        try await feed(prooflessInit, to: controller)
        let b = try await controller.sendUserMessage("resumed input")
        try await feed(result(), to: controller)
        let events = await finish(controller)
        XCTAssertEqual(completions(events).map(\.0), [[b]], "A new transport without capability proof stays legacy")
    }

    private actor InterruptGate {
        nonisolated let entered: AsyncStream<Void>
        private let enteredContinuation: AsyncStream<Void>.Continuation
        private var response: CheckedContinuation<[String: Any], Error>?

        init() {
            let pair = AsyncStream<Void>.makeStream()
            entered = pair.stream
            enteredContinuation = pair.continuation
        }

        func request() async throws -> [String: Any] {
            try await withCheckedThrowingContinuation { continuation in
                response = continuation
                enteredContinuation.yield(())
            }
        }

        func release(failed: Bool = false) {
            if failed {
                response?.resume(throwing: ClaudeNativeProcessSessionController.ControllerError.controlRequestTimedOut(requestID: "test-interrupt"))
            } else { response?.resume(returning: [:]) }
            response = nil
        }
    }

    func testControllerInterruptGlueBindsResultAcrossACKAndEOFOrderings() async throws {
        // Two ACK orderings, timeout after settlement, and EOF while ACK is held.
        for ordering in ["result-before-ack", "ack-before-result", "timeout-after-result", "eof"] {
            let controller = await controller()
            try await feed(initFrame, to: controller)
            let a = try await controller.sendUserMessage("A")
            try await feed(assistant(a), to: controller)
            let b = try await controller.sendUserMessage("B")
            let gate = InterruptGate()
            await controller.test_setConfigurationControlRequest { _ in try await gate.request() }
            var entered = gate.entered.makeAsyncIterator()
            let interrupt = Task { await controller.test_interruptRunningTurn(reason: "synthetic steer") }
            await entered.next()
            if ordering == "ack-before-result" {
                await gate.release()
                let outcome = await interrupt.value
                XCTAssertEqual(outcome, .acknowledged)
                try await feed(result([a]), to: controller)
            } else {
                if ordering == "eof" { await controller.test_handleStdoutEOF() }
                else { try await feed(result([a]), to: controller) }
                await gate.release(failed: ordering == "timeout-after-result")
                let outcome = await interrupt.value
                XCTAssertEqual(outcome, ordering == "eof" ? .failed : .noTurnInFlight)
            }
            if ordering != "eof" { try await feed(result([b]), to: controller) }
            let events = await finish(controller)
            let answers = completions(events)
            XCTAssertEqual(answers.map(\.0), [[a], [b]], ordering)
            guard answers.count == 2 else { continue }
            if ordering != "eof" {
                if case .cancelled = answers[0].1 {} else { XCTFail("Target A must be cancelled") }
                if case .completed = answers[1].1 {} else { XCTFail("B must not inherit A's interrupt") }
            }
        }
    }

    func testUnownedStampedResultRetiresInterruptWithoutCancellingQueuedHostInputs() async throws {
        for ackFirst in [true, false] {
            for grouped in [false, true] {
                let controller = await controller()
                try await feed(initFrame, to: controller)
                let unowned = UUID()
                try await feed(assistant(), to: controller)
                try await feed(assistant(unowned, text: "unowned activity"), to: controller)
                let b = try await controller.sendUserMessage("B")
                var hostIDs = [b]
                if grouped { try await hostIDs.append(controller.sendUserMessage("C")) }
                let gate = InterruptGate()
                await controller.test_setConfigurationControlRequest { _ in try await gate.request() }
                var entered = gate.entered.makeAsyncIterator()
                let interrupt = Task { await controller.test_interruptRunningTurn(reason: "interrupt provider-owned work") }
                await entered.next()
                if ackFirst {
                    await gate.release()
                    let outcome = await interrupt.value
                    XCTAssertEqual(outcome, .acknowledged)
                }
                try await feed(result([unowned], text: "unowned final"), to: controller)
                let queued = await controller.hasTurnInFlight
                XCTAssertTrue(queued, "U's result cannot settle B or C")
                for id in hostIDs {
                    try await feed(assistant(id), to: controller)
                }
                if !ackFirst {
                    // Even a new host pickup before the old ACK must not inherit U's interrupt.
                    await gate.release()
                    let outcome = await interrupt.value
                    XCTAssertEqual(outcome, .noTurnInFlight)
                }
                try await feed(result(hostIDs, text: "host final"), to: controller)
                try await feed(result([unowned], text: "late unowned final"), to: controller)
                try await feed(result(hostIDs, text: "duplicate host final"), to: controller)
                let pending = await controller.hasTurnInFlight
                XCTAssertFalse(pending)
                let events = await finish(controller)
                let answers = completions(events)
                XCTAssertEqual(answers.map(\.0), [hostIDs], "Only B or the B/C group completes, exactly once")
                if case .completed = answers.first?.1 {} else { XCTFail("Queued host work must not inherit U's cancellation") }
                let output = events.compactMap { event -> String? in
                    if case let .stream(value) = event { return value.text ?? value.reasoning }
                    return nil
                }.joined()
                XCTAssertTrue(output.contains("unowned"), "An adopted provider turn keeps its own output")
                XCTAssertFalse(output.contains("duplicate host final"))
                XCTAssertTrue(output.contains("host final"))
            }
        }
    }

    func testLateForeignResultCannotClearInterruptForExecutingHostInput() async throws {
        for ackFirst in [true, false] {
            let controller = await controller()
            try await feed(initFrame, to: controller)
            let retiredUnowned = UUID()
            try await feed(assistant(), to: controller)
            try await feed(assistant(retiredUnowned), to: controller)
            try await feed(result([retiredUnowned]), to: controller)
            let a = try await controller.sendUserMessage("A")
            try await feed(assistant(a), to: controller)
            let b = try await controller.sendUserMessage("B")
            let gate = InterruptGate()
            await controller.test_setConfigurationControlRequest { _ in try await gate.request() }
            var entered = gate.entered.makeAsyncIterator()
            let interrupt = Task { await controller.test_interruptRunningTurn(reason: "interrupt host A") }
            await entered.next()
            if ackFirst {
                await gate.release()
                let outcome = await interrupt.value
                XCTAssertEqual(outcome, .acknowledged)
            }
            // Even foreign activity cannot reidentify an already host-owned execution.
            try await feed(assistant(retiredUnowned), to: controller)
            try await feed(result([retiredUnowned]), to: controller)
            try await feed(result([UUID()]), to: controller)
            try await feed(result([a]), to: controller)
            if !ackFirst {
                await gate.release()
                let outcome = await interrupt.value
                XCTAssertEqual(outcome, .noTurnInFlight)
            }
            try await feed(assistant(b), to: controller)
            try await feed(result([b]), to: controller)
            let events = await finish(controller)
            let answers = completions(events)
            XCTAssertEqual(answers.map(\.0), [[a], [b]])
            guard answers.count == 2 else { continue }
            if case .cancelled = answers[0].1 {} else { XCTFail("Late foreign results cannot clear A's interrupt") }
            if case .completed = answers[1].1 {} else { XCTFail("B must not inherit A's interrupt") }
        }
    }

    // MARK: - PR 2: Cooperative Mid-Turn Steering (priority: "next")

    private var cooperativeInitFrame: [String: Any] {
        [
            "type": "system",
            "subtype": "init",
            "session_id": "coop-session",
            "claude_code_version": "2.1.322",
            "capabilities": ["msg_lifecycle_v1"]
        ]
    }

    private func hookBlockedFrame(reason: String = "Hook policy rejected prompt", content: String? = nil) -> [String: Any] {
        var frame: [String: Any] = [
            "type": "system",
            "subtype": "informational",
            "level": "warning",
            "prevent_continuation": true,
            "prompt_submit_outcome": [
                "kind": "blocked_by_hook",
                "prompt_kept": false,
                "reason": reason
            ] as [String: Any]
        ]
        if let content {
            frame["content"] = content
        }
        return frame
    }

    func testCooperativeSteeringCapabilityMatrixAndReset() async throws {
        // Keyed correlation threshold stays >= 2.1.292; cooperative threshold is >= 2.1.322 + msg_lifecycle_v1.
        let cases: [(version: Any?, caps: Any?, keyed: Bool, cooperative: Bool)] = [
            ("2.1.291", ["msg_lifecycle_v1"], false, false),
            ("2.1.292", ["msg_lifecycle_v1"], true, false),
            ("2.1.321", ["msg_lifecycle_v1"], true, false),
            ("2.1.322", ["msg_lifecycle_v1"], true, true),
            ("2.2.0", ["msg_lifecycle_v1"], true, true),
            ("3.0.0", ["msg_lifecycle_v1"], true, true),
            ("2.1.322", ["other_cap"], false, false),
            ("2.1.322", nil, false, false),
            (nil, ["msg_lifecycle_v1"], false, false),
            ("2.1", ["msg_lifecycle_v1"], false, false),
            ("2.1.322-beta", ["msg_lifecycle_v1"], false, false),
            ("2.1.-1", ["msg_lifecycle_v1"], false, false)
        ]
        for (index, entry) in cases.enumerated() {
            var state = ClaudeNativeTurnCorrelation()
            var payload: [String: Any] = ["type": "system", "subtype": "init"]
            if let version = entry.version { payload["claude_code_version"] = version }
            if let caps = entry.caps { payload["capabilities"] = caps }
            state.observeInit(payload)
            XCTAssertEqual(state.enabled, entry.keyed, "case \(index) keyed")
            XCTAssertEqual(state.supportsCooperativeSteering, entry.cooperative, "case \(index) cooperative")
        }

        // Controller-scoped eligibility: 2.1.321 refuses cooperative write with zero writes.
        let writes = OwnerWrittenLines()
        let controller = await controller()
        await controller.test_installConfigurationTransport(write: { writes.append($0) })
        addTeardownBlock { await controller.shutdown() }
        let application = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
        guard case let .applied(proof) = application else { return XCTFail("Expected configuration proof") }
        try await feed([
            "type": "system",
            "subtype": "init",
            "claude_code_version": "2.1.321",
            "capabilities": ["msg_lifecycle_v1"]
        ], to: controller)
        let supportedOld = await controller.supportsCooperativeSteering
        XCTAssertFalse(supportedOld)
        do {
            _ = try await controller.sendUserMessage("B", configuration: proof, delivery: .cooperativeNext)
            XCTFail("Expected cooperativeSteeringUnsupported refusal on CLI < 2.1.322")
        } catch NativeAgentRuntimeControllerError.cooperativeSteeringUnsupported {
            // Expected zero-write refusal.
        }
        XCTAssertEqual(writes.count, 0, "Refused cooperative send must perform zero writes")

        // Resetting transport invalidates earlier capability observation.
        await controller.test_installConfigurationTransport(write: { writes.append($0) })
        try await feed(cooperativeInitFrame, to: controller)
        let supportedNew = await controller.supportsCooperativeSteering
        XCTAssertTrue(supportedNew)
        await controller.test_installConfigurationTransport(write: { writes.append($0) })
        let supportedAfterReset = await controller.supportsCooperativeSteering
        XCTAssertFalse(supportedAfterReset, "Transport replacement must invalidate earlier capability observation")
    }

    func testCooperativeNormalCaptured21322TraceSettlesOnceWithoutInterrupt() async throws {
        let writes = OwnerWrittenLines()
        let controller = await controller()
        await controller.test_installConfigurationTransport(write: { writes.append($0) })
        addTeardownBlock { await controller.shutdown() }
        let application = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
        guard case let .applied(proof) = application else { return XCTFail("Expected configuration proof") }
        try await feed(cooperativeInitFrame, to: controller)

        let a = try await controller.sendUserMessage("Turn A", configuration: proof, delivery: .standard)
        try await feed([
            "type": "assistant",
            "user_message_uuid": a.uuidString,
            "message": [
                "id": "msg-a-tool",
                "role": "assistant",
                "content": [
                    ["type": "tool_use", "id": "toolu_1", "name": "read_file", "input": ["path": "README.md"]]
                ]
            ]
        ], to: controller)

        let b = try await controller.sendUserMessage("Cooperative steer B", configuration: proof, delivery: .cooperativeNext)
        XCTAssertEqual(writes.count, 2)
        let lineA = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 0))) as? [String: Any])
        let lineB = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 1))) as? [String: Any])
        XCTAssertNil(lineA["priority"])
        XCTAssertEqual(lineB["priority"] as? String, "next")
        XCTAssertEqual(lineB["uuid"] as? String, b.uuidString)

        // Exact 2.1.322 sequence: queued -> tool finishes -> started -> completed -> plural result([A, B]).
        try await feed(["type": "command_lifecycle", "command_uuid": b.uuidString, "state": "queued"], to: controller)
        try await feed([
            "type": "user",
            "message": [
                "role": "user",
                "content": [
                    ["type": "tool_result", "tool_use_id": "toolu_1", "content": "file contents"]
                ]
            ]
        ], to: controller)
        try await feed(["type": "command_lifecycle", "command_uuid": b.uuidString, "state": "started"], to: controller)
        try await feed(["type": "command_lifecycle", "command_uuid": b.uuidString, "state": "completed"], to: controller)
        try await feed(assistant(b, text: "Combined reply after steer"), to: controller)
        try await feed(result([a, b], text: "Combined reply after steer"), to: controller)

        let events = await finish(controller)
        let answers = completions(events)
        XCTAssertEqual(answers.count, 1, "A and B must settle once via plural keyed completion")
        XCTAssertEqual(answers.first?.0, [a, b])
        if case .completed = answers.first?.1 {} else { XCTFail("Expected .completed status") }
        XCTAssertTrue(events.contains {
            if case let .stream(item) = $0 { return item.type == "tool_result" }
            return false
        }, "Active tool result must flow through uninterrupted")
    }

    func testCooperativeHookBlockedCaptured21322TraceWarnsBeforeFailureAndRetainsHealthyController() async throws {
        let controller = await controller()
        addTeardownBlock { await controller.shutdown() }
        let application = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
        guard case let .applied(proof) = application else { return XCTFail("Expected configuration proof") }
        try await feed(cooperativeInitFrame, to: controller)
        // Enable authoritative session_state_changed mode to verify hook rejection is NOT deferred.
        try await feed(["type": "system", "subtype": "session_state_changed", "state": "running"], to: controller)

        let a = try await controller.sendUserMessage("Turn A", configuration: proof, delivery: .standard)
        try await feed(assistant(a, text: "Working on A"), to: controller)
        let b = try await controller.sendUserMessage("Blocked steer B", configuration: proof, delivery: .cooperativeNext)

        // Hook-blocked sequence: started(B) -> completed(B) -> immediately adjacent system/informational.
        try await feed(["type": "command_lifecycle", "command_uuid": b.uuidString, "state": "started"], to: controller)
        try await feed(["type": "command_lifecycle", "command_uuid": b.uuidString, "state": "completed"], to: controller)
        try await feed(hookBlockedFrame(reason: "Blocked by lint hook", content: "UserPromptSubmit hook blocked prompt"), to: controller)

        // Turn A completes normally; controller remains healthy for Turn C.
        try await feed(result([a], text: "Turn A finished"), to: controller)
        try await feed(["type": "system", "subtype": "session_state_changed", "state": "idle"], to: controller)

        let c = try await controller.sendUserMessage("Turn C", configuration: proof, delivery: .standard)
        try await feed(assistant(c, text: "Turn C reply"), to: controller)
        try await feed(result([c], text: "Turn C reply"), to: controller)
        try await feed(["type": "system", "subtype": "session_state_changed", "state": "idle"], to: controller)

        let events = await finish(controller)
        let warningIndex = events.firstIndex {
            if case let .stream(item) = $0 {
                return item.type == "system" && item.text == "UserPromptSubmit hook blocked prompt"
            }
            return false
        }
        let bFailureIndex = events.firstIndex {
            if case let .turnsCompleted(ids, status) = $0 {
                return ids == [b] && status == .failed
            }
            return false
        }
        XCTAssertNotNil(warningIndex, "Actionable hook warning must be published")
        XCTAssertNotNil(bFailureIndex, "Hook-rejected B must emit keyed failed completion immediately")
        if let warningIndex, let bFailureIndex {
            XCTAssertLessThan(warningIndex, bFailureIndex, "Warning must precede B's failed completion")
        }
        let warningCount = events.count {
            if case let .stream(item) = $0 { return item.text == "UserPromptSubmit hook blocked prompt" }
            return false
        }
        XCTAssertEqual(warningCount, 1, "Hook warning must be published exactly once")

        let answers = completions(events)
        XCTAssertEqual(answers.map(\.0), [[b], [a], [c]])
        if case .failed = answers[0].1 {} else { XCTFail("B must fail") }
        if case .completed = answers[1].1 {} else { XCTFail("A must complete") }
        if case .completed = answers[2].1 {} else { XCTFail("C must succeed on the retained controller") }
    }

    func testHookRejectedAfterAFinishesRetiresEmptyHostExecutionAndKeepsControllerClean() async throws {
        let controller = await controller()
        addTeardownBlock { await controller.shutdown() }
        let application = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
        guard case let .applied(proof) = application else { return XCTFail("Expected configuration proof") }
        try await feed(cooperativeInitFrame, to: controller)

        let a = try await controller.sendUserMessage("Turn A", configuration: proof, delivery: .standard)
        let b = try await controller.sendUserMessage("Blocked B", configuration: proof, delivery: .cooperativeNext)
        try await feed(assistant(a, text: "A reply"), to: controller)
        try await feed(result([a], text: "A reply"), to: controller)

        // B starts alone in a fresh host execution, then is blocked by hook.
        try await feed(["type": "command_lifecycle", "command_uuid": b.uuidString, "state": "started"], to: controller)
        try await feed(["type": "command_lifecycle", "command_uuid": b.uuidString, "state": "completed"], to: controller)
        try await feed(hookBlockedFrame(reason: "Rejected alone"), to: controller)

        let inFlightAfterReject = await controller.hasTurnInFlight
        XCTAssertFalse(inFlightAfterReject, "Empty host execution must retire cleanly")

        let c = try await controller.sendUserMessage("Turn C", configuration: proof, delivery: .standard)
        try await feed(assistant(c, text: "C reply"), to: controller)
        try await feed(result([c], text: "C reply"), to: controller)

        let events = await finish(controller)
        let answers = completions(events)
        XCTAssertEqual(answers.map(\.0), [[a], [b], [c]])
        if case .completed = answers[0].1 {} else { XCTFail("A must complete") }
        if case .failed = answers[1].1 {} else { XCTFail("B must fail") }
        if case .completed = answers[2].1 {} else { XCTFail("C must succeed cleanly") }
    }

    func testRejectOutstandingPreservesProviderExecutionInterruptsAndPreventsDuplicateRetirement() throws {
        var state = ClaudeNativeTurnCorrelation()
        state.observeInit(cooperativeInitFrame)
        let b = UUID()
        state.register(b)
        // Start a provider-initiated execution, then associate B with it.
        XCTAssertTrue(try state.observeActivity(assistant(text: "Provider work")))
        let providerID = try XCTUnwrap(state.providerTurnID)
        let interruptToken = state.beginInterrupt()
        XCTAssertTrue(state.observeCommandLifecycleStarted(b))

        try state.rejectOutstanding(b)
        XCTAssertFalse(state.hasOutstanding)
        XCTAssertEqual(state.providerTurnID, providerID, "Provider-initiated execution must be preserved when host membership becomes empty")
        XCTAssertTrue(state.ownsProviderOutput)
        XCTAssertTrue(state.isInterruptPending(interruptToken), "Interrupt bound to preserved provider execution must remain intact")
        XCTAssertThrowsError(try state.rejectOutstanding(b), "Duplicate rejection must fail")
    }

    func testMultipleCooperativeInputsRejectsOnlyLifecycleIdentifiedInput() async throws {
        let controller = await controller()
        addTeardownBlock { await controller.shutdown() }
        let application = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
        guard case let .applied(proof) = application else { return XCTFail("Expected configuration proof") }
        try await feed(cooperativeInitFrame, to: controller)

        let a = try await controller.sendUserMessage("A", configuration: proof, delivery: .standard)
        try await feed(assistant(a, text: "A working"), to: controller)
        let b1 = try await controller.sendUserMessage("B1", configuration: proof, delivery: .cooperativeNext)
        let b2 = try await controller.sendUserMessage("B2", configuration: proof, delivery: .cooperativeNext)

        // Only B2 is rejected by hook; A and B1 remain outstanding and settle together.
        try await feed(["type": "command_lifecycle", "command_uuid": b2.uuidString, "state": "started"], to: controller)
        try await feed(["type": "command_lifecycle", "command_uuid": b2.uuidString, "state": "completed"], to: controller)
        try await feed(hookBlockedFrame(reason: "Only B2 blocked"), to: controller)

        try await feed(["type": "command_lifecycle", "command_uuid": b1.uuidString, "state": "started"], to: controller)
        try await feed(result([a, b1], text: "A+B1 done"), to: controller)

        let events = await finish(controller)
        let answers = completions(events)
        XCTAssertEqual(answers.map(\.0), [[b2], [a, b1]])
        if case .failed = answers[0].1 {} else { XCTFail("Only B2 must fail") }
        if case .completed = answers[1].1 {} else { XCTFail("A and B1 must settle together") }
    }

    func testDuplicateAndForeignCommandLifecycleNeverClearOwnershipOrCreateSpuriousProviderTurn() async throws {
        let controller = await controller()
        addTeardownBlock { await controller.shutdown() }
        let application = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
        guard case let .applied(proof) = application else { return XCTFail("Expected configuration proof") }
        try await feed(cooperativeInitFrame, to: controller)

        let a = try await controller.sendUserMessage("A", configuration: proof, delivery: .standard)
        try await feed(assistant(a, text: "Part 1"), to: controller)
        // Foreign and duplicate started/completed while A is active must NOT clear A's output ownership.
        try await feed(["type": "command_lifecycle", "command_uuid": UUID().uuidString, "state": "started"], to: controller)
        try await feed(["type": "command_lifecycle", "command_uuid": UUID().uuidString, "state": "completed"], to: controller)
        try await feed(["type": "command_lifecycle", "command_uuid": a.uuidString, "state": "started"], to: controller)
        try await feed([
            "type": "stream_event",
            "event": ["type": "content_block_delta", "delta": ["type": "text_delta", "text": " still-owned-by-A"]]
        ], to: controller)
        try await feed(result([a], text: "Done A"), to: controller)

        // Duplicate started(A) after A already settled must NOT synthesize a spurious provider turn.
        try await feed(["type": "command_lifecycle", "command_uuid": a.uuidString, "state": "started"], to: controller)
        let inFlightAfterDuplicate = await controller.hasTurnInFlight
        XCTAssertFalse(inFlightAfterDuplicate, "Duplicate command_lifecycle started for settled host input must not synthesize a provider turn")

        let events = await finish(controller)
        XCTAssertFalse(events.contains {
            if case .providerTurnStarted = $0 { return true }
            return false
        }, "Foreign/duplicate command_lifecycle must never emit providerTurnStarted")
        let streamedText = events.compactMap { event -> String? in
            if case let .stream(item) = event, item.type == "content" { return item.text }
            return nil
        }.joined()
        XCTAssertTrue(streamedText.contains("still-owned-by-A"), "A's output ownership must remain intact")
    }

    func testInterveningFrameOrDecodeGapInvalidatesHookRejectionWitnessAndRetiresProtocol() async throws {
        enum InterveningKind {
            case keepAlive
            case nonMatchingStream
            case malformedLine
        }
        for kind in [InterveningKind.keepAlive, .nonMatchingStream, .malformedLine] {
            let controller = await controller()
            addTeardownBlock { await controller.shutdown() }
            let application = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
            guard case let .applied(proof) = application else { return XCTFail("Expected configuration proof") }
            try await feed(cooperativeInitFrame, to: controller)

            let a = try await controller.sendUserMessage("A", configuration: proof, delivery: .standard)
            let b = try await controller.sendUserMessage("B", configuration: proof, delivery: .cooperativeNext)
            try await feed(["type": "command_lifecycle", "command_uuid": b.uuidString, "state": "started"], to: controller)
            try await feed(["type": "command_lifecycle", "command_uuid": b.uuidString, "state": "completed"], to: controller)

            switch kind {
            case .keepAlive:
                try await feed(["type": "keep_alive"], to: controller)
            case .nonMatchingStream:
                try await feed(["type": "system", "subtype": "status", "status": "working"], to: controller)
            case .malformedLine:
                await controller.test_receiveConfigurationResponseLine(Data("{not valid json".utf8))
            }

            try await feed(hookBlockedFrame(reason: "Ambiguous after gap"), to: controller)
            let events = await failureEvents(controller)
            let failedIDs = Set(completions(events).flatMap(\.0))
            XCTAssertEqual(failedIDs, [a, b], "Ambiguous hook rejection must retire protocol rather than guessing FIFO (\(kind))")
        }
    }

    func testCooperativeEOFFailsCleanlyWithoutInterruptFallback() async throws {
        let writes = OwnerWrittenLines()
        let controller = await controller()
        await controller.test_installConfigurationTransport(write: { writes.append($0) })
        addTeardownBlock { await controller.shutdown() }
        let application = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
        guard case let .applied(proof) = application else { return XCTFail("Expected configuration proof") }
        try await feed(cooperativeInitFrame, to: controller)

        let a = try await controller.sendUserMessage("A", configuration: proof, delivery: .standard)
        let b = try await controller.sendUserMessage("B", configuration: proof, delivery: .cooperativeNext)
        await controller.test_handleStdoutEOF()

        let events = await finish(controller)
        let answers = completions(events)
        XCTAssertEqual(answers.map(\.0), [[a], [b]])
        for answer in answers {
            if case .failed = answer.1 {} else { XCTFail("Expected EOF failure") }
        }
        XCTAssertEqual(writes.count, 2, "No interrupt control request may be written")
    }

    func testStandardInputHookBlockedFrameDoesNotTriggerCooperativeProtocolShutdown() async throws {
        let controller = await controller()
        addTeardownBlock { await controller.shutdown() }
        let application = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
        guard case let .applied(proof) = application else { return XCTFail("Expected configuration proof") }
        try await feed(cooperativeInitFrame, to: controller)

        // Standard (non-cooperative) input A is outstanding; no cooperative input exists.
        let a = try await controller.sendUserMessage("Standard A", configuration: proof, delivery: .standard)
        try await feed(hookBlockedFrame(reason: "Standard hook warning", content: "Standard prompt blocked by hook"), to: controller)

        // Controller must remain healthy (not shut down) and settle A normally, then accept Turn C.
        let stillActive = await controller.hasActiveSession
        XCTAssertTrue(stillActive, "Hook warning with only standard inputs outstanding must not trigger protocol shutdown")
        try await feed(result([a], text: "Standard A result"), to: controller)
        let c = try await controller.sendUserMessage("Standard C", configuration: proof, delivery: .standard)
        try await feed(result([c], text: "Standard C result"), to: controller)

        let events = await finish(controller)
        let answers = completions(events)
        XCTAssertEqual(answers.map(\.0), [[a], [c]])
        if case .completed = answers.first?.1 {} else { XCTFail("A must settle normally") }
        if case .completed = answers.last?.1 {} else { XCTFail("C must succeed on the retained controller") }
        XCTAssertTrue(events.contains {
            if case let .stream(item) = $0 { return item.type == "system" && item.text == "Standard prompt blocked by hook" }
            return false
        })
    }

    func testConcatenatedRecoveryDecodeGapInvalidatesHookRejectionWitness() async throws {
        let controller = await controller()
        addTeardownBlock { await controller.shutdown() }
        let application = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
        guard case let .applied(proof) = application else { return XCTFail("Expected configuration proof") }
        try await feed(cooperativeInitFrame, to: controller)

        let a = try await controller.sendUserMessage("A", configuration: proof, delivery: .standard)
        let b = try await controller.sendUserMessage("B", configuration: proof, delivery: .cooperativeNext)

        // Single concatenated line: started(B) + completed(B) + undecodable control_request segment + hookBlockedFrame.
        // The skipped malformed segment inside concatenated recovery must invalidate the witness.
        let startedData = try JSONSerialization.data(withJSONObject: [
            "type": "command_lifecycle", "command_uuid": b.uuidString, "state": "started"
        ])
        let completedData = try JSONSerialization.data(withJSONObject: [
            "type": "command_lifecycle", "command_uuid": b.uuidString, "state": "completed"
        ])
        let badControlSegment = Data(#"{"type":"control_request","request_id":123}"#.utf8)
        let hookBlockedData = try JSONSerialization.data(withJSONObject: hookBlockedFrame(reason: "Across decode gap"))
        var concatenated = Data()
        concatenated.append(startedData)
        concatenated.append(completedData)
        concatenated.append(badControlSegment)
        concatenated.append(hookBlockedData)

        await controller.test_receiveConfigurationResponseLine(concatenated)
        let events = await failureEvents(controller)
        let failedIDs = Set(completions(events).flatMap(\.0))
        XCTAssertEqual(failedIDs, [a, b], "A skipped segment in concatenated recovery must invalidate the witness and retire protocol")
    }

    func testConcatenatedRecoveryInterveningGarbageInvalidatesHookRejectionWitness() async throws {
        let controller = await controller()
        addTeardownBlock { await controller.shutdown() }
        let application = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
        guard case let .applied(proof) = application else { return XCTFail("Expected configuration proof") }
        try await feed(cooperativeInitFrame, to: controller)

        let a = try await controller.sendUserMessage("A", configuration: proof, delivery: .standard)
        let b = try await controller.sendUserMessage("B", configuration: proof, delivery: .cooperativeNext)

        // Intervening non-object bytes between recovered lifecycle frames and recovered hook-block frame.
        let startedData = try JSONSerialization.data(withJSONObject: [
            "type": "command_lifecycle", "command_uuid": b.uuidString, "state": "started"
        ])
        let completedData = try JSONSerialization.data(withJSONObject: [
            "type": "command_lifecycle", "command_uuid": b.uuidString, "state": "completed"
        ])
        let hookBlockedData = try JSONSerialization.data(withJSONObject: hookBlockedFrame(reason: "Across intervening garbage"))
        var concatenated = Data()
        concatenated.append(startedData)
        concatenated.append(completedData)
        concatenated.append(Data("GARBAGE".utf8))
        concatenated.append(hookBlockedData)

        await controller.test_receiveConfigurationResponseLine(concatenated)
        let events = await failureEvents(controller)
        let answers = completions(events)
        let completedIDs = answers.flatMap(\.0)
        XCTAssertEqual(completedIDs.count, 2, "Each outstanding turn must complete exactly once")
        XCTAssertEqual(Set(completedIDs), [a, b], "Intervening non-object bytes in concatenated recovery must invalidate the witness and retire protocol")
        for answer in answers {
            if case .failed = answer.1 {} else { XCTFail("Protocol retirement must fail every outstanding turn") }
        }
    }

    func testConcatenatedRecoveryTrailingGarbageOrUnclosedObjectInvalidatesHookRejectionWitness() async throws {
        let trailingCases: [(label: String, bytes: Data)] = [
            ("trailing-garbage", Data("GARBAGE".utf8)),
            ("unclosed-object", Data("{\"broken".utf8))
        ]
        for entry in trailingCases {
            let controller = await controller()
            addTeardownBlock { await controller.shutdown() }
            let application = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
            guard case let .applied(proof) = application else { return XCTFail("Expected configuration proof") }
            try await feed(cooperativeInitFrame, to: controller)

            let a = try await controller.sendUserMessage("A", configuration: proof, delivery: .standard)
            let b = try await controller.sendUserMessage("B", configuration: proof, delivery: .cooperativeNext)

            let startedData = try JSONSerialization.data(withJSONObject: [
                "type": "command_lifecycle", "command_uuid": b.uuidString, "state": "started"
            ])
            let completedData = try JSONSerialization.data(withJSONObject: [
                "type": "command_lifecycle", "command_uuid": b.uuidString, "state": "completed"
            ])
            var concatenated = Data()
            concatenated.append(startedData)
            concatenated.append(completedData)
            concatenated.append(entry.bytes)

            await controller.test_receiveConfigurationResponseLine(concatenated)
            try await feed(hookBlockedFrame(reason: "After \(entry.label)"), to: controller)
            let events = await failureEvents(controller)
            let answers = completions(events)
            let completedIDs = answers.flatMap(\.0)
            XCTAssertEqual(completedIDs.count, 2, "Each outstanding turn must complete exactly once (\(entry.label))")
            XCTAssertEqual(Set(completedIDs), [a, b], "Trailing \(entry.label) after recovered lifecycle frames must invalidate the witness before the next hook-block frame")
            for answer in answers {
                if case .failed = answer.1 {} else { XCTFail("Protocol retirement must fail every outstanding turn (\(entry.label))") }
            }
        }
    }

    func testConcatenatedRecoveryWithoutGapRoutesValidFramesAndPreservesHookWitness() async throws {
        let controller = await controller()
        addTeardownBlock { await controller.shutdown() }
        let application = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
        guard case let .applied(proof) = application else { return XCTFail("Expected configuration proof") }
        try await feed(cooperativeInitFrame, to: controller)

        let a = try await controller.sendUserMessage("A", configuration: proof, delivery: .standard)
        let b = try await controller.sendUserMessage("B", configuration: proof, delivery: .cooperativeNext)

        // Healthy concatenated frames with no gap preserve the hook witness and keep the controller healthy.
        let startedData = try JSONSerialization.data(withJSONObject: [
            "type": "command_lifecycle", "command_uuid": b.uuidString, "state": "started"
        ])
        let completedData = try JSONSerialization.data(withJSONObject: [
            "type": "command_lifecycle", "command_uuid": b.uuidString, "state": "completed"
        ])
        let hookBlockedData = try JSONSerialization.data(withJSONObject: hookBlockedFrame(reason: "Clean concatenated hook block", content: "Clean hook warning"))
        var concatenated = Data()
        concatenated.append(startedData)
        concatenated.append(completedData)
        concatenated.append(hookBlockedData)

        await controller.test_receiveConfigurationResponseLine(concatenated)
        try await feed(result([a], text: "A still succeeds"), to: controller)

        let events = await finish(controller)
        let answers = completions(events)
        XCTAssertEqual(answers.map(\.0), [[b], [a]])
        if case .failed = answers.first?.1 {} else { XCTFail("Hook-blocked B must fail") }
        if case .completed = answers.last?.1 {} else { XCTFail("A must complete cleanly on the healthy controller") }
        XCTAssertTrue(events.contains {
            if case let .stream(item) = $0 { return item.type == "system" && item.text == "Clean hook warning" }
            return false
        })
    }

    func testSameChunkFramerOverflowInvalidatesHookRejectionWitnessInStreamOrder() async throws {
        let controller = await controller()
        addTeardownBlock { await controller.shutdown() }
        let application = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
        guard case let .applied(proof) = application else { return XCTFail("Expected configuration proof") }
        try await feed(cooperativeInitFrame, to: controller)

        let a = try await controller.sendUserMessage("A", configuration: proof, delivery: .standard)
        let b = try await controller.sendUserMessage("B", configuration: proof, delivery: .cooperativeNext)

        // Single stdout chunk containing started(B)\ncompleted(B)\n followed by an >8 MB unterminated
        // overflow whose 128 KB retained tail is pure ASCII spaces. The overflow diagnostic must run
        // AFTER started(B) and completed(B) in true stream order so the witness is invalidated before
        // the next chunk's hook-block frame arrives.
        let startedData = try JSONSerialization.data(withJSONObject: [
            "type": "command_lifecycle", "command_uuid": b.uuidString, "state": "started"
        ])
        let completedData = try JSONSerialization.data(withJSONObject: [
            "type": "command_lifecycle", "command_uuid": b.uuidString, "state": "completed"
        ])
        let overflowPrefix = Data(repeating: 0x78, count: LineFramer.Limits.default.maxLineBytes + 1)
        let retainedWhitespaceTail = Data(repeating: 0x20, count: LineFramer.Limits.default.tailRetainBytes)

        var firstChunk = Data()
        firstChunk.append(startedData)
        firstChunk.append(0x0A)
        firstChunk.append(completedData)
        firstChunk.append(0x0A)
        firstChunk.append(overflowPrefix)
        firstChunk.append(retainedWhitespaceTail)

        var secondChunk = Data([0x0A])
        try secondChunk.append(JSONSerialization.data(withJSONObject: hookBlockedFrame(reason: "After same-chunk overflow")))
        secondChunk.append(0x0A)

        await controller.test_handleConfigurationStdoutChunk(firstChunk)
        await controller.test_handleConfigurationStdoutChunk(secondChunk)

        let events = await failureEvents(controller)
        let answers = completions(events)
        let completedIDs = answers.flatMap(\.0)
        XCTAssertEqual(completedIDs.count, 2, "Each outstanding turn must complete exactly once")
        XCTAssertEqual(Set(completedIDs), [a, b], "Same-chunk framer overflow must invalidate the witness in stream order and retire protocol")
        for answer in answers {
            if case .failed = answer.1 {} else { XCTFail("Protocol retirement must fail every outstanding turn") }
        }
    }
}

private final class OwnerWrittenLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [Data] = []
    func append(_ line: Data) {
        lock.lock()
        defer { lock.unlock() }
        lines.append(line)
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return lines.count
    }

    func line(at index: Int) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return lines.indices.contains(index) ? lines[index] : nil
    }
}
