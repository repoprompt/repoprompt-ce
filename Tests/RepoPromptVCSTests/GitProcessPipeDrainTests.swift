import Darwin
import Foundation
import os
import RepoPromptTestSupport
@testable import RepoPromptVCS
import XCTest

final class GitProcessPipeDrainTests: XCTestCase {
    func testReadabilityCallbackAfterFinishCannotConsumeOrAppendData() async {
        let (stream, drain) = GitProcessPipeDrain.makeStream()
        let tailData = Data("tail".utf8)
        var didReadAfterFinish = false

        drain.finish { tailData }
        drain.consume {
            didReadAfterFinish = true
            return Data("late".utf8)
        }

        XCTAssertFalse(didReadAfterFinish)
        let output = await Self.collect(stream)
        XCTAssertEqual(output, tailData)
    }

    func testByteLimitRetainsExactBoundaryAndFlagsFirstExcessByte() async throws {
        for (payload, expected, didExceed) in [
            (Data("four".utf8), Data("four".utf8), false),
            (Data("five!".utf8), Data("five".utf8), true)
        ] {
            let pipe = Pipe()
            let (stream, drain) = try GitProcessPipeDrain.makeStream(
                readingFrom: pipe.fileHandleForReading,
                byteLimit: 4
            )
            let collected = Task { await Self.collect(stream) }
            pipe.fileHandleForWriting.write(payload)
            pipe.fileHandleForWriting.closeFile()
            while !drain.consumeAvailableData() {}

            let output = await collected.value
            XCTAssertEqual(output, expected)
            XCTAssertEqual(drain.didExceedByteLimit, didExceed)
        }
    }

    func testCancelClosesOwnedDuplicateWithoutClosingOriginalDescriptor() throws {
        let pipe = Pipe()
        let originalDescriptor = pipe.fileHandleForReading.fileDescriptor
        let (_, drain) = try GitProcessPipeDrain.makeStream(readingFrom: pipe.fileHandleForReading)
        let ownedDescriptor = try XCTUnwrap(drain.ownedDescriptorForTesting)
        XCTAssertNotEqual(ownedDescriptor, originalDescriptor)
        XCTAssertGreaterThanOrEqual(fcntl(ownedDescriptor, F_GETFD), 0)

        drain.cancel()

        errno = 0
        XCTAssertEqual(fcntl(ownedDescriptor, F_GETFD), -1)
        XCTAssertEqual(errno, EBADF)
        XCTAssertGreaterThanOrEqual(fcntl(originalDescriptor, F_GETFD), 0)
        pipe.fileHandleForWriting.closeFile()
    }

    func testMonitorClosesRetainedOriginalHandleOnEOFAndOnCancelWhileWriterStaysOpen() async throws {
        // EOF path: source closes original reader even while caller retains the handle.
        do {
            let pipe = Pipe()
            let reader = pipe.fileHandleForReading
            let endpoint = try Self.descriptorIdentity(for: reader)
            let (stream, drain) = try GitProcessPipeDrain.makeStream(readingFrom: reader)
            let source = GitProcessPipeDrain.monitor(reader) { drain.consumeAvailableData() }
            let collected = Task { await Self.collect(stream) }
            try pipe.fileHandleForWriting.write(contentsOf: Data("hello".utf8))
            try pipe.fileHandleForWriting.close()
            let output = await collected.value
            XCTAssertEqual(output, Data("hello".utf8))
            source.cancel()
            await Self.assertClosed(endpoint, retaining: [reader], message: "EOF path")
        }

        // Cancel path: source closes original reader even while writer stays open.
        do {
            let pipe = Pipe()
            defer { try? pipe.fileHandleForWriting.close() }
            let reader = pipe.fileHandleForReading
            let endpoint = try Self.descriptorIdentity(for: reader)
            let (stream, drain) = try GitProcessPipeDrain.makeStream(readingFrom: reader)
            let source = GitProcessPipeDrain.monitor(reader) { drain.consumeAvailableData() }
            let firstChunk = expectation(description: "received initial chunk before cancel")
            let consumed = Task {
                for await chunk in stream where !chunk.isEmpty {
                    firstChunk.fulfill()
                    break
                }
            }
            defer { consumed.cancel() }
            try pipe.fileHandleForWriting.write(contentsOf: Data("ping".utf8))
            await fulfillment(of: [firstChunk], timeout: 3)
            source.cancel()
            drain.cancel()
            await Self.assertClosed(endpoint, retaining: [reader], message: "cancel path with open writer")
            XCTAssertGreaterThanOrEqual(fcntl(pipe.fileHandleForWriting.fileDescriptor, F_GETFD), 0)
        }
    }

    #if DEBUG
        func testGitServiceRegularAndSpooledCommandsCloseOutputHandlesAcrossSuccessAndFailure() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repo = try fixture.makeRepository(named: "repo", files: ["file.txt": "hello\n"])
            let captured = OSAllocatedUnfairLock(initialState: [(handle: FileHandle, fd: Int32, inode: ino_t)]())
            let service = GitService(
                processSpawner: GitService.defaultProcessSpawnerCapturingOutputHandles { stdout, stderr in
                    captured.withLock { records in
                        for handle in [stdout, stderr] {
                            var info = Darwin.stat()
                            if fstat(handle.fileDescriptor, &info) == 0 {
                                records.append((handle, handle.fileDescriptor, info.st_ino))
                            }
                        }
                    }
                }
            )

            let (okOut, _, okCode) = try await service.runGitDataForTesting(["rev-parse", "HEAD"], at: repo)
            XCTAssertEqual(okCode, 0)
            XCTAssertFalse(okOut.isEmpty)

            let (_, _, failCode) = try await service.runGitDataForTesting(["rev-parse", "--verify", "refs/heads/does-not-exist"], at: repo)
            XCTAssertNotEqual(failCode, 0)

            let (okSpool, _, okSpoolCode, _) = try await service.runGitSpoolingForTesting(["rev-parse", "HEAD"], at: repo)
            XCTAssertEqual(okSpoolCode, 0)
            XCTAssertGreaterThan(okSpool.byteCount, 0)

            let (_, _, failSpoolCode, _) = try await service.runGitSpoolingForTesting(
                ["rev-parse", "--verify", "refs/heads/does-not-exist"],
                at: repo
            )
            XCTAssertNotEqual(failSpoolCode, 0)

            let records = captured.withLock { $0 }
            XCTAssertGreaterThanOrEqual(records.count, 8, "Expected stdout+stderr for at least all 4 git invocations")
            XCTAssertEqual(records.count % 2, 0)
            let handles = records.map(\.handle)
            for record in records {
                await Self.assertClosed(
                    (fd: record.fd, inode: record.inode),
                    retaining: handles,
                    message: "GitService output fd \(record.fd)"
                )
            }
        }
    #endif

    func testJJCommandRunnerClosesOutputHandlesAcrossSuccessFailureAndInheritedWriter() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("JJCommandRunnerPipeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let runner = JJCommandRunner()
        let captured = OSAllocatedUnfairLock(initialState: [(handle: FileHandle, fd: Int32, inode: ino_t)]())
        let capture: @Sendable (FileHandle, FileHandle) -> Void = { stdout, stderr in
            captured.withLock { records in
                for handle in [stdout, stderr] {
                    var info = Darwin.stat()
                    if fstat(handle.fileDescriptor, &info) == 0 {
                        records.append((handle, handle.fileDescriptor, info.st_ino))
                    }
                }
            }
        }

        let success = try await runner.runProcess(
            executable: "/bin/sh",
            args: ["-c", "cat; printf 'err-line' >&2"],
            at: directory,
            environment: ["PATH": "/usr/bin:/bin"],
            stdin: Data("in-line".utf8),
            onSpawnedOutputHandles: capture
        )
        XCTAssertEqual(success.exitCode, 0)
        XCTAssertEqual(success.stdout, "in-line")
        XCTAssertEqual(success.stderr, "err-line")

        let failure = try await runner.runProcess(
            executable: "/bin/sh",
            args: ["-c", "printf 'boom' >&2; exit 7"],
            at: directory,
            environment: ["PATH": "/usr/bin:/bin"],
            stdin: nil,
            onSpawnedOutputHandles: capture
        )
        XCTAssertEqual(failure.exitCode, 7)
        XCTAssertEqual(failure.stderr, "boom")

        let pidFile = directory.appendingPathComponent("descendant.pid")
        var descendantPID: pid_t?
        defer {
            if let descendantPID, descendantPID > 0 {
                _ = kill(descendantPID, SIGKILL)
            }
        }
        let inherited = try await runner.runProcess(
            executable: "/bin/sh",
            args: ["-c", "(sleep 30) & printf '%s\\n' \"$!\" > \"$1\"; printf 'fast-out'; printf 'fast-err' >&2", "sh", pidFile.path],
            at: directory,
            environment: ["PATH": "/usr/bin:/bin"],
            stdin: nil,
            onSpawnedOutputHandles: capture
        )
        if let text = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let parsed = Int32(text)
        {
            descendantPID = parsed
        }
        XCTAssertEqual(inherited.exitCode, 0)
        XCTAssertEqual(inherited.stdout, "fast-out")
        XCTAssertEqual(inherited.stderr, "fast-err")

        let records = captured.withLock { $0 }
        XCTAssertEqual(records.count, 6, "Expected stdout+stderr for all 3 JJ runner invocations")
        let handles = records.map(\.handle)
        for record in records {
            await Self.assertClosed(
                (fd: record.fd, inode: record.inode),
                retaining: handles,
                message: "JJCommandRunner output fd \(record.fd)"
            )
        }
    }

    private static func descriptorIdentity(for handle: FileHandle) throws -> (fd: Int32, inode: ino_t) {
        var info = Darwin.stat()
        XCTAssertEqual(fstat(handle.fileDescriptor, &info), 0)
        return (fd: handle.fileDescriptor, inode: info.st_ino)
    }

    private static func assertClosed(
        _ endpoint: (fd: Int32, inode: ino_t),
        retaining handles: [FileHandle],
        message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            var info = Darwin.stat()
            if !(fstat(endpoint.fd, &info) == 0 && info.st_ino == endpoint.inode) {
                break
            }
            await Task.yield()
        }
        withExtendedLifetime(handles) {
            var info = Darwin.stat()
            XCTAssertFalse(
                fstat(endpoint.fd, &info) == 0 && info.st_ino == endpoint.inode,
                "Expected pipe descriptor to close (\(message))",
                file: file,
                line: line
            )
        }
    }

    private static func collect(_ stream: AsyncStream<Data>) async -> Data {
        var result = Data()
        for await chunk in stream {
            result.append(chunk)
        }
        return result
    }
}
