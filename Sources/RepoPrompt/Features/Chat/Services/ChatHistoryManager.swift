import Foundation
import os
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
    private struct FileMutationState {
        var revision: UInt64 = 0
        var pending = 0
    }

    private static let fileMutationStates = OSAllocatedUnfairLock(initialState: [String: FileMutationState]())

    private nonisolated static func mutationKey(_ folder: URL) -> String {
        folder.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(folder.lastPathComponent).standardizedFileURL.path
    }

    private nonisolated static func beginFileMutation(folders: [URL]) -> Set<String> {
        let keys = Set(folders.map(mutationKey))
        fileMutationStates.withLock { states in
            for path in keys {
                states[path, default: FileMutationState()].revision &+= 1
                states[path, default: FileMutationState()].pending += 1
            }
        }
        return keys
    }

    private nonisolated static func endFileMutation(_ keys: Set<String>) {
        fileMutationStates.withLock { states in
            for path in keys {
                states[path, default: FileMutationState()].revision &+= 1
                states[path, default: FileMutationState()].pending -= 1
            }
        }
    }

    private nonisolated static func settledFileRevision(folder: URL) -> UInt64? {
        let key = mutationKey(folder)
        return fileMutationStates.withLock { states in
            let state = states[key] ?? FileMutationState()
            return state.pending == 0 ? state.revision : nil
        }
    }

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

    private struct FileOwner: Decodable {
        let id: UUID
        let workspaceID: UUID?
    }

    /// Absent projections can be created or cleaned up by the group store. An existing
    /// projection must belong to this workspace and its name must match the stored ID.
    private nonisolated static func validateOwnerIfPresent(_ url: URL, location: WorkspaceSessionLocation) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return }
            throw WorkspaceSessionLocation.Failure.unavailable
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw WorkspaceSessionLocation.Failure.unavailable }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let owner = try JSONDecoder().decode(FileOwner.self, from: data)
        guard url.lastPathComponent == "ChatSession-\(owner.id.uuidString).json",
              owner.workspaceID == nil || owner.workspaceID == location.workspaceID
        else { throw WorkspaceSessionLocation.Failure.conflictingHistory }
    }

    private nonisolated static func validateRemoval(
        _ url: URL, id: UUID?, location: WorkspaceSessionLocation, pruning: Bool
    ) throws {
        let folder = location.directory.appendingPathComponent("Chats")
        guard url.isFileURL, url.deletingLastPathComponent().standardizedFileURL.path == folder.path,
              id.map({ url.lastPathComponent == "ChatSession-\($0.uuidString).json" }) != false
        else { throw WorkspaceSessionLocation.Failure.unavailable }
        try AppProfileLocations.current.validateMetadataFile(url)
        try location.validate(folder: "Chats", filename: url.lastPathComponent)
        if pruning, try location.hasSecondaryFolder("Chats") { throw WorkspaceSessionLocation.Failure.conflictingHistory }
        try validateOwnerIfPresent(url, location: location)
    }

    private nonisolated static func removeItem(at url: URL, id: UUID?, location: WorkspaceSessionLocation, pruning: Bool) async throws {
        let keys = beginFileMutation(folders: [url.deletingLastPathComponent()])
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            fileSaveQueue.async {
                let outcome = Result {
                    try validateRemoval(url, id: id, location: location, pruning: pruning)
                    try FileManager.default.removeItem(at: url)
                }
                endFileMutation(keys)
                continuation.resume(with: outcome)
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
        let source = WorkspaceSessionLocation(sourceWorkspace, root: workspaceRootURL())
        let destination = WorkspaceSessionLocation(destinationWorkspace, root: workspaceRootURL())
        let sourceWorkspaceDirectory = source.directory
        let destinationWorkspaceDirectory = destination.directory
        let canonicalWorkspaceID = destinationWorkspace.id
        return try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<WorkspaceSessionSidecarPreparedBatch?, Error>) in
            fileSaveQueue.async {
                do {
                    try source.validate(folder: "Chats")
                    try destination.validate(folder: "Chats")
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
                    let batch = try WorkspaceSessionSidecarPreparedBatch(
                        sourceFolder: sourceFolder,
                        destinationFolder: destinationFolder,
                        filenamePrefix: "ChatSession-",
                        copies: prepared,
                        sourceLocation: source,
                        destinationLocation: destination
                    )
                    continuation.resume(returning: batch)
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
        let keys = beginFileMutation(folders: [batch.sourceFolder, batch.destinationFolder])
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            fileSaveQueue.async {
                let outcome = Result { try WorkspaceSessionSidecarMigration.commitPreparedBatch(batch) }
                endFileMutation(keys)
                continuation.resume(with: outcome)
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
        let pendingStandaloneOracleTurnIDs: [UUID]?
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
        guard session.workspaceID == nil || session.workspaceID == workspace.id else { throw WorkspaceSessionLocation.Failure.unavailable }
        let location = try chatLocation(workspace, id: session.id)
        let keys = Self.beginFileMutation(folders: [location.directory.appendingPathComponent("Chats")])
        defer { Self.endFileMutation(keys) }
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
            guard prior.id == session.id, prior.savedAt == session.savedAt,
                  prior.workspaceID == nil || prior.workspaceID == workspace.id
            else {
                throw ChatToolError.invalidParams("Oracle conversation changed during execution")
            }
        } else { expectedFileNumber = nil }

        var copy = session
        copy.savedAt = Date()
        copy.fileURL = destination
        defer { try? FileManager.default.removeItem(at: staged) }
        try JSONEncoder().encode(copy).write(to: staged, options: .withoutOverwriting)
        try await Self.publishOracleSession(staged, to: destination, location: location, replacing: expectedFileNumber, requireCurrent: requireCurrent, requireHistory: requireHistory)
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
        location: WorkspaceSessionLocation,
        replacing number: NSNumber?,
        requireCurrent: @MainActor @Sendable () async throws -> Void,
        requireHistory: @MainActor @Sendable () throws -> Void
    ) async throws {
        try await requireCurrent()
        try Task.checkCancellation()
        try requireHistory()
        try fileSaveQueue.sync {
            try location.validate(folder: "Chats", filename: destination.lastPathComponent)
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
        guard session.workspaceID == nil || session.workspaceID == workspace.id else { throw WorkspaceSessionLocation.Failure.unavailable }
        // 1) Get "Chats" folder
        let location = try chatLocation(workspace, id: session.id)
        let keys = Self.beginFileMutation(folders: [location.directory.appendingPathComponent("Chats")])
        defer { Self.endFileMutation(keys) }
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
                let outcome = Result {
                    let freshEncoder = JSONEncoder()
                    let data = try freshEncoder.encode(sessionCopy)
                    try AppProfileLocations.current.validateMetadataFile(fileURL)
                    try location.validate(folder: "Chats", filename: filename)
                    try Self.validateOwnerIfPresent(fileURL, location: location)
                    try data.write(to: fileURL, options: .atomic)
                    return fileURL
                }
                continuation.resume(with: outcome)
            }
        }
    }

    enum StandaloneRecovery {
        case notFound
        case interrupted
        case saved(String)
    }

    func recoverStandaloneTurn(
        chatID: UUID, turnID: UUID, workspace: WorkspaceModel, tabID: UUID, agentSessionID: UUID
    ) async -> StandaloneRecovery {
        guard OracleBackgroundContract.isStandaloneTurnID(turnID) else { return .notFound }
        guard let location = try? chatLocation(workspace, id: chatID) else { return .notFound }
        let folder = location.directory
        let workspaceID = workspace.id
        let url = folder.appendingPathComponent("Chats/ChatSession-\(chatID.uuidString).json")
        return await withCheckedContinuation { continuation in
            Self.fileSaveQueue.async {
                guard (try? AppProfileLocations.current.validateMetadataFile(url)) != nil,
                      (try? location.validate(folder: "Chats", filename: url.lastPathComponent)) != nil,
                      let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                      let chat = try? JSONDecoder().decode(ChatSession.self, from: data),
                      chat.id == chatID, chat.workspaceID == workspaceID, chat.composeTabID == tabID,
                      chat.agentModeSessionID == agentSessionID, chat.oracleGroupID == nil
                else {
                    continuation.resume(returning: .notFound)
                    return
                }
                let matches = chat.messages.filter { $0.id == turnID }
                if matches.isEmpty {
                    let recorded = chat.pendingStandaloneOracleTurnIDs?.contains(turnID) == true
                    continuation.resume(returning: recorded ? .interrupted : .notFound)
                    return
                }
                guard matches.count == 1, let row = matches.first, !row.isUser else {
                    continuation.resume(returning: .notFound)
                    return
                }
                if row.rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continuation.resume(returning: .interrupted) }
                else { continuation.resume(returning: .saved(row.rawText)) }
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
        for workspace: WorkspaceModel? = nil,
        maxConcurrent: Int
    ) async -> ChatSessionStubLoadBatchResult {
        let location = workspace.map { WorkspaceSessionLocation($0, root: workspaceStorageDirectory ?? Self.workspaceRootURL()) }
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
                        if let location {
                            try AppProfileLocations.current.validateMetadataFile(fileURL)
                            try location.validate(folder: "Chats", filename: fileURL.lastPathComponent)
                        }
                        let session = try Self.loadChatSessionStubFromDisk(from: fileURL)
                        if let location {
                            let directory = location.directory.appendingPathComponent("Chats").standardizedFileURL
                            guard fileURL.deletingLastPathComponent().standardizedFileURL.path == directory.path,
                                  fileURL.lastPathComponent == "ChatSession-\(session.id.uuidString).json",
                                  session.workspaceID == nil || session.workspaceID == location.workspaceID
                            else { throw WorkspaceSessionLocation.Failure.unavailable }
                        }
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
                pendingStandaloneOracleTurnIDs: header.pendingStandaloneOracleTurnIDs,
                messageCount: count,
                shortID: shortID
            )
        } catch {
            throw ChatDataError.loadFailed(error)
        }
    }

    struct SavedChatAbsenceProof {
        fileprivate let workspaceID: UUID
        fileprivate let root: URL
        fileprivate let rootStamp: DirectoryStamp
        fileprivate let chatFolderStamp: DirectoryStamp?
        fileprivate let revision: UInt64
        fileprivate let tabIDs: Set<UUID>
        fileprivate let chatIDs: Set<UUID>

        func containsChat(for carrier: ComposeTabState) -> Bool {
            tabIDs.contains(carrier.id) || carrier.activeChatSessionID.map(chatIDs.contains) == true
        }
    }

    fileprivate struct DirectoryStamp: Equatable {
        let device: UInt64
        let inode: UInt64
        let modified: Date

        func sameIdentity(as other: Self) -> Bool {
            device == other.device && inode == other.inode
        }
    }

    private nonisolated static func directoryStamp(_ url: URL) throws -> DirectoryStamp {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date
        else { throw CocoaError(.fileReadUnknown) }
        return DirectoryStamp(device: device.uint64Value, inode: inode.uint64Value, modified: modified)
    }

    private nonisolated static func confirmsMissingDirectory(_ url: URL) -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
            return false
        } catch let error as CocoaError {
            return error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
        } catch {
            return false
        }
    }

    /// One strict read-only catalog scan for an explicit removal action, serialized with Chat
    /// persistence. The ordinary catalog listing can prune history and is not an absence proof.
    nonisolated static func savedChatAbsenceProof(workspace: WorkspaceModel) async -> SavedChatAbsenceProof? {
        await withCheckedContinuation { continuation in
            fileSaveQueue.async {
                let proof: SavedChatAbsenceProof? = try? scanSavedChatAbsence(workspace: workspace)
                continuation.resume(returning: proof)
            }
        }
    }

    private nonisolated static func scanSavedChatAbsence(workspace: WorkspaceModel) throws -> SavedChatAbsenceProof? {
        let location = WorkspaceSessionLocation(workspace, root: workspaceRootURL())
        try location.validate(folder: "Chats")
        guard try !location.hasSecondaryFolder("Chats") else { return nil }
        let root = location.directory
        let folder = root.appendingPathComponent("Chats")
        guard let revision = settledFileRevision(folder: folder) else { return nil }
        try AppProfileLocations.current.validateMetadataFile(folder)
        let files = FileManager.default
        let rootStamp = try directoryStamp(root)
        let children = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let hasFolder = children.contains { $0.lastPathComponent.caseInsensitiveCompare("Chats") == .orderedSame }
        let stamp = try hasFolder ? directoryStamp(folder) : nil
        var tabIDs = Set<UUID>()
        var chatIDs = Set<UUID>()
        if hasFolder {
            for url in try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                guard url.lastPathComponent.hasPrefix("ChatSession-"), url.pathExtension.lowercased() == "json" else { continue }
                try location.validate(folder: "Chats", filename: url.lastPathComponent)
                try AppProfileLocations.current.validateMetadataFile(url)
                let session = try loadChatSessionStubFromDisk(from: url)
                guard session.workspaceID == nil || session.workspaceID == workspace.id,
                      url.lastPathComponent == "ChatSession-\(session.id.uuidString).json" else { return nil }
                if let tabID = session.composeTabID {
                    tabIDs.insert(tabID)
                }
                chatIDs.insert(session.id)
                let filenameID = url.deletingPathExtension().lastPathComponent.dropFirst("ChatSession-".count)
                if let id = UUID(uuidString: String(filenameID)) {
                    chatIDs.insert(id)
                }
            }
        }
        let proof = SavedChatAbsenceProof(
            workspaceID: workspace.id,
            root: root,
            rootStamp: rootStamp,
            chatFolderStamp: stamp,
            revision: revision,
            tabIDs: tabIDs,
            chatIDs: chatIDs
        )
        return isSavedChatAbsenceProofCurrent(proof, workspace: workspace) ? proof : nil
    }

    /// Constant-time storage freshness fence. Submitted/completed writes invalidate the proof;
    /// directory identity/mtime catches out-of-band atomic creation or replacement. This is
    /// not a filesystem lock: the MainActor tab-work admission at the sole app save ingress
    /// (OracleViewModel.autosaveSession) excludes target writes through carrier publication.
    nonisolated static func confirmsNoSavedChat(_ proof: SavedChatAbsenceProof, for carrier: ComposeTabState, workspace: WorkspaceModel) -> Bool {
        !proof.containsChat(for: carrier)
            && isSavedChatAbsenceProofCurrent(proof, workspace: workspace)
    }

    nonisolated static func isSavedChatAbsenceProofCurrent(_ proof: SavedChatAbsenceProof, workspace: WorkspaceModel) -> Bool {
        let location = WorkspaceSessionLocation(workspace, root: workspaceRootURL())
        guard proof.workspaceID == workspace.id, location.directory == proof.root,
              (try? location.validate(folder: "Chats")) != nil,
              (try? location.hasSecondaryFolder("Chats")) == false,
              let currentRoot = try? directoryStamp(proof.root), currentRoot.sameIdentity(as: proof.rootStamp)
        else { return false }
        let folder = proof.root.appendingPathComponent("Chats")
        guard settledFileRevision(folder: folder) == proof.revision else { return false }
        if let stamp = proof.chatFolderStamp {
            guard (try? directoryStamp(folder)) == stamp else { return false }
        } else {
            // Workspace metadata saves also change root mtime. They cannot create a Chat
            // sidecar without creating Chats, so check that exact directory instead.
            guard confirmsMissingDirectory(folder) else { return false }
        }
        return settledFileRevision(folder: folder) == proof.revision
    }

    /// Returns a list of "ChatSession-xxx.json" files in the workspace’s Chats folder, sorted by mod date desc.
    func listChatSessions(for workspace: WorkspaceModel) async throws -> [URL] {
        try await listedChatSessionStubs(for: workspace).sessions.compactMap(\.fileURL)
    }

    private func listedChatSessionStubs(for workspace: WorkspaceModel) async throws -> ChatSessionStubLoadBatchResult {
        let files = try await chatSessionFiles(for: workspace)
        return try await listedChatSessionStubs(from: files, for: workspace, maxConcurrent: 4)
    }

    /// Only validated stubs enter the catalog. Any unreadable or foreign projection
    /// prevents pruning a partial conversation, including when its group is missing.
    func listedChatSessionStubs(from files: [URL], for workspace: WorkspaceModel, maxConcurrent: Int) async throws -> ChatSessionStubLoadBatchResult {
        let batch = await loadChatSessionStubs(from: files, for: workspace, maxConcurrent: maxConcurrent)
        let location = WorkspaceSessionLocation(workspace, root: workspaceStorageDirectory ?? Self.workspaceRootURL())
        try location.validate(folder: "Chats")
        let limit = chatHistoryLimit
        guard batch.failures.isEmpty, limit != .unlimited, try !location.hasSecondaryFolder("Chats") else { return batch }
        let sortedFiles = batch.sessions.compactMap(\.fileURL)
        var sessionsByURL: [URL: ChatSession] = [:]
        for session in batch.sessions {
            if let url = session.fileURL { sessionsByURL[url] = session }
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
        guard orderedKeys.count > limit.rawValue else { return batch }
        let staleKeys = Set(orderedKeys.dropFirst(limit.rawValue))
        var deletedURLs = Set<URL>()
        for key in staleKeys {
            let urls = sortedFiles.filter { url in
                guard let session = sessionsByURL[url] else { return false }
                return (session.oracleGroupID.map(ConversationKey.group) ?? .single(session.id)) == key
            }
            switch key {
            case let .single(id):
                for url in urls where await Self.pruneInactiveSingle(at: url, id: id, location: location) {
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
                        expectedRevision: group.revision,
                        validateDeletion: groupDeletionGuard(for: workspace, requiringCompleteHistory: true)
                    )
                    for url in urls {
                        guard let id = sessionsByURL[url]?.id else { continue }
                        if await (try? Self.removeItem(at: url, id: id, location: location, pruning: true)) != nil {
                            deletedURLs.insert(url)
                        }
                    }
                } catch {
                    continue
                }
            }
        }
        let retained = batch.sessions.filter { session in
            guard let file = session.fileURL else { return false }
            return !deletedURLs.contains(file)
        }
        return .init(sessions: retained, failures: batch.failures, requestedCount: retained.count)
    }

    @MainActor
    static func pruneInactiveSingle(at url: URL, id: UUID, location: WorkspaceSessionLocation) -> Bool {
        guard OracleHistoryAdmission.shared.activeTurn(for: id) == nil,
              OracleBackgroundInvocationRegistry.shared.singleReservation(chatID: id) == nil
        else { return false }
        do {
            return try fileSaveQueue.sync {
                try validateRemoval(url, id: id, location: location, pruning: true)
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
        let location = try chatLocation(workspace, id: id)
        let url = location.directory.appendingPathComponent("Chats/ChatSession-\(id.uuidString).json")
        try AppProfileLocations.current.validateMetadataFile(url)
        let session: ChatSession
        do {
            session = try await loadChatSession(from: url)
        } catch let ChatDataError.loadFailed(error as CocoaError) where error.code == .fileReadNoSuchFile {
            return nil
        }
        try location.validate(folder: "Chats", filename: url.lastPathComponent)
        guard session.id == id, session.workspaceID == nil || session.workspaceID == workspace.id
        else { throw ChatToolError.invalidParams("Chat file identity changed") }
        return session
    }

    /// Oracle reads must never trigger history-limit deletion.
    func chatSessionFiles(for workspace: WorkspaceModel, requiringCompleteHistory: Bool = false) async throws -> [URL] {
        let location = WorkspaceSessionLocation(workspace, root: workspaceStorageDirectory ?? Self.workspaceRootURL())
        try location.validate(folder: "Chats")
        if requiringCompleteHistory, try location.hasSecondaryFolder("Chats") { throw WorkspaceSessionLocation.Failure.conflictingHistory }
        let folder = location.directory.appendingPathComponent("Chats")
        try AppProfileLocations.current.validateMetadataFile(folder)
        guard FileManager.default.fileExists(atPath: folder.path) else {
            if requiringCompleteHistory, !Self.confirmsMissingDirectory(folder) { throw WorkspaceSessionLocation.Failure.unavailable }
            return []
        }
        let files = try await Self.listChatSessionURLs(in: folder)
        try location.validate(folder: "Chats")
        if requiringCompleteHistory {
            guard try !location.hasSecondaryFolder("Chats") else { throw WorkspaceSessionLocation.Failure.conflictingHistory }
            for file in files {
                try Self.validateRemoval(file, id: nil, location: location, pruning: true)
            }
            return files
        }
        return try files.filter { file in
            do {
                try location.validate(folder: "Chats", filename: file.lastPathComponent)
                return true
            } catch WorkspaceSessionLocation.Failure.conflictingHistory {
                return false
            }
        }
    }

    private func chatLocation(_ workspace: WorkspaceModel, id: UUID) throws -> WorkspaceSessionLocation {
        let location = WorkspaceSessionLocation(workspace, root: workspaceStorageDirectory ?? Self.workspaceRootURL())
        try location.validate(folder: "Chats", filename: "ChatSession-\(id.uuidString).json")
        return location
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
        let stubs = try await listedChatSessionStubs(for: workspace).sessions
        let clampedLimit = max(limit, 0)
        guard clampedLimit > 0 else { return [] }

        var metadataList: [ChatSessionMeta] = []
        metadataList.reserveCapacity(clampedLimit)

        for session in stubs {
            guard let fileURL = session.fileURL else { continue }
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
        func matches(_ session: ChatSession) -> Bool {
            if let composeTabID, session.composeTabID != composeTabID { return false }
            if let targetUUID { return session.id == targetUUID }
            return session.shortID == trimmedID
        }
        let sessions = try await listedChatSessionStubs(for: workspace).sessions
        let candidates = sessions.filter { matches($0) }
        guard candidates.count <= 1 else { return .ambiguous }
        guard let candidate = candidates.first,
              let current = try await oracleSession(id: candidate.id, workspace: workspace),
              matches(current), current.composeTabID == candidate.composeTabID else { return .notFound }
        return .unique(current)
    }

    /// Load the most recent chat session, optionally restricted to a specific compose tab.
    func mostRecentSession(
        for workspace: WorkspaceModel,
        composeTabID: UUID? = nil
    ) async throws -> ChatSession? {
        let stubs = try await listedChatSessionStubs(for: workspace).sessions
        for stub in stubs {
            if let composeTabID, stub.composeTabID != composeTabID { continue }
            if let session = try? await oracleSession(id: stub.id, workspace: workspace),
               session.composeTabID == stub.composeTabID { return session }
        }
        return nil
    }

    /// Validate every member before the group store journals a destructive transaction.
    nonisolated func groupDeletionGuard(for workspace: WorkspaceModel, requiringCompleteHistory: Bool = false) -> @Sendable (OracleGroupDocument) throws -> Void {
        let location = WorkspaceSessionLocation(workspace, root: workspaceStorageDirectory ?? Self.workspaceRootURL())
        return { group in
            try location.validate(folder: "Chats")
            if requiringCompleteHistory, try location.hasSecondaryFolder("Chats") { throw WorkspaceSessionLocation.Failure.conflictingHistory }
            for member in group.members {
                let id = member.memberID.rawValue
                let url = location.directory.appendingPathComponent("Chats/ChatSession-\(id.uuidString).json")
                try Self.validateRemoval(url, id: id, location: location, pruning: requiringCompleteHistory)
            }
        }
    }

    func deleteChatSessionFile(_ fileURL: URL, id: UUID?, for workspace: WorkspaceModel, requiringCompleteHistory: Bool = false) async throws {
        let location = WorkspaceSessionLocation(workspace, root: workspaceStorageDirectory ?? Self.workspaceRootURL())
        try await Self.removeItem(at: fileURL, id: id, location: location, pruning: requiringCompleteHistory)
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
