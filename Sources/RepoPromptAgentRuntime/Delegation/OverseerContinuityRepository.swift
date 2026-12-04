import Foundation
import RepoPromptDomainRuntime
import RepoPromptPersistence
import RepoPromptShared

/// Overseer-only integration point for the independent app-wide profile-isolation work. This does
/// not move any unrelated app data. Debug never writes the previously mixed/release legacy root.
package struct OverseerContinuityLocations {
    package let databaseURL: URL
    package let profile: String
    package let legacyDirectory: URL

    /// Links and ownership are imported only from this same profile's directory.
    package var legacyFactsPolicy: OverseerLegacyPolicy {
        .sameProfile
    }

    package init(
        databaseURL: URL,
        profile: String,
        legacyDirectory: URL
    ) {
        self.databaseURL = databaseURL
        self.profile = profile
        self.legacyDirectory = legacyDirectory
    }
}

package enum OverseerLegacyPolicy {
    /// Only used for a caller-proven same-profile source (temporary test stores included).
    case sameProfile
    /// Mixed debug/release sources are retained, never silently promoted into live authority.
    case userReview
}

/// One typed adapter per legacy unit, all sharing one transactional database. Legacy sources are
/// read-only; malformed/future rows and whole documents are archived, never moved or overwritten.
package final class OverseerContinuityRepository: @unchecked Sendable {
    /// The only production path seam. No adapter owns a second profile policy.
    /// XCTest keeps its private process directory rather than opening user authority.
    package static var productionProfile: String {
        #if DEBUG
            "repoprompt-ce-debug-overseer-v1"
        #else
            "repoprompt-ce-release-overseer-v1"
        #endif
    }

    package static func production(fileManager: FileManager = .default) -> OverseerContinuityLocations {
        _ = fileManager // Kept for adapter call-site compatibility; profile locations own the path.
        #if DEBUG
            // An XCTest process must never read or write the signed-in user's real overseer state
            // (grants, links, worktree ownership). Use one private per-process directory instead.
            let isUnitTestProcess = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
                || NSClassFromString("XCTestCase") != nil
            let base = isUnitTestProcess
                ? testProcessBase
                : AppProfileLocations.current.applicationSupportRoot
        #else
            let base = AppProfileLocations.current.applicationSupportRoot
        #endif
        return .init(
            databaseURL: base.appendingPathComponent("Overseer/continuity.sqlite"),
            profile: productionProfile,
            legacyDirectory: base
        )
    }

    #if DEBUG
        private static let testProcessBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("RepoPromptCE-XCTest-Overseer-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)
    #endif

    package let database: OverseerContinuityStore
    package let legacyURL: URL
    package let legacyPolicy: OverseerLegacyPolicy
    private let kind: OverseerContinuityKind
    private let mode: AgentSessionOversightPersistenceMode
    private let lock = NSLock()
    private var failure: String?
    private var migration: String?

    package init(
        databaseURL: URL,
        profile: String,
        legacyURL: URL,
        kind: OverseerContinuityKind,
        mode: AgentSessionOversightPersistenceMode,
        legacyPolicy: OverseerLegacyPolicy
    ) {
        database = OverseerContinuityStore(databaseURL: databaseURL, profile: profile)
        self.legacyURL = legacyURL
        self.kind = kind
        self.mode = mode
        self.legacyPolicy = legacyPolicy
    }

    package var diagnostic: String? {
        lock.withLock { failure ?? migration }
    }

    package var performsFileIO: Bool {
        mode.performsProductionFileIO
    }

    package func load() throws -> [OverseerContinuityRow] {
        guard mode.performsProductionFileIO else { return [] }
        do {
            // Open/validate the destination before attempting an import, never the reverse.
            _ = try database.engineSettings()
            do { try preserveLegacy() }
            catch { lock.withLock { migration = "Legacy source preserved for recovery; import could not complete (\(error)). Existing database continuity and new live approvals remain usable." } }
            let rows = try database.rows(kind: kind)
            lock.withLock { failure = nil }
            return rows
        } catch {
            lock.withLock { failure = "Continuity open failed (\(error)). Live user-approved authority remains usable; saving will retry. Source: \(legacyURL.lastPathComponent)." }
            throw error
        }
    }

    package func commit(operationID: UUID, mutations: [OverseerContinuityMutation], origin: String) throws -> OverseerContinuityReceipt {
        guard mode.performsProductionFileIO else { throw OverseerContinuityError.unsafeLocation }
        do {
            let receipt = try database.commit(operationID: operationID, origin: origin, mutations: mutations)
            lock.withLock { failure = nil }
            return receipt
        } catch {
            lock.withLock { failure = "Continuity save failed (\(error)). The current live decision still applies in this process; it is not durably saved or shared. Saving will retry." }
            throw error
        }
    }

    private func preserveLegacy() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacyURL.path) else { return }
        // Bound the read, reject aliases, and verify that the original inode/bytes did not change.
        let before = try fm.attributesOfItem(atPath: legacyURL.path)
        guard before[.type] as? FileAttributeType == .typeRegular,
              let size = before[.size] as? NSNumber, size.intValue <= 16 * 1024 * 1024
        else {
            lock.withLock { migration = "Legacy continuity preserved in place; unsupported file or size. New user decisions remain usable." }
            return
        }
        let bytes = try Data(contentsOf: legacyURL)
        let after = try fm.attributesOfItem(atPath: legacyURL.path)
        guard before[.systemFileNumber] as? NSNumber == after[.systemFileNumber] as? NSNumber,
              before[.modificationDate] as? Date == after[.modificationDate] as? Date,
              before[.size] as? NSNumber == after[.size] as? NSNumber
        else {
            lock.withLock { migration = "Legacy continuity changed while being read; activation deferred, original untouched." }
            return
        }
        let digest = OverseerContinuityStore.digest(bytes)
        // Never probe the legacy flock: even a short shared lock can poison an older release
        // process's one-shot exclusive acquisition. Read/copy bytes only, without touching its lock.
        let reason = legacyPolicy == .sameProfile ? "same_profile_migration" : "user_review_required"
        let source = OverseerLegacySource(id: "\(kind.rawValue):\(OverseerContinuityStore.digest(Data(legacyURL.path.utf8))):\(digest)", path: legacyURL.path, digest: digest, bytes: bytes, reason: reason)
        let rows = Self.legacyRows(bytes, kind: kind)
        try database.archive(source, rows: rows)
        if rows.contains(where: { $0.mutation == nil }) {
            lock.withLock { migration = "Some legacy \(kind.rawValue) entries could not be validated (including any malformed terminal history). Their original bytes are preserved for recovery; only independently validated entries can restore. Existing database rows are unchanged." }
        }
        if legacyPolicy == .sameProfile {
            // Stable operation ID is kept in the ledger; archive outcomes make subsequent opens
            // idempotent even when the caller died immediately after activation.
            _ = try database.activateLegacy(sourceID: source.id, operationID: UUID(), origin: "same-profile-migration")
        } else {
            lock.withLock { migration = "Legacy \(kind.rawValue) continuity is preserved for explicit recovery (\(reason)); no unknown saved authority was activated. New user approvals remain usable." }
        }
    }

    package static func scopeRow(_ grant: DomainDelegationScopeGrant) throws -> OverseerContinuityRow {
        let anchor: String?
        let workspace: String?
        switch grant.kind {
        case let .session(target): anchor = target.uuidString
            workspace = nil
        case let .tree(root): anchor = root.uuidString
            workspace = nil
        case let .workspace(id): anchor = nil
            workspace = id.uuidString
        case .allSessions: anchor = nil
            workspace = nil
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try .init(
            kind: .scope,
            id: grant.id.uuidString,
            parentID: grant.parentScopeID?.uuidString,
            ownerID: grant.granteeSessionID.uuidString,
            anchorID: anchor,
            workspaceID: workspace,
            capabilities: grant.capabilities.map(\.rawValue),
            expiresAt: grant.guardrails.expiresAt,
            payload: encoder.encode(grant)
        )
    }

    /// Retention only. Decode the owning contracts without opening/migrating a store or
    /// activating a grant. Unknown/malformed input aborts refresh with prior bytes intact.
    package static func legacyBackingIdentities(_ bytes: Data, kind: OverseerContinuityKind) throws -> OverseerContinuityStore.BackingIdentities {
        struct Header: Decodable { let version: Int }
        // Old envelopes may omit clean-shutdown bookkeeping. Read the owning grant
        // model, not unrelated fields that the live legacy importer also ignores.
        struct ScopeEnvelope: Decodable { let scopes: [DomainDelegationScopeGrant] }
        let decoder = JSONDecoder()
        let version = try decoder.decode(Header.self, from: bytes).version
        let supported = kind == .scope ? DelegationScopeDocument.currentVersion : 1
        guard (1 ... supported).contains(version) else { throw OverseerContinuityError.incompatibleSchema(version) }
        var result = OverseerContinuityStore.BackingIdentities()
        switch kind {
        case .scope:
            for grant in try decoder.decode(ScopeEnvelope.self, from: bytes).scopes {
                result.sessions.insert(grant.granteeSessionID.uuidString)
                switch grant.kind {
                case let .session(id), let .tree(id): result.sessions.insert(id.uuidString)
                case let .workspace(id): result.workspaces.insert(id.uuidString)
                case .allSessions: break
                }
            }
        case .link:
            for link in try decoder.decode(AgentSessionOversightIntentDocument.self, from: bytes).links {
                result.sessions.insert(link.observerSessionID.uuidString)
                result.sessions.insert(link.targetSessionID.uuidString)
            }
        case .worktree:
            decoder.dateDecodingStrategy = .iso8601
            for record in try decoder.decode(WorktreeOwnershipDocument.self, from: bytes).worktrees {
                if let id = record.createdBySessionID { result.sessions.insert(id.uuidString) }
            }
        }
        return result
    }

    private static func legacyRows(_ bytes: Data, kind: OverseerContinuityKind) -> [OverseerLegacyRow] {
        guard let document = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let version = document["version"] as? Int, (1 ... (kind == .scope ? 2 : 1)).contains(version)
        else {
            return [.init(ordinal: 0, raw: bytes, mutation: nil, outcome: "rejected_document_schema")]
        }
        let key = kind == .scope ? "scopes" : kind == .link ? "links" : "worktrees"
        let values = document[key] as? [Any] ?? []
        let decoder = JSONDecoder()
        if kind == .worktree { decoder.dateDecodingStrategy = .iso8601 }
        var result: [OverseerLegacyRow] = []
        if let raw = document["revoked_scope_ids"] {
            guard let strings = raw as? [String], strings.allSatisfy({ UUID(uuidString: $0) != nil }) else {
                return [.init(ordinal: 0, raw: bytes, mutation: nil, outcome: "rejected_terminal_history")]
            }
        }
        let revoked = Set((document["revoked_scope_ids"] as? [String] ?? []).compactMap(UUID.init(uuidString:)))
        // Terminal identities precede grants, so a stale grant in the same document never wins.
        for id in revoked.sorted(by: { $0.uuidString < $1.uuidString }) {
            result.append(.init(ordinal: result.count, raw: Data(id.uuidString.utf8), mutation: .revokeScope(id.uuidString), outcome: "review"))
        }
        var pending: [(Data, OverseerContinuityMutation?)] = values.map { value in
            let data = (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])) ?? Data()
            let mutation: OverseerContinuityMutation? = switch kind {
            case .scope:
                (try? decoder.decode(DomainDelegationScopeGrant.self, from: data)).flatMap { try? .grant(scopeRow($0)) }
            case .link:
                (try? decoder.decode(AgentSessionOversightIntent.self, from: data)).flatMap { pair in
                    guard !pair.isSelfPair else { return nil }
                    return .put(.init(kind: .link, id: pair.continuityID, ownerID: pair.observerSessionID.uuidString, anchorID: pair.targetSessionID.uuidString, payload: data), expectedRevision: nil)
                }
            case .worktree:
                (try? decoder.decode(WorktreeOwnershipRecord.self, from: data)).map { .put(.init(kind: .worktree, id: $0.worktreeID, ownerID: $0.createdBySessionID?.uuidString, payload: data), expectedRevision: nil) }
            }
            return (data, mutation)
        }
        // Parents before attenuated children. Invalid/missing/cyclic chains remain recoverable rows.
        if kind == .scope {
            var seen = Set<String>()
            var ordered: [(Data, OverseerContinuityMutation?)] = []
            while !pending.isEmpty {
                guard let i = pending.firstIndex(where: { _, mutation in
                    guard case let .grant(row) = mutation else { return true }
                    return row.parentID == nil || row.parentID.map(seen.contains) == true
                }) else { ordered += pending
                    break
                }
                let item = pending.remove(at: i)
                if case let .grant(row) = item.1 { seen.insert(row.id) }
                ordered.append(item)
            }
            pending = ordered
        }
        for (data, mutation) in pending {
            result.append(.init(ordinal: result.count, raw: data, mutation: mutation, outcome: mutation == nil ? "rejected_row" : "review"))
        }
        return result
    }
}

package extension AgentSessionOversightIntent {
    var continuityID: String {
        observerSessionID.uuidString + ":" + targetSessionID.uuidString
    }
}
