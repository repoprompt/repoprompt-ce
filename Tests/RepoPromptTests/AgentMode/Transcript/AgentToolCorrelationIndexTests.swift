#if DEBUG
    import Foundation
    import MCP
    import XCTest
    @_spi(TestSupport) @testable import RepoPromptApp

    @MainActor
    final class AgentToolCorrelationIndexTests: XCTestCase {
        func testIncrementalMutationAndFullReplacementKeepCorrelationIndexesAligned() throws {
            let session = AgentModeViewModel.TabSession(tabID: UUID())
            let priorInvocationID = UUID()
            let activeInvocationID = UUID()
            let pendingArgs = #"{"path":"Sources/Active.swift"}"#
            let pendingSignature = AgentModeViewModel.TabSession.canonicalToolInvocationSignature(
                toolName: "read_file",
                argsJSON: pendingArgs
            )
            session.setItemsSilently([
                .user("prior", sequenceIndex: 0),
                .toolResult(
                    name: "read_file",
                    invocationID: priorInvocationID,
                    resultJSON: "prior",
                    isError: false,
                    sequenceIndex: 1
                ),
                .user("active", sequenceIndex: 2),
                .toolCall(
                    name: "read_file",
                    invocationID: activeInvocationID,
                    argsJSON: pendingArgs,
                    sequenceIndex: 3
                )
            ], reason: .persistedSessionHydration)

            XCTAssertTrue(session.indexedToolItemIndices(invocationID: priorInvocationID).isEmpty)
            XCTAssertEqual(session.indexedToolItemIndices(invocationID: activeInvocationID), [3])
            XCTAssertEqual(session.indexedToolItemIndices(signature: pendingSignature, pendingCallsOnly: true), [3])
            XCTAssertEqual(session.liveItemIDs, Set(session.items.map(\.id)))

            let activeItemID = session.items[3].id
            var completed = session.items[3]
            completed.kind = .toolResult
            completed.toolResultJSON = #"{"status":"success"}"#
            completed.text = completed.toolResultJSON ?? ""
            session.replaceItem(at: 3, with: completed)

            XCTAssertEqual(session.items[3].id, activeItemID)
            XCTAssertEqual(session.indexedToolItemIndices(invocationID: activeInvocationID), [3])
            XCTAssertTrue(session.indexedToolItemIndices(signature: pendingSignature, pendingCallsOnly: true).isEmpty)
            XCTAssertEqual(session.indexedToolItemIndices(signature: pendingSignature), [3])
            XCTAssertEqual(session.liveItemIDs, Set(session.items.map(\.id)))

            _ = try XCTUnwrap(session.removeItem(at: 3))
            XCTAssertTrue(session.indexedToolItemIndices(invocationID: activeInvocationID).isEmpty)
            XCTAssertFalse(session.liveItemIDs.contains(activeItemID))

            let replacementInvocationID = UUID()
            session.setItemsSilently([
                .user("replacement", sequenceIndex: 10),
                .toolCall(
                    name: "file_search",
                    invocationID: replacementInvocationID,
                    argsJSON: #"{"pattern":"needle"}"#,
                    sequenceIndex: 11
                )
            ], reason: .retentionCompaction)

            XCTAssertEqual(session.indexedToolItemIndices(invocationID: replacementInvocationID), [1])
            XCTAssertEqual(session.liveItemIDs, Set(session.items.map(\.id)))
            session.testAssertSourceItemDerivedStateIsConsistent()
        }

        func testActiveTurnPrefixRetentionPreservesToolCorrelationBoundary() {
            let session = AgentModeViewModel.TabSession(tabID: UUID())
            let firstActiveInvocationID = UUID()
            let secondActiveInvocationID = UUID()
            session.setItemsSilently([
                .user("historical", sequenceIndex: 0),
                .assistant("historical response", sequenceIndex: 1),
                .user("active", sequenceIndex: 2),
                .toolCall(
                    name: "read_file",
                    invocationID: firstActiveInvocationID,
                    argsJSON: #"{"path":"Sources/First.swift"}"#,
                    sequenceIndex: 3
                )
            ], reason: .testOverride)
            session.runState = .running
            session.appendItem(.user("steering", sequenceIndex: session.nextSequenceIndex))
            session.appendItem(.toolCall(
                name: "file_search",
                invocationID: secondActiveInvocationID,
                argsJSON: #"{"pattern":"needle"}"#,
                sequenceIndex: session.nextSequenceIndex
            ))

            session.setItemsSilently(Array(session.items.dropFirst(2)), reason: .retentionCompaction)

            XCTAssertEqual(session.indexedToolItemIndices(invocationID: firstActiveInvocationID), [1])
            XCTAssertEqual(session.indexedToolItemIndices(invocationID: secondActiveInvocationID), [3])
            let activeCalls = session.activeTurnToolItemIndices { $0.kind == .toolCall }
            XCTAssertEqual(activeCalls.indices, [1, 3])
            XCTAssertEqual(activeCalls.scannedItemCount, 3)
            session.testAssertSourceItemDerivedStateIsConsistent()
        }

        func testTrackerDeliversEachInvocationsArgumentsInMailboxOrder() async throws {
            let controller = AgentToolTrackingController()
            let manager = ServerNetworkManager.shared
            let run = UUID()
            let first = UUID()
            let second = UUID()
            let missing = UUID()
            var events: [(UUID, String?)] = []
            await controller.startTracking(runID: run, clientNameHint: nil, onCalled: { id, _, json in
                events.append((id, json))
            }, onCompleted: { id, _, json, _, _ in
                events.append((id, json))
            })
            let args: [String: Value] = ["path": .string("first")]
            await manager.fireToolCalledObservers(runID: run, invocationID: first, toolName: "read_file", args: args)
            await manager.fireToolCalledObservers(runID: run, invocationID: second, toolName: "read_file", args: ["path": .string("second")])
            await manager.fireToolCompletedObservers(
                runID: run, invocationID: second, toolName: "read_file", args: ["path": .string("changed")], resultJSON: "{}", isError: false
            )
            await manager.fireToolCompletedObservers(
                runID: run, invocationID: first, toolName: "read_file", args: args, resultJSON: "{}", isError: false
            )
            await manager.fireToolCalledObservers(runID: run, invocationID: missing, toolName: "read_file", args: args)
            await manager.fireToolCompletedObservers(
                runID: run, invocationID: missing, toolName: "read_file", args: nil, resultJSON: "{}", isError: true
            )
            await controller.waitForPendingEventDeliveries()
            await controller.stopTracking()

            XCTAssertEqual(events.map(\.0), [first, second, second, first, missing, missing])
            let paths = try events.map { event -> String? in
                guard let json = event.1 else { return nil }
                return try JSONDecoder().decode([String: String].self, from: Data(json.utf8))["path"]
            }
            XCTAssertEqual(paths, ["first", "second", "changed", "first", "first", nil])
        }

        func testClaudeCompletionWithoutCallRetainsArguments() throws {
            let handler = ClaudeAgentToolTrackingHandler()
            let session = AgentModeViewModel.TabSession(tabID: UUID())
            let id = UUID()
            let json = #"{"path":"Sources/Active.swift"}"#
            handler.handleTrackerToolResult(
                invocationID: id, toolName: "read_file", argsJSON: json, resultJSON: "{}", isError: false, session: session
            )
            let item = try XCTUnwrap(session.items.first)
            XCTAssertEqual(item.kind, .toolResult)
            XCTAssertEqual(item.toolInvocationID, id)
            XCTAssertEqual(item.toolArgsJSON, json)
        }

        func testRunningSteeringUserItemPreservesInFlightToolCorrelation() {
            let handler = ClaudeAgentToolTrackingHandler()
            let session = AgentModeViewModel.TabSession(tabID: UUID())
            let invocationID = UUID()
            session.setItemsSilently([
                .user("active", sequenceIndex: 0),
                .toolCall(
                    name: "read_file",
                    invocationID: invocationID,
                    argsJSON: #"{"path":"Sources/Active.swift"}"#,
                    sequenceIndex: 1
                )
            ], reason: .testOverride)
            session.runState = .running

            session.appendItem(.user("steering", sequenceIndex: session.nextSequenceIndex))

            XCTAssertEqual(session.indexedToolItemIndices(invocationID: invocationID), [1])

            handler.handleTrackerToolResult(
                invocationID: invocationID,
                toolName: "read_file",
                argsJSON: nil,
                resultJSON: #"{"content":"ok"}"#,
                isError: false,
                session: session
            )

            XCTAssertEqual(session.items.count, 3)
            XCTAssertEqual(session.items[1].kind, .toolResult)
            XCTAssertEqual(session.items[1].toolInvocationID, invocationID)
            XCTAssertEqual(session.items[2].kind, .user)
            session.testAssertSourceItemDerivedStateIsConsistent()
        }
    }
#endif
