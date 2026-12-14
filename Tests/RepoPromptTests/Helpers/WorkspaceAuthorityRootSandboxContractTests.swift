@testable import RepoPromptApp
import RepoPromptTestSandboxPreflight
import XCTest

#if DEBUG
    @MainActor
    final class WorkspaceAuthorityRootSandboxContractTests: XCTestCase {
        func testCanonicalCISandboxSatisfiesRootFixtureContract() async throws {
            guard rp_test_sandbox_preflight_passed(),
                  rp_test_is_isolated_defaults(Unmanaged.passUnretained(UserDefaults.standard).toOpaque())
            else {
                return XCTFail("The test host did not install isolated standard defaults")
            }
            try await WorkspaceAuthorityRootTestFixture.withFixture(rootNames: ["CanonicalRoot"]) { fixture in
                XCTAssertEqual(fixture.manager.activeWorkspaceID, fixture.workspace.id)
                let capture = try await fixture.capturePassive()
                XCTAssertEqual(capture.primaryRoots.map(\.standardizedFullPath), fixture.rootPaths)
                XCTAssertEqual(capture.canonical.document.metadata.repoPaths, fixture.rootPaths)
            }
        }
    }
#endif
