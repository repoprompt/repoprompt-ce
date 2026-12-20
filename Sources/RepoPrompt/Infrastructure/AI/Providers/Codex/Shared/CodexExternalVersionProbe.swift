import Darwin
import Foundation
import os
import RepoPromptCodexProvider
import RepoPromptProcess

/// Only the host can launch a configured local executable. The provider handles validation.
enum CodexExternalVersionProbe {
    typealias Version = CodexRuntimeAuthority.Version

    private struct ExternalVersionCacheKey: Hashable {
        let path: String
        let modificationDate: Date?
        let fileSize: UInt64?
        let environmentFingerprint: Int
    }

    private struct ExternalVersionCacheEntry {
        let version: Version?
        let failureExpiresAt: Date?
    }

    private static let externalVersionFailureCacheDuration: TimeInterval = 5
    private static let externalVersionCacheLock = NSLock()
    private static var externalVersionCache: [ExternalVersionCacheKey: ExternalVersionCacheEntry] = [:]

    static func cachedExternalVersion(
        executableURL: URL,
        environment: [String: String]
    ) -> Version? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: executableURL.path)
        let key = ExternalVersionCacheKey(
            path: executableURL.path,
            modificationDate: attributes?[.modificationDate] as? Date,
            fileSize: (attributes?[.size] as? NSNumber)?.uint64Value,
            environmentFingerprint: environmentFingerprint(environment)
        )
        let now = Date()

        externalVersionCacheLock.lock()
        if let cached = externalVersionCache[key] {
            if let version = cached.version {
                externalVersionCacheLock.unlock()
                return version
            }
            if let failureExpiresAt = cached.failureExpiresAt, failureExpiresAt > now {
                externalVersionCacheLock.unlock()
                return nil
            }
            externalVersionCache.removeValue(forKey: key)
        }
        externalVersionCacheLock.unlock()

        // Version probing may launch an invalid or hanging executable. Never hold the global
        // cache lock while waiting for that child; cache identity-bound failures briefly so
        // repeated callers do not serialize behind the same bad override.
        let version = readExternalVersion(
            executableURL: executableURL,
            environment: environment
        ).flatMap(Version.parse)

        externalVersionCacheLock.lock()
        if let version {
            externalVersionCache[key] = ExternalVersionCacheEntry(version: version, failureExpiresAt: nil)
        } else {
            externalVersionCache[key] = ExternalVersionCacheEntry(
                version: nil,
                failureExpiresAt: Date().addingTimeInterval(externalVersionFailureCacheDuration)
            )
        }
        externalVersionCacheLock.unlock()
        return version
    }

    static func readExternalVersion(
        executableURL: URL,
        environment: [String: String],
        timeout: TimeInterval = 3
    ) -> String? {
        guard let child = try? ProcessLauncher.spawn(
            command: executableURL.path,
            arguments: ["--version"],
            environment: environment,
            workingDirectory: nil,
            purpose: .provider,
            mergeStandardError: true
        ) else { return nil }
        try? child.stdin?.close()
        try? child.stderr.close() // stderr is merged into stdout.
        let processGroupID = child.processGroupID
        let completed = DispatchSemaphore(value: 0)
        let succeeded = OSAllocatedUnfairLock(initialState: false)
        // Publish directly from the reaper's dispatch callback. A synchronous caller
        // may occupy a cooperative thread and cannot depend on another task starting.
        let observer = ChildProcessExitObserver.observe(pid: child.pid) { outcome in
            succeeded.withLock { $0 = outcome == .exited(.exited(code: 0)) }
            completed.signal()
        }
        defer {
            try? child.stdout.close()
            // The observer owns all signaling and the sole reap. Descendant cleanup
            // can continue independently after the caller has its result.
            Task.detached(priority: .utility) {
                await ProcessTermination.terminateObservedProcessFamily(
                    observer: observer, processGroupID: processGroupID,
                    sigtermGrace: 0.25, sigkillGrace: 0.5
                )
            }
        }
        guard completed.wait(timeout: .now() + timeout) == .success else {
            _ = observer.signalRootProcessFamilyIfUnreaped(processGroupID: processGroupID, signal: SIGTERM)
            if completed.wait(timeout: .now() + 0.25) == .timedOut {
                _ = observer.signalRootProcessFamilyIfUnreaped(processGroupID: processGroupID, signal: SIGKILL)
                _ = completed.wait(timeout: .now() + 1)
            }
            return nil
        }
        guard succeeded.withLock({ $0 }) else { return nil }
        return readCompletedOutput(child.stdout)
    }

    /// A wrapper can leave its stdout with a descendant. After the direct child exits,
    /// only accept complete, bounded output that is already available, without waiting for EOF.
    static func readCompletedOutput(_ handle: FileHandle, limit: Int = 16 * 1024) -> String? {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return nil }
        defer { _ = fcntl(fd, F_SETFL, flags) }
        var bytes = [UInt8](repeating: 0, count: 4096)
        var data = Data()
        while data.count <= limit {
            let count = Darwin.read(fd, &bytes, 4096)
            if count == 0 { return String(data: data, encoding: .utf8) }
            guard count > 0 else { return nil }
            data.append(contentsOf: bytes.prefix(count))
        }
        return nil
    }

    private static func environmentFingerprint(_ environment: [String: String]) -> Int {
        var hasher = Hasher()
        for key in environment.keys.sorted() {
            hasher.combine(key)
            hasher.combine(environment[key])
        }
        return hasher.finalize()
    }
}
