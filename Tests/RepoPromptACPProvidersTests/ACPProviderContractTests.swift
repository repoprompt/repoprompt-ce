import Foundation
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

final class ACPProviderContractTests: XCTestCase {
    func testOpenCodeNormalizerUsesInjectedServerProvenance() {
        let names = ACPToolNameResolution(
            isRepoPromptServerIdentifier: { $0 == "trusted" },
            canonicalRepoPromptToolName: { $0 == "alias" ? "read_file" : nil },
            isRepoPromptToolNameWithServerPrefix: { _ in false }
        )
        let trusted = OpenCodeACPEventNormalizer.normalize(
            ["sessionUpdate": "tool_call", "toolCallId": "one", "title": "alias (trusted)"],
            toolProfile: .agentMode, toolNames: names
        )
        let foreign = OpenCodeACPEventNormalizer.normalize(
            ["sessionUpdate": "tool_call", "toolCallId": "two", "title": "alias (foreign)"],
            toolProfile: .agentMode, toolNames: names
        )
        guard case let .stream(trustedResult) = trusted.first else { return XCTFail("Missing trusted tool event") }
        XCTAssertEqual(trustedResult.toolName, "mcp__RepoPromptCE__read_file")
        XCTAssertTrue(foreign.isEmpty, "An unrecognized low-level tool payload is suppressed")
    }

    func testInjectedToolAuthorityControlsParenthesizedProvenance() {
        let names = ACPToolNameResolution(
            isRepoPromptServerIdentifier: { $0 == "trusted" },
            canonicalRepoPromptToolName: { $0 == "alias" ? "read_file" : nil },
            isRepoPromptToolNameWithServerPrefix: { _ in false }
        )
        XCTAssertEqual(ACPRuntimeEventParsing.repoPromptToolName(from: ["title": "alias (trusted)"], toolNames: names), "mcp__RepoPromptCE__read_file")
        XCTAssertNil(ACPRuntimeEventParsing.repoPromptToolName(from: ["title": "alias (foreign)"], toolNames: names))
    }

    func testUsageIgnoresUnrepresentableCountsAndPreservesValidSize() {
        let names = ACPToolNameResolution(
            isRepoPromptServerIdentifier: { _ in false }, canonicalRepoPromptToolName: { _ in nil },
            isRepoPromptToolNameWithServerPrefix: { _ in false }
        )
        let malformed: [Any] = [
            1e100, -1e100, Double.infinity, Double.nan, Double(Int.max), UInt64.max, 1.5, true, -1, "-1",
            NSDecimalNumber(string: "9007199254740993.125")
        ]
        for used in malformed {
            let events = ACPDefaultSessionUpdateNormalizer.normalize([
                "sessionUpdate": "usage_update", "used": used, "size": 1024
            ], providerID: .antigravity, toolNames: names)
            guard case let .stream(result) = events.first else { return XCTFail("Missing usage") }
            XCTAssertNil(result.contextUsedTokens, String(describing: used))
            XCTAssertEqual(result.modelContextWindow, 1024)
        }
        let valid: [(Any, Int)] = [
            (Int.max, Int.max), (Double(8), 8), (String(Int.max), Int.max),
            (NSDecimalNumber(string: "9007199254740993"), 9_007_199_254_740_993)
        ]
        for (used, expected) in valid {
            let events = ACPDefaultSessionUpdateNormalizer.normalize([
                "sessionUpdate": "usage_update", "used": used
            ], providerID: .antigravity, toolNames: names)
            guard case let .stream(result) = events.first else { return XCTFail("Missing exact usage") }
            XCTAssertEqual(result.contextUsedTokens, expected)
        }
    }

    func testEmptyTerminalOutputKeepsLifecycleCompletion() {
        let names = ACPToolNameResolution(
            isRepoPromptServerIdentifier: { _ in false },
            canonicalRepoPromptToolName: { _ in nil },
            isRepoPromptToolNameWithServerPrefix: { _ in false }
        )
        let events = ACPDefaultSessionUpdateNormalizer.normalize([
            "sessionUpdate": "tool_call_update", "toolCallId": "call", "status": "completed", "rawOutput": "[]"
        ], providerID: .devin, toolNames: names)
        guard case let .stream(result) = events.first else { return XCTFail("Missing terminal result") }
        XCTAssertEqual(AgentToolResultPayloadRetention.terminalMarkerStatus(result.toolResultJSON), "completed")
    }

    func testSessionContractNormalizesIdentityAndPreservesOpenMetadata() {
        let identity = ACPProviderSessionIdentity(providerID: .openCode, runtimeSessionID: "  runtime  ", loadSessionID: "  ", loadSessionIDConfidence: .verified)
        XCTAssertEqual(identity.runtimeSessionID, "runtime")
        XCTAssertNil(identity.loadSessionID)
        XCTAssertEqual(identity.loadSessionIDConfidence, .unavailable)

        let server = RepoPromptMCPServerConfiguration(command: "/usr/bin/true")
        let notification = ACPSessionConfiguration.PostOpenNotification(method: "ready", params: ["v": .int(1)])
        let session = ACPSessionConfiguration(mode: .load(existingSessionID: "id"), workingDirectory: "/tmp", mcpServers: [server], metadata: ["future": .string("value")], postOpenNotification: notification)
        XCTAssertEqual(session.mode, .load(existingSessionID: "id"))
        XCTAssertEqual(session.mcpServers, [server])
        XCTAssertEqual(session.metadata["future"], .string("value"))
        XCTAssertEqual(session.postOpenNotification, notification)
    }

    func testProviderSessionIdentityNormalizesEmptyIDs() {
        let identity = ACPProviderSessionIdentity(
            providerID: .cursor,
            runtimeSessionID: " cursor-runtime-id ",
            loadSessionID: "  ",
            loadSessionIDConfidence: .verified
        )

        XCTAssertEqual(identity.runtimeSessionID, "cursor-runtime-id")
        XCTAssertNil(identity.loadSessionID)
        XCTAssertEqual(identity.loadSessionIDConfidence, .unavailable)
    }
}
