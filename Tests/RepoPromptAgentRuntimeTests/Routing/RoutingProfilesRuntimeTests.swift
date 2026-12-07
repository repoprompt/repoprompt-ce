import Foundation
@testable import RepoPromptAgentRuntime
import XCTest

final class RoutingProfilesRuntimeTests: XCTestCase {
    func testBundledRoutingProfilesDecodeAndResolveKnownFamilies() throws {
        let document = try RoutingProfileDocumentDecoder.decode(BundledRoutingProfiles.data)
        XCTAssertEqual(document.schemaVersion, 1)
        XCTAssertFalse(document.families.isEmpty)

        let resolver = RoutingModelProfileResolver.bundled
        XCTAssertEqual(resolver.profileVersion, document.profileVersion)
        XCTAssertEqual(resolver.evidenceVersion, document.evidenceVersion)
        XCTAssertEqual(resolver.rubricVersion, document.rubricVersion)

        let snapshot = RoutingModelProfileSnapshot.bundled
        XCTAssertFalse(snapshot.digest.isEmpty)
        XCTAssertEqual(snapshot.resolver.profileVersion, document.profileVersion)
    }
}
