import AppKit
import Combine
import RepoPromptDesignSystem
import RepoPromptShared
import SwiftUI

struct ChatGPTPluginSettingsView: View {
    let fontPreset: FontScalePreset
    let isReady: Bool

    @State private var confirming = false
    @State private var busy = false
    @State private var installation: ChatGPTPluginInstaller.Installation?
    @State private var desktopLaunch: Date?
    @State private var failure: String?

    private var pluginName: String {
        MCPFilesystemIdentity.current.buildFlavor == .debug ? "RepoPrompt CE Debug" : "RepoPrompt CE"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("ChatGPT desktop", systemImage: "bubble.left.and.text.bubble.right")
                    .font(fontPreset.subHeadlineBoldFont)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("Check") { perform(.check) }
                    .hoverTooltip("Check the plugin files and enabled setting. This does not test an open ChatGPT session.")
                Button(installation == nil ? "Install Plugin…" : "Update Plugin…") { confirming = true }
            }
            .disabled(busy)
            Text("Use \(pluginName) in local ChatGPT chats. Browse open projects, prepare code context and run CE workflows with this app’s enabled MCP tools.")
                .font(fontPreset.captionFont)
                .foregroundStyle(.secondary)
            if !isReady {
                Text("Enable MCP for this window before connecting in ChatGPT.")
                    .font(fontPreset.captionFont)
                    .foregroundStyle(.secondary)
            }
            if let failure {
                Text(failure).font(fontPreset.captionFont).foregroundStyle(.orange).textSelection(.enabled)
            } else if let installation {
                if installation.suggestsRestart(launchedAt: desktopLaunch) {
                    Label("Restart ChatGPT to load the plugin", systemImage: "arrow.clockwise")
                        .font(fontPreset.subHeadlineBoldFont)
                        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { event in
                            guard let app = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                                  app.bundleIdentifier == "com.openai.codex" else { return }
                            refreshDesktopLaunch(excluding: app.processIdentifier)
                        }
                    Text("ChatGPT was open when this copy was installed. Its sidebar may still have the previous tool list. Finish active work, quit ChatGPT with ⌘Q, then reopen it. You can leave RepoPrompt CE open.")
                        .font(fontPreset.captionFont)
                }
                Text("The plugin is enabled and its files match this build. To test the connection, choose \(pluginName) in a new local chat and ask “Open the RepoPrompt workspace.”")
                    .font(fontPreset.captionFont)
                Link("Show Plugin Files", destination: installation.source)
                    .font(fontPreset.captionFont)
            }
            DisclosureGroup("Troubleshoot “Couldn’t display RepoPrompt CE”") {
                Text("Keep this copy of CE open with MCP and bind_context enabled. If ChatGPT was running during setup, quit it with ⌘Q and reopen it. Closing a window or choosing Try again can reuse the same session.")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(fontPreset.captionFont)
        }
        .fixedSize(horizontal: false, vertical: true)
        .alert("Install \(pluginName) in ChatGPT?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Install") { perform(.install) }
        } message: {
            Text("This adds or updates a local marketplace and enables the plugin in your shared ChatGPT and Codex profile. Tool results can include your source code. Enabled tools may edit files or use paid providers. If ChatGPT is open, quit and reopen it after installing.")
        }
    }

    private func refreshDesktopLaunch(excluding terminatedPID: pid_t? = nil) {
        // The plugin-capable ChatGPT desktop app uses the Codex bundle ID.
        desktopLaunch = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex")
            .filter {
                !$0.isTerminated && $0.processIdentifier != terminatedPID
                    && ($0.localizedName == "ChatGPT" || $0.bundleURL?.lastPathComponent == "ChatGPT.app")
            }
            .compactMap(\.launchDate)
            .min()
    }

    private func perform(_ action: ChatGPTPluginInstaller.Action) {
        busy = true
        installation = nil
        failure = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                installation = try await ChatGPTPluginInstaller.desktop.perform(action)
                refreshDesktopLaunch()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
