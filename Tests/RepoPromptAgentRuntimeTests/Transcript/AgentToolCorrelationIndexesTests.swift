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

    func testUpdateFastPathsStayInExactParityWithFullRebuild() {
        let user = AgentChatItem.user("prompt", sequenceIndex: 0)
        let firstID = UUID()
        let secondID = UUID()
        let initialCall = AgentChatItem.toolCall(
            name: "read_file",
            invocationID: nil,
            argsJSON: #"{"path":"a.swift"}"#,
            sequenceIndex: 1
        )
        var items = [user, initialCall]
        var indexes = AgentToolCorrelationIndexes.make(for: items)
        let boundary = indexes.activeTurnBoundary

        // 1. Same-kind metadata/result update keeps indexes identical without re-hashing.
        var streamingCall = items[1]
        streamingCall.text = "running..."
        let prev1 = items[1]
        items[1] = streamingCall
        indexes.update(previousItem: prev1, updatedItem: streamingCall, at: 1, items: items, isRunActive: true)
        XCTAssertEqual(indexes, AgentToolCorrelationIndexes.make(for: items, activeTurnBoundaryOverride: boundary))

        // 2. .toolCall (nil ID) -> .toolResult (assigned ID) with same name/args.
        var completed = items[1]
        completed.kind = .toolResult
        completed.toolInvocationID = firstID
        completed.toolResultJSON = #"{"ok":true}"#
        let prev2 = items[1]
        items[1] = completed
        indexes.update(previousItem: prev2, updatedItem: completed, at: 1, items: items, isRunActive: true)
        XCTAssertEqual(indexes, AgentToolCorrelationIndexes.make(for: items, activeTurnBoundaryOverride: boundary))
        XCTAssertEqual(indexes.indexedItemIndices(invocationID: firstID, in: items), [1])
        XCTAssertTrue(indexes.indexedNilInvocationItemIndices(normalizedToolName: "read_file", in: items).isEmpty)

        // 3. Invocation ID reassignment with same kind/name/args.
        var reassigned = items[1]
        reassigned.toolInvocationID = secondID
        let prev3 = items[1]
        items[1] = reassigned
        indexes.update(previousItem: prev3, updatedItem: reassigned, at: 1, items: items, isRunActive: true)
        XCTAssertEqual(indexes, AgentToolCorrelationIndexes.make(for: items, activeTurnBoundaryOverride: boundary))
        XCTAssertTrue(indexes.indexedItemIndices(invocationID: firstID, in: items).isEmpty)
        XCTAssertEqual(indexes.indexedItemIndices(invocationID: secondID, in: items), [1])

        // 4. Args JSON change falls back to full signature remove + add.
        var mutatedArgs = items[1]
        mutatedArgs.toolArgsJSON = #"{"path":"b.swift"}"#
        let prev4 = items[1]
        items[1] = mutatedArgs
        indexes.update(previousItem: prev4, updatedItem: mutatedArgs, at: 1, items: items, isRunActive: true)
        XCTAssertEqual(indexes, AgentToolCorrelationIndexes.make(for: items, activeTurnBoundaryOverride: boundary))
    }
}
