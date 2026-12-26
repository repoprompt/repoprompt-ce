import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

//
//  AgentInputBar.swift
//  RepoPrompt
//
//  Input bar for Agent Mode with shared send/cancel controls.
//  Uses ComposerChrome for the floating bubble container.
//

import AppKit
import Combine
import RepoPromptInstrumentation
import SwiftUI
import UniformTypeIdentifiers

struct AgentComposerView: View, Equatable {
    @Environment(\.agentModePerfRecorder) var perfRecorder
    let props: AgentComposerProps
    let placeholderText: String
    let actions: AgentComposerActions
    let promptManager: PromptViewModel?
    let workspaceSearchService: WorkspaceSearchService?
    let selectionCoordinator: WorkspaceSelectionCoordinator?
    let windowID: Int
    let currentTabID: UUID?
    var repromptViewModel: AgentModeViewModel?
    var subject = AgentComposerSubject.currentTab
    let repromptStore: AgentRepromptUIStore
    let pendingSubmissionStore: AgentComposerUIStore

    @Binding var resetTextFieldTrigger: Bool
    @Binding var composerBottomInset: CGFloat
    @Binding var transcriptBottomClearance: CGFloat
    @Binding var bubbleTopOverflow: CGFloat

    @FocusState var isFocused: Bool

    init(
        props: AgentComposerProps,
        placeholderText: String,
        actions: AgentComposerActions,
        promptManager: PromptViewModel?,
        workspaceSearchService: WorkspaceSearchService?,
        selectionCoordinator: WorkspaceSelectionCoordinator?,
        windowID: Int,
        currentTabID: UUID?,
        repromptViewModel: AgentModeViewModel? = nil,
        subject: AgentComposerSubject = .currentTab,
        repromptStore: AgentRepromptUIStore,
        pendingSubmissionStore: AgentComposerUIStore,
        resetTextFieldTrigger: Binding<Bool>,
        composerBottomInset: Binding<CGFloat>,
        transcriptBottomClearance: Binding<CGFloat>,
        bubbleTopOverflow: Binding<CGFloat>,
        isFocused: FocusState<Bool>
    ) {
        self.props = props
        self.placeholderText = placeholderText
        self.actions = actions
        self.promptManager = promptManager
        self.workspaceSearchService = workspaceSearchService
        self.selectionCoordinator = selectionCoordinator
        self.windowID = windowID
        self.currentTabID = currentTabID
        self.repromptViewModel = repromptViewModel
        self.subject = subject
        self.repromptStore = repromptStore
        self.pendingSubmissionStore = pendingSubmissionStore
        _resetTextFieldTrigger = resetTextFieldTrigger
        _composerBottomInset = composerBottomInset
        _transcriptBottomClearance = transcriptBottomClearance
        _bubbleTopOverflow = bubbleTopOverflow
        _isFocused = isFocused
    }

    /// A session taking focus goes to its pending question if it has one, otherwise the composer,
    /// including when an approval is pending. Only a user-started switch may end typing in
    /// another field.
    func routeActivationFocus(tabID: UUID?, overridesLiveText: Bool) {
        lastActivationRoutedTabID = tabID
        pendingInteractionHandoffTask?.cancel()
        guard let tabID else { return }
        let overridable = overridesLiveText ? nativeComposerEditor.currentTextEntry : nil
        guard subject.isCurrent, let repromptViewModel else {
            composerFocusActivationRequest = .init(overridableTextEntry: overridable)
            return
        }
        repromptViewModel.ui.runInteraction.clearPendingCardFocus()
        let requested = requestPendingQuestionFocus(in: repromptViewModel, tabID: tabID, excepting: overridable)
        composerFocusActivationRequest = requested ? nil : .init(overridableTextEntry: overridable)
    }

    /// Bind focus to the live question. SwiftUI may not have observed a replacement yet,
    /// and a user can start typing between the request and the card's layout pass.
    private func requestPendingQuestionFocus(
        in model: AgentModeViewModel, tabID: UUID, excepting overridable: ObjectIdentifier? = nil
    ) -> Bool {
        guard let key = model.pendingQuestionFocusKey(tabID: tabID) else { return false }
        model.ui.runInteraction.requestPendingCardFocus(tabID: tabID) { [weak model, editor = nativeComposerEditor] in
            model?.pendingQuestionFocusKey(tabID: tabID) == key
                && !editor.isTextEntryActive(includingEditor: true, excepting: overridable)
        }
        return true
    }

    /// Answering a card hands focus on: to the next pending card, or back to the composer. Both
    /// are polite, so resolving a card never pulls focus from something else the user moved to.
    func handlePendingInteractionChange(_ focusState: AgentRunInteractionUIStore.PendingInteractionFocusState) {
        let previous = lastPendingInteractions
        let keys = focusState.keys
        lastPendingInteractions = (focusState.tabID, keys)
        guard previous.tabID == focusState.tabID, let tabID = focusState.tabID, tabID == currentTabID,
              let repromptViewModel, let previousTop = previous.keys.first, previousTop != keys.first else { return }
        // A focus request for a card that has since changed must not fire later on another card.
        repromptViewModel.ui.runInteraction.clearPendingCardFocus()
        pendingInteractionHandoffTask?.cancel()
        let handoff = AgentPendingInteractionFocusHandoff.evaluate(previousKeys: previous.keys, keys: keys)
        guard handoff != .none else { return }
        let generation = repromptViewModel.ui.runInteraction.pendingCardFocusGeneration
        let editor = nativeComposerEditor
        pendingInteractionHandoffTask = Task { @MainActor [weak repromptViewModel] in
            // The answered card's own field may still be attached; a field the user moved to
            // instead is a different entry and is left alone below.
            await editor.waitForOtherTextEntryToDepart()
            guard !Task.isCancelled, let repromptViewModel,
                  repromptViewModel.currentTabID == tabID,
                  repromptViewModel.ui.runInteraction.pendingCardFocusGeneration == generation,
                  repromptViewModel.makeRunInteractionUISnapshot().pendingInteractionFocusKeys.first == keys.first else { return }
            switch handoff {
            case .none:
                break
            case .returnToComposer:
                composerFocusRestoreRequest = UUID()
            case .focusNextCard:
                _ = requestPendingQuestionFocus(in: repromptViewModel, tabID: tabID)
            }
        }
    }

    func flushDraftOnDeparture(tabID: UUID) {
        guard repromptStore.shouldFlushDraftOnDeparture(
            tabID: tabID, acknowledged: acknowledgedRepromptPublicationsByTab[tabID]
        ) else { return }
        actions.storeDraft(tabID, localInputText, acknowledgedDraftRestorationSequenceByTab[tabID] ?? 0)
    }

    @State var localInputText: String = ""
    @State var draftSubmissionPending = false
    @State var draftSubmittedText: String?
    @State var draftSubmittedRevision: UInt64 = 0
    @State var nativeComposerEditor = TextFieldNativeEditor()
    @State var externalTextUpdateTick: Int = 0
    @State var submissionLatch = AgentComposerSubmissionLatch()
    @State var acknowledgedDraftRestorationSequenceByTab: [UUID: UInt64] = [:]
    @State var acknowledgedRepromptPublicationsByTab: [UUID: AgentRepromptUIStore.PublicationIdentity] = [:]
    @State var repromptStripHeight: CGFloat = 0
    @State private var queuedStripHeight: CGFloat = 0
    @State var composerFocusRestoreRequest: UUID?
    @State var composerFocusActivationRequest: TextFieldFocusActivationRequest?
    @State var lastActivationRoutedTabID: UUID?
    @State var pendingInteractionHandoffTask: Task<Void, Never>?
    @State var lastPendingInteractions: (tabID: UUID?, keys: [String]) = (nil, [])
    @State var editorTextFieldHeight: CGFloat = ResizableTextField.height(forPresetIndex: 0, preset: .normal)
    @State var isInputEmpty: Bool = true
    @State var chromeOcclusion: CGFloat = 0
    @State var isSyncingDraftFromSession: Bool = false
    @State var showCodexToolsPopover: Bool = false
    @State var showPermissionPopover: Bool = false
    @State var showClaudeToolsPopover: Bool = false
    @State var steeringUnsupportedMessage: String? = nil
    @State var steeringUnsupportedDismissTask: Task<Void, Never>?
    @State var presentedAttachmentNotice: (tabID: UUID, revision: UInt64)?
    @State var modelMenuSnapshotByAgent: [AgentProviderKind: [AgentModelOption]]? = nil
    @State var modelMenuSnapshotReleaseTask: Task<Void, Never>? = nil

    @Environment(\.repoPromptFontScalePreset) var fontPreset
    let globalSettings = GlobalSettingsStore.shared
    @Environment(\.agentAttachmentDropController) var attachmentDropController
    @Environment(\.agentAttachmentDropHandler) var attachmentDropHandler

    let attachmentIntake = AgentAttachmentIntake()
    static let staleSubmitTargetMessage = "This composer changed before the message could be sent. Please try again."

    static func hasEquivalentRenderIdentity(
        lhsProps: AgentComposerProps,
        lhsPlaceholderText: String,
        lhsCurrentTabID: UUID?,
        rhsProps: AgentComposerProps,
        rhsPlaceholderText: String,
        rhsCurrentTabID: UUID?
    ) -> Bool {
        lhsProps == rhsProps &&
            lhsPlaceholderText == rhsPlaceholderText &&
            lhsCurrentTabID == rhsCurrentTabID
    }

    static func hasEquivalentActionIdentity(_ lhs: AgentComposerActions, _ rhs: AgentComposerActions) -> Bool {
        lhs.presentationIdentity == rhs.presentationIdentity && lhs.sendTitle == rhs.sendTitle
            && (lhs.submitDraft == nil) == (rhs.submitDraft == nil)
    }

    static func == (lhs: AgentComposerView, rhs: AgentComposerView) -> Bool {
        lhs.subject == rhs.subject
            && hasEquivalentActionIdentity(lhs.actions, rhs.actions)
            && hasEquivalentRenderIdentity(
                lhsProps: lhs.props,
                lhsPlaceholderText: lhs.placeholderText,
                lhsCurrentTabID: lhs.currentTabID,
                rhsProps: rhs.props,
                rhsPlaceholderText: rhs.placeholderText,
                rhsCurrentTabID: rhs.currentTabID
            )
    }

    var hasPendingFileAttachments: Bool {
        props.attachments.hasAttachments
    }

    var hasPendingTaggedFileAttachments: Bool {
        props.attachments.hasTaggedFiles
    }

    var hasPendingAttachments: Bool {
        hasPendingFileAttachments || hasPendingTaggedFileAttachments
    }

    var isCodexRunActive: Bool {
        props.isCodexRunActive
    }

    var canUseLinkedAgentSession: Bool {
        props.canUseLinkedAgentSession
    }

    var canAttachFiles: Bool {
        currentTabID.map(canMutateAttachments) == true && AgentModeViewModel.providerSupportsImageAttachments(props.selectedAgent)
    }

    var renderedSubmitTarget: AgentComposerSubmitTarget? {
        guard let target = props.submitTarget,
              target.tabID == props.currentTabID,
              target.tabID == currentTabID
        else { return nil }
        if let viewModel = repromptViewModel {
            guard subject.isCurrent ? viewModel.currentTabID == target.tabID : subject == .tab(target.tabID), let session = viewModel.sessions[target.tabID],
                  viewModel.makeComposerSubmitTarget(tabID: target.tabID, session: session) == target else { return nil }
        }
        return target
    }

    var repromptPresentation: AgentRepromptUIStore.Presentation? {
        subject.isCurrent ? currentTabID.flatMap { repromptStore.presentations[$0] } : nil
    }

    /// A rewrite that finished in a session not on screen waits here until its composer is back,
    /// has loaded that text and can dispatch it.
    var repromptAutoSendReadyID: UUID? {
        subject.isCurrent ? repromptStore.autoSendReadyID(tabID: currentTabID, visibleDraft: localInputText, canSubmit: canSubmitToRenderedTarget) : nil
    }

    var repromptUndoRecovery: AgentRepromptUIStore.Recovery? {
        guard repromptPresentation == nil, let tabID = currentTabID,
              let recovery = repromptStore.recoveries[tabID], recovery.reason == "Original restored",
              localInputText == recovery.originalDraft else { return nil }
        return recovery
    }

    var repromptEditTransaction: TextFieldExternalEditTransaction? {
        if let presentation = repromptPresentation {
            return .init(id: presentation.id, isComplete: presentation.phase == .completed)
        }
        return repromptUndoRecovery.map { .init(id: $0.id, isComplete: true) }
    }

    var isSubmissionPending: Bool {
        if draftSubmissionPending { return true }
        if let viewModel = repromptViewModel, let tabID = currentTabID {
            // Cancel releases admission immediately, even if the old backend call is settling.
            return pendingSubmissionStore.hasPendingSubmission(tabID: tabID)
                || viewModel.sessions[tabID]?.activeComposerSubmitAttempt != nil
        }
        return submissionLatch.isLatched(for: currentTabID)
            || pendingSubmissionStore.hasPendingSubmission(tabID: currentTabID)
    }

    func retireUnownedSubmissionLatch() {
        guard let viewModel = repromptViewModel, let tabID = currentTabID,
              !isSubmissionPending, let attempt = submissionLatch.activeAttemptsByTabID[tabID],
              viewModel.sessions[tabID]?.activeComposerSubmitAttempt?.id != attempt.id else { return }
        submissionLatch.cancel(attempt)
    }

    var canSubmitToRenderedTarget: Bool {
        props.canSendWithCurrentProvider
            && (actions.submitDraft != nil || renderedSubmitTarget != nil)
            && !isSubmissionPending
    }

    var disabledSendTooltip: String? {
        guard !canSubmitToRenderedTarget else { return nil }
        if !props.canSendWithCurrentProvider {
            return props.unavailableSelectedAgentMessage
                ?? "Connect an agent provider in Settings before sending."
        }
        return props.submitDisabledReason
    }

    var localInputTextBinding: Binding<String> {
        Binding(
            get: { localInputText },
            set: { text in
                guard let tabID = currentTabID,
                      repromptViewModel == nil || subject.ownsEditor(tabID: tabID, ownerCurrentTabID: repromptViewModel?.currentTabID) else { return }
                setLocalInputText(text)
                actions.storeDraft(tabID, text, acknowledgedDraftRestorationSequenceByTab[tabID] ?? 0)
            }
        )
    }

    var isCurrentTabMCPControlled: Bool {
        props.isCurrentTabMCPControlled
    }

    var modelControlsDisabled: Bool {
        props.areModelControlsDisabled
    }

    var modelControlsDisabledTooltip: String {
        if props.isCurrentTabMCPControlled {
            return "Model and effort controls are locked while this session is controlled by an MCP agent."
        }
        if props.selectedAgent == .cursor, props.runState.isActive {
            return "Cursor model, effort, and speed controls are locked while this run is active."
        }
        return "Model controls are temporarily unavailable."
    }

    var permissionBinding: AgentPermissionChromeBinding? {
        props.providerControls?.permission
    }

    var permissionControlsDisabled: Bool {
        permissionBinding?.externallyManagedReason != nil
    }

    var hasSteeringUnsupportedNotice: Bool {
        guard let message = steeringUnsupportedMessage else { return false }
        return !message.isEmpty
    }

    var steeringUnsupportedInfoBoxHeight: CGFloat {
        fontPreset.scaledClamped(48, min: 48, max: 62)
    }

    var steeringUnsupportedInfoBoxReservedHeight: CGFloat {
        guard hasSteeringUnsupportedNotice else { return 0 }
        return steeringUnsupportedInfoBoxHeight + AgentAttachmentStripLayout.composerVerticalSpacingWhenPresent
    }

    private var queuedStripReservedHeight: CGFloat {
        guard !props.queuedMessages.isEmpty, queuedStripHeight > 0 else { return 0 }
        return queuedStripHeight + AgentAttachmentStripLayout.composerVerticalSpacingWhenPresent
    }

    var mainContentHeight: CGFloat {
        editorTextFieldHeight + AgentAttachmentStripLayout.reservedHeight(
            hasAttachments: hasPendingFileAttachments,
            hasTaggedFiles: hasPendingTaggedFileAttachments
        ) + steeringUnsupportedInfoBoxReservedHeight + repromptStripHeight + queuedStripReservedHeight
    }

    var composerChromeVerticalPadding: CGFloat {
        fontPreset.scaledClamped(8, max: 8)
    }

    var composerChromeInnerSpacing: CGFloat {
        fontPreset.scaledClamped(2, max: 2)
    }

    var composerControlStripHeight: CGFloat {
        fontPreset.scaledClamped(40, min: 40, max: 44)
    }

    /// Height of the footer spacing below the composer chrome
    static let footerHeight: CGFloat = 28
    /// Extra transcript clearance needed so the overlaid status pills don't cover
    /// the in-transcript running indicator when we restore/scroll to the bottom.
    /// The pills sit 8pt into the transcript area and are 28pt tall, so we need
    /// 20pt beyond the composer's own occlusion to keep the spinner fully visible.
    static let transcriptBottomExtraPadding: CGFloat = 20

    /// Agent mode uses ComposerChrome's upward counter-shift behavior.
    /// Chrome occlusion includes that half-shift, which can over-push transcript/pills.
    /// Subtract half of total main-content growth so overlays track the composer's
    /// visual top consistently whether growth comes from text or attachments.
    var adjustedOcclusion: CGFloat {
        let baseHeight = ResizableTextField.height(forPresetIndex: 0, preset: fontPreset)
        let growth = max(0, mainContentHeight - baseHeight)
        return max(0, chromeOcclusion - (growth * 0.5)).rounded(.up)
    }

    /// Single transcript-facing bottom clearance contract consumed by AgentModeView.
    /// Keeps the composer growth math local to the input bar while preserving a small
    /// extra cushion above the overlaid status pills.
    var currentTranscriptBottomClearance: CGFloat {
        max(0, adjustedOcclusion + Self.transcriptBottomExtraPadding).rounded(.up)
    }

    func syncTranscriptGeometry() {
        assignGeometryValue(chromeOcclusion, to: $bubbleTopOverflow)
        assignGeometryValue(adjustedOcclusion, to: $composerBottomInset)
        assignGeometryValue(currentTranscriptBottomClearance, to: $transcriptBottomClearance)
    }

    func assignGeometryValue(_ newValue: CGFloat, to binding: Binding<CGFloat>) {
        guard abs(binding.wrappedValue - newValue) >= 0.5 else { return }
        binding.wrappedValue = newValue
    }

    var body: some View {
        #if DEBUG
            let _ = perfRecorder.increment("ui.body.composer")
        #endif
        VStack(spacing: 0) {
            ComposerChrome(
                bottomOcclusion: $chromeOcclusion,
                mainContentHeight: mainContentHeight,
                highlightColor: isCurrentTabMCPControlled ? .orange : nil,
                bubbleVerticalPaddingOverride: composerChromeVerticalPadding,
                bubbleInnerSpacingOverride: composerChromeInnerSpacing,
                controlStripHeightOverride: composerControlStripHeight,
                main: { mainContent },
                strip: { controlStrip }
            )

            // Bottom spacing to keep bar off the very bottom
            Spacer()
                .frame(height: Self.footerHeight)
        }
        .onChange(of: chromeOcclusion) { _, _ in
            // Bubble overlap above the base bar (used to offset transcript and overlays).
            syncTranscriptGeometry()
        }
        .onChange(of: mainContentHeight) { _, _ in
            // Keep in sync when composer growth compensation changes.
            syncTranscriptGeometry()
        }
        .onAppear {
            // Initialize transcript clearance from the current composer geometry.
            syncTranscriptGeometry()
        }
        .onAppear {
            // Restore draft if we have one stored
            if let tabID = currentTabID {
                loadDraftFromSession(for: tabID)
            }
            routeActivationFocus(tabID: currentTabID, overridesLiveText: false)
        }
        .onDisappear {
            // Store draft when leaving
            if let tabID = currentTabID {
                flushDraftOnDeparture(tabID: tabID)
            }
            pendingInteractionHandoffTask?.cancel()
            steeringUnsupportedDismissTask?.cancel()
            steeringUnsupportedDismissTask = nil
            modelMenuSnapshotReleaseTask?.cancel()
            modelMenuSnapshotReleaseTask = nil
            modelMenuSnapshotByAgent = nil
        }
        .onChange(of: currentTabID) { oldTabID, newTabID in
            if let presentedAttachmentNotice, presentedAttachmentNotice.tabID != newTabID {
                if presentedAttachmentNotice.revision == submissionLatch.noticeRevision {
                    steeringUnsupportedDismissTask?.cancel()
                    steeringUnsupportedDismissTask = nil
                    steeringUnsupportedMessage = nil
                }
                self.presentedAttachmentNotice = nil
            }
            composerFocusRestoreRequest = nil
            // Switch drafts when tab changes
            if let oldTabID {
                flushDraftOnDeparture(tabID: oldTabID)
            }
            if let newTabID {
                loadDraftFromSession(for: newTabID)
            }
            if lastActivationRoutedTabID != newTabID {
                routeActivationFocus(tabID: newTabID, overridesLiveText: false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .composerActivationRequested)) { notification in
            guard subject.isCurrent else { return }
            // Delivered synchronously with the tab write, ahead of the tab-change handler above.
            guard notification.userInfo?["windowID"] as? Int == windowID,
                  let tabID = notification.userInfo?["tabID"] as? UUID else { return }
            routeActivationFocus(tabID: tabID, overridesLiveText: true)
        }
        .background {
            if subject.isCurrent, let store = repromptViewModel?.ui.runInteraction {
                AgentComposerPendingInteractionObserver(store: store, onChange: handlePendingInteractionChange)
            }
        }
        .onChange(of: localInputText) { _, newValue in
            isInputEmpty = newValue.isEmpty
            if draftSubmissionPending, newValue == draftSubmittedText,
               submissionLatch.inputRevision == draftSubmittedRevision { return }
            guard let tabID = currentTabID, !isSyncingDraftFromSession else { return }
            actions.storeDraft(tabID, newValue, acknowledgedDraftRestorationSequenceByTab[tabID] ?? 0)
        }
        .onChange(of: props.draftReplacementSequence) { _, replacement in
            guard let tabID = currentTabID, (acknowledgedDraftRestorationSequenceByTab[tabID] ?? 0) < replacement else { return }
            loadDraftFromSession(for: tabID)
        }
        .onChange(of: props.draftText) { _, text in
            guard !subject.isCurrent, let text, text != localInputText, let tabID = currentTabID else { return }
            loadDraftFromSession(for: tabID)
        }
        .onChange(of: repromptStore.composerFocusRestoreRequest) { _, request in
            guard subject.isCurrent, let request, request.tabID == currentTabID,
                  repromptViewModel?.currentTabID == request.tabID else { return }
            composerFocusRestoreRequest = request.id
        }
        .onChange(of: currentTabID.flatMap { repromptStore.draftPublications[$0] }) { _, publication in
            guard let tabID = currentTabID, let publication,
                  repromptStore.draftPublications[tabID] == publication,
                  acknowledgedRepromptPublicationsByTab[tabID] != publication else { return }
            loadDraftFromSession(for: tabID)
        }
        .task(id: repromptAutoSendReadyID) { @MainActor in
            // Submit after the observed request has committed.
            // Automatic mode sends the operation-owned draft, not a possibly older native
            // streaming chunk. Native edits already revoke the operation before mutation.
            await Task.yield()
            guard !Task.isCancelled, let tabID = currentTabID, let request = repromptStore.autoSendRequests[tabID],
                  repromptAutoSendReadyID == request.operationID,
                  let viewModel = repromptViewModel,
                  viewModel.consumeRepromptAutoSend(
                      request, tabID: currentTabID, visibleDraft: localInputText,
                      hasMarkedText: nativeComposerEditor.snapshot(matching: AnyHashable(request.tabID))?.hasMarkedText == true
                  ) else { return }
            submitMessage(rawDraftSnapshot: request.text, restoreFocus: false)
        }
        .onChange(of: props.draftRestorationEvent) { _, event in
            guard let event, event.tabID == currentTabID else { return }
            if !subject.isCurrent || (acknowledgedDraftRestorationSequenceByTab[event.tabID] ?? 0) < props.draftReplacementSequence {
                // The canonical snapshot already includes all rejection fragments and any
                // newer typing. Never replay a throttled window-global event over that truth.
                loadDraftFromSession(for: event.tabID)
                if !event.message.isEmpty { showSteeringUnsupportedNotice(event.message) }
                return
            }
            isSyncingDraftFromSession = true
            let restoredText: String
            switch event.strategy {
            case .replaceIfEmpty:
                let trimmed = localInputText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.isEmpty else {
                    isSyncingDraftFromSession = false
                    return
                }
                restoredText = event.text
            case .prependAlways:
                let existing = localInputText.trimmingCharacters(in: .whitespacesAndNewlines)
                if existing.isEmpty {
                    restoredText = event.text
                } else {
                    restoredText = event.text + "\n" + existing
                }
            case .replaceAlways:
                if let operation = event.operation {
                    restoredText = AgentComposerDraftRestorationReducer.apply(
                        operation,
                        to: localInputText,
                        acknowledgedSequence: acknowledgedDraftRestorationSequenceByTab[event.tabID] ?? 0
                    )
                } else {
                    restoredText = event.text
                }
            }
            let sequence = max(
                acknowledgedDraftRestorationSequenceByTab[event.tabID] ?? 0,
                event.operation?.fragments.last?.sequence ?? 0
            )
            acknowledgedDraftRestorationSequenceByTab[event.tabID] = sequence
            setLocalInputText(restoredText, forceRevision: true, isExternalUpdate: true)
            composerFocusRestoreRequest = UUID()
            actions.storeDraft(event.tabID, restoredText, sequence)
            DispatchQueue.main.async {
                isSyncingDraftFromSession = false
            }
            if !event.message.isEmpty {
                showSteeringUnsupportedNotice(event.message)
            }
        }
        .onChange(of: props.imageAttachmentNotice, initial: true) { _, notice in
            guard let notice, notice.tabID == currentTabID else { return }
            showSteeringUnsupportedNotice(notice.message)
            presentedAttachmentNotice = (notice.tabID, submissionLatch.noticeRevision)
            actions.acknowledgeAttachmentNotice(notice)
        }
    }

    // MARK: - Transient Submit Guidance

    @ViewBuilder
    var steeringUnsupportedInfoBox: some View {
        if let message = steeringUnsupportedMessage, !message.isEmpty {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "info.circle")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                    .padding(.top, 1)
                Text(message)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                    .lineLimit(2)
                    .hoverTooltip(message)
                    .accessibilityLabel(message)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: steeringUnsupportedInfoBoxHeight, alignment: .leading)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.secondary.opacity(0.2), lineWidth: 0.5)
            )
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    // MARK: - Main Content (ResizableTextField)

    var mainContent: some View {
        VStack(alignment: .leading, spacing: AgentAttachmentStripLayout.composerVerticalSpacingWhenPresent) {
            if subject.isCurrent, let repromptViewModel {
                VStack(alignment: .leading, spacing: 6) {
                    AgentRepromptQuestionsView(viewModel: repromptViewModel, store: repromptStore, tabID: currentTabID, onReturnToComposer: { [tabID = currentTabID] in
                        guard repromptViewModel.currentTabID == tabID else { return }
                        repromptStore.requestComposerFocus(tabID: tabID)
                    })
                    AgentRepromptComposerStrip(
                        viewModel: repromptViewModel,
                        store: repromptStore,
                        tabID: currentTabID,
                        onUndo: { undoRepromptDraft(expectedID: $0) },
                        onSendOriginal: { sendRepromptOriginal(expectedID: $0) }
                    )
                }
                .fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { geometry in
                    Color.clear.onAppear { repromptStripHeight = geometry.size.height }
                        .onChange(of: geometry.size.height) { _, height in repromptStripHeight = height }
                })
            }
            if hasSteeringUnsupportedNotice {
                steeringUnsupportedInfoBox
            }

            if !props.queuedMessages.isEmpty {
                AgentQueuedComposerStrip(
                    items: props.queuedMessages,
                    onPromoteNow: promoteQueuedMessage,
                    onCancel: cancelQueuedMessage
                )
                .equatable()
                .fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { geometry in
                    Color.clear
                        .onAppear { queuedStripHeight = geometry.size.height }
                        .onChange(of: geometry.size.height) { _, height in queuedStripHeight = height }
                })
            }

            if hasPendingAttachments {
                AgentAttachmentsStrip(
                    snapshot: props.attachments,
                    allowsRemoval: currentTabID.map(canMutateAttachments) == true,
                    onRemoveAttachment: removeAttachment,
                    onRemoveTaggedFile: removeTaggedFileAttachment
                )
                .equatable()
            }

            ResizableTextField(
                text: localInputTextBinding,
                placeholder: placeholderText,
                onReturn: sendMessage,
                resetTrigger: $resetTextFieldTrigger,
                onAttachmentPaste: handleAttachmentPaste(pasteboard:),
                onAttachmentDrop: attachmentDropHandler,
                onAttachmentDragHoverChange: { [weak attachmentDropController] isActive, pasteboard in
                    if isActive, let pasteboard {
                        attachmentDropController?.textViewDragEntered(pasteboard: pasteboard, currentTabID: currentTabID)
                    } else {
                        attachmentDropController?.setTextViewAttachmentDragActive(false)
                    }
                },
                features: editorFeatures,
                externalUpdateTick: externalTextUpdateTick,
                externalEditTransaction: repromptEditTransaction,
                onUndoExternalEdit: { [id = repromptPresentation?.id, recoveryID = repromptUndoRecovery?.id, tabID = currentTabID] in
                    if let id {
                        undoRepromptDraft(expectedID: id)
                    } else if let tabID, let recoveryID, repromptStore.recoveries[tabID]?.id == recoveryID {
                        _ = repromptViewModel?.restoreRepromptRecovery(tabID: tabID, confirmedReplacement: false)
                    }
                },
                onBeginUserEditing: repromptViewModel == nil ? nil : { [tabID = currentTabID] text, yieldedID in
                    guard let tabID, let viewModel = repromptViewModel,
                          viewModel.currentTabID == tabID, let operation = viewModel.repromptOperation,
                          operation.sourceTabID == tabID, operation.id != yieldedID, operation.beginUserEditing() else { return nil }
                    // The native editor takes ownership even if SwiftUI still owes us a streaming update.
                    acknowledgedRepromptPublicationsByTab[tabID] = repromptStore.draftPublications[tabID]
                    setLocalInputText(text)
                    actions.storeDraft(tabID, text, acknowledgedDraftRestorationSequenceByTab[tabID] ?? 0)
                    return .init(id: operation.id, revision: externalTextUpdateTick)
                },
                onEscape: repromptPresentation == nil ? nil : { [id = repromptPresentation?.id] in
                    guard let id, let operation = repromptViewModel?.repromptOperation, operation.id == id else { return }
                    if operation.phase == .completed {
                        undoRepromptDraft(expectedID: id)
                    } else {
                        operation.cancel()
                    }
                },
                onCommandReturn: repromptViewModel == nil ? nil : repromptAgain,
                commandReturnMatcher: { LocalKeyboardShortcut.matches($0, .repromptDraft) },
                onQueueReturn: queueComposerMessageFromEditor,
                queueReturnMatcher: { LocalKeyboardShortcut.matches($0, .queueMessage) },
                focusRestoreRequest: composerFocusRestoreRequest,
                focusActivationRequest: composerFocusActivationRequest,
                nativeEditor: nativeComposerEditor,
                nativeEditorIdentity: currentTabID.map { AnyHashable($0) },
                onHeightChange: { newHeight in
                    editorTextFieldHeight = newHeight
                }
            )
            .frame(height: editorTextFieldHeight)
            .focused($isFocused)
            .overlay(
                Text(placeholderText)
                    .font(fontPreset.standardFont)
                    .foregroundColor(.secondary)
                    .opacity(isInputEmpty ? 1 : 0)
                    .padding(.leading, 5)
                    .padding(.top, 8)
                    .allowsHitTesting(false),
                alignment: .topLeading
            )
        }
    }

    // MARK: - Control Strip

    var controlStrip: some View {
        HStack(spacing: 0) {
            // Left side: Combined provider/model + effort + tool/permission controls.
            // Keep this horizontally scrollable so lower-priority chips do not get clipped
            // out of view in narrower windows.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if isCurrentTabMCPControlled {
                        mcpControlChip
                    }
                    if props.hasAvailableAgentProviders {
                        if props.isGlobalModelRouterControllingFreshTask {
                            automaticRouterTargetChip
                            if let autoEffortServiceName = props.autoEffortServiceName {
                                automaticEffortChip(serviceName: autoEffortServiceName)
                            }
                        } else {
                            agentProviderModelPicker
                            acpModelParameterPickers
                            reasoningEffortPicker
                            claudeEffortPicker
                            if let autoEffortServiceName = props.autoEffortServiceName,
                               props.manualEffortControl != nil
                            {
                                automaticEffortChip(serviceName: autoEffortServiceName)
                            }
                            codexToolsButton
                            claudeToolsButton
                        }
                    } else {
                        connectAgentProvidersButton
                    }
                    approvalPopoverChip
                }
                .padding(.vertical, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .transaction { transaction in
                transaction.animation = nil
            }

            // Right side: Attach + Send/Cancel button
            HStack(spacing: 8) {
                Button(action: pickFiles) {
                    Image(systemName: "paperclip")
                        .foregroundColor(canAttachFiles ? .secondary : .gray)
                        .font(.system(size: 16))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .disabled(!canAttachFiles)
                .hoverTooltip("Attach Files")
                .transaction { transaction in
                    transaction.animation = nil
                }

                if props.canQueueWhileRunning {
                    queueMessageChip
                }

                if props.isRoutingFreshTask, let tabID = props.currentTabID {
                    CancelButton(action: { Task { await actions.cancelRouting(tabID) } })
                } else if let cancelTarget = props.cancelTarget {
                    CancelButton(action: { cancelRun(cancelTarget) })
                } else if let target = props.backgroundStopTarget(inputText: localInputText) {
                    CancelButton(source: .agentInput, tooltip: "Stop background Oracle requests") {
                        Task { await actions.cancelBackground(target) }
                    }
                    .accessibilityLabel("Stop background Oracle requests")
                } else {
                    if actions.sendTitle == "Open & Send" { Text("Open & Send").font(.caption).foregroundStyle(.secondary) }
                    SendOrResendButton(
                        inputText: localInputText,
                        hasMessages: false, // Disable resend in agent mode - just show greyed send button
                        sendWhenEmpty: hasPendingAttachments,
                        isDisabled: !canSubmitToRenderedTarget,
                        sendTooltip: actions.sendTitle ?? (repromptPresentation == nil ? "Send Message (Return)" : "Send Current Text (Return)"),
                        disabledTooltip: disabledSendTooltip,
                        foregroundColor: .accentColor,
                        sendAction: sendMessage,
                        resendAction: {}
                    )
                    .transaction { transaction in
                        transaction.animation = nil
                    }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .frame(maxWidth: .infinity)
        .frame(height: composerControlStripHeight)
    }

    var editorFeatures: ResizableTextFieldFeatures {
        guard let promptManager, let workspaceSearchService, let selectionCoordinator,
              actions.submitDraft == nil else { return .plain }
        return .agentInputBar(
            fileTagStore: promptManager.fileManager.workspaceFileContextStore,
            fileTagSearchService: workspaceSearchService,
            fileTagSelectionCoordinator: selectionCoordinator,
            fileTagLookupContextIdentity: AnyHashable(props.fileTagLookupContextIdentity),
            fileTagLookupContextProvider: { [tabID = props.currentTabID] in await actions.agentWorkspaceLookupContext(tabID) },
            fileMentionPickerConfiguration: globalSettings.fileMentionPickerConfiguration(),
            modelTagCandidatesProvider: { [actions, promptManager, availableAgents = props.availableAgents, selectedAgent = props.selectedAgent] in
                let apiSettings = promptManager.apiSettingsViewModel
                return AgentModelTagSnapshotBuilder.buildCandidates(
                    availableAgents: availableAgents,
                    selectedAgent: selectedAgent,
                    modelOptions: actions.modelOptions,
                    oracleModels: apiSettings?.availableModels ?? promptManager.availableModels,
                    isOracleModelAvailable: { model in
                        apiSettings?.oracleModelIsAvailable(model) ?? true
                    }
                )
            },
            onFileTagCommitted: handleFileTagCommitted(_:),
            slashSkillSuggestionsProvider: { await actions.slashSkillSuggestions($0) }
        )
    }

    // MARK: - MCP Control Chip

    var mcpControlChip: some View {
        HStack(spacing: 4) {
            Image(systemName: "server.rack")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                .foregroundColor(.orange)
            Text("MCP")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                .foregroundColor(.orange)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.orange.opacity(0.10))
        .cornerRadius(4)
        .hoverTooltip("This session is controlled by an MCP agent")
    }

    private var canTriggerQueueButton: Bool {
        props.canQueueWhileRunning
            && (!hasPendingFileAttachments || props.selectedAgent != .codexExec)
            && (!isInputEmpty || hasPendingAttachments || props.hasSelectedWorkflow)
    }

    private var queueMessageChip: some View {
        Button {
            _ = queueComposerMessageFromEditor()
        } label: {
            Text("Queue")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(canTriggerQueueButton ? Color.primary.opacity(0.85) : Color.secondary.opacity(0.45))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.secondary.opacity(canTriggerQueueButton ? 0.14 : 0.07), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!canTriggerQueueButton)
        .localShortcutTooltip("Queue", for: .queueMessage)
        .accessibilityLabel("Queue message")
        .transaction { transaction in
            transaction.animation = nil
        }
    }

    private func queueComposerMessageFromEditor() -> Bool {
        guard let target = renderedSubmitTarget, !isSubmissionPending else { return false }
        let tabID = target.tabID
        let native = nativeComposerEditor.snapshot(matching: AnyHashable(tabID))
        guard native?.hasMarkedText != true else { return true }
        let liveText = native?.text ?? localInputText
        setLocalInputText(liveText)
        actions.storeDraft(tabID, liveText, acknowledgedDraftRestorationSequenceByTab[tabID] ?? 0)
        return queueComposerSnapshot(target, text: liveText, onlyForFollowUp: false)
    }

    func queueComposerSnapshot(_ target: AgentComposerSubmitTarget, text: String, onlyForFollowUp: Bool) -> Bool {
        let revision = submissionLatch.inputRevision
        switch actions.queueMessage(target, text, onlyForFollowUp) {
        case .queued:
            if currentTabID == target.tabID, submissionLatch.inputRevision == revision {
                setLocalInputText("", isExternalUpdate: true)
                resetTextFieldTrigger = true
            }
            return true
        case let .refused(message):
            if currentTabID == target.tabID, submissionLatch.inputRevision == revision {
                loadDraftFromSession(for: target.tabID)
            }
            showSteeringUnsupportedNotice(message)
            return true
        case .notEligible:
            return false
        }
    }

    private func cancelQueuedMessage(_ id: UUID) {
        guard let tabID = currentTabID else { return }
        _ = actions.cancelQueuedMessage(tabID, id)
    }

    private func promoteQueuedMessage(_ id: UUID) {
        guard let tabID = currentTabID else { return }
        let result = actions.promoteQueuedMessage(tabID, id)
        if case let .blocked(message) = result, !message.isEmpty {
            showSteeringUnsupportedNotice(message)
        }
    }
}

/// Isolated zero-layout observer tracking only `AgentRunInteractionUIStore.pendingInteractionFocusState`
/// so streaming status text updates never invalidate `AgentComposerView`.
private struct AgentComposerPendingInteractionObserver: View {
    let store: AgentRunInteractionUIStore
    let onChange: (AgentRunInteractionUIStore.PendingInteractionFocusState) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: store.pendingInteractionFocusState, initial: true) { _, newValue in
                onChange(newValue)
            }
    }
}
