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
