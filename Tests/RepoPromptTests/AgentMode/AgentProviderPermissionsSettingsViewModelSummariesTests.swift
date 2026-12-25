import Foundation
import RepoPromptAIContracts
@testable import RepoPromptApp
import XCTest

@MainActor
final class AgentProviderPermissionsSettingsViewModelSummariesTests: XCTestCase {
    private final class ReadRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var reads = 0
        private var mainThreadReads = 0

        func record() {
            lock.withLock {
                reads += 1
                if Thread.isMainThread {
                    mainThreadReads += 1
                }
            }
        }

        var counts: (reads: Int, mainThreadReads: Int) {
            lock.withLock { (reads, mainThreadReads) }
        }
    }

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "AgentProviderPermissionsSettingsViewModelSummariesTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testRefreshSummariesReadsSecureStoreOffMainThread() async {
        let recorder = ReadRecorder()
        let secureStrings = FakeSecurePlainStringStore()
        secureStrings.beforePlainRead = { _ in recorder.record() }
        let notificationCenter = NotificationCenter()
        let store = AgentPermissionSecureStore(
            secureStrings: secureStrings,
            notificationCenter: notificationCenter,
            now: { Date(timeIntervalSince1970: 1234) }
        )
        let viewModel = AgentProviderPermissionsSettingsViewModel(
            defaults: defaults,
            securePermissions: store,
            notificationCenter: notificationCenter
        )

        XCTAssertNil(viewModel.cachedSummaries)
        XCTAssertEqual(recorder.counts.reads, 0)

        await viewModel.refreshSummaries(availability: .none)

        XCTAssertEqual(viewModel.cachedSummaries?.map(\.providerID), AgentProviderBindingID.allCases)
        XCTAssertGreaterThan(recorder.counts.reads, 0)
        XCTAssertEqual(recorder.counts.mainThreadReads, 0)
    }
}
