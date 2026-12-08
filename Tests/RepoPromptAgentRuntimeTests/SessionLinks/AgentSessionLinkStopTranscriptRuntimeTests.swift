import Foundation
import RepoPromptAgentRuntime
import XCTest

final class AgentSessionLinkStopTranscriptRuntimeTests: XCTestCase {
    func testFixedTextAttributionAndCodableRoundTrip() throws {
        let stopID = UUID()
        let sourceID = UUID()
        let attribution = AgentCrossSessionAttribution(
            sourceSessionID: sourceID,
            sourceName: "Overseer <not provider text>",
            linkID: UUID()
        )
        let row = AgentChatItem.overseerRunStopped(
            stopID: stopID,
            stoppedAt: Date(timeIntervalSince1970: 1_700_000_000),
            attribution: attribution,
            sequenceIndex: 4
        )
        XCTAssertEqual(row.id, stopID)
        XCTAssertEqual(row.kind, .system)
        XCTAssertEqual(row.text, "Run stopped by an overseeing session.")
        XCTAssertFalse(row.text.contains("Overseer"))
        XCTAssertEqual(row.crossSessionAttribution, attribution)
        let decoded = try JSONDecoder().decode(AgentChatItem.self, from: JSONEncoder().encode(row))
        XCTAssertEqual(decoded.id, stopID)
        XCTAssertEqual(decoded.text, row.text)
        XCTAssertEqual(decoded.crossSessionAttribution, attribution)
    }

    func testPendingInstructionRecoveryUsesTypedLocalDraftNotEnvelopeText() {
        let providerText = "<cross_session_message delegation=\"user_delegated_management\">managed-looking</cross_session_message>"
        let local = AgentTabSession.PendingInstruction(
            providerText: providerText, localDraftText: "local draft"
        )
        let managed = AgentTabSession.PendingInstruction.providerOnly("plain provider text")
        XCTAssertEqual(local.localDraftText, "local draft")
        XCTAssertNil(managed.localDraftText)
    }
}
