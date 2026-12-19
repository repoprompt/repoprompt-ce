import Foundation
import RepoPromptCodexProvider
import RepoPromptDomainRuntime

package struct AgentCodexHookReviewHook: Hashable {
    package let key: String
    package let eventName: String
    package let sourcePath: String
    package let currentHash: String
    package let enabled: Bool
    package let trustStatus: CodexHookTrustStatus
    package let commandOrHandler: String?

    package init(metadata: CodexHookMetadata) {
        key = metadata.key
        eventName = metadata.eventName
        sourcePath = metadata.sourcePath
        currentHash = metadata.currentHash
        enabled = metadata.enabled
        trustStatus = metadata.trustStatus
        commandOrHandler = metadata.commandOrHandler
    }

    package var trustCandidate: CodexHookTrustCandidate {
        CodexHookTrustCandidate(key: key, currentHash: currentHash)
    }
}

package struct AgentCodexHookReviewRequest: Identifiable, Hashable {
    package enum Phase: String, Hashable {
        case reviewRequired
        case discovering
        case submitting
        case discoveryFailed
        case writeFailed
        case verificationFailed

        package var allowsTrustDecision: Bool {
            self == .reviewRequired || self == .writeFailed || self == .verificationFailed
        }

        package var allowsContinueWithoutHooks: Bool {
            allowsTrustDecision || self == .discoveryFailed
        }

        package var allowsDiscoveryRetry: Bool {
            self == .discoveryFailed
        }

        package var isResolving: Bool {
            self == .discovering || self == .submitting
        }
    }

    package let id: UUID
    package let executionCWD: String
    package let hooks: [AgentCodexHookReviewHook]
    package let warnings: [String]
    package var phase: Phase
    package var errorMessage: String?
    package let detectedAt: Date
    package let gateGeneration: UInt64

    package init(
        tabID: UUID,
        runAttemptID: UUID?,
        runID: UUID?,
        executionCWD: String,
        hooks: [AgentCodexHookReviewHook],
        warnings: [String] = [],
        phase: Phase,
        errorMessage: String? = nil,
        detectedAt: Date = Date(),
        gateGeneration: UInt64
    ) {
        let trimmedCWD = executionCWD.trimmingCharacters(in: .whitespacesAndNewlines)
        let standardizedCWD = trimmedCWD.hasPrefix("/")
            ? URL(fileURLWithPath: trimmedCWD).standardizedFileURL.path
            : "<execution-cwd-unavailable>"
        let sortedHooks = hooks.sorted { lhs, rhs in
            let lhsKey = CodexHookUTF8Identity(lhs.key)
            let rhsKey = CodexHookUTF8Identity(rhs.key)
            if lhsKey == rhsKey {
                return CodexHookUTF8Identity(lhs.currentHash).lexicographicallyPrecedes(
                    CodexHookUTF8Identity(rhs.currentHash)
                )
            }
            return lhsKey.lexicographicallyPrecedes(rhsKey)
        }
        let attemptSeed = runAttemptID?.uuidString
            ?? runID?.uuidString
            ?? "gate-generation-\(gateGeneration)"
        var identityComponents = [
            Self.lengthPrefixed("codex-hook-review"),
            Self.lengthPrefixed(tabID.uuidString),
            Self.lengthPrefixed(attemptSeed),
            Self.lengthPrefixed(standardizedCWD)
        ]
        if sortedHooks.isEmpty {
            identityComponents.append(Self.lengthPrefixed("discovery-failure"))
        } else {
            for hook in sortedHooks {
                identityComponents.append(Self.lengthPrefixed(hook.key))
                identityComponents.append(Self.lengthPrefixed(hook.currentHash))
            }
        }

        id = StableUserInteractionIdentity.uuid(from: identityComponents.joined(separator: "|"))
        self.executionCWD = standardizedCWD
        self.hooks = sortedHooks
        self.warnings = warnings
        self.phase = phase
        self.errorMessage = errorMessage
        self.detectedAt = detectedAt
        self.gateGeneration = gateGeneration
    }

    package var trustCandidates: [CodexHookTrustCandidate] {
        hooks.map(\.trustCandidate)
    }

    private static func lengthPrefixed(_ value: String) -> String {
        "\(value.utf8.count):\(value)"
    }
}

package enum AgentCodexHookReviewDecision: Equatable {
    case approveSelected(hookKeys: [String])
    case approveAll
    case continueWithoutHooks
    case retryDiscovery
}

package struct AgentCodexHookGateAudit: Equatable {
    package enum Status: String, Equatable {
        case approvedAll
        case approvedSelected
        case continuedWithoutHooks
        case resolvedExternally
    }

    package let status: Status
    package let approvedCount: Int
    package let skippedCount: Int?
    package let resolvedAt: Date
    package let interactionID: UUID

    package init(
        status: Status,
        approvedCount: Int,
        skippedCount: Int?,
        resolvedAt: Date,
        interactionID: UUID
    ) {
        self.status = status
        self.approvedCount = approvedCount
        self.skippedCount = skippedCount
        self.resolvedAt = resolvedAt
        self.interactionID = interactionID
    }
}

package enum AgentCodexHookReviewResolutionError: Error, LocalizedError, Equatable {
    case noPendingReview
    case staleRequest(currentID: UUID)
    case busy
    case invalidDecision
    case invalidSelection
    case staleController
    case staleWriter
    case superseded(trustWriteAttempted: Bool)
    case strictModeRequiresApproval

    package var errorDescription: String? {
        switch self {
        case .noPendingReview:
            "No Codex project-hook review is pending."
        case .staleRequest:
            "The Codex project-hook inventory changed. Review the current interaction and retry."
        case .busy:
            "A Codex project-hook operation is already in progress."
        case .invalidDecision:
            "That decision is not available for the current Codex project-hook review phase."
        case .invalidSelection:
            "Approve Selected requires one or more unique hook keys from the current review."
        case .staleController:
            "The Codex controller binding changed. Start the turn again to review the current project hooks."
        case .staleWriter:
            "The session writer changed. No hook decision was admitted; fetch the current interaction."
        case let .superseded(trustWriteAttempted):
            trustWriteAttempted
                ? "The hook decision was superseded after trust submission. Trust may have been written; inspect the current inventory before retrying."
                : "The hook review was superseded. No result was published to a successor session."
        case .strictModeRequiresApproval:
            "Codex hook approval strict mode requires approving every project hook in the current review before continuing."
        }
    }
}
