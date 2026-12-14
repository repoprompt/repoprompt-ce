import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts

package enum ClaudeEnsureSessionOutcome: Equatable {
    case ready
    case failed(message: String)
    case superseded
}

package enum ClaudeNativeSendOutcome: Equatable {
    case sent
    case failed(message: String)
    case superseded
}

package struct ClaudeControllerLaunchSettings: Equatable {
    package let runtimeVariant: ClaudeCodeRuntimeVariant
    package let workspacePath: String?
    package var permissionMode: String?
    package let allowNativeBashTool: Bool?
    package let mcpStrictMode: Bool?
    package var allowsSessionToolGrants: Bool

    package init(
        runtimeVariant: ClaudeCodeRuntimeVariant,
        workspacePath: String?,
        permissionMode: String?,
        allowNativeBashTool: Bool?,
        mcpStrictMode: Bool?,
        allowsSessionToolGrants: Bool = true
    ) {
        self.runtimeVariant = runtimeVariant
        self.workspacePath = workspacePath
        self.permissionMode = permissionMode
        self.allowNativeBashTool = allowNativeBashTool
        self.mcpStrictMode = mcpStrictMode
        self.allowsSessionToolGrants = allowsSessionToolGrants
    }
}

package enum ClaudeAdoptedRunRoutePreparation: Equatable {
    case unchanged
    case renewed
    case refused
}

package enum ClaudeCoordinatorPolicy {
    package static let inputNotSentMessage = "Claude dispatch was cancelled or its configuration changed. No message was sent; retry the turn."
    package static let unexpectedStreamEndMessage = "Claude events stream ended unexpectedly. The run may need to be restarted."

    /// Prefix of the bracketed code every route-verification refusal ends with. Each such refusal
    /// happens before `sendUserMessage`, so nothing reached the provider.
    package static let routeVerificationFailureMarkerPrefix = "[route:"

    package static func mcpInitializationFailureMessage(sessionID: String?) -> String {
        "RepoPrompt MCP failed to initialize for Claude (session \(sessionID ?? "unknown"))."
    }

    package static func isRouteVerificationFailure(_ message: String) -> Bool {
        message.contains(routeVerificationFailureMarkerPrefix)
    }

    package static func shouldRetryFreshStartWithoutResume(
        after error: Error,
        existingSessionID: String?
    ) -> Bool {
        guard
            let existingSessionID,
            !existingSessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let controllerError = error as? NativeAgentRuntimeControllerError
        else {
            return false
        }
        switch controllerError {
        // Any controller startup/handshake failure while attempting to resume an
        // existing Claude session is safer to recover by starting fresh and
        // injecting a handoff than by hard-failing the run. Fresh starts do not
        // take this path because they have no existing session ID.
        case .processNotRunning,
             .inputWriteFailed,
             .initializationFailed,
             .invalidControlResponse,
             .controlRequestTimedOut:
            return true
        case .liveModelSwitchRequiresRestart, .configurationNotCurrent, .cancelledBeforeWrite, .cooperativeSteeringUnsupported:
            // Configuration/pre-write refusals are not evidence of a missing conversation.
            return false
        }
    }

    package static func effectiveClaudeModel(
        selectedModelRaw: String,
        defaultModelRaw: String = "default"
    ) -> String? {
        let selectedRaw = selectedModelRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selectedRaw.isEmpty, selectedRaw != defaultModelRaw else {
            return nil
        }
        return selectedRaw
    }

    package static func validatedMCPPinnedEffort(
        pinnedEffortRaw: String?,
        isMCPOriginated: Bool,
        supportedEfforts: [ClaudeCodeEffortLevel]
    ) -> ClaudeCodeEffortLevel? {
        guard isMCPOriginated,
              let pinnedEffortRaw,
              let pinned = ClaudeCodeEffortLevel.parse(pinnedEffortRaw),
              supportedEfforts.contains(pinned)
        else { return nil }
        return pinned
    }

    package static func resolvedMCPPinnedEffort(
        pinnedEffortRaw: String?,
        explicitModelEffortRaw: String?,
        isMCPOriginated: Bool,
        supportedEfforts: [ClaudeCodeEffortLevel],
        stored: ClaudeCodeEffortLevel
    ) -> ClaudeCodeEffortLevel {
        validatedMCPPinnedEffort(
            pinnedEffortRaw: pinnedEffortRaw,
            isMCPOriginated: isMCPOriginated,
            supportedEfforts: supportedEfforts
        ) ?? validatedMCPPinnedEffort(
            pinnedEffortRaw: explicitModelEffortRaw,
            isMCPOriginated: true,
            supportedEfforts: supportedEfforts
        ) ?? stored
    }
}
