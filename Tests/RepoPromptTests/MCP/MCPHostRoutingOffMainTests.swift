import Foundation
import os
@testable import RepoPromptApp
@testable import RepoPromptMCPServer
@testable import RepoPromptWorkspaceContext
import XCTest

final class MCPHostRoutingOffMainTests: XCTestCase {
    func testToolExecutionRuntimeExecutesBodyAndCleansUpOffMainActor() async throws {
        let runtime = MCPToolExecutionRuntime()
        let runID = UUID()
        let connectionID = UUID()
        let ownerToken = NSObject()
        let ownerID = ObjectIdentifier(ownerToken)
        let context = ToolInvocationContext(
            origin: .trustedLocal,
            invocationID: UUID(),
            requestID: nil,
            toolName: "read_file",
            metadata: MCPRequestMetadata(connectionID: connectionID, clientName: "off-main-test", windowID: 42),
            dispatchAuthorization: nil
        )
        let invocation = MCPAppToolInvocation(toolName: "read_file", windowID: 42, context: context)
        let bodyRanOnMainThread = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let activeCountDuringBody = OSAllocatedUnfairLock<Int?>(initialState: nil)

        let result: String = try await Task.detached(priority: .userInitiated) {
            try await runtime.execute(
                invocation,
                ownerIdentity: ownerID,
                indexedRunID: runID,
                owningRunID: runID,
                validateInvocation: { _, _, _ in true },
                presentation: nil
            ) {
                bodyRanOnMainThread.withLock { $0 = Thread.isMainThread }
                activeCountDuringBody.withLock { $0 = runtime.activeExecutionCount }
                return "ok"
            }
        }.value

        XCTAssertEqual(result, "ok")
        XCTAssertEqual(
            bodyRanOnMainThread.withLock { $0 },
            false,
            "MCPToolExecutionRuntime.execute must run provider bodies off @MainActor"
        )
        XCTAssertEqual(activeCountDuringBody.withLock { $0 }, 1)
        XCTAssertEqual(runtime.activeExecutionCount, 0)
        XCTAssertFalse(runtime.hasActiveToolExecutions(runID: runID))
        XCTAssertEqual(runtime.toolEndedCount(runID: runID), 1)
    }

    func testToolExecutionRuntimeAwaitIdleWaiterWakesAndCancelsOffMainActor() async throws {
        let runtime = MCPToolExecutionRuntime()
        let runID = UUID()
        let executionID = UUID()

        // Register from an off-main thread without touching MainActor.
        await Task.detached(priority: .userInitiated) {
            runtime.registerToolExecution(
                executionID: executionID,
                runID: runID,
                connectionID: nil,
                toolName: "file_search",
                cancel: {}
            )
        }.value
        XCTAssertTrue(runtime.hasActiveToolExecutions(runID: runID))

        // Cancellation unblocks promptly off-main.
        let cancelledWaitTask = Task.detached(priority: .userInitiated) {
            try await runtime.awaitNoActiveToolExecutions(runID: runID)
        }
        cancelledWaitTask.cancel()
        do {
            try await cancelledWaitTask.value
            XCTFail("Expected CancellationError when awaiting idle on a cancelled task")
        } catch is CancellationError {
            // Expected
        }

        // Draining the run wakes a parked off-main waiter.
        let waiterCompleted = OSAllocatedUnfairLock(initialState: false)
        let waitTask = Task.detached(priority: .userInitiated) {
            try await runtime.awaitNoActiveToolExecutions(runID: runID)
            waiterCompleted.withLock { $0 = true }
        }
        await Task.detached(priority: .userInitiated) {
            runtime.unregisterToolExecution(executionID: executionID)
        }.value
        try await waitTask.value
        XCTAssertTrue(waiterCompleted.withLock { $0 })
        XCTAssertEqual(runtime.toolEndedCount(runID: runID), 1)
    }

    @MainActor
    func testToolAvailabilityStoreLockBackedSnapshotTracksMutationsOffMainActor() async throws {
        let suiteName = "MCPHostRoutingOffMainTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = ToolAvailabilityStore(defaults: defaults)

        let initialEnabled = await Task.detached(priority: .userInitiated) {
            store.isEnabledSnapshot("read_file")
        }.value
        XCTAssertTrue(initialEnabled)

        await store.toggle("read_file", enabled: false)
        let afterDisable = await Task.detached(priority: .userInitiated) {
            (store.effectiveDisabledToolsSnapshot, store.isEnabledSnapshot("read_file"))
        }.value
        XCTAssertTrue(afterDisable.0.contains("read_file"))
        XCTAssertFalse(afterDisable.1)

        await store.toggle("read_file", enabled: true)
        let afterEnable = await Task.detached(priority: .userInitiated) {
            (store.effectiveDisabledToolsSnapshot, store.isEnabledSnapshot("read_file"))
        }.value
        XCTAssertFalse(afterEnable.0.contains("read_file"))
        XCTAssertTrue(afterEnable.1)
    }

    @MainActor
    func testWindowStatesManagerRoutingWindowSnapshotTracksOpenWindowsOffMainActor() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MCPHostRoutingOffMainTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: tempDir.appendingPathComponent("windowSessions.json")
        )

        let emptySnapshot = await Task.detached(priority: .userInitiated) {
            manager.routingSnapshotStore.snapshot
        }.value
        XCTAssertEqual(emptySnapshot, .empty)
        XCTAssertFalse(emptySnapshot.isMultiWindowModeEffectivelyActive)
        XCTAssertFalse(emptySnapshot.hasWindow(id: 1))

        let windowOne = WindowState(automaticProviderModelDiscoveryEnabled: false)
        let windowTwo = WindowState(automaticProviderModelDiscoveryEnabled: false)
        manager.registerWindowState(windowOne)
        defer { manager.unregisterWindowState(windowOne) }

        let singleSnapshot = await Task.detached(priority: .userInitiated) {
            manager.routingSnapshotStore.snapshot
        }.value
        XCTAssertEqual(singleSnapshot.windowCount, 1)
        XCTAssertFalse(singleSnapshot.isMultiWindowModeEffectivelyActive)
        XCTAssertTrue(singleSnapshot.hasWindow(id: windowOne.windowID))
        XCTAssertFalse(singleSnapshot.hasWindow(id: windowTwo.windowID))

        manager.registerWindowState(windowTwo)
        defer { manager.unregisterWindowState(windowTwo) }

        let multiSnapshot = await Task.detached(priority: .userInitiated) {
            manager.routingSnapshotStore.snapshot
        }.value
        XCTAssertEqual(multiSnapshot.windowCount, 2)
        XCTAssertTrue(multiSnapshot.isMultiWindowModeEffectivelyActive)
        XCTAssertTrue(multiSnapshot.hasWindow(id: windowOne.windowID))
        XCTAssertTrue(multiSnapshot.hasWindow(id: windowTwo.windowID))
    }

    func testCalculateMCPComponentBreakdownOffMainMatchesSyncAndFastPathsEmpty() async {
        let empty = await MCPTokenBreakdownOffMain.calculate(
            promptText: "",
            selectedInstructionsText: "",
            duplicateUserInstructionsAtTop: true
        )
        XCTAssertEqual(empty.prompt, 0)
        XCTAssertEqual(empty.duplicatePrompt, 0)
        XCTAssertEqual(empty.instructions, 0)

        let prompt = "Explain how MCP host routing avoids MainActor hops."
        let instructions = "Be concise and cite exact symbol names."
        let expected = TokenCalculationService.calculateComponentBreakdown(
            promptText: prompt,
            selectedInstructionsText: instructions,
            fileTreeText: "",
            gitDiffText: nil,
            metadataText: nil,
            duplicateUserInstructionsAtTop: true
        )
        let actual = await MCPTokenBreakdownOffMain.calculate(
            promptText: prompt,
            selectedInstructionsText: instructions,
            duplicateUserInstructionsAtTop: true
        )
        XCTAssertEqual(actual.prompt, expected.prompt)
        XCTAssertEqual(actual.duplicatePrompt, expected.duplicatePrompt)
        XCTAssertEqual(actual.instructions, expected.instructions)
        XCTAssertEqual(actual.fileTree, expected.fileTree)
        XCTAssertEqual(actual.gitDiff, expected.gitDiff)
        XCTAssertEqual(actual.metadata, expected.metadata)
    }
}
