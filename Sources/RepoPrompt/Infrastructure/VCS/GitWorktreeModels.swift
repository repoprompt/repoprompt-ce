import Foundation
import RepoPromptInstrumentation
import RepoPromptVCS
import RepoPromptWorkspaceContext

// MARK: - App-integrated Worktree Creation Result

public struct GitWorktreeCreateResult: Sendable, Equatable {
    public let descriptor: GitWorktreeDescriptor
    public let includeCopyResult: GitWorktreeIncludeCopyResult?
    public let checkoutReport: GitWorktreeCheckoutReport?
    let initializationReceipt: GitWorktreeCreationReceipt?
    let initializationFallbackReason: WorkspaceRootSeedFallbackReason?

    public init(
        descriptor: GitWorktreeDescriptor,
        includeCopyResult: GitWorktreeIncludeCopyResult? = nil,
        checkoutReport: GitWorktreeCheckoutReport? = nil
    ) {
        self.descriptor = descriptor
        self.includeCopyResult = includeCopyResult
        self.checkoutReport = checkoutReport
        initializationReceipt = nil
        initializationFallbackReason = nil
    }

    init(
        descriptor: GitWorktreeDescriptor,
        includeCopyResult: GitWorktreeIncludeCopyResult?,
        checkoutReport: GitWorktreeCheckoutReport? = nil,
        initializationReceipt: GitWorktreeCreationReceipt?,
        initializationFallbackReason: WorkspaceRootSeedFallbackReason? = nil
    ) {
        self.descriptor = descriptor
        self.includeCopyResult = includeCopyResult
        self.checkoutReport = checkoutReport
        self.initializationReceipt = initializationReceipt
        self.initializationFallbackReason = initializationFallbackReason
    }
}

// MARK: - Git Worktree Mutation Coordinator

actor GitWorktreeMutationCoordinator {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    private var busyKeys: Set<String> = []
    private var waitersByKey: [String: [Waiter]] = [:]
    #if DEBUG
        private var queuedWaiterObservationContinuationsByKey: [
            String: [CheckedContinuation<Void, Never>]
        ] = [:]
    #endif

    func withLock<T: Sendable>(
        key: String,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        #if DEBUG
            let benchmarkMetricTag = WorktreeStartupInstrumentation.currentBenchmarkMetricTag
            let waitStarted = DispatchTime.now().uptimeNanoseconds
        #endif
        try await acquire(key: key)
        #if DEBUG
            let acquired = DispatchTime.now().uptimeNanoseconds
        #endif
        do {
            try Task.checkCancellation()
            let value = try await operation()
            #if DEBUG
                let finished = DispatchTime.now().uptimeNanoseconds
                WorktreeStartupInstrumentation.recordBenchmarkMutationLock(
                    tag: benchmarkMetricTag,
                    queueWaitMicroseconds: (acquired - waitStarted) / 1000,
                    heldMicroseconds: (finished - acquired) / 1000
                )
            #endif
            release(key: key)
            return value
        } catch {
            #if DEBUG
                let finished = DispatchTime.now().uptimeNanoseconds
                WorktreeStartupInstrumentation.recordBenchmarkMutationLock(
                    tag: benchmarkMetricTag,
                    queueWaitMicroseconds: (acquired - waitStarted) / 1000,
                    heldMicroseconds: (finished - acquired) / 1000
                )
            #endif
            release(key: key)
            throw error
        }
    }

    private func acquire(key: String) async throws {
        if !busyKeys.contains(key) {
            busyKeys.insert(key)
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waitersByKey[key, default: []].append(Waiter(id: waiterID, continuation: continuation))
                #if DEBUG
                    let observationContinuations = queuedWaiterObservationContinuationsByKey
                        .removeValue(forKey: key) ?? []
                    for observationContinuation in observationContinuations {
                        observationContinuation.resume()
                    }
                #endif
            }
        } onCancel: {
            Task { await self.cancelWaiter(key: key, id: waiterID) }
        }
    }

    private func release(key: String) {
        guard var waiters = waitersByKey[key], !waiters.isEmpty else {
            busyKeys.remove(key)
            waitersByKey.removeValue(forKey: key)
            return
        }

        let next = waiters.removeFirst()
        waitersByKey[key] = waiters.isEmpty ? nil : waiters
        next.continuation.resume()
    }

    private func cancelWaiter(key: String, id: UUID) {
        guard var waiters = waitersByKey[key],
              let index = waiters.firstIndex(where: { $0.id == id })
        else { return }

        let waiter = waiters.remove(at: index)
        waitersByKey[key] = waiters.isEmpty ? nil : waiters
        waiter.continuation.resume(throwing: CancellationError())
    }

    #if DEBUG
        func waitForQueuedWaiterForTesting(key: String) async {
            if waitersByKey[key]?.isEmpty == false {
                return
            }
            await withCheckedContinuation { continuation in
                queuedWaiterObservationContinuationsByKey[key, default: []].append(continuation)
            }
        }
    #endif
}
