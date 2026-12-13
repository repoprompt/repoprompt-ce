import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptShared

/// Early workspace merges moved the tabs but left their session files under the
/// old workspace UUID. Import only a whole, uniquely attributable source folder.
enum LegacyWorkspaceSessionMigration {
    struct Source {
        let workspace: WorkspaceModel
        let bindings: [UUID: UUID]
    }

    private struct Cleanup: Decodable {
        struct Workspace: Decodable {
            let id: UUID
            let name: String
        }

        struct Group: Decodable {
            let canonicalBeforeMerge: Workspace
            let duplicatesBeforeDelete: [Workspace]
        }

        let groups: [Group]
    }

    /// Follow the original cleanup records backwards, including repeated merges.
    /// Only the IDs establish lineage. Names are used by the on-disk path format.
    static func folders(for target: UUID, in root: URL) throws -> [UUID: URL] {
        let backups = root.deletingLastPathComponent().appendingPathComponent("workspace-cleanup-backups", isDirectory: true)
        guard try backups.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { return [:] }
        let files = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        struct Merge: Hashable {
            let name: String
            let destination: UUID
        }
        var merges: [UUID: Set<Merge>] = [:]
        for file in files where file.lastPathComponent.hasPrefix("workspace-dedup-") && file.pathExtension == "json" {
            try Task.checkCancellation()
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            try AppProfileLocations.current.validateMetadataFile(file)
            let cleanup = try JSONDecoder().decode(Cleanup.self, from: Data(contentsOf: file, options: .mappedIfSafe))
            for group in cleanup.groups {
                for source in group.duplicatesBeforeDelete {
                    merges[source.id, default: []].insert(Merge(name: source.name, destination: group.canonicalBeforeMerge.id))
                }
            }
        }
        // A retired target, including a member of a cycle, is never the final owner.
        guard merges[target] == nil else { return [:] }
        var result: [UUID: URL] = [:]
        for (id, links) in merges where id != target {
            var seen = Set<UUID>()
            var current = id
            while current != target, seen.insert(current).inserted, let next = merges[current],
                  next.count == 1, let link = next.first
            {
                current = link.destination
            }
            guard current == target, let name = links.first?.name, !name.contains("/") else { continue }
            result[id] = root.appendingPathComponent(WorkspaceDirectoryName.directoryName(name: name, id: id), isDirectory: true)
        }
        return result
    }

    static func sources(
        folders: [UUID: URL], eligible: Set<UUID>, target: WorkspaceModel, missing: Set<UUID>
    ) -> [Source] {
        guard !target.composeTabsDecodeWasLossy else { return [] }
        let tabs = target.composeTabs + target.stashedTabs.map(\.tab)
        let targetTabs = Set(tabs.map(\.id))
        let bindings = Set(tabs.compactMap(\.activeAgentSessionID))
        var claims: [UUID: Int] = [:]
        var candidates: [Source] = []
        for (id, folder) in folders where id != target.id {
            guard !Task.isCancelled else { return [] }
            let sessions = folder.appendingPathComponent("AgentSessions", isDirectory: true)
            let files: [URL]
            do {
                guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
                      try sessions.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { return [] }
                files = try WorkspaceSessionSidecarMigration.sessionFileURLs(in: sessions, prefix: "AgentSession-")
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                continue
            } catch {
                // An unreadable folder cannot establish that its sessions are unclaimed.
                return []
            }
            // A stale document or an ineligible owner cannot disambiguate two copies of a session.
            let ids = files.compactMap { UUID(uuidString: String($0.deletingPathExtension().lastPathComponent.dropFirst("AgentSession-".count))) }
            for session in ids {
                claims[session, default: 0] += 1
            }
            let unique = Set(ids)
            guard eligible.contains(id), unique.count == files.count, !unique.isDisjoint(with: missing),
                  unique.isSubset(of: bindings),
                  let candidate = try? source(in: folder, id: id, target: target, targetTabs: targetTabs, files: files, ids: unique)
            else { continue }
            candidates.append(candidate)
        }
        return candidates.filter { candidate in candidate.bindings.values.allSatisfy { claims[$0] == 1 } }
    }

    private static func source(
        in folder: URL, id: UUID, target: WorkspaceModel, targetTabs: Set<UUID>, files: [URL], ids: Set<UUID>
    ) throws -> Source? {
        let document = folder.appendingPathComponent("workspace.json")
        guard try document.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return nil }
        try AppProfileLocations.current.validateMetadataFile(document)
        for file in files {
            guard try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { return nil }
            try AppProfileLocations.current.validateMetadataFile(file)
        }
        let workspace = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: document))
        guard !workspace.composeTabsDecodeWasLossy, workspace.id == id, workspace.customStoragePath == nil, !workspace.isEphemeral, !workspace.isSystemWorkspace,
              workspace.consolidatedIntoWorkspaceID == nil, !workspace.repoPaths.isEmpty, workspace.repoPaths == target.repoPaths,
              WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: folder.deletingLastPathComponent()).standardizedFileURL.path == folder.standardizedFileURL.path
        else { return nil }
        let tabs = workspace.composeTabs + workspace.stashedTabs.map(\.tab)
        guard !tabs.isEmpty, Set(tabs.map(\.id)).count == tabs.count,
              tabs.allSatisfy({ targetTabs.contains($0.id) }) else { return nil }
        var pairs: [UUID: UUID] = [:]
        for tab in tabs {
            guard let session = tab.activeAgentSessionID, ids.contains(session) else { continue }
            guard pairs.updateValue(session, forKey: tab.id) == nil else { return nil }
        }
        guard pairs.count == ids.count, Set(pairs.values) == ids else { return nil }
        return Source(workspace: workspace, bindings: pairs)
    }

    /// Both the durable document and the current projection must still identify
    /// the prepared destination. A root edit need not change the activation token.
    static func acceptsDestination(
        _ target: WorkspaceModel, for source: Source, directory: URL, root: URL
    ) -> Bool {
        guard !target.composeTabsDecodeWasLossy, !target.isEphemeral, !target.isSystemWorkspace,
              target.consolidatedIntoWorkspaceID == nil, target.id != source.workspace.id,
              target.repoPaths == source.workspace.repoPaths,
              WorkspaceSessionSidecarMigration.workspaceDirectory(for: target, root: root).standardizedFileURL.path == directory.standardizedFileURL.path
        else { return false }
        let tabs = target.composeTabs + target.stashedTabs.map(\.tab)
        let byTab = Dictionary(grouping: tabs, by: \.id)
        let bySession = Dictionary(grouping: tabs, by: \.activeAgentSessionID)
        let originalTabs = source.workspace.composeTabs + source.workspace.stashedTabs.map(\.tab)
        guard originalTabs.allSatisfy({ byTab[$0.id]?.count == 1 }) else { return false }
        return source.bindings.allSatisfy { tab, session in
            bySession[session]?.count == 1 && byTab[tab]?.first?.activeAgentSessionID == session
        }
    }

    /// A retry may verify a file already published by the same migration. Never replace it.
    static func validate(_ batch: WorkspaceSessionSidecarPreparedBatch, source: Source, absent: [UUID: UUID]) throws -> Bool {
        guard batch.copies.count == source.bindings.count, batch.copies.contains(where: \.destinationState.requiresWrite) else { return false }
        var remaining = source.bindings
        for copy in batch.copies {
            let session = try JSONDecoder().decode(AgentSession.self, from: copy.expectedSourceData)
            guard session.workspaceID == source.workspace.id, let tab = session.composeTabID,
                  remaining.removeValue(forKey: tab) == session.id,
                  copy.destinationURL.lastPathComponent == "AgentSession-\(session.id.uuidString).json" else { return false }
            switch copy.destinationState {
            case .replace: return false
            case .absent:
                guard absent[tab] == session.id else { return false }
            case .verifyOnly: continue
            }
        }
        return true
    }

    /// A background writer in another scope is invisible to the selected tab's local session map.
    @MainActor
    static func permitsRestore(
        tabID: UUID, sessionID: UUID, workspaceID: UUID, in scope: AgentSessionRuntimeStore.Scope
    ) -> Bool {
        guard !scope.isRetiring, !scope.isAwaitingWorkspaceAdoption else { return false }
        switch scope.resolveWriter(sessionID: sessionID, expectedWorkspaceID: workspaceID) {
        case .unavailable(.absent):
            return scope.sessions[tabID] == nil
        case let .unique(writer):
            let live = writer.session
            return writer.scope === scope && scope.sessions[tabID] === live && scope.permitsBinding(sessionID, on: live)
                && !live.isDirty && !live.runState.isActive
                && !live.qualifiedRestorationReadiness.isCreating && !live.qualifiedRestorationReadiness.isAuthoritative
        case .conflicting, .unavailable:
            return false
        }
    }
}

extension AgentModeViewModel {
    nonisolated func importMergedWorkspaces(
        _ workspace: WorkspaceModel, owner: SessionIndexOwner, directory: URL, absent: [UUID: UUID]
    ) async -> Set<UUID> {
        let root = AgentSessionDataService.defaultWorkspaceRootURL()
        guard workspace.customStoragePath == nil || directory.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path, !workspace.isSystemWorkspace, !workspace.repoPaths.isEmpty,
              let authority = await workspaceManager?.domainWorkspaceAuthorityClient?.store,
              let folders = try? LegacyWorkspaceSessionMigration.folders(for: workspace.id, in: root), !folders.isEmpty else { return [] }
        let eligible = await authority.legacyWorkspaceCandidates(Set(folders.keys))
        let sources = LegacyWorkspaceSessionMigration.sources(
            folders: folders, eligible: eligible, target: workspace, missing: Set(absent.values)
        )
        let service = AgentSessionDataService.shared
        var restored = Set<UUID>()
        for source in sources {
            guard !Task.isCancelled else { break }
            do {
                let id = source.workspace.id
                guard let batch = try await service.prepareWorkspaceSessionRehome(from: source.workspace, to: workspace),
                      try LegacyWorkspaceSessionMigration.validate(batch, source: source, absent: absent),
                      await authority.legacyWorkspaceCandidates([id]).contains(id),
                      await permitsImport(
                          owner: owner,
                          directory: directory,
                          restoring: Set(absent.keys),
                          source: source
                      )
                else { continue }
                try Task.checkCancellation()
                try await service.commitWorkspaceSessionRehome(batch)
                for (tab, session) in source.bindings where absent[tab] == session {
                    restored.insert(tab)
                    await reloadMigratedConversation(tabID: tab, id: session, owner: owner)
                }
            } catch is CancellationError { break }
            catch { print("[AgentMode] Could not import legacy workspace \(source.workspace.id): \(error)") }
        }
        return restored
    }
}
