import Foundation
import Observation
import RepoPromptProviderQuota

// SEARCH-HELPER: provider quota UI store, observable quota state, equality gated publication
//
// Thin MainActor shell over `ProviderUsageDisplayFeed`.
//
// Main-actor work is limited to: tracking which surfaces are on screen, reading two cheap
// settings booleans, sending a latest-wins mode to the feed, and compare-and-assign of
// already-projected values. Subscription, projection, the SDK display overlay, wording aging,
// and every refresh decision run off the main actor (feed + provider service).
//
// Enablement (acquisition consent) is not owned here: the app composition root applies it to
// the provider service. This store only decides whether its surfaces observe or hide.
//
// Indicator stickiness: once `indicatorState` is non-nil it only becomes nil again through
// hiding (display off, or the usage source disabled / not set up).

@MainActor
@Observable
package final class ProviderQuotaUIStore {
    package private(set) var state: ProviderQuotaViewState = .hidden
    package private(set) var isRefreshing = false
    package private(set) var indicatorState: ProviderQuotaIndicatorState?
    package private(set) var bucketIndicatorStates: [ProviderQuotaBucketID: ProviderQuotaIndicatorState] = [:]

    /// How often the feed re-projects existing data so relative wording can age, while a
    /// surface is on screen. Off the main actor; only a changed projection reaches it.
    package nonisolated static let freshnessRevalidationInterval: TimeInterval = 60

    /// The off-main pipeline. Exposed so app-level producers (Claude SDK telemetry) can feed
    /// it directly without hopping through the main actor.
    package nonisolated let feed: ProviderUsageDisplayFeed
    @ObservationIgnored private let settingsProvider: @MainActor () -> Bool
    @ObservationIgnored private let presentationProvider: @MainActor () -> Bool
    @ObservationIgnored private var presentationEnabled: Bool?
    @ObservationIgnored private let defaultSurfaceID = UUID()
    @ObservationIgnored private var activeSurfaceIDs: Set<UUID> = []
    @ObservationIgnored private var mode: ProviderUsageDisplayFeed.Mode = .paused
    @ObservationIgnored private var modeSequence: UInt64 = 0
    @ObservationIgnored private var overlayAllowed: Bool?
    @ObservationIgnored private var overlaySequence: UInt64 = 0
    @ObservationIgnored private var feedState = ProviderQuotaDisplayState.hidden
    @ObservationIgnored private var outputTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// Feed commands are applied strictly in the order they were issued (each waits for the
    /// previous). They are all non-blocking on the feed, so the chain never stalls.
    @ObservationIgnored private var commandTail: Task<Void, Never>?

    private var isActive: Bool {
        !activeSurfaceIDs.isEmpty
    }

    package init(
        service: any ProviderQuotaObserving,
        settingsProvider: @escaping @MainActor () -> Bool,
        presentationProvider: @escaping @MainActor () -> Bool = { true },
        detailBucketIDs: [ProviderQuotaBucketID] = [],
        now: @escaping @Sendable () -> Date = { Date() },
        freshnessInterval: TimeInterval = ProviderQuotaUIStore.freshnessRevalidationInterval
    ) {
        self.settingsProvider = settingsProvider
        self.presentationProvider = presentationProvider
        let feed = ProviderUsageDisplayFeed(
            service: service,
            detailBucketIDs: detailBucketIDs,
            now: now,
            agingInterval: freshnessInterval
        )
        self.feed = feed
        outputTask = Task { [weak self] in
            for await output in feed.outputs {
                guard !Task.isCancelled else { return }
                self?.receive(output)
            }
        }
    }

    deinit {
        outputTask?.cancel()
        refreshTask?.cancel()
    }

    // MARK: - Surface lifetime

    /// Called when a surface appears. Observes only when the source is set up and display is on.
    package func activate(surfaceID: UUID? = nil) {
        activeSurfaceIDs.insert(surfaceID ?? defaultSurfaceID)
        reconcile(enabled: settingsProvider())
    }

    /// Called when a surface disappears. The shared projection may be visible in several
    /// windows; only the last disappearing surface pauses observation.
    package func deactivate(surfaceID: UUID? = nil) {
        activeSurfaceIDs.remove(surfaceID ?? defaultSurfaceID)
        guard !isActive, mode == .observing else { return }
        setMode(.paused)
    }

    /// Reflects a settings toggle without requiring the view to be rebuilt.
    package func setEnabled(_ enabled: Bool) {
        reconcile(enabled: enabled)
    }

    /// Presentation never changes acquisition consent. Hiding releases observation without
    /// clearing the provider's cache or granting/revoking credentials.
    package func setPresentationEnabled(_ enabled: Bool) {
        presentationEnabled = enabled
        reconcile(enabled: settingsProvider())
    }

    /// Hidden only for a hide reason (source off or display off); otherwise observing while a
    /// surface is on screen, and paused (keeping the sticky projection) while none is.
    private func reconcile(enabled: Bool) {
        guard enabled, presentationEnabled ?? presentationProvider() else {
            setMode(.hidden)
            return
        }
        if isActive {
            setMode(.observing)
        } else if mode == .observing {
            setMode(.paused)
        }
    }

    private func setMode(_ next: ProviderUsageDisplayFeed.Mode) {
        guard next != mode else { return }
        mode = next
        modeSequence &+= 1
        let sequence = modeSequence
        if next != .observing {
            // A surface that disappears mid-refresh must not come back stuck in a spinner.
            refreshTask?.cancel()
            refreshTask = nil
            if isRefreshing { isRefreshing = false }
        }
        if next == .hidden {
            // Synchronous: hiding is visible immediately; older feed outputs are dropped by epoch.
            feedState = .hidden
        } else if next == .observing, feedState != .hidden {
            // A paused store can miss a sign-out or account switch. Make the pill
            // neutral immediately, before the first replay on the new subscription.
            feedState = ProviderQuotaDisplayState(
                view: .loading, indicator: feedState.indicator == nil ? nil : .unavailable, buckets: [:]
            )
        }
        publish()
        enqueue { feed in await feed.setMode(next, sequence: sequence) }
    }

    private func enqueue(_ command: @escaping @Sendable (ProviderUsageDisplayFeed) async -> Void) {
        let previous = commandTail
        commandTail = Task { [feed] in
            await previous?.value
            await command(feed)
        }
    }

    // MARK: - Actions

    /// Manual refresh (Settings → Refresh, pill → Refresh usage). A hidden surface never
    /// spends a read. The provider applies its manual gap and single flight.
    package func refresh() {
        guard mode == .observing, state != .hidden, !isRefreshing else { return }
        isRefreshing = true
        publish()
        // Runs after already-issued mode commands (so it is not dropped), but outside the
        // command chain, so a long read never delays later mode changes.
        let pending = commandTail
        refreshTask = Task { [weak self, feed] in
            await pending?.value
            guard !Task.isCancelled else { return }
            await feed.refresh()
            guard !Task.isCancelled, let self else { return }
            isRefreshing = false
            refreshTask = nil
            publish()
        }
    }

    /// Passive telemetry for display only; forwarded to the off-main feed.
    package func applyDisplayOverlay(_ overlay: ProviderQuotaSnapshot?) {
        enqueue { feed in await feed.applyOverlay(overlay) }
    }

    /// Display consent for the overlay (latest wins).
    package func setDisplayOverlayAllowed(_ allowed: Bool) {
        guard overlayAllowed != allowed else { return }
        overlayAllowed = allowed
        overlaySequence &+= 1
        let sequence = overlaySequence
        enqueue { feed in await feed.setOverlayAllowed(allowed, sequence: sequence) }
    }

    /// Re-projects against the current time now (tests; the feed also ticks on its own).
    package func revalidateFreshness() {
        enqueue { feed in await feed.reproject() }
    }

    // MARK: - Publication

    private func receive(_ output: ProviderUsageDisplayFeed.Output) {
        guard output.epoch == modeSequence else { return }
        feedState = output.state
        publish()
    }

    /// Equality gate: assigning an identical value would still trigger Observation invalidation.
    private func publish() {
        if feedState.view != state { state = feedState.view }
        var indicator = feedState.indicator
        var buckets = feedState.buckets
        if isRefreshing {
            indicator?.isUpdating = true
            for key in buckets.keys {
                buckets[key]?.isUpdating = true
            }
        }
        if indicator != indicatorState { indicatorState = indicator }
        if buckets != bucketIndicatorStates { bucketIndicatorStates = buckets }
    }
}
