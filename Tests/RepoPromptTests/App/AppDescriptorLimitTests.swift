import Darwin
import RepoPromptApp
import XCTest

final class AppDescriptorLimitTests: XCTestCase {
    func testRaisesOnlySoftLimitWithinAllCaps() {
        let cases: [(hard: rlim_t, kernel: Int32, expected: rlim_t)] = [
            (rlim_t(Int64.max), 245_760, 16384), (32768, 65536, 16384),
            (4096, 8192, 4096), (8192, 3072, 3072)
        ]
        for item in cases {
            let limits = rlimit(rlim_cur: 2560, rlim_max: item.hard)
            var calls = 0
            let raised = RepoPromptApplication.raiseDescriptorLimit(limits, kernelMaximum: item.kernel) { proposed in
                calls += 1
                XCTAssertEqual(proposed.rlim_cur, item.expected)
                XCTAssertEqual(proposed.rlim_max, item.hard)
                return 0
            }
            XCTAssertTrue(raised)
            XCTAssertEqual(calls, 1)
        }
    }

    func testSkipsInvalidOrNonIncreasingLimitsAndDoesNotRetryFailure() {
        let cases: [(soft: rlim_t, kernel: Int32)] = [
            (256, -1), (256, 0), (4096, 2048), (16384, 32768), (20000, 32768)
        ]
        for item in cases {
            let limits = rlimit(rlim_cur: item.soft, rlim_max: 32768)
            XCTAssertFalse(RepoPromptApplication.raiseDescriptorLimit(limits, kernelMaximum: item.kernel) { _ in
                XCTFail("Unexpected setrlimit")
                return 0
            })
        }

        var calls = 0
        let limits = rlimit(rlim_cur: 256, rlim_max: 4096)
        let raised = RepoPromptApplication.raiseDescriptorLimit(limits, kernelMaximum: 4096) { _ in
            calls += 1
            return -1
        }
        XCTAssertFalse(raised)
        XCTAssertEqual(calls, 1)
    }
}
