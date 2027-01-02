import Cocoa
import Combine
import Darwin
import Logging
import RepoPromptAgentRuntime
import RepoPromptProcess
import RepoPromptSettingsCore
import Sparkle
import SwiftUI

private let appDelegateLog = Logger(label: "com.repoprompt.app.delegate")

#if DEBUG
    private var appDelegateDebugLoggingEnabled = false
    private func appDelegateDebugLog(_ message: @autoclosure () -> String) {
        guard appDelegateDebugLoggingEnabled else { return }
        print("[AppDelegate] \(message())")
    }
#else
    private func appDelegateDebugLog(_ message: @autoclosure () -> String) {}
#endif

@MainActor
class AppDelegate: NSObject, ObservableObject, NSApplicationDelegate {
    typealias GlobalMCPRegistrationOperation = @MainActor @Sendable () async throws -> Void
    typealias DomainRuntimeShutdownOperation = @Sendable () async -> Void
    private lazy var terminationCoordinator = AppTerminationCoordinator(
        freeze: { [unowned self] in freezeForTermination() },
        cleanup: { [unowned self] in await prepareForTermination() },
        requestTermination: {
            RunLoop.main.perform(inModes: [.common, .modalPanel]) { NSApp.terminate(nil) }
        }
    )
    private var launchActivityToken: NSObjectProtocol?
    private var launchActivityReleaseTask: Task<Void, Never>?
    private let dockMenuController = DockMenuController()
    /// The app delegate retains signal routing so its Dispatch sources remain active for the
    /// entire application lifetime.
    private lazy var terminationSignalRouter = AppTerminationSignalRouter(
        observer: DispatchTerminationSignalObserver()
    ) {
        // terminate: with .terminateLater spins a nested run loop. Run from a main-queue
        // callout it would hold the main queue, so the @MainActor work that replies never runs.
        RunLoop.main.perform(inModes: [.common]) {
            NSApp.terminate(nil)
        }
    }

    /// App startup owns one explicit registration attempt; readiness only observes it.
    private var domainRuntimeStartupTask: Task<Void, Never>?
    private(set) var domainRuntimeStartupFailureDescription: String?
    private var globalMCPRegistrationOperation: GlobalMCPRegistrationOperation = {
        try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
        try await WindowState.sharedMCPService.start()
    }

    private var domainRuntimeShutdownOperation: DomainRuntimeShutdownOperation = {
        _ = await AppDomainRuntimeComposition.shared.runtime.shutdown()
    }

    // MARK: - Global references

    let sparkleManager: SparkleUpdaterManager
    let tipHistoryStore: TipHistoryStore
    private let tipHistoryStagingRegistry: TipHistoryStagingRegistry
    private var tipHistoryNoticeController: TipHistoryDownloadNoticeController?
    private var tipHistoryCleanupTask: Task<Void, Never>?
    private let sparkleFeedDelegate: SparkleUpdateFeedDelegate
    private let sparkleVersionDisplay: SparkleVersionDisplay

    /// NEW: weak reference injected by `RepoPromptApp`
    weak var windowStatesManager: WindowStatesManager?

    /// Additional global toggles
    let debugMode: Bool = false

    static var appCounter = 0

    // MARK: - Init

    override init() {
        appDelegateDebugLog("Appcounter \(AppDelegate.appCounter)")
        AppDelegate.appCounter += 1

        // Clean any corrupt Sparkle preferences before initializing
        SparkleUpdaterManager.cleanCorruptPreferences()

        // Initialize Sparkle updater
        let feedDelegate = SparkleUpdateFeedDelegate()
        sparkleFeedDelegate = feedDelegate
        let versionDisplay = SparkleVersionDisplay()
        sparkleVersionDisplay = versionDisplay
        let updaterController = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: feedDelegate,
            userDriverDelegate: versionDisplay
        )
        sparkleManager = SparkleUpdaterManager(updaterController: updaterController)
        SparkleUpdaterManager.shared = sparkleManager
        let registry = TipHistoryStagingRegistry()
        tipHistoryStagingRegistry = registry
        tipHistoryStore = TipHistoryStore(manager: sparkleManager, registry: registry)
        sparkleManager.tipHistoryStore = tipHistoryStore

        // super.init
        super.init()
        feedDelegate.postponeInstallation = { [weak self] resume in
            self?.terminationCoordinator.postponeInstallation(resume: resume) ?? false
        }
    }

    // MARK: - Global MCP startup

    /// The production startup seam for process-owned application registrations.
    /// Repeated callers join the one app-lifetime attempt instead of retrying or logging.
    @discardableResult
    func startGlobalMCPServiceRegistration() -> Task<Void, Never> {
        if let domainRuntimeStartupTask { return domainRuntimeStartupTask }

        domainRuntimeStartupFailureDescription = nil
        let registrationOperation = globalMCPRegistrationOperation
        let task = Task { @MainActor [weak self, registrationOperation] in
            do {
                try await registrationOperation()
            } catch {
                let description = String(reflecting: error)
                self?.domainRuntimeStartupFailureDescription = description
                appDelegateLog.error("Global MCP domain service registration failed: \(description)")
            }
        }
        domainRuntimeStartupTask = task
        return task
    }

    // MARK: - NSApplicationDelegate

    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            let manager = WindowStatesManager.shared
            await Self.forwardOpenURLs(urls) { url in
                await AppDeepLinkRouter.shared.route(url: url)
            }
            AppWindowOpener.shared.requestWindowForQueuedURLs(
                hasLiveWindows: manager.allWindows.contains { !$0.isClosing },
                hasPendingURLs: !manager.pendingURLs.isEmpty
            )
        }
    }

    static func forwardOpenURLs(_ urls: [URL], route: (URL) async -> Void) async {
        for url in urls {
            await route(url)
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        #if DEBUG
            FontScalePerfDiagnostics.installDesignSystemHook()
            AgentTextDerivationPerfDiagnostics.installDesignSystemHook()
        #endif
        // Keep macOS App Nap / RunningBoard from throttling cold-launch window attachment,
        // session restoration, and initial workspace catalog projection when launched
        // unfocused or in the background. Release on termination or after 15 seconds.
        beginColdLaunchActivity()

        // The notification delegate must be installed before launch finishes so a click that launched
        // the app is delivered. This does not prompt for authorization (that stays in didFinishLaunching).
        NotificationService.shared.installDelegate()
    }

    private func beginColdLaunchActivity() {
        guard launchActivityToken == nil else { return }
        launchActivityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "RepoPrompt cold-launch readiness"
        )
        launchActivityReleaseTask?.cancel()
        launchActivityReleaseTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(15))
            } catch {
                return
            }
            self?.endColdLaunchActivity()
        }
    }

    private func endColdLaunchActivity() {
        launchActivityReleaseTask?.cancel()
        launchActivityReleaseTask = nil
        if let token = launchActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            launchActivityToken = nil
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let launchConfiguration = AppLaunchConfiguration.current
        ProcessTermination.resetAppTerminationFastPath()
        terminationSignalRouter.install()

        if launchConfiguration.isUITestSession {
            NSApp.setActivationPolicy(.regular)
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
            }
        }

        // Prevent crashes from broken pipes when a peer closes unexpectedly
        signal(SIGPIPE, SIG_IGN)

        AppearanceController.shared.applyFromGlobalSettings()
        (windowStatesManager ?? WindowStatesManager.shared).activationCoordinator.start()
        if !launchConfiguration.suppressesNonessentialLaunchSideEffects {
            tipHistoryNoticeController = TipHistoryDownloadNoticeController(store: tipHistoryStore)
            // Registry-only deferred cleanup. Never enumerate user destinations
            // or fetch history merely because the application launched.
            tipHistoryCleanupTask = Task.detached(priority: .utility) { [registry = tipHistoryStagingRegistry] in
                await registry.removeStaleStaging()
            }
        }

        // ───────────────────────────────────────────────────
        // Start the runtime and publish both application-scoped MCP services before
        // any connection can report a complete catalog. Readiness is observation-only.
        startGlobalMCPServiceRegistration()
        // Only initialize Remote Gateway on launch when the user has explicitly opted in,
        // and defer it off the synchronous launch critical path so Keychain and
        // ServiceManagement XPC never stall initial window readiness.
        if RemoteGatewayController.isEnabledInDefaults() {
            Task { @MainActor in
                guard RemoteGatewayController.isEnabledInDefaults() else { return }
                WindowStatesManager.shared.configureRemoteGateway()
            }
        }
        if !launchConfiguration.suppressesNonessentialLaunchSideEffects {
            // Request notification authorization
            Task {
                await NotificationService.shared.requestAuthorization()
            }

            // Validate Codex prompts on app launch (if previously installed)
            Task.detached(priority: .utility) {
                await MCPPromptValidationService.shared.validateCodexPromptsOnLaunch()
            }
        }

        #if DEBUG
            sparkleManager.startUpdater()
            if !launchConfiguration.suppressesNonessentialLaunchSideEffects {
                Task {
                    // Ensure the user-space CLI symlink is available for external tools
                    CLISymlinkManagerUserSpace.ensureLocalSymlink()
                }
            }
            return
        #else
            sparkleManager.startUpdater()

            ApplicationSecurity.startMonitoring()
            ApplicationSecurity.enableAntiDebugging()

            Task {
                CLISymlinkManagerUserSpace.ensureLocalSymlink()
            }
        #endif
    }

    // MARK: - Application Lifecycle

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        dockMenuController.makeMenu()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        Self.shouldTerminateAfterLastWindowClosed(isBackgrounded: MCPBackgroundModeCoordinator.shared.isBackgrounded)
    }

    static func shouldTerminateAfterLastWindowClosed(isBackgrounded: Bool) -> Bool {
        !isBackgrounded && !hasUnsettledAgentExecution()
    }

    /// Closing the last presenter is not Quit. A terminal run state does not acknowledge
    /// provider teardown, durable save, recovery, or release of the originating resources.
    static func hasUnsettledAgentExecution(store: AgentSessionRuntimeStore? = nil) -> Bool {
        let store = store ?? .shared
        if store.retainedDrains.contains(where: { $0.outcome != .released }) { return true }
        return store.retainedExecutionHosts.contains { host in
            host.scope.hasPendingHostEffects || host.scope.sessions.values.contains { !host.scope.settlement(for: $0).isSettled }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let manager = windowStatesManager ?? WindowStatesManager.shared
        let candidates = manager.allWindows.map { window in
            AppReopenWindowCandidate(
                windowID: window.windowID,
                isClosing: window.isClosing,
                isMiniaturized: window.nsWindow?.isMiniaturized == true,
                isAttached: window.nsWindow != nil
            )
        }
        let action = AppReopenPolicy.action(
            hasVisibleWindows: flag,
            isTerminating: manager.isTerminating,
            isMCPBackgrounded: MCPBackgroundModeCoordinator.shared.isBackgrounded,
            lastUserFocusedWindowID: manager.lastUserFocusedWindowID,
            windows: candidates
        )
        switch action {
        case .allowDefaultAppKitReopen:
            return true
        case .restoreMCPBackgrounded:
            MCPBackgroundModeCoordinator.shared.restore()
            return false
        case let .deminiaturize(windowID):
            if let window = manager.window(withID: windowID)?.nsWindow {
                window.deminiaturize(nil)
                window.makeKeyAndOrderFront(nil)
            }
            return false
        case let .bringFront(windowID):
            manager.window(withID: windowID)?.nsWindow?.makeKeyAndOrderFront(nil)
            return false
        case .openNewWindow:
            AppWindowOpener.shared.requestMainWindowFromDock()
            return false
        case .none:
            return false
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        terminationCoordinator.shouldTerminate {
            sender.reply(toApplicationShouldTerminate: true)
        }
    }

    private func freezeForTermination() {
        // 1) Signal termination FIRST to prevent observation crashes.
        // This stops SwiftUI from trying to update views with deallocated objects
        // during the shutdown sequence (fixes EXC_BAD_ACCESS in ObservationRegistrar).
        WindowStatesManager.shared.signalTermination()
        GlobalSettingsStore.shared.freezeDeferredProfileSavesForTermination()
        ProcessTermination.beginAppTerminationFastPath()
        MCPBackgroundModeCoordinator.shared.resetForTermination()
        // Synchronous oversight freeze, before any async teardown can run: quitting closes every
        // window, and an unfrozen bridge would treat that cascade as ordinary lifecycle and delete
        // exactly the saved oversight the next launch is supposed to restore.
        AgentSessionLinkRuntimeBridge.shared.freezeForTermination()
        endColdLaunchActivity()
        WindowStatesManager.shared.initializedRemoteGatewayController?.stop()
    }

    private func prepareForTermination() async {
        async let profileSaveSettlement: Void = GlobalSettingsStore.shared.settleDeferredProfileSavesForTermination()
        if !AppLaunchConfiguration.current.suppressesWindowPersistence {
            await WindowStatesManager.shared.persistWindowSessionImmediately(reason: "appShouldTerminate")
        }

        // 2b) Bounded settlement of durable oversight transactions the user already started.
        // Bound settlement of admitted link decisions and their continuity outbox. Live Add/Stop
        // results are independent of saving; unacknowledged writes are not promised to survive quit.
        guard !Task.isCancelled else { return }
        await AgentSessionLinkRuntimeBridge.shared.settleIntentTransactions()
        // Scope authority was frozen synchronously above. Await its pending row saves, not a
        // final snapshot or clean-shutdown seal. Only acknowledged commits restore continuity.
        guard !Task.isCancelled else { return }
        let scopes = AgentSessionLinkRuntimeBridge.shared.delegationScopes
        if await !(scopes.settleForTermination(timeout: 2)) {
            print("Overseer continuity unsettled at the two-second quit deadline: \(scopes.persistenceStatusMessage ?? "unacknowledged transactions remain")")
        }

        // 3) Shut down agent processes and MCP tools on the main actor WITHOUT blocking.
        // Kill Claude CLI and Codex app-server processes BEFORE stopping MCP servers,
        // so child processes are terminated and reaped rather than orphaned on quit.
        guard !Task.isCancelled else { return }
        await tipHistoryStore.shutdown()
        tipHistoryCleanupTask?.cancel()
        await tipHistoryCleanupTask?.value
        guard !Task.isCancelled else { return }
        await WindowStatesManager.shared.shutdownAllAgentSessions()
        guard !Task.isCancelled else { return }
        await WindowStatesManager.shared.stopAllServers()
        await shutdownDomainRuntimeForTermination()
        guard !Task.isCancelled else { return }
        await NotificationService.shared.prepareForTermination()
        await profileSaveSettlement

        // Session files are already durable. Spend only the remaining shutdown
        // budget on the derived index, after servers and profile saves settle.
        guard !Task.isCancelled else { return }
        await AgentSessionDataService.shared.flushPendingMetadataIndexUpdates()
    }

    func applicationWillTerminate(_ notification: Notification) {
        print("Application is terminating...")

        // Defensive fallback: ensure termination flag is set and session is persisted.
        // These are fast, synchronous, and idempotent.
        MCPBackgroundModeCoordinator.shared.resetForTermination()
        WindowStatesManager.shared.signalTermination()
        ProcessTermination.beginAppTerminationFastPath()
        // Idempotent and synchronous only. Correctness comes from the write-through store and the
        // bounded `.terminateLater` settlement above, never from work attempted here.
        AgentSessionLinkRuntimeBridge.shared.freezeForTermination()
        endColdLaunchActivity()
        WindowStatesManager.shared.initializedRemoteGatewayController?.stop()
    }

    // MARK: - App Teardown

    private func shutdownDomainRuntimeForTermination() async {
        domainRuntimeStartupTask?.cancel()
        await domainRuntimeShutdownOperation()
    }

    func tearDown() async {
        // Put any global-level teardown logic here
        // e.g. flush analytics, etc.
        print("Application teardown completed")
    }
}
