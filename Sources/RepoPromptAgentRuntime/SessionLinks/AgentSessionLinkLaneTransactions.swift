import Foundation
import RepoPromptDomainRuntime

/// Host-neutral inputs and receipts for the bridge's process-local lane transaction.
// swiftformat:disable:next redundantSendable
package struct AgentSessionLaneCreateRequest: Sendable {
    package let idempotencyKey: String
    package let role: String?
    package var modelID: String?
    package let sessionName: String?
    /// The caller's selector, not a window/workspace binding that can move after the request.
    package var workspaceSelector: String?
    package let message: String?
    package let workflowReference: AgentWorkflowReference?

    package init(
        idempotencyKey: String,
        role: String?,
        modelID: String? = nil,
        sessionName: String?,
        workspaceSelector: String? = nil,
        message: String?,
        workflowReference: AgentWorkflowReference?
    ) {
        self.idempotencyKey = idempotencyKey
        self.role = role
        self.modelID = modelID
        self.sessionName = sessionName
        self.workspaceSelector = workspaceSelector
        self.message = message
        self.workflowReference = workflowReference
    }

    package var digest: String {
        let fields = [
            modelID.map { "model:\($0)" } ?? role ?? "pair", sessionName ?? "", Self.canonicalSelector(workspaceSelector),
            message ?? "", AgentWorkflowReference.canonicalSelector(for: workflowReference)
        ]
        let canonical = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return AgentSessionLinkMessageDigest.digest(message: canonical, workflowSelector: "create_lane/v1")
    }

    package static func canonicalSelector(_ value: String?) -> String {
        guard let value else { return "caller-workspace" }
        if let id = UUID(uuidString: value) { return "id:\(id.uuidString)" }
        let folded = value.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        return "name:\(folded.precomposedStringWithCanonicalMapping)"
    }
}

// swiftformat:disable:next redundantSendable
package enum AgentSessionLaneHostCreationOutcome: Sendable {
    case created(sessionID: UUID, tabID: UUID, bindingToken: AgentSessionRestorationBindingToken)
    case creationIncomplete(sessionID: UUID, tabID: UUID)
}

// swiftformat:disable:next redundantSendable
package enum AgentSessionLaneHostUnavailable: Error, Sendable {
    case unavailable
}

/// Admission failed before provider start. Keep the app-owned persistence evidence typed across
/// the host boundary; a rendered MCP error is not a persistence or retry protocol.
// swiftformat:disable:next redundantSendable
package struct AgentSessionLaneAdmissionFailure: Error, Equatable, Sendable {
    // swiftformat:disable:next redundantSendable
    package struct RetainedAdmission: Equatable, Sendable {
        /// Host boundary values; the lane transaction does not depend on workspace UI models.
        // swiftformat:disable:next redundantSendable
        package enum Recovery: Equatable, Sendable {
            case recovered, alreadyRecovered, localOnly, ownershipChanged, retryablePartial
            case failed(String), blockedManual(String)
        }

        package let identity: AgentProvisionalAdmissionIdentity
        package let recovery: Recovery

        package init(identity: AgentProvisionalAdmissionIdentity, recovery: Recovery) {
            self.identity = identity
            self.recovery = recovery
        }
    }

    package let reason: String
    package let saveResult: String
    package let category: String
    package let domainDiagnostic: String?
    package let domainErrorCode: String?
    package let workingCommitted: Bool
    package let retainedAdmission: RetainedAdmission?

    package init(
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

    package var detail: String {
        "Lane admission did not complete (reason=\(reason), save=\(saveResult), category=\(category)). No provider was started."
    }
}

// swiftformat:disable:next redundantSendable
package struct AgentSessionLaneDestination: Equatable, Sendable {
    package let windowID: Int
    package let workspaceID: UUID
    package let workspaceName: String

    package init(windowID: Int, workspaceID: UUID, workspaceName: String) {
        self.windowID = windowID
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
    }
}

// swiftformat:disable:next redundantSendable
package enum AgentSessionLaneDestinationFailure: Error, Equatable, Sendable {
    case callerWindowHasNoWorkspace, selectorMatchedNone, selectorAmbiguous, destinationChanged
    case hostError(String)
    /// App-authored refusal from lane session creation (e.g. the workspace binding was not
    /// durably accepted). The detail is agent-facing; no session was allocated.
    case creationRejected(String)
    case admissionRejected(AgentSessionLaneAdmissionFailure)

    package var subreason: String {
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

// swiftformat:disable:next redundantSendable
package enum AgentSessionLaneDestinationResolution: Sendable {
    case available(AgentSessionLaneDestination)
    case unavailable(AgentSessionLaneDestinationFailure)

    package var destination: AgentSessionLaneDestination? {
        if case let .available(value) = self { return value }
        return nil
    }
}

/// A destination was resolved, but scoped creation was refused before allocating any session.
/// Keeping this separate prevents the bridge from misreporting authority as destination failure.
// swiftformat:disable:next redundantSendable
package struct AgentSessionLaneSpawnAdmissionFailure: Error, Sendable {
    package let detail: String

    package init(detail: String) {
        self.detail = detail
    }

    /// Only the structured error emitted by our admission owner is decoded here, never target text.
    package var subreason: String {
        guard let start = detail.firstIndex(of: "{"),
              let fields = try? JSONSerialization.jsonObject(with: Data(detail[start...].utf8)) as? [String: Any]
        else { return "scope_denied" }
        return fields["subreason"] as? String ?? fields["code"] as? String ?? "scope_denied"
    }
}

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
