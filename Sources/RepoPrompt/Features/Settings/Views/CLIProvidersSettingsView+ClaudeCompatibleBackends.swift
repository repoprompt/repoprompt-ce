import AppKit
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptDesignSystem
import RepoPromptProcess
import RepoPromptSettingsUI
import SwiftUI

extension CLIProvidersSettingsView {
    // MARK: - Claude Code-Compatible Backends Section

    // SEARCH-HELPER: Claude Code-Compatible Backends, GLM/Z.ai, Kimi Code, Custom Claude-Compatible,
    // Claude-compatible backend presets, editable slot mappings, no-model backend

    /// Grouped section containing preset-backed cards for GLM/Z.ai and Kimi, plus a single
    /// Custom Claude-compatible backend card. All three share the `claude` binary launcher
    /// prerequisite but use their own backend API keys rather than the Claude account login.
    ///
    /// Visual treatment: wrapped in a subtle container with a left accent bar so the three
    /// nested cards clearly read as sub-providers that hang off the Claude Code CLI card
    /// immediately above. The header shows a compact summary badge (active count, or a
    /// prerequisite warning when the Claude CLI binary is missing).
    var claudeCompatibleBackendsSection: some View {
        let backends: [ClaudeCodeCompatibleBackendID] = [.glmZAI, .kimi, .custom]
        let activeCount = backends.count(where: { viewModel.compatibleBackendIsActive($0) })
        let claudeBinaryPresent = viewModel.isClaudeCodeBinaryPresent || !viewModel.claudeCodeCLIStatus.isKnownMissing

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)
                Text("Claude Code–Compatible Backends")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Spacer()
                claudeCompatibleBackendsStatusBadge(
                    activeCount: activeCount,
                    claudeBinaryPresent: claudeBinaryPresent
                )
            }

            Text("Alternate providers that launch through the `claude` command with their own base URLs and API keys. A Claude account login is not required for these backends.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 8) {
                claudeCompatibleBackendCard(for: .glmZAI, isExpanded: $isClaudeCodeGLMExpanded)
                claudeCompatibleBackendCard(for: .kimi, isExpanded: $isKimiCodeExpanded)
                claudeCompatibleBackendCard(for: .custom, isExpanded: $isCustomCompatibleExpanded)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.secondary.opacity(0.05))
        )
        .overlay(alignment: .leading) {
            // Left accent bar signals that these cards are a sub-group dependent on
            // the Claude Code card above.
            RoundedRectangle(cornerRadius: 1.5)
                .fill(Color.accentColor.opacity(claudeBinaryPresent ? 0.55 : 0.25))
                .frame(width: 3)
                .padding(.vertical, 10)
        }
        .padding(.top, 2)
    }

    @ViewBuilder
    func claudeCompatibleBackendsStatusBadge(
        activeCount: Int,
        claudeBinaryPresent: Bool
    ) -> some View {
        if !claudeBinaryPresent {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                Text("Claude CLI missing")
                    .font(.caption)
            }
            .foregroundColor(.orange)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.orange.opacity(0.12)))
        } else if activeCount > 0 {
            Text("\(activeCount) active")
                .font(.caption)
                .foregroundColor(.green)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.green.opacity(0.12)))
        } else {
            Text("None configured")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.secondary.opacity(0.08)))
        }
    }

    // MARK: - Compatible Backend Card (shared)

    @ViewBuilder
    func claudeCompatibleBackendCard(
        for backendID: ClaudeCodeCompatibleBackendID,
        isExpanded: Binding<Bool>
    ) -> some View {
        let config = viewModel.compatibleBackendConfig(for: backendID)
        let testResult = viewModel.compatibleBackendLastTestResult[backendID]
        let active = testResult?.isSuccess == true
        let disconnectedLabel = viewModel.compatibleBackendStatusLabel(for: backendID)

        providerCard(
            title: claudeCompatibleBackendTitle(for: backendID, config: config),
            subtitle: claudeCompatibleBackendSubtitle(for: backendID, config: config),
            infoURL: claudeCompatibleBackendInfoURL(for: backendID),
            isConnected: active,
            connectedLabel: "Active · Tested",
            disconnectedLabel: disconnectedLabel,
            isExpanded: isExpanded
        ) {
            VStack(alignment: .leading, spacing: 12) {
                claudeCompatibleBackendPrerequisiteRow()

                claudeCompatibleBackendKeySection(for: backendID, config: config)

                claudeCompatibleBackendBehaviorSection(for: backendID, config: config)

                claudeCompatibleBackendTestSection(for: backendID, config: config)

                claudeCompatibleBackendAdvancedDisclosure(for: backendID, config: config)
            }
        }
    }

    func claudeCompatibleBackendTitle(
        for backendID: ClaudeCodeCompatibleBackendID,
        config: ClaudeCodeCompatibleBackendConfig
    ) -> String {
        // Titles follow the configured display name so edits in Advanced are reflected
        // in the card header. Preset cards get a "(via Z.ai)" suffix only when their
        // display name is still the default.
        let name = config.normalizedDisplayName
        switch backendID {
        case .glmZAI:
            return name
        case .kimi:
            return name
        case .custom:
            return name
        }
    }

    func claudeCompatibleBackendSubtitle(
        for backendID: ClaudeCodeCompatibleBackendID,
        config: ClaudeCodeCompatibleBackendConfig
    ) -> String {
        switch backendID {
        case .glmZAI:
            if case let .claudeSlotMapping(mapping) = config.modelBehavior {
                let m = mapping.normalized
                return "Claude Code routed through Z.ai's Anthropic-compatible backend. Haiku → \(m.haiku) · Sonnet → \(m.sonnet) · Opus → \(m.opus)."
            }
            return "Claude Code routed through Z.ai's Anthropic-compatible backend."
        case .kimi:
            return "Claude Code routed through Kimi's coding backend. Kimi manages model selection — RepoPrompt does not pass `--model`."
        case .custom:
            switch config.modelBehavior {
            case .noModel:
                return "Your own Claude-compatible endpoint. No model flag is passed to `claude`."
            case .claudeSlotMapping:
                return "Your own Claude-compatible endpoint, using Claude slot mappings for Haiku / Sonnet / Opus."
            }
        }
    }

    func claudeCompatibleBackendInfoURL(for backendID: ClaudeCodeCompatibleBackendID) -> String {
        switch backendID {
        case .glmZAI:
            "https://z.ai/manage-apikey/apikey-list"
        case .kimi:
            "https://www.kimi.com/code/console"
        case .custom:
            "https://docs.claude.com/en/docs/claude-code/setup"
        }
    }

    func claudeCompatibleBackendPrerequisiteRow() -> some View {
        if viewModel.claudeCodeCLIStatus.isKnownMissing {
            claudeCompatibleBackendPrerequisiteRowContent(
                title: "Claude CLI",
                detail: claudeCodeCLIUnavailableDetail,
                systemImage: "exclamationmark.triangle.fill",
                tint: .orange,
                actionTitle: "Install Claude Code"
            ) {
                openURL("https://docs.claude.com/en/docs/claude-code/setup")
            }
        } else if viewModel.isClaudeCodeAccountAuthorized {
            claudeCompatibleBackendPrerequisiteRowContent(
                title: "Claude CLI",
                detail: "Claude CLI ready. Both this backend and Anthropic Claude models are available.",
                systemImage: "checkmark.circle.fill",
                tint: .green
            )
        } else if viewModel.isClaudeCodeBinaryPresent {
            claudeCompatibleBackendPrerequisiteRowContent(
                title: "Claude CLI",
                detail: "Claude CLI is installed. This backend will run through `claude` with its own API key — a Claude account isn't required.",
                systemImage: "checkmark.circle.fill",
                tint: .green
            )
        } else {
            claudeCompatibleBackendPrerequisiteRowContent(
                title: "Claude CLI",
                detail: "Checking for the `claude` command. Compatible backends only require the binary, not a Claude account login.",
                systemImage: "clock.arrow.circlepath",
                tint: .secondary
            )
        }
    }

    func claudeCompatibleBackendPrerequisiteRowContent(
        title: String,
        detail: String,
        systemImage: String,
        tint: Color,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 12))
                .foregroundColor(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                Text(detail)
                    .font(.caption)
                    .foregroundColor(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle)
                        .font(.caption)
                        .foregroundColor(.blue)
                }
                .buttonStyle(PlainButtonStyle())
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08))
        .cornerRadius(6)
    }

    @ViewBuilder
    func claudeCompatibleBackendTestSection(
        for backendID: ClaudeCodeCompatibleBackendID,
        config: ClaudeCodeCompatibleBackendConfig
    ) -> some View {
        let isTesting = testingCompatibleBackends.contains(backendID)
        let result = viewModel.compatibleBackendLastTestResult[backendID]
        let canAttempt = viewModel.canTestCompatibleBackend(backendID)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button(action: { testCompatibleBackend(backendID) }) {
                    if isTesting {
                        ProgressView()
                            .scaleEffect(0.6)
                            .frame(height: 16)
                    } else {
                        Label("Test Backend", systemImage: "antenna.radiowaves.left.and.right")
                    }
                }
                .disabled(isTesting || !canAttempt)
                .buttonStyle(CustomButtonStyle())

                Spacer()
            }

            if isTesting {
                Text("Routing a minimal message through \(config.normalizedDisplayName)…")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else if let result {
                Label(result.displayMessage, systemImage: resultIcon(for: result))
                    .font(.caption)
                    .foregroundColor(resultTint(for: result))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(
                    canAttempt
                        ? "Tests this backend with the same environment overrides Agent Mode uses. Claude account login is not required."
                        : compatibleBackendTestDisabledReason(for: backendID)
                )
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.05))
        .cornerRadius(6)
    }

    func compatibleBackendTestDisabledReason(for backendID: ClaudeCodeCompatibleBackendID) -> String {
        let config = viewModel.compatibleBackendConfig(for: backendID)
        if backendID == .custom, !config.isEnabled { return "Enable this backend before testing." }
        if viewModel.claudeCodeCLIStatus.isKnownMissing { return "Install Claude Code CLI before testing this backend." }
        if !config.isValid { return "Complete the backend configuration before testing." }
        if !viewModel.compatibleBackendHasSecret(backendID) { return "Save an API key before testing this backend." }
        return "Complete setup before testing this backend."
    }

    func resultIcon(for result: ClaudeCompatibleBackendTestResult) -> String {
        result.isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
    }

    func resultTint(for result: ClaudeCompatibleBackendTestResult) -> Color {
        result.isSuccess ? .green : .red
    }

    // MARK: Key entry section

    @ViewBuilder
    func claudeCompatibleBackendKeySection(
        for backendID: ClaudeCodeCompatibleBackendID,
        config: ClaudeCodeCompatibleBackendConfig
    ) -> some View {
        switch backendID {
        case .glmZAI:
            glmKeySection(config: config)
        case .kimi:
            kimiKeySection(config: config)
        case .custom:
            customKeySection(config: config)
        }
    }

    func glmKeySection(config: ClaudeCodeCompatibleBackendConfig) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: viewModel.isZaiKeyValid ? "checkmark.circle.fill" : "key.fill")
                    .font(.system(size: 12))
                    .foregroundColor(viewModel.isZaiKeyValid ? .green : .secondary)
                Text("Z.ai API Key")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                Spacer()
                if isLoadingZAI {
                    ProgressView()
                        .scaleEffect(0.7)
                        .frame(height: 16)
                } else if viewModel.isZaiKeyValid {
                    Text("Saved")
                        .font(.caption)
                        .foregroundColor(.green)
                }
            }

            Text(
                viewModel.isZaiKeyValid
                    ? "Saved — CC Zai is active in Agent Mode pickers."
                    : "Enter your Z.ai API key to activate CC Zai in Agent Mode."
            )
            .font(.caption)
            .foregroundColor(.primary)
            .fixedSize(horizontal: false, vertical: true)

            SecureField("Enter Z.ai API key", text: $viewModel.zaiApiKey)
                .textFieldStyle(RoundedBorderTextFieldStyle())

            HStack(spacing: 10) {
                Button(action: validateAndSaveZAIKey) {
                    Text(viewModel.isZaiKeyValid ? "Change" : "Validate & Save")
                        .frame(maxWidth: .infinity)
                }
                .disabled(viewModel.zaiApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isLoadingZAI)
                .buttonStyle(CustomButtonStyle())

                Button(action: deleteZAIKey) {
                    Text("Delete")
                        .frame(maxWidth: .infinity)
                }
                // Enabled whenever a stored key exists, regardless of the current editable text buffer.
                .disabled(!viewModel.isZaiKeyValid || isLoadingZAI)
                .buttonStyle(CustomButtonStyle())
            }

            Text("Editing this key also updates the Z.AI API key in API Providers — it's the same secret.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            codingPlanFootnote(
                provider: "Z.ai",
                url: "https://z.ai/subscribe",
                linkLabel: "View Z.ai plans"
            )
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.05))
        .cornerRadius(6)
    }

    func kimiKeySection(config: ClaudeCodeCompatibleBackendConfig) -> some View {
        let hasSecret = viewModel.compatibleBackendHasSecret(.kimi)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: hasSecret ? "checkmark.circle.fill" : "key.fill")
                    .font(.system(size: 12))
                    .foregroundColor(hasSecret ? .green : .secondary)
                Text(keyFieldLabel(for: config.auth))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                Button(action: { openURL("https://www.kimi.com/code/console") }) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(PlainButtonStyle())
                .hoverTooltip("Open the Kimi Code console to create or manage a Kimi API key")
                .accessibilityLabel("Open the Kimi Code console to create or manage a Kimi API key")
                Spacer()
                if isSavingKimiSecret {
                    ProgressView()
                        .scaleEffect(0.7)
                        .frame(height: 16)
                } else if hasSecret {
                    Text("Saved")
                        .font(.caption)
                        .foregroundColor(.green)
                }
            }

            Text(
                hasSecret
                    ? "Saved — CC Moonshot is active in Agent Mode pickers."
                    : "Enter your Kimi API key to activate CC Moonshot in Agent Mode."
            )
            .font(.caption)
            .foregroundColor(.primary)
            .fixedSize(horizontal: false, vertical: true)

            SecureField("Enter Kimi API key", text: $kimiSecretInput)
                .textFieldStyle(RoundedBorderTextFieldStyle())

            HStack(spacing: 10) {
                Button(action: { saveCompatibleBackendSecret(for: .kimi) }) {
                    Text(hasSecret ? "Change" : "Save")
                        .frame(maxWidth: .infinity)
                }
                .disabled(kimiSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSavingKimiSecret)
                .buttonStyle(CustomButtonStyle())

                Button(action: { deleteCompatibleBackendSecret(for: .kimi) }) {
                    Text("Delete")
                        .frame(maxWidth: .infinity)
                }
                .disabled(!hasSecret || isSavingKimiSecret)
                .buttonStyle(CustomButtonStyle())
            }

            codingPlanFootnote(
                provider: "Kimi",
                url: "https://www.kimi.com/membership/pricing?from=kfc_membership_topbar",
                linkLabel: "View Kimi plans"
            )
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.05))
        .cornerRadius(6)
    }

    /// Compact footnote showing that the Claude-compatible backend works with the provider's
    /// coding-plan subscription, with a pricing link. Rendered below the API-key entry row
    /// in both the Kimi and GLM sections.
    ///
    /// SEARCH-HELPER: Kimi coding plan pricing link, Z.ai coding plan pricing link,
    /// Claude-compatible backend subscription footnote
    func codingPlanFootnote(
        provider: String,
        url: String,
        linkLabel: String
    ) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Text("Works with your \(provider) coding-plan subscription.")
                .font(.caption)
                .foregroundColor(.secondary)
            Button(action: { openURL(url) }) {
                HStack(spacing: 3) {
                    Text(linkLabel)
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 9))
                }
                .font(.caption)
                .foregroundColor(.accentColor)
            }
            .buttonStyle(PlainButtonStyle())
            .hoverTooltip("Open \(provider)'s pricing page")
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    func customKeySection(config: ClaudeCodeCompatibleBackendConfig) -> some View {
        let hasSecret = viewModel.compatibleBackendHasSecret(.custom)
        return VStack(alignment: .leading, spacing: 8) {
            // Enable toggle
            Toggle(isOn: Binding(
                get: { viewModel.compatibleBackendConfig(for: .custom).isEnabled },
                set: { newValue in
                    var updated = viewModel.compatibleBackendConfig(for: .custom)
                    updated.isEnabled = newValue
                    viewModel.saveCompatibleBackendConfig(updated)
                }
            )) {
                Text("Enable custom backend")
                    .font(.system(size: 11, weight: .medium))
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            // Display name
            VStack(alignment: .leading, spacing: 4) {
                Text("Display name")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField("CC Custom", text: Binding(
                    get: { viewModel.compatibleBackendConfig(for: .custom).displayName },
                    set: { newValue in
                        var updated = viewModel.compatibleBackendConfig(for: .custom)
                        updated.displayName = newValue
                        viewModel.saveCompatibleBackendConfig(updated)
                    }
                ))
                .textFieldStyle(RoundedBorderTextFieldStyle())
            }

            // Base URL
            VStack(alignment: .leading, spacing: 4) {
                Text("Base URL")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField("https://api.example.com/anthropic", text: Binding(
                    get: { viewModel.compatibleBackendConfig(for: .custom).baseURL },
                    set: { newValue in
                        var updated = viewModel.compatibleBackendConfig(for: .custom)
                        updated.baseURL = newValue
                        viewModel.saveCompatibleBackendConfig(updated)
                    }
                ))
                .textFieldStyle(RoundedBorderTextFieldStyle())
            }

            customBackendLimitField("Request timeout (milliseconds)", keyPath: \.requestTimeoutMilliseconds, isTimeout: true)
            customBackendLimitField("Context window (tokens)", keyPath: \.contextWindowTokens)
            compatibleHTTPConsentView(for: .custom)

            // Auth style picker
            HStack(spacing: 8) {
                Text("Auth header")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Picker("", selection: Binding(
                    get: { viewModel.compatibleBackendConfig(for: .custom).auth },
                    set: { newValue in
                        var updated = viewModel.compatibleBackendConfig(for: .custom)
                        updated.auth = newValue
                        viewModel.saveCompatibleBackendConfig(updated)
                    }
                )) {
                    Text("ANTHROPIC_API_KEY").tag(ClaudeCodeCompatibleBackendConfig.Auth.anthropicAPIKey)
                    Text("ANTHROPIC_AUTH_TOKEN").tag(ClaudeCodeCompatibleBackendConfig.Auth.anthropicAuthToken)
                }
                .pickerStyle(.menu)
                .fixedSize()
                Spacer()
            }

            // API key field
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Image(systemName: hasSecret ? "checkmark.circle.fill" : "key.fill")
                        .font(.system(size: 12))
                        .foregroundColor(hasSecret ? .green : .secondary)
                    Text(keyFieldLabel(for: config.auth))
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    if isSavingCustomSecret {
                        ProgressView()
                            .scaleEffect(0.7)
                            .frame(height: 16)
                    } else if hasSecret {
                        Text("Saved")
                            .font(.caption)
                            .foregroundColor(.green)
                    }
                }

                SecureField("Enter API key", text: $customSecretInput)
                    .textFieldStyle(RoundedBorderTextFieldStyle())

                HStack(spacing: 10) {
                    Button(action: { saveCompatibleBackendSecret(for: .custom) }) {
                        Text(hasSecret ? "Change" : "Save")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(customSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSavingCustomSecret)
                    .buttonStyle(CustomButtonStyle())

                    Button(action: { deleteCompatibleBackendSecret(for: .custom) }) {
                        Text("Delete")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!hasSecret || isSavingCustomSecret)
                    .buttonStyle(CustomButtonStyle())
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.05))
        .cornerRadius(6)
    }

    func keyFieldLabel(for auth: ClaudeCodeCompatibleBackendConfig.Auth) -> String {
        switch auth {
        case .anthropicAPIKey:
            "API Key"
        case .anthropicAuthToken:
            "Auth Token"
        }
    }

    // MARK: Model behavior section

    @ViewBuilder
    func claudeCompatibleBackendBehaviorSection(
        for backendID: ClaudeCodeCompatibleBackendID,
        config: ClaudeCodeCompatibleBackendConfig
    ) -> some View {
        switch backendID {
        case .glmZAI:
            claudeCompatibleSlotMappingEditor(
                backendID: .glmZAI,
                config: config,
                resetTitle: "Reset to GLM defaults"
            )
        case .kimi:
            claudeCompatibleNoModelRow()
        case .custom:
            customBehaviorSection(config: config)
        }
    }

    func claudeCompatibleNoModelRow() -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("Model behavior: No `--model` flag")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                Text("Backend manages model selection. RepoPrompt does not pass a Claude slot or Claude Code effort level.")
                    .font(.caption)
                    .foregroundColor(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.05))
        .cornerRadius(6)
    }

    func customBehaviorSection(config: ClaudeCodeCompatibleBackendConfig) -> some View {
        let behaviorBinding = Binding<CustomBehaviorChoice>(
            get: {
                switch viewModel.compatibleBackendConfig(for: .custom).modelBehavior {
                case .noModel:
                    .noModel
                case .claudeSlotMapping:
                    .claudeSlotMapping
                }
            },
            set: { newValue in
                var updated = viewModel.compatibleBackendConfig(for: .custom)
                switch newValue {
                case .noModel:
                    updated.modelBehavior = .noModel
                case .claudeSlotMapping:
                    if case .claudeSlotMapping = updated.modelBehavior {
                        // keep existing mapping
                    } else {
                        if case let .claudeSlotMapping(preset) = ClaudeCodeCompatibleBackendID.glmZAI.defaultPreset.modelBehavior {
                            updated.modelBehavior = .claudeSlotMapping(preset)
                        } else {
                            updated.modelBehavior = .claudeSlotMapping(
                                .init(haiku: "", sonnet: "", opus: "")
                            )
                        }
                    }
                }
                viewModel.saveCompatibleBackendConfig(updated)
            }
        )

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Model behavior")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                Picker("", selection: behaviorBinding) {
                    Text("No model flag").tag(CustomBehaviorChoice.noModel)
                    Text("Claude slot mappings").tag(CustomBehaviorChoice.claudeSlotMapping)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                Spacer()
            }

            switch config.modelBehavior {
            case .noModel:
                claudeCompatibleNoModelRow()
            case .claudeSlotMapping:
                claudeCompatibleSlotMappingEditor(
                    backendID: .custom,
                    config: config,
                    resetTitle: "Reset custom backend"
                )
            }
        }
    }

    private enum CustomBehaviorChoice: Hashable {
        case noModel
        case claudeSlotMapping
    }

    func claudeCompatibleSlotMappingEditor(
        backendID: ClaudeCodeCompatibleBackendID,
        config: ClaudeCodeCompatibleBackendConfig,
        resetTitle: String
    ) -> some View {
        let mapping: ClaudeCodeCompatibleBackendConfig.ClaudeSlotMapping = {
            if case let .claudeSlotMapping(existing) = config.modelBehavior {
                return existing
            }
            if case let .claudeSlotMapping(preset) = ClaudeCodeCompatibleBackendID.glmZAI.defaultPreset.modelBehavior {
                return preset
            }
            return .init(haiku: "", sonnet: "", opus: "")
        }()

        func updateSlot(_ slot: ClaudeSlot, value: String) {
            var updated = viewModel.compatibleBackendConfig(for: backendID)
            var editableMapping: ClaudeCodeCompatibleBackendConfig.ClaudeSlotMapping = {
                if case let .claudeSlotMapping(current) = updated.modelBehavior { return current }
                return mapping
            }()
            switch slot {
            case .haiku: editableMapping.haiku = value
            case .sonnet: editableMapping.sonnet = value
            case .opus: editableMapping.opus = value
            }
            updated.modelBehavior = .claudeSlotMapping(editableMapping)
            viewModel.saveCompatibleBackendConfig(updated)
        }

        let haikuEmpty = mapping.haiku.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let sonnetEmpty = mapping.sonnet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let opusEmpty = mapping.opus.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                Text("Claude slot → Backend model ID")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                Spacer()
            }

            slotEditorRow(label: "Haiku", value: Binding(
                get: { mapping.haiku },
                set: { updateSlot(.haiku, value: $0) }
            ), isEmpty: haikuEmpty, placeholder: "e.g. glm-4.5-air")

            slotEditorRow(label: "Sonnet", value: Binding(
                get: { mapping.sonnet },
                set: { updateSlot(.sonnet, value: $0) }
            ), isEmpty: sonnetEmpty, placeholder: "e.g. glm-5.2[1m]")

            slotEditorRow(label: "Opus", value: Binding(
                get: { mapping.opus },
                set: { updateSlot(.opus, value: $0) }
            ), isEmpty: opusEmpty, placeholder: "e.g. glm-5.2[1m]")

            if haikuEmpty || sonnetEmpty || opusEmpty {
                Text("All three slots must be filled for the backend to launch.")
                    .font(.caption)
                    .foregroundColor(.red)
            }

            HStack {
                Button(action: { viewModel.resetCompatibleBackendPreset(backendID) }) {
                    Text(resetTitle)
                }
                .buttonStyle(CustomButtonStyle())
                Spacer()
            }

            Text("RepoPrompt passes the selected Claude slot to `claude`; these env vars tell the backend which model each slot should use.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.05))
        .cornerRadius(6)
    }

    private enum ClaudeSlot {
        case haiku, sonnet, opus
    }

    func slotEditorRow(
        label: String,
        value: Binding<String>,
        isEmpty: Bool,
        placeholder: String
    ) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .frame(width: 56, alignment: .leading)
                .foregroundColor(.primary)
            TextField(placeholder, text: value)
                .textFieldStyle(RoundedBorderTextFieldStyle())
            if isEmpty {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundColor(.red)
                    .font(.system(size: 11))
            }
        }
    }

    func customBackendLimitField(
        _ title: String,
        keyPath: WritableKeyPath<ClaudeCodeCompatibleBackendConfig, Int?>,
        isTimeout: Bool = false
    ) -> some View {
        CompatibleBackendLimitField(title: title, isTimeout: isTimeout, value: Binding(
            get: { viewModel.compatibleBackendConfig(for: .custom)[keyPath: keyPath] },
            set: { value in
                var config = viewModel.compatibleBackendConfig(for: .custom)
                config[keyPath: keyPath] = value
                viewModel.saveCompatibleBackendConfig(config)
            }
        ))
    }

    // MARK: Advanced disclosure (base URL + auth style) for presets

    @ViewBuilder
    func claudeCompatibleBackendAdvancedDisclosure(
        for backendID: ClaudeCodeCompatibleBackendID,
        config: ClaudeCodeCompatibleBackendConfig
    ) -> some View {
        switch backendID {
        case .glmZAI:
            claudeCompatibleAdvancedBlock(
                backendID: .glmZAI,
                isExpanded: $isGLMAdvancedExpanded,
                config: config
            )
        case .kimi:
            claudeCompatibleAdvancedBlock(
                backendID: .kimi,
                isExpanded: $isKimiAdvancedExpanded,
                config: config
            )
        case .custom:
            EmptyView() // custom backend already exposes base URL and auth style up top.
        }
    }

    func claudeCompatibleAdvancedBlock(
        backendID: ClaudeCodeCompatibleBackendID,
        isExpanded: Binding<Bool>,
        config: ClaudeCodeCompatibleBackendConfig
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded.wrappedValue.toggle()
                }
            }) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary)
                        .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                    Text("Advanced")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())

            if isExpanded.wrappedValue {
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Display name")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField(backendID.defaultDisplayName, text: Binding(
                            get: { viewModel.compatibleBackendConfig(for: backendID).displayName },
                            set: { newValue in
                                var updated = viewModel.compatibleBackendConfig(for: backendID)
                                updated.displayName = newValue
                                viewModel.saveCompatibleBackendConfig(updated)
                            }
                        ))
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Base URL")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField(backendID.defaultPreset.baseURL, text: Binding(
                            get: { viewModel.compatibleBackendConfig(for: backendID).baseURL },
                            set: { newValue in
                                var updated = viewModel.compatibleBackendConfig(for: backendID)
                                updated.baseURL = newValue
                                viewModel.saveCompatibleBackendConfig(updated)
                            }
                        ))
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                    }

                    compatibleHTTPConsentView(for: backendID)

                    HStack(spacing: 8) {
                        Text("Auth header")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Picker("", selection: Binding(
                            get: { viewModel.compatibleBackendConfig(for: backendID).auth },
                            set: { newValue in
                                var updated = viewModel.compatibleBackendConfig(for: backendID)
                                updated.auth = newValue
                                viewModel.saveCompatibleBackendConfig(updated)
                            }
                        )) {
                            Text("ANTHROPIC_API_KEY").tag(ClaudeCodeCompatibleBackendConfig.Auth.anthropicAPIKey)
                            Text("ANTHROPIC_AUTH_TOKEN").tag(ClaudeCodeCompatibleBackendConfig.Auth.anthropicAuthToken)
                        }
                        .pickerStyle(.menu)
                        .fixedSize()
                        Spacer()
                    }

                    HStack {
                        Button(action: { viewModel.resetCompatibleBackendPreset(backendID) }) {
                            Text("Reset to defaults")
                        }
                        .buttonStyle(CustomButtonStyle())
                        Spacer()
                    }
                }
                .padding(.top, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    var claudeCodePromptSettingsDisclosure: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Tappable header
            Button(action: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isClaudePromptSettingsExpanded.toggle()
                }
            }) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary)
                        .rotationEffect(.degrees(isClaudePromptSettingsExpanded ? 90 : 0))
                    Text("Advanced")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())

            if isClaudePromptSettingsExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Sys Prompt Packaging")
                            .font(.caption)
                        Picker("", selection: Binding(
                            get: { claudeNativePromptMode },
                            set: { newValue in
                                claudeNativePromptMode = newValue
                                permissionsOwner.model.applyClaudeToolSettingMutation(
                                    .agentModePromptDelivery(delivery: newValue)
                                )
                            }
                        )) {
                            ForEach(ClaudeAgentToolPreferences.AgentModePromptDelivery.allCases, id: \.rawValue) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.menu)
                        .fixedSize()

                        Spacer()
                    }

                    Text(claudeNativePromptMode.detailText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

private struct CompatibleBackendLimitField: View {
    let title: String
    let isTimeout: Bool
    @Binding var value: Int?
    @State private var input = ""

    private var trimmedInput: String {
        input.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var allowedRange: ClosedRange<Int> {
        isTimeout ? ClaudeCompatibleBackendLimits.requestTimeoutMilliseconds : ClaudeCompatibleBackendLimits.contextWindowTokens
    }

    private var isValid: Bool {
        trimmedInput.isEmpty || Int(trimmedInput).map(allowedRange.contains) == true
    }

    private var helpText: String {
        guard isValid else {
            return isTimeout
                ? "Enter 1000–2147483647 milliseconds. For 10 minutes enter 600000, not 600. Change not saved."
                : "Enter 1–2147483647 tokens. Change not saved."
        }
        if isTimeout {
            return "Default: 600000 ms (10 min). Values are milliseconds, not seconds. Applies to new launches."
        }
        return "Default for unrecognized IDs: 200K tokens. One window applies to all three slots on new launches. IDs with [1m], bare claude- names, and recognized Claude models follow Claude Code’s own window rules."
    }

    private var unusualWindow: Bool {
        guard !isTimeout, let window = Int(trimmedInput), isValid else { return false }
        return !(4096 ... 1_000_000).contains(window)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
            TextField(isTimeout ? "600000 ms (10 min)" : "200000 tokens (200K)", text: $input)
                .textFieldStyle(RoundedBorderTextFieldStyle())
                .onAppear { input = value.map(String.init) ?? "" }
                .onChange(of: input) { _, _ in
                    guard isValid else { return }
                    value = Int(trimmedInput)
                }
                .onChange(of: value) { _, newValue in
                    input = newValue.map(String.init) ?? ""
                }
            Text(helpText + " Leave blank to use the default.")
                .font(.caption)
                .foregroundColor(isValid ? .secondary : .red)
                .fixedSize(horizontal: false, vertical: true)
            if unusualWindow {
                Text("Outside the typical 4K–1M range; verify the server’s real context limit. This does not set an auto-compaction threshold.")
                    .font(.caption)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
