import Foundation
@testable import RepoPromptInstrumentation
import XCTest

final class MCPToolCallTimingTests: XCTestCase {
    private final class Harness: @unchecked Sendable {
        private let lock = NSLock()
        private var time = Duration.zero
        private var emitted: [MCPToolCallTiming.Report] = []

        var reports: [MCPToolCallTiming.Report] {
            lock.withLock { emitted }
        }

        func now() -> Duration {
            lock.withLock { time }
        }

        func advance(_ milliseconds: Int) {
            lock.withLock { time += .milliseconds(milliseconds) }
        }

        func emit(_ report: MCPToolCallTiming.Report) {
            lock.withLock { emitted.append(report) }
        }

        func timing(threshold: Duration = .zero) -> MCPToolCallTiming {
            let timing = MCPToolCallTiming(threshold: threshold, now: { self.now() }, emit: { self.emit($0) })
            timing.identify(.init(tool: "file_search", operation: "call", connectionID: UUID(), invocationID: UUID()))
            return timing
        }
    }

    private struct Failure: Error {}

    /// The back-deployed TaskLocal.withValue path must bind a single reference (#1039).
    func testTimingTaskLocalStoresOneOptionalClassReference() {
        func checkReference(_ local: TaskLocal<(some AnyObject & Sendable)?>) {
            XCTAssertEqual(MemoryLayout.size(ofValue: local.get()), MemoryLayout<UnsafeRawPointer>.size)
        }
        checkReference(MCPToolCallTiming.$current)
    }

    func testStagesAreExclusiveAndSumToTotalWhenOneIsSkipped() throws {
        let harness = Harness()
        let timing = harness.timing()
        harness.advance(5)
        timing.enter(.laneWait)
        harness.advance(40)
        timing.enter(.routing)
        harness.advance(3)
        timing.enter(.provider)
        harness.advance(100)
        timing.enter(.publish)
        // A late report from an earlier stage must not move time out of the current one.
        timing.enter(.provider)
        harness.advance(2)
        timing.finish()
        harness.advance(500)
        timing.finish()

        let report = try XCTUnwrap(harness.reports.first)
        XCTAssertEqual(harness.reports.count, 1)
        XCTAssertEqual(report.stageMilliseconds, [5, 40, 3, 0, 0, 100, 2])
        XCTAssertEqual(report.totalMilliseconds, 150)
    }

    func testOnlyCallsAtOrAboveThresholdAreReported() {
        let harness = Harness()
        for milliseconds in [999, 1000] {
            let timing = harness.timing(threshold: MCPToolCallTiming.slowThreshold)
            harness.advance(milliseconds)
            timing.finish()
        }
        XCTAssertEqual(harness.reports.map(\.totalMilliseconds), [1000])
    }

    func testSectionsAccumulateAndCompleteWhenTheOperationThrows() async throws {
        let harness = Harness()
        let timing = harness.timing()
        let recorder = timing.observing(NoopMCPToolExecutionHandlerPhaseRecorder())
        await MCPToolCallTiming.$current.withValue(timing) {
            for milliseconds in [10, 20] {
                await MCPToolCallTiming.measure(.fileSearchFreshness) { harness.advance(milliseconds) }
            }
            do {
                try await MCPToolCallTiming.measure(.fileSearchMatching) {
                    harness.advance(7)
                    throw Failure()
                }
                XCTFail("The operation's error must propagate")
            } catch {
                XCTAssertTrue(error is Failure)
            }
            // Watchdog phases that tools already report are timed without new call sites.
            await MCPToolExecutionHandlerPhaseContext.report(.readFileContentRead, using: recorder)
            harness.advance(4)
            await MCPToolExecutionHandlerPhaseContext.report(.readFileContentRead, transition: .completed, using: recorder)
            await MCPToolExecutionHandlerPhaseContext.report(.readFileAutoSelection, using: recorder)
        }
        // An unopened section must not add an entry.
        timing.end(.fileSearchCatalog)
        timing.finish()

        let report = try XCTUnwrap(harness.reports.first)
        XCTAssertEqual(report.sections, [
            .init(name: "file_search.freshness", milliseconds: 30, count: 2),
            .init(name: "file_search.matching", milliseconds: 7, count: 1),
            .init(name: "read_file.content_read", milliseconds: 4, count: 1)
        ])
        XCTAssertEqual(report.unfinishedSection, "read_file.auto_selection")
    }

    func testCodeStructureCheckpointsEndAtTheNextStageAndSuccessfulReturn() async throws {
        let harness = Harness()
        let timing = harness.timing()
        let recorder = timing.observing(NoopMCPToolExecutionHandlerPhaseRecorder())
        await MCPToolExecutionHandlerPhaseContext.report(.getCodeStructureSeedResolution, using: recorder)
        harness.advance(3)
        await MCPToolExecutionHandlerPhaseContext.report(.getCodeStructureGraphSnapshot, using: recorder)
        harness.advance(8)
        let snapshot = await MCPToolExecutionHandlerPhaseContext.report(.getCodeStructureAssembly, using: recorder)
        XCTAssertEqual(snapshot.transition, .started)
        harness.advance(5)
        timing.completeCodeStructureQuery()
        harness.advance(20)
        timing.finish()
        let report = try XCTUnwrap(harness.reports.first)
        XCTAssertNil(report.unfinishedSection)
        XCTAssertEqual(report.sections, [
            .init(name: "get_code_structure.seed_resolution", milliseconds: 3, count: 1),
            .init(name: "get_code_structure.graph_snapshot", milliseconds: 8, count: 1),
            .init(name: "get_code_structure.assembly", milliseconds: 5, count: 1)
        ])
    }

    func testCodeStructureAbortKeepsTheLastCheckpointAndIgnoresLateReturn() async throws {
        let harness = Harness()
        let timing = harness.timing()
        let recorder = timing.observing(NoopMCPToolExecutionHandlerPhaseRecorder())
        await MCPToolExecutionHandlerPhaseContext.report(.getCodeStructureGraphSnapshot, using: recorder)
        harness.advance(6)
        await MCPToolExecutionHandlerPhaseContext.report(.getCodeStructureGraphTraversal, using: recorder)
        timing.finish()
        timing.completeCodeStructureQuery()
        let report = try XCTUnwrap(harness.reports.first)
        XCTAssertEqual(report.unfinishedSection, "get_code_structure.graph_traversal")
        XCTAssertEqual(report.sections, [.init(name: "get_code_structure.graph_snapshot", milliseconds: 6, count: 1)])
    }

    func testMeasureRunsUntimedOutsideAToolCall() async {
        XCTAssertNil(MCPToolCallTiming.current)
        let value = await MCPToolCallTiming.measure(.agentRunStartCommit) { 3 }
        XCTAssertEqual(value, 3)
    }
}
