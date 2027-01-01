import Foundation
import RepoPromptProviderQuota

// SEARCH-HELPER: usage pill display feed, off-main projection, SDK overlay merge, wording aging
//
// Off-main display pipeline for one provider. It owns everything between the provider
// service and the MainActor store:
//  - the `.display` subscription (which drives the provider's own refresh cadence),
//  - the display-only Claude SDK overlay (consent-gated; never seen by services, routing,
//    or balancing),
//  - projection to view + indicator state, including indicator stickiness and detail buckets,
//  - the slow re-projection tick that lets relative wording age.
//
// It emits a whole `ProviderQuotaDisplayState` only when the projection changed, so the main
// actor does nothing but compare-and-assign. Refresh scheduling is not here at all; the
// provider service owns it.

/// Everything a usage surface renders, already projected.
package struct ProviderQuotaDisplayState: Equatable {
    package var view: ProviderQuotaViewState
    package var indicator: ProviderQuotaIndicatorState?
    package var buckets: [ProviderQuotaBucketID: ProviderQuotaIndicatorState]

    package init(
        view: ProviderQuotaViewState,
        indicator: ProviderQuotaIndicatorState?,
        buckets: [ProviderQuotaBucketID: ProviderQuotaIndicatorState]
    ) {
        self.view = view
        self.indicator = indicator
        self.buckets = buckets
    }

    package static let hidden = Self(view: .hidden, indicator: nil, buckets: [:])
}

package actor ProviderUsageDisplayFeed {
    package enum Mode: Equatable {
        /// Display off or source not consented: no observation, everything cleared.
        case hidden
        /// No surface on screen: no observation; the last projection is kept.
        case paused
        /// At least one surface on screen.
        case observing
    }

    /// `epoch` is the sequence number of the mode request this output reflects, so the
    /// MainActor store can drop outputs computed before its latest mode change.
    package struct Output: Equatable {
        package let epoch: UInt64
        package let state: ProviderQuotaDisplayState
    }

    package nonisolated let outputs: AsyncStream<Output>
    private nonisolated let continuation: AsyncStream<Output>.Continuation
    private let service: any ProviderQuotaObserving
    private let detailBucketIDs: [ProviderQuotaBucketID]
    private let now: @Sendable () -> Date
    private let agingInterval: TimeInterval

    private var mode: Mode = .paused
    private var epoch: UInt64 = 0
    private var observation: Task<Void, Never>?
    private var observationToken: UUID?
    private var aging: Task<Void, Never>?
    private var update = ProviderUsageUpdate.disabled
    private var overlay: ProviderQuotaSnapshot?
    private var overlayAllowed = false
    private var overlayAllowedSequence: UInt64 = 0
    private var state = ProviderQuotaDisplayState.hidden

    package init(
        service: any ProviderQuotaObserving,
        detailBucketIDs: [ProviderQuotaBucketID] = [],
        now: @escaping @Sendable () -> Date = { Date() },
        agingInterval: TimeInterval = 60
    ) {
        self.service = service
        self.detailBucketIDs = detailBucketIDs
        self.now = now
        self.agingInterval = agingInterval
        let stream = AsyncStream<Output>.makeStream(bufferingPolicy: .bufferingNewest(1))
        outputs = stream.stream
        continuation = stream.continuation
    }

    deinit {
        observation?.cancel()
        aging?.cancel()
        continuation.finish()
    }

    // MARK: - Inputs

    /// Latest-wins: requests may arrive out of order from separate tasks, so an older
    /// sequence number is ignored.
    package func setMode(_ mode: Mode, sequence: UInt64) {
        guard sequence > epoch else { return }
        epoch = sequence
        self.mode = mode
        switch mode {
        case .observing:
            // There was no account subscription while paused. Wait for its replay
            // before attributing a percentage to this new observation.
            if observation == nil, update.status.snapshot != nil {
                update = ProviderUsageUpdate(status: .idle, isReading: false)
            }
            startObserving()
        case .paused:
            // Keep the last projection as is (no re-aging while nothing is on screen); only
            // drop the in-flight marker, since this surface no longer observes the read.
            stopObserving()
            update = ProviderUsageUpdate(status: update.status, isReading: false)
            state.indicator?.isUpdating = false
            for key in state.buckets.keys {
                state.buckets[key]?.isUpdating = false
            }
            continuation.yield(Output(epoch: epoch, state: state))
            return
        case .hidden:
            stopObserving()
            update = .disabled
            overlay = nil
        }
        projectAndEmit(force: true)
    }

    /// Explicit user refresh. The provider applies its manual admission and single flight.
    package func refresh() async {
        guard mode == .observing else { return }
        await service.refresh(.manual)
    }

    /// Passive Claude SDK telemetry for display only. Folded per window so a new run or an
    /// event without utilization never regresses a newer displayed value. `nil` clears.
    package func applyOverlay(_ incoming: ProviderQuotaSnapshot?) {
        guard overlayAllowed || incoming == nil else { return }
        let next = incoming.flatMap { ProviderQuotaDisplayOverlay.accumulate($0, into: overlay) }
        guard next != overlay else { return }
        overlay = next
        // Accumulate while nothing is on screen; returning to `.observing` re-projects.
        if mode == .observing { projectAndEmit() }
    }

    /// Display consent for the overlay. Revoking clears it immediately.
    package func setOverlayAllowed(_ allowed: Bool, sequence: UInt64) {
        guard sequence > overlayAllowedSequence else { return }
        overlayAllowedSequence = sequence
        overlayAllowed = allowed
        if !allowed, overlay != nil {
            overlay = nil
            if mode == .observing { projectAndEmit() }
        }
    }

    /// Re-projects against the current time (relative wording, freshness).
    package func reproject() {
        guard mode == .observing else { return }
        projectAndEmit()
    }

    // MARK: - Observation

    private func startObserving() {
        if observation == nil {
            let token = UUID()
            observationToken = token
            observation = Task { [weak self, service] in
                let stream = await service.subscribe(.display)
                for await update in stream {
                    guard !Task.isCancelled, let self else { return }
                    await receive(update, token: token)
                }
            }
        }
        if aging == nil, agingInterval > 0 {
            let nanoseconds = UInt64(agingInterval * 1_000_000_000)
            aging = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: nanoseconds)
                    guard !Task.isCancelled, let self else { return }
                    await reproject()
                }
            }
        }
    }

    private func stopObserving() {
        observationToken = nil
        observation?.cancel()
        observation = nil
        aging?.cancel()
        aging = nil
    }

    private func receive(_ update: ProviderUsageUpdate, token: UUID) {
        guard observationToken == token else { return }
        self.update = update
        // A cleared snapshot (account change, sign-out, disable) retires any overlay with it.
        if update.status.snapshot == nil { overlay = nil }
        projectAndEmit()
    }

    private func projectAndEmit(force: Bool = false) {
        let next = ProviderQuotaDisplayProjection.project(
            status: update.status,
            overlay: overlay,
            isReading: update.isReading,
            detailBucketIDs: detailBucketIDs,
            previous: state,
            now: now()
        )
        guard force || next != state else { return }
        state = next
        continuation.yield(Output(epoch: epoch, state: next))
    }
}

/// Pure projection from provider status (+ display overlay) to what a surface renders.
package enum ProviderQuotaDisplayProjection {
    /// The provider status with any display overlay applied.
    package static func displayStatus(_ status: ProviderQuotaStatus, overlay: ProviderQuotaSnapshot?) -> ProviderQuotaStatus {
        guard let overlay else { return status }
        switch status {
        case let .loaded(snapshot):
            return .loaded(ProviderQuotaDisplayOverlay.merge(overlay, onto: snapshot))
        case let .failed(reason, previous?):
            return .failed(reason: reason, previous: ProviderQuotaDisplayOverlay.merge(overlay, onto: previous))
        default:
            return status
        }
    }

    /// Indicator stickiness: once shown, the indicator only disappears through `.disabled`.
    /// Aging, passed resets, refreshes, failed reads, and cleared snapshots change its
    /// freshness and flags instead.
    package static func project(
        status rawStatus: ProviderQuotaStatus,
        overlay: ProviderQuotaSnapshot?,
        isReading: Bool,
        detailBucketIDs: [ProviderQuotaBucketID],
        previous: ProviderQuotaDisplayState,
        now: Date
    ) -> ProviderQuotaDisplayState {
        let status = displayStatus(rawStatus, overlay: overlay)
        let view = ProviderQuotaPresenter.viewState(for: status, now: now)
        let showsDetailsOnlyIndicator = !detailBucketIDs.isEmpty
        let wasShown = previous.indicator != nil || showsDetailsOnlyIndicator
        let isUpdating = isReading || status == .loading
        var indicator: ProviderQuotaIndicatorState?
        var buckets: [ProviderQuotaBucketID: ProviderQuotaIndicatorState] = [:]

        switch status {
        case .disabled:
            indicator = nil
        case let .loaded(snapshot):
            indicator = ProviderQuotaIndicatorState.project(snapshot, now: now) ?? (wasShown ? .unavailable : nil)
            for bucketID in detailBucketIDs {
                if var bucketState = ProviderQuotaIndicatorState.project(snapshot, now: now, bucketID: bucketID) {
                    bucketState.isUpdating = isUpdating
                    buckets[bucketID] = bucketState
                }
            }
        case let .failed(_, previousSnapshot?):
            indicator = ProviderQuotaIndicatorState.project(previousSnapshot, now: now) ?? (wasShown ? .unavailable : nil)
            indicator?.refreshFailed = true
            for bucketID in detailBucketIDs {
                if var bucketState = ProviderQuotaIndicatorState.project(previousSnapshot, now: now, bucketID: bucketID) {
                    bucketState.refreshFailed = true
                    bucketState.isUpdating = isUpdating
                    buckets[bucketID] = bucketState
                }
            }
        case .idle, .loading, .unavailable, .failed(_, .none):
            indicator = wasShown ? .unavailable : nil
        }
        indicator?.isUpdating = isUpdating
        return ProviderQuotaDisplayState(view: view, indicator: indicator, buckets: buckets)
    }
}
