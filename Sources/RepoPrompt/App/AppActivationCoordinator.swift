import AppKit
import Combine
import Foundation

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
    private let isAppActive: @MainActor () -> Bool
    private var observers: [NSObjectProtocol] = []
    private let postPresentation = PassthroughSubject<Void, Never>()
    private(set) var postPresentationTask: Task<Void, Never>?
    private var activationGeneration: UInt64 = 0
    private var deferredWindowFocusTasks: [Int: Task<Void, Never>] = [:]
    private var notificationCenter: NotificationCenter?

    init(
        postPresentationDelay: Duration = AppActivationCoordinator.defaultPostPresentationDelay,
        isAppActive: @escaping @MainActor () -> Bool = { NSApplication.shared.isActive }
    ) {
        self.postPresentationDelay = postPresentationDelay
        self.isAppActive = isAppActive
    }

    func start(notificationCenter: NotificationCenter = .default) {
        guard self.notificationCenter == nil else { return }
        self.notificationCenter = notificationCenter
        observers.append(notificationCenter.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.applicationDidBecomeActive()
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

    func registerPostPresentationHandler(_ action: @escaping @MainActor () -> Void) -> AnyCancellable {
        postPresentation.sink { action() }
    }

    @discardableResult
    func applicationDidBecomeActive() -> Task<Void, Never> {
        activationGeneration &+= 1
        let generation = activationGeneration
        postPresentationTask?.cancel()
        let delay = postPresentationDelay
        let task = Task { @MainActor [weak self] in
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
            postPresentation.send(())
        }
        postPresentationTask = task
        return task
    }

    func applicationDidResignActive() {
        activationGeneration &+= 1
        postPresentationTask?.cancel()
        postPresentationTask = nil
        deferredWindowFocusTasks.values.forEach { $0.cancel() }
        deferredWindowFocusTasks.removeAll()
    }

    func stop() {
        applicationDidResignActive()
        for observer in observers {
            notificationCenter?.removeObserver(observer)
        }
        observers.removeAll()
        notificationCenter = nil
    }

    func handleWorkspaceFocusChange(_ name: Notification.Name, for state: WindowState, window: NSWindow) {
        guard isAppActive(), window.isKeyWindow else {
            cancelWorkspaceOpeningAvailabilityRefresh(for: state.windowID)
            return
        }
        guard name == NSWindow.didBecomeKeyNotification || name == NSApplication.didBecomeActiveNotification else { return }
        scheduleWorkspaceOpeningAvailabilityRefresh(for: state.windowID) { [weak state, weak window] in
            guard let state, let window, state.nsWindow === window, !state.isClosing, window.isKeyWindow else { return }
            state.workspaceManager.refreshWorkspaceOpeningAvailability()
        }
    }

    /// Focus can change without a new app activation. Keep one pending check per window.
    @discardableResult
    func scheduleWorkspaceOpeningAvailabilityRefresh(
        for windowID: Int,
        refresh: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        cancelWorkspaceOpeningAvailabilityRefresh(for: windowID)
        let delay = postPresentationDelay
        let task = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            } else {
                await Task.yield()
            }
            // Cancellation and replacement are serialized here. An older task must
            // never remove the new task's handle when it resumes from sleep.
            guard let self, !Task.isCancelled else { return }
            deferredWindowFocusTasks.removeValue(forKey: windowID)
            guard isAppActive() else { return }
            refresh()
        }
        deferredWindowFocusTasks[windowID] = task
        return task
    }

    func cancelWorkspaceOpeningAvailabilityRefresh(for windowID: Int) {
        deferredWindowFocusTasks.removeValue(forKey: windowID)?.cancel()
    }
}

/// Coalesces and rate-limits direct-CLI provider connection refreshes triggered by window focus
/// changes so switching back to RepoPrompt does not immediately spawn provider probes on `@MainActor`.
@MainActor
final class DirectCLIFocusRefreshScheduler {
    private let cooldown: Duration
    private let postPresentationDelay: Duration
    private var lastRefreshAt: ContinuousClock.Instant?
    private var pendingTask: Task<Void, Never>?

    init(
        cooldown: Duration = .seconds(30),
        postPresentationDelay: Duration = .milliseconds(200)
    ) {
        self.cooldown = cooldown
        self.postPresentationDelay = postPresentationDelay
    }

    @discardableResult
    func handleFocusChange(
        _ focused: Bool,
        isStillEligible: @escaping @MainActor () -> Bool,
        refresh: @escaping @MainActor (Bool) async -> Void
    ) -> Task<Void, Never>? {
        guard focused else {
            cancel()
            return nil
        }
        if let lastRefreshAt, lastRefreshAt.duration(to: .now) < cooldown {
            return nil
        }
        cancel()
        let isFirstFocus = lastRefreshAt == nil
        let delay = postPresentationDelay
        let task = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, self != nil, isStillEligible() else { return }
            await refresh(!isFirstFocus)
            // A blur may have cancelled this task and installed a replacement during refresh.
            guard !Task.isCancelled else { return }
            self?.lastRefreshAt = .now
            self?.pendingTask = nil
        }
        pendingTask = task
        return task
    }

    func cancel() {
        pendingTask?.cancel()
        pendingTask = nil
    }

    deinit {
        pendingTask?.cancel()
    }
}
