import Observation
import RepoPromptSettingsUI
import XCTest

@MainActor
final class SettingsModelOwnerTests: XCTestCase {
    private final class Model: Observable {}

    func testOnlyRetainedOwnerCreatesModelAndReleasesFactory() {
        var creations = 0
        weak var captured: Model?
        func newOwner() -> SettingsModelOwner<Model> {
            let input = Model()
            captured = input
            return SettingsModelOwner { [input] in
                withExtendedLifetime(input) { creations += 1 }
                return Model()
            }
        }

        let owner = newOwner()
        XCTAssertNotNil(captured)
        XCTAssertEqual(creations, 0)
        let model = owner.model
        XCTAssertNil(captured)
        _ = newOwner()
        XCTAssertTrue(owner.model === model)
        XCTAssertEqual(creations, 1)
    }
}
