import Foundation
import RepoPromptAgentRuntime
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

/// Request-local scope proof for a bound `ask_oracle` turn's captured worktree roots.
/// Keeps store token revocation, installed session ownership, Git identity, and physical
/// root identity distinct from task cancellation.
struct OracleBoundWorktreeScopeProof {
    private final class WeakStoreBox: @unchecked Sendable {
        weak var store: WorkspaceFileContextStore?
        init(_ store: WorkspaceFileContextStore) {
            self.store = store
        }
    }

    let sessionID: UUID
    let bindings: [AgentSessionWorktreeBinding]
    let authorizations: [WorkspaceSessionRootAuthorization]
    let lifetime: WorkspaceSessionRootLifetimeSnapshot
    let physicalRootCaptures: [OracleImagePhysicalRootCapture]
    private let storeBox: WeakStoreBox

    var isGenerationCurrent: Bool {
        lifetime.isGenerationCurrent()
    }

    static func capture(
        lookup: WorkspaceLookupContext,
        expectedSessionID: UUID?,
        expectedBindings: [AgentSessionWorktreeBinding]?,
        store: WorkspaceFileContextStore
    ) async throws -> OracleBoundWorktreeScopeProof? {
        guard let projection = lookup.bindingProjection else {
            if let expectedBindings, !expectedBindings.isEmpty {
                throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
            }
            return nil
        }
        guard !projection.isEmpty,
              projection.isFullyMaterialized,
              expectedSessionID.map({ $0 == projection.sessionID }) ?? true
        else {
            throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
        }
        let boundRoots = projection.boundRootsForMetadata
        guard !boundRoots.isEmpty else {
            throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
        }
        let bindings = boundRoots.map(\.binding)
        if let expectedBindings {
            guard AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(expectedBindings)
                == AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(bindings)
            else {
                throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
            }
        }
        var authorizations: [WorkspaceSessionRootAuthorization] = []
        authorizations.reserveCapacity(boundRoots.count)
        for boundRoot in boundRoots {
            guard let authorization = boundRoot.sessionRootAuthorization,
                  authorization.sessionID == projection.sessionID,
                  authorization.root == boundRoot.physicalRoot
            else {
                throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
            }
            authorizations.append(authorization)
        }
        guard let lifetime = await store.sessionBoundRootScopeValidationSnapshot(
            lookup.rootScope,
            expectedPhysicalRoots: projection.physicalRootRefs
        ) else {
            throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
        }
        guard await store.validateSessionRootAuthorizations(
            authorizations,
            requireOpenWatcherIngress: true
        ) == nil else {
            throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
        }
        let physicalPaths = projection.physicalRootRefs.map(\.standardizedFullPath)
        let captures = try await Task.detached(priority: .userInitiated) {
            do {
                try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(bindings)
            } catch {
                throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
            }
            var captured: [OracleImagePhysicalRootCapture] = []
            captured.reserveCapacity(physicalPaths.count)
            for (index, path) in physicalPaths.enumerated() {
                do {
                    try captured.append(OracleImagePhysicalRootCapture.capture(
                        physicalRootPath: path,
                        index: index
                    ))
                } catch {
                    throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
                }
            }
            return captured
        }.value
        guard lifetime.isGenerationCurrent() else {
            throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
        }
        return OracleBoundWorktreeScopeProof(
            sessionID: projection.sessionID,
            bindings: bindings,
            authorizations: authorizations,
            lifetime: lifetime,
            physicalRootCaptures: captures,
            storeBox: WeakStoreBox(store)
        )
    }

    func isScopeCurrent(requireOpenWatcherIngress: Bool = false) async -> Bool {
        guard lifetime.isGenerationCurrent(),
              let store = storeBox.store
        else { return false }
        guard await store.validateSessionRootAuthorizations(
            authorizations,
            requireOpenWatcherIngress: requireOpenWatcherIngress
        ) == nil else {
            return false
        }
        let bindings = bindings
        let expectedCaptures = physicalRootCaptures
        let physicalAndGitValid = await Task.detached(priority: .userInitiated) {
            do {
                try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(bindings)
            } catch {
                return false
            }
            for (index, expected) in expectedCaptures.enumerated() {
                guard let current = try? OracleImagePhysicalRootCapture.capture(
                    physicalRootPath: expected.physicalRootPath,
                    index: index
                ),
                    current.resolvedPhysicalRootPath == expected.resolvedPhysicalRootPath,
                    current.rootIdentity.device == expected.rootIdentity.device,
                    current.rootIdentity.inode == expected.rootIdentity.inode,
                    current.rootIdentity.generation == expected.rootIdentity.generation
                else {
                    return false
                }
            }
            return true
        }.value
        guard physicalAndGitValid else { return false }
        return lifetime.isGenerationCurrent()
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
    /// Separate from task cancellation so cancelled lanes can still check whether partials are safe.
    var worktreeScopeIsCurrent: (@MainActor @Sendable () async -> Bool)?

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
