@testable import RepoPromptApp
import XCTest

final class AgentSessionOversightLaunchPersistenceModeTests: XCTestCase {
    func testLaunchConfigurationMapsOversightPersistenceModes() {
        XCTAssertEqual(AppLaunchConfiguration.agentSessionOversightPersistenceMode(suppressesOversightPersistence: false, autoRestoreWorkspacesEnabled: true), .enabled)
        XCTAssertEqual(AppLaunchConfiguration.agentSessionOversightPersistenceMode(suppressesOversightPersistence: false, autoRestoreWorkspacesEnabled: false), .dormant)
        XCTAssertEqual(AppLaunchConfiguration.agentSessionOversightPersistenceMode(suppressesOversightPersistence: true, autoRestoreWorkspacesEnabled: true), .suppressed)
    }
}
