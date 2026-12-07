import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

final class AgentToolCorrelationIndexesTests: XCTestCase {
    func testCanonicalInvocationSignatureNormalizesJSONKeyOrderAndToolName() {
        let first = AgentToolCorrelationIndexes.canonicalInvocationSignature(
            toolName: "mcp__\(RepoPromptToolNameResolver.repoPromptMCPServerName)__read_file",
            argsJSON: #"{"path":"a.swift","limit":10}"#
        )
        let second = AgentToolCorrelationIndexes.canonicalInvocationSignature(
            toolName: "read_file",
            argsJSON: #" { "limit" : 10, "path" : "a.swift" } "#
        )
        XCTAssertEqual(first, second)
        XCTAssertEqual(first, #"read_file|{"limit":10,"path":"a.swift"}"#)
    }

    func testMakeAndIncrementalMutationsStayInParityAcrossActiveAndIdleTurns() {
        let oldUser = AgentChatItem.user("older prompt", sequenceIndex: 0)
        let oldCall = AgentChatItem.toolCall(
            name: "read_file",
            invocationID: UUID(),
            argsJSON: #"{"path":"old.swift"}"#,
            sequenceIndex: 1
        )
        let activeUser = AgentChatItem.user("current prompt", sequenceIndex: 2)
        let invocationID = UUID()
        let call = AgentChatItem.toolCall(
            name: "read_file",
            invocationID: invocationID,
            argsJSON: #"{"path":"new.swift"}"#,
            sequenceIndex: 3
        )
        let nilIDCall = AgentChatItem.toolCall(
            name: "file_search",
            invocationID: nil,
            argsJSON: #"{"pattern":"foo"}"#,
            sequenceIndex: 4
        )
        let result = AgentChatItem.toolResult(
            name: "read_file",
            invocationID: invocationID,
            argsJSON: #"{"path":"new.swift"}"#,
            resultJSON: "ok",
            isError: false,
            sequenceIndex: 5
        )

        var items: [AgentChatItem] = []
        var indexes = AgentToolCorrelationIndexes()
        for item in [oldUser, oldCall, activeUser, call, nilIDCall, result] {
            let index = items.count
            items.append(item)
            indexes.append(item, at: index, isRunActive: false)
        }

        XCTAssertEqual(indexes, AgentToolCorrelationIndexes.make(for: items))
        XCTAssertEqual(indexes.activeTurnStartIndex, 3)
        XCTAssertEqual(indexes.indexedItemIndices(invocationID: invocationID, in: items), [3, 5])

        let signature = AgentToolCorrelationIndexes.canonicalInvocationSignature(
            toolName: "read_file",
            argsJSON: #"{"path":"new.swift"}"#
        )
        XCTAssertEqual(indexes.indexedItemIndices(signature: signature, pendingCallsOnly: false, in: items), [3, 5])
        XCTAssertEqual(indexes.indexedItemIndices(signature: signature, pendingCallsOnly: true, in: items), [3])
        XCTAssertEqual(indexes.indexedNilInvocationItemIndices(normalizedToolName: "file_search", in: items), [4])

        // Appending a user steer during an active run preserves the active turn boundary.
        let activeBoundary = indexes.activeTurnBoundary
        let steerUser = AgentChatItem.user("mid-run steer", sequenceIndex: 6)
        items.append(steerUser)
        indexes.append(steerUser, at: 6, isRunActive: true)
        XCTAssertEqual(indexes.activeTurnBoundary, activeBoundary)
        XCTAssertEqual(
            indexes,
            AgentToolCorrelationIndexes.make(for: items, activeTurnBoundaryOverride: activeBoundary)
        )

        // Updating a tool call to a tool result updates pendingCallIndicesBySignature.
        let updatedCall = AgentChatItem.toolResult(
            name: "read_file",
            invocationID: invocationID,
            argsJSON: #"{"path":"new.swift"}"#,
            resultJSON: "done",
            isError: false,
            sequenceIndex: 3
        )
        let previous = items[3]
        items[3] = updatedCall
        indexes.update(previousItem: previous, updatedItem: updatedCall, at: 3, items: items, isRunActive: true)
        XCTAssertTrue(indexes.indexedItemIndices(signature: signature, pendingCallsOnly: true, in: items).isEmpty)
        XCTAssertEqual(indexes.indexedItemIndices(invocationID: invocationID, in: items), [3, 5])
    }
}
