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

    /// Identifies one read so a late completion cannot clear a newer read's registration.
    private struct InFlightRead {
        let id: UUID
        let task: Task<Void, Never>
        let previousAttempt: Date?
    }

    private var isEnabled = false
    private var appActive = true
    private var client: (any CodexQuotaAppServerClient)?
    private var notificationTask: Task<Void, Never>?
    private var primingTask: Task<Void, Never>?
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
    /// Managed-auth generation the latest sign-out moved to. Authentication events from an
    /// earlier generation predate that sign-out and are ignored, so a later sign-out always
    /// wins over an earlier sign-in that is delivered late.
    private var signOutAuthGeneration: UInt64?
    /// Transport generation of the most recent read start, so a new transport's priming read
    /// does not repeat a read that an explicit refresh already issued on it.
    private var readStartedGeneration: UInt64?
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
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.policy = policy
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
        startIfPossible()
        reconcileDisplayLoop()
        return stream
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
        reconcileDisplayLoop()
        // No observation means no reason to hold a process open.
        if subscribers.isEmpty {
            teardownTransport()
        }
    }

    private var hasDisplayDemand: Bool {
        subscribers.values.contains { $0.demand == .display }
    }

    private func reconcileDisplayLoop() {
        if isEnabled, appActive, hasDisplayDemand {
            displayLoop.start(interval: policy.evaluationInterval) { [weak self] in
                guard let self else { return false }
                await evaluateDisplayCadence()
                return true
            }
        } else {
            displayLoop.stop()
        }
    }

    /// Also recovers a surface that has no reading yet (for example after a transport that
    /// ended mid-read), always under the shared automatic admission.
    private func evaluateDisplayCadence() async {
        guard isEnabled, appActive, hasDisplayDemand, inFlightRead == nil else { return }
        let currentTime = now()
        guard ProviderUsageDisplayCadence.refreshDue(for: snapshot, policy: policy, now: currentTime) <= currentTime,
              admission.permits(.display, now: currentTime, policy: policy) else { return }
        startIfPossible()
        await performRead(trigger: .display)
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
            startIfPossible()
        } else {
            snapshot = nil
            teardownTransport()
            admission.reset()
            publish(.disabled)
        }
        reconcileDisplayLoop()
    }

    /// Never waits for a read: becoming active schedules the foreground trigger separately.
    package func setAppActive(_ active: Bool) {
        guard appActive != active else { return }
        appActive = active
        reconcileDisplayLoop()
        if active { Task { await self.refresh(.foreground) } }
    }

    package func refresh(_ trigger: ProviderUsageRefreshTrigger) async {
        switch trigger {
        case .manual: await refreshNow()
        case .display: await evaluateDisplayCadence()
        case .foreground: await refreshOnForeground()
        case .activity:
            guard isEnabled, hasDisplayDemand else { return }
            startIfPossible()
            await performRead(trigger: .activity)
        }
    }

    /// Explicit user refresh.
    ///
    /// Requires a live observer: a refresh raced against surface teardown must not construct
    /// or retain a transport that nothing is watching and nothing will later stop.
    private func refreshNow() async {
        guard isEnabled, !subscribers.isEmpty else { return }
        // A failed read may come from a process whose cached credentials no longer match the
        // managed account (for example, access restored or a fresh sign-in in another
        // process). Only this explicit user action replaces it; automatic and foreground
        // refreshes keep reusing the current transport. The snapshot is kept, so the display
        // does not lose its last value while the replacement reads.
        if lastReadFailed, inFlightRead == nil {
            teardownTransport()
        }
        // A previously failed notification loop is re-established here rather than by a timer.
        startIfPossible(allowPassive: true)
        await performRead(trigger: .manual)
    }

    /// Bounded foreground trigger: spends a read only after the automatic gap.
    private func refreshOnForeground() async {
        guard isEnabled, hasDisplayDemand, admission.permits(.foreground, now: now(), policy: policy) else { return }
        // An ended notification stream discards its client. Foreground recovery must restore
        // push observation as well as perform one read, otherwise the replacement client
        // becomes read-only until another explicit refresh or surface reactivation.
        startIfPossible()
        await performRead(trigger: .foreground)
    }

    /// Activity-triggered advisory demand, not a user click. No timer or automatic retry.
    package func refreshForAdvisory() async {
        guard !Task.isCancelled, isEnabled, !subscribers.isEmpty, inFlightRead == nil else { return }
        if let lastAttempt = admission.lastAttempt, now().timeIntervalSince(lastAttempt) < policy.advisoryMinimumAge { return }
        guard admission.permits(.display, now: now(), policy: policy) else { return }
        startIfPossible(allowPassive: true)
        await performRead(trigger: .display)
    }

    /// Account switch or sign-out. The prior account's snapshot is discarded rather than
    /// migrated, and the transport is torn down.
    ///
    /// - Parameter authGeneration: the managed-auth generation the sign-out moved to, when
    ///   the authority reports it. Authentication events from earlier generations are
    ///   ignored afterwards.
    package func handleSignOutOrAccountChange(authGeneration: UInt64? = nil) {
        if let authGeneration {
            signOutAuthGeneration = max(signOutAuthGeneration ?? 0, authGeneration)
        }
        snapshot = nil
        teardownTransport()
        admission.reset()
        publish(isEnabled ? .idle : .disabled)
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
        if let signOutAuthGeneration, authGeneration < signOutAuthGeneration { return }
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
        teardownTransport()
        admission.reset()
        if snapshot == nil {
            publish(isEnabled ? .idle : .disabled)
        }
        startIfPossible()
    }

    /// Restarts observation after a managed-auth transition only when the feature is still
    /// enabled and a UI subscriber is still alive. This deliberately does not create a
    /// background process for an unobserved settings surface.
    package func resumeAfterManagedAuthentication() {
        startIfPossible()
    }

    /// App-termination fence. The persisted preference is owned by settings; this only stops
    /// the in-memory service and its owned app-server process.
    package func shutdown() {
        isEnabled = false
        snapshot = nil
        teardownTransport()
        admission.reset()
        displayLoop.stop()
        publish(.disabled)
    }

    // MARK: - Transport

    /// Starts push observation. Display demand starts it; passive subscribers only through an
    /// explicit acquisition (`allowPassive`: manual or admitted advisory). The priming read is
    /// admitted like any automatic read, so repeated surface churn or a replaced transport
    /// cannot bypass the gap or failure backoff.
    private func startIfPossible(allowPassive: Bool = false) {
        guard isEnabled, hasDisplayDemand || (allowPassive && !subscribers.isEmpty), notificationTask == nil else { return }

        let client = client ?? clientFactory()
        self.client = client
        let generation = transportGeneration

        // Subscribe before priming so an update arriving between transport start and the
        // first read is not lost.
        notificationTask = Task { [weak self] in
            guard let self else { return }
            await runNotificationLoop(client: client, generation: generation)
        }
        primingTask = Task { [weak self] in
            guard let self else { return }
            await performRead(trigger: .display, expectedGeneration: generation)
            await finishPrimingRead(generation: generation)
        }
    }

    private func finishPrimingRead(generation: UInt64) {
        guard transportGeneration == generation else { return }
        primingTask = nil
    }

    private func runNotificationLoop(client: any CodexQuotaAppServerClient, generation: UInt64) async {
        do {
            try await client.startIfNeeded()
        } catch {
            // A superseded client's failure must not poison its replacement.
            guard !Task.isCancelled, transportGeneration == generation else { return }
            handleTransportFailure(error, generation: generation)
            await discardNotificationClient(client, generation: generation)
            return
        }
        #if DEBUG
            clientStartCount += 1
        #endif
        let stream = await client.subscribeNotifications()
        for await notification in stream {
            if Task.isCancelled { return }
            guard notification.method == CodexProviderQuotaMapper.updatedNotificationMethod else { continue }
            await ingestNotification(notification)
        }
        await discardNotificationClient(client, generation: generation)
    }

    /// Drops an unexpectedly terminated transport rather than retaining a potentially sticky
    /// failed client. A later explicit/lifecycle trigger (or the admitted display cadence)
    /// creates a fresh isolated client, so this cannot become a polling loop.
    private func discardNotificationClient(_ client: any CodexQuotaAppServerClient, generation: UInt64) async {
        // A teardown already retired (and stopped) a superseded transport.
        guard !Task.isCancelled, transportGeneration == generation else { return }
        // Retiring this transport invalidates any read still riding on it; that read gives
        // its admission back and must not leave the surface stuck loading.
        transportGeneration &+= 1
        lastReadFailed = false
        notificationTask = nil
        primingTask?.cancel()
        primingTask = nil
        if let inFlightRead {
            inFlightRead.task.cancel()
            admission.cancel(restoring: inFlightRead.previousAttempt)
        }
        inFlightRead = nil
        publish(settledStatus)
        self.client = nil
        await client.stop()
    }

    private func ingestNotification(_ notification: CodexQuotaNotification) async {
        guard isEnabled else { return }
        let generation = transportGeneration
        let accountID = await accountIDProvider()
        // `accountIDProvider` suspends; a teardown may have landed meanwhile.
        guard isEnabled, transportGeneration == generation, let delta = CodexProviderQuotaMapper.mapUpdatedNotification(
            params: notification.params,
            fallbackAccountID: accountID,
            observedAt: now()
        ) else { return }
        apply(delta)
    }

    private func teardownTransport() {
        transportGeneration &+= 1
        lastReadFailed = false
        notificationTask?.cancel()
        notificationTask = nil
        primingTask?.cancel()
        primingTask = nil
        if let inFlightRead {
            inFlightRead.task.cancel()
            // A cancelled read gives its admission back.
            admission.cancel(restoring: inFlightRead.previousAttempt)
        }
        inFlightRead = nil
        publish(settledStatus)
        let client = client
        self.client = nil
        guard let client else { return }
        Task { await client.stop() }
    }

    // MARK: - Reads

    /// Issues one account read under the shared admission for `trigger`.
    ///
    /// Every caller requires a live observer. An unobserved read would construct a transport
    /// that no `removeSubscriber` teardown will ever reclaim, so the observer check is the
    /// single admission point rather than a per-caller decision.
    private func performRead(trigger: ProviderUsageRefreshTrigger, expectedGeneration: UInt64? = nil) async {
        guard !Task.isCancelled, isEnabled, !subscribers.isEmpty else { return }
        if let expectedGeneration, expectedGeneration != transportGeneration { return }
        if let inFlightRead {
            // Single-flight: join the in-flight read instead of issuing a duplicate.
            await inFlightRead.task.value
            return
        }
        // The priming read only exists to give a new transport its first reading. If an
        // explicit read on this transport already started (and possibly finished), it is
        // satisfied.
        if let expectedGeneration, readStartedGeneration == expectedGeneration { return }
        let currentTime = now()
        guard admission.permits(trigger, now: currentTime, policy: policy) else { return }

        let previousAttempt = admission.begin(at: currentTime)
        readStartedGeneration = transportGeneration

        let generation = transportGeneration
        let installedClientForThisRead = client == nil
        let readClient = client ?? clientFactory()
        client = readClient

        let readID = UUID()
        let task = Task { [weak self, requestTimeout] in
            guard let self else { return }
            do {
                try await readClient.startIfNeeded()
                try Task.checkCancellation()
                let response = try await readClient.request(
                    method: CodexProviderQuotaMapper.readMethod,
                    params: nil,
                    timeout: requestTimeout
                )
                await handleReadResponse(response, generation: generation)
            } catch {
                await handleTransportFailure(error, generation: generation)
            }
        }
        inFlightRead = InFlightRead(id: readID, task: task, previousAttempt: previousAttempt)
        #if DEBUG
            readCount += 1
        #endif
        publish(snapshot == nil ? .loading : status)
        await task.value

        // Only clear the registration this call created. After a teardown/restart the field
        // may already hold a newer read, and clearing it would unfence that read's
        // single-flight guarantee.
        if inFlightRead?.id == readID {
            inFlightRead = nil
            publish(settledStatus)
        }

        // A teardown that interleaved with this read has already stopped whatever `client`
        // held at the time. If this read is the one that installed the transport, stop it
        // here too so an interleave cannot leave a live process behind. `stop()` is safe to
        // call on an already-stopped transport.
        if installedClientForThisRead, transportGeneration != generation {
            await readClient.stop()
        }
    }

    private func handleReadResponse(_ response: [String: CodexJSONValue], generation: UInt64) async {
        guard isEnabled, transportGeneration == generation else { return }
        let accountID = await accountIDProvider()
        // `accountIDProvider` suspends; re-check the fence before publishing.
        guard isEnabled, transportGeneration == generation else { return }
        admission.succeed()
        guard let delta = CodexProviderQuotaMapper.mapReadResponse(
            object: response,
            fallbackAccountID: accountID,
            observedAt: now()
        ) else {
            // An empty read is not evidence of refilled quota. Keep the last observation
            // aging, unless the managed identity now contradicts the recorded account.
            if let snapshot, let accountID,
               !snapshot.accountKey.refersToSameAccount(as: .codex(accountID: accountID))
            {
                self.snapshot = nil
            }
            if snapshot == nil {
                // No usage from this transport; an explicit refresh may replace it.
                lastReadFailed = true
                publish(.unavailable(reason: "Codex did not report usage limits for this account."))
            }
            return
        }
        apply(delta)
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
