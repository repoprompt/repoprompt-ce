import CryptoKit
import Darwin
import Foundation
import MCP
import os
import RepoPromptCodeMapCore

/// Session-local code maps. Validate identity and freshness on an admitted descriptor before reuse.
package final class HeadlessCodeMapCache: Sendable {
    package struct Metrics: Equatable {
        package let hits: Int
        package let misses: Int
        package let entryCount: Int
    }

    private struct FileFingerprint: Equatable {
        let device: dev_t
        let inode: ino_t
        let modified: Int
        let modifiedNanos: Int
        let changed: Int
        let changedNanos: Int
        let fileSize: Int64

        init(_ fd: Int32) throws {
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard info.st_mode & S_IFMT == S_IFREG else { throw MCPDomainHeadlessFileReader.ReadError.notRegularFile }
            device = info.st_dev
            inode = info.st_ino
            modified = info.st_mtimespec.tv_sec
            modifiedNanos = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
            fileSize = info.st_size
        }
    }

    private struct CacheEntry {
        let fingerprint: FileFingerprint
        let value: Value
        let byteCount: Int
        var lastAccessTick: UInt64
    }

    private struct CacheState {
        var entries: [String: CacheEntry] = [:]
        var accessTick: UInt64 = 0
        var byteCount = 0
        var hits = 0
        var misses = 0
    }

    private enum ReadOutcome {
        case hit(Value)
        case source(Data, FileFingerprint)
        case oversize
    }

    private let maxEntries: Int
    private let maxBytes: Int
    private let state = OSAllocatedUnfairLock(initialState: CacheState())

    package init(maxEntries: Int = 1024, maxBytes: Int = 16 * 1024 * 1024) {
        self.maxEntries = max(1, maxEntries)
        self.maxBytes = max(0, maxBytes)
    }

    package func metrics() -> Metrics {
        state.withLock { current in
            Metrics(hits: current.hits, misses: current.misses, entryCount: current.entries.count)
        }
    }

    /// Each child owns at most one file at a time. Never wait for CPU while holding an I/O permit.
    package func resolveAll(_ urls: [URL], maxWorkers: Int = 8) async throws -> [Value] {
        try Task.checkCancellation()
        guard !urls.isEmpty else { return [] }
        let workers = min(urls.count, max(1, maxWorkers), 8, ContentReadConcurrencyCapacity.maximumConcurrentReads)
        return try await withThrowingTaskGroup(of: (Int, Value).self) { group in
            var ordered = [Value](repeating: .null, count: urls.count)
            for i in 0 ..< workers {
                group.addTask { try await (i, self.resolveOne(urls[i])) }
            }
            var next = workers
            for try await (index, value) in group {
                try Task.checkCancellation()
                ordered[index] = value
                if next < urls.count {
                    let i = next
                    group.addTask { try await (i, self.resolveOne(urls[i])) }
                    next += 1
                }
            }
            return ordered
        }
    }

    private func resolveOne(_ url: URL) async throws -> Value {
        let reservation = try await HostResourceBudget.shared.reserveContent()
        defer { reservation.release() }
        let result = try await DomainBlockingIO.runAdmitted(.io) { cancellation in
            let path = try MCPDomainHeadlessFileReader.physicalPath(url)
            let fd = try MCPDomainHeadlessFileReader.openWithoutSymlinks(path)
            defer { close(fd) }
            let fingerprint = try FileFingerprint(fd)
            try cancellation.check()
            if fingerprint.fileSize > CodeMapSyntaxEngine.parseUTF8Limit { return ReadOutcome.oversize }
            if let value = self.lookup(key: url.path, fingerprint: fingerprint) { return .hit(value) }
            let data = try MCPDomainHeadlessFileReader.readExactly(
                fd, count: Int(fingerprint.fileSize), cancellation: cancellation
            )
            guard try FileFingerprint(fd) == fingerprint else {
                throw MCPDomainHeadlessFileReader.ReadError.changedDuringRead
            }
            return .source(data, fingerprint)
        }
        switch result {
        case let .hit(value):
            return value
        case .oversize:
            return .object(["path": .string(url.path), "diagnostic": .string("source_oversize")])
        case let .source(data, fingerprint):
            reservation.captured(utf8Bytes: data.count)
            let value = try await DomainBlockingIO.runAdmitted(.cpu) { cancellation in
                try cancellation.check()
                return try self.buildCodeMapValue(url: url, data: data)
            }
            try Task.checkCancellation()
            store(key: url.path, fingerprint: fingerprint, value: value)
            return value
        }
    }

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
        // This DTO retains only a path, short diagnostic/language fields, and optional signatures.
        let size = key.utf8.count * 2 + 256 + (value.objectValue?["signatures"]?.stringValue?.utf8.count ?? 0)
        state.withLock { current in
            current.misses += 1
            if let old = current.entries.removeValue(forKey: key) {
                current.byteCount -= old.byteCount
            }
            guard size <= maxBytes else { return }
            if current.entries.count >= maxEntries || current.byteCount + size > maxBytes {
                let oldest = current.entries.sorted { $0.value.lastAccessTick < $1.value.lastAccessTick }
                for entry in oldest {
                    current.entries.removeValue(forKey: entry.key)
                    current.byteCount -= entry.value.byteCount
                    if current.entries.count < maxEntries, current.byteCount + size <= maxBytes { break }
                }
            }
            current.accessTick &+= 1
            current.entries[key] = CacheEntry(
                fingerprint: fingerprint, value: value, byteCount: size, lastAccessTick: current.accessTick
            )
            current.byteCount += size
        }
    }

    private func buildCodeMapValue(url: URL, data: Data) throws -> Value {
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
}
