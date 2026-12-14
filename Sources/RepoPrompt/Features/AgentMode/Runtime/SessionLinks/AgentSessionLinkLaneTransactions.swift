import Foundation
import RepoPromptDomainRuntime

/// Host-neutral inputs and receipts for the bridge's process-local lane transaction.
struct AgentSessionLaneCreateRequest {
    let idempotencyKey: String
    let role: String?
    var modelID: String?
    let sessionName: String?
    /// The caller's selector, not a window/workspace binding that can move after the request.
    var workspaceSelector: String?
    let message: String?
    let workflowReference: AgentWorkflowReference?

    var digest: String {
        let fields = [
            modelID.map { "model:\($0)" } ?? role ?? "pair", sessionName ?? "", Self.canonicalSelector(workspaceSelector),
            message ?? "", AgentWorkflowReference.canonicalSelector(for: workflowReference)
        ]
        let canonical = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return AgentSessionLinkMessageDigest.digest(message: canonical, workflowSelector: "create_lane/v1")
    }

    static func canonicalSelector(_ value: String?) -> String {
        guard let value else { return "caller-workspace" }
        if let id = UUID(uuidString: value) { return "id:\(id.uuidString)" }
        let folded = value.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        return "name:\(folded.precomposedStringWithCanonicalMapping)"
    }
}

enum AgentSessionLaneHostCreationOutcome {
    case created(sessionID: UUID, tabID: UUID, bindingToken: AgentSessionRestorationBindingToken)
    case creationIncomplete(sessionID: UUID, tabID: UUID)
}

enum AgentSessionLaneHostUnavailable: Error { case unavailable }

/// Admission failed before provider start. Keep the app-owned persistence evidence typed across
/// the host boundary; a rendered MCP error is not a persistence or retry protocol.
struct AgentSessionLaneAdmissionFailure: Error, Equatable {
    struct RetainedAdmission: Equatable {
        /// Host boundary values; the lane transaction does not depend on workspace UI models.
        enum Recovery: Equatable {
            case recovered, alreadyRecovered, localOnly, ownershipChanged, retryablePartial
            case failed(String), blockedManual(String)
        }

        let identity: AgentProvisionalAdmissionIdentity
        let recovery: Recovery
    }

    let reason: String
    let saveResult: String
    let category: String
    let domainDiagnostic: String?
    let domainErrorCode: String?
    let workingCommitted: Bool
    let retainedAdmission: RetainedAdmission?

    init(
        reason: String, saveResult: String, category: String,
        domainDiagnostic: String?, domainErrorCode: String?, workingCommitted: Bool,
        retainedAdmission: RetainedAdmission? = nil
    ) {
        self.reason = reason
        self.saveResult = saveResult
        self.category = category
        self.domainDiagnostic = domainDiagnostic
        self.domainErrorCode = domainErrorCode
        self.workingCommitted = workingCommitted
        self.retainedAdmission = retainedAdmission
    }

    @MainActor
    init?(result: WorkspaceAgentFreshAdmission.Result) {
        let receipt: AgentAdmissionPersistenceReceipt
        let reason: AgentSessionLifecycleAuthority.RejectionReason
        let retained: RetainedAdmission?
        switch result {
        case .created: return nil
        case let .rejected(failed, rejection):
            (receipt, reason, retained) = (failed, rejection, nil)
        case let .recoveryRequired(identity, failed, rejection, recovery):
            receipt = failed
            reason = rejection
            let disposition: RetainedAdmission.Recovery = switch recovery {
            case .recovered: .recovered
            case .alreadyRecovered: .alreadyRecovered
            case .localOnly: .localOnly
            case .ownershipChanged: .ownershipChanged
            case .retryablePartial: .retryablePartial
            case let .failed(category): .failed(category.rawValue)
            case let .blockedManual(category): .blockedManual(category.rawValue)
            }
            retained = .init(identity: identity, recovery: disposition)
        }
        self.init(
            reason: reason.rawValue, saveResult: receipt.outcome.diagnosticCategory,
            category: receipt.outcome.normalizedFailureCategory?.rawValue ?? "none",
            domainDiagnostic: receipt.outcome.domainDiagnostic, domainErrorCode: receipt.outcome.domainErrorCode?.rawValue,
            workingCommitted: receipt.outcome.workingCommitted || receipt.commitEvidence != .none, retainedAdmission: retained
        )
    }

    var detail: String {
        "Lane admission did not complete (reason=\(reason), save=\(saveResult), category=\(category)). No provider was started."
    }
}

struct AgentSessionLaneDestination: Equatable {
    let windowID: Int
    let workspaceID: UUID
    let workspaceName: String
}

enum AgentSessionLaneDestinationFailure: Error, Equatable {
    case callerWindowHasNoWorkspace, selectorMatchedNone, selectorAmbiguous, destinationChanged
    case hostError(String)
    /// App-authored refusal from lane session creation (e.g. the workspace binding was not
    /// durably accepted). The detail is agent-facing; no session was allocated.
    case creationRejected(String)
    case admissionRejected(AgentSessionLaneAdmissionFailure)

    var subreason: String {
        switch self {
        case .callerWindowHasNoWorkspace: "caller_window_has_no_workspace"
        case .selectorMatchedNone: "selector_matched_none"
        case .selectorAmbiguous: "selector_ambiguous"
        case .destinationChanged: "destination_changed"
        case let .hostError(type): "host_error:\(type)"
        case .creationRejected: "lane_creation_rejected"
        case .admissionRejected: "workspace_admission_rejected"
        }
    }
}

enum AgentSessionLaneDestinationResolution {
    case available(AgentSessionLaneDestination)
    case unavailable(AgentSessionLaneDestinationFailure)

    var destination: AgentSessionLaneDestination? {
        if case let .available(value) = self { return value }
        return nil
    }
}

/// A destination was resolved, but scoped creation was refused before allocating any session.
/// Keeping this separate prevents the bridge from misreporting authority as destination failure.
struct AgentSessionLaneSpawnAdmissionFailure: Error {
    let detail: String

    /// Only the structured error emitted by our admission owner is decoded here, never target text.
    var subreason: String {
        guard let start = detail.firstIndex(of: "{"),
              let fields = try? JSONSerialization.jsonObject(with: Data(detail[start...].utf8)) as? [String: Any]
        else { return "scope_denied" }
        return fields["subreason"] as? String ?? fields["code"] as? String ?? "scope_denied"
    }
}

struct AgentSessionLaneCreateReceipt: Equatable {
    enum Result: Equatable { case created, creationIncomplete, refused }
    enum Reason: String, Equatable {
        case shuttingDown = "shutting_down"
        case denied
        case persistenceUnavailable = "persistence_unavailable"
        case destinationUnavailable = "destination_unavailable"
        case workspaceAdmissionRejected = "workspace_admission_rejected"
        case scopeDenied = "scope_denied"
        case hostUnavailable = "host_unavailable"
        case laneLimitReached = "lane_limit_reached"
        case admissionUnstable = "admission_unstable"
        case workflowUnavailable = "workflow_unavailable"
        case roleUnavailable = "role_unavailable"
        case modelUnavailable = "model_unavailable"
        case idempotencyConflict = "idempotency_conflict"
        case ledgerFull = "ledger_full"
        case saveFailed = "save_failed"
        case addFailed = "add_failed"
    }

    enum FirstTask: Equatable { case none, delivered, queued, failed }

    let result: Result
    let sessionID: UUID?
    let sessionName: String?
    let linked: Bool
    let reason: Reason?
    let firstTask: FirstTask
    let laneCount: Int
    var duplicate = false
    /// Whether full access waived the creator-lane quota at admission.
    var laneQuotaWaived = false
    var firstTaskReason: String?
    var refusalDetail: String?
    var admissionSubreason: String?
    var destinationFailure: AgentSessionLaneDestinationFailure?
    var refusalStage: String?
    /// Original destination display name, preserved on replay; not a live location or selector.
    var workspaceName: String?
    var targetWorkspaceID: UUID?

    static func refused(_ reason: Reason, laneCount: Int = 0) -> Self {
        Self(
            result: .refused,
            sessionID: nil,
            sessionName: nil,
            linked: false,
            reason: reason,
            firstTask: .none,
            laneCount: laneCount
        )
    }
}

enum AgentSessionLaneRetireOutcome: Equatable {
    enum Reason: String, Equatable {
        case denied
        case shuttingDown = "shutting_down"
        case notRetirable = "not_retirable"
        case managementNotGranted = "management_not_granted"
        case laneInUse = "lane_in_use"
        case laneInUseBindings = "lane_in_use_bindings"
        case laneInUseChildren = "lane_in_use_children"
        case laneInUseDiskChild = "lane_in_use_disk_child"
        case laneInUseInboundCount = "lane_in_use_in_count"
        case laneInUseInboundLink = "lane_in_use_in_link"
        case laneInUseInboundGeneration = "lane_in_use_in_gen"
        case laneInUseOutbound = "lane_in_use_outbound"
        case laneInUsePending = "lane_in_use_pending"
        case laneBusy = "lane_busy"
        case stopFailed = "stop_failed"
        case alreadyStopped = "already_stopped"

        var wireReason: String {
            subreason == nil ? rawValue : Reason.laneInUse.rawValue
        }

        var subreason: String? {
            switch self {
            case .laneInUse: "unknown"
            case .laneInUseBindings: "bindings"
            case .laneInUseChildren: "children"
            case .laneInUseDiskChild: "disk_child"
            case .laneInUseInboundCount: "in_count"
            case .laneInUseInboundLink: "in_link"
            case .laneInUseInboundGeneration: "in_gen"
            case .laneInUseOutbound: "outbound"
            case .laneInUsePending: "pending"
            default: nil
            }
        }
    }

    case retired(sessionID: UUID)
    case notRetired(sessionID: UUID, reason: Reason)
    case unlinkedNotStashed(sessionID: UUID)
}
