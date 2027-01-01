import AppKit
import Observation
import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptProviderQuota
import RepoPromptSettingsCore
import RepoPromptSettingsUI
import SwiftUI

// SEARCH-HELPER: provider usage limits settings UI, account quota section, observe-only,
// usage limits master toggle, Claude setup, Codex usage source
//
// One generic, observe-only plan-usage surface shared by every first-party provider card.
//
// Usage display and automatic refresh across Codex, Claude, and Google Antigravity are
// controlled by the single "Show usage limits when available" switch in Agent Mode › Overview.
// Claude keeps a one-time Terminal setup helper if Claude asks for folder trust or sign-in.
//
// The view body never switches on provider: per-provider copy is resolved once into a
// `ProviderUsageSectionConfiguration`. Account-scoped plan usage is deliberately not mixed
// with per-session context-window usage.

enum ProviderQuotaSettingsTarget: Hashable {
    case codex
    case claude
    case antigravity

    /// Only providers with a first-party quota source are eligible.
    init?(agent: AgentProviderKind) {
        switch agent {
        case .codexExec: self = .codex
        case .claudeCode: self = .claude
        case .antigravity: self = .antigravity
        default: return nil
        }
    }
}

// MARK: - Pure configuration primitives (unit-tested)

/// Everything provider-specific the generic section needs, resolved once.
struct ProviderUsageSectionConfiguration {
    let displayName: String
    /// One sentence shown in Details, e.g. where readings come from.
    let sourceSentence: String
    let detailLines: [String]
    /// Optional diagnostics-only toggle rendered inside Details.
    let diagnosticsToggle: ProviderUsageDiagnosticsToggle?
    var prepareSetup: (@MainActor () async throws -> URL)?
    var completeSetup: (@MainActor () async throws -> Void)?

    static let observeOnlyLine = "Read-only plan limits. Used by Usage Balancing only when you turn it on."
}

struct ProviderUsageDiagnosticsToggle {
    let title: String
    let isOn: Binding<Bool>
}

/// User-confirmed setup only. Preparing files is not collection and cannot certify readiness.
@MainActor
@Observable
final class ClaudeUsageSetupAction {
    var script: URL?
    var error: String?
    private(set) var isOpening = false

    var manualCommand: String? {
        script.map { "/bin/zsh '" + $0.path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    }

    func open(
        prepare: @MainActor () async throws -> URL,
        launch: @MainActor (URL) async throws -> Void = { script in
            guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
                throw NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError, userInfo: [NSLocalizedDescriptionKey: "Terminal.app could not be found. Open another terminal and run the setup command below."])
            }
            _ = try await NSWorkspace.shared.open([script], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
        }
    ) async {
        guard !isOpening else { return }
        isOpening = true
        script = nil
        error = nil
        defer { isOpening = false }
        do {
            script = try await prepare()
        } catch {
            self.error = (error as? ProviderQuotaReadError)?.message ?? "Could not prepare Claude setup: \(error.localizedDescription)"
            return
        }
        guard let script else { return }
        do { try await launch(script) }
        catch { self.error = "Terminal could not open Claude setup: \(error.localizedDescription)" }
    }
}

// MARK: - Section

struct ProviderUsageQuotaSection: View {
    enum Style {
        /// Full card section in Settings › CLI Providers.
        case settings
        /// Agent Mode pill popover: rows, Refresh, and a link to Settings only.
        case popover
    }

    let provider: ProviderQuotaSettingsTarget
    let style: Style
    var openSettings: (() -> Void)?

    @State private var surfaceID = UUID()
    @State private var claudeProfileID: String?
    @State private var showsDetails = false
    @State private var showsSetup = false
    @State private var setup = ClaudeUsageSetupAction()
    private let store: ProviderQuotaUIStore
    private let settingsStore = GlobalSettingsStore.shared

    @MainActor
    init(
        provider: ProviderQuotaSettingsTarget = .codex,
        style: Style = .settings,
        store: ProviderQuotaUIStore? = nil,
        openSettings: (() -> Void)? = nil
    ) {
        self.provider = provider
        self.style = style
        self.openSettings = openSettings
        let resolvedStore: ProviderQuotaUIStore
        if let store {
            resolvedStore = store
        } else {
            guard let runtime = SettingsProviderRuntimeAccess.quota else {
                preconditionFailure("SettingsProviderRuntimeAccess must be wired before presenting ProviderUsageQuotaSection without an explicit store")
            }
            resolvedStore = switch provider {
            case .codex: runtime.codexQuotaUI
            case .claude: runtime.claudeQuotaUI
            case .antigravity: runtime.antigravityQuotaUI
            }
        }
        self.store = resolvedStore
    }

    var body: some View {
        let configuration = makeConfiguration()
        VStack(alignment: .leading, spacing: 8) {
            if setup.isOpening {
                HStack { ProgressView().controlSize(.small)
                    Text("Preparing Claude setup…").font(.caption)
                }
            }
            if style == .settings {
                Text("Plan usage")
                    .font(.system(size: 11, weight: .semibold))
            }

            if !settingsStore.usageLimitsDisplayEnabled() {
                Text("Usage limits are hidden. Turn on “Show usage limits when available” in Agent Mode › Overview.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if style == .popover, let openSettings {
                    Button("Usage settings…", action: openSettings)
                        .buttonStyle(.link)
                        .font(.caption)
                }
            } else {
                readings
                if style == .settings, setup.script != nil, let completeSetup = configuration.completeSetup {
                    Button("Open Claude setup…") { showsSetup = true }
                        .buttonStyle(CustomButtonStyle())
                        .font(.caption)
                    Text("Approve folder trust or sign in in Claude, then quit Claude and check usage here.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Check usage after setup") {
                        Task { @MainActor in
                            do {
                                try await completeSetup()
                                setup.script = nil
                            } catch {
                                setup.script = nil
                                setup.error = (error as? ProviderQuotaReadError)?.message ?? "Could not check Claude usage: \(error.localizedDescription)"
                            }
                        }
                    }
                    .buttonStyle(CustomButtonStyle())
                    .font(.caption)
                } else if style == .settings, configuration.prepareSetup != nil, offersSetup {
                    Text("If Claude needs folder trust or sign-in, finish setup once, then check usage here.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button { showsSetup = true } label: {
                        Label("Finish Claude setup…", systemImage: "arrow.up.forward.app")
                    }
                    .buttonStyle(CustomButtonStyle())
                    .font(.caption)
                }
                footer(configuration: configuration)
            }
            if style == .settings, let diagnostics = configuration.diagnosticsToggle {
                Toggle(diagnostics.title, isOn: diagnostics.isOn)
                    .toggleStyle(.checkbox)
                    .font(.caption)
            }
        }
        .onAppear {
            if provider == .claude {
                // Resolved once per appearance, never from the body.
                claudeProfileID = SettingsProviderRuntimeAccess.claudeUsage?.currentClaudeUsageProfileID
            }
            store.activate(surfaceID: surfaceID)
        }
        .onDisappear { store.deactivate(surfaceID: surfaceID) }
        .confirmationDialog("Set up Claude usage?", isPresented: $showsSetup, titleVisibility: .visible) {
            Button("Open Terminal") { openSetup(configuration: configuration) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This one-time setup opens Claude Code in Terminal so you can approve its helper folder or sign in. Quit Claude when ready, then click Check usage after setup here. RepoPrompt will not accept prompts or send a model message for you.")
        }
        .sheet(isPresented: Binding(get: { setup.error != nil }, set: { if !$0 { setup.error = nil } })) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Claude usage setup").font(.headline)
                Text(setup.error ?? "").textSelection(.enabled)
                if let command = setup.manualCommand {
                    Text("Open Terminal and run this command:")
                    Text(command).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    Button("Copy setup command") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                    }
                    Text("Approve the helper folder or sign in yourself. Do not send a model message. Quit Claude with /exit or Ctrl-C twice, then click Check usage after setup here.")
                } else {
                    Text("Check that Claude Code is installed and available on PATH (or in ~/.local/bin). Check that usage limits are on in Agent Mode → Overview, then try setup again.")
                }
                Button("Done") { setup.error = nil }
            }
            .padding(20)
            .frame(width: 520)
        }
    }

    private var offersSetup: Bool {
        switch store.state {
        case .hidden, .idle, .unavailable: true
        case .loading, .loaded: false
        }
    }

    @MainActor
    private func openSetup(configuration: ProviderUsageSectionConfiguration) {
        guard let prepare = configuration.prepareSetup else { return }
        Task { await setup.open(prepare: prepare) }
    }

    // MARK: Configuration (the only provider-specific code)

    @MainActor
    private func makeConfiguration() -> ProviderUsageSectionConfiguration {
        switch provider {
        case .codex:
            return ProviderUsageSectionConfiguration(
                displayName: "Codex",
                sourceSentence: "Reads your Codex plan limits from the Codex app server.",
                detailLines: ["Updates automatically from the app server while usage is visible in the active app, after completed turns, and when you press Refresh."],
                diagnosticsToggle: nil
            )
        case .antigravity:
            return ProviderUsageSectionConfiguration(
                displayName: "Google Antigravity",
                sourceSentence: "Reads your Google Antigravity plan limits through agy usage --json.",
                detailLines: [
                    "Refreshes automatically while usage is visible in the active app (about every 10 minutes), after completed turns, and when you press Refresh. Pauses while the app is in the background.",
                    "Requires agy 1.5.22 or newer and a Google sign-in in the CLI. Managed ACP alone cannot supply these limits.",
                    "These readings are for the CLI’s account, which may differ from your Agent Mode account. Percentages and reset times are kept in memory until you turn off usage limits or quit."
                ],
                diagnosticsToggle: nil
            )
        case .claude:
            var lines = [
                "Refreshes automatically while usage is visible in the active app (about every 10 minutes), after completed turns, and when you press Refresh. Pauses while the app is in the background.",
                "Cached readings may be older than your current usage. Account identity is not verified.",
                "If Claude asks for helper-folder trust or sign-in, use Open Claude setup. Claude may retain its own normal session bookkeeping."
            ]
            if let claudeProfileID, !claudeProfileID.isEmpty {
                lines.append("Profile: \((claudeProfileID as NSString).abbreviatingWithTildeInPath)")
            }
            return ProviderUsageSectionConfiguration(
                displayName: "Claude",
                sourceSentence: "Reads your Claude plan limits through Claude Code’s /usage command.",
                detailLines: lines,
                diagnosticsToggle: ProviderUsageDiagnosticsToggle(
                    title: "Record Claude rate-limit events even when usage limits are off (diagnostics)",
                    isOn: Binding(
                        get: { settingsStore.claudeUsageQuotaEnabled() },
                        set: { enabled in
                            settingsStore.setClaudeUsageQuotaEnabled(enabled)
                            ClaudeUsageQuotaRuntimeBridge.applyEnabled(enabled)
                        }
                    )
                ),
                prepareSetup: {
                    guard let runtime = SettingsProviderRuntimeAccess.claudeUsage else {
                        throw ProviderQuotaReadError.needsConsent
                    }
                    return try await runtime.prepareClaudeUsageSetup()
                },
                completeSetup: {
                    guard let runtime = SettingsProviderRuntimeAccess.claudeUsage else {
                        throw ProviderQuotaReadError.needsConsent
                    }
                    try await runtime.completeClaudeUsageSetup()
                }
            )
        }
    }

    // MARK: Readings

    @ViewBuilder
    private var readings: some View {
        switch store.state {
        case .hidden:
            EmptyView()

        case let .idle(message), let .unavailable(message):
            // Never a zero, never an empty bar.
            Text(message)
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

        case .loading:
            HStack(spacing: 6) {
                ProgressView()
                    .scaleEffect(0.5)
                    .frame(height: 12)
                Text("Loading…")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

        case let .loaded(sections, footnote, accountNotice):
            VStack(alignment: .leading, spacing: 10) {
                if let accountNotice {
                    Label(accountNotice, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                ForEach(sections) { section in
                    ProviderQuotaBucketView(section: section, showsTitle: provider == .antigravity || sections.count > 1)
                }

                if let footnote {
                    Text(footnote)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: Footer: Refresh + Details

    @ViewBuilder
    private func footer(configuration: ProviderUsageSectionConfiguration) -> some View {
        HStack(spacing: 10) {
            Button(action: { store.refresh() }) {
                if store.isRefreshing {
                    ProgressView()
                        .scaleEffect(0.5)
                        .frame(height: 12)
                } else {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
            }
            .disabled(store.isRefreshing || store.state == .hidden)
            .buttonStyle(CustomButtonStyle())

            Spacer(minLength: 8)

            if style == .settings {
                Button(showsDetails ? "Hide details" : "Details") { showsDetails.toggle() }
                    .buttonStyle(.link)
                    .font(.caption)
            } else if let openSettings {
                Button("Usage settings…", action: openSettings)
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }

        if style == .settings, showsDetails {
            details(configuration: configuration)
        }
    }

    private func details(configuration: ProviderUsageSectionConfiguration) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(configuration.sourceSentence + " " + ProviderUsageSectionConfiguration.observeOnlyLine)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(configuration.detailLines, id: \.self) { line in
                Text(line).fixedSize(horizontal: false, vertical: true)
            }
            if configuration.prepareSetup != nil {
                Button("Open Claude setup…") { showsSetup = true }
                    .buttonStyle(CustomButtonStyle())
            }
        }
        .font(.caption2)
        .foregroundColor(.secondary)
        .padding(.leading, 2)
    }
}

// MARK: - Shared row views (Settings and Agent Mode popover)

struct ProviderQuotaBucketView: View {
    let section: ProviderQuotaBucketSection
    /// A single account-wide bucket needs no extra heading under "Plan usage".
    let showsTitle: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if showsTitle || section.statusText != nil {
                HStack(spacing: 6) {
                    if showsTitle {
                        Text(section.title)
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundColor(.primary)
                    }
                    // Bucket-level status accompanies the real per-window figures rather than
                    // overwriting them.
                    if let statusText = section.statusText {
                        Text(statusText)
                            .font(.caption2)
                            .foregroundColor(.orange)
                    }
                }
            }

            ForEach(section.rows) { row in
                ProviderQuotaWindowRowView(row: row)
            }
        }
    }
}

struct ProviderQuotaWindowRowView: View {
    let row: ProviderQuotaWindowRow

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(row.title)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer(minLength: 8)
                // The printed figure is never clamped, even above a declared bound.
                Text(row.valueText)
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundColor(row.isReached ? .orange : .primary)
            }

            // A bar is drawn only when there is a real value; the bar clamps, the text does not.
            if let barFraction = row.barFraction {
                ProgressView(value: barFraction)
                    .progressViewStyle(.linear)
                    .tint(row.isReached ? .orange : .accentColor)
                    .frame(height: 3)
            }

            if let detailText = row.detailText {
                Text(detailText)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }
}
