import Darwin
import Foundation
import RepoPromptTestSupport
@testable import RepoPromptWorkspaceContext
import XCTest

/// Code Map indexing must not let one unusable file, or one passing fault, stop a whole root.
final class CodemapIndexStallRecoveryTests: XCTestCase {
    /// Setup knows why it failed; exhausting its retries must not discard that.
    func testSetupRetryExhaustionReportsItsCause() async throws {
        let workspace = try StallWorkspace(name: #function)
        try workspace.write("struct A {}\n", to: "A.swift")
        let fixture = try CodemapStoreFixture(name: #function)
        let store = fixture.makeStore(
            gitEligibilityProbe: .init { _ in .transientUnavailable(.gitProcessUnavailable) },
            buildRetryPolicy: .init(
                maximumRetryCount: 2,
                initialBackoffNanoseconds: 0,
                maximumBackoffNanoseconds: 0,
                nowNanoseconds: { 1 },
                sleep: { _ in }
            )
        )
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            workspace.cleanup()
        }
        try await AsyncTestWait.waitUntil("setup retries exhaust", timeout: 30) {
            await store.codemapRootStatusSnapshot(rootID: loaded.id)?.unavailableReason == .retryExhausted
        }
        let status = await store.codemapRootStatusSnapshot(rootID: loaded.id)
        XCTAssertEqual(status?.graphIndexFailure?.cause, .gitUnavailable)
    }
}

/// One plain, non-Git root on disk.
final class StallWorkspace: Sendable {
    let rootURL: URL
    private let sandbox: URL

    init(name: String) throws {
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("StallWorkspace-\(name)-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        rootURL = sandbox.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    }

    func url(_ relativePath: String) -> URL {
        rootURL.appendingPathComponent(relativePath)
    }

    func write(_ contents: String, to relativePath: String) throws {
        try contents.write(to: url(relativePath), atomically: true, encoding: .utf8)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: sandbox)
    }
}
