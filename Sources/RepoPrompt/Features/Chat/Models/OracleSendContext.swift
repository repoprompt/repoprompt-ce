import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptWorkspaceContext

enum OracleSendOrigin: String {
    case askOracle
    case oracleSend
    case compatibility
}

enum OracleSendActivationPolicy: Equatable {
    case foregroundWhenActive
    case background
}

enum OracleSendPackagingProvenance: Equatable {
    case direct
    case delegated(delegationID: UUID)
}

/// Immutable prompt-packaging inputs. These may be source-owned by a launching tab while
/// `OracleSendTabContext` remains owned by the exact child conversation/session/run.
struct OracleSendPackagingContext {
    let sourceTabID: UUID
    let sourceWorkspaceID: UUID?
    let sourceSelectionRevision: UInt64
    let sourceAgentSessionID: UUID?
    let sourceAgentRunID: UUID?
    let promptText: String
    let selection: StoredSelection
    let lookupContext: WorkspaceLookupContext?
    let reviewGitContext: FrozenPromptGitReviewContext
    let prebuiltAIMessage: AIMessage?
    let provenance: OracleSendPackagingProvenance

    init(
        sourceTabID: UUID,
        sourceWorkspaceID: UUID?,
        sourceSelectionRevision: UInt64,
        sourceAgentSessionID: UUID?,
        sourceAgentRunID: UUID?,
        promptText: String,
        selection: StoredSelection,
        lookupContext: WorkspaceLookupContext?,
        reviewGitContext: FrozenPromptGitReviewContext,
        prebuiltAIMessage: AIMessage? = nil,
        provenance: OracleSendPackagingProvenance
    ) {
        self.sourceTabID = sourceTabID
        self.sourceWorkspaceID = sourceWorkspaceID
        self.sourceSelectionRevision = sourceSelectionRevision
        self.sourceAgentSessionID = sourceAgentSessionID
        self.sourceAgentRunID = sourceAgentRunID
        self.promptText = promptText
        self.selection = selection
        self.lookupContext = lookupContext
        self.reviewGitContext = reviewGitContext
        self.prebuiltAIMessage = prebuiltAIMessage
        self.provenance = provenance
    }

    init(delegated context: DelegatedAgentRunOracleReviewContext) throws {
        if let reason = context.unavailableReason {
            throw reason
        }
        guard let source = context.capturedSource else {
            throw AgentRunOracleReviewUnavailableReason.sourceCaptureFailed(
                "The immutable launch snapshot is unavailable."
            )
        }
        let artifactDelegation = SelectedGitArtifactDelegation(
            delegationID: source.delegationID,
            sourceWorkspaceID: source.workspaceID,
            sourceTabID: source.sourceTabID,
            sourceAgentSessionID: source.sourceAgentSessionID,
            sourceAgentRunID: source.sourceAgentRunID,
            targetWorkspaceID: context.target.workspaceID,
            targetTabID: context.target.tabID,
            targetAgentSessionID: context.target.agentSessionID,
            targetAgentRunID: context.targetRunID,
            exactSelectedArtifactPaths: Set(source.exactSelectedIdentities),
            targetBoundCheckouts: context.target.boundCheckouts
        )
        let delegatedReviewContext = FrozenPromptGitReviewContext(
            artifactCapability: source.reviewGitContext.artifactCapability?.delegated(artifactDelegation),
            artifactDelegationConsumer: SelectedGitArtifactDelegationConsumer(
                workspaceID: context.target.workspaceID,
                tabID: context.target.tabID,
                agentSessionID: context.target.agentSessionID,
                agentRunID: context.targetRunID,
                boundCheckouts: context.target.boundCheckouts
            ),
            completeDiffRootPath: source.reviewGitContext.completeDiffRootPath,
            compareIntent: source.reviewGitContext.compareIntent,
            displayContext: source.reviewGitContext.displayContext
        )
        self.init(
            sourceTabID: source.sourceTabID,
            sourceWorkspaceID: source.workspaceID,
            sourceSelectionRevision: source.sourceSelectionRevision,
            sourceAgentSessionID: source.sourceAgentSessionID,
            sourceAgentRunID: source.sourceAgentRunID,
            promptText: source.promptText,
            selection: source.selection,
            lookupContext: source.lookupContext,
            reviewGitContext: delegatedReviewContext,
            provenance: .delegated(delegationID: source.delegationID)
        )
    }
}

struct OracleSendTabContext {
    /// Conversation ownership. Never substitute packaging source identity here.
    let tabID: UUID
    let workspaceID: UUID?
    let origin: OracleSendOrigin
    let agentModeSessionID: UUID?
    let agentModeRunID: UUID?
    var activationPolicy: OracleSendActivationPolicy
    let packaging: OracleSendPackagingContext
    let attachments: [OracleAttachment]
    var historyTicket: OracleHistoryAdmission.Ticket?
    var toolSettlement: OracleToolSettlementCallbacks?

    init(
        tabID: UUID,
        workspaceID: UUID? = nil,
        origin: OracleSendOrigin = .compatibility,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil,
        activationPolicy: OracleSendActivationPolicy = .foregroundWhenActive,
        packaging: OracleSendPackagingContext,
        attachments: [OracleAttachment] = []
    ) {
        self.tabID = tabID
        self.workspaceID = workspaceID
        self.origin = origin
        self.agentModeSessionID = agentModeSessionID
        self.agentModeRunID = agentModeRunID
        self.activationPolicy = activationPolicy
        self.packaging = packaging
        self.attachments = attachments
    }
}
