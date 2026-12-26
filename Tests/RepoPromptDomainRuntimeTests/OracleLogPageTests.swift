import Foundation
import MCP
@testable import RepoPromptDomainRuntime
import XCTest

final class OracleLogPageTests: XCTestCase {
    func testPureUTF8SlicingReconstructsEdgeCasePayloadsByteForByteWithinEnvelopeBounds() throws {
        let chatID = UUID()
        let rowID = UUID()
        let fixtures: [(name: String, text: String, maxBytes: Int?)] = [
            ("combining-and-zwj", "  e\u{0301}👨‍👩‍👧‍👦🇺🇸\r\n  leading/trailing\t  \n", 4),
            ("crlf-and-whitespace", "\r\n   line 1\r\n\tline 2   \r\n\r\n", 8),
            ("single-huge-line-50k", String(repeating: "a", count: 50_000), nil),
            ("quotes-48k", String(repeating: "\"", count: 12_000), nil),
            ("nuls-and-controls", String(repeating: "\0\u{0001}\u{001F}", count: 4_000), nil),
            ("slashes-and-fences", String(repeating: "```swift\nlet p = \"a/b/c\"\n```\n", count: 400), nil),
            ("four-byte-emoji-min-cap", String(repeating: "🚀", count: 40), 4),
            ("empty-string", "", nil)
        ]

        for fixture in fixtures {
            let locator = OracleLogPage.makeAppStandaloneRowLocator(
                chatID: chatID, rowID: rowID, role: .assistant, text: fixture.text
            )
            let expectedBytes = Data(fixture.text.utf8)
            var reconstructed = Data()
            var offset = 0
            var pages = 0

            while true {
                let requestedMax = fixture.maxBytes ?? OracleLogPage.defaultMaxBytes
                let response = try OracleLogPage.sliceBody(
                    text: fixture.text,
                    locator: locator,
                    role: .assistant,
                    source: .text,
                    outcome: "completed",
                    offset: offset,
                    maxBytes: requestedMax,
                    explicitMaxBytes: fixture.maxBytes != nil,
                    baseFields: [
                        "chat_id": .string(chatID.uuidString),
                        "context_id": .string(UUID().uuidString),
                        "agent_session_id": .string(UUID().uuidString),
                        "agent_run_id": .string(UUID().uuidString)
                    ],
                    nextActionBaseArguments: [
                        "op": .string("read"),
                        "chat_id": .string(chatID.uuidString)
                    ]
                )
                let compact = OracleLogPage.encodeCompactJSON(.object(response))
                let encodedStringBytes = OracleLogPage.encodedJSONStringByteCount(compact)
                XCTAssertLessThanOrEqual(
                    encodedStringBytes,
                    OracleLogPage.maxEncodedJSONStringBytes,
                    "\(fixture.name) page \(pages) exceeded 8192 B JSON string bound (\(encodedStringBytes))"
                )
                // Verify full single-block JSON-RPC response framing stays under 9,216 bytes.
                let rpcEnvelope: [String: Value] = [
                    "jsonrpc": .string("2.0"),
                    "id": .string(UUID().uuidString),
                    "result": .object([
                        "content": .array([.object(["type": .string("text"), "text": .string(compact)])]),
                        "isError": .bool(false)
                    ])
                ]
                let rpcData = try JSONEncoder().encode(Value.object(rpcEnvelope))
                XCTAssertLessThan(
                    rpcData.count,
                    OracleLogPage.maxMCPResponseEnvelopeBytes,
                    "\(fixture.name) page \(pages) exceeded 9216 B MCP envelope (\(rpcData.count))"
                )

                // Verify next_action sorts before page and text in compact JSON.
                let nextActionRange = try XCTUnwrap(compact.range(of: "\"next_action\":"))
                let textRange = try XCTUnwrap(compact.range(of: "\"text\":"))
                XCTAssertLessThan(nextActionRange.lowerBound, textRange.lowerBound, fixture.name)

                let pageObj = try XCTUnwrap(response["page"]?.objectValue)
                let sliceText = try XCTUnwrap(response["text"]?.stringValue)
                let returnedBytes = try XCTUnwrap(pageObj["returned_bytes"]?.intValue)
                let totalBytes = try XCTUnwrap(pageObj["total_bytes"]?.intValue)
                XCTAssertEqual(pageObj["id"]?.stringValue, locator.rawValue)
                XCTAssertEqual(pageObj["offset"]?.intValue, offset)
                XCTAssertEqual(totalBytes, expectedBytes.count)
                XCTAssertEqual(sliceText.utf8.count, returnedBytes)
                XCTAssertLessThanOrEqual(returnedBytes, requestedMax)

                reconstructed.append(contentsOf: sliceText.utf8)
                pages += 1

                if response["next_action"] == .null {
                    XCTAssertEqual(offset + returnedBytes, totalBytes, "\(fixture.name): null next_action only allowed at exact EOF")
                    break
                } else {
                    XCTAssertGreaterThan(returnedBytes, 0, "\(fixture.name): non-EOF page must advance")
                    XCTAssertLessThan(offset + returnedBytes, totalBytes)
                    let nextArgs = try XCTUnwrap(response["next_action"]?.objectValue?["arguments"]?.objectValue)
                    let nextPage = try XCTUnwrap(nextArgs["page"]?.objectValue)
                    XCTAssertEqual(nextPage["id"]?.stringValue, locator.rawValue)
                    XCTAssertEqual(nextPage["offset"]?.intValue, offset + returnedBytes)
                    if let expectedCap = fixture.maxBytes {
                        XCTAssertEqual(nextPage["max_bytes"]?.intValue, expectedCap)
                    } else {
                        XCTAssertNil(nextPage["max_bytes"])
                    }
                    offset += returnedBytes
                }
            }

            XCTAssertEqual(reconstructed, expectedBytes, "\(fixture.name) byte reconstruction mismatch")

            // Exact EOF empty slice at offset == total is valid and returns next_action: null.
            let eofSlice = try OracleLogPage.sliceBody(
                text: fixture.text,
                locator: locator,
                role: .assistant,
                source: .text,
                outcome: "completed",
                offset: expectedBytes.count,
                maxBytes: OracleLogPage.defaultMaxBytes,
                explicitMaxBytes: false,
                baseFields: ["chat_id": .string(chatID.uuidString)],
                nextActionBaseArguments: ["op": .string("read"), "chat_id": .string(chatID.uuidString)]
            )
            XCTAssertEqual(eofSlice["text"]?.stringValue, "")
            XCTAssertEqual(eofSlice["page"]?.objectValue?["returned_bytes"]?.intValue, 0)
            XCTAssertEqual(eofSlice["next_action"], .null)
        }
    }

    func testSlicerRejectsSplitUTF8StartsInvalidCapsAndOutOfRangeOffsets() {
        let text = "a🚀b" // bytes: [0x61, 0xF0, 0x9F, 0x9A, 0x80, 0x62]
        let locator = OracleLogPage.makeAppStandaloneRowLocator(
            chatID: UUID(), rowID: UUID(), role: .assistant, text: text
        )

        for continuationOffset in [2, 3, 4] {
            XCTAssertThrowsError(try OracleLogPage.sliceBody(
                text: text, locator: locator, role: .assistant, source: .text, outcome: "completed",
                offset: continuationOffset, maxBytes: 4, explicitMaxBytes: true,
                baseFields: [:], nextActionBaseArguments: [:]
            ), "offset \(continuationOffset) must fail")
        }

        for badCap in [0, 1, 2, 3, 6145] {
            XCTAssertThrowsError(try OracleLogPage.sliceBody(
                text: text, locator: locator, role: .assistant, source: .text, outcome: "completed",
                offset: 0, maxBytes: badCap, explicitMaxBytes: true,
                baseFields: [:], nextActionBaseArguments: [:]
            ), "cap \(badCap) must fail")
        }

        for badOffset in [-1, text.utf8.count + 1, Int.max] {
            XCTAssertThrowsError(try OracleLogPage.sliceBody(
                text: text, locator: locator, role: .assistant, source: .text, outcome: "completed",
                offset: badOffset, maxBytes: 4, explicitMaxBytes: false,
                baseFields: [:], nextActionBaseArguments: [:]
            ), "offset \(badOffset) must fail")
        }
    }

    func testStrictValidationRejectsWrongTypesUnknownKeysStaleIDsAndMisplacedPage() throws {
        let chatID = UUID()
        let rowID = UUID()
        let groupID = UUID()
        let turnID = UUID()
        let validReadLocator = OracleLogPage.makeAppStandaloneRowLocator(
            chatID: chatID, rowID: rowID, role: .assistant, text: "hello"
        )
        let equalLengthEdited = OracleLogPage.makeAppStandaloneRowLocator(
            chatID: chatID, rowID: rowID, role: .assistant, text: "world"
        )
        XCTAssertNotEqual(validReadLocator, equalLengthEdited)

        // Malformed / non-ASCII / overlong locators
        XCTAssertThrowsError(try OracleLogPage.parseLocator(""))
        XCTAssertThrowsError(try OracleLogPage.parseLocator("v2.ar.\(rowID.uuidString).\(String(repeating: "a", count: 64))"))
        XCTAssertThrowsError(try OracleLogPage.parseLocator("v1.ar.\(rowID.uuidString).\(String(repeating: "a", count: 250))"))
        XCTAssertThrowsError(try OracleLogPage.parseLocator("v1.ar.\(rowID.uuidString).é\(String(repeating: "a", count: 63))"))

        // Wrong types, nulls, unknown keys, missing offset, limit on non-initial discovery, include_finished
        let invalidReadPayloads: [[String: Value]] = [
            ["page": .null],
            ["page": .bool(true)],
            ["page": .string("{}")],
            ["page": .object(["unknown": .int(1)])],
            ["page": .object(["id": .null, "offset": .int(0)])],
            ["page": .object(["id": .string(validReadLocator.rawValue)])], // missing offset
            ["page": .object(["max_bytes": .int(100)])], // missing offset/id
            ["chat_id": .string(chatID.uuidString), "page": .object(["id": .string(validReadLocator.rawValue), "offset": .double(0.0)])],
            ["chat_id": .string(chatID.uuidString), "page": .object(["id": .string(validReadLocator.rawValue), "offset": .bool(false)])],
            ["chat_id": .string(chatID.uuidString), "page": .object(["id": .string(validReadLocator.rawValue), "offset": .int(0), "max_bytes": .int(3)])],
            ["chat_id": .string(chatID.uuidString), "page": .object(["id": .string(validReadLocator.rawValue), "offset": .int(0), "max_bytes": .double(64.0)])],
            ["chat_id": .string(chatID.uuidString), "limit": .int(5), "page": .object(["id": .string(validReadLocator.rawValue), "offset": .int(0)])],
            ["page": .object([:]), "include_finished": .bool(true)],
            ["page": .object([:]), "oracle_group_id": .string(groupID.uuidString)],
            // Collect locator rejected on read
            ["chat_id": .string(chatID.uuidString), "page": .object([
                "id": .string(OracleLogPage.makeAppBackgroundStandaloneLocator(
                    chatID: chatID, turnID: OracleBackgroundContract.makeStandaloneTurnID(),
                    source: .answer, outcome: "completed", text: "ok"
                ).rawValue),
                "offset": .int(0)
            ])]
        ]
        for args in invalidReadPayloads {
            XCTAssertThrowsError(try OracleLogPage.parseReadRequest(args, headless: false), "Expected failure for \(args)")
        }

        // Untargeted collect, omitted id with non-zero offset, conflicting group/turn IDs
        let standaloneTurnID = OracleBackgroundContract.makeStandaloneTurnID()
        XCTAssertThrowsError(try OracleLogPage.parseCollectRequest(
            args: ["page": .object([:])], groupID: nil, turnID: nil, chatID: nil, singleChatID: nil
        ))
        XCTAssertThrowsError(try OracleLogPage.parseCollectRequest(
            args: ["page": .object(["offset": .int(4)])],
            groupID: nil, turnID: OracleTurnID(rawValue: standaloneTurnID),
            chatID: chatID.uuidString, singleChatID: chatID
        ))
        XCTAssertThrowsError(try OracleLogPage.parseCollectRequest(
            args: ["page": .object(["id": .string(validReadLocator.rawValue), "offset": .int(0)])],
            groupID: OracleGroupID(rawValue: groupID), turnID: OracleTurnID(rawValue: turnID),
            chatID: nil, singleChatID: nil
        ))
        // Valid omitted id at offset 0 for targeted collect
        let omittedZero = try OracleLogPage.parseCollectRequest(
            args: ["page": .object(["offset": .int(0)])],
            groupID: nil, turnID: OracleTurnID(rawValue: standaloneTurnID),
            chatID: chatID.uuidString, singleChatID: chatID
        )
        XCTAssertEqual(omittedZero, .slice(locator: nil, offset: 0, maxBytes: OracleLogPage.defaultMaxBytes, explicitMaxBytes: false))

        // Misplaced page on ask_oracle / oracle_send / context_builder rejected by headless guard
        for tool in ["ask_oracle", "oracle_send", "context_builder"] {
            XCTAssertThrowsError(try OracleBackgroundContract.refuseHeadlessOptIn(
                tool: tool, arguments: ["page": .object([:])]
            ))
        }
    }

    func testFiftyRowDiscoveryBatchingSortsNextActionFirstAndHandlesAppendDeletionAndFilterChange() throws {
        let chatID = UUID()
        var rows: [(id: UUID, text: String)] = (0 ..< 50).map { i in (UUID(), "Row \(i) body") }
        func items(for list: [(id: UUID, text: String)]) -> [OracleLogPage.DiscoveryItem] {
            list.map { row in
                let locator = OracleLogPage.makeAppStandaloneRowLocator(
                    chatID: chatID, rowID: row.id, role: .assistant, text: row.text
                )
                return OracleLogPage.DiscoveryItem(
                    locator: locator,
                    role: .assistant,
                    source: .text,
                    totalBytes: row.text.utf8.count,
                    nextActionArguments: [
                        "op": .string("read"),
                        "chat_id": .string(chatID.uuidString),
                        "page": .object(["id": .string(locator.rawValue), "offset": .int(0)])
                    ]
                )
            }
        }

        let initialItems = items(for: rows)
        var collectedRowIndices: [Int] = []
        var collectedIDs: [String] = []
        var currentItems = initialItems[...]
        var startRow = 0
        var firstContinuationLocator: OracleLogPage.DiscoveryLocator?
        var batchCount = 0

        while true {
            let batch = try OracleLogPage.buildDiscoveryResponse(
                items: Array(currentItems),
                startRow: startRow,
                baseFields: ["chat_id": .string(chatID.uuidString)],
                continuationBaseArguments: ["op": .string("read"), "chat_id": .string(chatID.uuidString)],
                makeContinuationLocator: { remaining, nextStartRow in
                    OracleLogPage.makeDiscoveryLocator(
                        kind: .appStandaloneDiscovery,
                        chatBinding: [chatID.uuidString],
                        includeUser: false,
                        startRow: nextStartRow,
                        remainingLocators: remaining.map(\.locator)
                    )
                }
            )
            let compact = OracleLogPage.encodeCompactJSON(.object(batch))
            XCTAssertLessThanOrEqual(
                OracleLogPage.encodedJSONStringByteCount(compact),
                OracleLogPage.maxEncodedJSONStringBytes
            )
            let nextRange = try XCTUnwrap(compact.range(of: "\"next_action\":"))
            let actionsRange = try XCTUnwrap(compact.range(of: "\"actions\":"))
            XCTAssertLessThan(nextRange.lowerBound, actionsRange.lowerBound)

            let actions = try XCTUnwrap(batch["page"]?.objectValue?["actions"]?.arrayValue)
            XCTAssertFalse(actions.isEmpty)
            for entry in actions {
                let rowIdx = try XCTUnwrap(entry.objectValue?["row"]?.intValue)
                let id = try XCTUnwrap(entry.objectValue?["next_action"]?.objectValue?["arguments"]?.objectValue?["page"]?.objectValue?["id"]?.stringValue)
                collectedRowIndices.append(rowIdx)
                collectedIDs.append(id)
            }
            batchCount += 1

            if batch["next_action"] == .null {
                break
            }
            let contID = try XCTUnwrap(batch["next_action"]?.objectValue?["arguments"]?.objectValue?["page"]?.objectValue?["id"]?.stringValue)
            guard case let .discovery(parsedCont) = try OracleLogPage.parseLocator(contID) else {
                return XCTFail("Expected discovery continuation locator")
            }
            if firstContinuationLocator == nil {
                firstContinuationLocator = parsedCont
            }
            XCTAssertEqual(parsedCont.startRow, startRow + actions.count)
            startRow = parsedCont.startRow
            currentItems = initialItems[startRow...]
        }

        XCTAssertGreaterThan(batchCount, 1, "50 rows must split into multiple bounded batches")
        XCTAssertEqual(collectedRowIndices, Array(0 ..< 50))
        XCTAssertEqual(collectedIDs, initialItems.map(\.locator.rawValue))

        // Verify continuation locator invariance under append, and invalidation under interior deletion / filter change
        let cont = try XCTUnwrap(firstContinuationLocator)
        let appendedRows = rows + [(UUID(), "Appended later")]
        let appendedItems = items(for: appendedRows)
        let appendedStart = try XCTUnwrap(appendedItems.firstIndex(where: { $0.locator.itemUUID == cont.firstItemUUID }))
        let appendedWindow = Array(appendedItems[appendedStart ..< (appendedStart + cont.remainingCount)])
        let recomputedAfterAppend = OracleLogPage.makeDiscoveryLocator(
            kind: .appStandaloneDiscovery,
            chatBinding: [chatID.uuidString],
            includeUser: false,
            startRow: cont.startRow,
            remainingLocators: appendedWindow.map(\.locator)
        )
        XCTAssertEqual(recomputedAfterAppend, cont, "Appending a new row must not invalidate discovery continuation")

        // Filter change invalidates
        let withUserFilter = OracleLogPage.makeDiscoveryLocator(
            kind: .appStandaloneDiscovery,
            chatBinding: [chatID.uuidString],
            includeUser: true,
            startRow: cont.startRow,
            remainingLocators: appendedWindow.map(\.locator)
        )
        XCTAssertNotEqual(withUserFilter, cont)

        // Interior deletion invalidates
        var deletedWindow = appendedWindow
        deletedWindow.remove(at: 1)
        deletedWindow.append(appendedItems.last!)
        let afterDeletion = OracleLogPage.makeDiscoveryLocator(
            kind: .appStandaloneDiscovery,
            chatBinding: [chatID.uuidString],
            includeUser: false,
            startRow: cont.startRow,
            remainingLocators: deletedWindow.map(\.locator)
        )
        XCTAssertNotEqual(afterDeletion, cont)
    }

    func testRejectsOutOfWindowStartRowAndIntMaxBeforeStorageAccess() throws {
        let chatID = UUID()
        let groupID = UUID()
        let itemID = UUID()
        let digest = String(repeating: "a", count: 64)

        let invalidDiscoveryIDs = [
            "v1.da.ar.\(itemID.uuidString).50.1.\(digest)",
            "v1.da.ar.\(itemID.uuidString).49.2.\(digest)",
            "v1.da.ar.\(itemID.uuidString).\(Int.max).1.\(digest)",
            "v1.da.ar.\(itemID.uuidString).99999999999999999999.1.\(digest)",
            "v1.dg.\(groupID.uuidString).0.gr.\(itemID.uuidString).50.1.\(digest)",
            "v1.dg.\(groupID.uuidString).0.gr.\(itemID.uuidString).49.2.\(digest)",
            "v1.dg.\(groupID.uuidString).0.gr.\(itemID.uuidString).\(Int.max).1.\(digest)"
        ]
        for rawID in invalidDiscoveryIDs {
            XCTAssertThrowsError(try OracleLogPage.parseLocator(rawID), "Expected out-of-window startRow to fail: \(rawID)")
            XCTAssertThrowsError(
                try OracleLogPage.parseReadRequest([
                    "chat_id": .string(chatID.uuidString),
                    "page": .object(["id": .string(rawID), "offset": .int(0)])
                ], headless: false),
                "Expected parseReadRequest to reject out-of-window startRow before storage access: \(rawID)"
            )
        }

        // Exact window upper boundary (startRow=49, remainingCount=1 -> 49 + 1 == 50) remains valid for both kinds.
        let validBoundaryID = "v1.da.ar.\(itemID.uuidString).49.1.\(digest)"
        guard case let .discovery(parsedBoundary) = try OracleLogPage.parseLocator(validBoundaryID) else {
            return XCTFail("Expected valid boundary discovery locator to parse")
        }
        XCTAssertEqual(parsedBoundary.startRow, 49)
        XCTAssertEqual(parsedBoundary.remainingCount, 1)

        let validGroupBoundaryID = "v1.dg.\(groupID.uuidString).0.gr.\(itemID.uuidString).49.1.\(digest)"
        guard case let .discovery(parsedGroupBoundary) = try OracleLogPage.parseLocator(validGroupBoundaryID) else {
            return XCTFail("Expected valid group boundary discovery locator to parse")
        }
        XCTAssertEqual(parsedGroupBoundary.startRow, 49)
        XCTAssertEqual(parsedGroupBoundary.remainingCount, 1)

        // Builder guards startRow + items.count <= 50 against overflow.
        let singleLocator = OracleLogPage.makeAppStandaloneRowLocator(
            chatID: chatID, rowID: itemID, role: .assistant, text: "hello"
        )
        let singleItem = OracleLogPage.DiscoveryItem(
            locator: singleLocator,
            role: .assistant,
            source: .text,
            totalBytes: 5,
            nextActionArguments: [
                "op": .string("read"),
                "chat_id": .string(chatID.uuidString),
                "page": .object(["id": .string(singleLocator.rawValue), "offset": .int(0)])
            ]
        )
        for badStartRow in [-1, 50, Int.max] {
            XCTAssertThrowsError(
                try OracleLogPage.buildDiscoveryResponse(
                    items: [singleItem],
                    startRow: badStartRow,
                    baseFields: ["chat_id": .string(chatID.uuidString)],
                    continuationBaseArguments: ["op": .string("read"), "chat_id": .string(chatID.uuidString)],
                    makeContinuationLocator: { remaining, nextStartRow in
                        OracleLogPage.makeDiscoveryLocator(
                            kind: .appStandaloneDiscovery,
                            chatBinding: [chatID.uuidString],
                            includeUser: false,
                            startRow: nextStartRow,
                            remainingLocators: remaining.map(\.locator)
                        )
                    }
                ),
                "Expected buildDiscoveryResponse to reject out-of-window startRow \(badStartRow)"
            )
        }
    }
}
