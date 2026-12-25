import Foundation
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptCodexProvider
import RepoPromptSecureStorage
import XCTest

final class AgentPermissionSecureStoreTests: XCTestCase {
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    override func setUp() {
        super.setUp()
        encoder.outputFormatting = [.sortedKeys]
    }

    func testPlainDocumentReadUsesCanonicalPlainOnly() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.codex.storageKey
        secureStrings.plainValues[key] = try encode(
            SecureCodexPermissionDocument(
                approvalPolicyRaw: CodexAgentToolPreferences.ApprovalPolicy.never.persistedValue,
                sandboxModeRaw: CodexAgentToolPreferences.SandboxMode.dangerFullAccess.persistedValue,
                approvalReviewerRaw: CodexAgentToolPreferences.ApprovalReviewer.user.persistedValue,
                bashToolEnabled: true
            )
        )
        let store = makeStore(secureStrings: secureStrings)

        let permissions = store.codexPermissions()

        XCTAssertEqual(permissions.permissionLevel(), .fullAccess)
        XCTAssertEqual(permissions.bashToolEnabled, true)
        XCTAssertEqual(secureStrings.plainGetAccessModes, [.nonInteractive(reason: .permissionDecision)])
        XCTAssertTrue(secureStrings.savedPlainValues.isEmpty)
        XCTAssertNil(store.diagnostic(for: .codex))
    }

    func testMissingDevinDocumentCreatesAndSavesProviderDefault() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.devin.storageKey
        let store = makeStore(secureStrings: secureStrings)

        XCTAssertEqual(store.devinPermissions().permissionLevel(), .providerDefault)

        let saved = try decode(SecureDevinPermissionDocument.self, from: secureStrings.plainValues[key])
        XCTAssertEqual(saved.permissionLevel(), .providerDefault)
        XCTAssertNil(store.diagnostic(for: .devin))
    }

    func testMalformedDevinDocumentFailsClosedToNormal() {
        let secureStrings = FakeSecurePlainStringStore()
        secureStrings.plainValues[AgentPermissionSecureDomain.devin.storageKey] = "{"
        let store = makeStore(secureStrings: secureStrings)

        XCTAssertEqual(store.devinPermissions().permissionLevel(), .normal)
        XCTAssertEqual(store.diagnostic(for: .devin)?.kind, .decodeFailed)
    }

    func testMissingSubagentDocumentCreatesAndSavesSafeManagedPolicy() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.subagent.storageKey
        let store = makeStore(secureStrings: secureStrings)

        XCTAssertEqual(store.subagentPolicy(), .safeManaged)
        XCTAssertEqual(secureStrings.plainGetAccessModes, [.nonInteractive(reason: .permissionDecision)])
        XCTAssertEqual(secureStrings.plainSaveAccessModes, [.nonInteractive(reason: .permissionDecision)])

        let saved = try decode(SecureSubagentPermissionDocument.self, from: secureStrings.plainValues[key])
        XCTAssertEqual(saved.globalPolicy(), .safeManaged)
        XCTAssertNil(store.diagnostic(for: .subagent))
    }

    func testMissingSubagentPolicyFieldNormalizesToSafeManagedPolicy() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.subagent.storageKey
        secureStrings.plainValues[key] = try encode(
            SecureSubagentPermissionDocument(globalPolicyRaw: nil)
        )
        let store = makeStore(secureStrings: secureStrings)

        XCTAssertEqual(store.subagentPolicy(), .safeManaged)

        let saved = try decode(SecureSubagentPermissionDocument.self, from: secureStrings.plainValues[key])
        XCTAssertEqual(saved.globalPolicy(), .safeManaged)
        XCTAssertNil(store.diagnostic(for: .subagent))
    }

    func testMissingPlainDocumentCreatesAndSavesProductDefaults() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.codex.storageKey
        let store = makeStore(secureStrings: secureStrings)

        let permissions = store.codexPermissions()

        XCTAssertEqual(permissions.permissionLevel(), .autoReview)
        XCTAssertEqual(permissions.bashToolEnabled, true)
        XCTAssertEqual(secureStrings.plainGetAccessModes, [.nonInteractive(reason: .permissionDecision)])
        XCTAssertEqual(secureStrings.plainSaveAccessModes, [.nonInteractive(reason: .permissionDecision)])
        XCTAssertTrue(secureStrings.savedPlainValues.contains { $0.key == key })

        let saved = try decode(SecureCodexPermissionDocument.self, from: secureStrings.plainValues[key])
        XCTAssertEqual(saved.permissionLevel(), .autoReview)
        XCTAssertEqual(saved.bashToolEnabled, true)
        XCTAssertNil(store.diagnostic(for: .codex))
    }

    func testMissingCodexFieldsNormalizeToProductDefaults() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.codex.storageKey
        secureStrings.plainValues[key] = try encode(
            SecureCodexPermissionDocument(
                approvalReviewerRaw: nil,
                bashToolEnabled: nil
            )
        )
        let store = makeStore(secureStrings: secureStrings)

        let permissions = store.codexPermissions()

        XCTAssertEqual(permissions.permissionLevel(), .autoReview)
        XCTAssertEqual(permissions.bashToolEnabled, true)
        XCTAssertNil(store.diagnostic(for: .codex))

        let saved = try decode(SecureCodexPermissionDocument.self, from: secureStrings.plainValues[key])
        XCTAssertEqual(saved.permissionLevel(), .autoReview)
        XCTAssertEqual(saved.bashToolEnabled, true)
    }

    func testNoSecureStoreFallbackUsesProductDefaults() throws {
        let suiteName = "AgentPermissionSecureStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.removePersistentDomain(forName: suiteName)

        XCTAssertEqual(AgentModePermissionPreferences.subagentPermissionPolicy(defaults: defaults), .safeManaged)
        XCTAssertTrue(CodexAgentToolPreferences.bashToolEnabled(defaults: defaults))
        XCTAssertEqual(CodexAgentToolPreferences.permissionLevel(defaults: defaults), .autoReview)
    }

    @MainActor
    func testProductDefaultsFlowThroughTopLevelSettingsSnapshot() throws {
        let suiteName = "AgentPermissionSecureStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.removePersistentDomain(forName: suiteName)

        let secureStrings = FakeSecurePlainStringStore()
        let secureStore = makeStore(secureStrings: secureStrings)
        let snapshots = AgentProviderPreferenceSnapshotStore(
            defaults: defaults,
            securePermissions: secureStore,
            codexMCPServerEntries: { [] }
        )

        let binding = snapshots.topLevelSettingsControlsBinding(providerID: .codex)

        XCTAssertEqual(binding.permission.displayName, CodexAgentToolPreferences.PermissionLevel.autoReview.displayName)
        XCTAssertEqual(binding.runtimePermission.codexApprovalReviewer, .autoReview)
        XCTAssertEqual(binding.codexTools?.bashToolEnabled, true)
    }

    func testSuccessfulResetPersistsProductDefaultsAcrossRelaunch() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.codex.storageKey
        secureStrings.plainValues[key] = try encode(
            SecureCodexPermissionDocument(
                approvalPolicyRaw: CodexAgentToolPreferences.ApprovalPolicy.never.persistedValue,
                sandboxModeRaw: CodexAgentToolPreferences.SandboxMode.dangerFullAccess.persistedValue,
                approvalReviewerRaw: CodexAgentToolPreferences.ApprovalReviewer.user.persistedValue,
                bashToolEnabled: false
            )
        )
        let store = makeStore(secureStrings: secureStrings)

        XCTAssertTrue(store.resetAgentPermissionsToSafeDefaults().succeeded)
        XCTAssertEqual(store.subagentPolicy(), .safeManaged)
        XCTAssertEqual(store.codexPermissions().permissionLevel(), .autoReview)
        XCTAssertEqual(store.codexPermissions().bashToolEnabled, true)

        let saved = try decode(SecureCodexPermissionDocument.self, from: secureStrings.plainValues[key])
        XCTAssertEqual(saved.permissionLevel(), .autoReview)
        XCTAssertEqual(saved.bashToolEnabled, true)

        let restartedStore = makeStore(secureStrings: secureStrings)
        XCTAssertEqual(restartedStore.codexPermissions().permissionLevel(), .autoReview)
        XCTAssertEqual(restartedStore.codexPermissions().bashToolEnabled, true)
    }

    func testMissingPlainDocumentWriteFailureFailsClosed() {
        let secureStrings = FakeSecurePlainStringStore(saveError: KeychainService.KeychainError.invalidData)
        let store = makeStore(secureStrings: secureStrings)

        let permissions = store.codexPermissions()

        XCTAssertEqual(permissions.permissionLevel(), .defaultPermission)
        XCTAssertEqual(permissions.bashToolEnabled, false)
        XCTAssertEqual(store.diagnostic(for: .codex)?.kind, .keychainWriteFailed)
    }

    func testMalformedSubagentPlainDocumentFailsClosed() {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.subagent.storageKey
        secureStrings.plainValues[key] = "{not-json"
        let store = makeStore(secureStrings: secureStrings)

        XCTAssertEqual(store.subagentPolicy(), .safeManaged)
        XCTAssertTrue(secureStrings.savedPlainValues.isEmpty)
        XCTAssertEqual(store.diagnostic(for: .subagent)?.kind, .decodeFailed)
    }

    func testSubagentReadFailureFailsClosed() {
        let secureStrings = FakeSecurePlainStringStore(plainGetError: KeychainService.KeychainError.interactionNotAllowed)
        let store = makeStore(secureStrings: secureStrings)

        XCTAssertEqual(store.subagentPolicy(), .safeManaged)
        XCTAssertEqual(store.diagnostic(for: .subagent)?.kind, .keychainInteractionNotAllowed)
    }

    func testMalformedCodexPlainDocumentFailsClosed() {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.codex.storageKey
        secureStrings.plainValues[key] = "{not-json"
        let store = makeStore(secureStrings: secureStrings)

        let permissions = store.codexPermissions()

        XCTAssertEqual(permissions.permissionLevel(), .defaultPermission)
        XCTAssertEqual(permissions.bashToolEnabled, false)
        XCTAssertTrue(secureStrings.savedPlainValues.isEmpty)
        XCTAssertEqual(store.diagnostic(for: .codex)?.kind, .decodeFailed)
    }

    func testMalformedPlainDocumentFailsClosed() {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.claude.storageKey
        secureStrings.plainValues[key] = "{not-json"
        let store = makeStore(secureStrings: secureStrings)

        let permissions = store.claudePermissions()

        XCTAssertEqual(permissions.permissionLevel(), .requireApproval)
        XCTAssertEqual(permissions.bashToolEnabled, false)
        XCTAssertEqual(permissions.mcpStrictModeEnabled, true)
        XCTAssertTrue(secureStrings.savedPlainValues.isEmpty)
        XCTAssertEqual(store.diagnostic(for: .claude)?.kind, .decodeFailed)
    }

    func testUnsupportedFuturePlainSchemaFailsClosed() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.codex.storageKey
        secureStrings.plainValues[key] = try encode(
            SecureCodexPermissionDocument(
                schemaVersion: SecureCodexPermissionDocument.currentSchemaVersion + 1,
                approvalPolicyRaw: CodexAgentToolPreferences.ApprovalPolicy.never.persistedValue,
                sandboxModeRaw: CodexAgentToolPreferences.SandboxMode.dangerFullAccess.persistedValue,
                bashToolEnabled: true
            )
        )
        let store = makeStore(secureStrings: secureStrings)

        let permissions = store.codexPermissions()

        XCTAssertEqual(permissions.permissionLevel(), .defaultPermission)
        XCTAssertEqual(permissions.bashToolEnabled, false)
        XCTAssertEqual(store.diagnostic(for: .codex)?.kind, .unsupportedFutureSchema)
        XCTAssertTrue(secureStrings.savedPlainValues.isEmpty)
    }

    @MainActor
    func testCodexPermissionReadInteractionDeniedFailsClosedAndMarksDiagnosticsDegraded() throws {
        let secureStrings = FakeSecurePlainStringStore(plainGetError: KeychainService.KeychainError.interactionNotAllowed)
        let store = makeStore(secureStrings: secureStrings)

        let permissions = store.codexPermissions()

        XCTAssertEqual(permissions.permissionLevel(), .defaultPermission)
        XCTAssertEqual(permissions.bashToolEnabled, false)
        XCTAssertEqual(secureStrings.plainGetAccessModes, [.nonInteractive(reason: .permissionDecision)])

        let diagnostic = try XCTUnwrap(store.diagnostic(for: .codex))
        XCTAssertEqual(diagnostic.domain, .codex)
        XCTAssertEqual(diagnostic.kind, .keychainInteractionNotAllowed)
        XCTAssertTrue(diagnostic.message.contains("codex"))
        XCTAssertFalse(diagnostic.message.contains(AgentPermissionSecureDomain.codex.storageKey))
        XCTAssertTrue(AgentPermissionStorageDiagnosticsViewModel.isDegrading(kind: diagnostic.kind))

        let viewModel = AgentPermissionStorageDiagnosticsViewModel(
            securePermissions: store,
            notificationCenter: NotificationCenter()
        )
        XCTAssertTrue(viewModel.isSecurePermissionStorageDegraded)
        XCTAssertEqual(viewModel.storageDiagnostics.map(\.kind), [.keychainInteractionNotAllowed])
    }

    func testAccessModesCapturedForPlainReadsWritesAndDeletesOnly() {
        let secureStrings = FakeSecurePlainStringStore()
        let store = makeStore(secureStrings: secureStrings)

        _ = store.codexPermissions()
        XCTAssertEqual(secureStrings.plainGetAccessModes, [.nonInteractive(reason: .permissionDecision)])
        XCTAssertEqual(secureStrings.plainSaveAccessModes, [.nonInteractive(reason: .permissionDecision)])

        XCTAssertTrue(store.updateCodexPermissions { document in
            document.bashToolEnabled = false
        })
        XCTAssertEqual(secureStrings.plainSaveAccessModes.last, .interactive)

        secureStrings.failSaveKeys = Set(AgentPermissionSecureDomain.allCases.map(\.storageKey))
        let resetResult = store.resetAgentPermissionsToSafeDefaults()

        XCTAssertFalse(resetResult.succeeded)
        XCTAssertEqual(Set(resetResult.failedDomains), Set(AgentPermissionSecureDomain.allCases))
        XCTAssertEqual(secureStrings.plainDeleteAccessModes, Array(repeating: .interactive, count: AgentPermissionSecureDomain.allCases.count))
        XCTAssertEqual(store.codexPermissions().permissionLevel(), .defaultPermission)
        XCTAssertEqual(store.codexPermissions().bashToolEnabled, false)
        XCTAssertEqual(store.diagnostic(for: .codex)?.kind, .keychainWriteFailed)

        secureStrings.failSaveKeys.removeAll()
        let restartedStore = makeStore(secureStrings: secureStrings)
        let restartedPermissions = restartedStore.codexPermissions()
        XCTAssertEqual(restartedPermissions.permissionLevel(), .autoReview)
        XCTAssertEqual(restartedPermissions.bashToolEnabled, true)
        XCTAssertNil(restartedStore.diagnostic(for: .codex))
    }

    func testUpdateWriteFailureForcesEffectiveCacheFailClosed() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.codex.storageKey
        secureStrings.plainValues[key] = try encode(
            SecureCodexPermissionDocument(
                approvalPolicyRaw: CodexAgentToolPreferences.ApprovalPolicy.never.persistedValue,
                sandboxModeRaw: CodexAgentToolPreferences.SandboxMode.dangerFullAccess.persistedValue,
                approvalReviewerRaw: CodexAgentToolPreferences.ApprovalReviewer.user.persistedValue,
                bashToolEnabled: true
            )
        )
        let store = makeStore(secureStrings: secureStrings)
        XCTAssertEqual(store.codexPermissions().permissionLevel(), .fullAccess)
        XCTAssertEqual(store.codexPermissions().bashToolEnabled, true)

        secureStrings.failSaveKeys = [key]
        XCTAssertFalse(store.updateCodexPermissions { document in
            document.approvalPolicyRaw = CodexAgentToolPreferences.ApprovalPolicy.onRequest.persistedValue
        })

        let effective = store.codexPermissions()
        XCTAssertEqual(effective.permissionLevel(), .defaultPermission)
        XCTAssertEqual(effective.bashToolEnabled, false)
        XCTAssertEqual(store.diagnostic(for: .codex)?.kind, .keychainWriteFailed)
    }

    func testAntigravitySecurePreferencesIgnoreLegacyYoloDefaultsAndPostChange() throws {
        let suiteName = "AgentPermissionSecureStoreTests.Antigravity.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(AntigravityAgentToolPreferences.PermissionLevel.yolo.rawValue, forKey: "antigravityACPAgentMode")

        let secureStrings = FakeSecurePlainStringStore()
        let notificationCenter = NotificationCenter()
        let store = makeStore(secureStrings: secureStrings, notificationCenter: notificationCenter)

        XCTAssertEqual(
            AntigravityAgentToolPreferences.permissionLevel(defaults: defaults, secureStore: store),
            .autoEdit,
            "Legacy UserDefaults yolo state must not become trusted secure permission authority."
        )

        let changed = expectation(
            forNotification: .agentPermissionSecureStoreDidChange,
            object: store,
            notificationCenter: notificationCenter
        ) { notification in
            XCTAssertEqual(
                notification.userInfo?[AgentPermissionSecureStoreNotificationKey.domain] as? String,
                AgentPermissionSecureDomain.antigravity.rawValue
            )
            XCTAssertEqual(
                notification.userInfo?[AgentPermissionSecureStoreNotificationKey.writeSucceeded] as? Bool,
                true
            )
            return true
        }

        AntigravityAgentToolPreferences.setPermissionLevel(.yolo, defaults: defaults, secureStore: store)
        wait(for: [changed], timeout: 1)

        XCTAssertEqual(store.antigravityPermissions().permissionLevel(), .yolo)
        let saved = try decode(
            SecureAntigravityPermissionDocument.self,
            from: secureStrings.plainValues[AgentPermissionSecureDomain.antigravity.storageKey]
        )
        XCTAssertEqual(saved.permissionLevel(), .yolo)
    }

    func testMalformedAntigravityDocumentFailsClosed() {
        let secureStrings = FakeSecurePlainStringStore()
        secureStrings.plainValues[AgentPermissionSecureDomain.antigravity.storageKey] = "{not-json"
        let store = makeStore(secureStrings: secureStrings)

        XCTAssertEqual(store.antigravityPermissions().permissionLevel(), .autoEdit)
        XCTAssertEqual(store.diagnostic(for: .antigravity)?.kind, .decodeFailed)
        XCTAssertTrue(secureStrings.savedPlainValues.isEmpty)
    }

    func testResetIncludesDevinAndPersistsNormalSafeDefault() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let store = makeStore(secureStrings: secureStrings)
        XCTAssertTrue(store.setDevinPermissionLevel(.fullApproval))

        let result = store.resetAgentPermissionsToSafeDefaults()

        XCTAssertTrue(result.succeeded)
        XCTAssertTrue(result.succeededDomains.contains(.devin))
        XCTAssertEqual(store.devinPermissions().permissionLevel(), .normal)

        let restartedStore = makeStore(secureStrings: secureStrings)
        XCTAssertEqual(restartedStore.devinPermissions().permissionLevel(), .normal)
        let saved = try decode(
            SecureDevinPermissionDocument.self,
            from: secureStrings.plainValues[AgentPermissionSecureDomain.devin.storageKey]
        )
        XCTAssertEqual(saved.permissionLevel(), .normal)
    }

    func testResetIncludesAntigravityAndPersistsSafeDefault() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let store = makeStore(secureStrings: secureStrings)
        XCTAssertTrue(store.setAntigravityPermissionLevel(.yolo))

        let result = store.resetAgentPermissionsToSafeDefaults()

        XCTAssertTrue(result.succeeded)
        XCTAssertTrue(result.succeededDomains.contains(.antigravity))
        XCTAssertEqual(store.antigravityPermissions().permissionLevel(), .autoEdit)

        let restartedStore = makeStore(secureStrings: secureStrings)
        XCTAssertEqual(restartedStore.antigravityPermissions().permissionLevel(), .autoEdit)
        let saved = try decode(
            SecureAntigravityPermissionDocument.self,
            from: secureStrings.plainValues[AgentPermissionSecureDomain.antigravity.storageKey]
        )
        XCTAssertEqual(saved.permissionLevel(), .autoEdit)
    }

    @MainActor
    func testComposerPermissionRefreshDoesNotWaitForBlockedClaudeRead() async throws {
        let secureStrings = FakeSecurePlainStringStore()
        secureStrings.plainValues[AgentPermissionSecureDomain.claude.storageKey] = try encode(
            SecureClaudePermissionDocument(permissionModeRaw: ClaudeAgentToolPreferences.PermissionLevel.fullAccess.permissionMode)
        )
        secureStrings.plainValues[AgentPermissionSecureDomain.grokBuild.storageKey] = try encode(
            SecureGrokBuildPermissionDocument(permissionLevelRaw: GrokBuildAgentToolPreferences.PermissionLevel.fullAccess.rawValue)
        )
        let entered = expectation(description: "Claude secure read entered")
        let unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }
        secureStrings.beforePlainRead = { account in
            guard account == .agentPermissionClaudeDocument else { return }
            XCTAssertFalse(Thread.isMainThread)
            entered.fulfill()
            XCTAssertEqual(unblock.wait(timeout: .now() + 5), .success)
        }
        let store = makeStore(secureStrings: secureStrings)
        let bindings = try AgentModeProviderBindingService(preferences: AgentProviderPreferenceSnapshotStore(
            defaults: XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
            securePermissions: store,
            codexMCPServerEntries: { [] }
        ))
        func controls(_ provider: AgentProviderKind) -> AgentProviderControlsBinding {
            bindings.controlsBinding(
                selectedAgent: provider,
                permissionProfile: .userConfigured,
                isSubagent: false,
                externallyManagedReason: nil
            )
        }

        XCTAssertEqual(controls(.claudeCode).claudeTools?.bashToolEnabled, false)
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertEqual(controls(.claudeCode).claudeTools?.mcpStrictModeEnabled, true)
        XCTAssertNotNil(controls(.claudeCode).permission.externallyManagedReason)
        XCTAssertFalse(controls(.grokBuild).runtimePermission.autoApproveAllACPToolPermissions)
        XCTAssertNotNil(controls(.grokBuild).permission.externallyManagedReason)
        unblock.signal()

        // A write queued after hydration must be what a later presentation refresh sees.
        let didRevoke = await store.readOffMain {
            $0.setClaudePermissionLevel(.requireApproval)
        }
        XCTAssertTrue(didRevoke)
        XCTAssertNil(controls(.claudeCode).permission.externallyManagedReason)
        XCTAssertEqual(controls(.claudeCode).runtimePermission.claudePermissionMode, ClaudeAgentToolPreferences.PermissionLevel.requireApproval.permissionMode)
        XCTAssertTrue(controls(.grokBuild).runtimePermission.autoApproveAllACPToolPermissions)
        XCTAssertEqual(secureStrings.plainGetAccessModes, Array(repeating: .nonInteractive(reason: .permissionDecision), count: 2))

        secureStrings.beforePlainRead = nil
        store.clearCachedDocuments()
        XCTAssertNotNil(controls(.claudeCode).permission.externallyManagedReason)
        let reloaded = await store.readOffMain { $0.claudePermissions().permissionLevel().rawValue }
        XCTAssertEqual(reloaded, ClaudeAgentToolPreferences.PermissionLevel.requireApproval.rawValue)
    }

    @MainActor
    func testProviderPermissionSummariesReadSecureStoreOffMainThread() async throws {
        let secureStrings = FakeSecurePlainStringStore()
        secureStrings.plainValues[AgentPermissionSecureDomain.claude.storageKey] = try encode(
            SecureClaudePermissionDocument(permissionModeRaw: ClaudeAgentToolPreferences.PermissionLevel.fullAccess.permissionMode)
        )
        secureStrings.beforePlainRead = { _ in XCTAssertFalse(Thread.isMainThread) }
        let viewModel = try makeProviderSettings(store: makeStore(secureStrings: secureStrings))

        XCTAssertNil(viewModel.cachedSummaries(availability: .none))
        XCTAssertTrue(secureStrings.plainGetAccessModes.isEmpty)

        await viewModel.refreshSummaries(availability: .none)

        XCTAssertEqual(viewModel.cachedSummaries(availability: .none)?.map(\.providerID), AgentProviderBindingID.allCases)
        XCTAssertEqual(secureStrings.plainGetAccessModes.count, AgentProviderBindingID.allCases.count)
        XCTAssertEqual(
            viewModel.cachedSummaries(availability: .none)?.first { $0.providerID == .claude }?.warnings,
            ["Permission mode is Full Access — tools run without approval."]
        )
    }

    @MainActor
    func testSupersededProviderSummaryRefreshNeverReplacesNewestAvailability() async throws {
        let secureStrings = FakeSecurePlainStringStore()
        let store = makeStore(secureStrings: secureStrings)
        let viewModel = try makeProviderSettings(store: store)
        func codexIsAvailable() -> Bool? {
            viewModel.cachedSummaries(availability: .none)?.first { $0.providerID == .codex }?.isAvailable
        }
        await viewModel.refreshSummaries(availability: .none)
        XCTAssertEqual(codexIsAvailable(), false)

        let entered = expectation(description: "Superseded secure read entered")
        let unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }
        secureStrings.beforePlainRead = { account in
            guard account == .agentPermissionCodexDocument else { return }
            entered.fulfill()
            XCTAssertEqual(unblock.wait(timeout: .now() + 5), .success)
        }
        store.clearCachedDocuments()
        let superseded = Task {
            await viewModel.refreshSummaries(availability: .init(codexAvailable: true))
            return codexIsAvailable()
        }
        await fulfillment(of: [entered], timeout: 3)

        // Availability returns to its original value while the other load is still blocked.
        // This main-actor task cannot run until the newest refresh has been requested.
        Task { unblock.signal() }
        await viewModel.refreshSummaries(availability: .none)

        let publishedBySuperseded = await superseded.value
        XCTAssertEqual(publishedBySuperseded, false)
        XCTAssertEqual(codexIsAvailable(), false)
    }

    @MainActor
    func testProviderSummariesHideDisconnectedControlsAndInvalidatedPermissionsBeforeReload() async throws {
        let viewModel = try makeProviderSettings(store: makeStore(secureStrings: FakeSecurePlainStringStore()))
        let connected = AgentModelCatalog.AvailabilityContext(codexAvailable: true)
        await viewModel.refreshSummaries(availability: connected)
        let loaded = try XCTUnwrap(viewModel.cachedSummaries(availability: connected))
        XCTAssertEqual(loaded.first { $0.providerID == .codex }?.isAvailable, true)
        XCTAssertNil(viewModel.cachedSummaries(availability: .none))

        viewModel.setPermissionLevel(.claude(.fullAccess))
        XCTAssertNil(viewModel.cachedSummaries(availability: connected))
        await viewModel.refreshSummaries(availability: .none)
        let current = try XCTUnwrap(viewModel.cachedSummaries(availability: .none))
        XCTAssertEqual(current.first { $0.providerID == .codex }?.isAvailable, false)
        XCTAssertEqual(current.first { $0.providerID == .claude }?.warnings, ["Permission mode is Full Access — tools run without approval."])
    }

    @MainActor
    func testCancelledProviderSummaryReadCannotPublishAfterLeavingSettings() async throws {
        let secureStrings = FakeSecurePlainStringStore()
        let viewModel = try makeProviderSettings(store: makeStore(secureStrings: secureStrings))
        let entered = expectation(description: "Permission read entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        secureStrings.beforePlainRead = { account in
            guard account == .agentPermissionCodexDocument else { return }
            entered.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        }
        let load = Task { await viewModel.refreshSummaries(availability: .none) }
        await fulfillment(of: [entered], timeout: 3)
        load.cancel()
        release.signal()
        await load.value
        XCTAssertNil(viewModel.cachedSummaries(availability: .none))

        await viewModel.refreshSummaries(availability: .none)
        XCTAssertNotNil(viewModel.cachedSummaries(availability: .none))
    }

    @MainActor
    func testProviderSummaryRefreshPicksUpDefaultsChangedWithoutRevisionBump() async throws {
        let viewModel = try makeProviderSettings(store: makeStore(secureStrings: FakeSecurePlainStringStore()))
        func codexSearch() -> String? {
            viewModel.cachedSummaries(availability: .none)?.first { $0.providerID == .codex }?.search
        }
        await viewModel.refreshSummaries(availability: .none)
        XCTAssertEqual(codexSearch(), "Web search allowed")
        let key = viewModel.summariesKey(availability: .none)

        // The composer edits this preference without notifying the settings view model.
        CodexAgentToolPreferences.setSearchToolEnabled(false, defaults: viewModel.defaults)
        XCTAssertEqual(viewModel.summariesKey(availability: .none), key)
        await viewModel.refreshSummaries(availability: .none)

        XCTAssertEqual(codexSearch(), "Web search disabled")
    }

    @MainActor
    func testCodexStartupConfigAwaitsAuthoritativeReadAndFailsClosedOnDenial() async {
        let secureStrings = FakeSecurePlainStringStore(plainGetError: KeychainService.KeychainError.interactionNotAllowed)
        let entered = expectation(description: "Codex secure read entered")
        let unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }
        secureStrings.beforePlainRead = { account in
            XCTAssertEqual(account, .agentPermissionCodexDocument)
            XCTAssertFalse(Thread.isMainThread)
            entered.fulfill()
            XCTAssertEqual(unblock.wait(timeout: .now() + 5), .success)
        }
        let store = makeStore(secureStrings: secureStrings)
        let options = CodexNativeSessionController.Options.agentModeDefault(
            mcpServerEntriesProvider: { [] },
            permissionReader: .init(secureStore: store)
        )
        let configTask = Task {
            let config = await options.configOverridesProvider()
            return config["features.shell_tool"] as? Bool
        }
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertNil(store.presentationDocuments(for: .codex).codex)
        unblock.signal()

        let shellEnabled = await configTask.value
        XCTAssertEqual(shellEnabled, false)
        XCTAssertEqual(secureStrings.plainGetAccessModes, [.nonInteractive(reason: .permissionDecision)])
        XCTAssertEqual(store.diagnostic(for: .codex)?.kind, .keychainInteractionNotAllowed)
    }

    #if DEBUG
        func testPreparedCodexTurnUsesCurrentOrRestrictivePermissionsWithoutReloading() async throws {
            let secureStrings = try FakeSecurePlainStringStore(
                plainPayload: encode(SecureCodexPermissionDocument(
                    sandboxModeRaw: CodexAgentToolPreferences.SandboxMode.workspaceWrite.persistedValue
                ))
            )
            let store = makeStore(secureStrings: secureStrings)
            let options = CodexNativeSessionController.Options.agentModeDefault(
                permissionReader: .init(secureStore: store),
                readsUserConfiguredRequestPermissions: true
            )
            let controller = CodexNativeSessionController(
                client: CodexAppServerClient(), runID: UUID(), tabID: UUID(), windowID: 1,
                workspacePaths: .uniform(nil), options: options,
                requestExecutor: { method, params, _ in
                    XCTAssertEqual(method, "turn/start")
                    let policy = params?["sandboxPolicy"] as? [String: Any]
                    XCTAssertEqual(policy?["type"] as? String, "readOnly")
                    return ["turn": ["id": "submission"]]
                }
            )
            controller.test_installThreadState(threadID: "thread")
            await controller.prepareUserTurnPermissions()
            XCTAssertTrue(store.setCodexPermissionLevel(.readOnly))
            secureStrings.beforePlainRead = { _ in XCTFail("Prepared send must not read the Keychain again") }

            for invalidateCache in [false, true] {
                if invalidateCache { store.clearCachedDocuments() }
                let result = try await controller.startUserTurnWithPreparedPermissions(
                    text: "request", attachments: [], model: nil, reasoningEffort: nil, serviceTier: nil
                )
                XCTAssertEqual(result.provisionalSubmissionID, "submission")
            }
            XCTAssertEqual(secureStrings.plainGetAccessModes, [.nonInteractive(reason: .permissionDecision)])
        }

        func testCodexThreadStartupUsesAuthoritativePermissionsAfterBlockedRead() async throws {
            let secureStrings = try FakeSecurePlainStringStore(
                plainPayload: encode(SecureCodexPermissionDocument(
                    sandboxModeRaw: CodexAgentToolPreferences.SandboxMode.readOnly.persistedValue
                ))
            )
            let entered = expectation(description: "Codex thread permission read entered")
            let unblock = DispatchSemaphore(value: 0)
            defer { unblock.signal() }
            secureStrings.beforePlainRead = { _ in
                XCTAssertFalse(Thread.isMainThread)
                entered.fulfill()
                XCTAssertEqual(unblock.wait(timeout: .now() + 5), .success)
            }
            let store = makeStore(secureStrings: secureStrings)
            let options = CodexNativeSessionController.Options.agentModeDefault(
                permissionReader: .init(secureStore: store),
                readsUserConfiguredRequestPermissions: true
            )
            let controller = CodexNativeSessionController(
                client: CodexAppServerClient(), runID: UUID(), tabID: UUID(), windowID: 1,
                workspacePaths: .uniform(nil), options: options,
                requestExecutor: { method, params, _ in
                    XCTAssertEqual(method, "thread/start")
                    XCTAssertEqual(params?["sandbox"] as? String, CodexAgentToolPreferences.SandboxMode.readOnly.appServerRequestValue(style: .configStyle))
                    return [:]
                }
            )
            let start = Task { _ = try await controller.test_startThreadBinding() }
            await fulfillment(of: [entered], timeout: 3)
            unblock.signal()
            try await start.value
            XCTAssertEqual(secureStrings.plainGetAccessModes, [.nonInteractive(reason: .permissionDecision)])
        }
    #endif

    private func makeStore(
        secureStrings: FakeSecurePlainStringStore,
        notificationCenter: NotificationCenter = NotificationCenter()
    ) -> AgentPermissionSecureStore {
        AgentPermissionSecureStore(
            secureStrings: secureStrings,
            notificationCenter: notificationCenter,
            now: { Date(timeIntervalSince1970: 1234) }
        )
    }

    @MainActor
    private func makeProviderSettings(store: AgentPermissionSecureStore) throws -> AgentProviderPermissionsSettingsViewModel {
        let suiteName = "AgentPermissionSecureStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        return AgentProviderPermissionsSettingsViewModel(
            defaults: defaults,
            securePermissions: store,
            notificationCenter: NotificationCenter()
        )
    }

    private func encode(_ document: some Encodable) throws -> String {
        let data = try encoder.encode(document)
        return try XCTUnwrap(String(data: data, encoding: .utf8))
    }

    private func decode<Document: Decodable>(_ type: Document.Type, from payload: String?) throws -> Document {
        let payload = try XCTUnwrap(payload)
        return try decoder.decode(Document.self, from: Data(payload.utf8))
    }
}
