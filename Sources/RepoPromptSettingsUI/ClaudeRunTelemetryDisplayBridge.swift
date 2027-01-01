import Foundation
import RepoPromptProviderQuota

// SEARCH-HELPER: Claude SDK rate_limit_event to usage pill, display overlay forwarding, display consent gate
//
// One app-level subscription that forwards passive Claude run telemetry into the Claude usage
// display feed as a display-only overlay (`ProviderUsageDisplayFeed.applyOverlay`). It runs
// entirely off the main actor.
//
// Consent: the feed applies an overlay only while the user's Claude usage display is
// consented (usage display on + ready CLI usage grant for the current profile — see
// `GlobalSettingsStore.claudeUsageDisplayConsented`), which the composition root pushes via
// `ProviderQuotaUIStore.setDisplayOverlayAllowed`. The diagnostics toggle alone may record
// telemetry but never puts it on the pill.
//
// Display-only: nothing here writes to a quota service, routing observation, or balancing.
// The merge itself still refuses a run from a different credential profile.
package final class ClaudeRunTelemetryDisplayBridge: Sendable {
    private let task: Task<Void, Never>

    package init(telemetry: ClaudeRunRateLimitTelemetryService, feed: ProviderUsageDisplayFeed) {
        task = Task.detached(priority: .utility) { [weak feed] in
            for await status in await telemetry.subscribe() {
                guard !Task.isCancelled, let feed else { return }
                switch status {
                case let .loaded(snapshot):
                    await feed.applyOverlay(snapshot)
                case .disabled:
                    await feed.applyOverlay(nil)
                case .idle, .loading, .unavailable, .failed:
                    continue
                }
            }
        }
    }

    deinit {
        task.cancel()
    }
}
