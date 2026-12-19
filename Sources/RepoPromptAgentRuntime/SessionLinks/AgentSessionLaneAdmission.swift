import Foundation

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
