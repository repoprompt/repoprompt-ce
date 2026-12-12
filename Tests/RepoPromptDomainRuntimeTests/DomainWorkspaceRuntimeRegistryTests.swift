import Foundation
@testable import RepoPromptDomainRuntime
import XCTest

final class DomainWorkspaceRuntimeRegistryTests: XCTestCase {
    func testAttachDetachRefCountingAndEventOrdering() async throws {
        let registry = DomainWorkspaceRuntimeRegistry()
        let workspaceID = UUID()
        let headlessID = UUID()
        let tab1 = UUID()
        let tab2 = UUID()

        let subscription = await registry.subscribe()
        XCTAssertTrue(subscription.snapshot.activeRuntimes.isEmpty)

        // First viewport activates the workspace runtime.
        let r1 = await registry.attach(
            viewportID: .window(1),
            workspaceID: workspaceID,
            contextID: tab1,
            rootPaths: ["/repo/a"]
        )
        XCTAssertTrue(r1.activatedWorkspace)
        XCTAssertFalse(r1.deactivatedPreviousWorkspace)
        XCTAssertNil(r1.previousWorkspaceID)
        let windowsAfterFirst = await registry.attachedWindowIDs(for: workspaceID)
        XCTAssertEqual(windowsAfterFirst, [1])

        // Second GUI window and headless MCP session share the active runtime without re-activating it.
        let r2 = await registry.attach(
            viewportID: .window(2),
            workspaceID: workspaceID,
            contextID: tab2,
            rootPaths: ["/repo/a", "/repo/b"]
        )
        XCTAssertFalse(r2.activatedWorkspace)
        XCTAssertEqual(r2.lifecycleGeneration, r1.lifecycleGeneration)

        let firstAttachment = await registry.attachment(for: .window(1))
        XCTAssertEqual(firstAttachment?.rootPaths, ["/repo/a", "/repo/b"])
        XCTAssertEqual(firstAttachment?.activeContextID, tab1)

        let r3 = await registry.attach(
            viewportID: .headless(headlessID),
            workspaceID: workspaceID,
            contextID: nil,
            rootPaths: []
        )
        XCTAssertEqual(r3.attachment.rootPaths, ["/repo/a", "/repo/b"])
        XCTAssertFalse(r3.activatedWorkspace)
        let windowsAfterThird = await registry.attachedWindowIDs(for: workspaceID)
        let viewportsAfterThird = await registry.attachedViewportIDs(for: workspaceID)
        XCTAssertEqual(windowsAfterThird, [1, 2])
        XCTAssertEqual(viewportsAfterThird.count, 3)

        // Detaching GUI windows keeps workspace active while headless viewport remains attached.
        let d1 = await registry.detach(viewportID: .window(1))
        XCTAssertEqual(d1?.deactivatedWorkspace, false)
        let activeAfterD1 = await registry.isWorkspaceActive(workspaceID)
        XCTAssertTrue(activeAfterD1)

        let d2 = await registry.detach(viewportID: .window(2))
        XCTAssertEqual(d2?.deactivatedWorkspace, false)
        let activeAfterD2 = await registry.isWorkspaceActive(workspaceID)
        XCTAssertTrue(activeAfterD2)

        // Detaching the final viewport deactivates the workspace runtime.
        let d3 = await registry.detach(viewportID: .headless(headlessID))
        XCTAssertEqual(d3?.deactivatedWorkspace, true)
        let activeAfterD3 = await registry.isWorkspaceActive(workspaceID)
        let activeIDs = await registry.activeWorkspaceIDs()
        XCTAssertFalse(activeAfterD3)
        XCTAssertTrue(activeIDs.isEmpty)

        // Verify subscriber received lifecycle events in sequence order.
        var iterator = subscription.events.makeAsyncIterator()
        var kinds: [DomainWorkspaceRuntimeEventKind] = []
        for _ in 0 ..< 9 {
            if let event = await iterator.next() {
                kinds.append(event.kind)
            }
        }
        XCTAssertEqual(kinds.first, .workspaceActivated(workspaceID: workspaceID, lifecycleGeneration: 1))
        XCTAssertEqual(kinds.last, .workspaceDeactivated(workspaceID: workspaceID, lifecycleGeneration: 1))
    }

    func testSwitchAtomicallyDetachesPreviousAndUpdatesContextAndRoots() async {
        let registry = DomainWorkspaceRuntimeRegistry()
        let workspaceA = UUID()
        let workspaceB = UUID()
        let tabA = UUID()
        let tabB = UUID()

        _ = await registry.attach(
            viewportID: .window(10),
            workspaceID: workspaceA,
            contextID: tabA,
            rootPaths: ["/repo/a"]
        )
        let activeBeforeSwitch = await registry.isWorkspaceActive(workspaceA)
        XCTAssertTrue(activeBeforeSwitch)

        let switched = await registry.attach(
            viewportID: .window(10),
            workspaceID: workspaceB,
            contextID: tabB,
            rootPaths: ["/repo/b1", "/repo/b2"]
        )
        XCTAssertEqual(switched.previousWorkspaceID, workspaceA)
        XCTAssertTrue(switched.deactivatedPreviousWorkspace)
        XCTAssertTrue(switched.activatedWorkspace)
        let isAActive = await registry.isWorkspaceActive(workspaceA)
        let isBActive = await registry.isWorkspaceActive(workspaceB)
        XCTAssertFalse(isAActive)
        XCTAssertTrue(isBActive)

        let nextTab = UUID()
        let updatedContext = await registry.updateContext(viewportID: .window(10), contextID: nextTab)
        XCTAssertTrue(updatedContext)
        let attachment = await registry.attachment(for: .window(10))
        XCTAssertEqual(attachment?.activeContextID, nextTab)

        let updatedRoots = await registry.updateRoots(workspaceID: workspaceB, rootPaths: ["/repo/b1", "/repo/b2", "/repo/b3"])
        XCTAssertTrue(updatedRoots)
        let state = await registry.runtimeState(for: workspaceB)
        XCTAssertEqual(state?.rootPaths, ["/repo/b1", "/repo/b2", "/repo/b3"])
    }

    func testMCPDomainRuntimeShutdownClearsWorkspaceRuntimeRegistry() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DomainWorkspaceRuntimeRegistryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let runtime = MCPDomainRuntime(
            configuration: DomainRuntimeConfiguration(
                mode: .app,
                profileIdentifier: "workspace-runtime-registry-tests",
                storageDirectory: root,
                workspaceStorageDirectory: root.appendingPathComponent("Workspaces", isDirectory: true),
                eventDirectory: root.appendingPathComponent("Events", isDirectory: true),
                temporaryDirectory: root.appendingPathComponent("Tmp", isDirectory: true),
                externalReloadInterval: nil
            )
        )
        try await runtime.start()

        let workspaceID = UUID()
        _ = await runtime.workspaceRuntimeRegistry.attach(
            viewportID: .window(1),
            workspaceID: workspaceID,
            contextID: nil,
            rootPaths: []
        )
        let activeBeforeShutdown = await runtime.workspaceRuntimeRegistry.isWorkspaceActive(workspaceID)
        XCTAssertTrue(activeBeforeShutdown)

        _ = await runtime.shutdown()
        let activeAfterShutdown = await runtime.workspaceRuntimeRegistry.isWorkspaceActive(workspaceID)
        let remainingIDs = await runtime.workspaceRuntimeRegistry.activeWorkspaceIDs()
        XCTAssertFalse(activeAfterShutdown)
        XCTAssertTrue(remainingIDs.isEmpty)
    }
}
