import Foundation
@testable import RepoPromptInstrumentation
import XCTest

final class WorktreeStartupPhaseEventContractTests: XCTestCase {
    func testServingRequiresObservation() {
        let flags = WorktreeStartupFeatureFlags(
            observeDiffSeededWorktreeStartup: false,
            serveDiffSeededWorktreeStartup: true
        )
        XCTAssertFalse(flags.observeDiffSeededWorktreeStartup)
        XCTAssertFalse(flags.serveDiffSeededWorktreeStartup)
    }
}
