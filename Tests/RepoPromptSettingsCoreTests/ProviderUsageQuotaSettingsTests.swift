import Foundation
@testable import RepoPromptSettingsCore
import XCTest

/// Persistence contract for the opt-in Codex usage quota flag.
///
/// The flag is `Optional` so "never set" survives a round-trip and an older build can still
/// read the document. Production default is off: while unset or false, no quota client,
/// process, subscription, or polling exists.
@MainActor
final class CodexUsageQuotaSettingsTests: XCTestCase {
    func testDefaultsToOffWhenUnset() {
        let document = GlobalSettingsDocument(
            scalarPreferences: GlobalScalarPreferences(agentMode: GlobalScalarPreferences.AgentModeSettings())
        )
        XCTAssertNil(
            document.scalarPreferences?.agentMode?.codexUsageQuotaEnabled,
            "unset must stay unset rather than being written as false"
        )

        // The accessor's default is what production reads, and it is off.
        let settings = GlobalScalarPreferences.AgentModeSettings()
        XCTAssertEqual(settings.codexUsageQuotaEnabled ?? false, false)
        XCTAssertNil(settings.claudeUsageQuotaEnabled)
        XCTAssertFalse(settings.claudeUsageQuotaEnabled ?? false)
    }

    func testRoundTripsThroughDocumentEncoding() throws {
        for value in [true, false] {
            let agentMode = GlobalScalarPreferences.AgentModeSettings(codexUsageQuotaEnabled: value, claudeUsageQuotaEnabled: !value)
            let document = GlobalSettingsDocument(
                scalarPreferences: GlobalScalarPreferences(agentMode: agentMode)
            )
            let decoded = try JSONDecoder().decode(
                GlobalSettingsDocument.self,
                from: JSONEncoder().encode(document)
            )
            XCTAssertEqual(decoded.scalarPreferences?.agentMode?.codexUsageQuotaEnabled, value)
            XCTAssertEqual(decoded.scalarPreferences?.agentMode?.claudeUsageQuotaEnabled, !value)
        }
    }

    func testUnsetFlagIsNotEmittedIntoTheDocument() throws {
        let document = GlobalSettingsDocument(
            scalarPreferences: GlobalScalarPreferences(
                agentMode: GlobalScalarPreferences.AgentModeSettings(codexGoalSupportEnabled: true)
            )
        )
        let data = try JSONEncoder().encode(document)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let scalarPreferences = try XCTUnwrap(raw["scalarPreferences"] as? [String: Any])
        let agentMode = try XCTUnwrap(scalarPreferences["agentMode"] as? [String: Any])
        XCTAssertNil(agentMode["claudeUsageQuotaEnabled"])
        XCTAssertNil(
            agentMode["codexUsageQuotaEnabled"],
            "an untouched optional must not be materialized on write"
        )
    }

    func testSiblingAgentModeSettingsSurviveToggling() throws {
        let agentMode = GlobalScalarPreferences.AgentModeSettings(
            codexGoalSupportEnabled: true,
            codexUsageQuotaEnabled: true,
            agentSessionHandoffInstructions: "keep me"
        )
        let document = GlobalSettingsDocument(
            scalarPreferences: GlobalScalarPreferences(agentMode: agentMode)
        )
        let decoded = try JSONDecoder().decode(
            GlobalSettingsDocument.self,
            from: JSONEncoder().encode(document)
        )
        XCTAssertEqual(decoded.scalarPreferences?.agentMode?.codexUsageQuotaEnabled, true)
        XCTAssertEqual(decoded.scalarPreferences?.agentMode?.codexGoalSupportEnabled, true)
        XCTAssertEqual(decoded.scalarPreferences?.agentMode?.agentSessionHandoffInstructions, "keep me")
    }
}

/// Master presentation switch and Claude account-usage consent are independent of each other
/// and of the legacy per-provider flags, except for the one-way display migration.
@MainActor
final class UsageLimitsDisplaySettingsTests: XCTestCase {
    private typealias AgentMode = GlobalScalarPreferences.AgentModeSettings

    func testUnsetMasterFollowsAnyLegacyOptInAndOtherwiseStaysOff() {
        let readyGrant = ClaudeCLIUsageGrant(credentialProfileID: "/profile", grantedAt: Date(timeIntervalSince1970: 0))
        let pendingGrant = ClaudeCLIUsageGrant(credentialProfileID: "/profile", grantedAt: Date(timeIntervalSince1970: 0), setupCompleted: false)
        let cases: [(AgentMode?, Bool)] = [
            (nil, false),
            (AgentMode(), false),
            (AgentMode(codexUsageQuotaEnabled: false, claudeUsageQuotaEnabled: false), false),
            (AgentMode(codexUsageQuotaEnabled: true), true),
            (AgentMode(claudeUsageQuotaEnabled: true), true),
            (AgentMode(antigravityUsageQuotaEnabled: true), true),
            (AgentMode(claudeCLIUsageGrant: readyGrant), true),
            (AgentMode(claudeCLIUsageGrant: pendingGrant), false),
            // An explicit choice always wins over the legacy derivation.
            (AgentMode(codexUsageQuotaEnabled: true, usageLimitsDisplayEnabled: false), false),
            (AgentMode(antigravityUsageQuotaEnabled: true, usageLimitsDisplayEnabled: false), false),
            (AgentMode(usageLimitsDisplayEnabled: true), true)
        ]
        for (settings, expected) in cases {
            XCTAssertEqual(
                GlobalSettingsStore.resolvedUsageLimitsDisplayEnabled(settings),
                expected,
                String(describing: settings)
            )
        }
    }

    func testReadingDerivedMasterPersistsNothingAndAuthorizesNoSource() throws {
        try withStore { store, fileStore in
            store.setClaudeUsageQuotaEnabled(true)
            XCTAssertTrue(store.usageLimitsDisplayEnabled(), "legacy Claude opt-in keeps usage visible")

            let persisted = try fileStore.load().scalarPreferences?.agentMode
            XCTAssertNil(persisted?.usageLimitsDisplayEnabled, "the derived value is never written")
            XCTAssertNil(store.claudeAccountUsageGrant(), "legacy passive opt-in never becomes account consent")
            XCTAssertFalse(store.codexUsageQuotaEnabled(), "presentation never enables a source")
        }
    }

    func testExplicitMasterAndGrantRoundTripIndependently() throws {
        try withStore { store, fileStore in
            let grant = ClaudeAccountUsageGrant(
                credentialProfileID: "/Users/example/.claude",
                grantedAt: Date(timeIntervalSince1970: 1_800_000_000)
            )
            store.setUsageLimitsDisplayEnabled(false)
            store.setClaudeAccountUsageGrant(grant)

            let persisted = try fileStore.load().scalarPreferences?.agentMode
            XCTAssertEqual(persisted?.usageLimitsDisplayEnabled, false)
            XCTAssertEqual(persisted?.claudeAccountUsageGrant, grant)
            XCTAssertFalse(store.usageLimitsDisplayEnabled())
            XCTAssertEqual(store.claudeAccountUsageGrant(), grant, "hiding usage does not revoke consent")

            store.setClaudeAccountUsageGrant(nil)
            XCTAssertNil(try fileStore.load().scalarPreferences?.agentMode?.claudeAccountUsageGrant)
            XCTAssertFalse(store.usageLimitsDisplayEnabled(), "revoking consent does not change presentation")
        }
    }

    func testLegacyUsageSettingsDecodeAndMigrateIntoDisplaySwitch() throws {
        let old = try JSONDecoder().decode(AgentMode.self, from: Data(#"""
        {"antigravityUsageQuotaEnabled":true,"antigravityBalancingRefreshEnabled":true,
         "claudeCLIUsageGrant":{"credentialProfileID":"/profile","grantedAt":0,"consentVersion":1}}
        """#.utf8))
        XCTAssertEqual(old.antigravityUsageQuotaEnabled, true)
        XCTAssertNil(old.antigravityUsageAutomaticRefresh)
        let grant = try XCTUnwrap(old.claudeCLIUsageGrant)
        XCTAssertTrue(grant.isReady)
        XCTAssertTrue(grant.applies(toProfileID: "/profile"))
        XCTAssertNil(grant.automaticRefresh)
        XCTAssertTrue(
            GlobalSettingsStore.resolvedUsageLimitsDisplayEnabled(old),
            "existing users with legacy provider usage opt-ins keep usage limits enabled"
        )
    }

    func testCLIConsentIsVersionedAndLegacyConsentDoesNotPopulateIt() throws {
        let grant = ClaudeCLIUsageGrant(credentialProfileID: "/profile", grantedAt: Date())
        let decoded = try JSONDecoder().decode(ClaudeCLIUsageGrant.self, from: JSONEncoder().encode(grant))
        XCTAssertEqual(decoded, grant)
        XCTAssertTrue(decoded.applies(toProfileID: "/profile"))
        XCTAssertFalse(ClaudeCLIUsageGrant(credentialProfileID: "/profile", grantedAt: Date(), consentVersion: 99).applies(toProfileID: "/profile"))
        XCTAssertFalse(decoded.applies(toProfileID: "/different"))
        let legacy = Data(#"{"claudeAccountUsageGrant":{"credentialProfileID":"/profile","grantedAt":0}}"#.utf8)
        let settings = try JSONDecoder().decode(GlobalScalarPreferences.AgentModeSettings.self, from: legacy)
        XCTAssertNil(settings.claudeCLIUsageGrant)
    }

    func testRecordingFollowsDiagnosticsOrUsageDisplaySwitch() throws {
        let profile = "/Users/fixture/.claude"
        try withStore { settings, _ in
            XCTAssertFalse(settings.claudeRunTelemetryRecordingEnabled(profileID: profile), "usage off and diagnostics off: nothing recorded")

            settings.setUsageLimitsDisplayEnabled(true)
            XCTAssertFalse(settings.claudeUsageQuotaEnabled())
            XCTAssertTrue(settings.claudeUsageDisplayConsented(profileID: profile))
            XCTAssertTrue(settings.claudeRunTelemetryRecordingEnabled(profileID: profile), "Overview usage switch is sufficient consent")
            XCTAssertFalse(settings.claudeUsageDisplayConsented(profileID: ""), "empty profile is never consented")

            settings.setUsageLimitsDisplayEnabled(false)
            XCTAssertFalse(settings.claudeUsageDisplayConsented(profileID: profile), "display off")
            XCTAssertFalse(settings.claudeRunTelemetryRecordingEnabled(profileID: profile), "display off")

            settings.setClaudeUsageQuotaEnabled(true)
            XCTAssertTrue(settings.claudeRunTelemetryRecordingEnabled(profileID: profile), "diagnostics keeps its own meaning")
            XCTAssertFalse(settings.claudeUsageDisplayConsented(profileID: profile), "diagnostics alone is not display consent")
        }
    }

    func testGrantAppliesOnlyToItsOwnNonEmptyProfile() {
        let grant = ClaudeAccountUsageGrant(credentialProfileID: "/a/.claude", grantedAt: Date())
        XCTAssertTrue(grant.applies(toProfileID: "/a/.claude"))
        XCTAssertFalse(grant.applies(toProfileID: "/b/.claude"))
        XCTAssertFalse(ClaudeAccountUsageGrant(credentialProfileID: "", grantedAt: Date()).applies(toProfileID: ""))
    }

    func testGrantEncodesOnlyNonSecretFields() throws {
        let grant = ClaudeAccountUsageGrant(credentialProfileID: "/a/.claude", grantedAt: Date(timeIntervalSince1970: 0))
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(grant)) as? [String: Any])
        XCTAssertEqual(Set(raw.keys), ["credentialProfileID", "grantedAt"])
    }

    func testUnsetMasterAndGrantAreNotMaterializedOnWrite() throws {
        let document = GlobalSettingsDocument(
            scalarPreferences: GlobalScalarPreferences(agentMode: AgentMode(codexUsageQuotaEnabled: true))
        )
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(document)) as? [String: Any])
        let agentMode = try XCTUnwrap((raw["scalarPreferences"] as? [String: Any])?["agentMode"] as? [String: Any])
        XCTAssertNil(agentMode["usageLimitsDisplayEnabled"])
        XCTAssertNil(agentMode["claudeAccountUsageGrant"])
    }

    private func withStore(_ body: (GlobalSettingsStore, GlobalSettingsFileStore) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("UsageLimitsDisplaySettingsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "UsageLimitsDisplaySettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fileStore = GlobalSettingsFileStore(fileURL: root.appendingPathComponent("globalSettings.json"))
        try body(GlobalSettingsStore(defaults: defaults, fileStore: fileStore), fileStore)
    }
}
