import AppKit
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptCodexProvider
import RepoPromptDesignSystem
import RepoPromptProcess
import RepoPromptSettingsUI
import SwiftUI

struct CLIProvidersSettingsView: View {
    func compatibleHTTPConsentView(for id: ClaudeCodeCompatibleBackendID) -> some View {
        ProviderHTTPConsentView(
            endpoint: viewModel.compatibleBackendConfig(for: id).baseURL,
            consentEndpoint: Binding(
                get: { viewModel.compatibleBackendConfig(for: id).httpCredentialConsentEndpoint },
                set: { endpoint in
                    var updated = viewModel.compatibleBackendConfig(for: id)
                    updated.httpCredentialConsentEndpoint = endpoint
                    viewModel.saveCompatibleBackendConfig(updated)
                }
            )
        )
    }

    @Bindable var viewModel: APISettingsViewModel
    let promptViewModel: PromptViewModel
    let codexSessionFence = CodexManagedSessionFence.shared
    let windowID: Int
    let codexRuntimeActiveSelection: CodexRuntimePreferences.Selection
    var onAPIKeyUpdated: (() -> Void)?
    var closeAction: (() -> Void)?
    /// Optional navigation callback so provider cards can deep-link into Agent Permissions
    /// (or any other settings tab). When absent the link row is hidden.
    ///
    /// SEARCH-HELPER: Open Agent Permissions, Configure in Agent Permissions, A4 progressive disclosure
    var onNavigate: ((SettingsTab) -> Void)?

    @State var permissionsOwner: SettingsModelOwner<AgentProviderPermissionsSettingsViewModel>

    init(
        viewModel: APISettingsViewModel,
        promptViewModel: PromptViewModel,
        windowID: Int,
        providerPermissionsViewModel: @MainActor @escaping () -> AgentProviderPermissionsSettingsViewModel,
        onAPIKeyUpdated: (() -> Void)? = nil,
        closeAction: (() -> Void)? = nil,
        onNavigate: ((SettingsTab) -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.promptViewModel = promptViewModel
        self.windowID = windowID
        codexRuntimeActiveSelection = CodexRuntimePreferences.activeSelection
        self.onAPIKeyUpdated = onAPIKeyUpdated
        self.closeAction = closeAction
        self.onNavigate = onNavigate
        _permissionsOwner = State(initialValue: SettingsModelOwner(providerPermissionsViewModel))
    }

    @State var showAlert = false
    @State var alertMessage = ""
    @State var isLoadingClaudeCode = false
    @State var isLoadingCodex = false
    @State var isSigningOutCodex = false
    @State var activeCodexManagedLoginFlow: CodexManagedLoginFlow?
    @State var codexManagedLoginOperationID: UUID?
    @State var codexManagedDeviceCode: CodexManagedChatgptDeviceCode?
    @State var didCopyCodexManagedDeviceCode = false
    @State var showCodexSignOutConfirmation = false
    @State var isLoadingOpenCode = false
    @State var isLoadingCursor = false
    @State var isLoadingGrokBuild = false
    @State var isLoadingAntigravity = false
    @State var isAntigravityExpanded = false
    @State var isLoadingZAI = false
    @State var showClaudeCodeTraceDump = false
    @State var showCodexTraceDump = false
    @State var showOpenCodeTraceDump = false
    @State var showCursorTraceDump = false
    @State var showGrokBuildTraceDump = false
    @State var isClaudePromptSettingsExpanded = false
    @State var claudeNativePromptMode = ClaudeAgentToolPreferences.agentModePromptDelivery()

    // Progressive disclosure state stays user-controlled. Async provider refreshes must not
    // expand or collapse cards after the user starts interacting with this view.
    @State var isClaudeCodeExpanded: Bool = false
    @State var isClaudeCodeGLMExpanded: Bool = false
    @State var isKimiCodeExpanded: Bool = false
    @State var isCustomCompatibleExpanded: Bool = false
    @State var isCodexExpanded: Bool = false
    @State var confirmsCodexMCPImport = false
    @State var isImportingCodexMCP = false
    @State var codexMCPImportStatus: String?
    @State var codexMCPPendingImport: String?
    @State var isCodexRuntimeAdvancedExpanded: Bool = false
    @AppStorage(CodexContextWindowPreferences.key) var codexContextWindowSelectionRaw: String?
    @State var codexRuntimePendingSelection = CodexRuntimePreferences.selection()
    @State var codexRuntimePreflight: CodexProviderHelpers.CodexRuntimeSettingsPreflight?
    @State var isLoadingCodexRuntimePreflight = false
    @State var detectedCodexExecutables: [CLIExecutableDiscovery.DetectedExecutable]?
    @State var isDetectingCodexExecutables = false
    @State var isOpenCodeExpanded: Bool = false
    @State var isCursorExpanded: Bool = false
    @State var isGrokBuildExpanded: Bool = false
    @State var isDevinExpanded: Bool = false

    // Per-backend secret text entry buffers (GLM uses viewModel.zaiApiKey directly).
    // SEARCH-HELPER: Claude-Compatible Backends settings, Kimi API key entry, Custom backend key entry
    @State var kimiSecretInput: String = ""
    @State var customSecretInput: String = ""
    @State var isSavingKimiSecret: Bool = false
    @State var isSavingCustomSecret: Bool = false
    @State var testingCompatibleBackends: Set<ClaudeCodeCompatibleBackendID> = []

    // Per-backend "Advanced" disclosure state.
    @State var isGLMAdvancedExpanded: Bool = false
    @State var isKimiAdvancedExpanded: Bool = false

    var shouldShowStatusBanner: Bool {
        !viewModel.directConnectedCLIProviders.isEmpty
    }

    var codexStatusText: String? {
        switch viewModel.codexConnectionPhase {
        case .resolvingExecutable:
            "Verifying the managed Codex runtime…"
        case .refreshingAuth:
            "Checking Codex authentication…"
        case .testingAppServer:
            "Testing Codex app-server…"
        case .loggingIn:
            codexManagedDeviceCode == nil
                ? "Waiting for ChatGPT login to complete…"
                : "Waiting for device-code sign-in to complete…"
        case .authRequired:
            "Codex authentication needs attention. Use Login with ChatGPT, then retry."
        case let .failed(message):
            message.isEmpty ? nil : message
        case .idle, .executableUnavailable, .connected:
            nil
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Header — CLI Providers is the primary way to add agent-mode model support.
                VStack(alignment: .leading, spacing: 6) {
                    Text("CLI Providers")
                        .font(.title2)
                        .fontWeight(.semibold)

                    Text("Primary way to add Agent Mode model support. Connect Claude Code, Codex, OpenCode, Grok Build (formerly Cursor), or Devin to leverage your existing subscriptions — OpenCode can also proxy any API key.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.bottom, 4)

                // Recommendation banner
                if shouldShowStatusBanner {
                    RecommendationSetupBanner(
                        windowID: windowID,
                        message: "CLI providers connected. Check recommendations to optimize your setup.",
                        closeAction: closeAction
                    )
                }

                AgentPermissionSecureStorageDegradedBanner(diagnostics: permissionsOwner.model.diagnostics)

                // Provider cards
                // Codex leads the list (default model for most users); Claude Code and its
                // Claude-compatible backends are grouped together, followed by the remaining
                // CLI providers.
                codexCard
                claudeCodeCard
                SubscriptionAccountsReadOnlySection()
                claudeCompatibleBackendsSection
                openCodeCard
                grokBuildCard
                if viewModel.isCursorConnected || isCursorExpanded || isLoadingCursor || !(viewModel.cursorError ?? "").isEmpty {
                    cursorCard
                } else {
                    Button("Connect an existing Cursor CLI (Legacy)") { isCursorExpanded = true }
                        .buttonStyle(.link)
                }
                antigravityCard
                devinCard
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            guard await viewModel.refreshDirectCLIProviderConnectionState() else { return }
            viewModel.refreshDevinModels()
            viewModel.refreshSettingsCLIStatus()
        }
        .alert(isPresented: $showAlert) {
            if showCodexSignOutConfirmation {
                Alert(
                    title: Text(CodexManagedSignOutConfirmation.title),
                    message: Text(CodexManagedSignOutConfirmation.message),
                    primaryButton: .destructive(
                        Text(CodexManagedSignOutConfirmation.confirmTitle),
                        action: stopCodexSessionsAndSignOut
                    ),
                    secondaryButton: .cancel(Text(CodexManagedSignOutConfirmation.cancelTitle))
                )
            } else if showClaudeCodeTraceDump, viewModel.hasClaudeCodeTrace() {
                Alert(
                    title: Text("CLI Provider Management"),
                    message: Text(alertMessage),
                    primaryButton: .default(Text("Save Trace to Downloads"), action: dumpClaudeTrace),
                    secondaryButton: .cancel(Text("OK"), action: { showClaudeCodeTraceDump = false })
                )
            } else if showCodexTraceDump, viewModel.hasCodexTrace() {
                Alert(
                    title: Text("CLI Provider Management"),
                    message: Text(alertMessage),
                    primaryButton: .default(Text("Save Trace to Downloads"), action: dumpCodexTrace),
                    secondaryButton: .cancel(Text("OK"), action: { showCodexTraceDump = false })
                )
            } else if showOpenCodeTraceDump, viewModel.hasOpenCodeTrace() {
                Alert(
                    title: Text("CLI Provider Management"),
                    message: Text(alertMessage),
                    primaryButton: .default(Text("Save Trace to Downloads"), action: dumpOpenCodeTrace),
                    secondaryButton: .cancel(Text("OK"), action: { showOpenCodeTraceDump = false })
                )
            } else if showCursorTraceDump, viewModel.hasCursorTrace() {
                Alert(
                    title: Text("CLI Provider Management"),
                    message: Text(alertMessage),
                    primaryButton: .default(Text("Save Trace to Downloads"), action: dumpCursorTrace),
                    secondaryButton: .cancel(Text("OK"), action: { showCursorTraceDump = false })
                )
            } else {
                Alert(
                    title: Text("CLI Provider Management"),
                    message: Text(alertMessage),
                    dismissButton: .default(Text("OK"))
                )
            }
        }
        .onChange(of: showAlert) { newValue in
            if !newValue {
                showClaudeCodeTraceDump = false
                showCodexTraceDump = false
                showOpenCodeTraceDump = false
                showCursorTraceDump = false
                showCodexSignOutConfirmation = false
            }
        }
    }

    func openURL(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    var claudeCodeCLIUnavailableDetail: String {
        if case let .binaryMissing(message) = viewModel.claudeCodeCLIStatus {
            return "\(message) This backend uses the `claude` command as its launcher, but not your Claude account."
        }
        return "Claude CLI isn't installed. Install Claude Code first — this backend uses the `claude` command as its launcher, but not your Claude account."
    }

    // MARK: - Provider Card Shell

    func providerCard(
        title: String,
        subtitle: String,
        infoURL: String,
        isConnected: Bool,
        connectedLabel: String = "Connected",
        disconnectedLabel: String = "Not Connected",
        isExpanded: Binding<Bool>,
        @ViewBuilder expandedContent: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Collapsed header — always visible
            HStack(spacing: 10) {
                // Provider name
                Text(title)
                    .font(.headline)
                    .foregroundColor(.primary)

                // Info link (separate button, not nested)
                Button(action: { openURL(infoURL) }) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(PlainButtonStyle())

                Spacer()

                // Status badge
                connectionBadge(
                    isConnected: isConnected,
                    connectedLabel: connectedLabel,
                    disconnectedLabel: disconnectedLabel
                )

                // Chevron
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Color(NSColor.tertiaryLabelColor))
                    .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded.wrappedValue.toggle()
                }
            }

            // Expanded detail
            if isExpanded.wrappedValue {
                VStack(alignment: .leading, spacing: 12) {
                    Divider()
                        .padding(.horizontal, 12)

                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 12)

                    expandedContent()
                        .padding(.horizontal, 12)
                }
                .padding(.bottom, 12)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(NSColor.separatorColor).opacity(0.5), lineWidth: 0.5)
        )
    }

    func connectionBadge(
        isConnected: Bool,
        connectedLabel: String = "Connected",
        disconnectedLabel: String = "Not Connected"
    ) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(isConnected ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 7, height: 7)
            Text(isConnected ? connectedLabel : disconnectedLabel)
                .font(.caption)
                .foregroundColor(isConnected ? .green : .secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            Capsule()
                .fill(isConnected ? Color.green.opacity(0.1) : Color.secondary.opacity(0.08))
        )
    }

    // MARK: - Inline Direct-Provider Permissions

    @ViewBuilder
    func directProviderInlineControls(for providerID: AgentProviderBindingID) -> some View {
        if let binding = permissionsOwner.model.controlsBinding(for: providerID) {
            let hasToolRuntimeOptions = binding.codexTools != nil || binding.claudeTools != nil
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(hasToolRuntimeOptions ? "Permissions & Runtime" : "Permissions")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.secondary)
                        Text("Direct Agent settings. Sub-agent policy remains in Agent Permissions.")
                            .font(.caption)
                            .foregroundColor(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    if onNavigate != nil {
                        Button {
                            onNavigate?(.agentPermissions)
                        } label: {
                            Label("Open Agent Permissions", systemImage: "arrow.up.forward.app")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                AgentProviderPermissionLevelSection(
                    binding: binding.permission,
                    onSelectPermissionLevel: { permissionsOwner.model.setPermissionLevel($0) }
                )

                if hasToolRuntimeOptions {
                    AgentProviderToolsRuntimeControls(
                        providerID: providerID,
                        binding: binding,
                        onApplyCodexToolSettingMutation: {
                            permissionsOwner.model.applyCodexToolSettingMutation($0)
                        },
                        onApplyClaudeToolSettingMutation: {
                            permissionsOwner.model.applyClaudeToolSettingMutation($0)
                        }
                    )
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.05))
            .cornerRadius(6)
        } else {
            permissionControlsUnavailableRow()
        }
    }

    func permissionControlsUnavailableRow() -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "lock.shield")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            Text("Provider-native controls are unavailable in this context.")
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer(minLength: 8)
            if onNavigate != nil {
                Button {
                    onNavigate?(.agentPermissions)
                } label: {
                    Label("Open Agent Permissions", systemImage: "arrow.up.forward.app")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.05))
        .cornerRadius(6)
    }

    // MARK: - Claude Code Card

    var claudeCodeCard: some View {
        providerCard(
            title: "Claude Code CLI",
            subtitle: "Uses your Claude Code CLI login for Anthropic models. Compatible backends below only need the `claude` binary and their own API keys.",
            infoURL: "https://docs.claude.com/en/docs/claude-code/setup",
            isConnected: viewModel.showsClaudeCodeConnectedBadge,
            disconnectedLabel: viewModel.claudeCodeError == nil ? "Not Connected" : "Check Failed",
            isExpanded: $isClaudeCodeExpanded
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if viewModel.isClaudeCodeConnected {
                    // Actions
                    HStack(spacing: 8) {
                        Button(action: { testClaudeCodeConnection() }) {
                            if isLoadingClaudeCode {
                                ProgressView()
                                    .scaleEffect(0.6)
                                    .frame(height: 16)
                            } else {
                                Label("Test Connection", systemImage: "antenna.radiowaves.left.and.right")
                            }
                        }
                        .disabled(isLoadingClaudeCode)
                        .buttonStyle(CustomButtonStyle())

                        Spacer()

                        Button(action: { signOutFromClaudeCode() }) {
                            Text("Sign Out")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(CustomButtonStyle())
                    }

                    directProviderInlineControls(for: .claude)

                    ProviderUsageQuotaSection(provider: .claude)

                    Text("Routing GLM models through claude? See CC Zai below.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    // Advanced prompt settings — tucked away
                    claudeCodePromptSettingsDisclosure
                } else {
                    Text("Permissions and runtime controls appear here after Claude Code is connected.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    // Not connected — show connect action
                    HStack(spacing: 10) {
                        Button(action: { testClaudeCodeConnection() }) {
                            if isLoadingClaudeCode {
                                ProgressView()
                                    .scaleEffect(0.6)
                                    .frame(height: 16)
                            } else {
                                Label("Connect", systemImage: "link")
                            }
                        }
                        .disabled(isLoadingClaudeCode)
                        .buttonStyle(CustomButtonStyle())

                        if viewModel.claudeCodeError == nil {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(
                                    viewModel.claudeCodeCLIStatus.isKnownMissing
                                        ? "Claude Code CLI isn't installed or isn't on PATH. Install it to use Claude-based backends."
                                        : "Run `claude login` in your terminal to authenticate Anthropic Claude models."
                                )
                                Text("CC Zai, CC Moonshot, and CC Custom below use their own API keys and work independently when `claude` is installed.")
                                    .foregroundColor(.secondary)
                            }
                            .font(.caption)
                            .foregroundColor(viewModel.claudeCodeCLIStatus.isKnownMissing ? .red : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if let error = viewModel.claudeCodeError {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(error)
                            .foregroundColor(.red)
                        Text("Compatible backends below use their own API keys when `claude` is installed.")
                            .foregroundColor(.secondary)
                    }
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
