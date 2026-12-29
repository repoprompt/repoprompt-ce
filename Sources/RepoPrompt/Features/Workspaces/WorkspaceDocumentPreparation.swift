import Foundation
import RepoPromptDomainRuntime
import RepoPromptFoundation

private enum DomainWorkspaceModelEncoder {
    static func encode(_ workspace: WorkspaceModel) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(workspace)
    }
}

/// App-model encoding and its lossless-recovery verdict belong to workspace preparation, not
/// the generic domain authority transport. These synchronous helpers also serve digest receipts.
extension DomainWorkspaceAuthorityClient {
    /// Session hosts share the catalog's bounded decode cache and serialized codec work.
    var documentPreparation: WorkspaceDocumentPreparation {
        WorkspaceFileDecodeCache.shared.documentPreparation
    }

    /// The exact digest used by document submission, shared with presentation write receipts.
    static func documentDigest(for workspace: WorkspaceModel) throws -> String {
        try DomainContentDigest.sha256(DomainWorkspaceModelEncoder.encode(workspace))
    }

    static func document(for workspace: WorkspaceModel, fileURL: URL) throws -> DomainWorkspaceDocument {
        let bytes = try DomainWorkspaceModelEncoder.encode(workspace)
        let document = try DomainWorkspaceDocument.decode(documentBytes: bytes, fileURL: fileURL)
        // Bytes the app encodes from a model always decode back without loss; recording that here,
        // outside every domain lock, spares the recovery guard a full decode when they are later
        // discarded (#335).
        WorkspaceUnreadableDocumentBackup.recordAppEncodedDocument(document)
        return document
    }
}

/// CPU preparation only, never a persistence or presentation authority. Serializing work here
/// keeps several window subscriptions from concurrently decoding the same large document; the
/// existing digest cache remains the sole decode cache. No live view model is read or published here.
actor WorkspaceDocumentPreparation {
    struct Catalog {
        let models: [UUID: WorkspaceModel]
        let decodedByteCosts: [UUID: Int]
        let failedIDs: Set<UUID>
        let wasOnMainThread: Bool
    }

    private nonisolated static func currentIsMainThread() -> Bool {
        Thread.isMainThread
    }

    private let decodeMutex: AsyncMutex

    init(decodeMutex: AsyncMutex = AsyncMutex()) {
        self.decodeMutex = decodeMutex
    }

    nonisolated static func decodeRecordBytes(_ record: DomainWorkspaceSnapshot) throws -> WorkspaceModel {
        let model = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
            documentBytes: record.document.documentBytes,
            fileURL: record.document.fileURL,
            knownDigest: record.document.contentDigest
        )
        guard model.id == record.document.workspaceID else {
            throw NSError(domain: "WorkspaceChooserCatalog", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Decoded workspace identity does not match authoritative record identity."
            ])
        }
        return model
    }

    func decode(_ records: [DomainWorkspaceSnapshot]) async throws -> Catalog {
        // The actor can admit another window while awaiting child tasks. Share one
        // batch slot across the subscriptions that use this process-wide cache.
        try await decodeMutex.withLock {
            try await self.decodeBatch(records)
        }
    }

    private func decodeBatch(_ records: [DomainWorkspaceSnapshot]) async throws -> Catalog {
        #if DEBUG
            let start = AgentModePerfDiagnostics.timestampMSIfEnabled()
        #endif
        var models: [UUID: WorkspaceModel] = [:]
        var failedIDs: Set<UUID> = []
        if records.count <= 2 {
            for record in records {
                try Task.checkCancellation()
                do {
                    models[record.document.workspaceID] = try Self.decodeRecordBytes(record)
                } catch {
                    failedIDs.insert(record.document.workspaceID)
                }
            }
        } else {
            // Decode independent workspace documents across a bounded worker pool so
            // large workspace corpora scale across CPU cores without starving UI layout.
            let workerCount = min(
                records.count,
                min(max(2, ProcessInfo.processInfo.activeProcessorCount / 2), 6)
            )
            models.reserveCapacity(records.count)
            try await withThrowingTaskGroup(
                of: (models: [(Int, WorkspaceModel)], failedIDs: [UUID]).self
            ) { group in
                for workerIndex in 0 ..< workerCount {
                    group.addTask {
                        var localModels: [(Int, WorkspaceModel)] = []
                        var localFailed: [UUID] = []
                        var index = workerIndex
                        while index < records.count {
                            try Task.checkCancellation()
                            let record = records[index]
                            do {
                                let decoded = try Self.decodeRecordBytes(record)
                                localModels.append((index, decoded))
                            } catch {
                                localFailed.append(record.document.workspaceID)
                            }
                            index += workerCount
                        }
                        return (localModels, localFailed)
                    }
                }
                // Preserve the serial path's last successful record for a repeated ID,
                // independent of which worker finishes first.
                var selectedIndices: [UUID: Int] = [:]
                for try await partial in group {
                    for (index, model) in partial.models {
                        let id = records[index].document.workspaceID
                        guard index > (selectedIndices[id] ?? -1) else { continue }
                        selectedIndices[id] = index
                        models[id] = model
                    }
                    failedIDs.formUnion(partial.failedIDs)
                }
            }
        }
        // Estimate retained memory here. The main actor only publishes the prepared batch
        // and updates the bounded LRU, without walking the selections in each tab again.
        var costs: [UUID: Int] = [:]
        costs.reserveCapacity(models.count)
        for record in records {
            try Task.checkCancellation()
            let id = record.document.workspaceID
            guard let model = models[id] else { continue }
            costs[id] = WorkspaceFileDecodeCache.estimatedDecodedHeapBytes(
                for: model,
                inputByteCount: record.document.documentBytes.count
            )
        }
        try Task.checkCancellation()
        let isMainThread = Self.currentIsMainThread()
        #if DEBUG
            AgentModePerfDiagnostics.durationEvent("workspace.prepare.decode", startMS: start, fields: [
                "recordCount": String(records.count),
                "inputBytes": String(records.reduce(0) { $0 + $1.document.documentBytes.count }),
                "failedCount": String(failedIDs.count),
                "onMainThread": String(isMainThread)
            ])
        #endif
        return Catalog(models: models, decodedByteCosts: costs, failedIDs: failedIDs, wasOnMainThread: isMainThread)
    }

    /// Decodes an entire workspace catalog off the main thread, throwing the exact error of the
    /// first unreadable record so all-or-nothing reconciliation paths never decode on `@MainActor`.
    func decodeAllOrThrow(_ records: [DomainWorkspaceSnapshot]) async throws -> (models: [WorkspaceModel], wasOnMainThread: Bool) {
        try await decodeMutex.withLock {
            // Preserve input order and error identity even for a repeated ID. The
            // partial catalog path intentionally collapses records by ID.
            let models = try records.map { record in
                try Task.checkCancellation()
                return try Self.decodeRecordBytes(record)
            }
            try Task.checkCancellation()
            return (models, Self.currentIsMainThread())
        }
    }

    /// Every agent-session save re-reads its canonical workspace. Resolving that here keeps a
    /// large document's decode off the main actor, which MCP dispatch also needs, and an unchanged
    /// document is answered by the digest cache. This is a read: it never writes a recovery copy.
    func sessionWorkspace(from document: DomainWorkspaceDocument) throws -> WorkspaceModel {
        let workspace = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
            documentBytes: document.documentBytes, fileURL: document.fileURL,
            knownDigest: document.contentDigest, preserveUnreadableDocument: false
        )
        guard workspace.id == document.workspaceID else { throw CocoaError(.fileReadCorruptFile) }
        return workspace
    }

    /// First send must not adopt a projection that normalized an existing tab away,
    /// including when rebasing on another editor's changes.
    func workspaceForAgentCreation(from document: DomainWorkspaceDocument) throws -> WorkspaceModel {
        try Task.checkCancellation()
        let workspace = try sessionWorkspace(from: document)
        guard !workspace.composeTabsDecodeWasLossy, !workspace.discardedOverlappingStashDuringDecode else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return workspace
    }

    struct DraftInsertion {
        let draft: ComposeTabState
        let legacyTab: ComposeTabState?
    }

    /// Encode only newly materialized tabs. Keep every existing tab in its
    /// canonical form, including newer fields unknown to the app model.
    func bindingAgentSession(
        _ sessionID: UUID, to tabID: UUID, in document: DomainWorkspaceDocument, inserting insertion: DraftInsertion?
    ) throws -> DomainWorkspaceDocument {
        try Task.checkCancellation()
        let encoder = JSONEncoder()
        return try document.bindingAgentSession(
            sessionID, to: tabID, insertingDraft: insertion.map { try encoder.encode($0.draft) },
            legacyTab: (insertion?.legacyTab).map { try encoder.encode($0) }, modified: Date()
        )
    }

    /// Publish a canonical background/MCP agent carrier directly on canonical JSON so
    /// subagent/MCP session creation never re-encodes or re-hashes every sibling tab.
    func publishingCanonicalAgentCarrier(
        in document: DomainWorkspaceDocument,
        contextID: UUID,
        sessionID: UUID,
        renameTo newName: String?,
        tabModified: Date,
        workspaceModified: Date,
        inserting insertion: DraftInsertion?
    ) throws -> DomainWorkspaceDocument {
        try Task.checkCancellation()
        let encoder = JSONEncoder()
        return try document.patchingCanonicalAgentCarrier(
            contextID: contextID,
            sessionID: sessionID,
            renameTo: newName,
            tabModified: tabModified,
            workspaceModified: workspaceModified,
            insertingTab: insertion.map { try encoder.encode($0.draft) },
            legacyTab: (insertion?.legacyTab).map { try encoder.encode($0) }
        )
    }

    /// Recovery has already determined the surviving tab and selection. Only
    /// transfer the fields it owns back into the exact document being replaced.
    func recoveringAgentCarrier(
        in document: DomainWorkspaceDocument, contextID: UUID, sessionID: UUID, recovered: WorkspaceModel
    ) throws -> DomainWorkspaceDocument {
        guard recovered.id == document.workspaceID else { throw DomainWorkspaceDocumentError.invalidTopLevel }
        let change: DomainWorkspaceDocument.AgentCarrierRecovery
        if let tab = recovered.composeTabs.first(where: { $0.id == contextID }) {
            guard tab.activeAgentSessionID == nil else { throw DomainWorkspaceDocumentError.invalidContext(contextID) }
            change = .clearBinding(name: tab.name, foregroundDraft: tab.isForegroundAgentDraft)
        } else {
            guard let selected = recovered.activeComposeTabID else { throw DomainWorkspaceDocumentError.invalidContext(contextID) }
            let replacement = document.metadata.contexts.count == 1 ? recovered.composeTabs.first : nil
            change = try .removeTab(activeID: selected, replacement: replacement.map { try JSONEncoder().encode($0) })
        }
        return try document.recoveringAgentCarrier(
            contextID: contextID, sessionID: sessionID, change: change, modified: recovered.dateModified
        )
    }

    /// The session may have been named while the provider was preparing a reply.
    /// Check the exact document that will be patched, on the same actor as first send.
    func namingDefaultAgentTab(
        _ name: String, in document: DomainWorkspaceDocument, tabID: UUID, sessionID: UUID
    ) throws -> DomainWorkspaceDocument? {
        try Task.checkCancellation()
        let workspace = try sessionWorkspace(from: document)
        guard !workspace.composeTabsDecodeWasLossy,
              let tab = workspace.composeTabs.first(where: { $0.id == tabID }),
              tab.activeAgentSessionID == sessionID
        else { throw DomainWorkspaceDocumentError.invalidContext(tabID) }
        guard tab.hasDefaultName, tab.name != name else { return nil }
        try Task.checkCancellation()
        return try document.patchingAgentTabName(name, contextID: tabID, sessionID: sessionID, modified: Date())
    }

    func document(for workspace: WorkspaceModel, fileURL: URL) throws -> DomainWorkspaceDocument {
        try Task.checkCancellation()
        #if DEBUG
            let start = AgentModePerfDiagnostics.timestampMSIfEnabled()
        #endif
        let document = try DomainWorkspaceAuthorityClient.document(for: workspace, fileURL: fileURL)
        try Task.checkCancellation()
        #if DEBUG
            AgentModePerfDiagnostics.durationEvent("workspace.prepare.encode", startMS: start, fields: [
                "outputBytes": String(document.documentBytes.count),
                "onMainThread": String(Thread.isMainThread)
            ])
        #endif
        return document
    }

    func digest(for workspace: WorkspaceModel) throws -> String {
        try Task.checkCancellation()
        let digest = try DomainWorkspaceAuthorityClient.documentDigest(for: workspace)
        try Task.checkCancellation()
        return digest
    }

    /// Once the authority has accepted a command, cancellation cannot roll it back.
    /// Finish decoding its receipt so callers can reconcile even in a cancelled task.
    func committedProjection(from document: DomainWorkspaceDocument) throws -> WorkspaceModel {
        try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(document)
    }

    func projection(
        from document: DomainWorkspaceDocument,
        preserveUnreadableDocument: Bool = true
    ) throws -> WorkspaceModel {
        try Task.checkCancellation()
        let workspace = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
            document,
            preserveUnreadableDocument: preserveUnreadableDocument
        )
        try Task.checkCancellation()
        return workspace
    }
}
