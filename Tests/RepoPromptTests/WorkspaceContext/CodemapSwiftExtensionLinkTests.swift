import Foundation
import RepoPromptTestSupport
@testable import RepoPromptWorkspaceContext
import XCTest

/// From Swift source on disk to committed graph links, through the real extractor and engine.
final class CodemapSwiftExtensionLinkTests: XCTestCase {
    func testReferencesLinkToTheDeclarationAndExtensionsLinkToTheirType() async throws {
        let workspace = try StallWorkspace(name: #function)
        try workspace.write(
            "struct Model {\n    let id: Int\n    struct Inner {\n        let a: Int\n    }\n}\n",
            to: "Model.swift"
        )
        try workspace.write("extension Model {\n    func run() {}\n}\n", to: "Model+Run.swift")
        try workspace.write("extension Model {\n    func stop() {}\n}\n", to: "Model+Stop.swift")
        try workspace.write("extension Model.Inner {\n    func go() {}\n}\n", to: "Inner+Go.swift")
        try workspace.write("extension Model: Codable {}\n", to: "Model+Codable.swift")
        try workspace.write("struct Inner {}\n", to: "Unrelated.swift")
        try workspace.write("extension Imported.Inner {}\n", to: "Imported+Inner.swift")
        // Declared without members: only its extension has any.
        try workspace.write("struct Bare {}\n", to: "Bare.swift")
        try workspace.write("extension Bare {\n    func fill() {}\n}\n", to: "Bare+Fill.swift")
        try workspace.write("struct User {\n    let model: Model\n    let bare: Bare\n}\n", to: "User.swift")
        // The extended type lives outside the repository.
        try workspace.write("extension String {\n    func shout() {}\n}\n", to: "String+Shout.swift")
        let harness = try StallHarness(name: #function, test: self, workspace: workspace)
        let loaded = try await harness.store.loadRoot(path: workspace.rootURL.path)
        _ = try await harness.waitForPhase([.complete], rootID: loaded.id)

        let epochs = await harness.store.codemapRootEpochs()
        let rootEpoch = try XCTUnwrap(epochs[loaded.id])
        let maybeGraph = try await harness.fixture.runtime().bindingEngine().selectionGraph(rootEpoch: rootEpoch)
        guard case let .ready(pinned) = try await XCTUnwrap(maybeGraph).latestSnapshot() else {
            return XCTFail("The completed graph must be readable")
        }
        let snapshot = pinned.snapshot
        let idsByPath = Dictionary(uniqueKeysWithValues: snapshot.slotsByFileID.map {
            ($0.value.standardizedRelativePath, $0.key)
        })
        func links(from path: String) throws -> [String: WorkspaceCodemapGraphEdgeEvidence] {
            let edges = try snapshot.outgoingEdgesBySource[XCTUnwrap(idsByPath[path])] ?? []
            return Dictionary(uniqueKeysWithValues: edges.compactMap { edge in
                snapshot.nodesByFileID[edge.targetFileID].map { ($0.standardizedRelativePath, edge) }
            })
        }

        let user = try links(from: "User.swift")
        XCTAssertEqual(Set(user.keys), ["Model.swift", "Bare.swift"], "Extensions must not look like definitions")
        XCTAssertTrue(user.values.allSatisfy { !$0.ambiguous })
        XCTAssertEqual(try Set(links(from: "Model+Run.swift").keys), ["Model.swift"])
        XCTAssertEqual(try Set(links(from: "Model+Codable.swift").keys), ["Model.swift"])
        XCTAssertTrue(try links(from: "Imported+Inner.swift").isEmpty)
        let nested = try links(from: "Inner+Go.swift")
        XCTAssertEqual(nested.mapValues(\.matchedNames), ["Model.swift": ["Model.Inner"]])
        XCTAssertEqual(nested["Model.swift"]?.ambiguous, false)
        XCTAssertTrue(try links(from: "String+Shout.swift").isEmpty)

        // A file holding only an extension still has a code map, so it keeps its file tree marker.
        let extensionOnlyID = try XCTUnwrap(idsByPath["String+Shout.swift"])
        try await AsyncTestWait.waitUntil("extension-only file is marked", timeout: 30) {
            await harness.store.codemapSessionsByRootEpoch[rootEpoch]?
                .markerReadinessByFileID[extensionOnlyID]?.state == .ready
        }
    }
}
