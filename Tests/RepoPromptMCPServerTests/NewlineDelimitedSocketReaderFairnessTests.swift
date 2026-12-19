import Darwin
import Dispatch
import Foundation
import os
import RepoPromptShared
import XCTest

final class NewlineDelimitedSocketReaderFairnessTests: XCTestCase {
    func testSplitAndMultipleFramesPreserveOrderAcrossReadableEvents() {
        let script = ScriptedReadOperation(outcomes: [
            .data(Data("fir".utf8)),
            .data(Data("st\nsecond\nthi".utf8)),
            .wouldBlock,
            .data(Data("rd\nfourth\n".utf8)),
            .wouldBlock
        ])
        let state = OSAllocatedUnfairLock(initialState: ReaderCallbackState())
        let reader = makeReader(readOperation: script.read, state: state)

        reader.processReadableEvent()
        XCTAssertEqual(state.withLock { $0.frames }, ["first", "second"])
        XCTAssertEqual(state.withLock { $0.bytesReadNotifications }, 1)

        reader.processReadableEvent()
        XCTAssertEqual(state.withLock { $0.frames }, ["first", "second", "third", "fourth"])
        XCTAssertEqual(state.withLock { $0.bytesReadNotifications }, 2)
        XCTAssertEqual(script.readAttemptCount, 5)
        XCTAssertTrue(state.withLock { $0.errors }.isEmpty)
        XCTAssertTrue(state.withLock { $0.readErrors }.isEmpty)
        XCTAssertEqual(state.withLock { $0.eofResiduals }, [])
    }

    func testHardReadErrorIsTerminalAndDeliveredExactlyOnce() {
        let script = ScriptedReadOperation(outcomes: [.error(EIO)])
        let state = OSAllocatedUnfairLock(initialState: ReaderCallbackState())
        let reader = makeReader(readOperation: script.read, state: state)

        reader.processReadableEvent()
        reader.processReadableEvent()

        XCTAssertEqual(script.readAttemptCount, 1)
        XCTAssertEqual(state.withLock { $0.readErrors }, [EIO])
        XCTAssertEqual(state.withLock { $0.errors }.count, 1)
        XCTAssertTrue(state.withLock { $0.frames }.isEmpty)
        XCTAssertTrue(state.withLock { $0.eofResiduals }.isEmpty)
    }

    func testReadDiagnosticStoppingReaderStillDeliversOneTerminalError() {
        let script = ScriptedReadOperation(outcomes: [.error(EIO)])
        let state = OSAllocatedUnfairLock(initialState: ReaderCallbackState())
        let reader = makeReader(readOperation: script.read, state: state)
        state.withLock { $0.stopOnDiagnostic = reader }

        reader.processReadableEvent()
        reader.processReadableEvent()

        XCTAssertEqual(script.readAttemptCount, 1)
        XCTAssertEqual(state.withLock { $0.readErrors }, [EIO])
        XCTAssertEqual(state.withLock { $0.errors }.compactMap { ($0 as? POSIXError)?.code }, [.EIO])
        XCTAssertEqual(state.withLock { $0.errors }.count, 1)
        XCTAssertTrue(state.withLock { $0.eofResiduals }.isEmpty)
    }

    private func makeReader(
        readOperation: @escaping NewlineDelimitedSocketReader.ReadOperation,
        state: OSAllocatedUnfairLock<ReaderCallbackState>
    ) -> NewlineDelimitedSocketReader {
        NewlineDelimitedSocketReader(
            fd: -1,
            queue: DispatchSerialQueue(label: "NewlineDelimitedSocketReaderFairnessTests"),
            onReadError: { code in
                let reader = state.withLock {
                    $0.readErrors.append(code)
                    return $0.stopOnDiagnostic
                }
                reader?.stop()
            },
            chunkSize: 64,
            maxReadCallsPerEvent: 32,
            readOperation: readOperation,
            onFrame: { frame in
                let text = String(decoding: frame, as: UTF8.self)
                state.withLock { $0.frames.append(text) }
            },
            onEOF: { residual in state.withLock { $0.eofResiduals.append(residual) } },
            onError: { error in state.withLock { $0.errors.append(error) } },
            onBytesRead: { state.withLock { $0.bytesReadNotifications += 1 } }
        )
    }
}

private struct ReaderCallbackState {
    var frames: [String] = []
    var eofResiduals: [Bool] = []
    var readErrors: [Int32] = []
    weak var stopOnDiagnostic: NewlineDelimitedSocketReader?
    var errors: [Error] = []
    var bytesReadNotifications = 0
}

private final class ScriptedReadOperation: Sendable {
    enum Outcome {
        case data(Data)
        case wouldBlock
        case eof
        case error(Int32)
    }

    private let state: OSAllocatedUnfairLock<(outcomes: [Outcome], attempts: Int)>

    var readAttemptCount: Int {
        state.withLock { $0.attempts }
    }

    init(outcomes: [Outcome]) {
        state = OSAllocatedUnfairLock(initialState: (outcomes, 0))
    }

    func read(
        _ fd: Int32,
        _ buffer: UnsafeMutableRawPointer?,
        _ count: Int
    ) -> Int {
        _ = fd
        let outcome = state.withLock { state -> Outcome in
            state.attempts += 1
            return state.outcomes.isEmpty ? .wouldBlock : state.outcomes.removeFirst()
        }

        switch outcome {
        case let .data(chunk):
            precondition(chunk.count <= count)
            chunk.copyBytes(to: buffer!.assumingMemoryBound(to: UInt8.self), count: chunk.count)
            return chunk.count
        case .wouldBlock:
            errno = EAGAIN
            return -1
        case .eof:
            return 0
        case let .error(errorCode):
            errno = errorCode
            return -1
        }
    }
}
