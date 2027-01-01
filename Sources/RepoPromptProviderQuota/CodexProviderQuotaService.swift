import Foundation

// SEARCH-HELPER: codex quota service, account rate limits, observe-only, opt-in, display cadence
//
// Account-scoped Codex usage quota service.
//
// Independence from Agent Mode is the point of this type: it uses its own non-agent
// app-server client, so a quota reading never requires — and never creates — a conversation,
// thread, or Agent Mode session. Because it owns its client, its notification stream is also
// free of the thread-ID guard that `CodexNativeSessionController` applies to session-scoped
// notifications, which would otherwise drop account-scoped notifications outright.
//
// Cost discipline:
//  - Nothing starts unless the feature is explicitly enabled AND something is observing.
//  - Reads come from bounded triggers (first observer, explicit user refresh, foreground,
//    post-turn activity, advisory) and the shared display cadence (`displayMaximumAge` = 5 min
//    while active and visible), all admitted by `ProviderUsageAdmission` +
//    `ProviderUsageRefreshPolicy.codexAppServer`, and idle while the app is out of focus.
//  - Reads are single-flighted; a read already in flight is awaited rather than duplicated.
//  - Publication is equality-gated: an unchanged merged snapshot publishes nothing.
//
// Acquisition is observe-only. Cached facts are reusable; routing policy is a separate consumer.

package actor CodexProviderQuotaService: ProviderQuotaObserving {
    /// Minimum gap before an automatic trigger is allowed to spend a read.
    package static let foregroundRefreshMinimumGap: TimeInterval = ProviderUsageRefreshPolicy.codexAppServer.automaticMinimumGap

    package nonisolated let policy: ProviderUsageRefreshPolicy
    private let clientFactory: @Sendable () -> any CodexQuotaAppServerClient
    private let accountIDProvider: @Sendable () async -> String?
    private let requestTimeout: TimeInterval
    private let now: @Sendable () -> Date

    private struct InFlightRead {
        let task: Task<Void, Never>
        let previousAttempt: Date?
        /// A manual refresh can join an automatic read and take over its lifetime.
        var needsDisplay: Bool
    }

    private var isEnabled = false
    private var appActive: Bool
    private var client: (any CodexQuotaAppServerClient)?
    private var notificationTask: Task<Void, Never>?
    private var inFlightRead: InFlightRead?
    /// Bumped by every teardown. A read that spans a teardown is stale on completion and
    /// must not adopt, clear, or leak state belonging to the transport that replaced it.
    private var transportGeneration: UInt64 = 0
    private var snapshot: ProviderQuotaSnapshot?
    private var status: ProviderQuotaStatus = .disabled
    private var published = ProviderUsageUpdate.disabled
    /// The latest read on the current transport failed. Upstream app-server processes cache
    /// credentials at start, so an explicit refresh after a failure replaces the transport
    /// instead of asking the same process again. Cleared by teardown and by a successful read.
    private var lastReadFailed = false
    /// The window manager fences usage before asking the authority to log out. The
    /// numbered signal arrives separately and may trail failed-logout recovery.
    private var signOutSuspended = false
    private var awaitingSignOutSignal = false
    private var authGeneration: UInt64?
    private var subscribers: [UUID: (demand: ProviderUsageDemand, continuation: AsyncStream<ProviderUsageUpdate>.Continuation)] = [:]
    private var admission = ProviderUsageAdmission()
    private var displayLoop = ProviderUsageDisplayLoop()
    #if DEBUG
        private var readCount = 0
        private var clientStartCount = 0
    #endif

    package init(
        clientFactory: @escaping @Sendable () -> any CodexQuotaAppServerClient,
        accountIDProvider: @escaping @Sendable () async -> String?,
        requestTimeout: TimeInterval = 20,
        policy: ProviderUsageRefreshPolicy = .codexAppServer,
        appActive: Bool = true,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.policy = policy
        self.appActive = appActive
        self.clientFactory = clientFactory
        self.accountIDProvider = accountIDProvider
        self.requestTimeout = requestTimeout
        self.now = now
    }

    package func latestSnapshot() async -> ProviderQuotaSnapshot? {
        snapshot
    }

    // MARK: - Observation

    /// Subscribe to status updates.
    ///
    /// The current status is yielded immediately. The transport is only started once the
    /// feature is enabled and at least one observer exists.
    package func subscribe(_ demand: ProviderUsageDemand) -> AsyncStream<ProviderUsageUpdate> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<ProviderUsageUpdate>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        subscribers[id] = (demand, continuation)
        continuation.yield(published)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        // Passive (routing) subscribers observe only; they start no process by themselves.
        if demand == .display { reconcileDisplayLoop() }
        return stream
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
        reconcileDisplayLoop()
        if subscribers.isEmpty, client != nil { teardownTransport() }
    }

    private var hasDisplayDemand: Bool {
        subscribers.values.contains { $0.demand == .display }
    }

    private var displayAllowed: Bool {
        isEnabled && !signOutSuspended && appActive && hasDisplayDemand
    }

    private func reconcileDisplayLoop() {
        guard displayAllowed else {
            displayLoop.stop()
            // Passive observers cannot keep an automatic startup alive after its owner leaves.
            if inFlightRead?.needsDisplay == true { teardownTransport() }
            return
        }
        // Prime a newly enabled or authenticated transport even if a same-account
        // snapshot is still visible. Surface churn alone does not bypass admission.
        if client == nil, admission.lastAttempt == nil { startRead(.display) }
        displayLoop.start(interval: policy.evaluationInterval) { [weak self] in
            guard let self else { return false }
            await refresh(.display)
            return true
        }
    }

    /// A reading-less `.loading` must not outlive the read that set it.
    private var settledStatus: ProviderQuotaStatus {
        if case .loading = status, snapshot == nil { return isEnabled ? .idle : .disabled }
        return status
    }

    // MARK: - Lifecycle triggers

    /// Applies the opt-in setting. Disabling tears down the client, process, and
    /// subscription, and discards the snapshot.
    package func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if enabled {
            publish(.idle)
        } else {
            snapshot = nil
            teardownTransport(clearingTo: .disabled)
            admission.reset()
        }
        reconcileDisplayLoop()
    }

    /// Starts the foreground read without waiting for IO on the activation path.
    package func setAppActive(_ active: Bool) {
        guard appActive != active else { return }
        appActive = active
        if active { startRead(.foreground) }
        reconcileDisplayLoop()
    }

    package func refresh(_ trigger: ProviderUsageRefreshTrigger) async {
        if trigger == .display {
            guard displayAllowed, inFlightRead == nil else { return }
            let currentTime = now()
            guard ProviderUsageDisplayCadence.refreshDue(for: snapshot, policy: policy, now: currentTime) <= currentTime else { return }
        }
        await startRead(trigger)?.value
    }

    /// Only an explicit, admitted advisory request may acquire for a passive lease.
    package func refreshForAdvisory() async {
        guard inFlightRead == nil else { return }
        if let lastAttempt = admission.lastAttempt, now().timeIntervalSince(lastAttempt) < policy.advisoryMinimumAge { return }
        await startRead(.display, advisory: true)?.value
    }

    /// Account switch or sign-out. The prior account's snapshot is discarded rather than
    /// migrated, and the transport is torn down.
    ///
    /// - Parameter authGeneration: the managed-auth generation the sign-out moved to, when
    ///   the authority reports it. Authentication events from earlier generations are
    ///   ignored afterwards.
    package func handleSignOutOrAccountChange(authGeneration: UInt64? = nil) {
        if let authGeneration {
            if let current = self.authGeneration, authGeneration <= current { return }
            self.authGeneration = authGeneration
            if awaitingSignOutSignal {
                // The synchronous pre-logout fence already handled this generation.
                awaitingSignOutSignal = false
                return
            }
        } else {
            awaitingSignOutSignal = true
        }
        signOutSuspended = true
        displayLoop.stop()
        snapshot = nil
        teardownTransport(clearingTo: isEnabled ? .idle : .disabled)
        admission.reset()
    }

    /// The managed-auth authority established credentials (interactive sign-in, recovery
    /// after an observed sign-out or failure, or an account change).
    ///
    /// An app-server process reads credentials once at start, so the owned transport is
    /// replaced rather than reused. A reading for another or an unknown account is
    /// discarded first; a same-account reading is kept so the display stays in place while
    /// the replacement transport reads. Starts nothing unless the feature is enabled and
    /// observed, and ignores events that predate the latest sign-out.
    package func handleManagedAuthenticationEstablished(accountID: String?, authGeneration: UInt64) {
        if let current = self.authGeneration, authGeneration < current { return }
        // A queued sign-in from before the local fence must not revive the old client.
        if awaitingSignOutSignal, authGeneration == (self.authGeneration ?? 0) { return }
        self.authGeneration = authGeneration
        awaitingSignOutSignal = false
        signOutSuspended = false
        if let snapshot {
            // Kept only when both identities are known and equal: an unidentified reading
            // could belong to any account.
            let established = ProviderAccountKey.codex(accountID: accountID)
            let sameAccount = established.isIdentified && snapshot.accountKey.isIdentified
                && snapshot.accountKey.refersToSameAccount(as: established)
            if !sameAccount {
                self.snapshot = nil
            }
        }
        teardownTransport(clearingTo: snapshot == nil ? (isEnabled ? .idle : .disabled) : nil)
        admission.reset()
        reconcileDisplayLoop()
    }

    /// Restarts observation after a managed-auth transition only when the feature is still
    /// enabled and a UI subscriber is still alive. This deliberately does not create a
    /// background process for an unobserved settings surface.
    package func resumeAfterManagedAuthentication() {
        guard signOutSuspended else { return }
        signOutSuspended = false
        reconcileDisplayLoop()
    }

    /// App-termination fence. The persisted preference is owned by settings; this only stops
    /// the in-memory service and its owned app-server process.
    package func shutdown() {
        setEnabled(false)
    }

    // MARK: - Transport

    /// The read owns startup. Establish push observation once before issuing the
    /// first request so neither the launch nor a failed launch is counted twice.
    private func observeNotifications(_ stream: AsyncStream<CodexQuotaNotification>, generation: UInt64) {
        notificationTask = Task { [weak self] in
            for await notification in stream {
                guard !Task.isCancelled, let self else { return }
                guard notification.method == CodexProviderQuotaMapper.updatedNotificationMethod else { continue }
                await ingestNotification(notification, generation: generation)
            }
            await self?.notificationStreamEnded(generation: generation)
        }
    }

    private func notificationStreamEnded(generation: UInt64) {
        guard !Task.isCancelled, transportGeneration == generation else { return }
        if inFlightRead != nil {
            // A broken pipe is a failed attempt, not a free cancellation/retry.
            inFlightRead?.task.cancel()
            inFlightRead = nil
            handleTransportFailure(ProviderQuotaReadError.transport, generation: generation)
        }
        teardownTransport()
    }

    private func ingestNotification(_ notification: CodexQuotaNotification, generation: UInt64) async {
        guard isEnabled, transportGeneration == generation else { return }
        let accountID = await accountIDProvider()
        guard isEnabled, transportGeneration == generation, acceptsAccount(accountID),
              let delta = CodexProviderQuotaMapper.mapUpdatedNotification(
                  params: notification.params,
                  fallbackAccountID: accountID,
                  observedAt: now()
              ) else { return }
        apply(delta)
    }

    private func teardownTransport(clearingTo clearedStatus: ProviderQuotaStatus? = nil) {
        transportGeneration &+= 1
        lastReadFailed = false
        notificationTask?.cancel()
        notificationTask = nil
        if let inFlightRead {
            inFlightRead.task.cancel()
            // A cancelled read gives its admission back.
            admission.cancel(restoring: inFlightRead.previousAttempt)
        }
        inFlightRead = nil
        publish(clearedStatus ?? settledStatus)
        let client = client
        self.client = nil
        guard let client else { return }
        Task { await client.stop() }
    }

    // MARK: - Reads

    /// Admission and registration are synchronous on this actor. A rejected trigger
    /// cannot even construct an app-server client, including during startup backoff.
    @discardableResult
    private func startRead(_ trigger: ProviderUsageRefreshTrigger, advisory: Bool = false) -> Task<Void, Never>? {
        guard !Task.isCancelled, isEnabled, !signOutSuspended, !subscribers.isEmpty else { return nil }
        let needsDisplay = trigger != .manual && !advisory
        guard !needsDisplay || displayAllowed else { return nil }
        if let current = inFlightRead {
            if !needsDisplay { inFlightRead?.needsDisplay = false }
            return current.task
        }
        let currentTime = now()
        guard admission.permits(trigger, now: currentTime, policy: policy) else { return nil }
        // A manual retry after a failed read must reload credentials from a fresh
        // process. Automatic triggers continue to reuse a healthy transport.
        if trigger == .manual, lastReadFailed { teardownTransport() }
        let previousAttempt = admission.begin(at: currentTime)
        let generation = transportGeneration
        let readClient = client ?? clientFactory()
        client = readClient
        let task = Task { [weak self] in
            guard let self else { return }
            await runRead(client: readClient, generation: generation)
        }
        inFlightRead = InFlightRead(task: task, previousAttempt: previousAttempt, needsDisplay: needsDisplay)
        #if DEBUG
            readCount += 1
        #endif
        publish(snapshot == nil ? .loading : status)
        return task
    }

    /// One read per generation at a time. Only teardown can release the registration
    /// before this method finishes, and it always advances the generation first.
    private func runRead(client: any CodexQuotaAppServerClient, generation: UInt64) async {
        guard transportGeneration == generation else { return }
        do {
            try await client.startIfNeeded()
            guard transportGeneration == generation else {
                // A startup that ignored cancellation may have finished after stop().
                await client.stop()
                return
            }
            if notificationTask == nil {
                let stream = await client.subscribeNotifications()
                guard transportGeneration == generation else { return }
                #if DEBUG
                    clientStartCount += 1
                #endif
                observeNotifications(stream, generation: generation)
            }
        } catch {
            guard transportGeneration == generation else { return }
            inFlightRead = nil
            handleTransportFailure(error, generation: generation)
            teardownTransport()
            return
        }
        do {
            let response = try await client.request(
                method: CodexProviderQuotaMapper.readMethod,
                params: nil,
                timeout: requestTimeout
            )
            await handleReadResponse(response, generation: generation)
        } catch {
            guard transportGeneration == generation else { return }
            inFlightRead = nil
            handleTransportFailure(error, generation: generation)
        }
    }

    private func handleReadResponse(_ response: [String: CodexJSONValue], generation: UInt64) async {
        guard isEnabled, transportGeneration == generation else { return }
        let accountID = await accountIDProvider()
        // `accountIDProvider` suspends; re-check the fence before publishing.
        guard isEnabled, transportGeneration == generation else { return }
        inFlightRead = nil
        let delta = CodexProviderQuotaMapper.mapReadResponse(
            object: response,
            fallbackAccountID: accountID,
            observedAt: now()
        )
        guard acceptsAccount(accountID, reported: delta?.accountKey) else { return }
        admission.succeed()
        guard let delta else {
            // An empty read is not evidence of refilled quota. Keep the last observation aging.
            if snapshot == nil {
                // No usage from this transport; an explicit refresh may replace it.
                lastReadFailed = true
                publish(.unavailable(reason: "Codex did not report usage limits for this account."))
            } else {
                publish(settledStatus)
            }
            return
        }
        apply(delta)
    }

    /// The managed account can change before its transition reaches this actor.
    /// Never attach an old process's anonymous pushes to the new account. Missing
    /// IDs are normal at startup, so reject only explicit identity contradictions.
    private func acceptsAccount(_ accountID: String?, reported: ProviderAccountKey? = nil) -> Bool {
        guard let current = ProviderAccountKey.codex(accountID: accountID).opaqueAccountID else { return true }
        let known = [snapshot?.accountKey.opaqueAccountID, reported?.opaqueAccountID]
        guard known.contains(where: { $0?.utf8.elementsEqual(current.utf8) == false }) else { return true }

        let error = ProviderQuotaReadError.accountInvalidated(retryAt: nil)
        inFlightRead?.task.cancel()
        inFlightRead = nil
        snapshot = nil
        admission.fail(error, now: now(), policy: policy)
        teardownTransport(clearingTo: .unavailable(reason: error.message))
        return false
    }

    private func handleTransportFailure(_ error: Error, generation: UInt64) {
        guard isEnabled, transportGeneration == generation else { return }
        lastReadFailed = true
        admission.fail(nil, now: now(), policy: policy)
        // Keep a previously observed snapshot; it becomes stale via its own horizon rather
        // than being replaced by an error state. The failure is still reported alongside it
        // so surfaces can say the last refresh did not complete.
        if let snapshot {
            publish(.failed(reason: Self.userSafeFailureReason(error), previous: snapshot))
        } else {
            publish(.unavailable(reason: Self.userSafeFailureReason(error)))
        }
    }

    /// Failure text must never carry account values. Transport errors are reduced to a
    /// generic, user-safe sentence.
    package static func userSafeFailureReason(_ error: Error) -> String {
        if error is CancellationError {
            return "Usage lookup was cancelled."
        }
        return "Usage limits are not available right now."
    }

    private func apply(_ delta: ProviderQuotaSnapshotDelta) {
        lastReadFailed = false
        switch ProviderQuotaMerge.apply(delta, to: snapshot) {
        case .accountMismatch:
            // The reading belongs to a different account: discard the old one entirely and
            // start from this delta rather than merging across accounts.
            if case let .merged(fresh) = ProviderQuotaMerge.apply(delta, to: nil) {
                snapshot = fresh
                publish(.loaded(fresh))
            }
        case let .merged(merged):
            snapshot = merged
            publish(.loaded(merged))
        }
    }

    // MARK: - Publication

    /// Equality-gated: an unchanged status publishes nothing, so observers never see a
    /// redundant update.
    private func publish(_ newStatus: ProviderQuotaStatus) {
        status = newStatus
        let next = ProviderUsageUpdate(status: newStatus, isReading: inFlightRead != nil)
        guard next != published else { return }
        published = next
        for subscriber in subscribers.values {
            subscriber.continuation.yield(next)
        }
    }

    #if DEBUG
        func test_status() -> ProviderQuotaStatus {
            status
        }

        func test_readCount() -> Int {
            readCount
        }

        func test_clientStartCount() -> Int {
            clientStartCount
        }

        func test_hasTransport() -> Bool {
            client != nil
        }

        func test_subscriberCount() -> Int {
            subscribers.count
        }

        func test_admission() -> ProviderUsageAdmission {
            admission
        }

        func test_transportGeneration() -> UInt64 {
            transportGeneration
        }

        func test_hasInFlightRead() -> Bool {
            inFlightRead != nil
        }
    #endif
}
