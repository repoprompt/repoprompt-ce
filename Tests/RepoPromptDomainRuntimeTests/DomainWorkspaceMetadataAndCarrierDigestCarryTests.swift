import Foundation
@testable import RepoPromptDomainRuntime
import XCTest

final class DomainWorkspaceMetadataAndCarrierDigestCarryTests: XCTestCase {
    func testMetadataPatchCarriesForwardWarmContextDigestsWithoutReExtraction() throws {
        #if DEBUG
            let savedLimits = DomainContextCacheDiagnosticsForTesting.limits()
            DomainContextCacheDiagnosticsForTesting.reset()
            defer {
                DomainContextCacheDiagnosticsForTesting.setLimits(savedLimits)
                DomainContextCacheDiagnosticsForTesting.reset()
            }
        #endif

        let workspaceID = UUID()
        let tabA = UUID()
        let tabB = UUID()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("meta-carry-\(workspaceID).json")
        let raw: [String: Any] = [
            "id": workspaceID.uuidString,
            "schemaVersion": 1,
            "name": "Before",
            "composeTabs": [
                ["id": tabA.uuidString, "name": "T1", "promptText": "alpha"],
                ["id": tabB.uuidString, "name": "T2", "promptText": "beta"]
            ]
        ]
        let original = try DomainWorkspaceDocument.decode(
            documentBytes: JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys]),
            fileURL: url
        )

        // 1. On a cold cache, patchingMetadata must not trigger a digest-table extraction.
        let coldPatched = try original.patchingMetadata(.init(lastUsed: .set(Date(timeIntervalSinceReferenceDate: 100))))
        #if DEBUG
            XCTAssertEqual(
                DomainContextCacheDiagnosticsForTesting.stats().digestTableExtractions,
                0,
                "Cold metadata patch must not force a full digest-table extraction"
            )
        #endif

        // 2. On a warm cache, patchingMetadata carries forward cached digests with zero re-extraction.
        let warmDigests = coldPatched.contextDigests()
        XCTAssertEqual(warmDigests.count, 2)
        #if DEBUG
            let extractionsBeforePatch = DomainContextCacheDiagnosticsForTesting.stats().digestTableExtractions
        #endif
        let renamed = try coldPatched.patchingMetadata(.init(
            name: .set("After"),
            color: .set("blue"),
            lastUsed: .set(Date(timeIntervalSinceReferenceDate: 200))
        ))
        XCTAssertEqual(renamed.metadata.name, "After")
        XCTAssertEqual(renamed.metadata.color, "blue")
        XCTAssertEqual(renamed.contextDigests(), warmDigests)
        #if DEBUG
            XCTAssertEqual(
                DomainContextCacheDiagnosticsForTesting.stats().digestTableExtractions,
                extractionsBeforePatch,
                "Warm metadata patch must reuse unchanged per-tab digests without re-hashing"
            )
        #endif
    }

    func testCanonicalAgentCarrierPatchBindsRenamesInsertsPreservesOpaqueFieldsAndRejectsDuplicateSessionIDs() throws {
        #if DEBUG
            let savedLimits = DomainContextCacheDiagnosticsForTesting.limits()
            DomainContextCacheDiagnosticsForTesting.reset()
            defer {
                DomainContextCacheDiagnosticsForTesting.setLimits(savedLimits)
                DomainContextCacheDiagnosticsForTesting.reset()
            }
        #endif

        let workspaceID = UUID()
        let siblingID = UUID()
        let targetID = UUID()
        let insertedID = UUID()
        let stashedID = UUID()
        let stashedSessionID = UUID()
        let boundSessionID = UUID()
        let insertedSessionID = UUID()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("canonical-carrier-\(workspaceID).json")

        let sibling: [String: Any] = [
            "id": siblingID.uuidString,
            "name": "Manual",
            "futureOpaque": ["nested": [7, 8], "flag": true]
        ]
        let target: [String: Any] = [
            "id": targetID.uuidString,
            "name": "T1",
            "isForegroundAgentDraft": true,
            "futureTargetField": "keep"
        ]
        let stashed: [String: Any] = [
            "tab": [
                "id": stashedID.uuidString,
                "name": "Archived",
                "activeAgentSessionID": stashedSessionID.uuidString
            ]
        ]
        let raw: [String: Any] = [
            "id": workspaceID.uuidString,
            "schemaVersion": 1,
            "name": "Workspace",
            "dateModified": 100.0,
            "composeTabs": [sibling, target],
            "stashedTabs": [stashed]
        ]
        let original = try DomainWorkspaceDocument.decode(
            documentBytes: JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys]),
            fileURL: url
        )
        let originalDigests = original.contextDigests()
        #if DEBUG
            let extractionsBeforeBind = DomainContextCacheDiagnosticsForTesting.stats().digestTableExtractions
        #endif

        // 1. Bind an existing unbound tab with optional rename + dateModified bump.
        let tabModified = Date(timeIntervalSinceReferenceDate: 500)
        let workspaceModified = Date(timeIntervalSinceReferenceDate: 550)
        let bound = try original.patchingCanonicalAgentCarrier(
            contextID: targetID,
            sessionID: boundSessionID,
            renameTo: "Worker",
            tabModified: tabModified,
            workspaceModified: workspaceModified,
            insertingTab: nil
        )
        XCTAssertEqual(bound.metadata.contexts.map(\.name), ["Manual", "Worker"])
        XCTAssertEqual(bound.metadata.contexts[1].activeAgentSessionID, boundSessionID)
        XCTAssertEqual(bound.metadata.dateModified, workspaceModified)
        let boundJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: bound.documentBytes) as? [String: Any])
        let boundTabs = try XCTUnwrap(boundJSON["composeTabs"] as? [[String: Any]])
        XCTAssertEqual(boundTabs[0] as NSDictionary, sibling as NSDictionary)
        XCTAssertEqual(boundTabs[1]["futureTargetField"] as? String, "keep")
        XCTAssertNil(boundTabs[1]["isForegroundAgentDraft"])
        let boundDigests = bound.contextDigests()
        #if DEBUG
            XCTAssertEqual(DomainContextCacheDiagnosticsForTesting.stats().digestTableExtractions, extractionsBeforeBind)
            DomainContextCacheDiagnosticsForTesting.reset()
        #endif
        let freshlyDecodedBound = try DomainWorkspaceDocument.decode(documentBytes: bound.documentBytes, fileURL: url)
        XCTAssertEqual(boundDigests, freshlyDecodedBound.contextDigests())
        XCTAssertEqual(boundDigests[siblingID], originalDigests[siblingID])
        XCTAssertNotEqual(boundDigests[targetID], originalDigests[targetID])

        // 2. Insert a brand-new bound tab without re-encoding siblings.
        let newTabPayload: [String: Any] = [
            "id": insertedID.uuidString,
            "name": "Child",
            "activeAgentSessionID": insertedSessionID.uuidString,
            "promptText": "subagent"
        ]
        let newTabBytes = try JSONSerialization.data(withJSONObject: newTabPayload)
        _ = bound.contextDigests()
        #if DEBUG
            let extractionsBeforeInsert = DomainContextCacheDiagnosticsForTesting.stats().digestTableExtractions
        #endif
        let inserted = try bound.patchingCanonicalAgentCarrier(
            contextID: insertedID,
            sessionID: insertedSessionID,
            renameTo: nil,
            tabModified: Date(timeIntervalSinceReferenceDate: 600),
            workspaceModified: Date(timeIntervalSinceReferenceDate: 650),
            insertingTab: newTabBytes
        )
        XCTAssertEqual(inserted.metadata.contexts.map(\.identity.contextID), [siblingID, targetID, insertedID])
        XCTAssertEqual(inserted.metadata.contexts[2].activeAgentSessionID, insertedSessionID)
        let insertedDigests = inserted.contextDigests()
        #if DEBUG
            XCTAssertEqual(DomainContextCacheDiagnosticsForTesting.stats().digestTableExtractions, extractionsBeforeInsert)
            DomainContextCacheDiagnosticsForTesting.reset()
        #endif
        let freshlyDecodedInserted = try DomainWorkspaceDocument.decode(documentBytes: inserted.documentBytes, fileURL: url)
        XCTAssertEqual(insertedDigests, freshlyDecodedInserted.contextDigests())

        // 3. Reject duplicate sessionID (already active on a composed tab OR on a stashed tab).
        for duplicateSessionID in [boundSessionID, stashedSessionID] {
            let duplicateTabID = UUID()
            let duplicateBytes = try JSONSerialization.data(withJSONObject: [
                "id": duplicateTabID.uuidString,
                "name": "Dup",
                "activeAgentSessionID": duplicateSessionID.uuidString
            ])
            XCTAssertThrowsError(try inserted.patchingCanonicalAgentCarrier(
                contextID: duplicateTabID,
                sessionID: duplicateSessionID,
                renameTo: nil,
                tabModified: Date(timeIntervalSinceReferenceDate: 700),
                workspaceModified: Date(timeIntervalSinceReferenceDate: 700),
                insertingTab: duplicateBytes
            )) { error in
                XCTAssertEqual(error as? DomainWorkspaceDocumentError, .invalidContext(duplicateTabID))
            }
        }
    }

    func testCanonicalCarrierRecoveryChecksOwnershipAndKeepsASelectedFallback() throws {
        let workspaceID = UUID(), contextID = UUID(), sessionID = UUID(), fallbackID = UUID()
        let active = ["id": contextID.uuidString, "activeAgentSessionID": sessionID.uuidString, "name": "Child"]
        let bytes = try JSONSerialization.data(withJSONObject: [
            "id": workspaceID.uuidString, "name": "Active", "composeTabs": [active],
            "activeComposeTabID": contextID.uuidString, "futureTopLevel": ["keep": true]
        ])
        let document = try DomainWorkspaceDocument.decode(documentBytes: bytes, fileURL: URL(fileURLWithPath: "/test/workspace.json"))
        let fallback = try JSONSerialization.data(withJSONObject: ["id": fallbackID.uuidString, "name": "T1"])
        let recovery = DomainWorkspaceDocument.AgentCarrierRecovery.removeTab(activeID: fallbackID, replacement: fallback)
        let modified = Date(timeIntervalSinceReferenceDate: 40)
        XCTAssertThrowsError(try document.recoveringAgentCarrier(
            contextID: contextID, sessionID: UUID(), change: recovery, modified: modified
        )) { error in
            XCTAssertEqual(error as? DomainWorkspaceDocumentError, .invalidContext(contextID))
        }
        XCTAssertThrowsError(try document.recoveringAgentCarrier(
            contextID: contextID, sessionID: sessionID, change: .removeTab(activeID: fallbackID, replacement: nil), modified: modified
        ))
        let restored = try document.recoveringAgentCarrier(
            contextID: contextID, sessionID: sessionID, change: recovery, modified: modified
        )
        XCTAssertEqual(restored.metadata.contexts.map(\.identity.contextID), [fallbackID])
        XCTAssertEqual(restored.metadata.activeContextID, fallbackID)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: restored.documentBytes) as? [String: Any])
        XCTAssertEqual(raw["futureTopLevel"] as? [String: Bool], ["keep": true])
    }
}
