import Foundation

package enum DomainCommandOrigin: Codable, Equatable, Sendable {
    case appPresentation(windowID: Int)
    case appMCP(connectionID: UUID?)
    case standalone
    case externalReload
}

private extension DomainCommandOrigin {
    var fingerprintComponent: String {
        switch self {
        case let .appPresentation(windowID): "presentation:\(windowID)"
        case let .appMCP(connectionID): "app-mcp:\(connectionID?.uuidString ?? "nil")"
        case .standalone: "standalone"
        case .externalReload: "external-reload"
        }
    }
}

package enum DomainWorkspaceMetadataPatchField<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    case unchanged
    case set(Value)
}

/// Atomic metadata patch applied directly to the latest canonical workspace document under
/// the authority mutation gate, without touching compose tabs, stashed tabs, prompts, or slices.
package struct DomainWorkspaceMetadataPatch: Codable, Equatable, Sendable {
    package var name: DomainWorkspaceMetadataPatchField<String>
    package var color: DomainWorkspaceMetadataPatchField<String?>
    package var isHiddenInMenus: DomainWorkspaceMetadataPatchField<Bool>
    package var isSavedWorkspace: DomainWorkspaceMetadataPatchField<Bool?>
    package var lastUsed: DomainWorkspaceMetadataPatchField<Date>
    package var dateModified: DomainWorkspaceMetadataPatchField<Date>
    package var repoPaths: DomainWorkspaceMetadataPatchField<[String]>

    package var rejectSystemWorkspace: Bool
    package var rejectConsolidatedRecoveryCopy: Bool
    package var expectedCompatibleNames: [String]?
    package var expectedCompatibleColors: [String?]?
    package var expectedConsolidatedIntoWorkspaceID: DomainWorkspaceMetadataPatchField<UUID?>
    package var preserveNewerDateModified: Bool

    package init(
        name: DomainWorkspaceMetadataPatchField<String> = .unchanged,
        color: DomainWorkspaceMetadataPatchField<String?> = .unchanged,
        isHiddenInMenus: DomainWorkspaceMetadataPatchField<Bool> = .unchanged,
        isSavedWorkspace: DomainWorkspaceMetadataPatchField<Bool?> = .unchanged,
        lastUsed: DomainWorkspaceMetadataPatchField<Date> = .unchanged,
        dateModified: DomainWorkspaceMetadataPatchField<Date> = .unchanged,
        repoPaths: DomainWorkspaceMetadataPatchField<[String]> = .unchanged,
        rejectSystemWorkspace: Bool = false,
        rejectConsolidatedRecoveryCopy: Bool = false,
        expectedCompatibleNames: [String]? = nil,
        expectedCompatibleColors: [String?]? = nil,
        expectedConsolidatedIntoWorkspaceID: DomainWorkspaceMetadataPatchField<UUID?> = .unchanged,
        preserveNewerDateModified: Bool = true
    ) {
        self.name = name
        self.color = color
        self.isHiddenInMenus = isHiddenInMenus
        self.isSavedWorkspace = isSavedWorkspace
        self.lastUsed = lastUsed
        self.dateModified = dateModified
        self.repoPaths = repoPaths
        self.rejectSystemWorkspace = rejectSystemWorkspace
        self.rejectConsolidatedRecoveryCopy = rejectConsolidatedRecoveryCopy
        self.expectedCompatibleNames = expectedCompatibleNames
        self.expectedCompatibleColors = expectedCompatibleColors
        self.expectedConsolidatedIntoWorkspaceID = expectedConsolidatedIntoWorkspaceID
        self.preserveNewerDateModified = preserveNewerDateModified
    }

    package var hasMutations: Bool {
        name != .unchanged
            || color != .unchanged
            || isHiddenInMenus != .unchanged
            || isSavedWorkspace != .unchanged
            || lastUsed != .unchanged
            || dateModified != .unchanged
            || repoPaths != .unchanged
    }
}

package enum DomainWorkspaceCommand: Codable, Equatable, Sendable {
    case createWorkspace(DomainWorkspaceDocument)
    case resolveOrCreateWorkspaceForExactRoot(
        document: DomainWorkspaceDocument,
        canonicalRootPath: String
    )
    case replaceWorkingDocument(DomainWorkspaceDocument)
    case updateWorkspaceMetadata(workspaceID: UUID, patch: DomainWorkspaceMetadataPatch)
    case saveWorkspaceDocument(workspaceID: UUID)
    case deleteWorkspace(workspaceID: UUID)
    case resolveExternalConflict(
        workspaceID: UUID,
        acceptExternal: Bool,
        protectedAgentIdentities: [DomainProtectedAgentIdentity]
    )
}

/// Opt-in command behavior for mutations that must never replay their captured bytes over a
/// concurrent durable winner.
package enum DomainWorkspaceConflictRecoveryPolicy: String, Codable, Equatable, Sendable {
    case failClosed
}

package struct DomainWorkspaceCommandEnvelope: Codable, Equatable, Sendable {
    package let operationID: UUID
    package let expectedCatalogRevision: UInt64?
    package let expectedWorkspaceRevision: UInt64?
    package let expectedContextRevision: UInt64?
    package let conflictRecoveryPolicy: DomainWorkspaceConflictRecoveryPolicy?
    package let origin: DomainCommandOrigin
    package let command: DomainWorkspaceCommand

    package init(
        operationID: UUID,
        expectedCatalogRevision: UInt64? = nil,
        expectedWorkspaceRevision: UInt64? = nil,
        expectedContextRevision: UInt64? = nil,
        conflictRecoveryPolicy: DomainWorkspaceConflictRecoveryPolicy? = nil,
        origin: DomainCommandOrigin,
        command: DomainWorkspaceCommand
    ) {
        self.operationID = operationID
        self.expectedCatalogRevision = expectedCatalogRevision
        self.expectedWorkspaceRevision = expectedWorkspaceRevision
        self.expectedContextRevision = expectedContextRevision
        self.conflictRecoveryPolicy = conflictRecoveryPolicy
        self.origin = origin
        self.command = command
    }

    package var fingerprint: String {
        var components = [
            operationID.uuidString,
            expectedCatalogRevision.map(String.init) ?? "nil",
            expectedWorkspaceRevision.map(String.init) ?? "nil",
            expectedContextRevision.map(String.init) ?? "nil",
            origin.fingerprintComponent
        ]
        if let conflictRecoveryPolicy {
            components.append("conflict-recovery:\(conflictRecoveryPolicy.rawValue)")
        }
        switch command {
        case let .createWorkspace(document):
            components += [
                "create",
                document.workspaceID.uuidString,
                document.fileURL.absoluteString,
                document.contentDigest
            ]
        case let .resolveOrCreateWorkspaceForExactRoot(document, canonicalRootPath):
            components += [
                "resolve-or-create-exact-root",
                document.workspaceID.uuidString,
                document.fileURL.absoluteString,
                document.contentDigest,
                canonicalRootPath
            ]
        case let .replaceWorkingDocument(document):
            components += [
                "replace",
                document.workspaceID.uuidString,
                document.fileURL.absoluteString,
                document.contentDigest
            ]
        case let .updateWorkspaceMetadata(workspaceID, patch):
            components += ["update-metadata", workspaceID.uuidString]
            components += Self.metadataPatchFingerprintComponents(patch)
        case let .saveWorkspaceDocument(workspaceID):
            components += ["save", workspaceID.uuidString]
        case let .deleteWorkspace(workspaceID):
            components += ["delete", workspaceID.uuidString]
        case let .resolveExternalConflict(workspaceID, acceptExternal, protectedAgentIdentities):
            components += ["resolve", workspaceID.uuidString, acceptExternal ? "external" : "local"]
            components += protectedAgentIdentities
                .sorted {
                    if $0.location.rawValue != $1.location.rawValue {
                        return $0.location.rawValue < $1.location.rawValue
                    }
                    return $0.tabID.uuidString < $1.tabID.uuidString
                }
                .flatMap {
                    [
                        $0.location.rawValue,
                        $0.tabID.uuidString,
                        $0.activeAgentSessionID?.uuidString ?? "nil",
                        $0.isPinned ? "pinned" : "unpinned"
                    ]
                }
        }
        let canonical = components.map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
        return DomainContentDigest.sha256(Data(canonical.utf8))
    }

    private static func metadataPatchFingerprintComponents(
        _ patch: DomainWorkspaceMetadataPatch
    ) -> [String] {
        var components: [String] = []
        switch patch.name {
        case .unchanged: components.append("name:unchanged")
        case let .set(value): components += ["name:set", value]
        }
        switch patch.color {
        case .unchanged: components.append("color:unchanged")
        case let .set(value): components += ["color:set", value ?? "nil"]
        }
        switch patch.isHiddenInMenus {
        case .unchanged: components.append("hidden:unchanged")
        case let .set(value): components += ["hidden:set", value ? "true" : "false"]
        }
        switch patch.isSavedWorkspace {
        case .unchanged: components.append("saved:unchanged")
        case let .set(value): components += ["saved:set", value.map { $0 ? "true" : "false" } ?? "nil"]
        }
        switch patch.lastUsed {
        case .unchanged: components.append("lastUsed:unchanged")
        case let .set(value): components += ["lastUsed:set", String(value.timeIntervalSinceReferenceDate.bitPattern)]
        }
        switch patch.dateModified {
        case .unchanged: components.append("dateModified:unchanged")
        case let .set(value): components += ["dateModified:set", String(value.timeIntervalSinceReferenceDate.bitPattern)]
        }
        switch patch.repoPaths {
        case .unchanged: components.append("repoPaths:unchanged")
        case let .set(value): components += ["repoPaths:set"] + value
        }
        components += [
            patch.rejectSystemWorkspace ? "rejectSystem:1" : "rejectSystem:0",
            patch.rejectConsolidatedRecoveryCopy ? "rejectConsolidated:1" : "rejectConsolidated:0",
            patch.preserveNewerDateModified ? "preserveNewerDateModified:1" : "preserveNewerDateModified:0"
        ]
        if let expectedNames = patch.expectedCompatibleNames {
            components += ["expectedNames"] + expectedNames.sorted()
        }
        if let expectedColors = patch.expectedCompatibleColors {
            let encodedColors = expectedColors.map { $0 ?? "<nil>" }.sorted()
            components += ["expectedColors"] + encodedColors
        }
        switch patch.expectedConsolidatedIntoWorkspaceID {
        case .unchanged: components.append("expectedConsolidated:unchanged")
        case let .set(value): components += ["expectedConsolidated:set", value?.uuidString ?? "nil"]
        }
        return components
    }
}

package enum DomainCommandDisposition: String, Codable, Sendable {
    case applied
    case unchanged
    case conflict
    case readOnly
    case invalid
    case failed
    case deduplicated
}

package enum DomainCommandErrorCode: String, Codable, Sendable {
    case stateConflict = "state_conflict"
    case runtimeReadOnlyDegraded = "runtime_read_only_degraded"
    case workspaceExternalConflict = "workspace_external_conflict"
    case workspaceReadOnlyDegraded = "workspace_read_only_degraded"
    case protectedAgentIdentityConflict = "protected_agent_identity_conflict"
    case operationIDCollision = "operation_id_collision"
    case workspaceUnavailable = "workspace_unavailable"
    case invalidDocument = "invalid_document"
    case persistenceFailure = "persistence_failure"
    case lockTimedOut = "lock_timed_out"
    case cancelled
    /// A durable replacement was refused because the bytes it would discard have no verified
    /// recovery backup yet (#335). Nothing durable changed; a later save may retry.
    case recoveryBackupRequired = "recovery_backup_required"
}

package enum DomainExactRootResolution: String, Codable, Equatable, Sendable {
    case created
    case reused
    case recoveryBlocked
}

package struct DomainCommandOutcome: Codable, Equatable, Sendable {
    package let operationID: UUID
    package let disposition: DomainCommandDisposition
    package let before: DomainRevisionState?
    package let after: DomainRevisionState?
    package let catalogRevision: UInt64
    package let resultingDigest: String?
    package let errorCode: DomainCommandErrorCode?
    package let diagnostic: String?
    package let workspace: DomainWorkspaceSnapshot?
    package let exactRootResolution: DomainExactRootResolution?
    /// Which durable copy a `recoveryBackupRequired` refusal protected (#335).
    package let recoveryBackupLocation: DomainDurableReplacement.Location?

    package init(
        operationID: UUID,
        disposition: DomainCommandDisposition,
        before: DomainRevisionState?,
        after: DomainRevisionState?,
        catalogRevision: UInt64,
        resultingDigest: String?,
        errorCode: DomainCommandErrorCode? = nil,
        diagnostic: String? = nil,
        workspace: DomainWorkspaceSnapshot? = nil,
        exactRootResolution: DomainExactRootResolution? = nil,
        recoveryBackupLocation: DomainDurableReplacement.Location? = nil
    ) {
        self.recoveryBackupLocation = recoveryBackupLocation
        self.operationID = operationID
        self.disposition = disposition
        self.before = before
        self.after = after
        self.catalogRevision = catalogRevision
        self.resultingDigest = resultingDigest
        self.errorCode = errorCode
        self.diagnostic = diagnostic
        self.workspace = workspace
        self.exactRootResolution = exactRootResolution
    }
}

struct DomainRecordedOperation: Codable, Equatable, Sendable {
    let operationID: UUID
    let fingerprint: String
    let recordedAt: Date
    let disposition: DomainCommandDisposition
    let before: DomainRevisionState?
    private(set) var after: DomainRevisionState?
    let catalogRevision: UInt64
    let resultingDigest: String?
    let resultingWorkspaceID: UUID?
    let errorCode: DomainCommandErrorCode?
    let diagnostic: String?
    let exactRootResolution: DomainExactRootResolution?

    init(
        fingerprint: String,
        recordedAt: Date,
        outcome: DomainCommandOutcome,
        resultingWorkspaceID: UUID? = nil
    ) {
        operationID = outcome.operationID
        self.fingerprint = fingerprint
        self.recordedAt = recordedAt
        disposition = outcome.disposition
        before = outcome.before
        after = outcome.after
        catalogRevision = outcome.catalogRevision
        resultingDigest = outcome.resultingDigest
        self.resultingWorkspaceID = resultingWorkspaceID ?? outcome.workspace?.document.workspaceID
        errorCode = outcome.errorCode
        diagnostic = outcome.diagnostic
        exactRootResolution = outcome.exactRootResolution
    }

    func recordingAfter(_ revisions: DomainRevisionState) -> Self {
        var receipt = self
        receipt.after = revisions
        return receipt
    }

    func outcome(workspace: DomainWorkspaceSnapshot?) -> DomainCommandOutcome {
        DomainCommandOutcome(
            operationID: operationID,
            disposition: .deduplicated,
            before: before,
            after: after,
            catalogRevision: catalogRevision,
            resultingDigest: resultingDigest,
            errorCode: errorCode,
            diagnostic: diagnostic,
            workspace: workspace,
            exactRootResolution: exactRootResolution
        )
    }
}
