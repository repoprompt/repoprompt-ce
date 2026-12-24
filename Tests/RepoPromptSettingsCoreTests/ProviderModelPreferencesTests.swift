import Foundation
import Observation
import os
@testable import RepoPromptSettingsCore
import XCTest

@MainActor
final class ProviderModelPreferencesTests: XCTestCase {
    func testProviderDefaultsReadThroughAndInvalidateOnlyTheChangedKey() throws {
        let suite = "ProviderModelPreferencesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = ProviderModelPreferences(defaults: defaults)
        XCTAssertTrue(preferences.includeDefaultOpenRouterModels)
        XCTAssertEqual(preferences.ollamaModel, "")

        let modelChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = preferences.ollamaModel
        } onChange: {
            modelChanges.withLock { $0 += 1 }
        }
        preferences.includeDefaultOpenRouterModels = false
        preferences.ollamaModel = ""
        XCTAssertEqual(modelChanges.withLock { $0 }, 0)
        preferences.ollamaModel = "qwen3:32b"
        XCTAssertEqual(modelChanges.withLock { $0 }, 1)
        XCTAssertEqual(defaults.string(forKey: "ollamaModel"), "qwen3:32b")
        XCTAssertEqual(defaults.object(forKey: "includeDefaultOpenRouterModels") as? Bool, false)

        defaults.removeObject(forKey: "includeDefaultOpenRouterModels")
        defaults.set("another", forKey: "ollamaModel")
        XCTAssertTrue(preferences.includeDefaultOpenRouterModels)
        XCTAssertEqual(preferences.ollamaModel, "another")
    }
}
