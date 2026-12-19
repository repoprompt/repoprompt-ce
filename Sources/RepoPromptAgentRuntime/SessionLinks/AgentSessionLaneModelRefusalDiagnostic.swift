import os
import RepoPromptDomainRuntime

package enum AgentSessionLaneModelRefusalDiagnostic {
    // swiftformat:disable:next redundantSendable
    package enum Stage: String, Sendable {
        case initialResolution = "initial_resolution"
        case preAllocationRevalidation = "pre_allocation_revalidation"
    }

    // swiftformat:disable:next redundantSendable
    package enum Reason: Sendable {
        case admission(AgentModelCatalogAdmissionError)
        case selectionChanged

        package var code: String {
            switch self {
            case let .admission(error): error.diagnosticCode
            case .selectionChanged: "model_selection_changed"
            }
        }
    }

    private static let log = OSLog(subsystem: "com.repoprompt.ce", category: "LaneModelAdmission")

    package static func record(
        stage: Stage, reason: Reason,
        emit: (String) -> Void = { os_log("%{public}@", log: log, type: .default, $0) }
    ) {
        emit("Lane model refused stage=\(stage.rawValue) reason=\(reason.code)")
    }
}
