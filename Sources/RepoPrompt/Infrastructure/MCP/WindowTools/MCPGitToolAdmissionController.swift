import Foundation
import os
import RepoPromptDomainRuntime
import RepoPromptVCS

/// Tool-level Git admission keyed by canonical repository identity. The lower-level WI-9
/// GitProcessAdmissionController remains the global/per-repository subprocess budget.
final class MCPGitToolAdmissionController: Sendable {
    struct Lease: Equatable {
        fileprivate let id: UUID
        fileprivate let repositoryKeys: [String]
    }

    private struct Waiter {
        let id: UUID
        let repositoryKeys: [String]
        let continuation: CheckedContinuation<Lease, Error>
    }

    private struct State {
        var activeByRepository: [String: Int] = [:]
        var activeLeaseIDs: Set<UUID> = []
        var waiters: [Waiter] = []
    }

    static let shared = MCPGitToolAdmissionController(
        perRepositoryLimit: MCPDomainToolAdmissionLimits.gitReadPerRepository
    )

    let perRepositoryLimit: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(perRepositoryLimit: Int) {
        precondition(perRepositoryLimit > 0)
        self.perRepositoryLimit = perRepositoryLimit
    }

    func acquire(repositoryRoots: [URL]) async throws -> Lease {
        try await acquire(repositoryKeys: repositoryRoots.map(Self.repositoryKey(for:)))
    }

    func acquire(repositoryKeys rawKeys: [String]) async throws -> Lease {
        let repositoryKeys = Array(Set(rawKeys.map(Self.canonicalRepositoryKey))).sorted()
        precondition(!repositoryKeys.isEmpty)
        try Task.checkCancellation()

        if let immediate = tryAcquireImmediate(repositoryKeys) {
            return immediate
        }

        let waiterID = UUID()
        let lease = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Lease, Error>) in
                enum Decision {
                    case cancelled
                    case immediate(Lease)
                    case queued
                }
                let decision: Decision = state.withLock { current in
                    if Task.isCancelled {
                        return .cancelled
                    }
                    if Self.canAcquire(repositoryKeys, activeByRepository: current.activeByRepository, limit: perRepositoryLimit) {
                        return .immediate(Self.activate(repositoryKeys, state: &current))
                    }
                    current.waiters.append(Waiter(
                        id: waiterID,
                        repositoryKeys: repositoryKeys,
                        continuation: continuation
                    ))
                    return .queued
                }
                switch decision {
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                case let .immediate(lease):
                    continuation.resume(returning: lease)
                case .queued:
                    break
                }
            }
        } onCancel: {
            cancelWaiter(waiterID)
        }
        do {
            try Task.checkCancellation()
            return lease
        } catch {
            release(lease)
            throw error
        }
    }

    func release(_ lease: Lease) {
        let admitted: [(CheckedContinuation<Lease, Error>, Lease)] = state.withLock { current in
            guard current.activeLeaseIDs.remove(lease.id) != nil else { return [] }
            for key in lease.repositoryKeys {
                let next = max(0, (current.activeByRepository[key] ?? 0) - 1)
                if next == 0 {
                    current.activeByRepository.removeValue(forKey: key)
                } else {
                    current.activeByRepository[key] = next
                }
            }
            return Self.drainAdmittableWaiters(state: &current, limit: perRepositoryLimit)
        }
        for (continuation, nextLease) in admitted {
            continuation.resume(returning: nextLease)
        }
    }

    func activeCount(repositoryRoot: URL) -> Int {
        let key = Self.repositoryKey(for: repositoryRoot)
        return state.withLock { $0.activeByRepository[key] ?? 0 }
    }

    func activeCount(repositoryKey: String) -> Int {
        let key = Self.canonicalRepositoryKey(repositoryKey)
        return state.withLock { $0.activeByRepository[key] ?? 0 }
    }

    func waiterCount() -> Int {
        state.withLock { $0.waiters.count }
    }

    static func repositoryKey(for checkoutRoot: URL) -> String {
        let standardizedRoot = checkoutRoot.standardizedFileURL
        let repositoryIdentity = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: standardizedRoot)?.commonDir
            ?? standardizedRoot
        return canonicalRepositoryKey(repositoryIdentity.path)
    }

    private static func canonicalRepositoryKey(_ key: String) -> String {
        URL(fileURLWithPath: key)
            .resolvingSymlinksInPath()
            .standardizedFileURL.path.lowercased()
    }

    private func tryAcquireImmediate(_ repositoryKeys: [String]) -> Lease? {
        state.withLock { current in
            // Release reserves slots for all admissible waiters under this same lock.
            // Any remaining waiter is blocked on another key, not on this acquisition.
            guard Self.canAcquire(repositoryKeys, activeByRepository: current.activeByRepository, limit: perRepositoryLimit) else { return nil }
            return Self.activate(repositoryKeys, state: &current)
        }
    }

    private func cancelWaiter(_ waiterID: UUID) {
        let result: (cancelled: CheckedContinuation<Lease, Error>?, admitted: [(CheckedContinuation<Lease, Error>, Lease)]) = state.withLock { current in
            guard let index = current.waiters.firstIndex(where: { $0.id == waiterID }) else {
                return (nil, [])
            }
            let waiter = current.waiters.remove(at: index)
            let admitted = Self.drainAdmittableWaiters(state: &current, limit: perRepositoryLimit)
            return (waiter.continuation, admitted)
        }
        result.cancelled?.resume(throwing: CancellationError())
        for (continuation, nextLease) in result.admitted {
            continuation.resume(returning: nextLease)
        }
    }

    private static func canAcquire(_ repositoryKeys: [String], activeByRepository: [String: Int], limit: Int) -> Bool {
        repositoryKeys.allSatisfy { (activeByRepository[$0] ?? 0) < limit }
    }

    private static func activate(_ repositoryKeys: [String], state: inout State) -> Lease {
        let id = UUID()
        for key in repositoryKeys {
            state.activeByRepository[key, default: 0] += 1
        }
        state.activeLeaseIDs.insert(id)
        return Lease(id: id, repositoryKeys: repositoryKeys)
    }

    private static func drainAdmittableWaiters(
        state: inout State,
        limit: Int
    ) -> [(CheckedContinuation<Lease, Error>, Lease)] {
        var admitted: [(CheckedContinuation<Lease, Error>, Lease)] = []
        while let index = state.waiters.firstIndex(where: {
            canAcquire($0.repositoryKeys, activeByRepository: state.activeByRepository, limit: limit)
        }) {
            let waiter = state.waiters.remove(at: index)
            admitted.append((waiter.continuation, activate(waiter.repositoryKeys, state: &state)))
        }
        return admitted
    }
}
