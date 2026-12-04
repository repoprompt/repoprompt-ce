import Foundation
@testable import RepoPromptProcess
import XCTest

final class CommandPathResolverShellOutputTests: XCTestCase {
    func testShellQueryDrainsStdoutAfterChildExit() async {
        let stdoutReader = DispatchSemaphore(value: 0)
        let exited = expectation(description: "Shell exited before reading stdout")
        let query = Task.detached {
            CommandPathResolver.runShellQuery(
                shellPath: "/bin/sh",
                arguments: ["-c", "printf 'lookup result\\n'; printf 'diagnostic\\n' >&2"],
                environment: [:],
                beforeStdoutRead: { stdoutReader.wait() },
                beforeDrain: { exited.fulfill() }
            )
        }

        await fulfillment(of: [exited], timeout: 5)
        stdoutReader.signal()
        let result = await query.value
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout, Data("lookup result\n".utf8))
        XCTAssertEqual(result.stderr, Data("diagnostic\n".utf8))
    }
}
