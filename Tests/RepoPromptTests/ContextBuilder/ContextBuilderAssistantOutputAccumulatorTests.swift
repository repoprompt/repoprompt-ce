import Foundation
import os
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

final class ContextBuilderAssistantOutputAccumulatorTests: XCTestCase {
    func testMessageBoundaryAccumulationPreservesExactOutput() {
        var accumulator = ContextBuilderAssistantOutputAccumulator()

        accumulator.append("First", messageID: "message-a")
        accumulator.append(" chunk", messageID: "message-a")
        accumulator.append("Second", messageID: "message-b")
        accumulator.append("\nThird", messageID: "message-c")

        XCTAssertEqual(
            accumulator.fullOutput(),
            "First chunk\n\nSecond\n\nThird"
        )
    }

    func testIncrementalPreviewMatchesLegacyWholeOutputCompaction() {
        var accumulator = ContextBuilderAssistantOutputAccumulator()
        let chunks = [
            "  Leading\n",
            " whitespace\tand ",
            String(repeating: "x", count: 90),
            "\n",
            String(repeating: "y", count: 90),
            " trailing   "
        ]
        var exact = ""

        for chunk in chunks {
            accumulator.append(chunk)
            exact += chunk
            XCTAssertEqual(accumulator.preview, legacyPreview(exact))
        }
    }

    func testPreviewThresholdsRemainEquivalent() {
        var accumulator = ContextBuilderAssistantOutputAccumulator()
        let first = String(repeating: "a", count: 160)
        accumulator.append(first)
        XCTAssertEqual(accumulator.preview, first)

        accumulator.append("b")
        XCTAssertEqual(accumulator.preview, "…" + String(first.suffix(158)) + "b")
        XCTAssertEqual(accumulator.preview?.count, 160)
    }

    func testAuthoritativeFinalContentReplacesStreamedOutput() {
        var accumulator = ContextBuilderAssistantOutputAccumulator()
        accumulator.append("partial response", messageID: "stream")

        accumulator.replace(with: "authoritative\n final")

        XCTAssertEqual(accumulator.fullOutput(), "authoritative\n final")
        XCTAssertEqual(accumulator.preview, "authoritative final")
    }

    func testLargeOutputStaysChunkedUntilOneTerminalMaterialization() {
        var accumulator = ContextBuilderAssistantOutputAccumulator()
        let chunkCountExceedingPreview = ContextBuilderAssistantOutputAccumulator.previewLimit * 2 + 1

        for _ in 0 ..< chunkCountExceedingPreview {
            accumulator.append("x")
        }

        XCTAssertEqual(accumulator.accumulatedCharacterCount, chunkCountExceedingPreview)
        XCTAssertEqual(accumulator.fullOutputMaterializationCount, 0)
        XCTAssertEqual(accumulator.preview?.count, 160)

        let output = accumulator.fullOutput()
        XCTAssertEqual(output?.count, chunkCountExceedingPreview)
        XCTAssertEqual(accumulator.fullOutputMaterializationCount, 1)
    }

    private func legacyPreview(_ output: String) -> String? {
        let compacted = output
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !compacted.isEmpty else { return nil }
        if compacted.count <= ContextBuilderAssistantOutputAccumulator.previewLimit {
            return compacted
        }
        return "…" + String(compacted.suffix(ContextBuilderAssistantOutputAccumulator.previewLimit - 1))
    }

    @MainActor
    func testHostContextBuilderRunConsumeStreamRunsOffMainActor() async throws {
        let stream = AsyncThrowingStream<AIStreamResult, Error> { continuation in
            continuation.yield(AIStreamResult(type: "content", text: "Hello "))
            continuation.yield(AIStreamResult(type: "content", text: "world"))
            continuation.yield(AIStreamResult(type: "final_content", text: "Final prompt"))
            continuation.finish()
        }
        let observedMainThread = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let output = try await HostContextBuilderRun.consumeStreamOffMain(stream) { isMain in
            observedMainThread.withLock { $0.append(isMain) }
        }
        XCTAssertEqual(output, "Final prompt")
        XCTAssertEqual(observedMainThread.withLock { $0 }, [false, false, false])
    }

    func testHostStreamCancellationAfterLastChunkDoesNotReturnPartialPrompt() async throws {
        let stream = AsyncThrowingStream<AIStreamResult, Error> { continuation in
            continuation.yield(AIStreamResult(type: "content", text: "partial"))
            continuation.finish()
        }
        let consumer = Task {
            try await HostContextBuilderRun.consumeStreamOffMain(stream) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            let output = try await consumer.value
            XCTFail("Cancellation must not publish a partial prompt: \(String(describing: output))")
        } catch is CancellationError {}
    }
}
