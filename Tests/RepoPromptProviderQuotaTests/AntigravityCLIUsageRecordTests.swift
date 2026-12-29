import Foundation
@testable import RepoPromptProviderQuota
import XCTest

final class AntigravityCLIUsageRecordTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func payload(_ groups: String, status: String = "SUCCESS", name: String = "usage") -> Data {
        Data("""
        {"status":"\(status)","response":"private","command":{"name":"\(name)","data":{"groups":[\(groups)]}}}
        """.utf8)
    }

    func testUsageRequiresAnEntryInTheSubcommandTable() {
        func advertised(_ text: String) -> Bool {
            AntigravityCLIUsageRecord.advertisesUsage(in: Data(text.utf8))
        }

        XCTAssertTrue(advertised("Usage of agy:\n\nAvailable subcommands:\n  acp     Start ACP\n  usage   Show account quota usage\n"))
        XCTAssertFalse(advertised("usage information is available in /usage"))
        XCTAssertFalse(advertised("  usage   Show account quota usage\nAvailable subcommands:\n  agent   List agents"))
        XCTAssertFalse(advertised("Available subcommands:\n  agent   List agents\n\nExamples:\n  usage   Show usage"))
        XCTAssertFalse(advertised("Available subcommands:\n  agent   List agents\n          usage  details"))
        XCTAssertFalse(advertised("Available subcommands:\n  usage-list   List usage"))
    }

    func testUnreadableGroupDoesNotHideValidSibling() throws {
        let unreadable = #"null,{"buckets":"not available"}"#
        let valid = #"{"buckets":[{"id":"3p-5h","window":"5h","remaining_fraction":0.25}]}"#
        let snapshot = try XCTUnwrap(AntigravityCLIUsageRecord.snapshot(from: payload("\(unreadable),\(valid)")))
        let windows = snapshot.buckets.flatMap(\.windows)
        XCTAssertEqual(windows.map(\.nativeRole), ["3p-5h"])
        XCTAssertEqual(windows.first?.percent?.rawValue, 25)
        XCTAssertNil(AntigravityCLIUsageRecord.snapshot(from: payload(unreadable)))
    }

    func testGroupsKeepIndependentWeeklyAndFiveHourWindows() throws {
        let data = payload("""
        {"name":"Gemini","buckets":[
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.25,"reset_time":"2027-02-01T12:30:00.125Z"},
            {"id":"gemini-5h","window":"5h","remaining_fraction":0,"reset_time":"2027-01-15T08:00:42Z"}
        ]},
        {"name":"Claude and GPT","buckets":[
            {"id":"3p-weekly","window":"weekly","remaining_fraction":0.75},
            {"id":"3p-5h","window":"5h","remaining_fraction":1,"disabled":true}
        ]},
        {"buckets":[
            {"id":"gemini-argon-wtu-weekly","window":"weekly","remaining_fraction":0.5},
            {"id":"unrecognized-weekly","window":"weekly","remaining_fraction":0.99}
        ]}
        """)
        let snapshot = try XCTUnwrap(AntigravityCLIUsageRecord.snapshot(from: data, at: now))
        XCTAssertEqual(snapshot.coverage, .reportedBucketsOnly)
        XCTAssertEqual(snapshot.source, .providerRead(.antigravity))
        XCTAssertNil(snapshot.accountKey.opaqueAccountID)
        XCTAssertEqual(snapshot.buckets.map(\.scope), [.unattributed, .unattributed, .unattributed])
        let gemini = try XCTUnwrap(snapshot.buckets.first)
        let fiveHours = try XCTUnwrap(gemini.window(role: "gemini-5h"))
        let weekly = try XCTUnwrap(gemini.window(role: "gemini-weekly"))
        XCTAssertEqual(fiveHours.windowDuration, 18000)
        XCTAssertEqual(fiveHours.percent?.rawValue, 0)
        XCTAssertNil(fiveHours.isReached, "a numeric zero is not an explicit exhaustion flag")
        XCTAssertEqual(fiveHours.resetsAt, now.addingTimeInterval(42))
        XCTAssertEqual(weekly.windowDuration, 604_800)
        XCTAssertEqual(weekly.percent?.rawValue, 25)
        XCTAssertEqual(weekly.percent?.sense, .remaining)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        XCTAssertEqual(weekly.resetsAt, formatter.date(from: "2027-02-01T12:30:00.125Z"))
        XCTAssertEqual(snapshot.buckets[1].windows.map(\.nativeRole), ["3p-weekly"])
        XCTAssertEqual(snapshot.buckets[2].windows.map(\.nativeRole), ["gemini-argon-wtu-weekly"])
        guard case let .loaded(sections, _, _) = ProviderQuotaPresenter.viewState(for: .loaded(snapshot), now: now) else {
            return XCTFail("Expected visible quota rows")
        }
        XCTAssertEqual(sections[0].rows.map(\.valueText), ["0% remaining", "25% remaining"])
    }

    func testSparseOrMalformedPayloadDoesNotInventPercentages() throws {
        let data = payload("""
        {"buckets":[
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":7,"reset_time":"2027-01-15T08:01:30Z"},
            "bad",
            {"id":"gemini-5h","window":"weekly","remaining_fraction":0.9},
            {"id":"3p-weekly","window":"weekly","remaining_amount":3},
            {"id":"3p-5h","window":"5h","remaining_fraction":1,"disabled":"bad"}
        ]}
        """)
        let snapshot = try XCTUnwrap(AntigravityCLIUsageRecord.snapshot(from: data, at: now))
        let windows = snapshot.buckets.flatMap(\.windows)
        XCTAssertEqual(windows.map(\.nativeRole), ["gemini-weekly"])
        XCTAssertNil(windows.first?.percent)
        XCTAssertEqual(windows.first?.resetsAt, now.addingTimeInterval(90))
    }

    func testRequiresSuccessfulUsageEnvelopeAndUnambiguousReadings() throws {
        let group = #"{"buckets":[{"id":"3p-5h","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}"#
        let snapshot = try XCTUnwrap(AntigravityCLIUsageRecord.snapshot(from: payload(group)))
        XCTAssertEqual(snapshot.buckets.first?.windows.first?.percent?.rawValue, 100)
        XCTAssertNil(snapshot.buckets.first?.windows.first?.resetsAt)
        XCTAssertNil(AntigravityCLIUsageRecord.snapshot(from: payload(group, status: "ERROR")))
        XCTAssertNil(AntigravityCLIUsageRecord.snapshot(from: payload(group, name: "models")))
        XCTAssertNil(AntigravityCLIUsageRecord.snapshot(from: payload("\(group),\(group)")))
        XCTAssertNil(AntigravityCLIUsageRecord.snapshot(from: payload(#"{"description":"Contact your administrator"}"#)))
        XCTAssertNil(AntigravityCLIUsageRecord.snapshot(from: payload(group) + Data(repeating: 32, count: 65536)))
    }

    func testUsageGroupMappingMatchesSnapshotBucketsAndPreservesBalanceSafety() throws {
        XCTAssertEqual(AntigravityUsageGroup(modelRaw: "gemini-4-neon-high"), .gemini)
        XCTAssertEqual(AntigravityUsageGroup(modelRaw: "  GEMINI-PRO-ORCHESTRATOR "), .gemini)
        XCTAssertEqual(AntigravityUsageGroup(modelRaw: "claude-opus-5-5-high"), .thirdParty)
        XCTAssertEqual(AntigravityUsageGroup(modelRaw: "gpt-oss-120b"), .thirdParty)
        XCTAssertNil(AntigravityUsageGroup(modelRaw: "gemini-4-argon-high"), "Argon stays neutral")
        XCTAssertNil(AntigravityUsageGroup(modelRaw: "gemini-argon-wtu"))
        XCTAssertNil(AntigravityUsageGroup(modelRaw: ""))
        XCTAssertNil(AntigravityUsageGroup(modelRaw: "   "))
        XCTAssertNil(AntigravityUsageGroup(modelRaw: "default"))
        XCTAssertNil(AntigravityUsageGroup(modelRaw: "unknown-model"))

        let data = payload("""
        {"buckets":[
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.824},
            {"id":"gemini-5h","window":"5h","remaining_fraction":0.99},
            {"id":"3p-weekly","window":"weekly","remaining_fraction":1.0},
            {"id":"3p-5h","window":"5h","remaining_fraction":1.0}
        ]}
        """)
        let snapshot = try XCTUnwrap(AntigravityCLIUsageRecord.snapshot(from: data, at: now))
        XCTAssertEqual(snapshot.buckets.map(\.bucketID), [
            AntigravityUsageGroup.gemini.bucketID,
            AntigravityUsageGroup.thirdParty.bucketID
        ])
        XCTAssertEqual(snapshot.buckets.map(\.scope), [.unattributed, .unattributed])
        XCTAssertFalse(
            ProviderUsageBalancePolicy.reading(snapshot, now: now).known,
            "Unattributed Antigravity CLI readings must stay invisible to usage-balancing policy"
        )
    }
}
