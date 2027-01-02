import Foundation

package enum AppSearchEngineError: LocalizedError, Equatable {
    case launchFailed(String)
    case incompatible(String)
    case stopped
    case timedOut
    case malformedReply
    case rejected(code: String, message: String)

    package var errorDescription: String? {
        switch self {
        case let .launchFailed(reason): "The Blood search engine could not start. \(reason)"
        case let .incompatible(reason): "This executable is not a compatible Blood search engine. \(reason)"
        case .stopped: "The Blood search engine stopped unexpectedly."
        case .timedOut: "The Blood search engine did not reply in time."
        case .malformedReply: "The Blood search engine sent an invalid reply."
        case let .rejected(code, message): "The Blood search engine rejected the request (\(code)): \(message)"
        }
    }
}

/// One `rpce-blood --app-engine` child speaking newline-delimited JSON over stdio.
/// The child exits when its stdin closes, so it cannot outlive the app.
package actor AppSearchEngineClient {
    package static let protocolVersion = 1
    private static let engineName = "rpce-blood-app-engine"
    /// The engine retains this many file lists, dropping the oldest first.
    private static let maxCatalogs = 8

    private struct Request: Encodable {
        let id: UInt64
        let op: String
        var catalog: String?
        var paths: [String]?
        var needles: [String]?
    }

    private struct Reply: Decodable {
        let id: UInt64
        let ok: Bool
        let code: String?
        let message: String?
        let engine: String?
        let `protocol`: Int?
        let version: String?
        let ordinals: [Int]?
    }

    private struct Catalog {
        let key: String
        let paths: [String]
    }

    package private(set) var version = ""
    package private(set) var isClosed = false

    private let stdin: FileHandle
    private let output: FileHandleChunkChannel
    private let errorOutput: FileHandleChunkChannel
    private let observer: ChildProcessExitObserver
    private let processGroupID: pid_t?
    private let writeQueue = DispatchQueue(label: "com.repoprompt.app-search-engine.write", qos: .userInitiated)
    private var pending: [UInt64: CheckedContinuation<Reply, Error>] = [:]
    private var lineBuffer = Data()
    private var nextRequestID: UInt64 = 1
    private var nextCatalogNumber = 1
    private var catalogs: [Catalog] = []

    private init(child: SpawnedProcess, stdin: FileHandle, observer: ChildProcessExitObserver) {
        self.stdin = stdin
        self.observer = observer
        processGroupID = child.processGroupID
        output = FileHandleChunkChannel(adopting: child.stdout, label: "com.repoprompt.app-search-engine.stdout")
        errorOutput = FileHandleChunkChannel(adopting: child.stderr, label: "com.repoprompt.app-search-engine.stderr")
    }

    /// Starts the engine and checks its identity and protocol before returning it.
    package static func launch(executablePath: String) async throws -> AppSearchEngineClient {
        let child: SpawnedProcess
        do {
            child = try ProcessLauncher.spawn(
                command: executablePath,
                arguments: ["--app-engine"],
                environment: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()],
                workingDirectory: nil,
                purpose: .tool
            )
        } catch {
            throw AppSearchEngineError.launchFailed(error.localizedDescription)
        }
        let observer = ChildProcessExitObserver.observe(pid: child.pid)
        guard let stdin = child.stdin else {
            await ProcessTermination.terminateObservedProcessFamily(observer: observer, processGroupID: child.processGroupID)
            throw AppSearchEngineError.launchFailed("Its input pipe is missing.")
        }
        let client = AppSearchEngineClient(child: child, stdin: stdin, observer: observer)
        do {
            try await client.handshake()
            return client
        } catch {
            await client.shutdown()
            throw error
        }
    }

    private func handshake() async throws {
        let stream = output.stream
        Task { [weak self] in
            for await chunk in stream {
                await self?.receive(chunk)
            }
            await self?.close(.stopped)
        }
        // Drain diagnostics so a chatty child can never block on a full pipe.
        let errors = errorOutput.stream
        Task { for await _ in errors {} }

        let hello: Reply
        do {
            // Another program may ignore the flag and wait forever, so this deadline is short.
            hello = try await send(op: "hello", timeout: .seconds(5))
        } catch AppSearchEngineError.stopped, AppSearchEngineError.timedOut, AppSearchEngineError.malformedReply {
            throw AppSearchEngineError.incompatible("It did not answer the engine handshake.")
        }
        guard hello.engine == Self.engineName else {
            throw AppSearchEngineError.incompatible("It did not identify itself as rpce-blood.")
        }
        guard hello.protocol == Self.protocolVersion else {
            let found = hello.protocol.map(String.init) ?? "unknown"
            throw AppSearchEngineError.incompatible("It uses engine protocol \(found); this app needs \(Self.protocolVersion).")
        }
        version = hello.version ?? "unknown"
    }

    /// Positions in `paths` of files that may contain every needle. A file is left out only when
    /// the engine has proved, against current disk metadata, that a needle is absent.
    package func candidates(paths: [String], needles: [String]) async throws -> [Int] {
        do {
            return try await requestCandidates(paths: paths, needles: needles)
        } catch AppSearchEngineError.rejected(code: "unknown_catalog", _) {
            // The engine drops its lists when it reaches its memory bound, or when concurrent
            // searches open enough newer ones. Opening the list again is the documented recovery.
            catalogs.removeAll { $0.paths == paths }
            return try await requestCandidates(paths: paths, needles: needles)
        }
    }

    private func requestCandidates(paths: [String], needles: [String]) async throws -> [Int] {
        let key: String
        if let known = catalogs.first(where: { $0.paths == paths }) {
            key = known.key
        } else {
            key = "c\(nextCatalogNumber)"
            nextCatalogNumber += 1
            _ = try await send(op: "open", catalog: key, paths: paths)
            catalogs.append(Catalog(key: key, paths: paths))
            if catalogs.count > Self.maxCatalogs { catalogs.removeFirst() }
        }
        let reply = try await send(op: "candidates", catalog: key, needles: needles)
        guard let ordinals = reply.ordinals, ordinals.allSatisfy(paths.indices.contains) else {
            close(.malformedReply)
            throw AppSearchEngineError.malformedReply
        }
        return ordinals
    }

    package func shutdown() {
        close(.stopped)
    }

    private func send(
        op: String,
        catalog: String? = nil,
        paths: [String]? = nil,
        needles: [String]? = nil,
        timeout: Duration = .seconds(60)
    ) async throws -> Reply {
        try Task.checkCancellation()
        guard !isClosed else { throw AppSearchEngineError.stopped }
        let id = nextRequestID
        nextRequestID += 1
        var line = try JSONEncoder().encode(Request(id: id, op: op, catalog: catalog, paths: paths, needles: needles))
        line.append(0x0A)
        let deadline = Task { [weak self] in
            try await Task.sleep(for: timeout)
            await self?.expire(id)
        }
        defer { deadline.cancel() }
        let reply = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                if Task.isCancelled {
                    cancel(id)
                    return
                }
                writeQueue.async { [stdin, line] in
                    do {
                        try FDWriteSupport.writeAll(line, to: stdin.fileDescriptor)
                    } catch {
                        Task { await self.close(.stopped) }
                    }
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
        guard reply.ok else {
            throw AppSearchEngineError.rejected(code: reply.code ?? "unknown", message: reply.message ?? "")
        }
        return reply
    }

    private func cancel(_ id: UInt64) {
        pending.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func expire(_ id: UInt64) {
        guard pending[id] != nil else { return }
        close(.timedOut)
    }

    private func receive(_ chunk: Data) {
        guard !isClosed else { return }
        var rest = chunk[...]
        while let newline = rest.firstIndex(of: 0x0A) {
            lineBuffer.append(rest[..<newline])
            rest = rest[rest.index(after: newline)...]
            guard let reply = try? JSONDecoder().decode(Reply.self, from: lineBuffer) else {
                close(.malformedReply)
                return
            }
            lineBuffer.removeAll(keepingCapacity: true)
            // A cancelled request has no waiter left, so its late reply is dropped.
            pending.removeValue(forKey: reply.id)?.resume(returning: reply)
        }
        lineBuffer.append(rest)
    }

    private func close(_ reason: AppSearchEngineError) {
        guard !isClosed else { return }
        isClosed = true
        let waiters = pending.values
        pending.removeAll()
        for waiter in waiters {
            waiter.resume(throwing: reason)
        }
        writeQueue.async { [stdin] in try? stdin.close() }
        Task.detached(priority: .utility) { [observer, processGroupID, output, errorOutput] in
            await ProcessTermination.terminateObservedProcessFamily(observer: observer, processGroupID: processGroupID)
            output.close()
            errorOutput.close()
        }
    }
}
