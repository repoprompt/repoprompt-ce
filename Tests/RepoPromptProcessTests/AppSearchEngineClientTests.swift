import Foundation
@testable import RepoPromptProcess
import XCTest

final class AppSearchEngineClientTests: XCTestCase {
    private static let hello = #"{"id":1,"ok":true,"engine":"rpce-blood-app-engine","protocol":1,"version":"9.9"}"#

    func testReopensAFileListTheEngineDropped() async throws {
        let client = try await AppSearchEngineClient.launch(executablePath: makeEngine("""
        read -r _; echo '\(Self.hello)'
        read -r _; echo '{"id":2,"ok":true}'
        read -r _; echo '{"id":3,"ok":false,"code":"unknown_catalog","message":"open the catalog first"}'
        read -r line; case "$line" in *'"op":"open"'*) echo '{"id":4,"ok":true}';; esac
        read -r _; echo '{"id":5,"ok":true,"ordinals":[1]}'
        read -r _
        """))
        let version = await client.version
        XCTAssertEqual(version, "9.9")
        let kept = try await client.candidates(paths: ["/a", "/b"], needles: ["needle"])
        XCTAssertEqual(kept, [1])
        await client.shutdown()
    }

    func testRejectsAnotherProgramAndAnotherProtocol() async throws {
        let wrongProtocol = Self.hello.replacingOccurrences(of: #""protocol":1"#, with: #""protocol":2"#)
        for script in ["exit 0", "read -r _; echo '{\"id\":1,\"ok\":true}'", "read -r _; echo '\(wrongProtocol)'; read -r _"] {
            do {
                _ = try await AppSearchEngineClient.launch(executablePath: makeEngine(script))
                XCTFail("Accepted: \(script)")
            } catch let AppSearchEngineError.incompatible(reason) {
                XCTAssertFalse(reason.isEmpty)
            }
        }
    }

    func testEngineExitFailsTheSearchAndOutOfRangePositionsAreRefused() async throws {
        let exits = try await AppSearchEngineClient.launch(executablePath: makeEngine("read -r _; echo '\(Self.hello)'; read -r _"))
        await assertThrows(.stopped) { try await exits.candidates(paths: ["/a"], needles: ["needle"]) }
        let closed = await exits.isClosed
        XCTAssertTrue(closed)

        let lies = try await AppSearchEngineClient.launch(executablePath: makeEngine("""
        read -r _; echo '\(Self.hello)'
        read -r _; echo '{"id":2,"ok":true}'
        read -r _; echo '{"id":3,"ok":true,"ordinals":[7]}'
        read -r _
        """))
        await assertThrows(.malformedReply) { try await lies.candidates(paths: ["/a"], needles: ["needle"]) }
    }

    private func assertThrows(
        _ expected: AppSearchEngineError,
        line: UInt = #line,
        _ body: () async throws -> [Int]
    ) async {
        do {
            _ = try await body()
            XCTFail("Expected \(expected)", line: line)
        } catch {
            XCTAssertEqual(error as? AppSearchEngineError, expected, line: line)
        }
    }

    private func makeEngine(_ script: String) throws -> String {
        let url = try makeTestDirectory(name: "engine").appendingPathComponent("engine.sh")
        try "#!/bin/sh\n\(script)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }
}
