import Foundation
import os
@testable import RepoPromptFileSystem
import XCTest

final class FileSystemChangeSubscriptionTests: XCTestCase {
    func testCancellingSubscriptionsDuringDeliverySkipsPendingObservers() async throws {
        let service = try await makeService()
        let subscriptions = OSAllocatedUnfairLock(initialState: [FileSystemChangeSubscription]())
        let sequences = OSAllocatedUnfairLock(initialState: [UInt64]())

        // Whichever listener runs first cancels both, including itself.
        for _ in 0 ..< 2 {
            let subscription = service.subscribeToChanges { publication in
                sequences.withLock { $0.append(publication.servicePublicationSequence) }
                let current = subscriptions.withLock { $0 }
                for listener in current {
                    listener.cancel()
                }
            }
            subscriptions.withLock { $0.append(subscription) }
        }
        let first = await service.publishFileSystemDeltas([], source: .watcherBarrierNoop)
        await service.publishFileSystemDeltas([], source: .watcherBarrierNoop)
        XCTAssertEqual(sequences.withLock { $0 }, [first])
    }

    func testReleasingTokenStopsOnlyItsOwnOrderedDelivery() async throws {
        let service = try await makeService()
        let retained = OSAllocatedUnfairLock(initialState: [UInt64]())
        let temporary = OSAllocatedUnfairLock(initialState: [UInt64]())
        let subscription = service.subscribeToChanges { publication in
            retained.withLock { $0.append(publication.servicePublicationSequence) }
        }
        defer { subscription.cancel() }

        let first: UInt64
        do {
            let shortLived = service.subscribeToChanges { publication in
                temporary.withLock { $0.append(publication.servicePublicationSequence) }
            }
            first = await service.publishFileSystemDeltas([], source: .watcherBarrierNoop)
            withExtendedLifetime(shortLived) {}
        }
        let second = await service.publishFileSystemDeltas([], source: .watcherBarrierNoop)
        XCTAssertEqual(temporary.withLock { $0 }, [first])
        XCTAssertEqual(retained.withLock { $0 }, [first, second])
    }

    private func makeService() async throws -> FileSystemService {
        let rules = IgnoreRulesManager(
            globalIgnoreProvider: { "" },
            ignorePolicyResolver: { _ in .nonGitRoot },
            repositoryRootValidator: { _ in false }
        )
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return try await FileSystemService(path: root.path, ignoreRulesManager: rules)
    }
}
