import Foundation

/// One serial producer per pipe. Only DispatchIO's cleanup handler closes the
/// adopted handle, after the last read callback, even if a descendant keeps writing.
package final class FileHandleChunkChannel: @unchecked Sendable {
    package let stream: AsyncStream<Data>
    private let channel: DispatchIO

    package init(adopting handle: FileHandle, label: String) {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        self.stream = stream
        let queue = DispatchQueue(label: label, qos: .userInitiated)
        channel = DispatchIO(type: .stream, fileDescriptor: handle.fileDescriptor, queue: queue) { _ in
            try? handle.close()
            continuation.finish()
        }
        // Deliver short protocol messages immediately while the process stays alive.
        channel.setLimit(lowWater: 1)
        channel.setLimit(highWater: 64 * 1024)
        channel.read(offset: 0, length: Int.max, queue: queue) { [weak self] done, bytes, _ in
            if let bytes, !bytes.isEmpty {
                continuation.yield(Data(bytes))
            }
            if done { self?.channel.close() }
        }
    }

    package func close() {
        channel.close(flags: .stop)
    }

    deinit {
        close()
    }
}
