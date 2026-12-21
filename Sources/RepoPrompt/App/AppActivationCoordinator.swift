import AppKit
import Foundation

/// RAII handle for `AppActivationCoordinator` subscriptions.
final class AppActivationSubscription: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelAction: (@Sendable () -> Void)?

    init(_ cancel: @escaping @Sendable () -> Void) {
        cancelAction = cancel
    }

    func cancel() {
        let action = lock.withLock {
            defer { cancelAction = nil }
            return cancelAction
        }
        action?()
    }

    deinit {
        cancel()
    }
}

/// Pure Dock-reopen decision for `NSApplicationDelegate.applicationShouldHandleReopen`.
enum AppReopenAction: Equatable {
    case restoreMCPBackgrounded
    case deminiaturize(windowID: Int)
    case bringFront(windowID: Int)
    case openNewWindow
    case allowDefaultAppKitReopen
    case none
}

struct AppReopenWindowCandidate: Equatable {
    let windowID: Int
    let isClosing: Bool
    let isMiniaturized: Bool
    let isAttached: Bool
}

enum AppReopenPolicy {
    static func action(
        hasVisibleWindows: Bool,
        isTerminating: Bool,
        isMCPBackgrounded: Bool,
        lastUserFocusedWindowID: Int?,
        windows: [AppReopenWindowCandidate]
    ) -> AppReopenAction {
        guard !isTerminating else { return .none }
        if hasVisibleWindows {
            return .allowDefaultAppKitReopen
        }
        if isMCPBackgrounded {
            return .restoreMCPBackgrounded
        }
        let liveWindows = windows.filter { !$0.isClosing && $0.isAttached }
        if let preferredID = lastUserFocusedWindowID,
           let preferred = liveWindows.first(where: { $0.windowID == preferredID })
        {
            return preferred.isMiniaturized ? .deminiaturize(windowID: preferred.windowID) : .bringFront(windowID: preferred.windowID)
        }
        if let miniaturized = liveWindows.first(where: \.isMiniaturized) {
            return .deminiaturize(windowID: miniaturized.windowID)
        }
        if let existing = liveWindows.last {
            return .bringFront(windowID: existing.windowID)
        }
        return .openNewWindow
    }
}

/// Coordinates post-presentation foreground housekeeping so clicking the Dock icon or
/// switching back to RepoPrompt presents the window immediately without a synchronous
/// pileup of update checks, quota refreshes, and notification authorization probes.
///
/// If the user switches away before `postPresentationDelay` elapses (e.g. fast ⌘-Tab),
/// the pending housekeeping pass is cancelled and performs zero work.
@MainActor
final class AppActivationCoordinator {
    /// Wait long enough for AppKit to order windows front and composite initial frames
    /// before launching background foreground housekeeping.
    nonisolated static let defaultPostPresentationDelay: Duration = .milliseconds(250)

    private let postPresentationDelay: Duration
    private let isAppActive: () -> Bool
    private var observers: [NSObjectProtocol] = []
    private var postPresentationHandlers: [(id: UUID, action: @MainActor () -> Void)] = []
    private var postPresentationTask: Task<Void, Never>?
    private var activationGeneration: UInt64 = 0
    private var isStarted = false

    init(
        postPresentationDelay: Duration = AppActivationCoordinator.defaultPostPresentationDelay,
        isAppActive: @escaping () -> Bool = { NSApplication.shared.isActive }
    ) {
        self.postPresentationDelay = postPresentationDelay
        self.isAppActive = isAppActive
    }

    func start(notificationCenter: NotificationCenter = .default) {
        guard !isStarted else { return }
        isStarted = true
        observers.append(notificationCenter.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applicationDidBecomeActive()
            }
        })
        observers.append(notificationCenter.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applicationDidResignActive()
            }
        })
    }

    @discardableResult
    func registerPostPresentationHandler(_ action: @escaping @MainActor () -> Void) -> AppActivationSubscription {
        let id = UUID()
        postPresentationHandlers.append((id: id, action: action))
        return AppActivationSubscription { [weak self] in
            Task { @MainActor [weak self] in
                self?.postPresentationHandlers.removeAll { $0.id == id }
            }
        }
    }

    func applicationDidBecomeActive() {
        activationGeneration &+= 1
        let generation = activationGeneration
        postPresentationTask?.cancel()
        let delay = postPresentationDelay
        postPresentationTask = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            } else {
                await Task.yield()
            }
            guard let self,
                  !Task.isCancelled,
                  activationGeneration == generation,
                  isAppActive()
            else { return }
            postPresentationTask = nil
            runPostPresentationHandlers()
        }
    }

    func applicationDidResignActive() {
        activationGeneration &+= 1
        postPresentationTask?.cancel()
        postPresentationTask = nil
    }

    private func runPostPresentationHandlers() {
        let handlers = postPresentationHandlers.map(\.action)
        for handler in handlers {
            handler()
        }
    }

    func stop(notificationCenter: NotificationCenter = .default) {
        applicationDidResignActive()
        for observer in observers {
            notificationCenter.removeObserver(observer)
        }
        observers.removeAll()
        isStarted = false
    }

    /// Yields briefly outside `XCTest` so AppKit can order the newly focused window front and
    /// composite its initial frame before buffered background work runs on `@MainActor`.
    static func yieldForWindowPresentationIfInteractive(delay: Duration) async {
        guard delay > .zero, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        try? await Task.sleep(for: delay)
    }
}

/// Coalesces and rate-limits direct-CLI provider connection refreshes triggered by window focus
/// changes so switching back to RepoPrompt does not immediately spawn provider probes on `@MainActor`.
@MainActor
final class DirectCLIFocusRefreshScheduler {
    private let cooldown: Duration
    private let postPresentationDelay: Duration
    private var hasHadInitialFocus = false
    private var lastRefreshAt: ContinuousClock.Instant?
    private var pendingCancellation: AppActivationSubscription?

    init(
        cooldown: Duration = .seconds(30),
        postPresentationDelay: Duration = .milliseconds(200)
    ) {
        self.cooldown = cooldown
        self.postPresentationDelay = postPresentationDelay
    }

    func handleFocusChange(
        _ focused: Bool,
        isStillEligible: @escaping @MainActor () -> Bool,
        refresh: @escaping @MainActor (Bool) async -> Void
    ) {
        guard focused else {
            cancel()
            return
        }
        let isFirstFocus = !hasHadInitialFocus
        hasHadInitialFocus = true
        let now = ContinuousClock.now
        if !isFirstFocus, let lastRefreshAt, lastRefreshAt.duration(to: now) < cooldown {
            return
        }
        cancel()
        let delay = isFirstFocus ? .zero : postPresentationDelay
        let task = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard let self, !Task.isCancelled, isStillEligible() else { return }
            lastRefreshAt = ContinuousClock.now
            pendingCancellation = nil
            await refresh(!isFirstFocus)
        }
        pendingCancellation = AppActivationSubscription { task.cancel() }
    }

    func cancel() {
        pendingCancellation?.cancel()
        pendingCancellation = nil
    }
}
