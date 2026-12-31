import Darwin
import Foundation
import JSONSchema
import MCP
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptClaudeProvider
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
@testable import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
@testable import RepoPromptWorkspaceContext
import XCTest

#if DEBUG
    @MainActor
    extension MCPExportWatchdogIntegrationTests {
        func testOuterDeadlineSuppressesFormattingAndObserverPublication() async throws {
            for boundary in ["formatting", "observer"] {
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let endpoint = try fixture.endpointA()
                    let connectionID = endpoint.connectionID
                    let manager = fixture.networkManager
                    let clock = MCPExportWatchdogManualClock()
                    let observerProbe = MCPToolEventObserverProbe()
                    let runID = UUID()
                    let operationID = "delivery-authority-\(boundary)-\(UUID().uuidString)"
                    let exportURL = fixture.contextA.rootURL.appendingPathComponent("\(operationID).md")
                    var observerToken: UUID?
                    var responseTask: Task<PersistentMCPTestRPCResponse, Error>?
                    var pendingError: Error?

                    @MainActor
                    func cleanup() async throws {
                        if let responseTask {
                            responseTask.cancel()
                            _ = try? await responseTask.value
                        }
                        await manager.debugSetBeforeToolResultFormattingForTesting(nil)
                        await manager.debugSetBeforeToolCompletionObserversForTesting(nil)
                        await manager.debugSetResolvedToolOperationOverride(
                            toolName: MCPWindowToolName.prompt,
                            operation: nil
                        )
                        if let observerToken {
                            await manager.unregisterToolEventObserver(for: runID, token: observerToken)
                        }
                        await manager.debugSetDomainPeerIdentityForTesting(
                            connectionID: endpoint.connectionID,
                            identity: nil
                        )
                        await manager.debugResetToolExecutionWatchdogEnvironment()
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    }

                    do {
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        await manager.debugSeedConnectionRunRouting(
                            connectionID: endpoint.connectionID,
                            runID: runID,
                            windowID: fixture.contextA.window.windowID
                        )
                        observerToken = await manager.registerToolEventObserver(
                            for: runID,
                            observer: ServerNetworkManager.ToolEventObserver(
                                onCalled: { _, observedToolName, _ in
                                    guard observedToolName == MCPWindowToolName.prompt else { return }
                                    await observerProbe.recordCalled()
                                },
                                onCompleted: { _, observedToolName, _, _, _ in
                                    guard observedToolName == MCPWindowToolName.prompt else { return }
                                    await observerProbe.recordCompleted()
                                }
                            )
                        )
                        await manager.debugSetResolvedToolOperationOverride(toolName: MCPWindowToolName.prompt) {
                            .object(["ok": .bool(true)])
                        }
                        let expireDeliveryAuthority: @Sendable (UUID, String) async -> Void = {
                            hookedConnectionID,
                            hookedToolName in
                            guard hookedConnectionID == connectionID,
                                  hookedToolName == MCPWindowToolName.prompt
                            else { return }
                            try? await clock.advanceWithoutSleepers(
                                by: .seconds(MCPTimeoutPolicy.promptExportTotalEnvelopeSeconds)
                            )
                        }
                        if boundary == "formatting" {
                            await manager.debugSetBeforeToolResultFormattingForTesting(expireDeliveryAuthority)
                        } else {
                            await manager.debugSetBeforeToolCompletionObserversForTesting(expireDeliveryAuthority)
                        }
                        await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)

                        let activeResponseTask = Task {
                            try await endpoint.callTool(
                                name: MCPWindowToolName.prompt,
                                arguments: [
                                    "op": "export",
                                    "path": exportURL.path,
                                    "operation_id": operationID,
                                    "_rawJSON": true
                                ]
                            )
                        }
                        responseTask = activeResponseTask
                        await Self.assertSocketClosed(activeResponseTask, request: boundary)
                        responseTask = nil
                        let calledCount = await observerProbe.calledCount()
                        let completedCount = await observerProbe.completedCount()
                        XCTAssertEqual(calledCount, 1, boundary)
                        XCTAssertEqual(completedCount, 0, boundary)
                    } catch {
                        pendingError = error
                    }
                    do {
                        try await cleanup()
                    } catch {
                        if pendingError == nil {
                            pendingError = error
                        }
                    }
                    if let pendingError {
                        throw pendingError
                    }
                }
            }
        }

        func testServerBoundaryPreservesExportEnvelopeCompatibilityModes() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let manager = fixture.networkManager
                do {
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    let exportCases: [(label: String, arguments: [String: Any])] = [
                        (
                            "malformed-wrapper",
                            [
                                "args": [
                                    "op": "export",
                                    "path": fixture.contextA.rootURL.appendingPathComponent("malformed-wrapper.md").path,
                                    "operation_id": "malformed-wrapper-\(UUID().uuidString)",
                                    MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: "malformed"
                                ],
                                "_rawJSON": true
                            ]
                        ),
                        (
                            "explicit-finite",
                            [
                                "op": "export",
                                "path": fixture.contextA.rootURL.appendingPathComponent("explicit-finite.md").path,
                                "operation_id": "explicit-finite-\(UUID().uuidString)",
                                "_rawJSON": true,
                                MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: [
                                    "kind": MCPToolCallDeadlineEnvelope.Kind.ordinaryPromptExportV1.rawValue,
                                    "timeout_mode": "explicit_finite"
                                ]
                            ]
                        ),
                        (
                            "explicit-unbounded",
                            [
                                "op": "export",
                                "path": fixture.contextA.rootURL.appendingPathComponent("explicit-unbounded.md").path,
                                "operation_id": "explicit-unbounded-\(UUID().uuidString)",
                                "_rawJSON": true,
                                MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: [
                                    "kind": MCPToolCallDeadlineEnvelope.Kind.ordinaryPromptExportV1.rawValue,
                                    "timeout_mode": "explicit_unbounded"
                                ]
                            ]
                        )
                    ]

                    for exportCase in exportCases {
                        let response = try await endpoint.callTool(
                            name: MCPWindowToolName.prompt,
                            arguments: exportCase.arguments
                        )
                        XCTAssertFalse(
                            response.rawJSON.contains("\"isError\":true"),
                            "\(exportCase.label): \(response.rawJSON)"
                        )
                        let payloadArguments = exportCase.arguments["args"] as? [String: Any]
                            ?? exportCase.arguments
                        let path = try XCTUnwrap(payloadArguments["path"] as? String)
                        let operationID = try XCTUnwrap(payloadArguments["operation_id"] as? String)
                        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
                        let record = try await Self.journalRecord(operationID: operationID)
                        XCTAssertEqual(record.status.rawValue, DomainMutationJournalStatus.applied.rawValue)
                    }

                    let nonExport = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: [
                            "op": "get",
                            MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey: "malformed"
                        ]
                    )
                    XCTAssertFalse(nonExport.rawJSON.contains("\"isError\":true"), nonExport.rawJSON)
                    let probe = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "get"]
                    )
                    XCTAssertFalse(probe.rawJSON.contains("\"isError\":true"), probe.rawJSON)

                    await manager.debugSetDomainPeerIdentityForTesting(
                        connectionID: endpoint.connectionID,
                        identity: nil
                    )
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    await manager.debugSetDomainPeerIdentityForTesting(
                        connectionID: endpoint.connectionID,
                        identity: nil
                    )
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testUnixSocketRejectsExplicitNullIDAndPreservesEmptyStringIDForWatchdog() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            let stringRequestID = ""
            let pingRequestID = 79
            let accepted = MCPExecutionOneShotSignal<Void>()
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: UUID(),
                connectionGeneration: 1
            )
            await transport.debugSetBeforeInboundFrameOfferForTesting {
                accepted.signal(())
            }
            try await transport.connect()

            let requestFrame = Data(
                "[{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"tools/call\",\"params\":{\"name\":\"prompt\",\"arguments\":{\"op\":\"get\"}}},{\"jsonrpc\":\"2.0\",\"id\":\"\(stringRequestID)\",\"method\":\"tools/call\",\"params\":{\"name\":\"prompt\",\"arguments\":{\"op\":\"get\"}}},{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\",\"params\":{}},{\"jsonrpc\":\"2.0\",\"id\":\(pingRequestID),\"method\":\"ping\",\"params\":{}}]\n".utf8
            )
            let written = requestFrame.withUnsafeBytes { bytes in
                Darwin.write(peerFD, bytes.baseAddress, bytes.count)
            }
            XCTAssertEqual(written, requestFrame.count)
            await accepted.wait()

            let inbound = await transport.receive()
            var inboundIterator = inbound.makeAsyncIterator()
            let receivedFrame = try await inboundIterator.next()
            let forwardedFrame = try XCTUnwrap(receivedFrame)
            let forwardedBatch = try XCTUnwrap(
                JSONSerialization.jsonObject(with: forwardedFrame) as? [[String: Any]]
            )
            XCTAssertEqual(forwardedBatch.count, 3)
            XCTAssertFalse(forwardedBatch.contains { $0["id"] is NSNull })
            XCTAssertTrue(forwardedBatch.contains {
                $0["id"] as? String == stringRequestID && $0["method"] as? String == "tools/call"
            })
            XCTAssertTrue(forwardedBatch.contains {
                ($0["id"] as? NSNumber)?.intValue == pingRequestID && $0["method"] as? String == "ping"
            })
            XCTAssertTrue(forwardedBatch.contains {
                $0["id"] == nil && $0["method"] as? String == "notifications/initialized"
            })

            let invalidRequestObject = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Self.readJSONLines(from: peerFD, expectedCount: 1)[0]) as? [String: Any]
            )
            XCTAssertTrue(invalidRequestObject["id"] is NSNull)
            let invalidRequestError = try XCTUnwrap(invalidRequestObject["error"] as? [String: Any])
            XCTAssertEqual((invalidRequestError["code"] as? NSNumber)?.intValue, -32600)
            XCTAssertEqual(invalidRequestError["message"] as? String, "Invalid Request")

            let invocationID = UUID()
            let terminateControlFrame = try XCTUnwrap(
                RepoPromptControlNotification<RepoPromptTerminateParams>.terminate(
                    reason: .toolExecutionWatchdog,
                    message: MCPExecutionWatchdogTerminalContext.message
                ).encodedJSONLine()
            )
            MCPResponseDeliveryTracer.resetDebugEvents()
            let terminalCount = await transport.sendExecutionWatchdogTerminalErrors(context: .init(
                reason: "tool_execution_watchdog",
                toolName: MCPWindowToolName.prompt,
                handlerPhase: "provider_execution",
                invocationID: invocationID
            ), trailingControlFrame: terminateControlFrame)
            XCTAssertEqual(terminalCount, 2)

            let terminalFrames = try Self.readJSONLines(from: peerFD, expectedCount: 3)
            let terminalObjects = try terminalFrames.map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
            }
            XCTAssertEqual(terminalObjects[0]["id"] as? String, stringRequestID)
            XCTAssertEqual((terminalObjects[1]["id"] as? NSNumber)?.intValue, pingRequestID)
            for terminalFrame in terminalObjects.prefix(2) {
                let terminalError = try XCTUnwrap(terminalFrame["error"] as? [String: Any])
                XCTAssertEqual((terminalError["code"] as? NSNumber)?.intValue, -32000)
                let terminalData = try XCTUnwrap(terminalError["data"] as? [String: Any])
                XCTAssertEqual(terminalData["reason"] as? String, "tool_execution_watchdog")
                XCTAssertEqual(terminalData["tool_name"] as? String, MCPWindowToolName.prompt)
                XCTAssertEqual(terminalData["handler_phase"] as? String, "provider_execution")
                XCTAssertEqual(terminalData["invocation_id"] as? String, invocationID.uuidString)
            }
            XCTAssertEqual(terminalObjects[2]["method"] as? String, RepoPromptControlMethod.terminate)
            let terminateParams = try XCTUnwrap(terminalObjects[2]["params"] as? [String: Any])
            XCTAssertEqual(terminateParams["reason"] as? String, TerminationReason.toolExecutionWatchdog.rawValue)

            let deliveredSnapshot = await transport.responseDeliverySnapshot()
            XCTAssertEqual(deliveredSnapshot.pendingRequestCount, 0)
            try await transport.send(Data(
                "[{\"jsonrpc\":\"2.0\",\"id\":\"\(stringRequestID)\",\"result\":{\"content\":[]}},{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}},{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{}},{\"jsonrpc\":\"2.0\",\"id\":\(pingRequestID),\"result\":{}},{\"jsonrpc\":\"2.0\",\"id\":900,\"result\":{\"kept\":true}}]\n".utf8
            ))
            let lateResponseSnapshot = await transport.responseDeliverySnapshot()
            XCTAssertEqual(lateResponseSnapshot, deliveredSnapshot)
            let retainedFrame = try Self.readJSONLines(from: peerFD, expectedCount: 1)[0]
            let retainedBatch = try XCTUnwrap(
                JSONSerialization.jsonObject(with: retainedFrame) as? [[String: Any]]
            )
            XCTAssertEqual(retainedBatch.count, 2)
            XCTAssertEqual(retainedBatch[0]["method"] as? String, "notifications/progress")
            XCTAssertEqual((retainedBatch[1]["id"] as? NSNumber)?.intValue, 900)

            try await transport.send(Data(
                "{\"jsonrpc\":\"2.0\",\"id\":\"\(stringRequestID)\",\"result\":{\"content\":[]}}\n".utf8
            ))
            XCTAssertTrue(MCPResponseDeliveryTracer.debugEventSnapshot().contains {
                $0.phase == "watchdog_late_response_suppressed" && $0.id == .string(stringRequestID)
            })

            await transport.disconnect()
            MCPResponseDeliveryTracer.resetDebugEvents()
        }

        func testUnixSocketWatchdogSealsWhileOrdinaryResponseWriteIsBackpressured() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            var sendBufferBytes: Int32 = 1024
            guard Darwin.setsockopt(
                transportFD,
                SOL_SOCKET,
                SO_SNDBUF,
                &sendBufferBytes,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0 else {
                Darwin.close(transportFD)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
            }

            let accepted = MCPExecutionOneShotSignal<Void>()
            let ordinaryWriteWouldBlock = MCPExecutionOneShotSignal<Void>()
            let ordinaryWriterWasReleased = MCPExecutionOneShotSignal<Bool>()
            let watchdogDidSeal = MCPExecutionOneShotSignal<Void>()
            let releaseOrdinaryWriter = DispatchSemaphore(value: 0)
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: UUID(),
                connectionGeneration: 1,
                writeStallTimeout: 1,
                writePollIntervalMilliseconds: 1
            )
            await transport.debugSetBeforeInboundFrameOfferForTesting {
                accepted.signal(())
            }
            await transport.debugSetOrdinaryWriteWouldBlockForTesting {
                ordinaryWriteWouldBlock.signal(())
                let result = releaseOrdinaryWriter.wait(timeout: .now() + 10)
                ordinaryWriterWasReleased.signal(result == .success)
            }
            await transport.debugSetExecutionWatchdogDidSealForTesting {
                watchdogDidSeal.signal(())
            }
            try await transport.connect()

            var ordinaryResponseTask: Task<Void, Error>?
            var terminalTask: Task<Int, Never>?
            do {
                let requestFrame = Data(
                    "[{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"ping\",\"params\":{}},{\"jsonrpc\":\"2.0\",\"id\":\"77\",\"method\":\"ping\",\"params\":{}}]\n".utf8
                )
                let requestWriteCount = requestFrame.withUnsafeBytes { bytes in
                    Darwin.write(peerFD, bytes.baseAddress, bytes.count)
                }
                XCTAssertEqual(requestWriteCount, requestFrame.count)
                await accepted.wait()
                var inboundIterator = await transport.receive().makeAsyncIterator()
                _ = try await inboundIterator.next()

                let fillerByteCount = try Self.fillSocketSendBuffer(fd: transportFD)
                XCTAssertGreaterThan(fillerByteCount, 0)

                let activeOrdinaryResponseTask = Task {
                    try await transport.send(Data(
                        "{\"jsonrpc\":\"2.0\",\"id\":77,\"result\":{}}\n".utf8
                    ))
                }
                ordinaryResponseTask = activeOrdinaryResponseTask
                await ordinaryWriteWouldBlock.wait()

                let invocationID = UUID()
                let activeTerminalTask = Task {
                    await transport.sendExecutionWatchdogTerminalErrors(context: .init(
                        reason: "tool_execution_watchdog",
                        toolName: MCPWindowToolName.prompt,
                        handlerPhase: "provider_execution",
                        invocationID: invocationID
                    ))
                }
                terminalTask = activeTerminalTask
                await watchdogDidSeal.wait()

                try Self.drainBytes(count: fillerByteCount, from: peerFD)
                releaseOrdinaryWriter.signal()
                let ordinaryWriterReleased = await ordinaryWriterWasReleased.wait()
                XCTAssertTrue(ordinaryWriterReleased)
                try await activeOrdinaryResponseTask.value
                ordinaryResponseTask = nil
                let deliveredTerminalCount = await activeTerminalTask.value
                XCTAssertEqual(deliveredTerminalCount, 2)
                terminalTask = nil

                let terminalFrames = try Self.readJSONLines(from: peerFD, expectedCount: 2)
                let terminalObjects = try terminalFrames.map {
                    try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
                }
                XCTAssertEqual((terminalObjects[0]["id"] as? NSNumber)?.intValue, 77)
                XCTAssertEqual(terminalObjects[1]["id"] as? String, "77")
                for terminalObject in terminalObjects {
                    let terminalError = try XCTUnwrap(terminalObject["error"] as? [String: Any])
                    XCTAssertEqual((terminalError["code"] as? NSNumber)?.intValue, -32000)
                    let terminalData = try XCTUnwrap(terminalError["data"] as? [String: Any])
                    XCTAssertEqual(terminalData["reason"] as? String, "tool_execution_watchdog")
                    XCTAssertEqual(terminalData["tool_name"] as? String, MCPWindowToolName.prompt)
                    XCTAssertEqual(terminalData["handler_phase"] as? String, "provider_execution")
                    XCTAssertEqual(terminalData["invocation_id"] as? String, invocationID.uuidString)
                }
                let deliveredSnapshot = await transport.responseDeliverySnapshot()
                XCTAssertEqual(deliveredSnapshot.pendingRequestCount, 0)
                let closeSnapshot = await transport.closeSnapshot()
                XCTAssertNil(closeSnapshot)

                await transport.debugSetOrdinaryWriteWouldBlockForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
            } catch {
                releaseOrdinaryWriter.signal()
                ordinaryResponseTask?.cancel()
                if let ordinaryResponseTask { _ = try? await ordinaryResponseTask.value }
                terminalTask?.cancel()
                if let terminalTask { _ = await terminalTask.value }
                await transport.debugSetOrdinaryWriteWouldBlockForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
                throw error
            }
        }

        func testUnixSocketWatchdogPreemptsQueuedUnrelatedFrameUntilTerminalDeliveryCompletes() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            var sendBufferBytes: Int32 = 1024
            guard Darwin.setsockopt(
                transportFD,
                SOL_SOCKET,
                SO_SNDBUF,
                &sendBufferBytes,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0 else {
                Darwin.close(transportFD)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
            }

            let accepted = MCPExecutionOneShotSignal<Void>()
            let watchdogDidSeal = MCPExecutionOneShotSignal<Void>()
            let watchdogSealHookWasReleased = MCPExecutionOneShotSignal<Bool>()
            let unrelatedWriterEntered = MCPExecutionOneShotSignal<Void>()
            let unrelatedWriterWasReleased = MCPExecutionOneShotSignal<Bool>()
            let releaseWatchdogAfterSeal = DispatchSemaphore(value: 0)
            let releaseUnrelatedWriter = DispatchSemaphore(value: 0)
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: UUID(),
                connectionGeneration: 1,
                writeStallTimeout: 1,
                writePollIntervalMilliseconds: 1
            )
            await transport.debugSetBeforeInboundFrameOfferForTesting {
                accepted.signal(())
            }
            await transport.debugSetExecutionWatchdogDidSealForTesting {
                watchdogDidSeal.signal(())
                let result = releaseWatchdogAfterSeal.wait(timeout: .now() + 10)
                watchdogSealHookWasReleased.signal(result == .success)
            }
            await transport.debugSetBeforeOrdinaryWriteForTesting {
                unrelatedWriterEntered.signal(())
                let result = releaseUnrelatedWriter.wait(timeout: .now() + 10)
                unrelatedWriterWasReleased.signal(result == .success)
            }
            try await transport.connect()

            var unrelatedTask: Task<Void, Error>?
            var terminalTask: Task<Int, Never>?
            do {
                let requestFrame = Data(
                    "{\"jsonrpc\":\"2.0\",\"id\":83,\"method\":\"ping\",\"params\":{}}\n".utf8
                )
                let requestWriteCount = requestFrame.withUnsafeBytes { bytes in
                    Darwin.write(peerFD, bytes.baseAddress, bytes.count)
                }
                XCTAssertEqual(requestWriteCount, requestFrame.count)
                await accepted.wait()
                var inboundIterator = await transport.receive().makeAsyncIterator()
                _ = try await inboundIterator.next()

                let fillerByteCount = try Self.fillSocketSendBuffer(fd: transportFD)
                XCTAssertGreaterThan(fillerByteCount, 0)

                let terminateControlFrame = try XCTUnwrap(
                    RepoPromptControlNotification<RepoPromptTerminateParams>.terminate(
                        reason: .toolExecutionWatchdog,
                        message: MCPExecutionWatchdogTerminalContext.message
                    ).encodedJSONLine()
                )
                let invocationID = UUID()
                let activeTerminalTask = Task {
                    await transport.sendExecutionWatchdogTerminalErrors(context: .init(
                        reason: "tool_execution_watchdog",
                        toolName: MCPWindowToolName.prompt,
                        handlerPhase: "provider_execution",
                        invocationID: invocationID
                    ), trailingControlFrame: terminateControlFrame)
                }
                terminalTask = activeTerminalTask
                await watchdogDidSeal.wait()

                let activeUnrelatedTask = Task {
                    try await transport.send(Data(
                        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"queued\":true}}\n".utf8
                    ))
                }
                unrelatedTask = activeUnrelatedTask
                await unrelatedWriterEntered.wait()

                // The unrelated post-seal send owns the actor while the watchdog is
                // released to queue its terminal writer behind it.
                releaseWatchdogAfterSeal.signal()
                let watchdogHookReleased = await watchdogSealHookWasReleased.wait()
                XCTAssertTrue(watchdogHookReleased)
                try Self.drainBytes(count: fillerByteCount, from: peerFD)
                releaseUnrelatedWriter.signal()
                let unrelatedHookReleased = await unrelatedWriterWasReleased.wait()
                XCTAssertTrue(unrelatedHookReleased)

                try await activeUnrelatedTask.value
                unrelatedTask = nil
                let deliveredTerminalCount = await activeTerminalTask.value
                terminalTask = nil
                XCTAssertEqual(deliveredTerminalCount, 1)

                let terminalFrames = try Self.readJSONLines(from: peerFD, expectedCount: 2)
                let terminalErrorObject = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: terminalFrames[0]) as? [String: Any]
                )
                XCTAssertEqual((terminalErrorObject["id"] as? NSNumber)?.intValue, 83)
                let terminalError = try XCTUnwrap(terminalErrorObject["error"] as? [String: Any])
                XCTAssertEqual((terminalError["code"] as? NSNumber)?.intValue, -32000)
                let terminalData = try XCTUnwrap(terminalError["data"] as? [String: Any])
                XCTAssertEqual(terminalData["invocation_id"] as? String, invocationID.uuidString)

                let controlObject = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: terminalFrames[1]) as? [String: Any]
                )
                XCTAssertEqual(controlObject["method"] as? String, RepoPromptControlMethod.terminate)
                XCTAssertFalse(terminalFrames.contains { frame in
                    String(decoding: frame, as: UTF8.self).contains("notifications/progress")
                })
                let closeSnapshot = await transport.closeSnapshot()
                XCTAssertNil(closeSnapshot)

                await transport.debugSetBeforeOrdinaryWriteForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
            } catch {
                releaseWatchdogAfterSeal.signal()
                releaseUnrelatedWriter.signal()
                unrelatedTask?.cancel()
                if let unrelatedTask {
                    _ = try? await unrelatedTask.value
                }
                terminalTask?.cancel()
                if let terminalTask {
                    _ = await terminalTask.value
                }
                await transport.debugSetBeforeOrdinaryWriteForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
                throw error
            }
        }

        func testUnixSocketWatchdogFailsClosedAfterPartialOrdinaryFrameWithoutAppendingTerminalBytes() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            var sendBufferBytes: Int32 = 1024
            guard Darwin.setsockopt(
                transportFD,
                SOL_SOCKET,
                SO_SNDBUF,
                &sendBufferBytes,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0 else {
                Darwin.close(transportFD)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
            }

            let accepted = MCPExecutionOneShotSignal<Void>()
            let writeMadeProgress = MCPExecutionOneShotSignal<Int>()
            let partialWriterWasReleased = MCPExecutionOneShotSignal<Bool>()
            let watchdogDidSeal = MCPExecutionOneShotSignal<Void>()
            let releasePartialWriter = DispatchSemaphore(value: 0)
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: UUID(),
                connectionGeneration: 1,
                writeStallTimeout: 1,
                writePollIntervalMilliseconds: 1
            )
            await transport.debugSetBeforeInboundFrameOfferForTesting {
                accepted.signal(())
            }
            await transport.debugSetAfterWriteProgressForTesting { bytesWritten in
                writeMadeProgress.signal(bytesWritten)
                let result = releasePartialWriter.wait(timeout: .now() + 10)
                partialWriterWasReleased.signal(result == .success)
            }
            await transport.debugSetExecutionWatchdogDidSealForTesting {
                watchdogDidSeal.signal(())
            }
            try await transport.connect()

            var ordinaryTask: Task<Void, Error>?
            var terminalTask: Task<Int, Never>?
            do {
                let requestFrame = Data(
                    "{\"jsonrpc\":\"2.0\",\"id\":89,\"method\":\"ping\",\"params\":{}}\n".utf8
                )
                let requestWriteCount = requestFrame.withUnsafeBytes { bytes in
                    Darwin.write(peerFD, bytes.baseAddress, bytes.count)
                }
                XCTAssertEqual(requestWriteCount, requestFrame.count)
                await accepted.wait()
                var inboundIterator = await transport.receive().makeAsyncIterator()
                _ = try await inboundIterator.next()

                let padding = String(repeating: "x", count: 1024 * 1024)
                let ordinaryJSON = "{\"jsonrpc\":\"2.0\",\"id\":89,\"result\":{\"padding\":\"\(padding)\"}}\n"
                let ordinaryFrame = Data(ordinaryJSON.utf8)
                let activeOrdinaryTask = Task {
                    try await transport.send(ordinaryFrame)
                }
                ordinaryTask = activeOrdinaryTask
                let progressedByteCount = await writeMadeProgress.wait()
                XCTAssertGreaterThan(progressedByteCount, 0)
                guard progressedByteCount < ordinaryFrame.count else {
                    throw NSError(
                        domain: "MCPExportWatchdogIntegrationTests",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Expected a partial first write, wrote \(progressedByteCount)/\(ordinaryFrame.count) bytes."]
                    )
                }

                let terminateControlFrame = try XCTUnwrap(
                    RepoPromptControlNotification<RepoPromptTerminateParams>.terminate(
                        reason: .toolExecutionWatchdog,
                        message: MCPExecutionWatchdogTerminalContext.message
                    ).encodedJSONLine()
                )
                let activeTerminalTask = Task {
                    await transport.sendExecutionWatchdogTerminalErrors(context: .init(
                        reason: "tool_execution_watchdog",
                        toolName: MCPWindowToolName.prompt,
                        handlerPhase: "provider_execution",
                        invocationID: UUID()
                    ), trailingControlFrame: terminateControlFrame)
                }
                terminalTask = activeTerminalTask
                await watchdogDidSeal.wait()
                releasePartialWriter.signal()
                let partialWriterReleased = await partialWriterWasReleased.wait()
                XCTAssertTrue(partialWriterReleased)

                do {
                    try await activeOrdinaryTask.value
                    XCTFail("Expected sealing after partial progress to fail the transport closed")
                } catch {
                    XCTAssertTrue(String(describing: error).contains("partial socket frame"), String(describing: error))
                }
                ordinaryTask = nil
                let deliveredTerminalCount = await activeTerminalTask.value
                XCTAssertEqual(deliveredTerminalCount, 0)
                terminalTask = nil

                let transportCloseSnapshot = await transport.closeSnapshot()
                let closeSnapshot = try XCTUnwrap(transportCloseSnapshot)
                XCTAssertEqual(closeSnapshot.cause, .writeFailure)
                XCTAssertTrue(closeSnapshot.errorDescription?.contains("partial socket frame") == true)

                let wireBytes = try Self.readBytesUntilEOF(from: peerFD)
                XCTAssertEqual(wireBytes.count, progressedByteCount)
                XCTAssertEqual(wireBytes, Data(ordinaryFrame.prefix(progressedByteCount)))
                XCTAssertNil(wireBytes.range(of: Data("\"code\":-32000".utf8)))
                XCTAssertNil(wireBytes.range(of: Data(RepoPromptControlMethod.terminate.utf8)))

                await transport.debugSetAfterWriteProgressForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
            } catch {
                releasePartialWriter.signal()
                ordinaryTask?.cancel()
                if let ordinaryTask {
                    _ = try? await ordinaryTask.value
                }
                terminalTask?.cancel()
                if let terminalTask {
                    _ = await terminalTask.value
                }
                await transport.debugSetAfterWriteProgressForTesting(nil)
                await transport.debugSetExecutionWatchdogDidSealForTesting(nil)
                await transport.disconnect()
                throw error
            }
        }

        func testUnixSocketPublishesDistinctCorrelationIdentityBeforeImmediateDispatch() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            let rawConnectionID = UUID()
            let correlationConnectionID = "correlation-\(UUID().uuidString)"
            XCTAssertNotEqual(rawConnectionID.uuidString, correlationConnectionID)
            let beforeOffer = MCPExecutionOneShotSignal<Void>()
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: rawConnectionID,
                correlationConnectionID: correlationConnectionID,
                connectionGeneration: 1
            )
            await transport.debugSetBeforeInboundFrameOfferForTesting {
                beforeOffer.signal(())
            }
            try await transport.connect()
            let receiveTask = Task {
                var iterator = await transport.receive().makeAsyncIterator()
                return try await iterator.next()
            }
            let requestFrame = Data(
                "{\"jsonrpc\":\"2.0\",\"id\":79,\"method\":\"tools/call\",\"params\":{\"name\":\"prompt\",\"arguments\":{\"op\":\"get\"}}}\n".utf8
            )
            let written = requestFrame.withUnsafeBytes { bytes in
                Darwin.write(peerFD, bytes.baseAddress, bytes.count)
            }
            XCTAssertEqual(written, requestFrame.count)
            await beforeOffer.wait()

            let identity = try XCTUnwrap(
                MCPRequestTimelineRegistry.shared.claimToolRequest(
                    connectionID: rawConnectionID.uuidString,
                    originalToolName: MCPWindowToolName.prompt
                )
            )
            XCTAssertEqual(identity.connectionID, correlationConnectionID)
            XCTAssertNotEqual(identity.connectionID, rawConnectionID.uuidString)
            XCTAssertEqual(identity.jsonRPCRequestID, .number(79))
            _ = try await receiveTask.value
            await transport.disconnect()
        }

        func testUnixSocketResponseDeliveryDeadlineStopsProgressingWriteAtAbsoluteDeadline() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            var sendBufferBytes: Int32 = 1024
            guard Darwin.setsockopt(
                transportFD,
                SOL_SOCKET,
                SO_SNDBUF,
                &sendBufferBytes,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0 else {
                Darwin.close(transportFD)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
            }

            let connectionID = UUID()
            let clock = MCPResponseDeliveryManualClock()
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: connectionID,
                connectionGeneration: 1,
                writeStallTimeout: 60,
                writePollIntervalMilliseconds: 1
            )
            try await transport.connect()
            await transport.debugSetAfterWriteProgressForTesting { bytesWritten in
                clock.recordProgress(bytesWritten: bytesWritten, advancingTo: .seconds(10))
            }

            let requestFrame = Data(
                "{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"tools/call\",\"params\":{\"name\":\"prompt\",\"arguments\":{\"op\":\"export\"}}}\n".utf8
            )
            MCPExportResponseDeliveryDeadlineRegistry.shared.recordAcceptedClientFrame(
                requestFrame,
                connectionID: connectionID.uuidString,
                connectionGeneration: 1
            )
            let token = try XCTUnwrap(
                MCPExportResponseDeliveryDeadlineRegistry.shared.claimToolRequest(
                    connectionID: connectionID.uuidString,
                    connectionGeneration: 1,
                    requestID: .number(77)
                )
            )
            MCPExportResponseDeliveryDeadlineRegistry.shared.install(
                .init(instant: .seconds(10), now: { clock.value() }),
                for: token
            )
            let payload = String(repeating: "x", count: 8 * 1024 * 1024)
            let response = Data(
                "{\"jsonrpc\":\"2.0\",\"id\":77,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"\(payload)\"}]}}".utf8
            )

            do {
                try await transport.send(response)
                XCTFail("Expected the absolute response-delivery deadline to close the transport")
            } catch {
                XCTAssertTrue(String(describing: error).contains("absolute deadline"), String(describing: error))
            }
            XCTAssertGreaterThan(clock.progressBytes(), 0)
            let closeCause = await transport.closeSnapshot()?.cause
            XCTAssertEqual(closeCause, .writeFailure)
            await transport.disconnect()
        }

        func testUnixSocketResponseDeliveryDeadlineRejectsFinalChunkAtExactExpiry() async throws {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            let transportFD = descriptors[0]
            let peerFD = descriptors[1]
            defer { Darwin.close(peerFD) }

            let connectionID = UUID()
            let clock = MCPResponseDeliveryManualClock()
            let transport = try UnixSocketMCPTransport(
                connectedFD: transportFD,
                connectionID: connectionID,
                connectionGeneration: 1
            )
            try await transport.connect()

            let requestFrame = Data(
                "{\"jsonrpc\":\"2.0\",\"id\":78,\"method\":\"tools/call\",\"params\":{\"name\":\"prompt\",\"arguments\":{\"op\":\"export\"}}}\n".utf8
            )
            MCPExportResponseDeliveryDeadlineRegistry.shared.recordAcceptedClientFrame(
                requestFrame,
                connectionID: connectionID.uuidString,
                connectionGeneration: 1
            )
            let token = try XCTUnwrap(
                MCPExportResponseDeliveryDeadlineRegistry.shared.claimToolRequest(
                    connectionID: connectionID.uuidString,
                    connectionGeneration: 1,
                    requestID: .number(78)
                )
            )
            MCPExportResponseDeliveryDeadlineRegistry.shared.install(
                .init(instant: .seconds(10), now: { clock.value() }),
                for: token
            )
            let response = Data(
                "{\"jsonrpc\":\"2.0\",\"id\":78,\"result\":{\"content\":[]}}".utf8
            )
            let framedByteCount = response.count + 1
            await transport.debugSetAfterWriteProgressForTesting { bytesWritten in
                clock.recordProgress(bytesWritten: bytesWritten, advancingTo: .zero)
                if clock.progressBytes() == framedByteCount {
                    clock.advance(to: .seconds(10))
                }
            }

            do {
                try await transport.send(response)
                XCTFail("Expected exact-expiry final chunk to fail delivery")
            } catch {
                XCTAssertTrue(String(describing: error).contains("absolute deadline"), String(describing: error))
            }
            XCTAssertEqual(clock.progressBytes(), framedByteCount)
            let closeCause = await transport.closeSnapshot()?.cause
            XCTAssertEqual(closeCause, .writeFailure)
            await transport.disconnect()
        }

        func testSocketTransportRejectsMalformedToolArgumentsAndAnnotatesOmittedArguments() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let endpoint = try fixture.endpointA()
                let manager = fixture.networkManager
                let recorder = MCPExecutionTraceRecorder()
                MCPToolExecutionTracer.setTestSink { recorder.append($0) }

                do {
                    for toolName in ["prompt", "workspace_context"] {
                        for malformedArguments: Any in ["get", ["op", "get"]] {
                            let response = try await endpoint.client.request(
                                method: "tools/call",
                                params: [
                                    "name": toolName,
                                    "arguments": malformedArguments
                                ]
                            )
                            let data = try XCTUnwrap(response.rawJSON.data(using: .utf8))
                            let object = try XCTUnwrap(
                                JSONSerialization.jsonObject(with: data) as? [String: Any]
                            )
                            let error = try XCTUnwrap(object["error"] as? [String: Any])
                            XCTAssertEqual((error["code"] as? NSNumber)?.intValue, -32603, toolName)
                            XCTAssertNil(object["result"], toolName)
                        }
                        XCTAssertFalse(recorder.snapshot().contains {
                            $0.toolName == toolName && $0.phase == .started
                        }, toolName)

                        // Omitted arguments still need an injected transport identity so dispatch can
                        // correlate the SDK-decoded request with its originating socket frame.
                        let requestID = endpoint.client.nextRequestIDForTesting()
                        let identityClaim = MCPExecutionOneShotSignal<JSONRPCBridgeID>()
                        await manager.debugSetBeforeToolRequestIdentityClaimForTesting { connectionID, requestID in
                            guard connectionID == endpoint.connectionID else { return }
                            identityClaim.signal(requestID)
                        }
                        let response = try await endpoint.client.request(
                            method: "tools/call",
                            params: ["name": toolName]
                        )
                        let data = try XCTUnwrap(response.rawJSON.data(using: .utf8))
                        let object = try XCTUnwrap(
                            JSONSerialization.jsonObject(with: data) as? [String: Any]
                        )
                        XCTAssertNotNil(object["result"], toolName)
                        XCTAssertNil(object["error"], toolName)
                        let claimedRequestID = await identityClaim.wait()
                        XCTAssertEqual(
                            claimedRequestID,
                            .number(Int64(requestID)),
                            toolName
                        )
                        await manager.debugSetBeforeToolRequestIdentityClaimForTesting(nil)
                    }

                    MCPToolExecutionTracer.setTestSink(nil)
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    MCPToolExecutionTracer.setTestSink(nil)
                    await manager.debugSetBeforeToolRequestIdentityClaimForTesting(nil)
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testRelativePromptExportReportsResolvedMultiRootDestination() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease, domainRuntime: AppDomainRuntimeComposition.shared.runtime)
                let context = fixture.contextA
                let window = context.window
                let owner = fixture.rootURL.appendingPathComponent("ExportRoot", isDirectory: true)
                do {
                    let previousDisplay = window.promptManager.filePathDisplayOption
                    defer { window.promptManager.filePathDisplayOption = previousDisplay }
                    let endpoint = try fixture.endpointA()
                    try FileManager.default.createDirectory(at: owner.appendingPathComponent("reports"), withIntermediateDirectories: true)
                    try "*.ignored.md\n".write(to: owner.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
                    try "seed".write(to: owner.appendingPathComponent("reports/seed.txt"), atomically: true, encoding: .utf8)
                    let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == context.workspaceID })
                    window.workspaceManager.workspaces[index].repoPaths.append(owner.path)
                    window.workspaceManager.workspaces[index].composeTabs[0].promptText = Self.exportReadbackPrompt
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    let roots = await window.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace)
                    let root = try XCTUnwrap(roots.first { $0.standardizedFullPath == owner.standardizedFileURL.path })
                    XCTAssertEqual(roots.count, 2)
                    let loadedService = await window.workspaceFileContextStore.fileSystemServiceForTesting(rootID: root.id)
                    let service = try XCTUnwrap(loadedService)

                    for display in [FilePathDisplay.full, .relative] {
                        window.promptManager.filePathDisplayOption = display
                        for (toolName, isIgnored) in [(MCPWindowToolName.prompt, false), (MCPWindowToolName.workspaceContext, true)] {
                            let suffix = isIgnored ? ".ignored.md" : ".md"
                            let relativePath = "reports/\(display.rawValue)\(suffix)"
                            let target = owner.appendingPathComponent(relativePath)
                            let expected = display == .full ? target.standardizedFileURL.path : "\(root.name)/\(relativePath)"
                            try await Self.assertExportReadback(
                                endpoint, tool: toolName, input: relativePath, target: target, expectedPath: expected
                            )
                            let eligibility = await service.catalogRegularFileEligibility(relativePath: relativePath)
                            XCTAssertEqual(eligibility, isIgnored ? .ineligible(.ignored) : .eligible)
                        }
                    }
                } catch {
                    await fixture.cleanup()
                    throw error
                }
                await fixture.cleanup()
                try await fixture.assertCleanedUp()
            }
        }

        func testRelativePromptExportFallsBackWhenLiteralPathShadowsRootAlias() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease, domainRuntime: AppDomainRuntimeComposition.shared.runtime)
                let context = fixture.contextA
                let window = context.window
                let owner = fixture.rootURL.appendingPathComponent("App")
                let peer = context.rootURL
                do {
                    let previousDisplay = window.promptManager.filePathDisplayOption
                    defer { window.promptManager.filePathDisplayOption = previousDisplay }
                    let fm = FileManager.default
                    for directory in ["reports", "App/reports/dir_collision.md"] {
                        try fm.createDirectory(at: owner.appendingPathComponent(directory), withIntermediateDirectories: true)
                    }
                    try fm.createDirectory(at: peer.appendingPathComponent("App/App"), withIntermediateDirectories: true)
                    try "seed".write(to: owner.appendingPathComponent("reports/seed.txt"), atomically: true, encoding: .utf8)
                    try "seed".write(to: owner.appendingPathComponent("App/seed.txt"), atomically: true, encoding: .utf8)
                    try "/App/reports/export.md\n".write(to: owner.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
                    try "WRONG_SAME_ROOT".write(to: owner.appendingPathComponent("App/reports/export.md"), atomically: true, encoding: .utf8)
                    try fm.createSymbolicLink(atPath: owner.appendingPathComponent("App/reports/link.md").path, withDestinationPath: "missing")
                    try "WRONG_PEER_ROOT".write(to: peer.appendingPathComponent("App/App/out.md"), atomically: true, encoding: .utf8)

                    let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == context.workspaceID })
                    window.workspaceManager.workspaces[index].repoPaths.append(owner.path)
                    window.workspaceManager.workspaces[index].composeTabs[0].promptText = Self.exportReadbackPrompt
                    let endpoint = try fixture.endpointA()
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    window.promptManager.filePathDisplayOption = .relative
                    for (tool, input) in [
                        (MCPWindowToolName.prompt, "reports/export.md"),
                        (MCPWindowToolName.workspaceContext, "reports/dir_collision.md"),
                        (MCPWindowToolName.workspaceContext, "reports/link.md"),
                        (MCPWindowToolName.prompt, "App/out.md")
                    ] {
                        let target = owner.appendingPathComponent(input)
                        try await Self.assertExportReadback(
                            endpoint, tool: tool, input: input, target: target, expectedPath: target.standardizedFileURL.path
                        )
                    }
                } catch {
                    await fixture.cleanup()
                    throw error
                }
                await fixture.cleanup()
                try await fixture.assertCleanedUp()
            }
        }

        func testPromptExportWaitsForTheRootChosenByAnAliasAcrossNestedRoots() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease, domainRuntime: AppDomainRuntimeComposition.shared.runtime)
                let context = fixture.contextA
                let window = context.window
                let parent = fixture.rootURL.appendingPathComponent("ExportParent")
                let nested = parent.appendingPathComponent("Nested")
                let target = nested.appendingPathComponent("receipt.md")
                let ingress = MCPPromptExportPhaseProbe()
                do {
                    let previousDisplay = window.promptManager.filePathDisplayOption
                    defer { window.promptManager.filePathDisplayOption = previousDisplay }
                    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
                    let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == context.workspaceID })
                    window.workspaceManager.workspaces[index].repoPaths.append(contentsOf: [parent.path, nested.path])
                    window.workspaceManager.workspaces[index].composeTabs[0].promptText = Self.exportReadbackPrompt
                    let endpoint = try fixture.endpointA()
                    try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                    let store = window.workspaceFileContextStore
                    let roots = await store.rootRefs(scope: .visibleWorkspace)
                    let parentRoot = try XCTUnwrap(roots.first { $0.standardizedFullPath == parent.standardizedFileURL.path })
                    XCTAssertTrue(roots.contains { $0.standardizedFullPath == nested.standardizedFileURL.path })
                    let parentID = parentRoot.id
                    window.promptManager.filePathDisplayOption = .full
                    MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting { phase in
                        guard phase == .afterDurableWrite else { return }
                        await store.setAppliedIngressDidCaptureWatermarksHandler { watermarks in
                            XCTAssertEqual(Set(watermarks.keys), [parentID])
                            await ingress.recordEntry()
                        }
                    }
                    defer { MCPAppPhysicalCapabilityAdapters.setPromptExportPhaseHookForTesting(nil) }
                    let response = try await endpoint.callTool(
                        name: MCPWindowToolName.prompt,
                        arguments: ["op": "export", "path": "\(parentRoot.name)/Nested/receipt.md", "_rawJSON": true]
                    )
                    let exported = try XCTUnwrap(Self.toolResultObject(response)["export"] as? [String: Any], response.rawJSON)
                    XCTAssertEqual(exported["path"] as? String, target.standardizedFileURL.path)
                    let ingressCount = await ingress.entryCount()
                    XCTAssertEqual(ingressCount, 1)
                    XCTAssertTrue(try String(contentsOf: target, encoding: .utf8).contains(Self.exportReadbackPrompt))
                    await store.setAppliedIngressDidCaptureWatermarksHandler(nil)
                } catch {
                    await window.workspaceFileContextStore.setAppliedIngressDidCaptureWatermarksHandler(nil)
                    await fixture.cleanup()
                    throw error
                }
                await fixture.cleanup()
                try await fixture.assertCleanedUp()
            }
        }

        func testExportFailsClosedForStaleBoundRootAndDetachedCollidingRootViaPublicProviders() async throws {
            for toolName in [MCPWindowToolName.prompt, MCPWindowToolName.workspaceContext] {
                try await MCPSharedServerTestLease.shared.withLease { lease in
                    let fixture = try await PersistentMCPTestFixture.make(
                        lease: lease,
                        domainRuntime: AppDomainRuntimeComposition.shared.runtime
                    )
                    let endpoint = try fixture.endpointA()
                    let manager = fixture.networkManager
                    let window = fixture.contextA.window
                    let registry = try XCTUnwrap(window.workspaceRuntimeRegistry)
                    let holder = await registry.acquire(workspaceID: fixture.contextA.workspaceID, viewportID: .headless(UUID()))
                    let store = holder.runtime.fileContextStore
                    let collidingBaseName = fixture.contextA.rootURL.lastPathComponent
                    let collidingRootB = fixture.rootURL
                        .appendingPathComponent("visible-collision", isDirectory: true)
                        .appendingPathComponent(collidingBaseName, isDirectory: true)
                    let detachedExportURL = fixture.contextA.rootURL.appendingPathComponent("stale-detached-\(toolName).md")
                    let visibleExportURL = collidingRootB.appendingPathComponent("visible-export-\(toolName).md")
                    var retention: WorkspaceFileContextStore.RootRetention?
                    do {
                        try FileManager.default.createDirectory(at: collidingRootB, withIntermediateDirectories: true)
                        try "visible b\n".write(
                            to: collidingRootB.appendingPathComponent("VisibleB.txt"),
                            atomically: true,
                            encoding: .utf8
                        )
                        try await Self.prepareProtectedExportFixture(fixture, endpoint: endpoint)
                        let setResponse = try await endpoint.callTool(
                            name: MCPWindowToolName.prompt,
                            arguments: ["op": "set", "text": "RPCE_PUBLIC_EXPORT_\(toolName)"]
                        )
                        XCTAssertFalse(setResponse.rawJSON.contains("\"isError\":true"), setResponse.rawJSON)

                        XCTAssertTrue(window.workspaceFileContextStore === store)
                        let rootID = try await fixture.contextA.activePrimaryRootID()
                        retention = try await store.retainRoots(ids: [rootID])

                        let tabB = UUID()
                        var workspaceB = WorkspaceModel(
                            name: "Visible Colliding B",
                            repoPaths: [collidingRootB.path]
                        )
                        workspaceB.isEphemeral = true
                        workspaceB.composeTabs = [
                            ComposeTabState(id: tabB, name: "Visible Colliding B", promptText: "RPCE_VISIBLE_EXPORT_\(toolName)")
                        ]
                        workspaceB.activeComposeTabID = tabB
                        window.workspaceManager.workspaces.append(workspaceB)

                        let client = DomainWorkspaceAuthorityClient(
                            store: AppDomainRuntimeComposition.shared.runtime.workspaceStore,
                            windowID: window.windowID
                        )
                        _ = try await client.registerForRead(
                            workspaceB,
                            fileURL: collidingRootB.appendingPathComponent("fixture-b.repoprompt-workspace")
                        )
                        let switched = await window.workspaceManager.switchWorkspace(
                            to: workspaceB,
                            saveState: false,
                            reason: "detach-a-while-retained-export-test"
                        )
                        XCTAssertTrue(switched.didSwitch)
                        XCTAssertFalse(window.workspaceFileContextStore === store)
                        XCTAssertTrue(try XCTUnwrap(retention).rootLifetimesAreCurrent)
                        window.promptManager.loadComposeTabsFromWorkspace(workspaceB, syncPromptText: true)

                        // 1. Endpoint still explicitly bound to detached Workspace A (stale frozenFileToolAuthority)
                        // must fail closed without writing stripped content into detached retained root A.
                        let staleResponse = try await endpoint.callTool(
                            name: toolName,
                            arguments: [
                                "op": "export",
                                "path": detachedExportURL.path,
                                "operation_id": "stale-bound-\(toolName)-\(UUID().uuidString)",
                                "_rawJSON": true
                            ]
                        )
                        let stalePayload = try Self.toolResultObject(staleResponse)
                        XCTAssertEqual(stalePayload["is_error"] as? Bool, true, staleResponse.rawJSON)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: detachedExportURL.path))

                        // 2. Rebind to visible Workspace B (same root basename as retained-detached root A):
                        // export targeting detached A must still fail, while export targeting B succeeds
                        // with non-colliding display path.
                        let rebindResponse = try await endpoint.callTool(
                            name: "bind_context",
                            arguments: ["op": "bind", "context_id": tabB.uuidString]
                        )
                        let rebindText = try Self.toolResultText(rebindResponse)
                        XCTAssertFalse(rebindText.contains("Error:"), rebindText)
                        await window.mcpServer.routeResources.settleRoutingPublications()
                        window.promptManager.filePathDisplayOption = .relative

                        let detachedTargetResponse = try await endpoint.callTool(
                            name: toolName,
                            arguments: [
                                "op": "export",
                                "path": detachedExportURL.path,
                                "operation_id": "detached-target-\(toolName)-\(UUID().uuidString)",
                                "_rawJSON": true
                            ]
                        )
                        let detachedTargetPayload = try Self.toolResultObject(detachedTargetResponse)
                        XCTAssertEqual(detachedTargetPayload["is_error"] as? Bool, true, detachedTargetResponse.rawJSON)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: detachedExportURL.path))

                        let visibleTargetResponse = try await endpoint.callTool(
                            name: toolName,
                            arguments: [
                                "op": "export",
                                "path": visibleExportURL.path,
                                "operation_id": "visible-target-\(toolName)-\(UUID().uuidString)",
                                "_rawJSON": true
                            ]
                        )
                        let visibleTargetPayload = try Self.toolResultObject(visibleTargetResponse)
                        XCTAssertNotEqual(visibleTargetPayload["is_error"] as? Bool, true, visibleTargetResponse.rawJSON)
                        XCTAssertTrue(FileManager.default.fileExists(atPath: visibleExportURL.path))
                        let visibleWritten = try String(contentsOf: visibleExportURL, encoding: .utf8)
                        XCTAssertTrue(visibleWritten.contains("RPCE_VISIBLE_EXPORT_\(toolName)"), visibleWritten)
                        let visibleResultText = try Self.toolResultText(visibleTargetResponse)
                        XCTAssertTrue(visibleResultText.contains("visible-export-\(toolName).md"), visibleResultText)
                        XCTAssertFalse(visibleResultText.contains("\(collidingBaseName)/visible-export-\(toolName).md"), visibleResultText)

                        if let retention {
                            await store.releaseRootRetention(retention)
                        }
                        await registry.release(viewportID: holder.viewportID)
                        await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                        await fixture.cleanup()
                        try await fixture.assertCleanedUp()
                    } catch {
                        if let retention {
                            await store.releaseRootRetention(retention)
                        }
                        await registry.release(viewportID: holder.viewportID)
                        await manager.debugSetDomainPeerIdentityForTesting(connectionID: endpoint.connectionID, identity: nil)
                        await fixture.cleanup()
                        throw error
                    }
                }
            }
        }
    }
#endif
