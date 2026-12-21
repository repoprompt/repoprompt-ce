import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

package enum ACPPromptPhase: Equatable {
    case setup
    case entered
    case providerDispatch
}

package enum ACPTransientOperationResult: Equatable {
    case completed
    case cancelled
    /// Reused setup was interrupted before sending; retain the warm controller.
    case cancelledBeforeSend
    case failed(errorText: String?)
    /// A provider control command refused before anything reached the provider. It fails the run
    /// like `.failed`, but the live controller it was addressed to is left in place: nothing about
    /// that session changed, so tearing it down would only discard the target's warm session.
    case refusedBeforeSend(errorText: String)
    case unwrittenProviderSwitch(errorText: String)
    /// The provider failed a dispatched turn but attests its session stayed open. The run fails,
    /// and the warm controller is kept so the next user message reuses it; the turn is not resent.
    case failedRetainingController(errorText: String?)
    case superseded

    package var debugDescription: String {
        switch self {
        case .completed:
            "state=completed error=nil"
        case .cancelled:
            "state=cancelled error=nil"
        case .cancelledBeforeSend:
            "state=cancelledBeforeSend error=nil"
        case let .failed(errorText):
            "state=failed error=\(errorText ?? "nil")"
        case let .refusedBeforeSend(errorText):
            "state=refusedBeforeSend error=\(errorText)"
        case let .unwrittenProviderSwitch(errorText):
            "state=unwrittenProviderSwitch error=\(errorText)"
        case let .failedRetainingController(errorText):
            "state=failedRetainingController error=\(errorText ?? "nil")"
        case .superseded:
            "state=superseded error=nil"
        }
    }
}

package struct ACPTransientExecutionClassification {
    package let report: DomainAgentRunExecutionReport
    package let errorText: String?
    package var retainsController: Bool
    package var attachmentDisposition: DomainAgentRunAttachmentTurnDisposition

    package init(
        report: DomainAgentRunExecutionReport,
        errorText: String?,
        retainsController: Bool = false,
        attachmentDisposition: DomainAgentRunAttachmentTurnDisposition = .deleteFiles
    ) {
        self.report = report
        self.errorText = errorText
        self.retainsController = retainsController
        self.attachmentDisposition = attachmentDisposition
    }
}

package enum ACPExistingControllerProbe: Equatable {
    case compatibility
    case reusability
    case replacementShutdown
    case controlCommand
}

package enum ACPStartupBoundary: Equatable {
    case taskEntry
    case toolTrackingCompleted
    case leaseAcquired
    case acquireFailureOutcome
    case bootstrapStarting
    case bootstrapCompleted
    case resumeRecoveryStaged
    case configuration
    case routingReleased
    case prePromptFailure
    case reusabilityProbed
    case deferredLeaseAcquired
    case controlPromptAdmission
    case controlPromptPrepared
    case promptPrepared
    case promptStreamAcquired
    case providerInputPreparing
    case providerInputProved
}

package struct ACPConfigurationInterruptedError: Error {
    package init() {}
}

/// Pure ACP execution-classification, timing, error-formatting, and configuration-sequence policies.
package enum ACPExecutionPolicy {
    private struct ExplicitTerminalFailure: Error {
        let errorText: String?
    }

    /// A provider control command that completes in under this span with no transcript output is
    /// treated as fire-and-forget: the provider may still be working in the background. The bound
    /// exists to exclude a hypothetical in-turn compaction (real model work, many seconds), and is
    /// deliberately forgiving of main-actor stalls — a missed note only loses the hint, never
    /// misreports the outcome.
    package static let fireAndForgetCommandWindow: TimeInterval = 5

    /// How long a fire-and-forget ACP compaction is protected from a cancelling next prompt: the top
    /// of the provider's observed ~60–90 s background span.
    package static let backgroundCompactionSettleDuration: TimeInterval = 90

    package static let unexpectedStreamEndMessage = "ACP events stream ended unexpectedly."

    package static func displayText(for error: Error) -> String {
        if let providerError = error as? AIProviderError {
            switch providerError {
            case .missingOllamaURL:
                return "Missing Ollama URL."
            case .missingAzureConfiguration:
                return "Missing Azure OpenAI configuration."
            case .missingAPIKey:
                return "Missing API key."
            case .missingURL:
                return "Missing provider URL."
            case .providerNotConfigured:
                return "Provider is not configured."
            case .invalidModel:
                return "Invalid model."
            case .invalidSystemPrompt:
                return "Invalid system prompt."
            case .messageCreationFailed:
                return "Failed to create provider message."
            case let .invalidResponse(detail), let .invalidConfiguration(detail):
                return detail
            case let .apiError(source), let .unknown(source):
                return source.map(displayText) ?? String(describing: providerError)
            }
        }
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
           !description.isEmpty
        {
            return description
        }
        let nsError = error as NSError
        if nsError.domain != NSCocoaErrorDomain || nsError.code != 0 {
            let description = nsError.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if !description.isEmpty, description != "The operation couldn’t be completed." {
                return description
            }
        }
        return String(describing: error)
    }

    package static func executeTransientOperation(
        isolation: isolated (any Actor)? = #isolation,
        _ operation: () async throws -> ACPTransientOperationResult
    ) async -> ACPTransientExecutionClassification {
        var explicitFailureText: String??
        var attachmentDisposition: DomainAgentRunAttachmentTurnDisposition = .deleteFiles
        var retainsController = false
        let report = await DomainAgentRunExecutionCore.execute(
            isolation: isolation,
            failureText: { error in
                if let failure = error as? ExplicitTerminalFailure {
                    return failure.errorText ?? ""
                }
                return displayText(for: error)
            }
        ) {
            switch try await operation() {
            case .completed:
                return .completed(assistantText: nil)
            case .cancelled:
                throw CancellationError()
            case .cancelledBeforeSend:
                retainsController = true
                throw CancellationError()
            case let .failed(errorText):
                explicitFailureText = .some(errorText)
                throw ExplicitTerminalFailure(errorText: errorText)
            case let .refusedBeforeSend(errorText):
                retainsController = true
                explicitFailureText = .some(errorText)
                throw ExplicitTerminalFailure(errorText: errorText)
            case let .failedRetainingController(errorText):
                retainsController = true
                explicitFailureText = .some(errorText)
                throw ExplicitTerminalFailure(errorText: errorText)
            case let .unwrittenProviderSwitch(errorText):
                retainsController = true
                attachmentDisposition = .keepFiles
                explicitFailureText = .some(errorText)
                throw ExplicitTerminalFailure(errorText: errorText)
            case .superseded:
                return .superseded
            }
        }

        let errorText: String? = if case let .some(explicitText) = explicitFailureText {
            explicitText
        } else if case let .terminal(outcome) = report.result, outcome.kind == .failed {
            outcome.assistantText
        } else {
            nil
        }
        return ACPTransientExecutionClassification(
            report: report,
            errorText: errorText,
            retainsController: retainsController,
            attachmentDisposition: attachmentDisposition
        )
    }

    /// Configuration calls can suspend on provider RPCs. Re-check ownership before and after
    /// every step so an attempt superseded during one response cannot continue with later writes.
    package static func performConfigurationSequenceIfCurrent(
        isolation _: isolated (any Actor)? = #isolation,
        isCurrent: () -> Bool,
        operations: [() async throws -> Void]
    ) async throws -> Bool {
        for operation in operations {
            guard isCurrent() else { return false }
            do {
                try await operation()
            } catch is ACPConfigurationInterruptedError {
                return false
            }
            guard isCurrent() else { return false }
        }
        return true
    }

    /// A control command's controller that cannot take a turn now: retired as after any failed turn
    /// when it can never run another, left in place (nothing was sent) when it is merely busy.
    package static func controlCommandUnreusableOutcome(
        isRetired: Bool,
        agentDisplayName: String
    ) -> ACPTransientOperationResult {
        isRetired
            ? .failed(errorText: "\(agentDisplayName) ACP session is no longer reusable, so the requested command was not run.")
            : .refusedBeforeSend(errorText: "\(agentDisplayName) ACP session was busy, so the requested command was not run.")
    }

    package static func promptFailureErrorText(
        outcome: ACPTransientOperationResult,
        fallback: String
    ) -> String {
        let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        let outcomeError: String? = if case let .failed(errorText) = outcome {
            errorText?.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            nil
        }
        guard let outcomeError,
              !outcomeError.isEmpty,
              outcomeError != unexpectedStreamEndMessage
        else {
            return trimmedFallback.isEmpty ? unexpectedStreamEndMessage : trimmedFallback
        }
        return outcomeError
    }
}
