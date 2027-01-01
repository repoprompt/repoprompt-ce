import Foundation
@testable import RepoPromptProviderQuota

extension ProviderQuotaObserving {
    /// Test convenience: the distinct statuses of one subscription. Terminating the returned
    /// stream terminates the underlying subscription (and so releases the provider lease).
    func statusStream(_ demand: ProviderUsageDemand = .display) async -> AsyncStream<ProviderQuotaStatus> {
        let updates = await subscribe(demand)
        let (stream, continuation) = AsyncStream<ProviderQuotaStatus>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            var last: ProviderQuotaStatus?
            for await update in updates where update.status != last {
                last = update.status
                continuation.yield(update.status)
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}
