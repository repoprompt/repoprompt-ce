import Foundation
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import XCTest

/// Auto-wake is live-session configuration: fresh sessions may default on, but every restoration
/// path must preserve the durable choice and legacy payloads must never opt a user in implicitly.
final class AgentSessionLinkAutoWakePersistenceTests: XCTestCase {
    @MainActor
    func testDurableRestorationOverridesFreshDefaultWithoutArmingWake() throws {
        let savedOff = AgentSession(
            id: UUID(),
            name: "Observer",
            savedAt: Date(),
            autoWakeOnOversightUpdates: false,
            routineWakeIntervalEnabled: false,
            routineWakeIntervalSeconds: 600,
            periodicIdleWakeEnabled: false,
            periodicIdleWakeIntervalSeconds: 7200
        )
        let decodedOff = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(savedOff))
        let viewModel = AgentModeViewModel(
            testWindowID: 1,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        let live = viewModel.session(for: UUID())
        XCTAssertTrue(live.oversight.autoWakeOnUpdates, "fresh sessions default on")
        XCTAssertTrue(live.oversight.routineWakeIntervalEnabled)
        XCTAssertEqual(live.oversight.routineWakeIntervalSeconds, 300)
        XCTAssertFalse(live.oversight.periodicIdleWakeEnabled)
        XCTAssertEqual(live.oversight.periodicIdleWakeIntervalSeconds, 1800)

        AgentSessionHydrationRuntime.restoreLinkState(from: decodedOff, to: live)

        XCTAssertFalse(live.oversight.autoWakeOnUpdates, "the durable saved choice wins")
        XCTAssertFalse(live.oversight.routineWakeIntervalEnabled)
        XCTAssertEqual(live.oversight.routineWakeIntervalSeconds, 600, "disabling retains the selected interval")
        XCTAssertFalse(live.oversight.periodicIdleWakeEnabled)
        XCTAssertEqual(live.oversight.periodicIdleWakeIntervalSeconds, 7200, "disabling retains the periodic interval")
        XCTAssertTrue(live.oversight.autoWakeTargetSessionIDs.isEmpty)
        XCTAssertNil(live.oversight.pendingAutoWake, "restoration must not reserve a provider turn")

        let selectedTargetID = UUID()
        let savedOn = AgentSession(
            id: UUID(),
            name: "Observer",
            savedAt: Date(),
            autoWakeOnOversightUpdates: true,
            agentSessionLinkAutoWakeTargetSessionIDs: [selectedTargetID],
            routineWakeIntervalEnabled: true,
            routineWakeIntervalSeconds: 900,
            periodicIdleWakeEnabled: true,
            periodicIdleWakeIntervalSeconds: 3600
        )
        let decodedOn = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(savedOn))
        AgentSessionHydrationRuntime.restoreLinkState(from: decodedOn, to: live)

        XCTAssertTrue(live.oversight.autoWakeOnUpdates)
        XCTAssertTrue(live.oversight.routineWakeIntervalEnabled)
        XCTAssertEqual(live.oversight.routineWakeIntervalSeconds, 900)
        XCTAssertTrue(live.oversight.periodicIdleWakeEnabled)
        XCTAssertEqual(live.oversight.periodicIdleWakeIntervalSeconds, 3600)
        XCTAssertEqual(live.oversight.autoWakeTargetSessionIDs, [selectedTargetID])
        XCTAssertNil(live.oversight.pendingAutoWake, "restoration must not reserve a provider turn")
    }
}
