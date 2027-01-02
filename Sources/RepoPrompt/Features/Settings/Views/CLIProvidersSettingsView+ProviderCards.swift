import AppKit
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptCodexProvider
import RepoPromptDesignSystem
import RepoPromptProcess
import SwiftUI

extension CLIProvidersSettingsView {
    // MARK: - Codex Card

    func codexAccountSummary(_ account: CodexManagedAccount) -> some View {
        let projection = account.settingsProjection
        return Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
            GridRow {
                Text("Account")
                    .foregroundColor(.secondary)
                Text(projection.account)
                    .foregroundColor(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            GridRow {
                Text("Plan")
                    .foregroundColor(.secondary)
                Text(projection.plan)
                    .foregroundColor(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            GridRow {
                Text("Authentication")
                    .foregroundColor(.secondary)
                Text(projection.authentication)
                    .foregroundColor(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }

    var codexRuntimeSelectionControl: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "shippingbox.fill")
                    .foregroundColor(.secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Included with RepoPrompt")
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    Text("Codex \(CodexRuntimeAuthority.bundledVersion.description)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Spacer()

                if isLoadingCodexRuntimePreflight {
                    ProgressView()
                        .controlSize(.small)
                } else if codexRuntimePreflight?.bundledResolution.status == .available {
                    Label("Ready", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundColor(.green)
                } else {
                    Label("Unavailable", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }

            if !isLoadingCodexRuntimePreflight,
               let bundledResolution = codexRuntimePreflight?.bundledResolution,
               bundledResolution.status != .available
            {
                Text(bundledResolution.userMessage)
                    .font(.caption)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !isLoadingCodexRuntimePreflight, let preflight = codexRuntimePreflight {
                VStack(alignment: .leading, spacing: 4) {
                    Label(
                        "Active now: \(codexRuntimeChoiceDescription(codexRuntimeActiveSelection, resolution: preflight.activeResolution))",
                        systemImage: "play.circle.fill"
                    )
                    .font(.caption)
                    .foregroundColor(.secondary)

                    if codexRuntimeProjection.changesAfterRelaunch {
                        Label(
                            "After relaunch: \(codexRuntimeChoiceDescription(codexRuntimePendingSelection, resolution: preflight.pendingResolution))",
                            systemImage: "arrow.forward.circle.fill"
                        )
                        .font(.caption)
                        .foregroundColor(.orange)
                    }
                }

                if codexRuntimeSelectionIsCustom(codexRuntimeActiveSelection),
                   preflight.activeResolution.status != .available
                {
                    Text("Active runtime: \(preflight.activeResolution.userMessage)")
                        .font(.caption)
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if codexRuntimeProjection.changesAfterRelaunch,
                   preflight.pendingResolution.status != .available
                {
                    Text("After relaunch: \(preflight.pendingResolution.userMessage)")
                        .font(.caption)
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if codexRuntimePreflight?.ignoredLegacyEnvironmentOverride == true {
                Text("RepoPrompt ignored the legacy \(CodexRuntimeAuthority.externalExecutableOverrideEnvironmentKey) override. Choose a custom executable under Advanced if you still need it.")
                    .font(.caption)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isCodexRuntimeAdvancedExpanded.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary)
                        .rotationEffect(.degrees(isCodexRuntimeAdvancedExpanded ? 90 : 0))
                    Text("Advanced")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())

            if isCodexRuntimeAdvancedExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Custom Codex executables are not verified or managed by RepoPrompt and may be incompatible with its app-server integration. Use the included runtime unless you need an explicit compatibility escape hatch.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if codexRuntimeProjection.changesAfterRelaunch,
                       let activePath = codexRuntimeExecutablePath(codexRuntimeActiveSelection)
                    {
                        Text("Active path: \(activePath)")
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .hoverTooltip(activePath)
                    }

                    if let pendingPath = codexRuntimeExecutablePath(codexRuntimePendingSelection) {
                        Text("\(codexRuntimeProjection.changesAfterRelaunch ? "After relaunch path" : "Selected path"): \(pendingPath)")
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .hoverTooltip(pendingPath)
                    }

                    if codexCustomRuntimeIsConfigured,
                       let resolution = codexRuntimePreflight?.pendingResolution,
                       resolution.status == .available,
                       let description = resolution.displayDescription
                    {
                        Text(
                            codexRuntimeProjection.changesAfterRelaunch
                                ? "After relaunch selection: \(description)"
                                : "Selected: \(description)"
                        )
                        .font(.caption)
                        .foregroundColor(.secondary)
                    }

                    HStack(spacing: 8) {
                        Menu {
                            Button {
                                setCodexRuntimeSelection(.bundled)
                            } label: {
                                let title = "Included Codex \(CodexRuntimeAuthority.bundledVersion)"
                                if CodexRuntimePreferences.areSemanticallyEquivalent(codexRuntimePendingSelection, .bundled) {
                                    Label(title, systemImage: "checkmark")
                                } else {
                                    Text(title)
                                }
                            }

                            if isDetectingCodexExecutables, detectedCodexExecutables == nil {
                                Text("Detecting Codex executables…")
                            }

                            ForEach(detectedCodexExecutables ?? [], id: \.path) { detected in
                                Button {
                                    setCodexRuntimeSelection(.external(path: detected.path))
                                } label: {
                                    let title = CodexExecutableDetection.menuItemTitle(for: detected.path)
                                    if CodexExecutableDetection.isSelected(
                                        externalPath: codexRuntimeExecutablePath(codexRuntimePendingSelection),
                                        detected: detected
                                    ) {
                                        Label(title, systemImage: "checkmark")
                                    } else {
                                        Text(title)
                                    }
                                }
                            }

                            if let customPath = CodexExecutableDetection.undetectedCustomPath(
                                pendingExternalPath: codexRuntimeExecutablePath(codexRuntimePendingSelection),
                                detected: detectedCodexExecutables ?? []
                            ) {
                                Button {
                                    setCodexRuntimeSelection(.external(path: customPath))
                                } label: {
                                    Label(
                                        CodexExecutableDetection.menuItemTitle(for: customPath),
                                        systemImage: "checkmark"
                                    )
                                }
                            }

                            Divider()

                            Button("Choose…", action: chooseLocalCodexExecutable)
                        } label: {
                            Text(codexRuntimeMenuLabel)
                        }
                        .buttonStyle(CustomButtonStyle())
                    }

                    Text("Runtime changes apply after the next RepoPrompt launch and then refresh the model list. Existing saved model selections are not changed.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 2)
                .transition(.opacity.combined(with: .move(edge: .top)))
                .task { await loadDetectedCodexExecutables() }
            }
        }
        .task(id: codexRuntimeSelectionTaskID) {
            await refreshCodexRuntimePreflight()
        }
    }

    var codexRuntimeMenuLabel: String {
        switch codexRuntimePendingSelection {
        case .inherited, .bundled:
            "Included Codex \(CodexRuntimeAuthority.bundledVersion)"
        case let .external(path):
            CodexExecutableDetection.abbreviatedPath(path)
        case .invalidExternalPreference:
            "Invalid custom executable"
        }
    }

    func loadDetectedCodexExecutables() async {
        guard detectedCodexExecutables == nil, !isDetectingCodexExecutables else { return }
        isDetectingCodexExecutables = true
        defer { isDetectingCodexExecutables = false }
        let detected = await CodexExecutableDetection.detectOnSystem()
        detectedCodexExecutables = detected
    }

    var codexRuntimeProjection: CodexRuntimePreferences.RuntimeSelectionProjection {
        CodexRuntimePreferences.runtimeSelectionProjection(
            active: codexRuntimeActiveSelection,
            pending: codexRuntimePendingSelection
        )
    }

    var codexCustomRuntimeIsConfigured: Bool {
        codexRuntimeSelectionIsCustom(codexRuntimePendingSelection)
    }

    func codexRuntimeSelectionIsCustom(_ selection: CodexRuntimePreferences.Selection) -> Bool {
        switch selection {
        case .external, .invalidExternalPreference:
            true
        case .inherited, .bundled:
            false
        }
    }

    func codexRuntimeExecutablePath(_ selection: CodexRuntimePreferences.Selection) -> String? {
        switch selection {
        case let .external(path):
            path
        case .inherited, .bundled, .invalidExternalPreference:
            nil
        }
    }

    func codexRuntimeChoiceDescription(
        _ selection: CodexRuntimePreferences.Selection,
        resolution: CodexProviderHelpers.CodexExecutableResolution
    ) -> String {
        switch selection {
        case .inherited, .bundled:
            "Included Codex \(CodexRuntimeAuthority.bundledVersion)"
        case let .external(path):
            if let runtime = resolution.runtime {
                "Custom Codex \(runtime.version) (\(runtime.executableURL.lastPathComponent))"
            } else {
                "Custom Codex (\(URL(fileURLWithPath: path).lastPathComponent))"
            }
        case .invalidExternalPreference:
            "Invalid custom executable preference"
        }
    }

    var codexRuntimeSelectionTaskID: String {
        switch codexRuntimePendingSelection {
        case .inherited:
            "inherited"
        case .bundled:
            "bundled"
        case let .external(path):
            "external:\(path)"
        case .invalidExternalPreference:
            "invalid-external"
        }
    }

    func setCodexRuntimeSelection(_ selection: CodexRuntimePreferences.Selection) {
        CodexRuntimePreferences.setSelection(selection)
        codexRuntimePendingSelection = CodexRuntimePreferences.selection()
    }

    func refreshCodexRuntimePreflight() async {
        let pendingSelection = codexRuntimePendingSelection
        isLoadingCodexRuntimePreflight = true
        let preflight = await CodexProviderHelpers.preflightCodexRuntimeSettings(
            activeSelection: codexRuntimeActiveSelection,
            pendingSelection: pendingSelection
        )
        guard !Task.isCancelled, codexRuntimePendingSelection == pendingSelection else { return }
        codexRuntimePreflight = preflight
        isLoadingCodexRuntimePreflight = false
    }

    var codexMCPImportControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(isImportingCodexMCP ? "Importing MCP servers…" : "Import user Codex MCP servers…") {
                confirmsCodexMCPImport = true
            }
            .disabled(isImportingCodexMCP)
            .confirmationDialog("Import user Codex MCP servers?", isPresented: $confirmsCodexMCPImport, titleVisibility: .visible) {
                Button("Import MCP servers") {
                    isImportingCodexMCP = true
                    Task { @MainActor in
                        codexMCPImportStatus = await Task.detached(priority: .userInitiated) {
                            do {
                                let source = CodexUserMCPImport.sourceConfigURL()
                                let result = try CodexIntegrationConfiguration.importUserMCPServers(sourceURL: source)
                                return result.summary + " Existing and reserved entries were preserved. New entries are disabled. Review MCP permissions below, then start a new session."
                            } catch {
                                // Only our sanitized, content-free errors may reach the UI.
                                return (error as? CodexUserMCPImport.Failure)?.localizedDescription
                                    ?? "MCP import failed. No server definitions are included in this message."
                            }
                        }.value
                        isImportingCodexMCP = false
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Copies only new [mcp_servers.name] tables from $CODEX_HOME/config.toml (default ~/.codex/config.toml), including any credentials stored in those tables, into CE's private configuration. The source is not changed. Existing CE entries and permission choices are preserved; new entries are reset to disabled. This is a one-time snapshot, not automatic synchronization.")
            }
            Text(codexMCPImportStatus ?? codexMCPPendingImport ?? "User Codex MCP servers are not imported automatically. Import a snapshot to make them available in CE's MCP permission controls.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task {
            codexMCPPendingImport = await Task.detached(priority: .utility) {
                do {
                    return try CodexUserMCPImport.pendingSummary(sourceURL: CodexUserMCPImport.sourceConfigURL(), destinationURL: CodexIntegrationConfiguration.configURL())
                } catch {
                    return "Could not inspect user Codex MCP server names. Use Import to inspect the source configuration."
                }
            }.value
        }
    }

    var codexCard: some View {
        providerCard(
            title: "Codex CLI",
            subtitle: "Runs RepoPrompt CE's managed Codex runtime with a separate sign-in from ~/.codex.",
            infoURL: "https://developers.openai.com/codex/cli/",
            isConnected: viewModel.directConnectedCLIProviders.contains(.codexExec),
            isExpanded: $isCodexExpanded
        ) {
            VStack(alignment: .leading, spacing: 12) {
                // KYC note
                HStack(spacing: 4) {
                    Text("ChatGPT may require identity verification (KYC) to access Codex.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button(action: { openURL("https://chatgpt.com/cyber") }) {
                        Text("Learn more")
                            .font(.caption)
                            .foregroundColor(.blue)
                    }
                    .buttonStyle(PlainButtonStyle())
                }

                Divider()
                codexRuntimeSelectionControl
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Context window", selection: Binding(
                        get: { CodexContextWindowPreferences.selection(raw: codexContextWindowSelectionRaw) },
                        set: { CodexContextWindowPreferences.setSelection($0) }
                    )) {
                        ForEach(CodexContextWindowPreferences.Selection.allCases, id: \.self) { selection in
                            Text(selection.label).tag(selection)
                        }
                    }
                    Text("Larger windows use more plan usage per turn. Chats following Global Default apply changes on the next turn.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if viewModel.isCodexConnected {
                    Divider()

                    if let account = viewModel.managedCodexAccount {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Signed in to Codex")
                                .font(.subheadline)
                                .fontWeight(.semibold)
                            codexAccountSummary(account)
                        }

                        Divider()
                        // Account-scoped plan usage. Distinct from per-session context usage.
                        ProviderUsageQuotaSection(provider: .codex)
                    }

                    HStack(spacing: 8) {
                        Button(action: { testCodexConnection() }) {
                            if isLoadingCodex {
                                ProgressView()
                                    .scaleEffect(0.6)
                                    .frame(height: 16)
                            } else {
                                Label("Test Connection", systemImage: "antenna.radiowaves.left.and.right")
                            }
                        }
                        .disabled(isLoadingCodex || isSigningOutCodex || codexSessionFence.isLogoutInProgress)
                        .buttonStyle(CustomButtonStyle())

                        Spacer()

                        if viewModel.managedCodexAccount?.isConfirmedManagedAuthentication == true {
                            Button(action: requestCodexSignOutConfirmation) {
                                if isSigningOutCodex {
                                    ProgressView()
                                        .scaleEffect(0.6)
                                        .frame(height: 16)
                                } else {
                                    Text("Sign Out")
                                        .foregroundColor(.secondary)
                                }
                            }
                            .disabled(isLoadingCodex || isSigningOutCodex || codexSessionFence.isLogoutInProgress)
                            .buttonStyle(CustomButtonStyle())
                        }
                    }

                    if case let .connected(resolvedExecutable) = viewModel.codexConnectionPhase,
                       let resolvedExecutable,
                       !resolvedExecutable.isEmpty
                    {
                        Text("Using `\(resolvedExecutable)`")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    codexMCPImportControls
                    directProviderInlineControls(for: .codex)
                } else {
                    Text("Permissions and runtime controls appear here after Codex is connected.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Button(action: { testCodexConnection() }) {
                            if isLoadingCodex {
                                ProgressView()
                                    .scaleEffect(0.6)
                                    .frame(height: 16)
                            } else {
                                Label("Connect", systemImage: "link")
                            }
                        }
                        .disabled(
                            isLoadingCodex
                                || activeCodexManagedLoginFlow != nil
                                || codexSessionFence.isLogoutInProgress
                        )
                        .buttonStyle(CustomButtonStyle())

                        Button(action: { startCodexManagedChatgptLogin() }) {
                            if activeCodexManagedLoginFlow == .browser {
                                ProgressView()
                                    .scaleEffect(0.6)
                                    .frame(height: 16)
                            } else {
                                Text(CodexManagedAuthRecoveryClassifier.loginActionTitle)
                            }
                        }
                        .disabled(
                            isLoadingCodex
                                || activeCodexManagedLoginFlow == .browser
                                || (activeCodexManagedLoginFlow == nil && !viewModel.canAttemptCodexManagedLogin)
                        )
                        .buttonStyle(CustomButtonStyle())

                        Button(action: { startCodexManagedChatgptDeviceCodeLogin() }) {
                            if activeCodexManagedLoginFlow == .deviceCode {
                                ProgressView()
                                    .scaleEffect(0.6)
                                    .frame(height: 16)
                            } else {
                                Text(CodexManagedAuthRecoveryClassifier.deviceCodeActionTitle)
                            }
                        }
                        .disabled(
                            isLoadingCodex
                                || activeCodexManagedLoginFlow == .deviceCode
                                || (activeCodexManagedLoginFlow == nil && !viewModel.canAttemptCodexManagedLogin)
                        )
                        .buttonStyle(CustomButtonStyle())
                    }

                    if let code = codexManagedDeviceCode {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Enter this one-time code on the verification page:")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            HStack(spacing: 10) {
                                Text(code.userCode)
                                    .font(.system(size: 18, weight: .semibold, design: .monospaced))
                                    .textSelection(.enabled)
                                Button(didCopyCodexManagedDeviceCode ? "Copied" : "Copy code") {
                                    copyCodexManagedDeviceCode(code.userCode)
                                }
                                .buttonStyle(CustomButtonStyle())
                                Button("Open verification page") {
                                    NSWorkspace.shared.open(code.verificationURL)
                                }
                                .buttonStyle(CustomButtonStyle())
                            }
                            Text("Open the verification page in a browser, enter the code, and leave this panel open. RepoPrompt CE will keep checking this separate Codex sign-in until it completes or expires.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .background(Color.secondary.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }

                    if let error = viewModel.codexError, !error.isEmpty {
                        Text(error)
                            .font(.caption)
                            .foregroundColor(.red)
                            .fixedSize(horizontal: false, vertical: true)
                        if viewModel.isCodexExecutableUnavailable {
                            Text("Choose another custom executable under Advanced or restore the included runtime, then relaunch RepoPrompt. After relaunch, click Connect to check again.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else if let codexStatusText {
                        Text(codexStatusText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(CodexManagedAuthRecoveryClassifier.manualLoginGuidanceMessage)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    // MARK: - OpenCode Card

    var openCodeCard: some View {
        providerCard(
            title: "OpenCode CLI",
            subtitle: "Uses OpenCode's ACP runtime for Agent Mode; headless OpenCode runs use a managed no-native-tools mode.",
            infoURL: "https://opencode.ai/",
            isConnected: viewModel.directConnectedCLIProviders.contains(.openCode),
            isExpanded: $isOpenCodeExpanded
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if viewModel.isOpenCodeConnected {
                    HStack(spacing: 8) {
                        Button(action: { testOpenCodeConnection() }) {
                            if isLoadingOpenCode {
                                ProgressView()
                                    .scaleEffect(0.6)
                                    .frame(height: 16)
                            } else {
                                Label("Test Connection", systemImage: "antenna.radiowaves.left.and.right")
                            }
                        }
                        .disabled(isLoadingOpenCode)
                        .buttonStyle(CustomButtonStyle())

                        Spacer()

                        Button(action: { signOutFromOpenCode() }) {
                            Text("Sign Out")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(CustomButtonStyle())
                    }

                    Text(openCodeModelSummary)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    directProviderInlineControls(for: .openCode)
                } else {
                    HStack(spacing: 10) {
                        Button(action: { testOpenCodeConnection() }) {
                            if isLoadingOpenCode {
                                ProgressView()
                                    .scaleEffect(0.6)
                                    .frame(height: 16)
                            } else {
                                Label("Connect", systemImage: "link")
                            }
                        }
                        .disabled(isLoadingOpenCode)
                        .buttonStyle(CustomButtonStyle())

                        if let error = viewModel.openCodeError, !error.isEmpty {
                            Text(error)
                                .font(.caption)
                                .foregroundColor(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text("Run `opencode auth login` in your terminal to authenticate.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
    }

    var openCodeModelSummary: String {
        let options = viewModel.availableOpenCodeModelOptions
        let count = options.count
        if count == 0 {
            return "Model discovery will refresh in the background."
        }
        let groupedBaseCount = AgentModelCatalog.openCodeMenu(for: options).groups.count
        if groupedBaseCount > 0, groupedBaseCount < count {
            return "\(count) models discovered across \(groupedBaseCount) base models."
        }
        return count == 1 ? "1 model discovered." : "\(count) models discovered."
    }

    // MARK: - Antigravity Card

    var antigravityCard: some View {
        providerCard(
            title: "Google Antigravity",
            subtitle: "Uses Google sign-in with the Antigravity CLI or managed runtime.",
            infoURL: "https://antigravity.google/docs/cli/acp",
            isConnected: viewModel.antigravitySetupStatus == .connected,
            disconnectedLabel: viewModel.antigravitySetupStatus.rawValue,
            isExpanded: $isAntigravityExpanded
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    if viewModel.antigravitySetupStatus == .notInstalled {
                        Button {
                            isLoadingAntigravity = true
                            Task {
                                do {
                                    _ = try await AntigravityRuntimeManager.shared.install()
                                    await viewModel.refreshDirectCLIProviderConnectionState(afterProviderChange: true)
                                    await MainActor.run {
                                        isLoadingAntigravity = false
                                        alertMessage = "Antigravity runtime installed. It will be authenticated when you start the first session."
                                        showAlert = true
                                    }
                                } catch {
                                    await MainActor.run {
                                        isLoadingAntigravity = false
                                        alertMessage = error.localizedDescription
                                        showAlert = true
                                    }
                                }
                            }
                        } label: {
                            if isLoadingAntigravity {
                                ProgressView().scaleEffect(0.6).frame(height: 16)
                            } else {
                                Label("Install Managed Runtime", systemImage: "arrow.down.circle")
                            }
                        }
                        .disabled(isLoadingAntigravity)
                        .buttonStyle(CustomButtonStyle())
                    }

                    Button {
                        Task { await viewModel.testAntigravityConnection() }
                    } label: {
                        if viewModel.isTestingAntigravity { ProgressView().scaleEffect(0.6).frame(height: 16) }
                        else { Label("Test Connection", systemImage: "antenna.radiowaves.left.and.right") }
                    }
                    .disabled(viewModel.isTestingAntigravity || viewModel.antigravitySetupStatus == .notInstalled)
                    .buttonStyle(CustomButtonStyle())
                }

                if let error = viewModel.antigravityError {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                } else if viewModel.isAntigravityConnected {
                    let count = AgentModelCatalogRuntime.shared.acpRegistry.resolvedSnapshot(for: .antigravity)?.options.count ?? 0
                    Text("\(count) selectable models")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if viewModel.antigravitySetupStatus == .installed {
                    Text("Use Test Connection or start an Agent Mode session to complete Google sign-in if needed.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Text("Install the Antigravity CLI, run agy to sign in, then test the connection.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                if viewModel.isAntigravityCLIInstalled {
                    Text("Chat, Oracle and Context Builder use an empty folder. Your Antigravity CLI settings still apply. Global hooks and tools you already allow may run without asking, even if RepoPrompt rejects the response.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if viewModel.isAntigravityRuntimeInstalled {
                    Text("Install and sign in with agy to also use Antigravity in Oracle and Built-in Chat.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                ProviderUsageQuotaSection(provider: .antigravity)
            }
        }
    }

    var devinCard: some View {
        let isInstalled = viewModel.directConnectedCLIProviders.contains(.devin)
        return providerCard(
            title: "Devin CLI",
            subtitle: "Uses the installed `devin acp` runtime for interactive Agent Mode and Oracle.",
            infoURL: "https://docs.devin.ai/cli/acp/zed",
            isConnected: isInstalled,
            isExpanded: $isDevinExpanded
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text(
                    isInstalled
                        ? "Devin owns authentication and internal tools; RepoPrompt controls interactive launch permissions."
                        : "Install and authenticate Devin, then ensure `devin acp` is available."
                )
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                if isInstalled {
                    HStack(spacing: 10) {
                        Button {
                            viewModel.refreshDevinModels(force: true)
                        } label: {
                            if viewModel.isDiscoveringDevinModels {
                                ProgressView().scaleEffect(0.6).frame(height: 16)
                            } else {
                                Label("Refresh Models", systemImage: "arrow.clockwise")
                            }
                        }
                        .disabled(viewModel.isDiscoveringDevinModels)
                        .buttonStyle(CustomButtonStyle())

                        if let message = viewModel.devinModelDiscoveryMessage {
                            Text(message)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    directProviderInlineControls(for: .devin)
                }
            }
        }
    }

    // MARK: - Grok Build Card

    var grokBuildCard: some View {
        providerCard(
            title: "Grok Build (formerly Cursor)",
            subtitle: "Uses the unified Grok Build ACP runtime (`grok agent stdio`) for Agent Mode, Context Builder, and chat — supports both Grok and Cursor accounts/models. RepoPrompt MCP tools are added through the ACP session.",
            infoURL: "https://docs.x.ai/build/overview",
            isConnected: viewModel.directConnectedCLIProviders.contains(.grokBuild),
            isExpanded: $isGrokBuildExpanded
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text("A Grok (xAI) API key saved under Settings → API Providers is also passed to Grok Build for Agent Mode, Context Builder, Oracle and Chat, and model discovery (including Connect), even when you're signed in with `grok login`. Grok chooses which credential each request uses; requests to the xAI API that use the key are billed to the xAI API account.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if viewModel.isGrokBuildConnected {
                    HStack(spacing: 8) {
                        Button(action: { testGrokBuildConnection() }) {
                            if isLoadingGrokBuild {
                                ProgressView()
                                    .scaleEffect(0.6)
                                    .frame(height: 16)
                            } else {
                                Label("Test Connection", systemImage: "antenna.radiowaves.left.and.right")
                            }
                        }
                        .disabled(isLoadingGrokBuild)
                        .buttonStyle(CustomButtonStyle())

                        Spacer()

                        Button(action: { signOutFromGrokBuild() }) {
                            Text("Sign Out")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(CustomButtonStyle())
                    }

                    Text(grokBuildModelSummary)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    directProviderInlineControls(for: .grokBuild)
                } else {
                    HStack(spacing: 10) {
                        Button(action: { testGrokBuildConnection() }) {
                            if isLoadingGrokBuild {
                                ProgressView()
                                    .scaleEffect(0.6)
                                    .frame(height: 16)
                            } else {
                                Label("Connect", systemImage: "link")
                            }
                        }
                        .disabled(isLoadingGrokBuild)
                        .buttonStyle(CustomButtonStyle())

                        if let error = viewModel.grokBuildError, !error.isEmpty {
                            Text(error)
                                .font(.caption)
                                .foregroundColor(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text("Install with `curl -fsSL https://x.ai/cli/unified/install.sh | bash` or `npm i -g @xai-official/grok` (migrating from Cursor CLI? Run `cursor-agent update --channel grok`). Sign in with `grok login` (Cursor or xAI account) or a Grok API key under API Providers.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
    }

    var grokBuildModelSummary: String {
        let count = viewModel.availableGrokBuildModelOptions.count
        return count <= 1
            ? "Using Grok's configured default model; dynamic model discovery will refresh in the background."
            : "\(count) models available (including Default)."
    }

    // MARK: - Cursor CLI (Legacy) / ACP card

    var cursorCard: some View {
        providerCard(
            title: "Cursor CLI (Legacy)",
            subtitle: "Legacy Cursor ACP runtime (`cursor-agent`). Cursor has rebranded and unified into Grok Build.",
            infoURL: "https://docs.x.ai/build/overview",
            isConnected: viewModel.directConnectedCLIProviders.contains(.cursor),
            isExpanded: $isCursorExpanded
        ) {
            VStack(alignment: .leading, spacing: 12) {
                CursorLegacyMigrationBanner()
                if viewModel.isCursorConnected {
                    HStack(spacing: 8) {
                        Button(action: { testCursorConnection() }) {
                            if isLoadingCursor {
                                ProgressView()
                                    .scaleEffect(0.6)
                                    .frame(height: 16)
                            } else {
                                Label("Test Connection", systemImage: "antenna.radiowaves.left.and.right")
                            }
                        }
                        .disabled(isLoadingCursor || viewModel.isDiscoveringCursorModels)
                        .buttonStyle(CustomButtonStyle())

                        Spacer()

                        Button(action: { signOutFromCursor() }) {
                            Text("Sign Out")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(CustomButtonStyle())
                    }

                    HStack(spacing: 10) {
                        Button {
                            viewModel.refreshCursorModels()
                        } label: {
                            if viewModel.isDiscoveringCursorModels {
                                ProgressView().scaleEffect(0.6).frame(height: 16)
                            } else {
                                Label("Refresh Models", systemImage: "arrow.clockwise")
                            }
                        }
                        .disabled(viewModel.isDiscoveringCursorModels || isLoadingCursor)
                        .buttonStyle(CustomButtonStyle())

                        if let message = viewModel.cursorModelDiscoveryMessage {
                            Text(message)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    Text(cursorModelSummary)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    directProviderInlineControls(for: .cursor)
                } else {
                    HStack(spacing: 10) {
                        Button(action: { testCursorConnection() }) {
                            if isLoadingCursor {
                                ProgressView()
                                    .scaleEffect(0.6)
                                    .frame(height: 16)
                            } else {
                                Label("Connect", systemImage: "link")
                            }
                        }
                        .disabled(isLoadingCursor || viewModel.isDiscoveringCursorModels)
                        .buttonStyle(CustomButtonStyle())

                        if let error = viewModel.cursorError, !error.isEmpty {
                            Text(error)
                                .font(.caption)
                                .foregroundColor(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text("Uses Auto by default for Agent Mode and chat. Set CURSOR_API_KEY/CURSOR_AUTH_TOKEN or complete Cursor login if prompted.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
    }

    var cursorModelSummary: String {
        let options = viewModel.availableCursorModelOptions
        let count = options.count
        if count == 0 {
            return "Using Auto fallback; dynamic model discovery will refresh in the background."
        }
        func normalizedCursorModelAlias(_ value: String) -> String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let base = trimmed.firstIndex(of: "[").map { String(trimmed[..<$0]) } ?? trimmed
            return base.replacingOccurrences(of: " ", with: "-")
        }
        let hasComposer2 = options.contains { option in
            normalizedCursorModelAlias(option.rawValue) == AgentModel.cursorComposer2.rawValue
                || normalizedCursorModelAlias(option.displayName) == AgentModel.cursorComposer2.rawValue
        }
        let base = count == 1 ? "1 model available." : "\(count) models available."
        return hasComposer2 ? "\(base) Composer 2 is available when selected." : "\(base) Auto is the built-in fallback."
    }
}

private struct CursorLegacyMigrationBanner: View {
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                .font(.system(size: 13))
                .foregroundColor(.orange)
            Text("Cursor CLI is now Grok Build. Existing Cursor sessions continue to work, but new setups should connect Grok Build above (migrate your CLI with `cursor-agent update --channel grok`, then sign out of legacy Cursor CLI).")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08))
        .cornerRadius(6)
    }
}
