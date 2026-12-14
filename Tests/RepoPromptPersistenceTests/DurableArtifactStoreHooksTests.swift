import Darwin
import Foundation
import RepoPromptPersistence
import XCTest

final class DurableArtifactStoreHooksTests: XCTestCase {
    func testRandomBytesHonorsInstallationSaltSizeAndRejectsNegativeCounts() throws {
        let randomBytes = DurableArtifactStoreHooks.live.randomBytes
        XCTAssertEqual(try randomBytes(32).count, 32)
        XCTAssertEqual(try randomBytes(0), Data())
        XCTAssertThrowsError(try randomBytes(-1)) { error in
            XCTAssertEqual(error as? DurableArtifactStoreError, .ioFailure(operation: "secure-random", code: EINVAL))
        }
    }
}
