import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared

package extension AgentSessionDataService {
    private struct DeletionIdentity: Decodable {
        let id: UUID
        let workspaceID: UUID?
        let composeTabID: UUID?
        let ownedSubagentOf: UUID?
    }

    func deleteAgentSessionFile(_ fileURL: URL) async throws {
        let fileURL = fileURL.standardizedFileURL
        let folder = fileURL.deletingLastPathComponent()
        let filename = fileURL.lastPathComponent
        guard let parsedID = agentSessionID(fromFilename: filename) else {
            throw AgentSessionDataError.invalidFilename(filename)
        }
        try await deleteSessionFileDurably(sessionID: parsedID, fileURL: fileURL, location: nil)
        guard mayCleanDeletedSession(parsedID, fileURL: fileURL, location: nil) else { return }
        await removeMetadataRecords(
            matching: { record in
                record.filename == filename || record.id == parsedID
            },
            folder: folder
        )
    }

    /// Delete an agent session by ID.
    func deleteAgentSession(id: UUID, for workspace: some AgentSessionWorkspaceTarget) async throws {
        // An absent file still needs the durable deletion fence against a concurrent first save.
        // Resolve its identity without creating a folder merely to admit that tombstone.
        let location = WorkspaceSessionLocation(workspace, root: workspaceRootURL())
        try location.validateAgent(id)
        let agentSessionsFolder = location.directory.appendingPathComponent("AgentSessions")
        let filename = agentSessionFilename(for: id)
        let fileURL = agentSessionsFolder.appendingPathComponent(filename).standardizedFileURL

        try await deleteSessionFileDurably(sessionID: id, fileURL: fileURL, location: location)
        guard mayCleanDeletedSession(id, fileURL: fileURL, location: location) else { return }
        await removeMetadataRecords(matching: { $0.id == id || $0.filename == filename }, folder: agentSessionsFolder)
    }

    func deleteAgentSessions(forComposeTabID tabID: UUID, for workspace: some AgentSessionWorkspaceTarget) async throws {
        let failures = await deleteAgentSessions(forComposeTabIDs: [tabID], for: workspace)
        if let failure = failures[tabID] {
            throw failure
        }
    }

    func deleteAgentSessions(
        forComposeTabIDs tabIDs: Set<UUID>,
        for workspace: some AgentSessionWorkspaceTarget
    ) async -> [UUID: Error] {
        guard !tabIDs.isEmpty else { return [:] }
        let location = WorkspaceSessionLocation(workspace, root: workspaceRootURL())
        let agentSessionsFolder: URL
        do {
            guard let existingFolder = try existingAgentSessionsFolder(for: workspace) else { return [:] }
            agentSessionsFolder = existingFolder
        } catch {
            return Dictionary(uniqueKeysWithValues: tabIDs.map { ($0, error) })
        }

        // Standardized path → exact session identity and owning compose tab. Every candidate is
        // identity-checked before any file for that tab is deleted, so a malformed record cannot
        // leave oversight unable to fence the session that actually owned the transcript.
        var candidateByPath: [String: (sessionID: UUID, fileURL: URL, tabID: UUID)] = [:]
        var validationFailures: [UUID: Error] = [:]
        func note(sessionID: UUID, fileURL: URL, tabID: UUID) {
            let standardized = fileURL.standardizedFileURL
            let invalidFilename = AgentSessionDataError.invalidFilename(standardized.lastPathComponent)
            guard let filenameSessionID = agentSessionID(fromFilename: standardized.lastPathComponent),
                  filenameSessionID == sessionID
            else {
                validationFailures[tabID] = invalidFilename
                return
            }
            if let existing = candidateByPath[standardized.path],
               existing.sessionID != sessionID || existing.tabID != tabID
            {
                validationFailures[existing.tabID] = invalidFilename
                validationFailures[tabID] = invalidFilename
                return
            }
            candidateByPath[standardized.path] = (sessionID, standardized, tabID)
        }

        let files: [URL]
        do {
            files = try await listAgentSessions(for: workspace)
        } catch {
            return Dictionary(uniqueKeysWithValues: tabIDs.map { ($0, error) })
        }
        for fileURL in files {
            guard
                let canonicalFile = canonicalAgentSessionFile(fileURL, in: agentSessionsFolder),
                let stub = try? await loadAgentSessionStub(
                    from: canonicalFile.fileURL,
                    recoverMissingMetadata: false,
                    persistRecoveredMetadata: false
                ),
                stub.id == canonicalFile.sessionID,
                let tabID = stub.composeTabID,
                tabIDs.contains(tabID)
            else { continue }
            do {
                try location.validateAgent(stub.id)
                guard stub.workspaceID == nil || stub.workspaceID == workspace.id else {
                    throw AgentSessionDestructiveCommitRefused()
                }
                note(sessionID: stub.id, fileURL: canonicalFile.fileURL, tabID: tabID)
            } catch { validationFailures[tabID] = error }
        }

        var failures = validationFailures
        for candidate in candidateByPath.values.sorted(by: { $0.fileURL.path < $1.fileURL.path }) {
            // A tab with any identity ambiguity is left wholly untouched. Other tabs in the same
            // upstream batch remain independently deletable and independently report failures.
            guard validationFailures[candidate.tabID] == nil else { continue }
            do {
                try await deleteSessionFileDurably(
                    sessionID: candidate.sessionID,
                    fileURL: candidate.fileURL,
                    location: location, expectedTabID: candidate.tabID
                )
            } catch {
                failures[candidate.tabID] = error
            }
        }
        let successfulTabIDs = tabIDs.subtracting(failures.keys)
        if (try? location.validate(folder: "AgentSessions")) != nil {
            await removeMetadataRecords(
                matching: { record in
                    guard record.composeTabID.map({ successfulTabIDs.contains($0) }) == true else { return false }
                    let url = agentSessionsFolder.appendingPathComponent(agentSessionFilename(for: record.id))
                    return mayCleanDeletedSession(record.id, fileURL: url, location: location)
                },
                folder: agentSessionsFolder
            )
        }
        return failures
    }

    struct OwnedSubagentBecameActive: Error {
        package init() {}
    }

    struct OwnedSubagentDeletionResult {
        package var deleted: [UUID] = []
        package var skippedActive = 0
        package var failedSessionID: UUID?
        package var indexWriteFailed = false
        package var stoppedEarly = false

        package init(
            deleted: [UUID] = [],
            skippedActive: Int = 0,
            failedSessionID: UUID? = nil,
            indexWriteFailed: Bool = false,
            stoppedEarly: Bool = false
        ) {
            self.deleted = deleted
            self.skippedActive = skippedActive
            self.failedSessionID = failedSessionID
            self.indexWriteFailed = indexWriteFailed
            self.stoppedEarly = stoppedEarly
        }
    }

    /// The caller supplies the frozen admission order and rechecks its runtime/carrier proof
    /// at the destructive fence. Only confirmed unlinks are published to the index.
    func deleteOwnedSubagents(
        _ sessionIDs: [UUID], ownerID: UUID, workspace: some AgentSessionWorkspaceTarget,
        deadline: ContinuousClock.Instant,
        commitIsCurrent: @escaping @MainActor @Sendable (UUID) throws -> Bool = { _ in true },
        canUnlink: @escaping @Sendable (UUID) async throws -> Bool
    ) async throws -> OwnedSubagentDeletionResult {
        var result = OwnedSubagentDeletionResult()
        guard let first = sessionIDs.first else { return result }
        let clock = ContinuousClock()
        guard clock.now < deadline, !Task.isCancelled else {
            result.stoppedEarly = true
            return result
        }
        guard let folder = try existingAgentSessionsFolder(for: workspace) else {
            result.failedSessionID = first
            return result
        }
        let location = WorkspaceSessionLocation(workspace, root: workspaceRootURL())
        for id in sessionIDs {
            guard !Task.isCancelled, clock.now < deadline else {
                result.stoppedEarly = true
                break
            }
            do {
                guard let header = try await ownedSubagentHeader(sessionID: id, ownerID: ownerID, workspace: workspace),
                      let fileURL = header.fileURL
                else { throw AgentSessionDestructiveCommitRefused() }
                try await deleteSessionFileDurably(sessionID: id, fileURL: fileURL, location: location, origin: .agentCleanup(ownerID), exactOwner: ownerID, deadline: deadline, commitIsCurrent: { try commitIsCurrent(id) }, idleOnly: {
                    guard try await canUnlink(id) else { return false }
                    return clock.now < deadline
                })
                result.deleted.append(id)
            } catch is OwnedSubagentBecameActive {
                result.skippedActive += 1
            } catch {
                if clock.now >= deadline || Task.isCancelled {
                    result.stoppedEarly = true
                } else {
                    result.failedSessionID = id
                }
                break
            }
        }
        if !result.deleted.isEmpty {
            let ids = Set(result.deleted)
            let filenames = Set(ids.map { agentSessionFilename(for: $0) })
            defer {
                for filename in filenames {
                    pendingOwnedSubagentIndexPrunes.remove(folder.appendingPathComponent(filename).standardizedFileURL)
                }
            }
            do {
                guard ids.allSatisfy({ id in
                    mayCleanDeletedSession(id, fileURL: folder.appendingPathComponent(agentSessionFilename(for: id)), location: location)
                }) else { throw AgentSessionDestructiveCommitRefused() }
                try await pruneMetadataRecords(matching: { ids.contains($0.id) || filenames.contains($0.filename) }, folder: folder)
            } catch {
                result.indexWriteFailed = true
            }
        }
        return result
    }

    /// Admission precedes writer draining and irreversible removal. Failure clears only its own
    /// attempt; successful removal or an already-absent file commits the permanent fence before
    /// metadata cleanup or view-model teardown (see AgentSessionDeletionRegistry).
    private func deleteSessionFileDurably(
        sessionID: UUID, fileURL: URL, location: WorkspaceSessionLocation?, origin: AgentSessionDeletionOrigin = .current,
        expectedTabID: UUID? = nil, exactOwner: UUID? = nil,
        deadline: ContinuousClock.Instant? = nil,
        commitIsCurrent: (@MainActor @Sendable () throws -> Bool)? = nil,
        idleOnly: (@Sendable () async throws -> Bool)? = nil
    ) async throws {
        #if DEBUG
            if let testBeforeDeletionAdmissionHook {
                await testBeforeDeletionAdmissionHook(fileURL)
            }
        #endif
        // Admission must precede the local save fence. Already-admitted writes are drained, but
        // must remain durable while the destructive fence can still refuse this deletion.
        let runtimeDelegate = resolvedRuntimeDelegate
        try AppProfileLocations.current.validateMetadataFile(fileURL)
        if let idleOnly, try await !idleOnly() { throw AgentSessionDestructiveCommitRefused() }
        let attempt = try await runtimeDelegate.beginDurableDeletion(
            sessionID: sessionID,
            origin: origin,
            admissionIsCurrent: commitIsCurrent
        )
        deletedSessionFileURLs.insert(fileURL)
        deletionAttemptsByFileURL[fileURL, default: DeletionAttempts()].activeCount += 1
        #if DEBUG
            let tombstoneWaiters = deletionTombstoneWaitersByURL.removeValue(forKey: fileURL) ?? []
            for waiter in tombstoneWaiters {
                waiter.resume()
            }
        #endif
        var fileRemoved = false
        do {
            if let idleOnly {
                guard try await idleOnly(),
                      await !diskWriter.hasPendingWrite(for: fileURL),
                      attachmentFileTasksByFileURL[fileURL]?.isEmpty != false
                else { throw AgentSessionDestructiveCommitRefused() }
                guard await MainActor.run(body: { runtimeDelegate.isOracleIdleForDeletion(sessionID) }) else {
                    throw OwnedSubagentBecameActive()
                }
            } else {
                await diskWriter.waitUntilIdle(for: fileURL)
                // Tombstone admission is closed, so this covers all source/destination image operations.
                let attachmentOperations = Array(attachmentFileTasksByFileURL[fileURL]?.values ?? [:].values)
                for operation in attachmentOperations {
                    await operation.value
                }
                let oracleDrain = await MainActor.run {
                    runtimeDelegate.closeAllOracleInvocations(sessionID)
                }
                await oracleDrain.value
            }
            try Task.checkCancellation()
            if let fence = Self.destructiveCommitFence.get(), await !fence() {
                throw AgentSessionDestructiveCommitRefused()
            }
            if let exactOwner, let idleOnly {
                guard try await idleOnly(),
                      canonicalAgentSessionFile(fileURL, in: fileURL.deletingLastPathComponent())?.sessionID == sessionID,
                      let location, let deadline, let commitIsCurrent,
                      let stamp = try AgentSessionDiskWriter.FileStamp.read(fileURL, allowDirectory: false)
                else { throw AgentSessionDestructiveCommitRefused() }
                let header = try decoder.decode(DeletionIdentity.self, from: validatedSessionData(from: fileURL))
                guard header.id == sessionID, header.workspaceID == location.workspaceID,
                      header.ownedSubagentOf == exactOwner else { throw AgentSessionDestructiveCommitRefused() }
                try await MainActor.run {
                    try Task.checkCancellation()
                    guard try commitIsCurrent(), ContinuousClock().now < deadline else {
                        throw AgentSessionDestructiveCommitRefused()
                    }
                    try AppProfileLocations.current.validateMetadataFile(fileURL)
                    try location.validateAgent(sessionID)
                    guard try AgentSessionDiskWriter.FileStamp.read(fileURL, allowDirectory: false) == stamp else {
                        throw AgentSessionDestructiveCommitRefused()
                    }
                    try FileManager.default.removeItem(at: fileURL)
                }
                fileRemoved = true
            } else {
                // Recheck after draining, including before an absent-file tombstone becomes permanent.
                try AppProfileLocations.current.validateMetadataFile(fileURL)
                try location?.validateAgent(sessionID)
                if let stamp = try AgentSessionDiskWriter.FileStamp.read(fileURL, allowDirectory: false) {
                    let header = try decoder.decode(DeletionIdentity.self, from: validatedSessionData(from: fileURL))
                    guard header.id == sessionID,
                          location == nil || header.workspaceID == nil || header.workspaceID == location?.workspaceID,
                          expectedTabID == nil || expectedTabID == header.composeTabID,
                          try AgentSessionDiskWriter.FileStamp.read(fileURL, allowDirectory: false) == stamp
                    else { throw AgentSessionDestructiveCommitRefused() }
                    try location?.validateAgent(sessionID)
                    try FileManager.default.removeItem(at: fileURL)
                    fileRemoved = true
                } else if expectedTabID != nil {
                    // Only explicit ID deletion admits an absent file. A tab scan proved a file existed.
                    throw AgentSessionDestructiveCommitRefused()
                }
            }
        } catch {
            finishDeletionAttempt(for: fileURL, committed: false)
            await runtimeDelegate.didFailDurableDeletion(attempt)
            throw error
        }
        // Publish the irreversible fact before the reporter hop: a late admitted write must be
        // withdrawn even while committed cleanup is suspended. A refused attempt never sets this.
        committedSessionDeletionFileURLs.insert(fileURL)
        if exactOwner != nil { pendingOwnedSubagentIndexPrunes.insert(fileURL) }
        // The reporter callbacks can suspend while this path is registered to a different workspace.
        if mayCleanDeletedSession(sessionID, fileURL: fileURL, location: location) {
            AgentSessionAttachmentStore.removeQueuedFileProtection(sessionURL: fileURL)
            AgentSessionAttachmentStore.removeSessionFolder(sessionID: sessionID, agentSessionsFolder: fileURL.deletingLastPathComponent())
        }
        await runtimeDelegate.didCommitDurableDeletion(attempt, fileRemoved: fileRemoved)
        let idleOnlyDeletion = exactOwner != nil
        await MainActor.run {
            if idleOnlyDeletion {
                runtimeDelegate.removeIdleDeletedOracleSession(sessionID)
            } else {
                runtimeDelegate.removeSettledOracleSession(sessionID)
            }
        }
        finishDeletionAttempt(for: fileURL, committed: true)
    }

    private func mayCleanDeletedSession(_ id: UUID, fileURL: URL, location: WorkspaceSessionLocation?) -> Bool {
        do {
            try AppProfileLocations.current.validateMetadataFile(fileURL)
            try location?.validateAgent(id)
            return try AgentSessionDiskWriter.FileStamp.read(fileURL, allowDirectory: false) == nil
        } catch {
            return false
        }
    }

    func discardSaveIfSessionWasDeleted(
        _ sessionID: UUID,
        fileURL: URL,
        folder: URL,
        location: WorkspaceSessionLocation?,
        receipt: AgentSessionDiskWriter.Receipt? = nil
    ) async throws {
        guard committedSessionDeletionFileURLs.contains(fileURL) else { return }
        // Only a physical writer may withdraw its own file. Neither a coalesced save nor
        // a metadata-only load has authority over a replacement at this URL.
        if let stamp = receipt?.fileStamp {
            do {
                try AppProfileLocations.current.validateMetadataFile(fileURL)
                try location?.validateAgent(sessionID)
                if try AgentSessionDiskWriter.FileStamp.read(fileURL, allowDirectory: false) == stamp {
                    try FileManager.default.removeItem(at: fileURL)
                    AgentSessionAttachmentStore.removeQueuedFileProtection(sessionURL: fileURL)
                }
            } catch {
                // The tombstone still stands if ownership can no longer be confirmed.
            }
        }
        if !pendingOwnedSubagentIndexPrunes.contains(fileURL),
           mayCleanDeletedSession(sessionID, fileURL: fileURL, location: location)
        {
            await removeMetadataRecords(
                matching: { $0.id == sessionID || $0.filename == fileURL.lastPathComponent },
                folder: folder
            )
        }
        throw AgentSessionDataError.sessionDeleted(sessionID)
    }
}
