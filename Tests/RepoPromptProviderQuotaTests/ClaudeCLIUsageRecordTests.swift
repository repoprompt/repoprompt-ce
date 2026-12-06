import Foundation
import RepoPromptProviderQuota
import XCTest

final class ClaudeCLIUsageRecordTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testExtractAndSnapshotNormalizeFiveHourAndSevenDayWindows() throws {
        let payload = Data(#"{"rate_limits":{"five_hour":{"used_percentage":12.5,"resets_at":1800003600},"seven_day":{"used_percentage":40}}}"#.utf8)
        let record = try XCTUnwrap(ClaudeCLIUsageRecord.extract(payload, now: now))
        XCTAssertTrue(record.isValid)
        XCTAssertEqual(record.windows["five_hour"]?.used, 12.5)
        XCTAssertEqual(record.windows["seven_day"]?.used, 40)

        let snapshot = record.snapshot(profileID: "/fixture/.claude")
        XCTAssertEqual(snapshot.source, .claudeCLIUsage)
        XCTAssertEqual(snapshot.coverage, .accountWideAggregateOnly)
        XCTAssertEqual(snapshot.accountKey.credentialProfileID, "/fixture/.claude")
        XCTAssertEqual(snapshot.buckets.count, 1)
        XCTAssertEqual(snapshot.buckets[0].windows.map(\.key.nativeRole), ["five_hour", "seven_day"])

        XCTAssertNil(ClaudeCLIUsageRecord.extract(Data(repeating: 32, count: 65537), now: now))
        XCTAssertNil(ClaudeCLIUsageRecord.extract(Data("not-json".utf8), now: now))
    }

    func testCredentialProfileResolvesDefaultAndConfigDirOverride() {
        let home = URL(fileURLWithPath: "/fixture/home", isDirectory: true)
        let defaultProfile = ClaudeUsageCredentialProfile.current(environment: [:], home: home)
        XCTAssertTrue(defaultProfile.isDefault)
        XCTAssertEqual(defaultProfile.id, "/fixture/home/.claude")

        let customProfile = ClaudeUsageCredentialProfile.current(
            environment: ["CLAUDE_CONFIG_DIR": " /fixture/custom-claude "],
            home: home
        )
        XCTAssertFalse(customProfile.isDefault)
        XCTAssertEqual(customProfile.id, "/fixture/custom-claude")
    }

    func testCachePersistsAndIsolatesByProfileID() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClaudeCLIUsageRecordTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let cache = ClaudeCLIUsageCache(root: tempRoot)
        let recent = Date().addingTimeInterval(-10)
        let record = try XCTUnwrap(
            ClaudeCLIUsageRecord.extract(Data(#"{"rate_limits":{"five_hour":{"used_percentage":25}}}"#.utf8), now: recent)
        )
        try cache.save(record, profileID: "profile-a")
        XCTAssertTrue(CLIUsagePrivateFiles.isPrivateDirectory(tempRoot))
        XCTAssertEqual(cache.load(profileID: "profile-a"), record)
        XCTAssertNil(cache.load(profileID: "profile-b"))

        cache.clear()
        XCTAssertNil(cache.load(profileID: "profile-a"))
    }
}
