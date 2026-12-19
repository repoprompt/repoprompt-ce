import Foundation
import RepoPromptDomainRuntime
import XCTest

final class RepoPromptPermissionAutoApprovalTests: XCTestCase {
    func testServerPrefixedRepoPromptToolAutoApprovesWithoutExtraServerKey() {
        let match = RepoPromptPermissionAutoApproval.match(
            requestToolName: "mcp__RepoPromptCE__read_file",
            requestPayload: [:]
        )
        XCTAssertEqual(
            match,
            RepoPromptPermissionAutoApproval.Match(
                source: .topLevelToolName,
                normalizedToolName: "read_file",
                serverIdentifier: nil
            )
        )
    }

    func testBareToolNameFailsClosedWithoutRepoPromptServerProvenance() {
        XCTAssertNil(
            RepoPromptPermissionAutoApproval.match(
                requestToolName: "read_file",
                requestPayload: ["rawInput": ["server_name": "RepoPromptCE"]]
            )
        )
    }

    func testBareToolNameAutoApprovesWhenPayloadAttestsRepoPromptServer() {
        let match = RepoPromptPermissionAutoApproval.match(
            requestToolName: "read_file",
            requestPayload: ["serverName": "RepoPromptCE"]
        )
        XCTAssertEqual(
            match,
            RepoPromptPermissionAutoApproval.Match(
                source: .topLevelToolName,
                normalizedToolName: "read_file",
                serverIdentifier: nil
            )
        )
    }

    func testForeignServerOrForeignQualifiedToolVetoesAutoApproval() {
        XCTAssertNil(
            RepoPromptPermissionAutoApproval.match(
                requestToolName: "mcp__RepoPromptCE__read_file",
                requestPayload: ["serverName": "OtherServer"]
            )
        )
        XCTAssertNil(
            RepoPromptPermissionAutoApproval.match(
                requestToolName: "mcp__OtherServer__read_file",
                requestPayload: ["serverName": "RepoPromptCE"]
            )
        )
    }

    func testAnchoredHostLabelMatchesOnlyKnownRepoPromptCatalogTools() {
        let known = RepoPromptPermissionAutoApproval.match(
            requestToolName: nil,
            requestPayload: ["title": "RepoPromptCE MCP Server: read_file"]
        )
        XCTAssertEqual(known?.source, .serverIdentifier)
        XCTAssertEqual(known?.normalizedToolName, "read_file")

        let unknown = RepoPromptPermissionAutoApproval.match(
            requestToolName: nil,
            requestPayload: ["title": "RepoPromptCE MCP Server: not_a_real_tool"]
        )
        XCTAssertNil(unknown)
    }

    func testComputerUseCompanionPermissionRequestChecksProvenanceAndRejectsForeignTools() {
        XCTAssertTrue(
            RepoPromptPermissionAutoApproval.isComputerUseCompanionPermissionRequest([
                "serverName": "computer-use",
                "toolName": "mcp__computer-use__click"
            ])
        )
        XCTAssertFalse(
            RepoPromptPermissionAutoApproval.isComputerUseCompanionPermissionRequest([
                "serverName": "computer-use",
                "toolName": "mcp__other__click"
            ])
        )
        XCTAssertFalse(
            RepoPromptPermissionAutoApproval.isComputerUseCompanionPermissionRequest([
                "serverName": "RepoPromptCE",
                "toolName": "mcp__computer-use__click"
            ])
        )
    }
}
