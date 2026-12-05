import Foundation
@_spi(TestSupport) @testable import RepoPromptApp
import XCTest

final class AgentSessionLinkRetainedLocalInputIndexTests: XCTestCase {
    private func content(_ text: String) -> AgentSessionLinkRetainedLocalInputIndex.Content {
        .init(
            text: text,
            excerptStart: "",
            excerptEnd: "",
            keptCharacterCount: text.count,
            fullSanitizedCharacterCount: text.count,
            truncated: false,
            escapedBody: text
        )
    }

    func testReconcilingInstallToleratesRepeatedItemIDsAndKeepsLatestOccurrence() {
        typealias Index = AgentSessionLinkRetainedLocalInputIndex
        let itemID = UUID()
        let timestamp = Date(timeIntervalSince1970: 1000)
        var index = Index()
        index.invalidateStructure()
        index.install(Index.Seed(totalCount: 1, rows: [.init(itemID: itemID, timestamp: timestamp, content: content("original"))]))
        XCTAssertFalse(index.needsStructuralSeed)

        // A non-structural seed whose bounded suffix repeats an item ID must not trap.
        index.install(Index.Seed(totalCount: 2, rows: [
            .init(itemID: itemID, timestamp: timestamp, content: content("older")),
            .init(itemID: itemID, timestamp: timestamp, content: content("latest")),
        ]))

        XCTAssertEqual(index.records.count, 1)
        XCTAssertEqual(index.records.first?.itemID, itemID)
        XCTAssertEqual(index.records.first?.content?.text, "latest")
    }
}
