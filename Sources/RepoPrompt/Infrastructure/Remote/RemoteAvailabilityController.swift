import AppKit
import IOKit.pwr_mgt
import RepoPromptRemoteProtocol
import ServiceManagement

/// Owns desktop availability policy for the Remote surface. The assertion is
/// held only while an authoritative Agent Mode session is active or waiting
/// for input; an idle gateway does not keep the Mac awake.
@MainActor
final class RemoteAvailabilityController: ObservableObject {
    private static let launchAtLoginKey = "RepoPrompt.remote.launchAtLogin"

    @Published private(set) var launchAtLoginEnabled: Bool
    @Published private(set) var preventsIdleSleepForActiveRun = false
    @Published private(set) var lastError: String?

    private var assertionID = IOPMAssertionID(kIOPMNullAssertionID)
    private let defaults: UserDefaults
    private let statusProvider: @Sendable () -> SMAppService.Status
    private var statusRefreshGeneration: UInt64 = 0
    private var statusRefreshTask: Task<Void, Never>?

    init(
        defaults: UserDefaults = .standard,
        statusProvider: @escaping @Sendable () -> SMAppService.Status = { SMAppService.mainApp.status }
    ) {
        self.defaults = defaults
        self.statusProvider = statusProvider
        launchAtLoginEnabled = defaults.bool(forKey: Self.launchAtLoginKey)
    }

    deinit {
        statusRefreshTask?.cancel()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        statusRefreshGeneration &+= 1
        statusRefreshTask?.cancel()
        statusRefreshTask = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            defaults.set(enabled, forKey: Self.launchAtLoginKey)
            launchAtLoginEnabled = enabled
            lastError = nil
        } catch {
            lastError = "Launch at login could not be updated: \(error.localizedDescription)"
            refreshLaunchAtLoginStatus()
        }
    }

    /// Probes `SMAppService.mainApp.status` off the main actor so ServiceManagement XPC
    /// never blocks app launch or Settings presentation.
    func refreshLaunchAtLoginStatus() {
        statusRefreshGeneration &+= 1
        let generation = statusRefreshGeneration
        statusRefreshTask?.cancel()
        let statusProvider = statusProvider
        statusRefreshTask = Task.detached(priority: .utility) { [weak self] in
            let status = statusProvider()
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, statusRefreshGeneration == generation else { return }
                applyLaunchAtLoginStatus(status)
            }
        }
    }

    #if DEBUG
        func awaitPendingLaunchAtLoginRefreshForTesting() async {
            await statusRefreshTask?.value
        }
    #endif

    private func applyLaunchAtLoginStatus(_ status: SMAppService.Status) {
        launchAtLoginEnabled = status == .enabled || status == .requiresApproval
        if status == .notFound {
            lastError = "The installed app bundle does not expose a launch-at-login registration."
        } else {
            lastError = nil
        }
    }

    func update(snapshot: RemoteSnapshot) {
        let shouldPreventSleep = snapshot.sessions.contains { Self.requiresSleepAssertion($0.runState) }

        if shouldPreventSleep {
            acquireSleepAssertionIfNeeded()
        } else {
            releaseSleepAssertionIfNeeded()
        }
    }

    func releaseSleepAssertion() {
        releaseSleepAssertionIfNeeded()
    }

    static func requiresSleepAssertion(_ state: RemoteRunState) -> Bool {
        switch state {
        case .opening, .working, .waitingForInput, .blocked:
            true
        case .idle, .completed, .failed, .cancelled:
            false
        }
    }

    private func acquireSleepAssertionIfNeeded() {
        guard assertionID == IOPMAssertionID(kIOPMNullAssertionID) else { return }

        var createdAssertion = IOPMAssertionID(kIOPMNullAssertionID)
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "RepoPrompt agent run active" as CFString,
            &createdAssertion
        )
        guard result == kIOReturnSuccess else {
            lastError = "Active-run sleep prevention could not be enabled (IOKit status \(result))."
            return
        }
        assertionID = createdAssertion
        preventsIdleSleepForActiveRun = true
    }

    private func releaseSleepAssertionIfNeeded() {
        guard assertionID != IOPMAssertionID(kIOPMNullAssertionID) else {
            preventsIdleSleepForActiveRun = false
            return
        }
        IOPMAssertionRelease(assertionID)
        assertionID = IOPMAssertionID(kIOPMNullAssertionID)
        preventsIdleSleepForActiveRun = false
    }
}
