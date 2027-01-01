import Foundation

/// Typed acquisition failures carry no transport bodies, credentials, or account identifiers.
package enum ProviderQuotaReadError: Error, Equatable {
    case signInRequired
    case insufficientScope
    case needsConsent
    case rateLimited(until: Date)
    case invalidResponse
    case accountInvalidated(retryAt: Date?)
    case transport
    case cliUnavailable
    case antigravityCLIUnavailable
    case antigravityCLILaunchFailed(reason: String)
    case antigravityUsageUnsupported
    case antigravityUsageNotReported

    package var message: String {
        switch self {
        case .signInRequired: "Sign in to the provider, then refresh usage."
        case .insufficientScope: "This sign-in cannot read usage limits. Sign in through the provider CLI."
        case .needsConsent: "Connect account usage to allow read-only access."
        case .rateLimited: "Usage requests are temporarily rate limited. Try again later."
        case .invalidResponse: "The provider did not report readable usage limits."
        case .accountInvalidated: "Usage is not available for the current account. Refresh to try again."
        case .transport: "Usage limits are not available right now."
        case .antigravityUsageUnsupported: "Update the Antigravity CLI to 1.5.22 or newer to use agy usage."
        case .antigravityUsageNotReported: "No readable limits. Check agy usage in Terminal. Some accounts do not report quota percentages."
        case let .antigravityCLILaunchFailed(reason): reason
        case .antigravityCLIUnavailable: "Install the Antigravity CLI (agy) and sign in there, then refresh. The managed ACP runtime does not report plan limits."
        case .cliUnavailable: "Claude Code is not ready to read usage. Check installation, sign-in, and helper-folder trust, then refresh."
        }
    }
}

package struct ProviderQuotaReadContext {
    package let userInitiated: Bool
    package let isAdvisory: Bool
    package let expectedAccount: ProviderAccountKey?
    package init(userInitiated: Bool, isAdvisory: Bool = false, expectedAccount: ProviderAccountKey? = nil) {
        self.userInitiated = userInitiated
        self.isAdvisory = isAdvisory
        self.expectedAccount = expectedAccount
    }
}

// SEARCH-HELPER: snapshot-read provider service, Claude CLI usage, Antigravity CLI usage
//
// Reusable snapshot-read provider. It owns admission, single flight, backoff, publication,
// generation fencing, and its own display cadence; the injected source owns all concrete IO.
//
// Lifetime rules:
//  - Nothing reads unless enabled. Automatic reads need display demand and an active app;
//    activity and advisory reads need consent and the matching subscriber; manual reads need
//    only consent.
//  - A read that started is allowed to finish when demand drops (its result is cached for
//    the next surface); only invalidation or disabling cancels it. A cancelled read returns
//    its admission instead of blocking the next attempt for a whole gap.
package actor ProviderAccountQuotaService: ProviderQuotaObserving {
    package typealias Read = @Sendable (ProviderQuotaReadContext) async throws -> ProviderQuotaSnapshot

    private struct InFlight {
        let id: UUID
        let task: Task<Void, Never>
        let previousAttempt: Date?
        let advisoryRequestID: UUID?
    }

    package nonisolated let policy: ProviderUsageRefreshPolicy
    private let read: Read
    private let cachedRead: (@Sendable () async -> ProviderQuotaSnapshot?)?
    private let now: @Sendable () -> Date

    private var enabled = false
    package enum DisplayReads: Equatable {
        case manualOnly
        case once
        case automatic
    }

    private var displayReads: DisplayReads = .automatic
    private var appActive: Bool
    private var generation: UInt64 = 0
    private var status: ProviderQuotaStatus = .disabled
    private var published = ProviderUsageUpdate.disabled
    private var snapshot: ProviderQuotaSnapshot?
    private var subscribers: [UUID: (demand: ProviderUsageDemand, continuation: AsyncStream<ProviderUsageUpdate>.Continuation)] = [:]
    private var inFlight: InFlight?
    private var admission = ProviderUsageAdmission()
    private var displayLoop = ProviderUsageDisplayLoop()
    private var hydration: Task<ProviderQuotaSnapshot?, Never>?
    /// Disk cache is hydrated at most once per generation, so an identity-invalidating failure
    /// (sign-in, consent, account change) cannot be undone by re-reading the old cache.
    private var hydratedGeneration: UInt64?
    private var advisoryAdmissionPending: UUID?

    package init(
        policy: ProviderUsageRefreshPolicy,
        appActive: Bool = true,
        cachedRead: (@Sendable () async -> ProviderQuotaSnapshot?)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        read: @escaping Read
    ) {
        self.policy = policy
        self.appActive = appActive
        self.cachedRead = cachedRead
        self.now = now
        self.read = read
    }

    package func latestSnapshot() async -> ProviderQuotaSnapshot? {
        snapshot
    }

    // MARK: - Lifecycle

    package func setEnabled(_ enabled: Bool) {
        setEnabled(enabled, displayReads: displayReads)
    }

    package func setEnabled(_ enabled: Bool, displayReads: DisplayReads) {
        let changed = self.displayReads != displayReads
        self.displayReads = displayReads
        if self.enabled != enabled {
            self.enabled = enabled
            invalidate()
        } else if changed {
            reconcileDisplayLoop()
        }
    }

    /// Never waits for a read: becoming active schedules the foreground trigger separately.
    package func setAppActive(_ active: Bool) {
        guard appActive != active else { return }
        appActive = active
        reconcileDisplayLoop()
        if active { Task { await self.refresh(.foreground) } }
    }

    /// Account/profile change or reconnect: discard everything and start over.
    package func invalidate() {
        generation &+= 1
        advisoryAdmissionPending = nil
        hydration?.cancel()
        hydration = nil
        inFlight?.task.cancel()
        inFlight = nil
        snapshot = nil
        admission.reset()
        status = enabled ? .idle : .disabled
        publish()
        displayLoop.stop()
        reconcileDisplayLoop()
    }

    package func shutdown() {
        setEnabled(false)
    }

    package func subscribe(_ demand: ProviderUsageDemand) -> AsyncStream<ProviderUsageUpdate> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<ProviderUsageUpdate>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscribers[id] = (demand, continuation)
        continuation.yield(published)
        continuation.onTermination = { [weak self] _ in Task { await self?.removeSubscriber(id) } }
        if snapshot == nil, enabled {
            Task { await self.hydrateIfNeeded() }
        }
        reconcileDisplayLoop()
        return stream
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
        reconcileDisplayLoop()
        // Deliberately no read cancellation: a started read finishes and is cached.
    }

    private var hasDisplayDemand: Bool {
        subscribers.values.contains { $0.demand == .display }
    }

    private var displayCadenceAllowed: Bool {
        guard enabled, hasDisplayDemand, appActive else { return false }
        switch displayReads {
        case .manualOnly: return false
        case .once: return admission.lastAttempt == nil
        case .automatic: return true
        }
    }

    private func allows(_ trigger: ProviderUsageRefreshTrigger) -> Bool {
        switch trigger {
        case .manual: enabled
        case .display: displayCadenceAllowed
        case .foreground, .activity: displayReads == .automatic && displayCadenceAllowed
        }
    }

    private func reconcileDisplayLoop() {
        if displayCadenceAllowed {
            displayLoop.start(interval: policy.evaluationInterval) { [weak self] in
                guard let self else { return false }
                await refresh(.display)
                return true
            }
        } else {
            displayLoop.stop()
        }
    }

    // MARK: - Triggers

    package func refresh(_ trigger: ProviderUsageRefreshTrigger) async {
        guard allows(trigger), !Task.isCancelled else { return }
        let expected = generation
        await hydrateIfNeeded()
        guard generation == expected, allows(trigger), !Task.isCancelled else { return }
        let currentTime = now()
        switch trigger {
        case .display:
            guard inFlight == nil,
                  ProviderUsageDisplayCadence.refreshDue(for: snapshot, policy: policy, now: currentTime) <= currentTime
            else { return }
        case .foreground:
            if let snapshot,
               currentTime.timeIntervalSince(ProviderUsageDisplayCadence.newestObservation(in: snapshot)) < policy.automaticMinimumGap
            { return }
        case .manual, .activity: break
        }
        await performRead(trigger)
    }

    /// Router-advisory refresh. Admission is durable and provided by the consumer (budget);
    /// the provider's own gates and single flight still win.
    package func refreshForAdvisory(requestID: UUID = UUID(), admission budget: @Sendable () async -> Bool) async {
        // Hydrate first, so a fresh cached reading never spends durable budget.
        let expected = generation
        await hydrateIfNeeded()
        guard generation == expected, !Task.isCancelled,
              advisoryAllowed(), advisoryAdmissionPending == nil else { return }
        advisoryAdmissionPending = requestID
        let admitted = await budget()
        guard advisoryAdmissionPending == requestID else { return }
        advisoryAdmissionPending = nil
        guard admitted, generation == expected, !Task.isCancelled, advisoryAllowed() else { return }
        await performRead(.display, advisoryRequestID: requestID)
    }

    private func advisoryAllowed() -> Bool {
        guard enabled, !subscribers.isEmpty, inFlight == nil,
              admission.permits(.display, now: now(), policy: policy) else { return false }
        if let snapshot, now().timeIntervalSince(ProviderUsageDisplayCadence.newestObservation(in: snapshot)) < policy.advisoryMinimumAge {
            return false
        }
        return true
    }

    package func cancelAdvisoryRefresh(requestID: UUID) {
        if advisoryAdmissionPending == requestID { advisoryAdmissionPending = nil }
        guard let current = inFlight, current.advisoryRequestID == requestID else { return }
        // Fences the read only; the identity is unchanged, so the cache stays hydrated-once.
        let wasHydrated = hydratedGeneration == generation
        generation &+= 1
        if wasHydrated { hydratedGeneration = generation }
        current.task.cancel()
        retire(current)
    }

    /// A read that ended without a result (cancelled or fenced out): give its admission back
    /// and never leave a reading-less surface stuck in `.loading`.
    private func retire(_ current: InFlight) {
        guard inFlight?.id == current.id else { return }
        admission.cancel(restoring: current.previousAttempt)
        inFlight = nil
        if case .loading = status, snapshot == nil { status = enabled ? .idle : .disabled }
        publish()
    }

    private func readCancelled(id: UUID) {
        guard let current = inFlight, current.id == id else { return }
        retire(current)
    }

    // MARK: - Reads

    private func hydrateIfNeeded() async {
        guard enabled, snapshot == nil, hydratedGeneration != generation, let cachedRead else { return }
        let expected = generation
        let task: Task<ProviderQuotaSnapshot?, Never>
        if let hydration { task = hydration } else {
            task = Task { await cachedRead() }
            hydration = task
        }
        let value = await task.value
        guard generation == expected else { return }
        hydration = nil
        hydratedGeneration = expected
        guard enabled else { return }
        if snapshot == nil, let value, value.source != .claudeSDKEvent {
            snapshot = value
            status = .loaded(value)
            publish()
            reconcileDisplayLoop()
        }
    }

    private func performRead(_ trigger: ProviderUsageRefreshTrigger, advisoryRequestID: UUID? = nil) async {
        // Only an explicitly budgeted routing read may proceed without visible demand.
        guard !Task.isCancelled, advisoryRequestID == nil ? allows(trigger) : advisoryAllowed() else { return }
        if let inFlight {
            // Single flight: join instead of duplicating.
            await inFlight.task.value
            return
        }
        let currentTime = now()
        guard admission.permits(trigger, now: currentTime, policy: policy) else { return }
        let previousAttempt = admission.begin(at: currentTime)
        let expected = generation
        let id = UUID()
        let context = ProviderQuotaReadContext(
            userInitiated: trigger == .manual,
            isAdvisory: advisoryRequestID != nil,
            expectedAccount: snapshot?.accountKey
        )
        let task = Task { [weak self, read] in
            do {
                let value = try await read(context)
                try Task.checkCancellation()
                await self?.finish(value, id: id, generation: expected)
            } catch is CancellationError {
                // Teardown, not evidence of provider failure.
                await self?.readCancelled(id: id)
            } catch {
                await self?.fail(error as? ProviderQuotaReadError ?? .transport, id: id, generation: expected)
            }
        }
        inFlight = InFlight(id: id, task: task, previousAttempt: previousAttempt, advisoryRequestID: advisoryRequestID)
        if snapshot == nil { status = .loading }
        publish()
        await task.value
        // Still registered: the result was fenced out (generation changed) or never arrived.
        if let current = inFlight, current.id == id { retire(current) }
    }

    private func finish(_ value: ProviderQuotaSnapshot, id: UUID, generation expected: UInt64) {
        guard enabled, generation == expected, inFlight?.id == id else { return }
        // Account reads are full replacements. Never merge profiles/accounts or SDK telemetry.
        guard value.source != .claudeSDKEvent else {
            fail(.invalidResponse, id: id, generation: expected)
            return
        }
        snapshot = value
        admission.succeed()
        // Release single flight before publishing, so a subscriber's next explicit action
        // cannot coalesce with a finished request.
        inFlight = nil
        status = .loaded(value)
        publish()
        reconcileDisplayLoop()
    }

    private func fail(_ error: ProviderQuotaReadError, id: UUID, generation expected: UInt64) {
        guard enabled, generation == expected, inFlight?.id == id else { return }
        admission.fail(error, now: now(), policy: policy)
        switch error {
        case .signInRequired, .insufficientScope, .needsConsent, .accountInvalidated,
             .antigravityCLIUnavailable, .antigravityCLILaunchFailed, .antigravityUsageUnsupported, .antigravityUsageNotReported:
            // A CLI account switch is indistinguishable from missing anonymous limits.
            // Never forward the previous account's reading to display or balancing.
            snapshot = nil
        default: break
        }
        inFlight = nil
        status = .failed(reason: error.message, previous: snapshot)
        publish()
        reconcileDisplayLoop()
    }

    private func publish() {
        let next = ProviderUsageUpdate(status: status, isReading: inFlight != nil)
        guard next != published else { return }
        published = next
        for subscriber in subscribers.values {
            subscriber.continuation.yield(next)
        }
    }

    #if DEBUG
        func test_subscriberCount() -> Int {
            subscribers.count
        }

        func test_isDisplayLoopRunning() -> Bool {
            displayLoop.isRunning
        }

        func test_admission() -> ProviderUsageAdmission {
            admission
        }
    #endif
}
