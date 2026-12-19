//
//  NewlineDelimitedSocketReader.swift
//  RepoPromptShared
//
//  Single-sourced helper that reads newline-delimited frames from a non-blocking
//  socket using DispatchSourceRead. Keeps blocking work off actor executors and
//  yields frames via callbacks.
//

import Dispatch
import Foundation

#if canImport(Darwin)
    import Darwin

    private func systemRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
        Darwin.read(fd, buffer, count)
    }

#elseif canImport(Glibc)
    import Glibc

    private func systemRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
        Glibc.read(fd, buffer, count)
    }
#endif

public enum ReadSourceFDPreflightError: Error, Equatable, CustomStringConvertible, LocalizedError, Sendable {
    case invalidFileDescriptor(label: String, fd: Int32)
    case descriptorCheckFailed(label: String, fd: Int32, errno: Int32)

    public var description: String {
        switch self {
        case let .invalidFileDescriptor(label, fd):
            "Invalid file descriptor for \(label): \(fd)"
        case let .descriptorCheckFailed(label, fd, errno):
            "File descriptor check failed for \(label) fd=\(fd) errno=\(errno)"
        }
    }

    public var errorDescription: String? {
        description
    }
}

public enum ReadSourceFDPreflight {
    public static func validateOpenFD(_ fd: Int32, label: String) throws {
        guard fd >= 0 else {
            throw ReadSourceFDPreflightError.invalidFileDescriptor(label: label, fd: fd)
        }

        guard fcntl(fd, F_GETFL) >= 0 else {
            throw ReadSourceFDPreflightError.descriptorCheckFailed(label: label, fd: fd, errno: errno)
        }
    }

    public static func makeReadSource(
        fileDescriptor fd: Int32,
        queue: DispatchQueue,
        label: String
    ) throws -> DispatchSourceRead {
        try validateOpenFD(fd, label: label)
        return DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    }
}

public enum NewlineDelimitedSocketReaderTerminal: Sendable {
    case eof(hasResidualData: Bool)
    case error(Swift.Error)
}

/// Event-driven reader for newline-delimited socket frames.
/// The serial read queue owns all mutable state, including source cancellation.
/// The queue-specific key lets a callback stop the reader without a synchronous redispatch.
/// Each instance is single-use; create a new reader after stop or terminal delivery.
public final class NewlineDelimitedSocketReader: @unchecked Sendable {
    package typealias ReadOperation = @Sendable (Int32, UnsafeMutableRawPointer?, Int) -> Int

    private enum Lifecycle: Equatable {
        case idle
        case running
        case terminal
        case stopped
    }

    private static let defaultMaxReadCallsPerEvent = 32
    private static let defaultMaxBytesPerEvent = 256 * 1024
    private static let defaultMaxFramesPerEvent = 128

    private let fd: Int32
    private let queue: DispatchSerialQueue
    private let onReadError: (@Sendable (Int32) -> Void)?
    private let chunkSize: Int
    private let bufferReservation: Int
    private let maxReadCallsPerEvent: Int
    private let maxBytesPerEvent: Int
    private let maxFramesPerEvent: Int
    private let readOperation: ReadOperation
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let onFrame: @Sendable (Data) -> Void
    private let onEOF: @Sendable (_ hasResidualData: Bool) -> Void
    private let onError: @Sendable (Swift.Error) -> Void
    private let onBytesRead: (@Sendable () -> Void)?
    private let onCancel: (@Sendable () -> Void)?

    private var source: DispatchSourceRead?
    private var pendingCancelledSources: [ObjectIdentifier: DispatchSourceRead] = [:]
    private var buffer = MCPNewlineFrameBuffer()
    private var lifecycle = Lifecycle.idle
    private var generation: UInt64 = 0
    private var pumpRunning = false
    private var pumpScheduled = false
    private var readableEventPending = false

    public convenience init(
        fd: Int32,
        queue: DispatchSerialQueue,
        onReadError: (@Sendable (Int32) -> Void)? = nil,
        delimiter: UInt8 = UInt8(ascii: "\n"),
        chunkSize: Int = 16384,
        bufferReservation: Int = 64 * 1024,
        onFrame: @escaping @Sendable (Data) -> Void,
        onTerminal: @escaping @Sendable (NewlineDelimitedSocketReaderTerminal) -> Void,
        onBytesRead: (@Sendable () -> Void)? = nil,
        onCancel: (@Sendable () -> Void)? = nil
    ) {
        self.init(
            fd: fd,
            queue: queue,
            onReadError: onReadError,
            delimiter: delimiter,
            chunkSize: chunkSize,
            bufferReservation: bufferReservation,
            onFrame: onFrame,
            onEOF: { onTerminal(.eof(hasResidualData: $0)) },
            onError: { onTerminal(.error($0)) },
            onBytesRead: onBytesRead,
            onCancel: onCancel
        )
    }

    public convenience init(
        fd: Int32,
        queue: DispatchSerialQueue,
        onReadError: (@Sendable (Int32) -> Void)? = nil,
        delimiter: UInt8 = UInt8(ascii: "\n"),
        chunkSize: Int = 16384,
        bufferReservation: Int = 64 * 1024,
        onFrame: @escaping @Sendable (Data) -> Void,
        onEOF: @escaping @Sendable (_ hasResidualData: Bool) -> Void,
        onError: @escaping @Sendable (Swift.Error) -> Void,
        onBytesRead: (@Sendable () -> Void)? = nil,
        onCancel: (@Sendable () -> Void)? = nil
    ) {
        self.init(
            fd: fd,
            queue: queue,
            onReadError: onReadError,
            delimiter: delimiter,
            chunkSize: chunkSize,
            bufferReservation: bufferReservation,
            maxReadCallsPerEvent: Self.defaultMaxReadCallsPerEvent,
            maxBytesPerEvent: Self.defaultMaxBytesPerEvent,
            maxFramesPerEvent: Self.defaultMaxFramesPerEvent,
            readOperation: systemRead,
            onFrame: onFrame,
            onEOF: onEOF,
            onError: onError,
            onBytesRead: onBytesRead,
            onCancel: onCancel
        )
    }

    package init(
        fd: Int32,
        queue: DispatchSerialQueue,
        onReadError: (@Sendable (Int32) -> Void)? = nil,
        delimiter: UInt8 = UInt8(ascii: "\n"),
        chunkSize: Int = 16384,
        bufferReservation: Int = 64 * 1024,
        maxReadCallsPerEvent: Int = NewlineDelimitedSocketReader.defaultMaxReadCallsPerEvent,
        maxBytesPerEvent: Int = NewlineDelimitedSocketReader.defaultMaxBytesPerEvent,
        maxFramesPerEvent: Int = NewlineDelimitedSocketReader.defaultMaxFramesPerEvent,
        readOperation: @escaping ReadOperation,
        onFrame: @escaping @Sendable (Data) -> Void,
        onEOF: @escaping @Sendable (_ hasResidualData: Bool) -> Void,
        onError: @escaping @Sendable (Swift.Error) -> Void,
        onBytesRead: (@Sendable () -> Void)? = nil,
        onCancel: (@Sendable () -> Void)? = nil
    ) {
        self.fd = fd
        self.queue = queue
        self.onReadError = onReadError
        buffer = MCPNewlineFrameBuffer(delimiter: delimiter, capacity: bufferReservation)
        self.chunkSize = chunkSize
        self.bufferReservation = bufferReservation
        self.maxReadCallsPerEvent = max(1, maxReadCallsPerEvent)
        self.maxBytesPerEvent = max(1, maxBytesPerEvent)
        self.maxFramesPerEvent = max(1, maxFramesPerEvent)
        self.readOperation = readOperation
        self.onFrame = onFrame
        self.onEOF = onEOF
        self.onError = onError
        self.onBytesRead = onBytesRead
        self.onCancel = onCancel
        queue.setSpecific(key: queueKey, value: 1)
    }

    public func start() throws {
        try syncOnQueue {
            guard lifecycle == .idle else { return }

            generation &+= 1
            let sourceGeneration = generation
            buffer.removeAll(keepingCapacity: true)
            readableEventPending = false
            pumpRunning = false
            pumpScheduled = false

            let dispatchSource = try ReadSourceFDPreflight.makeReadSource(
                fileDescriptor: fd,
                queue: queue,
                label: "newline-delimited socket reader"
            )
            let sourceID = ObjectIdentifier(dispatchSource as AnyObject)
            source = dispatchSource
            lifecycle = .running

            dispatchSource.setEventHandler { [weak self] in
                self?.handleReadableEventOnQueue(generation: sourceGeneration)
            }
            dispatchSource.setCancelHandler { [weak self] in
                self?.handleSourceCancelledOnQueue(sourceID: sourceID)
            }
            dispatchSource.resume()
        }
    }

    package func processReadableEvent() {
        syncOnQueue {
            if lifecycle == .idle {
                generation &+= 1
                lifecycle = .running
            }
            handleReadableEventOnQueue(generation: generation)
        }
    }

    private func handleReadableEventOnQueue(generation eventGeneration: UInt64) {
        guard eventGeneration == generation, lifecycle == .running else { return }
        readableEventPending = true
        guard !pumpRunning else { return }
        runReadablePumpOnQueue(generation: eventGeneration)
    }

    private func runReadablePumpOnQueue(generation pumpGeneration: UInt64) {
        guard pumpGeneration == generation, lifecycle == .running else { return }
        pumpRunning = true
        readableEventPending = false
        let needsContinuation = processReadableEventPass(generation: pumpGeneration)
        pumpRunning = false
        if needsContinuation {
            readableEventPending = true
        }
        schedulePendingReadableEventIfNeeded(generation: pumpGeneration)
    }

    private func processReadableEventPass(generation pumpGeneration: UInt64) -> Bool {
        let readBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { readBuffer.deallocate() }

        var notifiedBytesRead = false
        var readCallCount = 0
        var byteCount = 0
        var frameCount = 0

        while pumpGeneration == generation, lifecycle == .running {
            frameCount += drainCompleteFrames(
                limit: maxFramesPerEvent - frameCount,
                generation: pumpGeneration
            )
            guard pumpGeneration == generation, lifecycle == .running else { return false }
            if frameCount >= maxFramesPerEvent {
                return true
            }
            if readCallCount >= maxReadCallsPerEvent || byteCount >= maxBytesPerEvent {
                return true
            }

            let requestedBytes = min(chunkSize, maxBytesPerEvent - byteCount)
            readCallCount += 1
            let bytesRead = readOperation(fd, readBuffer, requestedBytes)

            if bytesRead < 0 {
                let err = errno
                if err == EINTR {
                    continue
                } else if err == EAGAIN || err == EWOULDBLOCK {
                    break
                } else {
                    finishTerminalOnQueue(generation: pumpGeneration, readError: err)
                    return false
                }
            }

            if bytesRead == 0 {
                finishTerminalOnQueue(generation: pumpGeneration)
                return false
            }

            buffer.append(readBuffer, count: bytesRead)
            byteCount += bytesRead
            if !notifiedBytesRead {
                notifiedBytesRead = true
                onBytesRead?()
                guard pumpGeneration == generation, lifecycle == .running else { return false }
            }
        }
        return false
    }

    @discardableResult
    private func drainCompleteFrames(limit: Int, generation pumpGeneration: UInt64) -> Int {
        guard limit > 0 else { return 0 }

        var drainedCount = 0
        while drainedCount < limit,
              pumpGeneration == generation,
              lifecycle == .running,
              let frame = buffer.nextFrame()
        {
            drainedCount += 1

            if !frame.isEmpty {
                onFrame(frame)
            }
        }
        return drainedCount
    }

    private func schedulePendingReadableEventIfNeeded(generation pumpGeneration: UInt64) {
        guard pumpGeneration == generation,
              lifecycle == .running,
              readableEventPending
        else {
            readableEventPending = false
            return
        }
        guard !pumpScheduled else { return }
        pumpScheduled = true
        queue.async { [weak self] in
            guard let self else { return }
            pumpScheduled = false
            guard pumpGeneration == generation,
                  lifecycle == .running,
                  readableEventPending
            else {
                return
            }
            runReadablePumpOnQueue(generation: pumpGeneration)
        }
    }

    public func stop() {
        syncOnQueue {
            stopOnQueue()
        }
    }

    private func stopOnQueue() {
        guard lifecycle != .stopped else { return }
        generation &+= 1
        lifecycle = .stopped
        readableEventPending = false
        pumpScheduled = false
        buffer.removeAll(keepingCapacity: true)
        cancelCurrentSourceOnQueue()
    }

    private func finishTerminalOnQueue(generation terminalGeneration: UInt64, readError: Int32? = nil) {
        guard terminalGeneration == generation, lifecycle == .running else { return }
        lifecycle = .terminal
        readableEventPending = false
        pumpScheduled = false
        cancelCurrentSourceOnQueue()

        // A diagnostic callback may call stop(). Commit the terminal transition first.
        if let readError {
            onReadError?(readError)
            onError(POSIXError(POSIXErrorCode(rawValue: readError) ?? .EIO))
        } else {
            onEOF(!buffer.isEmpty)
        }
    }

    private func cancelCurrentSourceOnQueue() {
        guard let source else { return }
        let sourceID = ObjectIdentifier(source as AnyObject)
        self.source = nil
        pendingCancelledSources[sourceID] = source
        source.cancel()
    }

    private func handleSourceCancelledOnQueue(sourceID: ObjectIdentifier) {
        guard pendingCancelledSources.removeValue(forKey: sourceID) != nil else { return }
        onCancel?()
    }

    private func syncOnQueue<T>(_ operation: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return try operation()
        }
        return try queue.sync(execute: operation)
    }
}
