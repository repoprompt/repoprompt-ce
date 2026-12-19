import Darwin
import Foundation

package enum GitProcessCaptureError: Error, Equatable {
    case stdoutByteLimitExceeded
    case stderrByteLimitExceeded
    case timedOut
}

package enum GitProcessRepositoryBinding {
    /// Deliberate app discovery only; MCP root grants use scoped layout resolution.
    case discovery
    case inferred
    case exactObjectRead(GitRepositoryLayout)
    case exactWorktree(GitRepositoryLayout)
}

/// The source owns the original handle. The drain serializes reads and final
/// closure on a duplicate so it can finish even while the source is cancelling.
package final class GitProcessPipeDrain: @unchecked Sendable {
    private enum DescriptorReadResult {
        case data(Data)
        case unavailable
        case terminal
    }

    private static let readBufferSize = 64 * 1024

    private let lock = NSLock()
    private let continuation: AsyncStream<Data>.Continuation
    private let byteLimit: Int?
    private var ownedDescriptor: Int32?
    private var emittedByteCount = 0
    private var exceededByteLimit = false
    private var isFinished = false

    private init(
        continuation: AsyncStream<Data>.Continuation,
        byteLimit: Int?,
        ownedDescriptor: Int32? = nil
    ) {
        self.continuation = continuation
        self.byteLimit = byteLimit
        self.ownedDescriptor = ownedDescriptor
    }

    package var didExceedByteLimit: Bool {
        lock.lock()
        defer { lock.unlock() }
        return exceededByteLimit
    }

    #if DEBUG
        package var ownedDescriptorForTesting: Int32? {
            lock.lock()
            defer { lock.unlock() }
            return ownedDescriptor
        }
    #endif

    deinit {
        if let ownedDescriptor {
            _ = Darwin.close(ownedDescriptor)
        }
    }

    /// Cancel on EOF or after reaping. The cancel handler is the only place that
    /// closes the original descriptor, once dispatch has stopped monitoring it.
    static func monitor(_ handle: FileHandle, read: @escaping @Sendable () -> Bool) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: handle.fileDescriptor, queue: .global(qos: .userInitiated))
        source.setEventHandler { [weak source] in
            if read() { source?.cancel() }
        }
        source.setCancelHandler { try? handle.close() }
        source.resume()
        return source
    }

    package static func makeStream() -> (stream: AsyncStream<Data>, drain: GitProcessPipeDrain) {
        makeStream(byteLimit: nil, ownedDescriptor: nil)
    }

    package static func makeStream(
        readingFrom handle: FileHandle,
        byteLimit: Int? = nil
    ) throws -> (stream: AsyncStream<Data>, drain: GitProcessPipeDrain) {
        let duplicateDescriptor = fcntl(handle.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        guard duplicateDescriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        let statusFlags = fcntl(duplicateDescriptor, F_GETFL)
        guard statusFlags >= 0 else {
            let failureErrno = errno
            _ = Darwin.close(duplicateDescriptor)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(failureErrno))
        }
        guard fcntl(duplicateDescriptor, F_SETFL, statusFlags | O_NONBLOCK) >= 0 else {
            let failureErrno = errno
            _ = Darwin.close(duplicateDescriptor)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(failureErrno))
        }

        return makeStream(byteLimit: byteLimit, ownedDescriptor: duplicateDescriptor)
    }

    private static func makeStream(
        byteLimit: Int?,
        ownedDescriptor: Int32?
    ) -> (stream: AsyncStream<Data>, drain: GitProcessPipeDrain) {
        var drain: GitProcessPipeDrain?
        let stream = AsyncStream<Data>(bufferingPolicy: .unbounded) { continuation in
            drain = GitProcessPipeDrain(
                continuation: continuation,
                byteLimit: byteLimit,
                ownedDescriptor: ownedDescriptor
            )
        }
        return (stream, drain!)
    }

    /// Returns true when the source should stop monitoring readability.
    @discardableResult
    package func consumeAvailableData() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isFinished, let ownedDescriptor else { return true }

        switch Self.readChunk(from: ownedDescriptor) {
        case let .data(data):
            yieldLocked(data)
            return false
        case .unavailable:
            return false
        case .terminal:
            finishLocked()
            return true
        }
    }

    package func finishReading() {
        lock.lock()
        defer { lock.unlock() }
        guard !isFinished, let ownedDescriptor else { return }

        while true {
            switch Self.readChunk(from: ownedDescriptor) {
            case let .data(data):
                yieldLocked(data)
            case .unavailable, .terminal:
                finishLocked()
                return
            }
        }
    }

    package func consume(read: () -> Data) {
        lock.lock()
        defer { lock.unlock() }
        guard !isFinished else { return }

        let data = read()
        if !data.isEmpty {
            yieldLocked(data)
        }
    }

    package func finish(
        readRemaining: () -> Data,
        onWillLock: (() -> Void)? = nil
    ) {
        onWillLock?()
        lock.lock()
        defer { lock.unlock() }
        guard !isFinished else { return }

        let data = readRemaining()
        if !data.isEmpty {
            yieldLocked(data)
        }
        finishLocked()
    }

    package func cancel() {
        lock.lock()
        defer { lock.unlock() }
        guard !isFinished else { return }

        finishLocked()
    }

    private func finishLocked() {
        isFinished = true
        if let ownedDescriptor {
            self.ownedDescriptor = nil
            _ = Darwin.close(ownedDescriptor)
        }
        continuation.finish()
    }

    private func yieldLocked(_ data: Data) {
        guard !data.isEmpty else { return }
        guard let byteLimit else {
            continuation.yield(data)
            return
        }

        let remaining = max(0, byteLimit - emittedByteCount)
        if remaining > 0 {
            let retained = data.prefix(remaining)
            continuation.yield(Data(retained))
            emittedByteCount += retained.count
        }
        if data.count > remaining {
            exceededByteLimit = true
        }
    }

    private static func readChunk(from descriptor: Int32) -> DescriptorReadResult {
        var buffer = [UInt8](repeating: 0, count: readBufferSize)
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count > 0 {
                return .data(Data(buffer.prefix(Int(count))))
            }
            if count == 0 {
                return .terminal
            }
            if errno == EINTR {
                continue
            }
            if errno == EAGAIN || errno == EWOULDBLOCK {
                return .unavailable
            }
            return .terminal
        }
    }
}
