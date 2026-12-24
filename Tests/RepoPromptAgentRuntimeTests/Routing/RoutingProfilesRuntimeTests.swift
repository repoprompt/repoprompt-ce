import Foundation
import RepoPromptAgentProviderContracts
@testable import RepoPromptAgentRuntime
import RepoPromptAIContracts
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

    func testBundledProfileDescribesOpus56SeparatelyFromTheOpusAlias() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-22T12:00:00Z"))
        func resolve(_ raw: String) -> ResolvedRoutingProfile {
            RoutingModelProfileResolver.bundled.resolve(
                .init(
                    provider: .claudeCode, baseModelRaw: raw, displayName: raw, isProviderDefault: false,
                    catalogOrder: 0, advertisedOptionRawValues: [raw], defaultEffortID: nil, efforts: []
                ),
                catalogRevision: "test",
                now: now
            )
        }

        let opus56 = resolve("claude-opus-5-6")
        XCTAssertEqual(opus56.match, .exact)
        XCTAssertEqual(opus56.familyID.value, "opus")
        XCTAssertEqual(opus56.utilityTier.value, "claude-opus")
        XCTAssertTrue(opus56.summary.value.contains("Claude Opus 5.6"))
        XCTAssertEqual(opus56.price.value?.contains("$4 input / $20 output"), true)
        XCTAssertEqual(opus56.price.freshness, .current)

        // The Opus 5.5 pin keeps resolving through the unchanged alias row.
        XCTAssertEqual(resolve("claude-opus-5-5").match, .exactAlias)
        XCTAssertEqual(resolve("claude-opus-5-5").summary, resolve("opus").summary)
    }

    func testAutoEffortAdmitsPinnedOpus56ButNotTheAlias() {
        XCTAssertEqual(
            AutoEffortModelPolicy.claudeEfforts(modelRaw: "claude-opus-5-6:high", advertised: [.max, .high, .low]),
            ["low", "high", "max"]
        )
        XCTAssertTrue(AutoEffortModelPolicy.claudeEfforts(modelRaw: "opus", advertised: [.low, .high]).isEmpty)
    }
}
