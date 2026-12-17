import Foundation
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptProcess
import XCTest

/// Provider-boundary coverage for exact Grok reasoning-effort wire values and fail-closed
/// interpretation of malformed or ambiguous advertisements.
final class GrokBuildReasoningEffortAdvertisementOwnerTests: XCTestCase {
    func testExactAdvertisedAliasIsUsedOnWire() throws {
        let provider = makeProvider()
        let models = try validModels(provider.parseDirectSessionModelSnapshot(from: response(
            sessionID: "alias-session",
            efforts: standardEfforts + [
                ["id": "maximum", "value": "maximum", "default": false]
            ]
        )))

        XCTAssertTrue(models.options.contains { $0.rawValue == "grok-4.6-max" })
        let request = provider.makeDirectModelSelectionRequest(
            sessionID: "alias-session",
            baseModelRaw: "grok-4.6",
            reasoningEffortRaw: "max"
        )
        XCTAssertEqual(request.params["modelId"] as? String, "grok-4.6")
        XCTAssertEqual(
            (request.params["_meta"] as? [String: Any])?["reasoningEffort"] as? String,
            "maximum",
            "the provider must send the exact advertised value, not the enum's canonical raw"
        )
        XCTAssertEqual(request.expectedConfirmationModelRaw, "grok-4.6")
    }

    func testConflictingWireAliasesRemoveSemanticEffort() throws {
        let provider = makeProvider()
        let models = try validModels(provider.parseDirectSessionModelSnapshot(from: response(
            sessionID: "alias-collision-session",
            efforts: standardEfforts + [
                ["id": "max", "value": "max", "default": false],
                ["id": "maximum", "value": "maximum", "default": false]
            ]
        )))

        let base = try XCTUnwrap(models.options.first { $0.rawValue == "grok-4.6" })
        XCTAssertFalse(base.supportedReasoningEfforts.contains(.max))
        XCTAssertFalse(models.options.contains { $0.rawValue == "grok-4.6-max" })
    }

    func testUnknownListDefaultKeepsBareDefaultUnknown() throws {
        let provider = makeProvider()
        let models = try validModels(provider.parseDirectSessionModelSnapshot(from: response(
            sessionID: "unknown-default-session",
            efforts: standardEfforts + [
                ["id": "future", "value": "future-effort", "default": true]
            ],
            declaredDefault: "future-effort"
        )))

        let base = try XCTUnwrap(models.options.first { $0.rawValue == "grok-4.6" })
        XCTAssertNil(
            base.defaultReasoningEffort,
            "an unknown competing list default must not be filtered before authority is decided"
        )
    }

    func testMissingIDValueCollisionKeepsCurrentEffortUnknown() throws {
        let provider = makeProvider()
        let models = try validModels(provider.parseDirectSessionModelSnapshot(from: response(
            sessionID: "missing-id-session",
            efforts: [
                ["value": "high", "default": true],
                ["id": "high", "value": "low", "default": false]
            ],
            selectedID: "high"
        )))

        XCTAssertNil(
            models.currentEffortRaw,
            "a value-only match must remain in the ambiguity set"
        )
    }

    func testGenuineUnknownIDCollisionKeepsCurrentEffortUnknown() throws {
        let provider = makeProvider()
        let models = try validModels(provider.parseDirectSessionModelSnapshot(from: response(
            sessionID: "unknown-id-session",
            efforts: [
                ["id": "high", "value": "future-effort", "default": true],
                ["id": "eff-high", "value": "high", "default": false]
            ],
            selectedID: "high"
        )))

        XCTAssertNil(
            models.currentEffortRaw,
            "the test must use a genuinely unparsed future token; `ultra` is accepted"
        )
    }

    func testMissingSessionWireMappingCannotConfirmBaseOnlyMutation() throws {
        let provider = makeProvider()
        _ = try validModels(provider.parseDirectSessionModelSnapshot(from: response(
            sessionID: "parsed-session",
            efforts: standardEfforts + [
                ["id": "maximum", "value": "maximum", "default": false]
            ]
        )))

        let request = provider.makeDirectModelSelectionRequest(
            sessionID: "different-session",
            baseModelRaw: "grok-4.6",
            reasoningEffortRaw: "max"
        )
        XCTAssertNil(request.params["_meta"])
        XCTAssertNotEqual(
            request.expectedConfirmationModelRaw,
            "grok-4.6",
            "an unavailable exact effort mapping must make a base-only acknowledgement fail closed"
        )
    }

    private var standardEfforts: [[String: Any]] {
        [
            ["id": "high", "value": "high", "default": true],
            ["id": "low", "value": "low", "default": false]
        ]
    }

    private func makeProvider() -> GrokBuildACPAgentProvider {
        GrokBuildACPAgentProvider(
            config: GrokBuildAgentConfig(additionalPathHints: [], includeRepoPromptMCPServer: false),
            repoPromptMCPConfiguration: RepoPromptMCPServerConfiguration(command: "/usr/bin/true"),
            launchResolver: GrokBuildACPLaunchResolver(
                launchEnvironmentProvider: { _ in ACPLaunchEnvironment(environment: [:]) },
                supplementalPathProvider: { $0 },
                environmentFilter: { environment, _ in environment },
                failureRecorder: { _, _ in }
            ),
            toolNames: ACPToolNameResolution(
                isRepoPromptServerIdentifier: { _ in false },
                canonicalRepoPromptToolName: { _ in nil },
                isRepoPromptToolNameWithServerPrefix: { _ in false }
            )
        )
    }

    private func response(
        sessionID: String,
        efforts: [[String: Any]],
        declaredDefault: String = "high",
        selectedID: String = "high"
    ) -> [String: Any] {
        [
            "sessionId": sessionID,
            "models": [
                "currentModelId": "grok-4.6",
                "availableModels": [[
                    "modelId": "grok-4.6",
                    "name": "Grok 4.6",
                    "_meta": [
                        "supportsReasoningEffort": true,
                        "reasoningEffort": declaredDefault,
                        "reasoningEfforts": efforts
                    ]
                ]]
            ],
            "_meta": [
                "x.ai/sessionConfig": [
                    "options": [[
                        "id": selectedID,
                        "category": "mode",
                        "selected": true
                    ]]
                ]
            ]
        ]
    }

    private func validModels(
        _ result: ACPProviderModelSnapshotResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> ACPDiscoveredSessionModels {
        switch result {
        case let .valid(models):
            return models
        case .absent:
            XCTFail("expected valid model metadata, got absent", file: file, line: line)
        case let .malformed(reason):
            XCTFail("expected valid model metadata, got malformed: \(reason)", file: file, line: line)
        }
        throw SnapshotError.notValid
    }

    private enum SnapshotError: Error {
        case notValid
    }
}

extension GrokBuildReasoningEffortAdvertisementOwnerTests {
    // MARK: - session/set_model acknowledgements

    private func modelStateAcknowledgement(current: String, effort: String?) -> [String: Any] {
        var currentEntry: [String: Any] = ["modelId": current, "name": current]
        if let effort {
            currentEntry["_meta"] = ["supportsReasoningEffort": true, "reasoningEffort": effort]
        }
        return ["_meta": ["modelState": [
            "currentModelId": current,
            "availableModels": [currentEntry, ["modelId": "grok-4.5", "name": "Grok 4.5"]],
            "_meta": ["acceptsUnlistedModelIds": true]
        ]]]
    }

    func testLegacyOkAcknowledgementConfirmsBaseOnly() {
        let provider = makeProvider()
        let request = provider.makeDirectModelSelectionRequest(sessionID: "s1", baseModelRaw: "grok-4.7", reasoningEffortRaw: "low")
        XCTAssertEqual(
            provider.parseDirectModelSelectionAcknowledgement(["_meta": ["model": ["Ok": "GROK-4.7"]]], for: request),
            .confirmed(effortConfirmed: false)
        )
        guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement(["_meta": ["model": ["Ok": "grok-4.6"]]], for: request) else {
            return XCTFail("expected a mismatched Ok to be ambiguous")
        }
        guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement(
            ["_meta": ["model": ["Ok": "grok-4.7", "Err": "nope"]]], for: request
        ) else {
            return XCTFail("expected a mixed Ok/Err acknowledgement to be ambiguous")
        }
    }

    func testLegacyErrAcknowledgementIsRejection() {
        let provider = makeProvider()
        let request = provider.makeDirectModelSelectionRequest(sessionID: "s1", baseModelRaw: "grok-4.7", reasoningEffortRaw: nil)
        XCTAssertEqual(
            provider.parseDirectModelSelectionAcknowledgement(["_meta": ["model": ["Err": "unknown model"]]], for: request),
            .rejected(reason: "unknown model")
        )
    }

    func testLegacyMalformedRefusalIsAmbiguous() {
        let provider = makeProvider()
        let request = provider.makeDirectModelSelectionRequest(sessionID: "s1", baseModelRaw: "grok-4.7", reasoningEffortRaw: nil)
        for detail in [NSNull() as Any, "", " \n"] {
            let result: [String: Any] = ["_meta": ["model": ["Err": detail]]]
            guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement(result, for: request) else {
                XCTFail("An empty legacy refusal preserved authority")
                continue
            }
        }
    }

    /// Unified grok agent-host 2.0.x (verified on 2.0.13 and 2.0.21) acknowledges with
    /// `_meta.modelState`, echoing the applied effort on the current model's entry.
    func testUnifiedModelStateAcknowledgementConfirmsModelAndEffort() {
        let provider = makeProvider()
        let request = provider.makeDirectModelSelectionRequest(sessionID: "s1", baseModelRaw: "grok-4.7", reasoningEffortRaw: "high")
        XCTAssertEqual(
            provider.parseDirectModelSelectionAcknowledgement(modelStateAcknowledgement(current: "grok-4.7", effort: "high"), for: request),
            .confirmed(effortConfirmed: true)
        )
        // A base-only echo has the same strength as the legacy Ok.
        XCTAssertEqual(
            provider.parseDirectModelSelectionAcknowledgement(modelStateAcknowledgement(current: "grok-4.7", effort: nil), for: request),
            .confirmed(effortConfirmed: false)
        )
        // A model-only request never claims effort confirmation.
        let modelOnly = provider.makeDirectModelSelectionRequest(sessionID: "s1", baseModelRaw: "grok-4.7", reasoningEffortRaw: nil)
        XCTAssertEqual(
            provider.parseDirectModelSelectionAcknowledgement(modelStateAcknowledgement(current: "grok-4.7", effort: "high"), for: modelOnly),
            .confirmed(effortConfirmed: false)
        )
    }

    func testUnifiedModelStateMismatchesAreAmbiguous() throws {
        let provider = makeProvider()
        let request = provider.makeDirectModelSelectionRequest(sessionID: "s1", baseModelRaw: "grok-4.7", reasoningEffortRaw: "low")
        guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement(
            modelStateAcknowledgement(current: "grok-4.6", effort: "low"), for: request
        ) else {
            return XCTFail("expected a different current model to be ambiguous")
        }
        guard case let .ambiguous(description) = provider.parseDirectModelSelectionAcknowledgement(
            modelStateAcknowledgement(current: "grok-4.7", effort: "high"), for: request
        ) else {
            return XCTFail("expected a different echoed effort to be ambiguous")
        }
        XCTAssertTrue(description.contains("'high' instead of 'low'"), description)
        var mixed = modelStateAcknowledgement(current: "grok-4.7", effort: "low")
        var mixedMeta = try XCTUnwrap(mixed["_meta"] as? [String: Any])
        mixedMeta["model"] = ["Ok": "grok-4.7"]
        mixed["_meta"] = mixedMeta
        guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement(mixed, for: request) else {
            return XCTFail("expected both acknowledgement shapes at once to be ambiguous")
        }
        // A malformed sibling still makes the reply mixed; it must not fall through to the
        // other shape's confirmation.
        let malformedLegacyValues: [Any] = [NSNull(), "grok-4.7", ["Ok"]]
        for malformed in malformedLegacyValues {
            var mixedMalformed = modelStateAcknowledgement(current: "grok-4.7", effort: "low")
            var meta = try XCTUnwrap(mixedMalformed["_meta"] as? [String: Any])
            meta["model"] = malformed
            mixedMalformed["_meta"] = meta
            guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement(mixedMalformed, for: request) else {
                return XCTFail("expected modelState with malformed model \(malformed) to be ambiguous")
            }
        }
        let legacyWithMalformedState: [String: Any] = ["_meta": ["model": ["Ok": "grok-4.7"], "modelState": NSNull()]]
        guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement(legacyWithMalformedState, for: request) else {
            return XCTFail("expected Ok with malformed modelState to be ambiguous")
        }
        guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement(
            ["_meta": ["modelState": "grok-4.7"]], for: request
        ) else {
            return XCTFail("expected a malformed lone modelState to be ambiguous")
        }
        guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement([:], for: request) else {
            return XCTFail("expected a missing acknowledgement to be ambiguous")
        }
    }

    func testInvalidParamsErrorIsDefinitiveSelectionRejection() throws {
        let provider = makeProvider()
        let error: [String: Any] = ["code": -32602, "message": "Invalid params", "data": "Cannot use this model: x"]
        let rejection = try XCTUnwrap(provider.directModelSelectionRejection(forResponseError: error))
        XCTAssertEqual(rejection.reason, "Cannot use this model: x")
        XCTAssertEqual(rejection.code, -32602)
        for key in error.keys {
            var incomplete = error
            incomplete.removeValue(forKey: key)
            XCTAssertNil(provider.directModelSelectionRejection(forResponseError: incomplete))
        }
        for (key, value) in [("code", -32603 as Any), ("message", "Internal error" as Any)] {
            var other = error
            other[key] = value
            XCTAssertNil(provider.directModelSelectionRejection(forResponseError: other))
        }
    }

    func testUnifiedConflictingOrMalformedModelEntriesCannotConfirmEffort() {
        let provider = makeProvider()
        let request = provider.makeDirectModelSelectionRequest(sessionID: "s1", baseModelRaw: "grok-4.7", reasoningEffortRaw: "low")
        let low: [String: Any] = ["modelId": "grok-4.7", "_meta": ["reasoningEffort": "low"]]
        let high: [String: Any] = ["modelId": "GROK-4.7", "_meta": ["reasoningEffort": "high"]]
        let invalidLists: [Any] = [
            [low, high], [high, low], [high, NSNull()] as [Any], NSNull(), "unavailable",
            [["modelId": "grok-4.7", "_meta": NSNull()]],
            [["modelId": "grok-4.7", "_meta": ["reasoningEffort": NSNull()]]],
            [["modelId": "grok-4.7", "_meta": ["reasoningEffort": " "]]]
        ]
        for list in invalidLists {
            let state: [String: Any] = ["currentModelId": "grok-4.7", "availableModels": list]
            let result: [String: Any] = ["_meta": ["modelState": state]]
            guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement(result, for: request) else {
                XCTFail("A malformed or contradictory model list confirmed the selection: \(list)")
                continue
            }
        }
    }

    func testUnifiedEffortEchoMustMatchExactAdvertisedWireValue() throws {
        let provider = makeProvider()
        _ = try validModels(provider.parseDirectSessionModelSnapshot(from: response(
            sessionID: "alias",
            efforts: standardEfforts + [["id": "maximum", "value": "maximum", "default": false]]
        )))
        let request = provider.makeDirectModelSelectionRequest(sessionID: "alias", baseModelRaw: "grok-4.6", reasoningEffortRaw: "max")
        XCTAssertEqual(
            provider.parseDirectModelSelectionAcknowledgement(modelStateAcknowledgement(current: "grok-4.6", effort: "maximum"), for: request),
            .confirmed(effortConfirmed: true)
        )
        for echoed in ["max", "MAXIMUM", " maximum "] {
            guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement(
                modelStateAcknowledgement(current: "grok-4.6", effort: echoed), for: request
            ) else {
                XCTFail("A different wire value confirmed the selection: \(echoed)")
                continue
            }
        }
    }

    func testRefusalMentionInsideUnrelatedErrorIsAmbiguous() {
        let provider = makeProvider()
        let details: [Any] = [
            "unknown session id: session s1 is not loaded in this process",
            "unknown session id: Cannot use this model: a",
            "Cannot use this model:   ",
            "Cannot use this model today",
            ["message": "Cannot use this model: x"]
        ]
        for detail in details {
            let error: [String: Any] = ["code": -32602, "message": "Invalid params", "data": detail]
            XCTAssertNil(provider.directModelSelectionRejection(forResponseError: error))
        }
    }
}
