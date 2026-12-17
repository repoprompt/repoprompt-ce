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
    @Published private var registrationError: String?
    @Published private var statusError: String?
    @Published private var sleepError: String?

    var lastError: String? {
        registrationError ?? sleepError ?? statusError
    }

    private var assertionID = IOPMAssertionID(kIOPMNullAssertionID)
    private let defaults: UserDefaults
    private let updateRegistration: (Bool) throws -> Void
    private let statusProvider: @Sendable () -> SMAppService.Status
    private var statusRefreshGeneration: UInt64 = 0
    private var statusRefreshTask: Task<Void, Never>?

    init(
        defaults: UserDefaults = .standard,
        updateRegistration: @escaping (Bool) throws -> Void = { enabled in
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        },
        statusProvider: @escaping @Sendable () -> SMAppService.Status = { SMAppService.mainApp.status }
    ) {
        self.defaults = defaults
        self.updateRegistration = updateRegistration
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
            try updateRegistration(enabled)
            defaults.set(enabled, forKey: Self.launchAtLoginKey)
            launchAtLoginEnabled = enabled
            registrationError = nil
            statusError = nil
        } catch {
            registrationError = "Launch at login could not be updated: \(error.localizedDescription)"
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
        statusRefreshTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let status: SMAppService.Status = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: statusProvider())
                }
            }
            guard let self, !Task.isCancelled, statusRefreshGeneration == generation else { return }
            applyLaunchAtLoginStatus(status)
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
            statusError = "The installed app bundle does not expose a launch-at-login registration."
        } else {
            statusError = nil
        }
    }

    func update(snapshot: RemoteSnapshot) {
        let shouldPreventSleep = snapshot.sessions.contains { Self.requiresSleepAssertion($0.runState) }
        update(hasActiveRun: shouldPreventSleep)
    }

    func update(hasActiveRun shouldPreventSleep: Bool) {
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
            sleepError = "Active-run sleep prevention could not be enabled (IOKit status \(result))."
            return
        }
        sleepError = nil
        assertionID = createdAssertion
        preventsIdleSleepForActiveRun = true
    }

    private func releaseSleepAssertionIfNeeded() {
        if sleepError != nil { sleepError = nil }
        guard assertionID != IOPMAssertionID(kIOPMNullAssertionID) else {
            preventsIdleSleepForActiveRun = false
            return
        }
        IOPMAssertionRelease(assertionID)
        assertionID = IOPMAssertionID(kIOPMNullAssertionID)
        preventsIdleSleepForActiveRun = false
    }
}
