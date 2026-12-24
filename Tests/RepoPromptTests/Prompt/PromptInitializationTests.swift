import Combine
import Foundation
import Observation
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import XCTest

final class PromptMigrationRemovalTests: XCTestCase {
    @MainActor
    func testMissingCopyPresetSelectionFallsBackToDocumentedStandardDefault() {
        XCTAssertEqual(PromptViewModel.defaultCopyPresetID, BuiltInCopyPresets.standard.id)
    }

    @MainActor
    func testPromptSectionOrderUsesValidStoredOrderWithoutOldDefaultMigration() throws {
        let order: [PromptSection] = [.fileMap, .fileContents, .gitDiff, .metaPrompts, .userInstructions]
        let raw = try String(data: JSONEncoder().encode(order), encoding: .utf8).unwrapForTest()

        XCTAssertEqual(PromptViewModel.resolvedPromptSectionOrder(raw: raw), order)
    }

    @MainActor
    func testLegacyDiffFormattingSectionFallsBackToCurrentDefault() {
        let legacyRaw = "[\u{22}fileMap\u{22},\u{22}fileContents\u{22},\u{22}gitDiff\u{22},\u{22}diffFormatting\u{22},\u{22}metaPrompts\u{22},\u{22}userInstructions\u{22}]"

        XCTAssertEqual(PromptViewModel.resolvedPromptSectionOrder(raw: legacyRaw), PromptAssemblyBuilder.defaultSectionOrder)
    }

    @MainActor
    func testPromptSectionOrderFallsBackToCurrentDefaultForMissingOrInvalidOrder() throws {
        XCTAssertEqual(PromptViewModel.resolvedPromptSectionOrder(raw: ""), PromptAssemblyBuilder.defaultSectionOrder)

        let incomplete: [PromptSection] = [.fileMap, .fileContents]
        let raw = try String(data: JSONEncoder().encode(incomplete), encoding: .utf8).unwrapForTest()
        XCTAssertEqual(PromptViewModel.resolvedPromptSectionOrder(raw: raw), PromptAssemblyBuilder.defaultSectionOrder)
    }

    func testLegacyCopyPresetEditAndMCPFieldsDecodeSafelyAndDoNotReencode() throws {
        let id = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000123"))
        let raw = """
        {
          "id": "\(id.uuidString)",
          "name": "Legacy MCP XML",
          "builtInKind": "mcpAgent",
          "isBuiltIn": true,
          "includeFiles": true,
          "xmlFormat": "diff",
          "systemPromptFlavor": "mcpAgent",
          "includeMCPMetadata": true
        }
        """.data(using: .utf8)!

        let preset = try JSONDecoder().decode(CopyPreset.self, from: raw)
        XCTAssertEqual(preset.builtInKind, .standard)
        XCTAssertEqual(preset.includeFiles, true)

        let encoded = try String(data: JSONEncoder().encode(preset), encoding: .utf8).unwrapForTest()
        XCTAssertFalse(encoded.contains("xmlFormat"))
        XCTAssertFalse(encoded.contains("systemPromptFlavor"))
        XCTAssertFalse(encoded.contains("includeMCPMetadata"))
    }

    func testLegacyCopyOverridesAndCustomizationsIgnoreRemovedFields() throws {
        let presetID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000456"))
        let overridesRaw = """
        {
          "presetID": "\(presetID.uuidString)",
          "includeFiles": false,
          "xmlFormat": "whole",
          "systemPromptFlavor": "mcpBuilder",
          "includeMCPMetadata": true
        }
        """.data(using: .utf8)!
        let overrides = try JSONDecoder().decode(CopyPresetOverrides.self, from: overridesRaw)
        XCTAssertEqual(overrides.presetID, presetID)
        XCTAssertEqual(overrides.includeFiles, false)

        let customRaw = """
        {
          "includeUserPrompt": false,
          "xmlFormat": "architect",
          "systemPromptFlavor": "mcpDiscover",
          "includeMCPMetadata": true
        }
        """.data(using: .utf8)!
        let custom = try JSONDecoder().decode(CopyCustomizations.self, from: customRaw)
        XCTAssertEqual(custom.includeUserPrompt, false)

        let encodedOverrides = try String(data: JSONEncoder().encode(overrides), encoding: .utf8).unwrapForTest()
        let encodedCustom = try String(data: JSONEncoder().encode(custom), encoding: .utf8).unwrapForTest()
        for removedKey in ["xmlFormat", "systemPromptFlavor", "includeMCPMetadata"] {
            XCTAssertFalse(encodedOverrides.contains(removedKey))
            XCTAssertFalse(encodedCustom.contains(removedKey))
        }
    }
}

private extension String? {
    func unwrapForTest(file: StaticString = #filePath, line: UInt = #line) throws -> String {
        try XCTUnwrap(self, file: file, line: line)
    }
}

@MainActor
final class ReviewPromptUpgradeTests: XCTestCase {
    func testUneditedV2ReviewPromptUpgradesAndEditedCopiesArePreserved() {
        let prompts = makePromptViewModel()
        let v2 = prompts.previousReviewPromptV2
        XCTAssertEqual(v2.id, prompts.reviewPrompt.id)
        XCTAssertNotEqual(v2.content, prompts.reviewPrompt.content)
        XCTAssertTrue(prompts.isKnownPreviousCanonical(v2))
        XCTAssertFalse(prompts.isKnownPreviousCanonical(prompts.reviewPrompt))

        var edited = v2
        edited.content += "\nAlso check logging."
        XCTAssertFalse(prompts.isKnownPreviousCanonical(edited))

        var retitled = v2
        retitled.title = "[My Review]"
        XCTAssertFalse(prompts.isKnownPreviousCanonical(retitled))
    }

    func testUneditedV3ReviewPromptUpgradesAndEditedCopiesArePreserved() {
        let prompts = makePromptViewModel()
        let v3 = prompts.previousReviewPromptV3
        XCTAssertEqual(v3.id, prompts.reviewPrompt.id)
        XCTAssertNotEqual(v3.content, prompts.reviewPrompt.content)
        XCTAssertTrue(prompts.isKnownPreviousCanonical(v3))

        var edited = v3
        edited.content += "\nMy extra rule."
        XCTAssertFalse(prompts.isKnownPreviousCanonical(edited))
    }

    func testV1ReviewFingerprintStillUpgrades() {
        let prompts = makePromptViewModel()
        let v1 = PromptViewModel.StoredPrompt(
            id: prompts.reviewPrompt.id,
            title: "[Review]",
            content: "Acknowledge what's done particularly well.\nAre the commit boundaries logical?"
        )
        XCTAssertTrue(prompts.isKnownPreviousCanonical(v1))
    }

    func testCurrentReviewPromptAsksForComparableFindings() {
        let content = makePromptViewModel().reviewPrompt.content
        XCTAssertFalse(content.contains("one of several independent reviews"))
        XCTAssertFalse(content.contains("**Confidence**"))
        for required in [
            "\t- **Location**: file and line or symbol.",
            "Merge findings that share a root cause.",
            "`Verdict: <No findings | Approve with fixes | Request changes> — <one-sentence reason>`"
        ] {
            XCTAssertTrue(content.contains(required), required)
        }
    }

    private func makePromptViewModel() -> PromptViewModel {
        let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let api = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager), keyManager: keyManager, loadStoredDataOnInit: false
        )
        addTeardownBlock { @MainActor in api.prepareForWindowClose() }
        return PromptViewModel(
            fileManager: WorkspaceFilesViewModel(), apiSettingsViewModel: api, windowID: -1931,
            settingsManager: WindowSettingsManager(windowID: -1931)
        )
    }
}

#if DEBUG
    @MainActor
    final class PromptInitialModelRefreshLifecycleTests: XCTestCase {
        func testIndependentAgentProviderAdmissionTimesOutBeforeCredentialReads() async {
            let backend = TestSecureStorageBackend()
            let keys = KeyManager(secureService: SecureKeysService(secureStorage: backend))
            let entered = XCTestExpectation(description: "provider bootstrap reached the persisted settings boundary")
            let gate = Gate()
            let api = APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys,
                storedDataLoadBoundary: {
                    entered.fulfill()
                    await gate.wait()
                }
            )
            defer { gate.release()
                api.prepareForWindowClose()
            }
            await fulfillment(of: [entered], timeout: 5)
            let ready = await api.awaitInitialAgentProviderSettings(until: .now.advanced(by: .milliseconds(50)))
            XCTAssertFalse(ready)
            XCTAssertFalse(api.test_hasFinishedInitialStoredDataLoad)
            let task = api.test_initialLoadTask
            XCTAssertTrue(task?.isCancelled == true)
            gate.release()
            await task?.value
            XCTAssertTrue(backend.calls.isEmpty, "Timed-out admission cancels the original load before credential reads")
        }

        func testDefaultRefreshIsOwnedAndCloseJoinWaitsForItsLoadBoundary() async {
            let backend = TestSecureStorageBackend()
            let keys = KeyManager(secureService: SecureKeysService(secureStorage: backend))
            let queries = AIQueriesService(keyManager: keys)
            let entered = XCTestExpectation(description: "default refresh reached the existing stored-data boundary")
            let gate = Gate()
            let api = APISettingsViewModel(
                aiQueriesService: queries, keyManager: keys, loadStoredDataOnInit: false,
                storedDataLoadBoundary: {
                    entered.fulfill()
                    await gate.wait()
                }
            )
            let prompt = PromptViewModel(
                fileManager: WorkspaceFilesViewModel(), aiQueriesService: queries,
                apiSettingsViewModel: api, windowID: -9495,
                settingsManager: WindowSettingsManager(windowID: -9495)
            )
            await fulfillment(of: [entered], timeout: 5)
            let joinStarted = XCTestExpectation(description: "the owner entered its close join")
            var joinFinished = false
            let join = Task { @MainActor in
                joinStarted.fulfill()
                await prompt.awaitInitialModelRefreshCompletion()
                joinFinished = true
            }
            await fulfillment(of: [joinStarted], timeout: 5)
            XCTAssertFalse(joinFinished, "The constructor task is still parked at its controlled load boundary.")
            api.prepareForWindowClose()
            prompt.cancelInitialModelRefreshForWindowClose()
            gate.release()
            await join.value
            XCTAssertTrue(joinFinished)
            XCTAssertTrue(backend.calls.isEmpty, "Closing at the boundary must prevent credential loading and downstream discovery.")
            XCTAssertFalse(api.test_hasFinishedInitialStoredDataLoad)
        }

        func testPromptViewModelIsolatesPropertyObservationAndTracksPackagingSettings() {
            final class Counter: @unchecked Sendable {
                var count = 0
            }

            let tempDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: tempDirectory) }
            let settingsStore = GlobalSettingsStore(
                fileStore: GlobalSettingsFileStore(fileURL: tempDirectory.appendingPathComponent("settings.json"))
            )
            let backend = TestSecureStorageBackend()
            let keys = KeyManager(secureService: SecureKeysService(secureStorage: backend))
            let queries = AIQueriesService(keyManager: keys)
            let api = APISettingsViewModel(aiQueriesService: queries, keyManager: keys, loadStoredDataOnInit: false)
            defer { api.prepareForWindowClose() }
            let prompt = PromptViewModel(
                fileManager: WorkspaceFilesViewModel(),
                aiQueriesService: queries,
                apiSettingsViewModel: api,
                windowID: -9496,
                settingsManager: WindowSettingsManager(windowID: -9496, store: settingsStore),
                refreshAvailableModelsOnInit: false
            )

            let tabHits = Counter()
            withObservationTracking {
                _ = prompt.activeComposeTabID
            } onChange: {
                tabHits.count += 1
            }
            let packagingHits = Counter()
            withObservationTracking {
                _ = prompt.duplicateUserInstructionsAtTop
            } onChange: {
                packagingHits.count += 1
            }
            prompt.promptText = "Hello"
            XCTAssertEqual(tabHits.count, 0)
            XCTAssertEqual(packagingHits.count, 0)

            var observedTabs: [UUID?] = []
            let subscription = prompt.activeComposeTabIDChanges.sink { observedTabs.append($0) }
            defer { subscription.cancel() }
            let nextTabID = UUID()
            prompt.setActiveComposeTabID(nextTabID)
            XCTAssertEqual(tabHits.count, 1)
            XCTAssertEqual(observedTabs, [nil, nextTabID])

            let promptTextHits = Counter()
            withObservationTracking {
                _ = prompt.promptText
            } onChange: {
                promptTextHits.count += 1
            }
            prompt.duplicateUserInstructionsAtTop.toggle()
            XCTAssertEqual(packagingHits.count, 1)
            XCTAssertEqual(promptTextHits.count, 0)

            prompt.setAvailableModels([.gpt61SolLow])
            var texts: [String] = []
            var models: [[AIModel]] = []
            let textSubscription = prompt.promptTextChanges.sink { value in
                XCTAssertEqual(prompt.promptText, value)
                texts.append(value)
            }
            let modelSubscription = prompt.availableModelsChanges.sink { value in
                XCTAssertEqual(prompt.availableModels, value)
                models.append(value)
            }
            prompt.promptText = "Next"
            prompt.setAvailableModels([])
            XCTAssertEqual(promptTextHits.count, 1)
            textSubscription.cancel()
            modelSubscription.cancel()
            prompt.promptText = "Ignored"
            prompt.setAvailableModels([.gpt61SolLow])
            XCTAssertEqual(texts, ["Hello", "Next"])
            XCTAssertEqual(models, [[.gpt61SolLow], []])

            let originalSpellCheck = UserDefaults.standard.object(forKey: "spellCheckInstructions")
            defer { UserDefaults.standard.set(originalSpellCheck, forKey: "spellCheckInstructions") }
            let spellCheckHits = Counter()
            withObservationTracking {
                _ = prompt.spellCheckInstructions
            } onChange: {
                spellCheckHits.count += 1
            }
            prompt.spellCheckInstructions.toggle()
            XCTAssertEqual(spellCheckHits.count, 1)
        }

        @MainActor
        private final class Gate {
            private var released = false
            private var continuation: CheckedContinuation<Void, Never>?

            func wait() async {
                guard !released else { return }
                await withCheckedContinuation { continuation = $0 }
            }

            func release() {
                released = true
                continuation?.resume()
                continuation = nil
            }
        }
    }
#endif
