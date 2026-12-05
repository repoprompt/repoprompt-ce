import AppKit
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptProcess
import SwiftUI

extension CLIProvidersSettingsView {
    // MARK: - Actions

    func validateAndSaveZAIKey() {
        isLoadingZAI = true
        Task {
            do {
                let isValid = try await viewModel.validateZAICodingPlanKey()
                await MainActor.run {
                    isLoadingZAI = false
                    if isValid {
                        onAPIKeyUpdated?()
                    } else {
                        alertMessage = "Unable to validate Z.ai Coding Plan. Please check that your key is correct and that your GLM Coding Plan subscription is active."
                        showAlert = true
                    }
                }
            } catch {
                await MainActor.run {
                    isLoadingZAI = false
                    alertMessage = "Error validating Z.ai Coding Plan: \(error.asFriendlyString())"
                    showAlert = true
                }
            }
        }
    }

    func deleteZAIKey() {
        isLoadingZAI = true
        Task {
            do {
                try await viewModel.deleteKey(for: .zAI)
                await MainActor.run {
                    isLoadingZAI = false
                    alertMessage = "Z.ai API key deleted"
                    showAlert = true
                    onAPIKeyUpdated?()
                }
            } catch {
                await MainActor.run {
                    isLoadingZAI = false
                    alertMessage = "Error deleting Z.ai API key: \(error.asFriendlyString())"
                    showAlert = true
                }
            }
        }
    }

    // MARK: - Compatible backend secret actions

    func saveCompatibleBackendSecret(for backendID: ClaudeCodeCompatibleBackendID) {
        let input: String
        switch backendID {
        case .kimi:
            input = kimiSecretInput
        case .custom:
            input = customSecretInput
        case .glmZAI:
            return
        }
        setSavingSpinner(for: backendID, value: true)
        Task {
            do {
                try await viewModel.saveCompatibleBackendSecret(input, for: backendID)
                await MainActor.run {
                    setSavingSpinner(for: backendID, value: false)
                    clearSecretInput(for: backendID)
                    alertMessage = backendSavedAlertMessage(for: backendID)
                    showAlert = true
                    onAPIKeyUpdated?()
                }
            } catch {
                await MainActor.run {
                    setSavingSpinner(for: backendID, value: false)
                    alertMessage = "Error saving API key: \(error.asFriendlyString())"
                    showAlert = true
                }
            }
        }
    }

    func deleteCompatibleBackendSecret(for backendID: ClaudeCodeCompatibleBackendID) {
        setSavingSpinner(for: backendID, value: true)
        Task {
            do {
                try await viewModel.deleteCompatibleBackendSecret(for: backendID)
                await MainActor.run {
                    setSavingSpinner(for: backendID, value: false)
                    clearSecretInput(for: backendID)
                    alertMessage = backendDeletedAlertMessage(for: backendID)
                    showAlert = true
                    onAPIKeyUpdated?()
                }
            } catch {
                await MainActor.run {
                    setSavingSpinner(for: backendID, value: false)
                    alertMessage = "Error deleting API key: \(error.asFriendlyString())"
                    showAlert = true
                }
            }
        }
    }

    func setSavingSpinner(for backendID: ClaudeCodeCompatibleBackendID, value: Bool) {
        switch backendID {
        case .kimi: isSavingKimiSecret = value
        case .custom: isSavingCustomSecret = value
        case .glmZAI: break
        }
    }

    func clearSecretInput(for backendID: ClaudeCodeCompatibleBackendID) {
        switch backendID {
        case .kimi: kimiSecretInput = ""
        case .custom: customSecretInput = ""
        case .glmZAI: break
        }
    }

    func backendSavedAlertMessage(for backendID: ClaudeCodeCompatibleBackendID) -> String {
        switch backendID {
        case .kimi: "Kimi API key saved. CC Moonshot is now available in Agent Mode."
        case .custom: "Custom backend API key saved."
        case .glmZAI: ""
        }
    }

    func backendDeletedAlertMessage(for backendID: ClaudeCodeCompatibleBackendID) -> String {
        switch backendID {
        case .kimi: "Kimi API key deleted."
        case .custom: "Custom backend API key deleted."
        case .glmZAI: ""
        }
    }

    func testCompatibleBackend(_ backendID: ClaudeCodeCompatibleBackendID) {
        guard !testingCompatibleBackends.contains(backendID) else { return }
        testingCompatibleBackends.insert(backendID)
        Task {
            _ = await viewModel.testCompatibleBackendConnection(backendID)
            await MainActor.run {
                testingCompatibleBackends.remove(backendID)
            }
        }
    }

    func testClaudeCodeConnection() {
        isLoadingClaudeCode = true
        Task {
            do {
                let isConnected = try await viewModel.testClaudeCodeConnection()
                await MainActor.run {
                    if isConnected {
                        alertMessage = "Claude Code CLI is connected and ready to use!"
                        showClaudeCodeTraceDump = false
                    } else {
                        alertMessage = viewModel.claudeCodeError ?? "The Claude Code CLI connection check failed."
                        showClaudeCodeTraceDump = viewModel.hasClaudeCodeTrace()
                    }
                    showAlert = true
                    isLoadingClaudeCode = false
                }
            } catch {
                await MainActor.run {
                    alertMessage = viewModel.claudeCodeError ?? "Error connecting to Claude Code CLI: \(error.asFriendlyString())"
                    showClaudeCodeTraceDump = viewModel.hasClaudeCodeTrace()
                    showAlert = true
                    isLoadingClaudeCode = false
                }
            }
        }
    }

    func dumpClaudeTrace() {
        do {
            let url = try viewModel.dumpClaudeCodeTrace()
            alertMessage = "Trace saved to Downloads/\(url.lastPathComponent)."
        } catch let error as CLIProcessLogCollectorError {
            switch error {
            case .noEntries:
                alertMessage = "No trace data is available to export yet."
            case .downloadsDirectoryUnavailable:
                alertMessage = "Unable to locate the Downloads folder."
            }
        } catch {
            alertMessage = "Failed to export trace: \(error.localizedDescription)"
        }
        showClaudeCodeTraceDump = false
        showAlert = true
    }

    func dumpCodexTrace() {
        do {
            let url = try viewModel.dumpCodexTrace()
            alertMessage = "Trace saved to Downloads/\(url.lastPathComponent)."
        } catch let error as CLIProcessLogCollectorError {
            switch error {
            case .noEntries:
                alertMessage = "No trace data is available to export yet."
            case .downloadsDirectoryUnavailable:
                alertMessage = "Unable to locate the Downloads folder."
            }
        } catch {
            alertMessage = "Failed to export trace: \(error.localizedDescription)"
        }
        showCodexTraceDump = false
        showAlert = true
    }

    func signOutFromClaudeCode() {
        Task { await WindowStatesManager.shared.providerQuotaRuntime.claude.invalidate() }
        viewModel.isClaudeCodeConnected = false
        viewModel.claudeCodeError = nil
        UserDefaults.standard.set(false, forKey: "ClaudeCodeConnected")
        NotificationCenter.default.post(name: .claudeCodeConnectionChanged, object: nil, userInfo: ["windowID": windowID])
        alertMessage = "Signed out from Claude Code CLI"
        showClaudeCodeTraceDump = false
        showAlert = true
        onAPIKeyUpdated?()
    }

    func testCodexConnection() {
        isLoadingCodex = true
        Task {
            do {
                let ok = try await viewModel.testCodexConnection()
                await MainActor.run {
                    isLoadingCodex = false
                    if ok {
                        alertMessage = "Codex CLI connected."
                        showCodexTraceDump = false
                    }
                    showAlert = true
                    onAPIKeyUpdated?()
                }
            } catch {
                await MainActor.run {
                    isLoadingCodex = false
                    alertMessage = viewModel.codexError ?? error.asFriendlyString()
                    showCodexTraceDump = viewModel.shouldOfferCodexTraceDump()
                    showAlert = true
                }
            }
        }
    }

    func chooseLocalCodexExecutable() {
        let panel = NSOpenPanel()
        CodexExecutableDetection.configureExecutablePanel(
            panel,
            detected: detectedCodexExecutables ?? [],
            pendingExternalPath: codexRuntimeExecutablePath(codexRuntimePendingSelection)
        )
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setCodexRuntimeSelection(.external(path: url.path))
    }

    func startCodexManagedChatgptLogin() {
        guard activeCodexManagedLoginFlow != .browser else { return }
        let operationID = UUID()
        codexManagedLoginOperationID = operationID
        activeCodexManagedLoginFlow = .browser
        clearCodexManagedDeviceCode()

        Task { @MainActor in
            defer { finishCodexManagedLogin(operationID: operationID) }
            do {
                let ok = try await viewModel.startCodexManagedChatgptLogin { url in
                    guard codexManagedLoginOperationID == operationID else { return }
                    NSWorkspace.shared.open(url)
                }
                guard codexManagedLoginOperationID == operationID else { return }
                if ok {
                    alertMessage = "Codex ChatGPT login completed."
                    showCodexTraceDump = false
                    showAlert = true
                    onAPIKeyUpdated?()
                }
            } catch {
                guard codexManagedLoginOperationID == operationID else { return }
                alertMessage = viewModel.codexError ?? error.asFriendlyString()
                showCodexTraceDump = false
                showAlert = true
            }
        }
    }

    func startCodexManagedChatgptDeviceCodeLogin() {
        guard activeCodexManagedLoginFlow != .deviceCode else { return }
        let operationID = UUID()
        codexManagedLoginOperationID = operationID
        activeCodexManagedLoginFlow = .deviceCode
        clearCodexManagedDeviceCode()

        Task { @MainActor in
            defer { finishCodexManagedLogin(operationID: operationID) }
            do {
                let ok = try await viewModel.startCodexManagedChatgptDeviceCodeLogin { code, shouldOpenVerificationURL in
                    guard codexManagedLoginOperationID == operationID else { return }
                    codexManagedDeviceCode = code
                    if shouldOpenVerificationURL {
                        NSWorkspace.shared.open(code.verificationURL)
                    }
                }
                guard codexManagedLoginOperationID == operationID else { return }
                if ok {
                    alertMessage = "Codex ChatGPT device-code login completed."
                    showCodexTraceDump = false
                    showAlert = true
                    onAPIKeyUpdated?()
                }
            } catch {
                guard codexManagedLoginOperationID == operationID else { return }
                alertMessage = viewModel.codexError ?? error.asFriendlyString()
                showCodexTraceDump = false
                showAlert = true
            }
        }
    }

    func finishCodexManagedLogin(operationID: UUID) {
        guard codexManagedLoginOperationID == operationID else { return }
        codexManagedLoginOperationID = nil
        activeCodexManagedLoginFlow = nil
        clearCodexManagedDeviceCode()
    }

    func clearCodexManagedDeviceCode() {
        codexManagedDeviceCode = nil
        didCopyCodexManagedDeviceCode = false
    }

    func copyCodexManagedDeviceCode(_ code: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        didCopyCodexManagedDeviceCode = true
    }

    func requestCodexSignOutConfirmation() {
        guard viewModel.managedCodexAccount?.isConfirmedManagedAuthentication == true,
              !codexSessionFence.isLogoutInProgress
        else { return }
        showCodexSignOutConfirmation = true
        showAlert = true
    }

    func stopCodexSessionsAndSignOut() {
        guard CodexManagedSignOutConfirmation.shouldProceed(with: .stopSessionsAndSignOut) else { return }
        isSigningOutCodex = true
        Task { @MainActor in
            do {
                try await viewModel.stopCodexSessionsAndSignOut(windowID: windowID)
                isSigningOutCodex = false
                alertMessage = "Signed out from Codex."
                showCodexTraceDump = false
                showAlert = true
                onAPIKeyUpdated?()
            } catch {
                isSigningOutCodex = false
                alertMessage = viewModel.codexError ?? error.asFriendlyString()
                showCodexTraceDump = false
                showAlert = true
            }
        }
    }

    func testOpenCodeConnection() {
        isLoadingOpenCode = true
        Task {
            do {
                let ok = try await viewModel.testOpenCodeConnection()
                await MainActor.run {
                    isLoadingOpenCode = false
                    if ok {
                        let modelSummary = openCodeModelSummary.lowercased()
                        alertMessage = "OpenCode CLI connected. \(modelSummary)"
                        showOpenCodeTraceDump = false
                    }
                    showAlert = true
                    onAPIKeyUpdated?()
                }
            } catch {
                await MainActor.run {
                    isLoadingOpenCode = false
                    alertMessage = viewModel.openCodeError ?? error.asFriendlyString()
                    showOpenCodeTraceDump = viewModel.hasOpenCodeTrace()
                    showAlert = true
                }
            }
        }
    }

    func dumpOpenCodeTrace() {
        do {
            let url = try viewModel.dumpOpenCodeTrace()
            alertMessage = "Trace saved to Downloads/\(url.lastPathComponent)."
        } catch let error as CLIProcessLogCollectorError {
            switch error {
            case .noEntries:
                alertMessage = "No trace data is available to export yet."
            case .downloadsDirectoryUnavailable:
                alertMessage = "Unable to locate the Downloads folder."
            }
        } catch {
            alertMessage = "Failed to export trace: \(error.localizedDescription)"
        }
        showOpenCodeTraceDump = false
        showAlert = true
    }

    func signOutFromOpenCode() {
        viewModel.disconnectOpenCode()
        alertMessage = "Signed out from OpenCode CLI"
        showOpenCodeTraceDump = false
        showAlert = true
        onAPIKeyUpdated?()
    }

    func testCursorConnection() {
        isLoadingCursor = true
        Task {
            do {
                let ok = try await viewModel.testCursorConnection()
                await MainActor.run {
                    isLoadingCursor = false
                    if ok {
                        let modelSummary = cursorModelSummary.lowercased()
                        alertMessage = "Cursor CLI connected. \(modelSummary)"
                        showCursorTraceDump = false
                    }
                    showAlert = true
                    onAPIKeyUpdated?()
                }
            } catch {
                await MainActor.run {
                    isLoadingCursor = false
                    alertMessage = viewModel.cursorError ?? error.asFriendlyString()
                    showCursorTraceDump = viewModel.hasCursorTrace()
                    showAlert = true
                }
            }
        }
    }

    func dumpCursorTrace() {
        do {
            let url = try viewModel.dumpCursorTrace()
            alertMessage = "Trace saved to Downloads/\(url.lastPathComponent)."
        } catch let error as CLIProcessLogCollectorError {
            switch error {
            case .noEntries:
                alertMessage = "No trace data is available to export yet."
            case .downloadsDirectoryUnavailable:
                alertMessage = "Unable to locate the Downloads folder."
            }
        } catch {
            alertMessage = "Failed to export trace: \(error.localizedDescription)"
        }
        showCursorTraceDump = false
        showAlert = true
    }

    func signOutFromCursor() {
        viewModel.disconnectCursor()
        alertMessage = "Signed out from Cursor CLI"
        showCursorTraceDump = false
        showAlert = true
        onAPIKeyUpdated?()
    }

    func testGrokBuildConnection() {
        isLoadingGrokBuild = true
        Task {
            do {
                let ok = try await viewModel.testGrokBuildConnection()
                await MainActor.run {
                    isLoadingGrokBuild = false
                    if ok {
                        alertMessage = "Grok Build connected. \(grokBuildModelSummary.lowercased())"
                        showGrokBuildTraceDump = false
                    }
                    showAlert = true
                    onAPIKeyUpdated?()
                }
            } catch {
                await MainActor.run {
                    isLoadingGrokBuild = false
                    alertMessage = viewModel.grokBuildError ?? error.asFriendlyString()
                    showGrokBuildTraceDump = viewModel.hasGrokBuildTrace()
                    showAlert = true
                }
            }
        }
    }

    func signOutFromGrokBuild() {
        viewModel.disconnectGrokBuild()
        alertMessage = "Signed out from Grok Build"
        showGrokBuildTraceDump = false
        showAlert = true
        onAPIKeyUpdated?()
    }
}
