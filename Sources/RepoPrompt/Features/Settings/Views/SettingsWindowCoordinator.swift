import AppKit
import Combine
import Observation
import RepoPromptDesignSystem
import SwiftUI

@MainActor
@Observable
final class SettingsWindowModel {
    var selectedTab: SettingsTab {
        didSet {
            if selectedTab != oldValue {
                onSelectedTabChanged?(selectedTab)
            }
        }
    }

    @ObservationIgnored var onSelectedTabChanged: ((SettingsTab) -> Void)?

    init(selectedTab: SettingsTab = .appearance) {
        self.selectedTab = selectedTab
    }
}

/// Owns the dedicated Settings `NSWindow`, keeps its title in sync with the
/// active tab, and persists its size/position between launches.
///
/// The window is modeless, resizable, and close-only (no minimize, no zoom
/// button via `.miniaturizable`). Close semantics follow standard macOS: the
/// title-bar close button and Cmd-W dismiss the window; Escape is intentionally
/// not wired to close, so focused controls can keep using Escape as a standard
/// cancel key.
///
/// SEARCH-HELPER: Settings window, Settings NSWindow, Settings window title,
/// Settings window autosave, modeless settings, dedicated settings window.
@MainActor
@Observable
final class SettingsWindowCoordinator: NSObject, NSWindowDelegate {
    enum AgentDecisionsSection: String, Equatable {
        case modelRouter
        case autoEffort
        case usageBalancing
    }

    struct AgentDecisionsSectionRequest: Equatable {
        let section: AgentDecisionsSection
        let token = UUID()
    }

    static let shared = SettingsWindowCoordinator()

    /// Key used to persist the window frame between launches via
    /// `setFrameAutosaveName(_:)`.
    private static let frameAutosaveName = "RepoPrompt.SettingsWindow"

    /// Default content size used for first-open (or when no saved frame
    /// exists). Tuned so the sidebar plus a ~560pt readable detail column fit
    /// without horizontal cramping, matching the window polish in
    /// `docs/research/macos-settings-window-ux-best-practices-2026-04-18.md`.
    private static let defaultContentSize = NSSize(width: 960, height: 700)
    private static func defaultContentSize(for preset: FontScalePreset) -> NSSize {
        NSSize(
            width: preset.scaledClamped(defaultContentSize.width, max: 1180),
            height: preset.scaledClamped(defaultContentSize.height, max: 820)
        )
    }

    /// Minimum content size. Large enough that the sidebar search, section
    /// expansion, and Agent Permissions content (including the segmented
    /// scope picker) remain usable without content clipping.
    private static let minContentSize = NSSize(width: 860, height: 620)
    private static func minContentSize(for preset: FontScalePreset) -> NSSize {
        NSSize(
            width: preset.scaledClamped(minContentSize.width, max: 1040),
            height: preset.scaledClamped(minContentSize.height, max: 760)
        )
    }

    private(set) var pendingAgentDecisionsSectionRequest: AgentDecisionsSectionRequest?
    @ObservationIgnored private var windowController: NSWindowController?
    @ObservationIgnored private var hostingController: NSHostingController<SettingsWindowRootView>?
    @ObservationIgnored private var model: SettingsWindowModel?
    @ObservationIgnored private weak var targetedWindowState: WindowState?
    @ObservationIgnored private var cancellables: Set<AnyCancellable> = []

    override private init() {}

    func open(windowState: WindowState, selectedTab: SettingsTab? = nil) {
        let model = ensureModel(selectedTab: selectedTab)
        targetedWindowState = windowState

        let rootView = SettingsWindowRootView(
            model: model,
            windowState: windowState
        )

        if let hostingController, let windowController {
            hostingController.rootView = rootView
            // Directly refresh the title — `onSelectedTabChanged` will also
            // fire when the tab actually changes, but an explicit retarget
            // might reuse the same tab and we still want the window chrome to
            // match the freshly targeted state.
            if let window = windowController.window {
                updateTitle(for: window, using: model.selectedTab)
            }
            show(windowController: windowController)
            return
        }

        let hostingController = Self.makeHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hostingController)
        window.styleMask = [.titled, .closable, .resizable]
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenNone)
        window.animationBehavior = .documentWindow
        window.delegate = self

        // Apply a sensible default size before attempting to restore a saved
        // frame; `setFrameAutosaveName(_:)` overwrites this when a frame has
        // been persisted for the autosave key.
        let fontPreset = FontScaleManager.shared.preset
        window.setContentSize(Self.defaultContentSize(for: fontPreset))
        window.contentMinSize = Self.minContentSize(for: fontPreset)
        window.center()
        window.setFrameAutosaveName(Self.frameAutosaveName)

        updateTitle(for: window, using: model.selectedTab)

        let windowController = NSWindowController(window: window)
        self.hostingController = hostingController
        self.windowController = windowController

        // Keep the window title in sync with the active tab, mirroring the
        // macOS Settings / System Settings convention where the chrome
        // reflects the current pane.
        model.onSelectedTabChanged = { [weak self, weak window] tab in
            DispatchQueue.main.async {
                guard let self, let window else { return }
                self.updateTitle(for: window, using: tab)
            }
        }

        FontScaleManager.shared.presetChanges
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak window] preset in
                guard let window else { return }
                Self.updateWindowSizing(window, preset: preset)
            }
            .store(in: &cancellables)

        show(windowController: windowController)
    }

    func retarget(windowState: WindowState, selectedTab: SettingsTab) {
        open(windowState: windowState, selectedTab: selectedTab)
    }

    /// Opens or retargets the Settings window before publishing section intent.
    /// An already-mounted router view observes the token change; a cold-mounted
    /// view reads the retained request when it enters the hierarchy.
    func openAgentDecisions(windowState: WindowState, section: AgentDecisionsSection) {
        open(windowState: windowState, selectedTab: .modelRouter)
        publishAgentDecisionsSectionRequest(section)
    }

    /// Kept as a separate seam for focused request/consume regression coverage.
    /// Deep-link callers must use `openAgentDecisions(windowState:section:)` so
    /// window filtering and retargeting happen before publication.
    func publishAgentDecisionsSectionRequest(_ section: AgentDecisionsSection) {
        pendingAgentDecisionsSectionRequest = AgentDecisionsSectionRequest(section: section)
    }

    func consumeAgentDecisionsSectionRequest(token: UUID) -> AgentDecisionsSection? {
        guard pendingAgentDecisionsSectionRequest?.token == token else { return nil }
        let section = pendingAgentDecisionsSectionRequest?.section
        pendingAgentDecisionsSectionRequest = nil
        return section
    }

    func closeIfTargeting(_ windowState: WindowState) {
        guard targetedWindowState === windowState else { return }
        close()
    }

    func close() {
        windowController?.close()
        clearWindowReferences()
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === windowController?.window else { return }
        clearWindowReferences()
    }

    private func ensureModel(selectedTab: SettingsTab?) -> SettingsWindowModel {
        if let model {
            if let selectedTab {
                model.selectedTab = selectedTab
            }
            return model
        }

        let model = SettingsWindowModel(selectedTab: selectedTab ?? .appearance)
        self.model = model
        return model
    }

    private func show(windowController: NSWindowController) {
        if let window = windowController.window {
            Self.updateWindowSizing(window, preset: FontScaleManager.shared.preset)
        }
        NSApp.activate(ignoringOtherApps: true)
        windowController.showWindow(nil)
        windowController.window?.makeKeyAndOrderFront(nil)
    }

    static func makeHostingController<Content: View>(rootView: Content) -> NSHostingController<Content> {
        let controller = NSHostingController(rootView: rootView)
        // The window owns the viewport; a long settings pane must not replace its size constraints.
        controller.sizingOptions = []
        return controller
    }

    static func frameFittingVisibleScreen(_ frame: NSRect, visibleFrame: NSRect) -> NSRect {
        guard visibleFrame.width > 0, visibleFrame.height > 0 else { return frame }
        let size = NSSize(
            width: min(frame.width, visibleFrame.width),
            height: min(frame.height, visibleFrame.height)
        )
        return NSRect(
            x: min(max(frame.minX, visibleFrame.minX), visibleFrame.maxX - size.width),
            y: min(max(frame.minY, visibleFrame.minY), visibleFrame.maxY - size.height),
            width: size.width,
            height: size.height
        )
    }

    private static func updateWindowSizing(_ window: NSWindow, preset: FontScalePreset) {
        let minimum = minContentSize(for: preset)
        guard let screen = window.screen ?? NSScreen.main else {
            window.contentMinSize = minimum
            return
        }
        let availableContent = window.contentRect(forFrameRect: screen.visibleFrame).size
        window.contentMinSize = NSSize(
            width: min(minimum.width, availableContent.width),
            height: min(minimum.height, availableContent.height)
        )
        let fittedFrame = frameFittingVisibleScreen(window.frame, visibleFrame: screen.visibleFrame)
        if fittedFrame != window.frame {
            window.setFrame(fittedFrame, display: window.isVisible)
        }
    }

    private func updateTitle(for window: NSWindow, using tab: SettingsTab) {
        window.title = Self.windowTitle(for: tab)
    }

    /// Format the window title as `Settings — <Tab Title>`. Falls back to the
    /// plain "Settings" label if the tab's title is empty, which should not
    /// happen in practice but keeps the chrome sensible if it ever does.
    private static func windowTitle(for tab: SettingsTab) -> String {
        let tabTitle = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return tabTitle.isEmpty ? "Settings" : "Settings — \(tabTitle)"
    }

    private func clearWindowReferences() {
        windowController?.window?.delegate = nil
        windowController = nil
        hostingController = nil
        model?.onSelectedTabChanged = nil
        model = nil
        targetedWindowState = nil
        cancellables.removeAll()
    }
}
