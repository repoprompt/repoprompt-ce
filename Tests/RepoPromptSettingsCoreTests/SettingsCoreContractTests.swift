import Foundation
import Observation
import os
@testable import RepoPromptSettingsCore
import XCTest

@MainActor
final class SettingsCoreContractTests: XCTestCase {
    func testChatModesAndDocumentBytesRemainPinned() throws {
        let workspaceID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let document = GlobalSettingsDocument(
            updatedAt: Date(timeIntervalSince1970: 0),
            chatSettings: [workspaceID: ChatGlobalSettings(
                workspaceID: workspaceID,
                planActMode: .plan,
                manualPlanActMode: .edit
            )]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let expected = #"{"chatSettingsByWorkspaceID":{"00000000-0000-0000-0000-000000000001":{"codeMapUsage":"auto","fileTreeOption":"Auto","gitInclusion":"none","manualPlanActMode":"Edit","planActMode":"Plan","proFileEdits":false,"workspaceID":"00000000-0000-0000-0000-000000000001"}},"copySettingsByWorkspaceID":{},"globalDefaults":{},"schemaLineage":"repoprompt-ce.global-settings","schemaVersion":15,"updatedAt":"1970-01-01T00:00:00Z"}"#
        XCTAssertEqual(try encoder.encode(document), Data(expected.utf8))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(GlobalSettingsDocument.self, from: Data(expected.utf8))
        XCTAssertEqual(decoded.chatSettings[workspaceID], document.chatSettings[workspaceID])
        for (mode, literal) in [
            (SettingsPlanActMode.chat, #""Chat""#),
            (.plan, #""Plan""#),
            (.edit, #""Edit""#),
            (.review, #""Review""#)
        ] {
            XCTAssertEqual(try encoder.encode(mode), Data(literal.utf8))
            XCTAssertEqual(try decoder.decode(SettingsPlanActMode.self, from: Data(literal.utf8)), mode)
        }
    }

    func testOracleGuidanceAndAutoEffortServiceUseSeparateSchemaFences() throws {
        let document = GlobalSettingsDocument(scalarPreferences: GlobalScalarPreferences(
            modelSelection: .init(oracleReconciliationGuidance: "Keep guidance"),
            agentMode: .init(autoEffortBackendRawValue: "openai-decisions")
        ))
        XCTAssertEqual(GlobalSettingsDocument.oracleReconciliationGuidanceSchemaVersion, 11)
        XCTAssertEqual(GlobalSettingsDocument.autoEffortServiceSchemaVersion, 12)
        XCTAssertEqual(document.requiredSchemaVersion, 12)
        let decoded = try JSONDecoder().decode(GlobalSettingsDocument.self, from: JSONEncoder().encode(document))
        XCTAssertEqual(decoded.scalarPreferences?.modelSelection?.oracleReconciliationGuidance, "Keep guidance")
        XCTAssertEqual(decoded.scalarPreferences?.agentMode?.autoEffortBackendRawValue, "openai-decisions")
        XCTAssertEqual(
            GlobalSettingsFileStore.preservationBlockReason(
                schemaVersion: document.requiredSchemaVersion,
                schemaLineage: document.schemaLineage,
                supportedVersion: GlobalSettingsDocument.oracleReconciliationGuidanceSchemaVersion
            ),
            .unsupportedFutureSchema(onDiskVersion: 12, supportedVersion: 11)
        )
    }

    func testComputerUseOptInIsAdditiveAndRoundTripsBothValues() throws {
        let decoder = JSONDecoder()
        let oldSettings = try decoder.decode(GlobalScalarPreferences.AgentModeSettings.self, from: Data("{}".utf8))
        XCTAssertNil(oldSettings.codexComputerUseEnabled)
        for enabled in [false, true] {
            var preferences = GlobalScalarPreferences()
            preferences.agentMode = .init(codexComputerUseEnabled: enabled)
            let document = GlobalSettingsDocument(scalarPreferences: preferences)
            let bytes = try JSONEncoder().encode(document)
            let decoded = try decoder.decode(GlobalSettingsDocument.self, from: bytes)
            XCTAssertEqual(decoded.scalarPreferences?.agentMode?.codexComputerUseEnabled, enabled)
        }
    }

    func testIgnoreFacetPreservesEmptyOverrideAndReflectsDeferredWrites() throws {
        try withStore { store, fileStore in
            let reader: any GlobalIgnoreSettingsProviding = store
            let original = reader.globalIgnoreSettingsSnapshot()
            XCTAssertEqual(original.globalIgnoreDefaults, "")
            XCTAssertTrue(original.respectRepoIgnore)
            XCTAssertTrue(original.respectCursorignore)
            XCTAssertTrue(original.enableHierarchicalIgnores)

            store.setRespectCursorignore(false, commit: false)
            store.setEnableHierarchicalIgnores(false, commit: false)
            store.setGlobalIgnoreDefaults("**/fixture/", commit: false)
            let changed = reader.globalIgnoreSettingsSnapshot()
            XCTAssertEqual(changed.globalIgnoreDefaults, "**/fixture/")
            XCTAssertFalse(changed.respectCursorignore)
            XCTAssertFalse(changed.enableHierarchicalIgnores)
            XCTAssertEqual(original.globalIgnoreDefaults, "")
            XCTAssertEqual(fileStore.saveAttempts, 0)

            store.setGlobalIgnoreDefaults("")
            XCTAssertEqual(reader.globalIgnoreSettingsSnapshot().globalIgnoreDefaults, "")
            XCTAssertEqual(fileStore.document.scalarPreferences?.fileSystem?.globalIgnoreDefaults, "")
            XCTAssertEqual(fileStore.saveAttempts, 1)
        }
    }

    func testNotificationEventsRemainSynchronousAcrossDeferredAndFailedSaves() throws {
        try withStore { store, fileStore in
            var observed: [(GlobalSettingsEvent, Bool?, Int, GlobalSettingsPersistenceBlockReason?)] = []
            store.eventHandler = { event, source in
                observed.append((
                    event,
                    source.scalarPreferences.notifications?.enabled,
                    fileStore.saveAttempts,
                    source.persistenceBlockReason
                ))
            }
            store.updateNotificationSettings(commit: false) { $0.enabled = false }
            XCTAssertEqual(observed.count, 1)
            XCTAssertEqual(observed[0].0, .notificationPreferencesChanged)
            XCTAssertEqual(observed[0].1, false)
            XCTAssertEqual(observed[0].2, 0)

            store.updateNotificationSettings(commit: false) { $0.enabled = false }
            XCTAssertEqual(observed.count, 1)

            fileStore.failWrites = true
            store.updateNotificationSettings { $0.enabled = true }
            XCTAssertEqual(observed.count, 2)
            XCTAssertEqual(observed[1].0, .notificationPreferencesChanged)
            XCTAssertEqual(observed[1].1, true)
            XCTAssertEqual(observed[1].2, 1)
            XCTAssertEqual(observed[1].3, .saveFailed)
            XCTAssertNil(fileStore.document.scalarPreferences?.notifications)
        }
    }

    func testProcessEventAdapterAppliesToNonSharedStoresAndInstanceOverrideWins() throws {
        let previous = GlobalSettingsStore.applicationEventHandler
        defer { GlobalSettingsStore.applicationEventHandler = previous }
        var processEvents: [GlobalSettingsEvent] = []
        GlobalSettingsStore.applicationEventHandler = { event, _ in processEvents.append(event) }
        try withStore { store, _ in
            processEvents.removeAll()
            store.updateNotificationSettings(commit: false) { $0.enabled = false }
            XCTAssertEqual(processEvents, [.notificationPreferencesChanged])
            var instanceEvents: [GlobalSettingsEvent] = []
            store.eventHandler = { event, _ in instanceEvents.append(event) }
            store.updateNotificationSettings(commit: false) { $0.enabled = true }
            XCTAssertEqual(processEvents, [.notificationPreferencesChanged])
            XCTAssertEqual(instanceEvents, [.notificationPreferencesChanged])
        }
    }

    func testTimestampPreferenceStartsWithThePersistedValue() throws {
        try withStore { store, fileStore in
            var ui = GlobalScalarPreferences.UISettings()
            ui.showDatesInMessageTimestamps = true
            fileStore.document.scalarPreferences?.ui = ui
            let loaded = GlobalSettingsStore(defaults: store.defaults, fileStore: fileStore)
            XCTAssertTrue(loaded.showDatesInMessageTimestamps())
            XCTAssertEqual(fileStore.saveAttempts, 0)
        }
    }

    func testTimestampPreferenceTracksOnlyEffectiveChangesIncludingDiskReloads() throws {
        try withStore { store, fileStore in
            let changes = OSAllocatedUnfairLock(initialState: 0)
            @MainActor
            func observeDateSetting() {
                withObservationTracking {
                    _ = store.showDatesInMessageTimestamps()
                } onChange: {
                    changes.withLock { $0 += 1 }
                }
            }

            observeDateSetting()
            store.setShowTooltips(false, commit: false)
            store.setShowDatesInMessageTimestamps(false, commit: false)
            XCTAssertEqual(changes.withLock { $0 }, 0)
            store.setShowDatesInMessageTimestamps(true, commit: false)
            XCTAssertTrue(store.showDatesInMessageTimestamps())
            XCTAssertEqual(changes.withLock { $0 }, 1)

            observeDateSetting()
            store.setShowDatesInMessageTimestamps(true, commit: false)
            XCTAssertEqual(changes.withLock { $0 }, 1)
            XCTAssertTrue(store.reloadFromDisk())
            XCTAssertFalse(store.showDatesInMessageTimestamps())
            XCTAssertEqual(changes.withLock { $0 }, 2)
            XCTAssertEqual(fileStore.saveAttempts, 0)
        }
    }

    func testObservedScalarPreferencesStartWithPersistedValues() throws {
        try withStore { store, fileStore in
            var ui = GlobalScalarPreferences.UISettings()
            ui.fileMentionPickerStyle = "compact"
            fileStore.document.scalarPreferences?.ui = ui
            fileStore.document.scalarPreferences?.contextBuilder = .init(contextTokenBudget: 43210)
            fileStore.document.scalarPreferences?.agentMode = .init(
                autoWorkflowEnabled: true,
                automaticWakesPaused: true,
                claudeWakeCompactionThresholdPercent: 75
            )
            let loaded = GlobalSettingsStore(defaults: store.defaults, fileStore: fileStore)
            XCTAssertTrue(loaded.automaticWakesPaused())
            XCTAssertEqual(loaded.claudeWakeCompactionThresholdPercent(), 75)
            XCTAssertEqual(loaded.fileMentionPickerStyleRaw(), "compact")
            XCTAssertTrue(loaded.autoWorkflowEnabled())
            XCTAssertEqual(loaded.contextBuilderBehaviorSettings().contextTokenBudget, 43210)
            XCTAssertEqual(fileStore.saveAttempts, 0)
        }
    }

    func testObservedScalarPreferencesTrackTargetedFieldsWithoutCrossInvalidation() throws {
        try withStore { store, fileStore in
            /// Observation stops after the first change. Arm each preference separately before every edit.
            @MainActor
            func expectChanges(_ expected: Set<String>, line: UInt = #line, during edit: () -> Void) {
                let changed = OSAllocatedUnfairLock(initialState: Set<String>())
                withObservationTracking {
                    _ = store.automaticWakesPaused()
                } onChange: {
                    changed.withLock { _ = $0.insert("paused") }
                }
                withObservationTracking {
                    _ = store.claudeWakeCompactionThresholdPercent()
                } onChange: {
                    changed.withLock { _ = $0.insert("threshold") }
                }
                withObservationTracking {
                    _ = store.fileMentionPickerStyleRaw()
                } onChange: {
                    changed.withLock { _ = $0.insert("style") }
                }
                withObservationTracking {
                    _ = store.autoWorkflowEnabled()
                } onChange: {
                    changed.withLock { _ = $0.insert("workflow") }
                }
                withObservationTracking {
                    _ = store.contextBuilderBehaviorSettings()
                } onChange: {
                    changed.withLock { _ = $0.insert("builder") }
                }
                edit()
                XCTAssertEqual(changed.withLock { $0 }, expected, line: line)
            }

            expectChanges([]) {
                store.setShowTooltips(false, commit: false)
                store.setShowDatesInMessageTimestamps(true, commit: false)
                store.updateAgentModeScalar(commit: false) { $0.claudeWakeCompactionThresholdPercent = 65 }
            }
            XCTAssertEqual(store.claudeWakeCompactionThresholdPercent(), 80)
            expectChanges(["paused"]) { store.setAutomaticWakesPaused(true, commit: false) }
            XCTAssertTrue(store.automaticWakesPaused())
            expectChanges(["style"]) { store.updateUIScalar(commit: false) { $0.fileMentionPickerStyle = "compact" } }
            XCTAssertEqual(store.fileMentionPickerStyleRaw(), "compact")
            expectChanges(["workflow"]) { store.setAutoWorkflowEnabled(true, commit: false) }
            XCTAssertTrue(store.autoWorkflowEnabled())
            expectChanges(["threshold"]) {
                store.updateAgentModeScalar(commit: false) { $0.claudeWakeCompactionThresholdPercent = 75 }
            }
            XCTAssertEqual(store.claudeWakeCompactionThresholdPercent(), 75)
            expectChanges([]) {
                store.updateAgentModeScalar(commit: false) { $0.claudeWakeCompactionThresholdPercent = 75 }
                store.updateUIScalar(commit: false) { $0.fileMentionPickerStyle = "compact" }
            }

            let originalBudget = store.contextBuilderBehaviorSettings().contextTokenBudget
            var next = store.contextBuilderBehaviorSettings()
            next.contextTokenBudget += 1
            expectChanges(["builder"]) { store.setContextBuilderBehaviorSettings(next, commit: false) }
            XCTAssertEqual(store.contextBuilderBehaviorSettings().contextTokenBudget, next.contextTokenBudget)
            expectChanges([]) { store.setContextBuilderBehaviorSettings(next, commit: false) }

            expectChanges(["paused", "threshold", "style", "workflow", "builder"]) { XCTAssertTrue(store.reloadFromDisk()) }
            XCTAssertEqual(store.contextBuilderBehaviorSettings().contextTokenBudget, originalBudget)
            XCTAssertFalse(store.automaticWakesPaused())
            XCTAssertEqual(store.claudeWakeCompactionThresholdPercent(), 80)
            XCTAssertNil(store.fileMentionPickerStyleRaw())
            XCTAssertFalse(store.autoWorkflowEnabled())
            expectChanges([]) { _ = store.reloadFromDisk() }
            XCTAssertEqual(fileStore.saveAttempts, 0)
        }
    }

    func testDiskFontScaleReloadUsesHostNormalizationWithoutSaving() throws {
        try withStore { store, fileStore in
            var ui = GlobalScalarPreferences.UISettings()
            ui.fontScaleBodySize = 123
            fileStore.document.scalarPreferences?.ui = ui
            let reloaded = store.reloadFontScaleBodySizeFromDisk { rawValue in
                XCTAssertEqual(rawValue, 123)
                return 16
            }
            XCTAssertEqual(reloaded, 16)
            XCTAssertEqual(store.scalarPreferences.ui?.fontScaleBodySize, 16)
            XCTAssertEqual(fileStore.saveAttempts, 0)
            XCTAssertEqual(fileStore.document.scalarPreferences?.ui?.fontScaleBodySize, 123)
        }
    }

    func testObserveChangesEmitsPostMutationAndTracksExternalDefaultsObservation() throws {
        try withStore { store, _ in
            var observedTooltips: [Bool] = []
            let subscription = store.observeChanges { _ in
                observedTooltips.append(store.showTooltips())
            }
            store.setShowTooltips(false, commit: false)
            XCTAssertEqual(observedTooltips, [false])

            // No-op scalar write must not emit a redundant change notification.
            store.setShowTooltips(false, commit: false)
            XCTAssertEqual(observedTooltips, [false])

            let externalInvalidations = OSAllocatedUnfairLock(initialState: 0)
            withObservationTracking {
                store.trackExternalDefaultsAccess()
            } onChange: {
                externalInvalidations.withLock { $0 += 1 }
            }
            store.notifyExternalSettingDidChange()
            XCTAssertEqual(externalInvalidations.withLock { $0 }, 1)
            XCTAssertEqual(observedTooltips.count, 2)

            subscription.cancel()
            store.setShowTooltips(true, commit: false)
            XCTAssertEqual(observedTooltips.count, 2)
        }
    }

    func testTooltipToolbarAndCommandCenterTrackOnlyTheirOwnPreference() throws {
        try withStore { store, _ in
            let changes = OSAllocatedUnfairLock(initialState: [String]())
            func track(_ name: String, _ read: () -> Void) {
                withObservationTracking(read) {
                    changes.withLock { $0.append(name) }
                }
            }

            track("tooltip") { _ = store.showTooltips() }
            track("toolbar") { _ = store.shownOptionalToolbarButtons }
            track("center") { _ = store.experimentalCommandCenter() }

            store.setShowDatesInMessageTimestamps(true, commit: false)
            XCTAssertTrue(changes.withLock { $0.isEmpty })
            store.setShowTooltips(false, commit: false)
            XCTAssertEqual(changes.withLock { $0 }, ["tooltip"])
            XCTAssertFalse(store.showTooltips())
            store.setOptionalToolbarButton(.interview, shown: false)
            XCTAssertEqual(changes.withLock { $0 }, ["tooltip", "toolbar"])
            XCTAssertFalse(store.shownOptionalToolbarButtons.contains(.interview))
            store.setExperimentalCommandCenter(true, commit: false)
            XCTAssertEqual(changes.withLock { $0 }, ["tooltip", "toolbar", "center"])
            XCTAssertTrue(store.experimentalCommandCenter())
        }
    }

    func testTelemetryObservationFollowsTheDefaultsMirrorAcrossReloads() throws {
        try withStore { store, fileStore in
            let changes = OSAllocatedUnfairLock(initialState: 0)
            store.defaults.set(true, forKey: GlobalSettingsStore.telemetryEnabledDefaultsKey)
            for (index, enabled) in [false, true].enumerated() {
                withObservationTracking {
                    XCTAssertEqual(store.telemetryEnabled(), !enabled)
                } onChange: {
                    changes.withLock { $0 += 1 }
                }
                fileStore.document.scalarPreferences?.telemetry = .init(enabled: enabled)
                XCTAssertTrue(store.reloadFromDisk())
                XCTAssertEqual(store.telemetryEnabled(), enabled)
                XCTAssertEqual(changes.withLock { $0 }, index + 1)
            }
        }
    }

    func testTelemetryToggleNotifiesOnceEvenWhenOnlyTheMirrorChanges() throws {
        try withStore { store, _ in
            store.setTelemetryPreference(true, commit: false)
            store.defaults.set(false, forKey: GlobalSettingsStore.telemetryEnabledDefaultsKey)
            XCTAssertFalse(store.telemetryEnabled())
            var consent: [Bool] = []
            let token = store.observeChanges { _ in consent.append(store.telemetryEnabled()) }
            defer { token.cancel() }
            store.setTelemetryPreference(true, commit: false)
            store.setTelemetryPreference(true, commit: false)
            store.setTelemetryPreference(false, commit: false)
            XCTAssertEqual(consent, [true, false])
        }
    }

    func testObserversCanCancelAndSubscribeDuringDelivery() throws {
        try withStore { store, _ in
            var calls: [String] = []
            var next: SettingsSubscription?
            var cancelled: SettingsSubscription?
            let first = store.observeChanges { _ in
                calls.append("first")
                cancelled?.cancel()
                if next == nil {
                    next = store.observeChanges { _ in calls.append("new") }
                }
            }
            cancelled = store.observeChanges { _ in calls.append("cancelled") }
            store.setShowTooltips(false, commit: false)
            XCTAssertEqual(calls, ["first"])
            first.cancel()
            first.cancel()
            store.setShowTooltips(true, commit: false)
            XCTAssertEqual(calls, ["first", "new"])
            next = nil
            store.setShowTooltips(false, commit: false)
            XCTAssertEqual(calls, ["first", "new"])
        }
    }

    func testSettingsReloadDeliversOneCoherentChange() throws {
        try withStore { store, fileStore in
            var snapshots: [GlobalSettingsStore.CodeMapSettingsSnapshot] = []
            var runtimeSnapshots: [GlobalSettingsStore.CodeMapSettingsSnapshot] = []
            var scalarSnapshots: [GlobalSettingsStore.CodeMapSettingsSnapshot] = []
            let original = store.codeMapSettingsSnapshot()
            let subscription = store.observeChanges { _ in snapshots.append(store.codeMapSettingsSnapshot()) }
            let runtime = store.observeCodeMapSettingsChanges { runtimeSnapshots.append($0) }
            let scalar = store.observeCodeMapsGloballyDisabledChanges { _ in
                scalarSnapshots.append(store.codeMapSettingsSnapshot())
            }
            defer {
                subscription.cancel()
                runtime.cancel()
                scalar.cancel()
            }
            fileStore.document.globalDefaults.codeMapsGloballyDisabled = true
            fileStore.document.globalDefaults.nonGitCodeMapsEnabled = true
            XCTAssertTrue(store.reloadFromDisk())
            XCTAssertEqual(snapshots, [store.codeMapSettingsSnapshot()])
            XCTAssertTrue(snapshots.first?.codeMapsGloballyDisabled == true)
            XCTAssertTrue(snapshots.first?.nonGitCodeMapsEnabled == true)
            XCTAssertEqual(runtimeSnapshots, snapshots)
            XCTAssertEqual(scalarSnapshots, snapshots)
            let installed = store.codeMapSettingsSnapshot()
            XCTAssertEqual(installed.globalSettingRevision, original.globalSettingRevision + 1)
            XCTAssertEqual(installed.nonGitSettingRevision, original.nonGitSettingRevision + 1)

            XCTAssertTrue(store.reloadFromDisk())
            XCTAssertEqual(runtimeSnapshots, [installed])
            store.setNonGitCodeMapsEnabled(false, commit: false)
            let updated = store.codeMapSettingsSnapshot()
            XCTAssertFalse(updated.nonGitCodeMapsEnabled)
            XCTAssertEqual(updated.globalSettingRevision, installed.globalSettingRevision)
            XCTAssertEqual(updated.nonGitSettingRevision, installed.nonGitSettingRevision + 1)
            XCTAssertEqual(runtimeSnapshots, [installed, updated])
            XCTAssertEqual(scalarSnapshots, [installed])
        }
    }

    private func withStore(_ body: (GlobalSettingsStore, ContractFileStore) throws -> Void) throws {
        let suite = "SettingsCoreContractTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fileStore = ContractFileStore()
        let store = GlobalSettingsStore(defaults: defaults, fileStore: fileStore)
        XCTAssertEqual(fileStore.saveAttempts, 0)
        try body(store, fileStore)
    }
}

private final class ContractFileStore: GlobalSettingsFileStoring {
    let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("unused-settings-contract.json")
    var blockReason: GlobalSettingsPersistenceBlockReason?
    let hasPendingStartupMigration = false
    var saveAttempts = 0
    var failWrites = false
    private let documentLock = OSAllocatedUnfairLock(initialState: GlobalSettingsDocument(
        scalarPreferences: GlobalScalarPreferences(
            contextBuilder: .init(),
            fileSystem: .init(globalIgnoreDefaults: "")
        )
    ))
    var document: GlobalSettingsDocument {
        get { documentLock.withLock { $0 } }
        set { documentLock.withLock { $0 = newValue } }
    }

    func readSnapshot() throws -> GlobalSettingsDocument? {
        document
    }

    func load() throws -> GlobalSettingsDocument {
        document
    }

    func loadOrCreateDefault() -> GlobalSettingsDocument {
        document
    }

    func save(_ document: GlobalSettingsDocument) throws {
        saveAttempts += 1
        if failWrites {
            blockReason = .saveFailed
            throw CocoaError(.fileWriteUnknown)
        }
        self.document = document
    }

    func saveStartupMigrationPreservingUnknownFields(
        _ document: GlobalSettingsDocument,
        includeModelSelectionRepair _: Bool
    ) throws {
        try save(document)
    }

    func retryStartupMigrationPreservingUnknownFields(_ document: GlobalSettingsDocument) throws {
        try save(document)
    }

    func performUserInitiatedRecovery(replacementDocument _: GlobalSettingsDocument) -> Bool {
        false
    }

    func performUserInitiatedCompatibleImport() -> Bool {
        false
    }
}
