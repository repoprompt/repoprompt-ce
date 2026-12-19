@testable import RepoPromptCodexProvider
import XCTest

final class CodexHookTrustRecoveryRaceTests: XCTestCase {
    func testOnlyRecoveryThatBeatsTheDeadlineCanCommitTheThread() async {
        for deadlineFirst in [true, false] {
            let race = CodexHookTrustRecoveryRace()
            async let result = race.wait()
            var commits = 0
            if deadlineFirst {
                race.resolve(.deadline)
            }
            let accepted = race.resolveSucceeded { commits += 1 }
            race.resolve(.deadline)
            let repeated = race.resolveSucceeded { commits += 1 }

            XCTAssertEqual(accepted, !deadlineFirst)
            XCTAssertFalse(repeated)
            XCTAssertEqual(commits, deadlineFirst ? 0 : 1)
            let outcome = await result
            switch (deadlineFirst, outcome) {
            case (true, .deadline), (false, .succeeded):
                break
            default:
                XCTFail("The first decision must determine the waiter result and the thread commit")
            }
        }
    }
}
