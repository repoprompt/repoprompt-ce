import RepoPromptInstrumentation
import SwiftUI

// MARK: - Content Root Shell

struct ContentRootShellView: View {
    @ObservedObject var viewModel: ContentViewModel
    @Binding var showWorkspaceSwitchOverlay: Bool
    let onWorkspaceApproval: () -> Void
    @StateObject private var agentNavigationHUD = AgentNavigationHUDViewModel()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var agentNavigationHUDCommands = AgentNavigationHUDCommandDeduplicator()

    /// Read the live approval even before the leaf has rendered the overlay.
    private var isBlockingOverlayVisible: Bool {
        showWorkspaceSwitchOverlay || viewModel.isMCPApprovalPresentedHere
            || WorkspaceApprovalManager.shared.presentedRequest(inWindowID: viewModel.state.windowID) != nil
    }

    private func dismissHUDForOverlay() {
        guard agentNavigationHUD.isPresented else { return }
        recordHUDCommandIgnored("overlayBecameVisible")
        animateHUD { agentNavigationHUD.dismiss() }
    }

    var body: some View {
        ZStack {
            routedContent
                .blur(radius: showWorkspaceSwitchOverlay ? 6 : 0, opaque: false)
                .animation(.easeInOut(duration: 0.12), value: showWorkspaceSwitchOverlay)

            VStack {
                CodeStructureSettlementLimitNoticeBanner(server: viewModel.state.mcpServer)
                Spacer(minLength: 0)
            }
            .padding(16)
            .zIndex(997)

            if agentNavigationHUD.isPresented {
                AgentNavigationHUDView(
                    viewModel: agentNavigationHUD,
                    windowState: viewModel.state
                )
                .transition(hudTransition)
                .zIndex(998)
            }

            if showWorkspaceSwitchOverlay {
                WorkspaceSwitchLoadingOverlay {
                    await viewModel.workspaceManager.cancelCurrentWorkspaceSwitchAndReturnToEmpty()
                }
                .zIndex(999)
            }

            // MCP Client Approval Overlay
            if viewModel.isMCPApprovalPresentedHere,
               let clientID = viewModel.state.mcpServer.pendingClientID,
               let generation = viewModel.state.mcpServer.pendingApprovalGeneration
            {
                MCPApprovalOverlayView(
                    clientID: clientID,
                    generation: generation,
                    executablePath: viewModel.state.mcpServer.pendingApprovalExecutablePath,
                    windowStatesManager: viewModel.windowStatesManager
                )
                .id(generation)
                .environmentObject(viewModel.state.mcpServer)
                .transition(.identity)
                .zIndex(1000)
            }

            // Workspace Operation Approval Overlay (isolated leaf observer so approval
            // ticks never invalidate the routed workspace or toolbar hierarchy).
            WorkspaceApprovalOverlayPresenter(windowID: viewModel.state.windowID) {
                dismissHUDForOverlay()
                onWorkspaceApproval()
            }
            .zIndex(1001)
        }
        .modifier(AgentRunningSessionTranscriptSheet(
            store: viewModel.state.agentModeViewModel.ui.runningSessionTranscript,
            windowID: viewModel.state.windowID
        ))
        .animation(hudAnimation, value: agentNavigationHUD.isPresented)
        .onReceive(NotificationCenter.default.publisher(for: .showAgentNavigationHUD)) { note in
            guard noteTargetsCurrentWindow(note) else { return }
            #if DEBUG
                let startMS = viewModel.state.agentModeViewModel.perfRecorder.timestampMSIfEnabled()
                defer { viewModel.state.agentModeViewModel.perfRecorder.durationEvent("hud.command.shell", startMS: startMS) }
            #endif
            guard !isBlockingOverlayVisible else {
                recordHUDCommandIgnored("blockingOverlay")
                animateHUD { agentNavigationHUD.dismiss() }
                return
            }
            let rawMode = note.userInfo?[AgentNavigationHUDNotificationUserInfoKey.mode] as? String
            let mode = rawMode.flatMap(AgentNavigationHUDMode.init(rawValue:)) ?? .currentWindow
            guard !agentNavigationHUDCommands.isDuplicate(
                mode: mode,
                eventTimestamp: note.userInfo?[AgentNavigationHUDNotificationUserInfoKey.eventTimestamp] as? TimeInterval
            ) else {
                recordHUDCommandIgnored("duplicateEvent")
                return
            }
            guard viewModel.rootRoute != .workspaceEntry || mode == .allAgents else {
                recordHUDCommandIgnored("workspaceEntry")
                animateHUD { agentNavigationHUD.dismiss() }
                return
            }
            animateHUD {
                agentNavigationHUD.present(mode: mode, currentWindow: viewModel.state)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .agentSessionLinkOverseerProjectionDidChange)) { note in
            guard agentNavigationHUD.isPresented,
                  let owner = note.object as? AgentModeViewModel,
                  agentNavigationHUD.snapshot.mode == .allAgents || owner === viewModel.state.agentModeViewModel
            else { return }
            agentNavigationHUD.refreshOversightRoles(from: owner)
        }
        .onReceive(NotificationCenter.default.publisher(for: .selectAgentNavigationHUDResult)) { note in
            guard noteTargetsCurrentWindow(note) else { return }
            let blocked = isBlockingOverlayVisible
            guard blocked || agentNavigationHUD.isPresented else { return }
            // Consume blocked shortcuts so the caller cannot fall back to switching a tab.
            (note.userInfo?[AgentNavigationHUDNotificationUserInfoKey.handledRequest] as? AgentNavigationHUDHandledRequest)?.handled = true
            guard !blocked, let index = note.userInfo?[AgentNavigationHUDNotificationUserInfoKey.resultIndex] as? Int else { return }
            Task {
                guard agentNavigationHUD.isPresented, !isBlockingOverlayVisible else { return }
                await agentNavigationHUD.selectItem(atDisplayIndex: index, currentWindow: viewModel.state)
            }
        }
        .onChange(of: showWorkspaceSwitchOverlay || viewModel.isMCPApprovalPresentedHere) { _, isVisible in
            if isVisible { dismissHUDForOverlay() }
        }
        .onChange(of: viewModel.state.promptManager.activeComposeTabID) { _, _ in
            if agentNavigationHUD.isPresented, !agentNavigationHUD.isRouting {
                recordHUDCommandIgnored("activeTabChanged")
                animateHUD { agentNavigationHUD.dismiss() }
            }
        }
    }

    private var hudTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98))
    }

    private var hudAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.10) : .snappy(duration: 0.18, extraBounce: 0)
    }

    private func animateHUD(_ action: () -> Void) {
        withAnimation(hudAnimation) {
            action()
        }
    }

    private func recordHUDCommandIgnored(_ reason: String) {
        #if DEBUG
            viewModel.state.agentModeViewModel.perfRecorder.event("hud.command.ignored", fields: ["reason": reason])
        #endif
    }

    private func noteTargetsCurrentWindow(_ note: Notification) -> Bool {
        if let id = note.userInfo?[AgentNavigationHUDNotificationUserInfoKey.windowID] as? Int {
            return id == viewModel.state.windowID
        }
        return true
    }

    /// Type-erased at the single top-level route boundary so AttributeGraph does not
    /// eagerly walk `AgentModeView`'s full generic layout metadata while showing the
    /// workspace entry chooser on cold launch.
    private var routedContent: AnyView {
        if viewModel.rootRoute == .workspaceEntry {
            AnyView(
                WorkspaceEntryRootView(
                    workspaceManager: viewModel.workspaceManager,
                    windowID: viewModel.state.windowID,
                    tab: $viewModel.workspaceEntryTab,
                    onboardingViewModel: viewModel.onboardingViewModel,
                    onCreateOnboardingViewModelIfNeeded: { viewModel.ensureOnboardingViewModel() },
                    onContinueToMain: {
                        viewModel.continueFromOnboarding()
                    }
                )
            )
        } else {
            AnyView(
                AgentModeView(
                    windowState: viewModel.state,
                    agentModeVM: viewModel.state.agentModeViewModel,
                    promptManager: viewModel.promptManager
                )
            )
        }
    }
}

/// Observes the per-window MCP model directly so a settlement recovery redraws
/// without depending on an unrelated `ContentViewModel` publication.
private struct CodeStructureSettlementLimitNoticeBanner: View {
    @ObservedObject var server: MCPServerViewModel

    var body: some View {
        if let notice = server.codeStructureSettlementLimitNotice {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 4) {
                    Text(notice.title)
                        .font(.headline)
                    Text(notice.message)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: 720, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(.orange.opacity(0.5), lineWidth: 1)
            )
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(notice.title). \(notice.message)")
        }
    }
}

struct WorkspaceApprovalOverlayPresenter: View {
    let windowID: Int
    let onPresented: () -> Void
    @ObservedObject private var approvalManager = WorkspaceApprovalManager.shared

    var body: some View {
        let request = approvalManager.presentedRequest(inWindowID: windowID)
        ZStack {
            if let request {
                WorkspaceApprovalOverlayView(
                    approvalManager: approvalManager,
                    request: request,
                    respondingWindowID: windowID
                )
                .id(request.id)
                .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }
        }
        .onChange(of: request?.id, initial: true) { _, id in
            if id != nil { onPresented() }
        }
    }
}
