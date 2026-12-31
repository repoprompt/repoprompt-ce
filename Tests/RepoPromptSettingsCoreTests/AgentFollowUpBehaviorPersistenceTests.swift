import Foundation
import RepoPromptSettingsCore
import XCTest

@MainActor
final class AgentFollowUpBehaviorPersistenceTests: XCTestCase {
    func testDefaultPersistsAcrossRelaunchAndFallsBackSafelyOnUnknownValues() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = GlobalSettingsFileStore(fileURL: root.appendingPathComponent("globalSettings.json"))
        try file.save(GlobalSettingsDocument())
        let suite = "AgentFollowUpBehaviorTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let original = GlobalSettingsStore(defaults: defaults, fileStore: file)
        XCTAssertEqual(original.agentFollowUpBehavior(), .steer)

        original.setAgentFollowUpBehavior(.queue)
        XCTAssertEqual(original.agentFollowUpBehavior(), .queue)
        XCTAssertEqual(try file.load().scalarPreferences?.agentMode?.agentFollowUpBehavior, "queue")

        let relaunched = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: file.fileURL))
        XCTAssertEqual(relaunched.agentFollowUpBehavior(), .queue)

        relaunched.setAgentFollowUpBehavior(.steer)
        XCTAssertEqual(try file.load().scalarPreferences?.agentMode?.agentFollowUpBehavior, "steer")

        var futureDoc = try file.load()
        futureDoc.scalarPreferences?.agentMode?.agentFollowUpBehavior = "future-mode"
        try file.save(futureDoc)
        let unknownValueStore = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: file.fileURL))
        XCTAssertEqual(unknownValueStore.agentFollowUpBehavior(), .steer)
        unknownValueStore.setClaudeWakeCompactionThresholdPercent(75)
        let saved = try XCTUnwrap(file.load().scalarPreferences?.agentMode)
        XCTAssertEqual(saved.claudeWakeCompactionThresholdPercent, 75)
        XCTAssertEqual(saved.agentFollowUpBehavior, "future-mode", "Editing a different preference must preserve future values")
    }
}
