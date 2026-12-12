import RepoPromptAIContracts
import XCTest
@_spi(TestSupport) @testable import RepoPromptApp

final class CodexDiscoveredEffortTests: XCTestCase {
    func testParsingUsesOneDiscoverySnapshotForIdentityAndEffort() {
        var reads = 0
        func loadRecords() -> [CodexDynamicModelRecord] {
            reads += 1
            return reads == 1 ? [record("gpt-future", efforts: ["max"])] : []
        }
        let selection = CodexModelSpecifier(raw: "gpt-future-max", discoveredRecords: loadRecords())
        XCTAssertEqual(selection.appServerModelParam, "gpt-future")
        XCTAssertEqual(selection.appServerEffortParam, "max")
        XCTAssertEqual(reads, 1)
    }

    func testStructuredSpeedCatalogWinsAndLegacyCatalogStillWorks() {
        XCTAssertEqual(CodexServiceTierVariantCatalog.advertisedTiers(from: [
            "serviceTiers": [["id": "ultrafast", "name": "Ultrafast", "description": "Account access"]],
            "additionalSpeedTiers": ["fast"]
        ]), [.init(id: "ultrafast", name: "Ultrafast", description: "Account access")])
        XCTAssertTrue(CodexServiceTierVariantCatalog.advertisedTiers(from: [
            "serviceTiers": [[String: Any]](), "additionalSpeedTiers": ["ultrafast"]
        ]).isEmpty)
        XCTAssertEqual(CodexServiceTierVariantCatalog.advertisedTiers(from: [
            "additionalSpeedTiers": ["ultrafast"]
        ]).map(\.id), ["ultrafast"])
        XCTAssertTrue(CodexServiceTierVariantCatalog.advertisedTiers(from: [:]).isEmpty)
    }

    func testUltrafastAppearsOnlyAfterCapabilityRefreshAndPreservesRequestSelection() throws {
        let tier = CodexModelServiceTier(id: "ultrafast", name: "Ultrafast", description: "Account speed tier")
        for id in ["gpt-6.2-astra", "gpt-6.2-sol", "gpt-6-astra", "gpt-6.1-sol", "future-model"] {
            let without = CodexDynamicModelRecord(
                id: id, model: id, displayName: id, description: "", isDefault: true,
                supportedReasoningEfforts: [.init(reasoningEffort: "max", description: "")],
                defaultReasoningEffort: "max"
            )
            let with = CodexDynamicModelRecord(
                id: id, model: id, displayName: id, description: "", isDefault: true,
                supportedReasoningEfforts: without.supportedReasoningEfforts,
                defaultReasoningEffort: "max", serviceTiers: [tier]
            )
            XCTAssertFalse(CodexDynamicModelMapper.options(from: [without]).contains { $0.id.contains("ultrafast") })
            let options = CodexDynamicModelMapper.options(from: [with])
            let option = try XCTUnwrap(options.first { $0.id == "\(id)-ultrafast-max" })
            XCTAssertFalse(option.isDefault)
            let selection = CodexModelSpecifier(raw: option.id, discoveredRecords: [with])
            XCTAssertEqual(selection.appServerModelParam, id)
            XCTAssertEqual(selection.appServerEffortParam, "max")
            XCTAssertEqual(selection.appServerServiceTierParam, "ultrafast")
            XCTAssertEqual(selection.cliServiceTierConfigArgs, ["-c", "service_tier=ultrafast"])
            let roundTrip = try JSONDecoder().decode([CodexDynamicModelRecord].self, from: JSONEncoder().encode([with]))
            XCTAssertEqual(roundTrip, [with])
            XCTAssertEqual(CodexDynamicModelMapper.options(from: roundTrip), options)
            XCTAssertFalse(CodexDynamicModelMapper.options(from: [without]).contains { $0.id.contains("ultrafast") })
        }
    }

    func testDiscoveredPickerEffortsBecomeRequestParameters() throws {
        let records = [record("gpt-future", efforts: ["high", "max", "ultra"])]
        let options = CodexDynamicModelMapper.options(from: records)
        XCTAssertEqual(Set(options.map(\.id)), ["gpt-future-high", "gpt-future-max", "gpt-future-ultra"])
        for option in options {
            let effort = try XCTUnwrap(option.reasoningEffort)
            let selection = CodexModelSpecifier(raw: option.id, discoveredRecords: records)
            XCTAssertEqual(selection.appServerModelParam, "gpt-future", option.id)
            XCTAssertEqual(selection.appServerEffortParam, effort.rawValue, option.id)
            XCTAssertEqual(selection.cliModelArgs, ["--model", "gpt-future"], option.id)
            XCTAssertEqual(selection.cliReasoningConfigArgs, ["-c", "model_reasoning_effort=\(effort.rawValue)"], option.id)
        }
    }

    func testSavedGPTEffortsResolveBeforeCodexDiscovery() {
        for id in ["gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.2-astra"] {
            for effort in ["max", "ultra"] {
                let selection = CodexModelSpecifier(raw: "\(id)-\(effort)", discoveredRecords: [])
                XCTAssertEqual(selection.appServerModelParam, id)
                XCTAssertEqual(selection.appServerEffortParam, effort)
            }
        }
    }

    func testAstraPersistentRoundTripsWithoutOverridingExactIDs() {
        let id = "gpt-6.3-astra"
        let records = [record(id, efforts: ["low", "max", "ultra", "persistent"])]
        let options = CodexDynamicModelMapper.options(from: records)
        XCTAssertTrue(options.contains { $0.id == "gpt-6.3-astra-persistent" && $0.reasoningEffort == .persistent })
        for catalog in [records, []] {
            let saved = CodexModelSpecifier(raw: "gpt-6.3-astra-fast-persistent", discoveredRecords: catalog)
            XCTAssertEqual(saved.appServerModelParam, id)
            XCTAssertEqual(saved.appServerEffortParam, "persistent")
            XCTAssertEqual(saved.appServerServiceTierParam, "fast")
        }
        let literal = "gpt-6.3-astra-persistent"
        let collision = records + [record(literal, efforts: ["high"])]
        XCTAssertNil(CodexModelSpecifier(raw: literal, discoveredRecords: collision).reasoningEffort)
        XCTAssertFalse(CodexDynamicModelMapper.options(from: collision).contains { $0.id == literal })
        XCTAssertNil(CodexModelSpecifier(raw: "gpt-6.2-astra-persistent", discoveredRecords: []).reasoningEffort)
    }

    func testOnlyAdvertisedExtendedEffortsAreDecoded() {
        let records = [record("gpt-future", efforts: ["max"])]
        let unsupported = CodexModelSpecifier(raw: "gpt-future-ultra", discoveredRecords: records)
        XCTAssertEqual(unsupported.appServerModelParam, "gpt-future-ultra")
        XCTAssertNil(unsupported.appServerEffortParam)

        let exact = CodexModelSpecifier(
            raw: "gpt-future-max",
            discoveredRecords: records + [record("gpt-future-max", efforts: ["high"])]
        )
        XCTAssertEqual(exact.appServerModelParam, "gpt-future-max")
        XCTAssertNil(exact.appServerEffortParam)
    }

    func testExactAdvertisedIDWinsMapperDisplayAndParsing() {
        let records = [
            record("  GPT-FUTURE  ", efforts: [" MAX ", " ULTRA "]),
            CodexDynamicModelRecord(
                id: " gPt-FuTuRe-MaX ",
                model: "gPt-FuTuRe-MaX",
                displayName: "Literal Max Model",
                description: "",
                isDefault: false
            ),
            CodexDynamicModelRecord(
                id: " gPt-FuTuRe-Ultra ",
                model: "gPt-FuTuRe-Ultra",
                displayName: "Literal Ultra Model",
                description: "",
                isDefault: false
            )
        ]

        let options = CodexDynamicModelMapper.options(from: records)
        XCTAssertEqual(Set(options.map(\.id)), ["GPT-FUTURE", "gPt-FuTuRe-MaX", "gPt-FuTuRe-Ultra"])
        XCTAssertEqual(
            options.first(where: { $0.id == "gPt-FuTuRe-MaX" })?.displayName,
            "Literal Max Model"
        )
        XCTAssertEqual(
            options.first(where: { $0.id == "gPt-FuTuRe-Ultra" })?.displayName,
            "Literal Ultra Model"
        )
        XCTAssertEqual(
            CodexDynamicModelMapper.displayName(forModelID: "  GPT-FUTURE-MAX  ", records: records),
            "Literal Max Model"
        )
        XCTAssertEqual(
            CodexDynamicModelMapper.displayName(forModelID: "  GPT-FUTURE-ULTRA  ", records: records),
            "Literal Ultra Model"
        )

        for raw in ["  GPT-FUTURE-MAX  ", "  GPT-FUTURE-ULTRA  "] {
            let selection = CodexModelSpecifier(raw: raw, discoveredRecords: records)
            XCTAssertEqual(selection.appServerModelParam, raw.trimmingCharacters(in: .whitespacesAndNewlines))
            XCTAssertNil(selection.appServerEffortParam)
        }
    }

    func testParserUsesNormalizedBaseCapabilityRecordID() {
        let records = [record("  GPT-FUTURE  ", efforts: [" MAX "])]
        let selection = CodexModelSpecifier(raw: "gpt-future-max", discoveredRecords: records)
        XCTAssertEqual(selection.appServerModelParam, "gpt-future")
        XCTAssertEqual(selection.appServerEffortParam, "max")
    }

    func testFastCollisionUsesNormalizedAdvertisedID() {
        let records = [record("  GPT-5.5-FAST-MAX  ", efforts: [])]
        XCTAssertNil(
            CodexServiceTierVariantCatalog.fastVariantID(
                baseModelID: "gpt-5.5",
                reasoningEffort: .max,
                discoveredRecords: records
            )
        )
        XCTAssertEqual(
            CodexServiceTierVariantCatalog.fastVariantID(
                baseModelID: "gpt-5.5",
                reasoningEffort: .ultra,
                discoveredRecords: records
            ),
            "gpt-5.5-fast-ultra"
        )
    }

    func testAdvertisedDefaultEffortAndFastVariantAreDecoded() {
        let records = [record("gpt-5.5", efforts: [], defaultEffort: "ultra")]
        let selection = CodexModelSpecifier(raw: "gpt-5.5-fast-ultra", discoveredRecords: records)
        XCTAssertEqual(selection.appServerModelParam, "gpt-5.5")
        XCTAssertEqual(selection.appServerEffortParam, "ultra")
        XCTAssertEqual(selection.appServerServiceTierParam, "fast")
    }

    func testExtendedEffortCollisionKeepsBothAdvertisedModelsSelectable() {
        let records = [record("gpt-future", efforts: ["max"]), record("gpt-future-max", efforts: ["high"])]
        let options = CodexDynamicModelMapper.options(from: records)
        XCTAssertEqual(Set(options.map(\.id)), ["gpt-future", "gpt-future-max-high"])
        for option in options {
            let selection = CodexModelSpecifier(raw: option.id, discoveredRecords: records)
            XCTAssertEqual(selection.appServerModelParam, option.baseID)
            XCTAssertEqual(selection.appServerEffortParam, option.reasoningEffort?.rawValue)
        }
    }

    func testPersistedCapabilityRefreshAndRemovalReachTheParser() throws {
        let suite = "CodexDiscoveredEffortTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for effort in ["max", "ultra"] {
            CodexDynamicModelStore.save([
                .init(
                    id: "gpt-future", model: "gpt-future", displayName: "Future", description: "", isDefault: false,
                    supportedReasoningEfforts: [.init(reasoningEffort: effort, description: "")], defaultReasoningEffort: effort
                )
            ], defaults: defaults)
            let records = CodexDynamicModelStore.load(defaults: defaults)
            let options = CodexDynamicModelMapper.options(from: records)
            XCTAssertEqual(options.map(\.id), ["gpt-future-\(effort)"])
            let selection = CodexModelSpecifier(raw: options.first?.id, discoveredRecords: records)
            XCTAssertEqual(selection.appServerModelParam, "gpt-future")
            XCTAssertEqual(selection.appServerEffortParam, effort)
        }
        defaults.removePersistentDomain(forName: suite)
        XCTAssertTrue(CodexDynamicModelStore.load(defaults: defaults).isEmpty)
    }

    func testFastEffortVariantCannotShadowAnAdvertisedModel() {
        let records = [record("gpt-5.5", efforts: ["max", "ultra"]), record("gpt-5.5-fast-max", efforts: ["high"])]
        XCTAssertNil(CodexServiceTierVariantCatalog.fastVariantID(baseModelID: "gpt-5.5", reasoningEffort: .max, discoveredRecords: records))
        XCTAssertEqual(
            CodexServiceTierVariantCatalog.fastVariantID(baseModelID: "gpt-5.5", reasoningEffort: .ultra, discoveredRecords: records),
            "gpt-5.5-fast-ultra"
        )
        let exact = CodexModelSpecifier(raw: "gpt-5.5-fast-max", discoveredRecords: records)
        XCTAssertEqual(exact.appServerModelParam, "gpt-5.5-fast-max")
        XCTAssertNil(exact.appServerEffortParam)
        XCTAssertNil(exact.appServerServiceTierParam)
    }

    func testPartialDiscoveryRetainsLegacyEffortSelections() {
        let records = [record("gpt-5.6-sol", efforts: ["high"])]
        let selection = CodexModelSpecifier(raw: "gpt-5.6-sol-ultra", discoveredRecords: records)
        XCTAssertEqual(selection.appServerModelParam, "gpt-5.6-sol")
        XCTAssertEqual(selection.appServerEffortParam, "ultra")
    }

    func testMissingDiscoveryRetainsLegacySelections() {
        for (raw, base, effort) in [
            ("gpt-5.6-sol-ultra", "gpt-5.6-sol", "ultra"),
            ("gpt-5.6-luna-max", "gpt-5.6-luna", "max"),
            ("gpt-5.1-codex-max-high", "gpt-5.1-codex-max", "high")
        ] {
            let selection = CodexModelSpecifier(raw: raw, discoveredRecords: [])
            XCTAssertEqual(selection.appServerModelParam, base)
            XCTAssertEqual(selection.appServerEffortParam, effort)
        }
        let base = CodexModelSpecifier(raw: "gpt-5.1-codex-max", discoveredRecords: [])
        XCTAssertEqual(base.appServerModelParam, "gpt-5.1-codex-max")
        XCTAssertNil(base.appServerEffortParam)
    }

    func testCatalogLookupRemainsLazyAtConvenienceAndInterpretationBoundaries() {
        var lookupCount = 0
        func lookup() -> [CodexDynamicModelRecord] {
            lookupCount += 1
            return [record("gpt-future-max", efforts: ["high"])]
        }

        for raw in [nil, "", "  ", " default "] as [String?] {
            XCTAssertNil(CodexModelSpecifier(raw: raw, discoveredRecords: lookup()).baseModel)
            XCTAssertNil(CodexModelSpecifier(raw: raw, catalogRecords: lookup).baseModel)
        }
        XCTAssertNil(CodexServiceTierVariantCatalog.fastVariantID(baseModelID: "", reasoningEffort: .max, discoveredRecords: lookup()))
        XCTAssertEqual(CodexServiceTierVariantCatalog.fastVariantID(baseModelID: "gpt-5.6", reasoningEffort: nil, discoveredRecords: lookup()), "gpt-5.6-fast")
        XCTAssertEqual(lookupCount, 0)

        let exact = CodexModelSpecifier(raw: "gpt-future-max", discoveredRecords: lookup())
        XCTAssertEqual(exact.baseModel, "gpt-future-max")
        XCTAssertNil(exact.reasoningEffort)
        XCTAssertGreaterThan(lookupCount, 0)
    }

    func testExplicitCatalogContextReachesMapperLabelsAndServiceTierInterpretation() {
        let exact = record("gpt-5.6-max", efforts: [])
        // Mapping records and interpretation context are intentionally distinct: the old app
        // entrypoint uses persisted discovery for interpretation, not the mapped input itself.
        let withoutExact = CodexDynamicModelMapper.options(from: [exact], catalogRecords: { [] })
        let withExact = CodexDynamicModelMapper.options(from: [exact], catalogRecords: { [exact] })
        XCTAssertEqual(withoutExact.first?.displayName, "GPT-5.6 Sol Max")
        XCTAssertEqual(withExact.first?.displayName, "GPT-5.6 Max")
        XCTAssertEqual(CodexDynamicModelMapper.displayName(forModelID: exact.id, records: [exact], catalogRecords: { [exact] }), "GPT-5.6 Max")

        let tierID = record("gpt-5.6-fast-max", efforts: [])
        XCTAssertEqual(CodexServiceTierVariantCatalog.serviceTierAwareBaseID(for: tierID.id, catalogRecords: { [] }), "gpt-5.6-fast")
        XCTAssertEqual(CodexServiceTierVariantCatalog.serviceTierAwareBaseID(for: tierID.id, catalogRecords: { [tierID] }), tierID.id)
        XCTAssertNil(CodexServiceTierVariantCatalog.fastVariantID(baseModelID: "gpt-5.6", reasoningEffort: .max, catalogRecords: { [tierID] }))
    }

    private func record(_ id: String, efforts: [String], defaultEffort: String? = nil) -> CodexDynamicModelRecord {
        CodexDynamicModelRecord(
            id: id, model: id, displayName: id, description: "", isDefault: false,
            supportedReasoningEfforts: efforts.map { .init(reasoningEffort: $0, description: "") },
            defaultReasoningEffort: defaultEffort
        )
    }
}
