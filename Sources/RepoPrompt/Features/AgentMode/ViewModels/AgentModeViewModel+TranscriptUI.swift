import Foundation
import RepoPromptAgentRuntime

@MainActor
extension AgentModeViewModel {
    func selectedRestorationSettlement() -> AgentSelectedRestorationSettlement {
        AgentTranscriptPanePresentation.restorationSettlement(transcriptPaneInput(tabID: currentTabID, session: activeSession))
    }

    func transcriptPaneInput(tabID: UUID?, session: TabSession?) -> AgentTranscriptPanePresentation.Input {
        let paneOwner = transcriptPaneTargetOwner()
        // Only the resolved installed owner authorizes session evidence (scope, content, run, record);
        // awaiting-owner, settled-unowned and no-workspace targets carry none (§4.5).
        let authorizedOwner: SessionIndexOwner? = if case let .owner(owner) = paneOwner {
            owner
        } else {
            nil
        }
        let scope = authorizedOwner.flatMap { owner in
            session.flatMap(transcriptPresentationScope(for:)).flatMap { $0.owner == owner ? $0 : nil }
        }
        let targetWorkspaceID: UUID? = switch paneOwner {
        case let .owner(owner): owner.workspaceID
        case let .activationFailed(owner): owner.workspaceID
        case let .awaitingOwner(workspaceID): workspaceID
        case .noWorkspace: nil
        case let .settledUnowned(workspaceID, _): workspaceID
        }
        let discovery = agentSessionLinkDiscoveryState
        let isDiscoveryPending = targetWorkspaceID != nil
            && !discovery.isComplete
            && discovery.epoch.workspaceID == targetWorkspaceID
        let presentation = scopedActiveTranscriptPresentation(for: tabID)
        let content = scope.flatMap { _ -> AgentTranscriptPaneContentFacts? in
            guard presentation.tabID == tabID, let contentScope = activeTranscriptPresentationScope else { return nil }
            return AgentTranscriptPaneContentFacts(
                scope: contentScope,
                hasUsableContent: !presentation.visibleRows.isEmpty || !presentation.workingRows.isEmpty,
                hasArchivedHistory: !(session?.archivedTranscriptSnapshot.blocks.isEmpty ?? true)
            )
        }
        let runtimeUnavailable: AgentTranscriptPanePresentation.UnavailableReason? = if scope?.binding != nil, let session {
            switch session.qualifiedRestorationReadiness {
            case .interrupted: .interrupted
            case .terminal(_, .missingPayload): .missing
            case .terminal: .loadFailed
            default: nil
            }
        } else {
            nil
        }
        return AgentTranscriptPanePresentation.Input(
            target: AgentTranscriptPaneTarget(
                owner: paneOwner,
                tabID: tabID,
                sessionActivationGeneration: sessionActivationGeneration,
                scope: scope
            ),
            content: content,
            localConversation: scope.flatMap { scope in
                guard let session, let origin = session.localConversationOrigin else { return nil }
                return .init(
                    scope: scope,
                    origin: origin,
                    isSendingFirstMessage: !session.hasSentFirstMessage && session.isComposerStartPending
                )
            },
            liveRunScope: session.flatMap { $0.runState.isActive || $0.hasBindingBlockingInteraction ? scope : nil },
            isDiscoveryPending: isDiscoveryPending,
            record: scope.flatMap { transcriptRestoration.record(for: $0.tabID) },
            runtimeUnavailable: runtimeUnavailable
        )
    }

    func makeTranscriptUISnapshot() -> AgentTranscriptUISnapshot {
        let tabID = currentTabID
        let session = activeSession
        let paneInput = transcriptPaneInput(tabID: tabID, session: session)
        let scopedPresentation = scopedActiveTranscriptPresentation(for: tabID)
        // Existing rows/history survive a rejected operation, not a content-identity replacement.
        let canPresentExistingTranscript = paneInput.content?.canPresentExistingTranscript(for: paneInput.target) == true
        let contentScopeMismatches = activeTranscriptContentScopeMismatches(paneInput.target)
        let presentation = contentScopeMismatches && !canPresentExistingTranscript
            ? AgentTranscriptPresentationSnapshot(revision: scopedPresentation.revision)
            : scopedPresentation
        return AgentTranscriptUISnapshot(
            currentTabID: tabID,
            presentation: presentation,
            renderEntries: nil,
            isHydrated: isActiveTranscriptPresentationHydrated(for: tabID),
            presentationRevision: activeTranscriptPresentationRevision(for: tabID),
            followBindingState: activeTranscriptFollowBindingState,
            activeSessionLoadInProgressTabID: activeSessionLoadInProgressTabID,
            activeBashLiveExecutionByItemID: activeBashLiveExecutionByItemID,
            runtimeFooterByItemID: agentMessageRuntimeFooters(for: tabID),
            fallbackFollowArmingState: session?.transcriptAutoFollowArmingState ?? .armed,
            archivedBlocks: canPresentExistingTranscript ? session?.archivedTranscriptSnapshot.blocks ?? [] : [],
            panePresentation: AgentTranscriptPanePresentation.resolve(paneInput),
            paneTarget: paneInput.target
        )
    }
}
