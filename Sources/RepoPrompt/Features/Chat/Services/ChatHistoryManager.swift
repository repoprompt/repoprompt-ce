import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptShared
import SwiftUI

/// Error definitions analogous to ChatSessionError:
enum ChatDataError: Error {
    case invalidFilename(String)
    case decodingFailed(Error)
    case loadFailed(Error)
    case saveFailed(Error)
}

/// Lightweight metadata for chat session listing
struct ChatSessionMeta {
    let id: UUID
    let shortID: String
    let composeTabID: UUID?
    let name: String
    let lastModified: Date
    let selectedFilePaths: [String]
    let messageCount: Int
}

/// Failure information for a chat session stub load in a batch.
struct ChatSessionStubLoadFailure {
    let index: Int
    let fileURL: URL
    let message: String
}

/// Ordered result for bounded concurrent chat session stub loading.
struct ChatSessionStubLoadBatchResult {
    let sessions: [ChatSession]
    let failures: [ChatSessionStubLoadFailure]
    let requestedCount: Int

    var loadedCount: Int {
        sessions.count
    }

    var failedCount: Int {
        failures.count
    }
}

enum ChatSessionLookupResult {
    case notFound
    case unique(ChatSession)
    case ambiguous
}

/// Chat history limit options
public enum ChatHistoryLimit: Int, CaseIterable {
    case fifty = 50
    case twoHundred = 200
    case unlimited = -1

    public var displayName: String {
        switch self {
        case .fifty:
            "50 sessions"
        case .twoHundred:
            "200 sessions"
        case .unlimited:
            "No limit"
        }
    }

    public static func from(rawValue: Int) -> ChatHistoryLimit {
        ChatHistoryLimit(rawValue: rawValue) ?? .unlimited
    }
}

#if DEBUG
    private final class ChatWorkspaceRootOverride: @unchecked Sendable {
        private let lock = NSLock()
        private var root: URL?

        func get() -> URL? {
            lock.lock()
            defer { lock.unlock() }
            return root
        }

        func set(_ root: URL?) {
            lock.lock()
            self.root = root?.standardizedFileURL
            lock.unlock()
        }
    }
#endif

/// An actor that reads/writes ChatSessions from each workspace's "Chats" folder.
/// (Refactored to remove Task.detached usage but keep method signatures & behavior identical.)
actor ChatDataService {
    /// The JSON decoder we'll use
    private let decoder = JSONDecoder()

    private let workspaceStorageDirectory: URL?

    init(workspaceStorageDirectory: URL? = nil) {
        self.workspaceStorageDirectory = workspaceStorageDirectory
    }

    private static let fileSaveQueue = DispatchQueue(label: "com.repoprompt.chatDataServiceFileSaveQueue")

    #if DEBUG
        private static let workspaceRootOverride = ChatWorkspaceRootOverride()
    #endif

    static func defaultWorkspaceRootURL() -> URL {
        let supportDirectory = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return supportDirectory
            .appendingPathComponent(MCPFilesystemIdentity.current.applicationStateDirectoryName, isDirectory: true)
            .appendingPathComponent("Workspaces", isDirectory: true)
    }

    private nonisolated static func workspaceRootURL() -> URL {
        #if DEBUG
            if let override = workspaceRootOverride.get() {
                return override
            }
        #endif
        return defaultWorkspaceRootURL()
    }

    private nonisolated static func removeItem(at url: URL) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            fileSaveQueue.async {
                do {
                    try AppProfileLocations.current.validateMetadataFile(url)
                    try FileManager.default.removeItem(at: url)
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated static func listChatSessionURLs(
        in folder: URL
    ) async throws -> [URL] {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<[URL], Error>) in
            fileSaveQueue.async {
                do {
                    let contents = try FileManager.default.contentsOfDirectory(
                        at: folder,
                        includingPropertiesForKeys: [.contentModificationDateKey],
                        options: [.skipsHiddenFiles]
                    )
                    let sortedFiles = contents.filter {
                        $0.pathExtension.lowercased() == "json"
                            && $0.lastPathComponent.hasPrefix("ChatSession-")
                    }.sorted { lhs, rhs in
                        let lhsDate = (try? lhs.resourceValues(
                            forKeys: [.contentModificationDateKey]
                        ))?.contentModificationDate ?? .distantPast
                        let rhsDate = (try? rhs.resourceValues(
                            forKeys: [.contentModificationDateKey]
                        ))?.contentModificationDate ?? .distantPast
                        return lhsDate > rhsDate
                    }

                    continuation.resume(returning: sortedFiles)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    #if DEBUG
        nonisolated static func test_setWorkspaceRootOverride(_ root: URL?) async {
            await withCheckedContinuation { continuation in
                fileSaveQueue.async {
                    workspaceRootOverride.set(root)
                    continuation.resume()
                }
            }
        }

        nonisolated static func test_drainFileSaveQueue() async {
            await withCheckedContinuation { continuation in
                fileSaveQueue.async { continuation.resume() }
            }
        }

        nonisolated static func test_workspaceRootURL() -> URL {
            workspaceRootURL()
        }
    #endif

    /// Prepares a retired workspace's Oracle chat copies without changing either storage tree.
    /// This deliberately enumerates the directory directly: `listChatSessions` enforces the user's
    /// history limit and may delete old files, which must never happen during consolidation.
    nonisolated static func prepareWorkspaceSessionRehome(
        from sourceWorkspace: WorkspaceModel,
        to destinationWorkspace: WorkspaceModel
    ) async throws -> WorkspaceSessionSidecarPreparedBatch? {
        let sourceWorkspaceDirectory = resolvedWorkspaceFolderURL(for: sourceWorkspace)
        let destinationWorkspaceDirectory = resolvedWorkspaceFolderURL(for: destinationWorkspace)
        let canonicalWorkspaceID = destinationWorkspace.id
        return try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<WorkspaceSessionSidecarPreparedBatch?, Error>) in
            fileSaveQueue.async {
                do {
                    let sourceFolder = sourceWorkspaceDirectory
                        .appendingPathComponent("Chats", isDirectory: true)
                        .standardizedFileURL
                    let destinationFolder = destinationWorkspaceDirectory
                        .appendingPathComponent("Chats", isDirectory: true)
                        .standardizedFileURL
                    try WorkspaceSessionSidecarMigration.validateDistinctSessionFolders(
                        source: sourceFolder,
                        destination: destinationFolder
                    )
                    let prepared = try WorkspaceSessionSidecarMigration.prepareCopies(
                        from: sourceFolder,
                        to: destinationFolder,
                        filenamePrefix: "ChatSession-",
                        canonicalWorkspaceID: canonicalWorkspaceID
                    )
                    // Group ownership includes the workspace ID. Moving only its
                    // projections would orphan canonical history; retain the duplicate
                    // until consolidation can migrate both authorities together.
                    for copy in prepared {
                        let header = try JSONSerialization.jsonObject(with: copy.expectedSourceData) as? [String: Any]
                        if let groupID = header?["oracleGroupID"], !(groupID is NSNull),
                           (header?["workspaceID"] as? String).flatMap(UUID.init(uuidString:)) != canonicalWorkspaceID
                        {
                            throw WorkspaceSessionSidecarMigrationError.oracleGroupOwnerChange(copy.sourceURL)
                        }
                    }
                    continuation.resume(returning: WorkspaceSessionSidecarPreparedBatch(
                        sourceFolder: sourceFolder,
                        destinationFolder: destinationFolder,
                        filenamePrefix: "ChatSession-",
                        copies: prepared
                    ))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Commits one already-preflighted Chat batch on the existing serialized file queue.
    nonisolated static func commitWorkspaceSessionRehome(
        _ batch: WorkspaceSessionSidecarPreparedBatch
    ) async throws {
        try await withCheckedThrowingContinuation { continuation in
            fileSaveQueue.async {
                do {
                    try WorkspaceSessionSidecarMigration.commitPreparedBatch(batch)
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Lightweight decode helpers

    private struct ChatSessionHeader: Decodable {
        struct StoredMessageHeader: Decodable {
            let id: UUID
        }

        let id: UUID
        let workspaceID: UUID?
        let composeTabID: UUID?
        let agentModeSessionID: UUID?
        let agentModeRunID: UUID?
        let oracleGroupID: UUID?
        let oracleLaneIndex: Int?
        let oracleGroupSize: Int?
        let oracleModelRaw: String?
        let name: String
        let savedAt: Date
        let shortID: String?
        let selectedFilePaths: [String]?
        let selectedPromptIDs: [UUID]?
        let preferredAIModel: String?
        let selectedChatPresetID: UUID?
        let oracleExecutionAuthority: OracleExecutionAuthority?
        let messageCount: Int?
        let messages: [StoredMessageHeader]?
    }

    /// Read the chat history limit setting
    private var chatHistoryLimit: ChatHistoryLimit {
        let rawValue = UserDefaults.standard.integer(forKey: "chatHistoryLimit")
        // Default to 50 sessions if no setting exists
        return rawValue == 0 ? .fifty : ChatHistoryLimit.from(rawValue: rawValue)
    }

    // MARK: - Public API

    /// Encode off the main actor and outside the commit queue. The final rename shares the
    /// legacy save/delete queue and the admitting actor turn, so a stale writer cannot
    /// publish a queued response after Stop or switch to a new writer with the same ID.
    func saveOracleSession(
        _ session: ChatSession,
        for workspace: WorkspaceModel,
        requireCurrent: @MainActor @Sendable () async throws -> Void,
        requireHistory: @MainActor @Sendable () throws -> Void = {}
    ) async throws -> ChatSession {
        let folder = try ensureChatsFolder(for: workspace)
        let destination = folder.appendingPathComponent("ChatSession-\(session.id.uuidString).json")
        let staged = folder.appendingPathComponent(".Oracle-\(UUID().uuidString).tmp")
        try AppProfileLocations.current.validateMetadataFile(destination)
        let expectedFileNumber: NSNumber?
        if session.fileURL != nil {
            // ChatDataService writers replace files atomically. Read the version before
            // decoding, then compare again under the queue when installing this version.
            expectedFileNumber = try Self.fileNumber(destination)
            let prior = try Self.loadChatSessionStubFromDisk(from: destination)
            guard prior.id == session.id, prior.savedAt == session.savedAt else {
                throw ChatToolError.invalidParams("Oracle conversation changed during execution")
            }
        } else { expectedFileNumber = nil }

        var copy = session
        copy.savedAt = Date()
        copy.fileURL = destination
        defer { try? FileManager.default.removeItem(at: staged) }
        try JSONEncoder().encode(copy).write(to: staged, options: .withoutOverwriting)
        try await Self.publishOracleSession(staged, to: destination, replacing: expectedFileNumber, requireCurrent: requireCurrent, requireHistory: requireHistory)
        return copy
    }

    private nonisolated static func fileNumber(_ url: URL) throws -> NSNumber {
        guard let number = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber else {
            throw ChatToolError.invalidParams("Cannot verify Oracle history file identity")
        }
        return number
    }

    @MainActor
    private static func publishOracleSession(
        _ staged: URL,
        to destination: URL,
        replacing number: NSNumber?,
        requireCurrent: @MainActor @Sendable () async throws -> Void,
        requireHistory: @MainActor @Sendable () throws -> Void
    ) async throws {
        try await requireCurrent()
        try Task.checkCancellation()
        try requireHistory()
        try fileSaveQueue.sync {
            try AppProfileLocations.current.validateMetadataFile(destination)
            if let number {
                guard try fileNumber(destination) == number else { throw ChatToolError.invalidParams("Oracle conversation changed during execution") }
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
            } else {
                try FileManager.default.moveItem(at: staged, to: destination)
            }
        }
    }

    /// Save a ChatSession for a given workspace, returning the file URL on success.
    /// Performs file I/O inline (still off the main thread due to actor isolation).
    func saveChatSession(
        _ session: ChatSession,
        for workspace: WorkspaceModel
    ) async throws -> URL {
        // 1) Get "Chats" folder
        let chatsFolder = try ensureChatsFolder(for: workspace)

        // 2) Build file URL
        let filename = "ChatSession-\(session.id.uuidString).json"
        let fileURL = chatsFolder.appendingPathComponent(filename)

        // 3) Update session with file path & timestamp and capture it as a constant copy
        var sessionToSave = session
        sessionToSave.fileURL = fileURL
        sessionToSave.savedAt = Date()
        let sessionCopy = sessionToSave // constant copy to capture in the closure

        // 4) Encode & write using a fresh encoder inside the shared static queue
        return try await withCheckedThrowingContinuation { continuation in
            Self.fileSaveQueue.async {
                do {
                    let freshEncoder = JSONEncoder() // Use a fresh encoder
                    let data = try freshEncoder.encode(sessionCopy)
                    try AppProfileLocations.current.validateMetadataFile(fileURL)
                    try data.write(to: fileURL, options: .atomic)
                    continuation.resume(returning: fileURL)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Load a current ChatSession from disk.
    func loadChatSession(
        from fileURL: URL
    ) async throws -> ChatSession {
        let filename = fileURL.lastPathComponent
        guard filename.hasPrefix("ChatSession-"), filename.hasSuffix(".json") else {
            throw ChatDataError.invalidFilename(filename)
        }

        do {
            // Use memory-mapped reads to reduce peak memory pressure for large sessions
            let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            var session = try decoder.decode(ChatSession.self, from: data)
            session.fileURL = fileURL
            return session
        } catch {
            throw ChatDataError.loadFailed(error)
        }
    }

    private enum ChatSessionStubLoadOutcome {
        case success(index: Int, session: ChatSession)
        case failure(index: Int, fileURL: URL, message: String)
    }

    /// Load a lightweight `ChatSession` suitable for session lists without decoding full message text.
    func loadChatSessionStub(from fileURL: URL) async throws -> ChatSession {
        try Self.loadChatSessionStubFromDisk(from: fileURL)
    }

    /// Load multiple lightweight `ChatSession` stubs with bounded concurrency, preserving input order.
    nonisolated func loadChatSessionStubs(
        from files: [URL],
        maxConcurrent: Int
    ) async -> ChatSessionStubLoadBatchResult {
        guard !files.isEmpty else {
            return ChatSessionStubLoadBatchResult(sessions: [], failures: [], requestedCount: 0)
        }

        let effectiveLimit = min(max(1, maxConcurrent), files.count)
        var outcomes = [ChatSessionStubLoadOutcome?](repeating: nil, count: files.count)
        var nextIndexToSchedule = 0

        await withTaskGroup(of: ChatSessionStubLoadOutcome.self) { group in
            func schedule(_ index: Int) {
                let fileURL = files[index]
                group.addTask {
                    do {
                        let lease = try await HostResourceBudget.shared.acquire(.io)
                        defer { lease.release() }
                        try Task.checkCancellation()
                        let session = try Self.loadChatSessionStubFromDisk(from: fileURL)
                        return .success(index: index, session: session)
                    } catch {
                        return .failure(index: index, fileURL: fileURL, message: String(describing: error))
                    }
                }
            }

            while nextIndexToSchedule < effectiveLimit {
                schedule(nextIndexToSchedule)
                nextIndexToSchedule += 1
            }

            while let outcome = await group.next() {
                switch outcome {
                case let .success(index, _), let .failure(index, _, _):
                    outcomes[index] = outcome
                }

                if nextIndexToSchedule < files.count {
                    schedule(nextIndexToSchedule)
                    nextIndexToSchedule += 1
                }
            }
        }

        var sessions: [ChatSession] = []
        var failures: [ChatSessionStubLoadFailure] = []
        sessions.reserveCapacity(files.count)
        failures.reserveCapacity(files.count)

        for outcome in outcomes {
            guard let outcome else { continue }
            switch outcome {
            case let .success(_, session):
                sessions.append(session)
            case let .failure(index, fileURL, message):
                failures.append(ChatSessionStubLoadFailure(index: index, fileURL: fileURL, message: message))
            }
        }

        return ChatSessionStubLoadBatchResult(
            sessions: sessions,
            failures: failures,
            requestedCount: files.count
        )
    }

    private nonisolated static func loadChatSessionStubFromDisk(from fileURL: URL) throws -> ChatSession {
        let filename = fileURL.lastPathComponent
        guard filename.hasPrefix("ChatSession-"), filename.hasSuffix(".json") else {
            throw ChatDataError.invalidFilename(filename)
        }

        do {
            // Use memory-mapped reads to reduce peak memory pressure when listing many sessions
            let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            let header = try JSONDecoder().decode(ChatSessionHeader.self, from: data)
            let count = header.messageCount ?? header.messages?.count ?? 0

            let shortID = header.shortID ?? ChatSession.makeShortID(name: header.name, uuid: header.id)

            return ChatSession(
                id: header.id,
                workspaceID: header.workspaceID,
                composeTabID: header.composeTabID,
                agentModeSessionID: header.agentModeSessionID,
                agentModeRunID: header.agentModeRunID,
                oracleGroupID: header.oracleGroupID,
                oracleLaneIndex: header.oracleLaneIndex,
                oracleGroupSize: header.oracleGroupSize,
                oracleModelRaw: header.oracleModelRaw,
                name: header.name,
                savedAt: header.savedAt,
                fileURL: fileURL,
                messages: [],
                selectedFilePaths: header.selectedFilePaths ?? [],
                selectedPromptIDs: header.selectedPromptIDs ?? [],
                preferredAIModel: header.preferredAIModel,
                selectedChatPresetID: header.selectedChatPresetID,
                oracleExecutionAuthority: header.oracleExecutionAuthority,
                messageCount: count,
                shortID: shortID
            )
        } catch {
            throw ChatDataError.loadFailed(error)
        }
    }

    /// Returns a list of "ChatSession-xxx.json" files in the workspace’s Chats folder, sorted by mod date desc.
    func listChatSessions(for workspace: WorkspaceModel) async throws -> [URL] {
        let sortedFiles = try await chatSessionFiles(for: workspace)

        // Apply the limit to logical conversations, not projection files. If any
        // header is unreadable, retain everything: an unreadable projection may
        // belong to a canonical group and must never be deleted independently.
        let limit = chatHistoryLimit
        guard limit != .unlimited else { return sortedFiles }
        var sessionsByURL: [URL: ChatSession] = [:]
        for url in sortedFiles {
            guard let session = try? Self.loadChatSessionStubFromDisk(from: url) else {
                return sortedFiles
            }
            sessionsByURL[url] = session
        }
        enum ConversationKey: Hashable {
            case group(UUID)
            case single(UUID)
        }
        var orderedKeys: [ConversationKey] = []
        for url in sortedFiles {
            guard let session = sessionsByURL[url] else { continue }
            let key = session.oracleGroupID.map(ConversationKey.group) ?? .single(session.id)
            if !orderedKeys.contains(key) { orderedKeys.append(key) }
        }
        guard orderedKeys.count > limit.rawValue else { return sortedFiles }
        let staleKeys = Set(orderedKeys.dropFirst(limit.rawValue))
        var deletedURLs = Set<URL>()
        for key in staleKeys {
            let urls = sortedFiles.filter { url in
                guard let session = sessionsByURL[url] else { return false }
                return (session.oracleGroupID.map(ConversationKey.group) ?? .single(session.id)) == key
            }
            switch key {
            case let .single(id):
                for url in urls where await Self.pruneInactiveSingle(at: url, id: id) {
                    deletedURLs.insert(url)
                }
            case let .group(rawGroupID):
                guard let seed = urls.compactMap({ sessionsByURL[$0] }).first,
                      let tabID = seed.composeTabID,
                      let owner = try? OracleConversationOwner(
                          kind: "app-tab",
                          identifier: "workspace:\(seed.workspaceID?.uuidString ?? "none"):tab:\(tabID.uuidString)"
                      )
                else { continue }
                let store = AppDomainRuntimeComposition.shared.oracleConversationStore
                do {
                    guard let group = try await store.load(
                        groupID: OracleGroupID(rawValue: rawGroupID),
                        owner: owner
                    ) else { continue }
                    try await store.delete(
                        groupID: group.group.id,
                        owner: owner,
                        expectedRevision: group.revision
                    )
                    for url in urls where await (try? Self.removeItem(at: url)) != nil {
                        deletedURLs.insert(url)
                    }
                } catch {
                    continue
                }
            }
        }
        return sortedFiles.filter { !deletedURLs.contains($0) }
    }

    @MainActor
    private static func pruneInactiveSingle(at url: URL, id: UUID) -> Bool {
        guard OracleHistoryAdmission.shared.activeTurn(for: id) == nil else { return false }
        do {
            return try fileSaveQueue.sync {
                try AppProfileLocations.current.validateMetadataFile(url)
                // The listing prefetched the date used for ranking. A turn may have
                // finished since then and atomically replaced this formerly stale file.
                let current = URL(fileURLWithPath: url.path)
                guard let rankedDate = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                      try current.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == rankedDate else { return false }
                try FileManager.default.removeItem(at: url)
                return true
            }
        } catch {
            return false
        }
    }

    func activeOraclePromptSelection(chatID: UUID, tabID: UUID, workspace: WorkspaceModel) async throws -> [UUID]? {
        guard let session = try await oracleSession(id: chatID, workspace: workspace),
              session.workspaceID == workspace.id, session.composeTabID == tabID else { return nil }
        return session.selectedPromptIDs
    }

    func oracleSession(id: UUID, workspace: WorkspaceModel) async throws -> ChatSession? {
        let url = workspaceFolder(for: workspace).appendingPathComponent("Chats/ChatSession-\(id.uuidString).json")
        try AppProfileLocations.current.validateMetadataFile(url)
        let session: ChatSession
        do {
            session = try await loadChatSession(from: url)
        } catch let ChatDataError.loadFailed(error as CocoaError) where error.code == .fileReadNoSuchFile {
            return nil
        }
        guard session.id == id else { throw ChatToolError.invalidParams("Chat file identity changed") }
        return session
    }

    /// Oracle reads must never trigger history-limit deletion.
    func chatSessionFiles(for workspace: WorkspaceModel) async throws -> [URL] {
        let folder = workspaceFolder(for: workspace).appendingPathComponent("Chats")
        try AppProfileLocations.current.validateMetadataFile(folder)
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try await Self.listChatSessionURLs(in: folder)
    }

    private func workspaceFolder(for workspace: WorkspaceModel) -> URL {
        WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: workspaceStorageDirectory ?? Self.workspaceRootURL())
    }

    /// Get metadata for recent chat sessions without loading full content
    func recentSessions(
        for workspace: WorkspaceModel,
        limit: Int = 10,
        composeTabID: UUID? = nil
    ) async throws -> [ChatSessionMeta] {
        let files = try await listChatSessions(for: workspace)
        let clampedLimit = max(limit, 0)
        guard clampedLimit > 0 else { return [] }

        var metadataList: [ChatSessionMeta] = []
        metadataList.reserveCapacity(clampedLimit)

        for fileURL in files {
            do {
                let session = try await loadChatSessionStub(from: fileURL)
                if let composeTabID, session.composeTabID != composeTabID {
                    continue
                }

                let lastModified = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? session.savedAt
                let meta = ChatSessionMeta(
                    id: session.id,
                    shortID: session.shortID,
                    composeTabID: session.composeTabID,
                    name: session.name,
                    lastModified: lastModified,
                    selectedFilePaths: session.selectedFilePaths,
                    messageCount: session.effectiveMessageCount
                )
                metadataList.append(meta)

                if metadataList.count >= clampedLimit {
                    break
                }
            } catch {
                // Skip files that can't be loaded
                continue
            }
        }

        return metadataList
    }

    /// Find a specific chat session by UUID or short ID without mutating OracleViewModel state.
    func findSession(
        for workspace: WorkspaceModel,
        id rawID: String,
        composeTabID: UUID? = nil
    ) async throws -> ChatSession? {
        switch try await findSessionResult(for: workspace, id: rawID, composeTabID: composeTabID) {
        case .notFound, .ambiguous:
            nil
        case let .unique(session):
            session
        }
    }

    func findSessionResult(
        for workspace: WorkspaceModel,
        id rawID: String,
        composeTabID: UUID? = nil
    ) async throws -> ChatSessionLookupResult {
        let trimmedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return .notFound }

        let targetUUID = UUID(uuidString: trimmedID)
        let files = try await listChatSessions(for: workspace)
        var matchingFileURL: URL?

        for fileURL in files {
            do {
                let stub = try await loadChatSessionStub(from: fileURL)
                if let composeTabID, stub.composeTabID != composeTabID {
                    continue
                }
                let matchesID = if let targetUUID {
                    stub.id == targetUUID
                } else {
                    stub.shortID == trimmedID
                }
                guard matchesID else { continue }
                guard matchingFileURL == nil else { return .ambiguous }
                matchingFileURL = fileURL
            } catch {
                continue
            }
        }

        guard let matchingFileURL else { return .notFound }
        return try await .unique(loadChatSession(from: matchingFileURL))
    }

    /// Load the most recent chat session, optionally restricted to a specific compose tab.
    func mostRecentSession(
        for workspace: WorkspaceModel,
        composeTabID: UUID? = nil
    ) async throws -> ChatSession? {
        let files = try await listChatSessions(for: workspace)

        for fileURL in files {
            do {
                let stub = try await loadChatSessionStub(from: fileURL)
                if let composeTabID, stub.composeTabID != composeTabID {
                    continue
                }
                return try await loadChatSession(from: fileURL)
            } catch {
                continue
            }
        }

        return nil
    }

    /// Delete a particular chat session file.
    func deleteChatSessionFile(_ fileURL: URL) async throws {
        try await Self.removeItem(at: fileURL)
    }

    // MARK: - Folder Helpers

    /// Creates (if needed) and returns the "Chats" subfolder for the given workspace.
    /// Uses workspace.customStoragePath if set, else the default ~Library location.
    private func ensureChatsFolder(for workspace: WorkspaceModel) throws -> URL {
        let baseFolder = try workspaceFolderURL(for: workspace)
        let chatsFolder = baseFolder.appendingPathComponent("Chats")

        try AppProfileLocations.current.validateMetadataFile(chatsFolder)
        if !FileManager.default.fileExists(atPath: chatsFolder.path) {
            try FileManager.default.createDirectory(at: chatsFolder, withIntermediateDirectories: true)
        }
        return chatsFolder
    }

    private nonisolated static func resolvedWorkspaceFolderURL(for workspace: WorkspaceModel) -> URL {
        WorkspaceSessionSidecarMigration.workspaceDirectory(
            for: workspace,
            root: workspaceRootURL()
        )
    }

    /// Return the main folder for the workspace.
    private func workspaceFolderURL(for workspace: WorkspaceModel) throws -> URL {
        let workspaceDir = workspaceFolder(for: workspace)
        try AppProfileLocations.current.validateMetadataFile(workspaceDir)
        if !FileManager.default.fileExists(atPath: workspaceDir.path) {
            try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
        }
        return workspaceDir
    }
}
