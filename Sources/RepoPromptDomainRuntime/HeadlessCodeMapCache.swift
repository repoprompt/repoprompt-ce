import CryptoKit
import Darwin
import Foundation
import MCP
import os
import RepoPromptCodeMapCore

/// Bounded, thread-safe `(mtime, size)`-keyed in-memory cache and bounded parallel runner for
/// headless `get_code_structure` (`CodeMapSyntaxArtifactBuilder`).
package final class HeadlessCodeMapCache: Sendable {
    package struct Metrics: Equatable, Sendable {
        package let hits: Int
        package let misses: Int
        package let entryCount: Int
    }

    private struct FileFingerprint: Equatable, Sendable {
        let mtimeSeconds: Int
        let mtimeNanoseconds: Int
        let fileSize: Int64
    }

    private struct CacheEntry: Sendable {
        let fingerprint: FileFingerprint
        let value: Value
        var lastAccessTick: UInt64
    }

    private struct CacheState: Sendable {
        var entries: [String: CacheEntry] = [:]
        var accessTick: UInt64 = 0
        var hits = 0
        var misses = 0
    }

    private enum ReadOutcome {
        case data(Data)
        case oversize
    }

    private static let defaultMaxEntries = 1024
    private static let defaultMaxWorkers = 8

    private let maxEntries: Int
    private let state: OSAllocatedUnfairLock<CacheState>

    package init(maxEntries: Int = HeadlessCodeMapCache.defaultMaxEntries) {
        self.maxEntries = max(1, maxEntries)
        state = OSAllocatedUnfairLock(initialState: CacheState())
    }

    package func metrics() -> Metrics {
        state.withLock { current in
            Metrics(hits: current.hits, misses: current.misses, entryCount: current.entries.count)
        }
    }

    /// Resolves code structures for `urls` in deterministic input order using bounded parallelism
    /// and `(mtime, size)` caching.
    package func resolveAll(_ urls: [URL], maxWorkers: Int? = nil) async throws -> [Value] {
        guard !urls.isEmpty else { return [] }
        try Task.checkCancellation()

        if urls.count <= 2 {
            return try await runOffCooperativePool {
                try urls.map { url in
                    try Task.checkCancellation()
                    return try self.resolveOne(url)
                }
            }
        }

        let cpuCount = max(2, ProcessInfo.processInfo.activeProcessorCount)
        let workerCount = min(urls.count, max(1, maxWorkers ?? min(Self.defaultMaxWorkers, cpuCount)))

        // Partition indices into balanced slices so each worker parses a contiguous chunk.
        let chunkSize = (urls.count + workerCount - 1) / workerCount
        var slices: [ArraySlice<(Int, URL)>] = []
        slices.reserveCapacity(workerCount)
        let indexed = urls.enumerated().map { ($0.offset, $0.element) }
        var start = 0
        while start < indexed.count {
            let end = min(start + chunkSize, indexed.count)
            slices.append(indexed[start ..< end])
            start = end
        }

        var ordered = [Value?](repeating: nil, count: urls.count)
        try await withThrowingTaskGroup(of: [(Int, Value)].self) { group in
            for slice in slices {
                let items = Array(slice)
                group.addTask {
                    try await self.runOffCooperativePool {
                        var batch: [(Int, Value)] = []
                        batch.reserveCapacity(items.count)
                        for (index, url) in items {
                            try Task.checkCancellation()
                            batch.append((index, try self.resolveOne(url)))
                        }
                        return batch
                    }
                }
            }

            for try await batch in group {
                for (index, value) in batch {
                    ordered[index] = value
                }
            }
        }

        return ordered.compactMap(\.self)
    }

    package func resolveOne(_ url: URL) throws -> Value {
        let path = url.path
        let cacheKey = url.standardizedFileURL.path

        var preStat = stat()
        guard stat(path, &preStat) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        let preFingerprint = FileFingerprint(
            mtimeSeconds: preStat.st_mtimespec.tv_sec,
            mtimeNanoseconds: preStat.st_mtimespec.tv_nsec,
            fileSize: Int64(preStat.st_size)
        )

        if let cached = lookup(key: cacheKey, fingerprint: preFingerprint) {
            return cached
        }

        let (readOutcome, exactFingerprint) = try readFileWithFingerprint(at: path)
        let value = try buildCodeMapValue(url: url, readOutcome: readOutcome)
        store(key: cacheKey, fingerprint: exactFingerprint, value: value)
        return value
    }

    // MARK: - Cache Operations

    private func lookup(key: String, fingerprint: FileFingerprint) -> Value? {
        state.withLock { current in
            guard var entry = current.entries[key], entry.fingerprint == fingerprint else {
                return nil
            }
            current.accessTick &+= 1
            entry.lastAccessTick = current.accessTick
            current.entries[key] = entry
            current.hits += 1
            return entry.value
        }
    }

    private func store(key: String, fingerprint: FileFingerprint, value: Value) {
        state.withLock { current in
            current.misses += 1
            if current.entries[key] == nil, current.entries.count >= maxEntries {
                let evictCount = max(1, maxEntries / 8)
                let oldestKeys = current.entries
                    .sorted { $0.value.lastAccessTick < $1.value.lastAccessTick }
                    .prefix(evictCount)
                    .map(\.key)
                for oldKey in oldestKeys {
                    current.entries.removeValue(forKey: oldKey)
                }
            }
            current.accessTick &+= 1
            current.entries[key] = CacheEntry(
                fingerprint: fingerprint,
                value: value,
                lastAccessTick: current.accessTick
            )
        }
    }

    // MARK: - File Read & Syntax Extraction

    private func readFileWithFingerprint(at path: String) throws -> (ReadOutcome, FileFingerprint) {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }

        var statBuf = stat()
        guard fstat(fd, &statBuf) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let fingerprint = FileFingerprint(
            mtimeSeconds: statBuf.st_mtimespec.tv_sec,
            mtimeNanoseconds: statBuf.st_mtimespec.tv_nsec,
            fileSize: Int64(statBuf.st_size)
        )

        let fileSize = Int(statBuf.st_size)
        guard fileSize > 0 else {
            return (.data(Data()), fingerprint)
        }

        // Preserve oversize diagnostic without reading huge files into memory unnecessarily.
        if fileSize > CodeMapSyntaxEngine.parseUTF8Limit {
            return (.oversize, fingerprint)
        }

        var data = Data(count: fileSize)
        var totalRead = 0
        let readError: Int32 = data.withUnsafeMutableBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return EIO }
            while totalRead < fileSize {
                let n = read(fd, base.advanced(by: totalRead), fileSize - totalRead)
                if n > 0 {
                    totalRead += n
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    return errno
                }
            }
            return 0
        }
        if readError != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: readError) ?? .EIO)
        }
        if totalRead < fileSize {
            data.removeSubrange(totalRead ..< fileSize)
        }
        return (.data(data), fingerprint)
    }

    private func buildCodeMapValue(url: URL, readOutcome: ReadOutcome) throws -> Value {
        let data: Data
        switch readOutcome {
        case .oversize:
            return .object(["path": .string(url.path), "diagnostic": .string("source_oversize")])
        case let .data(bytes):
            data = bytes
        }
        guard let content = String(data: data, encoding: .utf8) else {
            return .object(["path": .string(url.path), "diagnostic": .string("undecodable_source")])
        }
        guard let language = CodeMapSyntaxEngine.shared.language(forFileExtension: url.pathExtension) else {
            return .object(["path": .string(url.path), "diagnostic": .string("unsupported_language")])
        }
        let snapshot = CodeMapCoreSourceSnapshot(
            rawByteCount: data.count,
            rawSHA256: CodeMapRawSourceDigest(bytes: Data(SHA256.hash(data: data))),
            decoderPolicy: .workspaceAutomaticV1,
            decodeResult: .decoded(
                CodeMapDecodedSource(text: content, detectedEncodingRawValue: String.Encoding.utf8.rawValue)
            )
        )
        let outcome = try CodeMapSyntaxArtifactBuilder.build(source: snapshot, language: language)
        switch outcome {
        case let .ready(artifact):
            return .object([
                "path": .string(url.path),
                "language": .string(language.rawValue),
                "signatures": .string(artifact.apiDescription)
            ])
        case .readyNoSymbols:
            return .object([
                "path": .string(url.path),
                "language": .string(language.rawValue),
                "signatures": .string(""),
                "diagnostic": .string("no_symbols")
            ])
        case .oversize:
            return .object(["path": .string(url.path), "diagnostic": .string("source_oversize")])
        case .parseFailed:
            return .object(["path": .string(url.path), "diagnostic": .string("parse_failed")])
        case .decodeFailed:
            return .object(["path": .string(url.path), "diagnostic": .string("decode_failed")])
        }
    }

    private func runOffCooperativePool<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let value = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try operation() })
            }
        }
        try Task.checkCancellation()
        return value
    }
}
