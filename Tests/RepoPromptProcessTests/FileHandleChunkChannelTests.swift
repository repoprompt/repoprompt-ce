import Darwin
import Foundation
import RepoPromptProcess
import XCTest

final class FileHandleChunkChannelTests: XCTestCase {
    func testEOFDrainsOrderedBytesAndClosesRetainedReader() async throws {
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        let fd = reader.fileDescriptor
        var original = Darwin.stat()
        XCTAssertEqual(fstat(fd, &original), 0)
        let channel = FileHandleChunkChannel(adopting: reader, label: #function)
        let finished = expectation(description: "EOF closed the pipe")
        let consume = Task {
            var received = Data()
            for await chunk in channel.stream {
                received.append(chunk)
            }
            XCTAssertEqual(received, Data("one\ntwo\n".utf8))
            finished.fulfill()
        }
        defer {
            channel.close()
            consume.cancel()
        }
        try pipe.fileHandleForWriting.write(contentsOf: Data("one\n".utf8))
        try pipe.fileHandleForWriting.write(contentsOf: Data("two\n".utf8))
        try pipe.fileHandleForWriting.close()
        await fulfillment(of: [finished], timeout: 3)
        withExtendedLifetime(reader) {
            var current = Darwin.stat()
            XCTAssertFalse(fstat(fd, &current) == 0 && current.st_dev == original.st_dev && current.st_ino == original.st_ino)
        }
    }

    func testStopClosesRetainedReaderWhileWriterStaysOpen() async throws {
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        let fd = reader.fileDescriptor
        var original = Darwin.stat()
        XCTAssertEqual(fstat(fd, &original), 0)
        let channel = FileHandleChunkChannel(adopting: reader, label: #function)
        let delivered = expectation(description: "small message delivered before EOF")
        let finished = expectation(description: "cancelled read closed without EOF")
        let consume = Task {
            for await chunk in channel.stream {
                XCTAssertEqual(chunk, Data([42]))
                delivered.fulfill()
            }
            finished.fulfill()
        }
        defer {
            consume.cancel()
            try? pipe.fileHandleForWriting.close()
        }
        try pipe.fileHandleForWriting.write(contentsOf: Data([42]))
        await fulfillment(of: [delivered], timeout: 3)
        channel.close()
        channel.close()
        await fulfillment(of: [finished], timeout: 3)
        withExtendedLifetime(reader) {
            var current = Darwin.stat()
            XCTAssertFalse(fstat(fd, &current) == 0 && current.st_dev == original.st_dev && current.st_ino == original.st_ino)
        }
        XCTAssertGreaterThanOrEqual(fcntl(pipe.fileHandleForWriting.fileDescriptor, F_GETFD), 0)
    }
}
