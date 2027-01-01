import Foundation
@testable import RepoPromptSettingsCore
import XCTest

/// The historical per-provider flags round-trip independently of the Overview switch.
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

        // Neither legacy flag needs to be populated to show provider usage.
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

/// The Overview switch controls automatic checks regardless of the old provider flags.
@MainActor
final class UsageLimitsDisplaySettingsTests: XCTestCase {
    private typealias AgentMode = GlobalScalarPreferences.AgentModeSettings

    func testUsageDefaultsOnAndHonorsSavedChoicesAcrossUpgrades() throws {
        let readyGrant = ClaudeCLIUsageGrant(credentialProfileID: "/profile", grantedAt: Date(timeIntervalSince1970: 0))
        let pendingGrant = ClaudeCLIUsageGrant(credentialProfileID: "/profile", grantedAt: Date(timeIntervalSince1970: 0), setupCompleted: false)
        let cases: [(AgentMode?, Bool)] = [
            (nil, true),
            (AgentMode(), true),
            (AgentMode(codexUsageQuotaEnabled: false, claudeUsageQuotaEnabled: false), true),
            (AgentMode(codexUsageQuotaEnabled: true), true),
            (AgentMode(claudeUsageQuotaEnabled: true), true),
            (AgentMode(antigravityUsageQuotaEnabled: true), true),
            (AgentMode(claudeCLIUsageGrant: readyGrant), true),
            (AgentMode(claudeCLIUsageGrant: pendingGrant), true),
            (AgentMode(claudeCLIUsageGrant: ClaudeCLIUsageGrant(credentialProfileID: "/other", grantedAt: Date(), consentVersion: 99)), true),
            (AgentMode(usageLimitsDisplayEnabled: true), true),
            (AgentMode(usageLimitsDisplayEnabled: false), false),
            (AgentMode(usageLimitsDisplayEnabled: false, usageLimitsConsentVersion: 2), false),
            (AgentMode(usageLimitsConsentVersion: 1), true),
            (AgentMode(codexUsageQuotaEnabled: true, usageLimitsDisplayEnabled: false, usageLimitsConsentVersion: 1), false),
            (AgentMode(usageLimitsDisplayEnabled: true, usageLimitsConsentVersion: 1), true)
        ]
        for (settings, expected) in cases {
            try withStore { store, file in
                try file.save(GlobalSettingsDocument(scalarPreferences: GlobalScalarPreferences(agentMode: settings)))
                XCTAssertTrue(store.reloadFromDisk())
                XCTAssertEqual(store.usageLimitsDisplayEnabled(), expected, String(describing: settings))
            }
        }
    }

    func testDefaultOnPersistsNoSwitchOrProviderGrant() throws {
        try withStore { store, fileStore in
            XCTAssertTrue(store.usageLimitsDisplayEnabled())
            XCTAssertNil(try fileStore.load().scalarPreferences?.agentMode?.usageLimitsDisplayEnabled)
            store.setClaudeUsageQuotaEnabled(true)
            XCTAssertTrue(store.usageLimitsDisplayEnabled())

            let persisted = try fileStore.load().scalarPreferences?.agentMode
            XCTAssertNil(persisted?.usageLimitsDisplayEnabled)
            XCTAssertNil(persisted?.usageLimitsConsentVersion)
            XCTAssertNil(store.claudeAccountUsageGrant(), "legacy passive opt-in never becomes account consent")
            XCTAssertFalse(store.codexUsageQuotaEnabled(), "the default leaves legacy flags untouched")
            XCTAssertFalse(store.antigravityBalancingRefreshEnabled())
            XCTAssertNil(persisted?.claudeBalancingRefreshGrant)
        }
    }

    func testFailedSaveKeepsDefaultAndRespectsAnInMemoryOptOut() throws {
        try withStore { _, file in
            let suite = "UsageWriteFailure.\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let failing = GlobalSettingsFileStore(fileURL: file.fileURL, atomicWriter: { _, _ in
                throw CocoaError(.fileWriteNoPermission)
            })
            let store = GlobalSettingsStore(defaults: defaults, fileStore: failing)
            XCTAssertNil(store.persistenceBlockReason)
            store.setCodexUsageQuotaEnabled(true)
            XCTAssertEqual(store.persistenceBlockReason, .saveFailed)
            XCTAssertTrue(store.usageLimitsDisplayEnabled())
            store.setUsageLimitsDisplayEnabled(false)
            XCTAssertFalse(store.usageLimitsDisplayEnabled())
            XCTAssertNil(try file.load().scalarPreferences?.agentMode?.usageLimitsDisplayEnabled)
        }
    }

    func testUnreadableSettingsCannotStartChecksFromProvisionalDefaults() throws {
        try withStore { _, file in
            let corrupt = Data("invalid settings".utf8)
            try corrupt.write(to: file.fileURL)
            let suite = "UsageRecovery.\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: file.fileURL))
            XCTAssertEqual(store.persistenceBlockReason, .corruptUnrecoverable)
            XCTAssertFalse(store.usageLimitsDisplayEnabled())
            XCTAssertEqual(try Data(contentsOf: file.fileURL), corrupt)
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

    func testLegacyUsageSettingsDecodeWithoutChangingProviderGrants() throws {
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
        XCTAssertNil(old.usageLimitsDisplayEnabled)
        XCTAssertNil(old.claudeBalancingRefreshGrant)
        XCTAssertEqual(old.antigravityBalancingRefreshEnabled, true)
    }

    func testUsageOptOutAndReenableSurviveRelaunch() throws {
        try withStore { _, file in
            let suite = "UsageUpgrade.\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let previous = AgentMode(codexUsageQuotaEnabled: true, claudeUsageQuotaEnabled: true)
            try file.save(GlobalSettingsDocument(scalarPreferences: GlobalScalarPreferences(agentMode: previous)))
            let upgraded = GlobalSettingsStore(defaults: defaults, fileStore: file)
            XCTAssertTrue(upgraded.usageLimitsDisplayEnabled())
            XCTAssertNil(try file.load().scalarPreferences?.agentMode?.usageLimitsDisplayEnabled)
            upgraded.setUsageLimitsDisplayEnabled(false)
            let disabled = GlobalSettingsStore(defaults: defaults, fileStore: file)
            XCTAssertFalse(disabled.usageLimitsDisplayEnabled())
            XCTAssertTrue(disabled.claudeUsageQuotaEnabled())
            XCTAssertTrue(disabled.codexUsageQuotaEnabled(), "legacy fields round-trip independently")
            disabled.setUsageLimitsDisplayEnabled(true)
            XCTAssertEqual(try file.load().scalarPreferences?.agentMode?.usageLimitsDisplayEnabled, true)
            let enabled = GlobalSettingsStore(defaults: defaults, fileStore: file)
            XCTAssertTrue(enabled.usageLimitsDisplayEnabled())
        }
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
            XCTAssertTrue(settings.usageLimitsDisplayEnabled())
            XCTAssertFalse(settings.claudeUsageQuotaEnabled())
            XCTAssertTrue(settings.claudeUsageDisplayConsented(profileID: profile))
            XCTAssertTrue(settings.claudeRunTelemetryRecordingEnabled(profileID: profile), "visible usage can use run events by default")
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
        XCTAssertNil(agentMode["usageLimitsConsentVersion"])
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
