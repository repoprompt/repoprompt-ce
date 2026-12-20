import Foundation

// swiftformat:disable:next redundantSendable
package struct AgentSessionLaneCreateReceipt: Equatable, Sendable {
    // swiftformat:disable:next redundantSendable
    package enum Result: Equatable, Sendable { case created, creationIncomplete, refused }
    // swiftformat:disable:next redundantSendable
    package enum Reason: String, Equatable, Sendable {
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

    // swiftformat:disable:next redundantSendable
    package enum FirstTask: Equatable, Sendable { case none, delivered, queued, failed }

    package let result: Result
    package let sessionID: UUID?
    package let sessionName: String?
    package let linked: Bool
    package let reason: Reason?
    package let firstTask: FirstTask
    package let laneCount: Int
    package var duplicate = false
    /// Whether full access waived the creator-lane quota at admission.
    package var laneQuotaWaived = false
    package var firstTaskReason: String?
    package var refusalDetail: String?
    package var admissionSubreason: String?
    package var destinationFailure: AgentSessionLaneDestinationFailure?
    package var refusalStage: String?
    /// Original destination display name, preserved on replay; not a live location or selector.
    package var workspaceName: String?
    package var targetWorkspaceID: UUID?

    package init(
        result: Result,
        sessionID: UUID?,
        sessionName: String?,
        linked: Bool,
        reason: Reason?,
        firstTask: FirstTask,
        laneCount: Int,
        duplicate: Bool = false,
        laneQuotaWaived: Bool = false,
        firstTaskReason: String? = nil,
        refusalDetail: String? = nil,
        admissionSubreason: String? = nil,
        destinationFailure: AgentSessionLaneDestinationFailure? = nil,
        refusalStage: String? = nil,
        workspaceName: String? = nil,
        targetWorkspaceID: UUID? = nil
    ) {
        self.result = result
        self.sessionID = sessionID
        self.sessionName = sessionName
        self.linked = linked
        self.reason = reason
        self.firstTask = firstTask
        self.laneCount = laneCount
        self.duplicate = duplicate
        self.laneQuotaWaived = laneQuotaWaived
        self.firstTaskReason = firstTaskReason
        self.refusalDetail = refusalDetail
        self.admissionSubreason = admissionSubreason
        self.destinationFailure = destinationFailure
        self.refusalStage = refusalStage
        self.workspaceName = workspaceName
        self.targetWorkspaceID = targetWorkspaceID
    }

    package static func refused(_ reason: Reason, laneCount: Int = 0) -> Self {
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

// swiftformat:disable:next redundantSendable
package enum AgentSessionLaneRetireOutcome: Equatable, Sendable {
    // swiftformat:disable:next redundantSendable
    package enum Reason: String, Equatable, Sendable {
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

        package var wireReason: String {
            subreason == nil ? rawValue : Reason.laneInUse.rawValue
        }

        package var subreason: String? {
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
