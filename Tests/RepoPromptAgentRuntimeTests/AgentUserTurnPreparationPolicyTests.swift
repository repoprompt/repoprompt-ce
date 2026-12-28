import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

final class AgentUserTurnPreparationPolicyTests: XCTestCase {
    func testExtractSlashSkillTokensRequiresLeadingSlashAndSupportsSkillPrefix() {
        let plain = AgentUserTurnPreparationPolicy.extractSlashSkillTokens(from: "  /review check auth")
        XCTAssertEqual(plain.count, 1)
        XCTAssertEqual(plain[0].name, "review")
        XCTAssertEqual(("  /review check auth" as NSString).substring(with: plain[0].argumentsRange), " check auth")

        let prefixed = AgentUserTurnPreparationPolicy.extractSlashSkillTokens(from: "/skill:compact now")
        XCTAssertEqual(prefixed.count, 1)
        XCTAssertEqual(prefixed[0].name, "skill:compact")

        XCTAssertTrue(AgentUserTurnPreparationPolicy.extractSlashSkillTokens(from: "look at /Sources/App.swift").isEmpty)
        XCTAssertTrue(AgentUserTurnPreparationPolicy.extractSlashSkillTokens(from: "/bad:prefix").isEmpty)
    }

    func testExtractTaggedPathsAndEscapeRoundTrip() {
        let escaped = AgentUserTurnPreparationPolicy.escapePathForAtCommand("Sources/My File (1):v2.swift")
        XCTAssertEqual(escaped, #"Sources/My\ File\ \(1\)\:v2.swift"#)

        let text = "Check @\(escaped), @Sources/App.swift. Ignore email@example.com, @/abs/path, and @~/home."
        let paths = AgentUserTurnPreparationPolicy.extractTaggedPaths(from: text)
        XCTAssertEqual(paths, ["Sources/My File (1):v2.swift", "Sources/App.swift"])
    }

    func testBubbleTextStripsActiveSlashPrefixAndFallsBackForAttachments() {
        let tokens = AgentUserTurnPreparationPolicy.extractSlashSkillTokens(from: "/review inspect PR")
        let stripped = AgentUserTurnPreparationPolicy.bubbleText(
            trimmedText: "/review inspect PR",
            repromptedText: nil,
            activeWorkflowDisplayName: "/review",
            attachmentCount: 0,
            taggedFileCount: 0,
            firstSlashArgumentsRange: tokens.first?.argumentsRange
        )
        XCTAssertEqual(stripped, "inspect PR")

        // Reprompted text is never stripped.
        let reprompted = AgentUserTurnPreparationPolicy.bubbleText(
            trimmedText: "/review rewritten",
            repromptedText: "/review rewritten",
            activeWorkflowDisplayName: "/review",
            attachmentCount: 0,
            taggedFileCount: 0,
            firstSlashArgumentsRange: tokens.first?.argumentsRange
        )
        XCTAssertEqual(reprompted, "/review rewritten")

        XCTAssertEqual(
            AgentUserTurnPreparationPolicy.bubbleText(
                trimmedText: "",
                repromptedText: nil,
                activeWorkflowDisplayName: nil,
                attachmentCount: 2,
                taggedFileCount: 0,
                firstSlashArgumentsRange: nil
            ),
            "Sent 2 attachments"
        )
        XCTAssertEqual(
            AgentUserTurnPreparationPolicy.bubbleText(
                trimmedText: "",
                repromptedText: nil,
                activeWorkflowDisplayName: nil,
                attachmentCount: 0,
                taggedFileCount: 1,
                firstSlashArgumentsRange: nil
            ),
            "Included 1 file"
        )
    }

    func testValidateNativeSlashPreconditionsAndSlashSkillUsage() {
        XCTAssertNotNil(AgentUserTurnPreparationPolicy.validateNativeSlashPreconditions(
            commandRawValue: "computer-use",
            isUserTurnWrapper: true,
            isCompact: false,
            isComputerUse: true,
            argumentsText: "",
            hasAttachmentsOrTaggedFiles: false,
            hasActiveWorkflow: true
        ))
        XCTAssertTrue(
            AgentUserTurnPreparationPolicy.validateNativeSlashPreconditions(
                commandRawValue: "computer-use",
                isUserTurnWrapper: true,
                isCompact: false,
                isComputerUse: true,
                argumentsText: "",
                hasAttachmentsOrTaggedFiles: true,
                hasActiveWorkflow: false
            )?.hasSuffix("yet.") == true
        )
        XCTAssertNotNil(AgentUserTurnPreparationPolicy.validateNativeSlashPreconditions(
            commandRawValue: "compact",
            isUserTurnWrapper: false,
            isCompact: true,
            isComputerUse: false,
            argumentsText: "extra",
            hasAttachmentsOrTaggedFiles: false,
            hasActiveWorkflow: false
        ))
        XCTAssertNil(AgentUserTurnPreparationPolicy.validateNativeSlashPreconditions(
            commandRawValue: "compact",
            isUserTurnWrapper: false,
            isCompact: true,
            isComputerUse: false,
            argumentsText: "",
            hasAttachmentsOrTaggedFiles: false,
            hasActiveWorkflow: false
        ))

        XCTAssertNil(AgentUserTurnPreparationPolicy.validateSlashSkillUsage(invocationCount: 0, hasActiveWorkflow: true))
        XCTAssertNil(AgentUserTurnPreparationPolicy.validateSlashSkillUsage(invocationCount: 1, hasActiveWorkflow: false))
        XCTAssertNotNil(AgentUserTurnPreparationPolicy.validateSlashSkillUsage(invocationCount: 2, hasActiveWorkflow: false))
        XCTAssertNotNil(AgentUserTurnPreparationPolicy.validateSlashSkillUsage(invocationCount: 1, hasActiveWorkflow: true))
    }

    func testRenderProviderMessageAndSignalTimingAndDefaultAudit() {
        let attachment = AgentFileAttachment(
            source: .localFile(path: "/tmp/my shot.png"),
            fileName: "shot.png"
        )
        let claudeMessage = AgentUserTurnPreparationPolicy.renderProviderMessage(
            text: "look",
            attachments: [attachment],
            agent: .claudeCode
        )
        XCTAssertEqual(claudeMessage, "@/tmp/my\\ shot.png\n\nlook")

        let codexMessage = AgentUserTurnPreparationPolicy.renderProviderMessage(
            text: "look",
            attachments: [attachment],
            agent: .codexExec
        )
        XCTAssertEqual(codexMessage, "look\n\n\(AgentUserTurnPreparationPolicy.attachmentPathNoteHeader)\n- /tmp/my shot.png")

        XCTAssertEqual(
            AgentUserTurnPreparationPolicy.mcpActiveInstructionDeliverySignalTiming(
                activeSteeringRoute: .claudeNativeInterrupt,
                selectedAgent: .claudeCode
            ),
            .afterProviderSend
        )
        XCTAssertEqual(
            AgentUserTurnPreparationPolicy.mcpActiveInstructionDeliverySignalTiming(
                activeSteeringRoute: nil,
                selectedAgent: .codexExec
            ),
            .afterProviderSend
        )
        XCTAssertEqual(
            AgentUserTurnPreparationPolicy.mcpActiveInstructionDeliverySignalTiming(
                activeSteeringRoute: nil,
                selectedAgent: .claudeCode
            ),
            .afterOptimisticSubmit
        )

        let audit = AgentUserTurnPreparationPolicy.makeAutomationTurnAudit(
            turnID: UUID(),
            createdAt: Date(timeIntervalSinceReferenceDate: 100),
            routerEnabled: true,
            autoEffortEnabled: false,
            routerAudit: nil,
            autoEffortAudit: nil,
            acceptedProviderRaw: AgentProviderKind.codexExec.rawValue,
            acceptedModelRaw: "gpt-5",
            acceptedEffortRaw: "high",
            repromptAudit: nil
        )
        XCTAssertEqual(audit.router.decision, .ineligible)
        XCTAssertEqual(audit.autoEffort.decision, .disabled)
    }
}
