import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPToolOutput
import XCTest

final class AgentSessionLinkResponseRendererTests: XCTestCase {
    func testToolHelpersNormalizeParseAndSaturateSafely() throws {
        XCTAssertEqual(AgentMCPToolHelpers.normalizedString(.string("  hello \n")), "hello")
        XCTAssertNil(AgentMCPToolHelpers.normalizedString(.string("   \n\t ")))
        XCTAssertEqual(try AgentMCPToolHelpers.requireNonEmptyString(.string(" ok "), name: "field"), "ok")
        XCTAssertThrowsError(try AgentMCPToolHelpers.requireNonEmptyString(.string("  "), name: "field"))

        XCTAssertEqual(AgentMCPToolHelpers.parseBool(.bool(true)), true)
        XCTAssertEqual(AgentMCPToolHelpers.parseBool(.string(" YES ")), true)
        XCTAssertEqual(AgentMCPToolHelpers.parseBool(.string("0")), false)
        XCTAssertEqual(AgentMCPToolHelpers.parseBool(.int(2)), true)
        XCTAssertEqual(AgentMCPToolHelpers.parseBool(.double(0)), false)
        XCTAssertNil(AgentMCPToolHelpers.parseBool(.string("maybe")))
        XCTAssertNil(AgentMCPToolHelpers.parseBool(.null))

        XCTAssertNil(AgentMCPToolHelpers.saturatingInt(fromDouble: .nan))
        XCTAssertNil(AgentMCPToolHelpers.saturatingInt(fromDouble: .infinity))
        XCTAssertEqual(AgentMCPToolHelpers.saturatingInt(fromDouble: 1e300), Int.max)
        XCTAssertEqual(AgentMCPToolHelpers.saturatingInt(fromDouble: -1e300), Int.min)
        XCTAssertEqual(AgentMCPToolHelpers.saturatingInt(fromDouble: -42.9), -42)

        XCTAssertEqual(try AgentMCPToolHelpers.parseTimeoutSeconds(.int(30)), 30)
        XCTAssertEqual(try AgentMCPToolHelpers.parseTimeoutSeconds(.string("12.5")), 12.5)
        XCTAssertNil(try AgentMCPToolHelpers.parseTimeoutSeconds(.null))
        XCTAssertThrowsError(try AgentMCPToolHelpers.parseTimeoutSeconds(.double(-1)))
        XCTAssertThrowsError(try AgentMCPToolHelpers.parseTimeoutSeconds(.double(86401)))

        let epoch = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(AgentMCPToolHelpers.timestamp(epoch), "1970-01-01T00:00:00.000Z")
        XCTAssertEqual(AgentMCPToolHelpers.stringOrNull(nil), .null)
        XCTAssertEqual(AgentMCPToolHelpers.stringOrNull("x"), .string("x"))
    }

    func testPendingInteractionInspectionStripsOptionsForManualOnlyAndTooLarge() throws {
        let interactionID = UUID()
        let option = DomainAgentRunSnapshot.Interaction.Option(
            label: "Allow",
            description: "Allow once"
        )
        let field = DomainAgentRunSnapshot.Interaction.Field(
            id: "secret",
            header: "Token",
            prompt: "Enter token",
            context: nil,
            isSecret: true,
            allowsOther: false,
            allowsMultiple: false,
            allowsCustom: false,
            emitAllowsOther: false,
            options: [option]
        )
        let interaction = DomainAgentRunSnapshot.Interaction(
            id: interactionID,
            kind: .approval,
            responseType: .decision,
            title: "Approve",
            prompt: "Confirm action",
            context: nil,
            allowsMultiple: false,
            options: [option],
            fields: [field],
            details: []
        )

        let manualOnly = AgentSessionLinkPendingInteractionInspection(
            interaction: interaction,
            manualOnlyReason: .instructionPrompt
        )
        let projected = try XCTUnwrap(manualOnly.projectedObject())
        XCTAssertEqual(projected["interaction_id"], .string(interactionID.uuidString))
        XCTAssertEqual(projected["respondable"], .bool(false))
        XCTAssertEqual(projected["manual_only_reason"], .string("instruction_prompt"))
        XCTAssertEqual(projected["options"], .array([]))
        XCTAssertEqual(projected["note"], .string(AgentSessionLinkPendingInteractionInspection.instructionWaitNote))
        if case let .array(fields)? = projected["fields"], case let .object(firstField)? = fields.first {
            XCTAssertEqual(firstField["options"], .array([]))
        } else {
            XCTFail("Expected field array with stripped options")
        }

        let tooLarge = AgentSessionLinkPendingInteractionInspection.tooLarge(interaction)
        let stub = try XCTUnwrap(tooLarge.projectedObject())
        XCTAssertEqual(stub["interaction_id"], .string(interactionID.uuidString))
        XCTAssertEqual(stub["kind"], .string(interaction.kind.rawValue))
        XCTAssertEqual(stub["respondable"], .bool(false))
        XCTAssertEqual(stub["manual_only_reason"], .string("too_large"))
        XCTAssertNil(stub["prompt"])
        XCTAssertTrue(tooLarge.exceedsPromptLimit)
    }

    func testResponseRendererRejectionsRecoveryAndUnavailableTargets() {
        let sessionID = UUID()
        let denied = AgentSessionLinkResponseRenderer.managementNotGrantedValue(targetSessionID: sessionID)
        XCTAssertEqual(denied.objectValue?["result"], .string("management_not_granted"))
        XCTAssertEqual(denied.objectValue?["managed"], .bool(false))
        XCTAssertEqual(denied.objectValue?["applied"], .bool(false))

        let compactInProgress = AgentSessionLinkResponseRenderer.compactRejectedValue(
            .sendAlreadyInProgress,
            targetSessionID: sessionID
        )
        XCTAssertEqual(compactInProgress.objectValue?["result"], .string("compaction_in_progress"))
        XCTAssertEqual(compactInProgress.objectValue?["accepted"], .bool(false))
        XCTAssertEqual(compactInProgress.objectValue?["retryable"], .bool(true))

        let ledgerExhausted = AgentSessionLinkResponseRenderer.sendRejectedValue(
            .deliveryLedgerExhausted,
            targetSessionID: sessionID
        )
        XCTAssertEqual(ledgerExhausted.objectValue?["result"], .string("delivery_ledger_exhausted"))
        XCTAssertEqual(ledgerExhausted.objectValue?["delivered"], .bool(false))
        XCTAssertEqual(ledgerExhausted.objectValue?["retryable"], .bool(false))

        let recovery = AgentSessionLinkResponseRenderer.waitCursorRecoveryValue(sessionID: sessionID)
        XCTAssertEqual(recovery.objectValue?["result"], .string("cursor_expired"))
        XCTAssertEqual(recovery.objectValue?["retryable"], .bool(true))
        XCTAssertEqual(recovery.objectValue?["notice"], .string(AgentSessionLinkResponseRenderer.untrustedContentNotice))
        XCTAssertEqual(
            recovery.objectValue?["next_call"]?.objectValue?["arguments"]?.objectValue?["op"],
            .string("poll")
        )

        let droppedID = UUID()
        let enriched = AgentSessionLinkResponseRenderer.addUnavailableWaitTargets(
            [droppedID],
            to: .object(["result": .string("changed")])
        )
        XCTAssertEqual(
            enriched.objectValue?["unavailable_session_ids"],
            .array([.string(droppedID.uuidString)])
        )
        XCTAssertNotNil(enriched.objectValue?["detail"]?.stringValue)
    }

    func testModelParameterSupportRejectsNonACPAndDuplicateConfigIDs() {
        let noLookup: (String) -> ACPModelParameterSet? = { _ in
            XCTFail("Rejected requests must not consult Cursor metadata")
            return nil
        }
        let high: Value = .object(["config_id": .string("reasoning"), "value": .string("high")])
        let low: Value = .object(["config_id": .string("reasoning"), "value": .string("low")])
        XCTAssertThrowsError(try AgentMCPModelParameterSupport.resolve(
            value: .array([high]),
            agent: .codexExec,
            modelRaw: "gpt-5",
            cursorParameterSet: noLookup
        )) { error in
            guard case let MCPError.invalidParams(message) = error else { return XCTFail("Unexpected error \(error)") }
            XCTAssertEqual(message, "model_parameters are supported only for ACP models.")
        }
        XCTAssertThrowsError(try AgentMCPModelParameterSupport.resolve(
            value: .array([high, low]),
            agent: .cursor,
            modelRaw: "default",
            cursorParameterSet: noLookup
        )) { error in
            guard case let MCPError.invalidParams(message) = error else { return XCTFail("Unexpected error \(error)") }
            XCTAssertEqual(message, "model_parameters contains duplicate config_id 'reasoning'.")
        }
        XCTAssertTrue(AgentMCPModelParameterSupport.definitions(
            agent: .claudeCode,
            modelRaw: "sonnet",
            cursorParameterSet: noLookup
        ).isEmpty)
    }
}
