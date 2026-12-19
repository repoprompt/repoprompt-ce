import Darwin
import Foundation
import os
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptTestSupport
import RepoPromptVCS
@testable import RepoPromptWorkspaceContext
@testable import RepoPromptWorkspaceContextTestSupport
import XCTest

#if DEBUG
    final class GitWorkspaceMetadataFDReleaseTests: XCTestCase {
        func testFinalViewportCloseReleasesGitDirectoryFDsWhilePreservingImmutableSnapshotAndSharedOwners() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repo = try fixture.makeRepository(
                named: "repo",
                files: ["Sources/App.swift": "struct App {}\n"]
            )
            let layout = try XCTUnwrap(GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: repo))
            let gitDirIdentities = Self.directoryIdentities(for: layout)

            let authority = GitWorkspaceStateAuthority()
            let monitor = await authority.metadataMonitorForTesting()
            let store = makeGitStore(authority: authority)

            XCTAssertEqual(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)

            let viewportA = DomainWorkspaceViewportID.window(101)
            let viewportB = DomainWorkspaceViewportID.window(102)

            let handoffA = try await store.loadRootForPresentation(
                path: repo.path,
                respectRepoIgnore: true,
                respectCursorignore: true,
                skipSymlinks: true,
                enableHierarchicalIgnores: true
            )
            await store.settleRootPresentation(handoffA, attached: true, detachIfUnowned: true, viewportID: viewportA)

            let admission = try await store.admitReusableSnapshotForLoadedRoot(
                rootID: handoffA.root.id,
                expectedStandardizedPath: handoffA.root.standardizedFullPath
            )
            guard case .admitted = admission else {
                return XCTFail("Expected reusable snapshot admission to succeed, got \(admission)")
            }

            let openAfterLoad = Self.openDirectoryFDCount(matching: gitDirIdentities)
            XCTAssertGreaterThan(openAfterLoad, 0, "Active Git root should hold .git directory descriptors")
            let loadedAuthoritySnapshot = await authority.snapshotForTesting()
            XCTAssertEqual(loadedAuthoritySnapshot.reusableSnapshotCount, 1)
            XCTAssertEqual(loadedAuthoritySnapshot.reusableSnapshotAliasCount, 1)

            // Attach a second window viewport and a headless read retention to verify shared ownership.
            let handoffB = try await store.loadRootForPresentation(
                path: repo.path,
                respectRepoIgnore: true,
                respectCursorignore: true,
                skipSymlinks: true,
                enableHierarchicalIgnores: true
            )
            await store.settleRootPresentation(handoffB, attached: true, detachIfUnowned: true, viewportID: viewportB)
            let headlessRetention = try await store.retainRoots(ids: [handoffA.root.id])

            // Closing window A must preserve window B, the headless retention, and the alias.
            await store.detachAllRootPresentations(viewportID: viewportA)
            XCTAssertGreaterThan(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
            let afterWindowASnapshot = await authority.snapshotForTesting()
            XCTAssertEqual(afterWindowASnapshot.reusableSnapshotAliasCount, 1)

            // Closing window B while the headless retention is active must keep the root and observation alive.
            await store.detachAllRootPresentations(viewportID: viewportB)
            XCTAssertGreaterThan(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
            let afterWindowBSnapshot = await authority.snapshotForTesting()
            XCTAssertEqual(afterWindowBSnapshot.reusableSnapshotAliasCount, 1)

            // Releasing the final owner (headless retention) unloads the root and must release
            // both the ordinary observation and idle alias coverage, closing all .git DIR FDs.
            await store.releaseRootRetention(headlessRetention)
            XCTAssertEqual(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
            let unloadedMonitorSnapshot = await monitor.snapshotForTesting()
            XCTAssertEqual(unloadedMonitorSnapshot.sourceCount, 0)
            XCTAssertEqual(unloadedMonitorSnapshot.retainTokenCount, 0)
            let unloadedAuthoritySnapshot = await authority.snapshotForTesting()
            XCTAssertEqual(unloadedAuthoritySnapshot.reusableSnapshotAliasCount, 0)
            XCTAssertEqual(
                unloadedAuthoritySnapshot.reusableSnapshotCount,
                1,
                "Immutable reusable snapshot must stay cached after idle alias coverage releases"
            )

            // Reopening the repo must succeed cleanly and find the preserved immutable snapshot.
            let reopenHandoff = try await store.loadRootForPresentation(
                path: repo.path,
                respectRepoIgnore: true,
                respectCursorignore: true,
                skipSymlinks: true,
                enableHierarchicalIgnores: true
            )
            await store.settleRootPresentation(reopenHandoff, attached: true, detachIfUnowned: true, viewportID: viewportA)
            XCTAssertGreaterThan(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
            let gitService = GitService(workspaceStateAuthority: authority)
            let prefix = try GitRepositoryRelativeRootPrefix("")
            let captured = try await gitService.workspaceAuthoritySnapshot(in: layout, prefix: prefix)
            let reused = await authority.reusableSnapshot(compatibleWith: captured.snapshot)
            XCTAssertNotNil(reused)

            await store.detachAllRootPresentations(viewportID: viewportA)
            XCTAssertEqual(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
        }

        func testCoverageLapsePreventsStaleLeasesAndSynchronousFencesOnReopenWhilePreservingPrefixCache() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repo = try fixture.makeRepository(
                named: "repo",
                files: ["Sources/Feature.swift": "struct Feature {}\n"]
            )
            let layout = try XCTUnwrap(GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: repo))
            let gitDirIdentities = Self.directoryIdentities(for: layout)
            let repositoryKey = GitWorkspaceAuthorityRepositoryKey(layout: layout)
            let prefix = try GitRepositoryRelativeRootPrefix("")
            let captured = try await GitService(workspaceStateAuthority: GitWorkspaceStateAuthority())
                .workspaceAuthoritySnapshot(in: layout, prefix: prefix, cacheMode: .bypassReadAndAdmission)

            for preservePrefixCache in [false, true] {
                let authority = GitWorkspaceStateAuthority()

                let ownerToken = try await authority.retainMetadataObservation(for: layout)
                XCTAssertGreaterThan(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)

                let scopeKey = GitWorkspaceAuthorityScopeKey(
                    repositoryKey: repositoryKey,
                    repositoryRelativeRootPrefix: prefix
                )
                let initialLease = try await authority.install(captured.snapshot)
                let staleFence = GitWorkspacePendingInitializationAuthorityFence(
                    snapshot: captured.snapshot,
                    lease: initialLease,
                    metadataObservationToken: ownerToken,
                    acceptedMetadataWatermark: initialLease.acceptedMetadataWatermark,
                    targetLayout: layout,
                    repositoryRelativeRootPrefix: prefix,
                    additionalAuthorityPaths: [],
                    revalidationUsed: false
                )

                // Populate a prefix-control cache entry when testing prefix preservation.
                let footer = GitPrefixControlEvidenceManifestFooter(
                    recordCount: 0,
                    recordPayloadByteCount: 0,
                    pathPayloadByteCount: 0,
                    ignoreControlDigest: Data(repeating: 0x11, count: 32),
                    attributeControlDigest: Data(repeating: 0x22, count: 32),
                    artifactDigest: Data(repeating: 0x33, count: 32)
                )
                if preservePrefixCache {
                    _ = try await authority.prefixControlEvidence(
                        in: layout,
                        prefix: prefix,
                        cacheMode: .automatic
                    ) { footer }
                    let snapshot = await authority.snapshotForTesting()
                    XCTAssertEqual(snapshot.prefixControlCacheEntryCount, 1)
                }

                XCTAssertTrue(authority.pendingInitializationAuthorityFenceIsSynchronouslyCurrent(staleFence))
                XCTAssertNotNil(authority.withPendingInitializationAuthorityPublicationPermit([staleFence]) { true })

                // Begin a second collection before the lapse; it must not install after reopen.
                let preLapseCaptureToken: GitWorkspaceAuthorityCaptureToken
                switch await authority.beginCollection(scopeKey: scopeKey) {
                case let .success(token): preLapseCaptureToken = token
                case let .failure(reason): return XCTFail("Unexpected pre-lapse beginCollection failure: \(reason)")
                }

                // Release the only real full-coverage owner -> coverage lapses and .git DIR FDs close.
                await authority.releaseMetadataObservation(ownerToken)
                XCTAssertEqual(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
                XCTAssertFalse(authority.pendingInitializationAuthorityFenceIsSynchronouslyCurrent(staleFence))
                XCTAssertNil(authority.withPendingInitializationAuthorityPublicationPermit([staleFence]) { true })

                let currentLeaseAfterLapse = await authority.currentLease(for: repositoryKey, prefix: prefix)
                if case .success = currentLeaseAfterLapse {
                    XCTFail("currentLease must not succeed after full-coverage lapse")
                }

                if preservePrefixCache {
                    let beforeHit = await authority.snapshotForTesting()
                    let cached = try await authority.prefixControlEvidence(
                        in: layout,
                        prefix: prefix,
                        cacheMode: .automatic
                    ) {
                        XCTFail("Prefix-control cache entry must survive idle full-coverage release")
                        return footer
                    }
                    XCTAssertEqual(cached, footer)
                    let afterHit = await authority.snapshotForTesting()
                    XCTAssertEqual(afterHit.prefixControlCacheHitCount, beforeHit.prefixControlCacheHitCount + 1)
                    XCTAssertEqual(afterHit.prefixControlPhysicalScanCount, beforeHit.prefixControlPhysicalScanCount)
                }

                // Reopen full-coverage observation: pre-lapse leases, fences, and collections must stay rejected.
                let reopenedToken = try await authority.retainMetadataObservation(for: layout)
                defer {
                    Task { await authority.releaseMetadataObservation(reopenedToken) }
                }
                let initialStillCurrent = await authority.isCurrent(initialLease)
                XCTAssertFalse(initialStillCurrent)
                XCTAssertFalse(authority.pendingInitializationAuthorityFenceIsSynchronouslyCurrent(staleFence))
                XCTAssertNil(authority.withPendingInitializationAuthorityPublicationPermit([staleFence]) { true })
                if case .success = await authority.currentLease(for: repositoryKey, prefix: prefix) {
                    XCTFail("Reopening must not resurrect a pre-lapse currentLease")
                }
                if case .success = await authority.install(captured.snapshot, capturedUsing: preLapseCaptureToken) {
                    XCTFail("A collection started before a coverage lapse must not install after reopen")
                }

                // Fresh collection + install after reopen succeeds while pre-lapse evidence remains invalid.
                let freshCaptureToken: GitWorkspaceAuthorityCaptureToken
                switch await authority.beginCollection(scopeKey: scopeKey) {
                case let .success(token): freshCaptureToken = token
                case let .failure(reason): return XCTFail("Unexpected post-reopen beginCollection failure: \(reason)")
                }
                switch await authority.install(captured.snapshot, capturedUsing: freshCaptureToken) {
                case let .success(freshLease):
                    let freshIsCurrent = await authority.isCurrent(freshLease)
                    let oldIsCurrent = await authority.isCurrent(initialLease)
                    XCTAssertTrue(freshIsCurrent)
                    XCTAssertFalse(oldIsCurrent)
                    XCTAssertFalse(authority.pendingInitializationAuthorityFenceIsSynchronouslyCurrent(staleFence))
                    XCTAssertNil(authority.withPendingInitializationAuthorityPublicationPermit([staleFence]) { true })
                case let .failure(reason):
                    XCTFail("Expected fresh install after reopen to succeed, got \(reason)")
                }

                await authority.releaseMetadataObservation(reopenedToken)
                XCTAssertEqual(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
            }
        }

        func testInFlightReusableSnapshotAdmissionDefersIdleReleaseUntilCancelled() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repo = try fixture.makeRepository(
                named: "repo",
                files: ["Sources/Main.swift": "struct Main {}\n"]
            )
            let layout = try XCTUnwrap(GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: repo))
            let gitDirIdentities = Self.directoryIdentities(for: layout)
            let authority = GitWorkspaceStateAuthority()
            let store = makeGitStore(authority: authority)
            let loaded = try await store.loadRoot(path: repo.path)

            // Admit once to obtain a valid immutable snapshot for this repo.
            let initialAdmission = try await store.admitReusableSnapshotForLoadedRoot(
                rootID: loaded.id,
                expectedStandardizedPath: loaded.standardizedFullPath
            )
            guard case .admitted = initialAdmission else {
                return XCTFail("Expected initial admission to succeed, got \(initialAdmission)")
            }
            let repositoryKey = GitWorkspaceAuthorityRepositoryKey(layout: layout)
            let prefix = try GitRepositoryRelativeRootPrefix("")
            let lease: GitWorkspaceAuthorityLease
            switch await authority.currentLease(for: repositoryKey, prefix: prefix) {
            case let .success(current): lease = current
            case let .failure(reason): return XCTFail("Expected current lease, got \(reason)")
            }
            let maybeSnapshot = await authority.currentReusableSnapshot(capturedUsing: lease)
            let snapshot = try XCTUnwrap(maybeSnapshot)

            // Start a prepared admission while the root is still loaded.
            let admissionToken = try await authority.retainMetadataObservation(for: layout)
            let maybePrepared = await authority.prepareReusableSnapshotAdmission(
                snapshot,
                capturedUsing: lease,
                observationToken: admissionToken
            )
            let prepared = try XCTUnwrap(maybePrepared)

            // Unload the root while the prepared admission is still in flight.
            await store.unloadRoot(id: loaded.id)
            XCTAssertGreaterThan(
                Self.openDirectoryFDCount(matching: gitDirIdentities),
                0,
                "In-flight admission must defer idle alias teardown until it settles"
            )

            // Cancelling the pending admission allows idle alias coverage to release immediately.
            await authority.cancelPreparedReusableSnapshotAdmission(prepared)
            XCTAssertEqual(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
            let authoritySnapshot = await authority.snapshotForTesting()
            XCTAssertEqual(authoritySnapshot.reusableSnapshotAliasCount, 0)
            XCTAssertEqual(authoritySnapshot.reusableSnapshotCount, 1)
        }

        func testOverlappedReopenDuringGitWatcherTeardownWithPrefixCacheInvalidatesPreGapLeaseAndFence() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repo = try fixture.makeRepository(
                named: "repo",
                files: ["Sources/Overlap.swift": "struct Overlap {}\n"]
            )
            let layout = try XCTUnwrap(GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: repo))
            let gitDirIdentities = Self.directoryIdentities(for: layout)
            let repositoryKey = GitWorkspaceAuthorityRepositoryKey(layout: layout)
            let prefix = try GitRepositoryRelativeRootPrefix("")
            let captured = try await GitService(workspaceStateAuthority: GitWorkspaceStateAuthority())
                .workspaceAuthoritySnapshot(in: layout, prefix: prefix, cacheMode: .bypassReadAndAdmission)

            let authority = GitWorkspaceStateAuthority()
            let monitor = await authority.metadataMonitorForTesting()
            let ownerToken = try await authority.retainMetadataObservation(for: layout)
            XCTAssertGreaterThan(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)

            let scopeKey = GitWorkspaceAuthorityScopeKey(
                repositoryKey: repositoryKey,
                repositoryRelativeRootPrefix: prefix
            )
            let initialLease = try await authority.install(captured.snapshot)
            let staleFence = GitWorkspacePendingInitializationAuthorityFence(
                snapshot: captured.snapshot,
                lease: initialLease,
                metadataObservationToken: ownerToken,
                acceptedMetadataWatermark: initialLease.acceptedMetadataWatermark,
                targetLayout: layout,
                repositoryRelativeRootPrefix: prefix,
                additionalAuthorityPaths: [],
                revalidationUsed: false
            )

            // Keep a prefix-only watcher alive so monitor.acceptedWatermark does not advance when .git sources cancel.
            let footer = GitPrefixControlEvidenceManifestFooter(
                recordCount: 0,
                recordPayloadByteCount: 0,
                pathPayloadByteCount: 0,
                ignoreControlDigest: Data(repeating: 0x44, count: 32),
                attributeControlDigest: Data(repeating: 0x55, count: 32),
                artifactDigest: Data(repeating: 0x66, count: 32)
            )
            _ = try await authority.prefixControlEvidence(
                in: layout,
                prefix: prefix,
                cacheMode: .automatic
            ) { footer }

            let preGapCaptureToken: GitWorkspaceAuthorityCaptureToken
            switch await authority.beginCollection(scopeKey: scopeKey) {
            case let .success(token): preGapCaptureToken = token
            case let .failure(reason): return XCTFail("Unexpected beginCollection failure: \(reason)")
            }

            let gate = ReleasePauseGate()
            defer { gate.open() }
            await monitor.setBeforeReleaseWaitForTesting { key in
                await gate.pauseOnce(for: key)
            }

            let releaseTask = Task {
                await authority.releaseMetadataObservation(ownerToken)
            }
            guard await XCTWaiter.fulfillment(of: [gate.entered], timeout: 5) == .completed else {
                return XCTFail("Timed out waiting for monitor release suspension")
            }

            // While releaseMetadataObservation is suspended awaiting directory close, reopen full coverage.
            await monitor.setBeforeReleaseWaitForTesting(nil)
            let reopenedToken = try await authority.retainMetadataObservation(for: layout)
            defer {
                Task { await authority.releaseMetadataObservation(reopenedToken) }
            }
            gate.open()
            await releaseTask.value

            let initialStillCurrent = await authority.isCurrent(initialLease)
            XCTAssertFalse(initialStillCurrent, "Pre-gap lease must not survive overlapped reopen during teardown")
            XCTAssertFalse(authority.pendingInitializationAuthorityFenceIsSynchronouslyCurrent(staleFence))
            XCTAssertNil(authority.withPendingInitializationAuthorityPublicationPermit([staleFence]) { true })
            if case .success = await authority.currentLease(for: repositoryKey, prefix: prefix) {
                XCTFail("Overlapped reopen must not resurrect pre-gap currentLease")
            }
            if case .success = await authority.install(captured.snapshot, capturedUsing: preGapCaptureToken) {
                XCTFail("Pre-gap collection must not install after overlapped reopen")
            }

            let beforeHit = await authority.snapshotForTesting()
            let cached = try await authority.prefixControlEvidence(
                in: layout,
                prefix: prefix,
                cacheMode: .automatic
            ) {
                XCTFail("Prefix-control cache must remain reusable across overlapped teardown/reopen")
                return footer
            }
            XCTAssertEqual(cached, footer)
            let afterHit = await authority.snapshotForTesting()
            XCTAssertEqual(afterHit.prefixControlCacheHitCount, beforeHit.prefixControlCacheHitCount + 1)
            XCTAssertEqual(afterHit.prefixControlPhysicalScanCount, beforeHit.prefixControlPhysicalScanCount)

            await authority.releaseMetadataObservation(reopenedToken)
            XCTAssertEqual(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
        }

        func testReleaseOvertakingQueuedRetainBeforeMonitorInstallWithPrefixCacheInvalidatesPreGapLeaseAndFence() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repo = try fixture.makeRepository(
                named: "repo",
                files: ["Sources/QueuedRetain.swift": "struct QueuedRetain {}\n"]
            )
            let layout = try XCTUnwrap(GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: repo))
            let gitDirIdentities = Self.directoryIdentities(for: layout)
            let repositoryKey = GitWorkspaceAuthorityRepositoryKey(layout: layout)
            let prefix = try GitRepositoryRelativeRootPrefix("")
            let captured = try await GitService(workspaceStateAuthority: GitWorkspaceStateAuthority())
                .workspaceAuthoritySnapshot(in: layout, prefix: prefix, cacheMode: .bypassReadAndAdmission)

            let authority = GitWorkspaceStateAuthority()
            let ownerToken = try await authority.retainMetadataObservation(for: layout)
            XCTAssertGreaterThan(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)

            let scopeKey = GitWorkspaceAuthorityScopeKey(
                repositoryKey: repositoryKey,
                repositoryRelativeRootPrefix: prefix
            )
            let initialLease = try await authority.install(captured.snapshot)
            let staleFence = GitWorkspacePendingInitializationAuthorityFence(
                snapshot: captured.snapshot,
                lease: initialLease,
                metadataObservationToken: ownerToken,
                acceptedMetadataWatermark: initialLease.acceptedMetadataWatermark,
                targetLayout: layout,
                repositoryRelativeRootPrefix: prefix,
                additionalAuthorityPaths: [],
                revalidationUsed: false
            )

            // Keep a prefix-only watcher alive so monitor.acceptedWatermark stays unchanged across .git teardown.
            let footer = GitPrefixControlEvidenceManifestFooter(
                recordCount: 0,
                recordPayloadByteCount: 0,
                pathPayloadByteCount: 0,
                ignoreControlDigest: Data(repeating: 0x77, count: 32),
                attributeControlDigest: Data(repeating: 0x88, count: 32),
                artifactDigest: Data(repeating: 0x99, count: 32)
            )
            _ = try await authority.prefixControlEvidence(
                in: layout,
                prefix: prefix,
                cacheMode: .automatic
            ) { footer }

            let preGapCaptureToken: GitWorkspaceAuthorityCaptureToken
            switch await authority.beginCollection(scopeKey: scopeKey) {
            case let .success(token): preGapCaptureToken = token
            case let .failure(reason): return XCTFail("Unexpected beginCollection failure: \(reason)")
            }

            // Pause a queued retain after incrementing in-flight count but before metadataMonitor installs its token.
            let gate = ReleasePauseGate()
            defer { gate.open() }
            await authority.setBeforeMetadataMonitorRetainForTesting { key in
                await gate.pauseOnce(for: key)
            }

            let queuedRetainTask = Task {
                try await authority.retainMetadataObservation(for: layout)
            }
            guard await XCTWaiter.fulfillment(of: [gate.entered], timeout: 5) == .completed else {
                return XCTFail("Timed out waiting for queued retain before monitor install")
            }

            // Release the last actually installed external owner while the retain is still queued ahead of monitor install.
            await authority.setBeforeMetadataMonitorRetainForTesting(nil)
            await authority.releaseMetadataObservation(ownerToken)
            XCTAssertEqual(
                Self.openDirectoryFDCount(matching: gitDirIdentities),
                0,
                "All .git directory descriptors close when the last installed owner releases ahead of a queued retain"
            )

            // Let the queued retain finish installing a fresh watcher.
            gate.open()
            let reopenedToken = try await queuedRetainTask.value
            defer {
                Task { await authority.releaseMetadataObservation(reopenedToken) }
            }

            let initialStillCurrent = await authority.isCurrent(initialLease)
            XCTAssertFalse(
                initialStillCurrent,
                "Pre-gap lease must not survive when release overtakes a queued retain before monitor install"
            )
            XCTAssertFalse(authority.pendingInitializationAuthorityFenceIsSynchronouslyCurrent(staleFence))
            XCTAssertNil(authority.withPendingInitializationAuthorityPublicationPermit([staleFence]) { true })
            if case .success = await authority.currentLease(for: repositoryKey, prefix: prefix) {
                XCTFail("Queued retain completion must not resurrect pre-gap currentLease")
            }
            if case .success = await authority.install(captured.snapshot, capturedUsing: preGapCaptureToken) {
                XCTFail("Pre-gap collection must not install after queued retain completes")
            }

            let beforeHit = await authority.snapshotForTesting()
            let cached = try await authority.prefixControlEvidence(
                in: layout,
                prefix: prefix,
                cacheMode: .automatic
            ) {
                XCTFail("Prefix-control cache must survive a queued-retain full-coverage lapse")
                return footer
            }
            XCTAssertEqual(cached, footer)
            let afterHit = await authority.snapshotForTesting()
            XCTAssertEqual(afterHit.prefixControlCacheHitCount, beforeHit.prefixControlCacheHitCount + 1)
            XCTAssertEqual(afterHit.prefixControlPhysicalScanCount, beforeHit.prefixControlPhysicalScanCount)

            await authority.releaseMetadataObservation(reopenedToken)
            XCTAssertEqual(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
        }

        func testRevokeReusableSnapshotAdmissionsDoesNotRemoveReplacementAliasInstalledDuringTeardown() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repoA = try fixture.makeRepository(
                named: "repo-a",
                files: ["Sources/Shared.swift": "struct Shared {}\n"]
            )
            let repoB = fixture.sandbox.appendingPathComponent("repo-b", isDirectory: true)
            try fixture.runGit(["worktree", "add", "-b", "linked", repoB.path], at: repoA)

            let layoutA = try XCTUnwrap(GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: repoA))
            let layoutB = try XCTUnwrap(GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: repoB))
            let keyA = GitWorkspaceAuthorityRepositoryKey(layout: layoutA)
            let keyB = GitWorkspaceAuthorityRepositoryKey(layout: layoutB)
            let gitDirIdentitiesA = Self.directoryIdentities(for: layoutA)
            let gitDirIdentitiesB = Self.directoryIdentities(for: layoutB)
            let prefix = try GitRepositoryRelativeRootPrefix("")

            let authority = GitWorkspaceStateAuthority()
            let monitor = await authority.metadataMonitorForTesting()
            let store = makeGitStore(authority: authority)

            let loadedA = try await store.loadRoot(path: repoA.path)
            let loadedB = try await store.loadRoot(path: repoB.path)

            let admissionA = try await store.admitReusableSnapshotForLoadedRoot(
                rootID: loadedA.id,
                expectedStandardizedPath: loadedA.standardizedFullPath
            )
            let admissionB = try await store.admitReusableSnapshotForLoadedRoot(
                rootID: loadedB.id,
                expectedStandardizedPath: loadedB.standardizedFullPath
            )
            guard case let .admitted(identityA) = admissionA,
                  case let .admitted(identityB) = admissionB
            else {
                return XCTFail("Expected both worktrees to admit snapshots, got A=\(admissionA), B=\(admissionB)")
            }
            XCTAssertEqual(identityA, identityB, "Both worktrees at the same tree should share one snapshot identity")

            let leaseA: GitWorkspaceAuthorityLease
            switch await authority.currentLease(for: keyA, prefix: prefix) {
            case let .success(lease): leaseA = lease
            case let .failure(reason): return XCTFail("Expected lease for worktree A, got \(reason)")
            }
            let leaseB: GitWorkspaceAuthorityLease
            switch await authority.currentLease(for: keyB, prefix: prefix) {
            case let .success(lease): leaseB = lease
            case let .failure(reason): return XCTFail("Expected lease for worktree B, got \(reason)")
            }
            let maybeSnapshot = await authority.currentReusableSnapshot(capturedUsing: leaseA)
            let snapshot = try XCTUnwrap(maybeSnapshot)
            let beforeRevoke = await authority.snapshotForTesting()
            XCTAssertEqual(beforeRevoke.reusableSnapshotCount, 1)
            XCTAssertEqual(beforeRevoke.reusableSnapshotAliasCount, 2)

            let gate = ReleasePauseGate()
            defer { gate.open() }
            await monitor.setBeforeReleaseWaitForTesting { key in
                await gate.pauseOnce(for: key)
            }

            let revokeTask = Task {
                await authority.revokeReusableSnapshotAdmissions(snapshotIdentity: snapshot.identity)
            }
            guard await XCTWaiter.fulfillment(of: [gate.entered], timeout: 5) == .completed else {
                return XCTFail("Timed out waiting for first alias token release")
            }

            // While revoking the first worktree's alias, install a brand-new replacement alias on the other worktree.
            await monitor.setBeforeReleaseWaitForTesting(nil)
            let pausedKey = try XCTUnwrap(gate.capturedKey())
            let otherIsB = pausedKey == keyA
            let otherLayout = otherIsB ? layoutB : layoutA
            let otherAuthoritySnapshot = otherIsB ? leaseB.snapshot : leaseA.snapshot
            let replacementLease = try await authority.install(otherAuthoritySnapshot)
            let replacementToken = try await authority.retainMetadataObservation(for: otherLayout)
            let admittedReplacement = await authority.admitReusableSnapshot(
                snapshot,
                capturedUsing: replacementLease,
                observationToken: replacementToken
            )
            XCTAssertTrue(admittedReplacement)

            gate.open()
            await revokeTask.value

            let afterRevoke = await authority.snapshotForTesting()
            XCTAssertEqual(
                afterRevoke.reusableSnapshotAliasCount,
                1,
                "Concurrent revocation must not remove or strand a replacement alias installed on another worktree"
            )
            let survivingReplacement = await authority.currentReusableSnapshot(capturedUsing: replacementLease)
            XCTAssertNotNil(survivingReplacement)

            // Unloading both worktrees must release every token and close all .git directory FDs (no stranded watcher).
            await store.unloadRoot(id: loadedA.id)
            await store.unloadRoot(id: loadedB.id)
            XCTAssertEqual(Self.openDirectoryFDCount(matching: gitDirIdentitiesA), 0)
            XCTAssertEqual(Self.openDirectoryFDCount(matching: gitDirIdentitiesB), 0)
            let finalMonitor = await monitor.snapshotForTesting()
            XCTAssertEqual(finalMonitor.retainTokenCount, 0)
            XCTAssertEqual(finalMonitor.sourceCount, 0)
            let finalAuthority = await authority.snapshotForTesting()
            XCTAssertEqual(finalAuthority.reusableSnapshotAliasCount, 0)
        }

        private final class ReleasePauseGate: @unchecked Sendable {
            let entered = XCTestExpectation(description: "Paused during monitor token release")
            private let state = OSAllocatedUnfairLock(initialState: (paused: false, key: GitWorkspaceAuthorityRepositoryKey?.none))
            private let barrier = AsyncStream<Void>.makeStream()

            func pauseOnce(for key: GitWorkspaceAuthorityRepositoryKey) async {
                let shouldPause = state.withLock { current -> Bool in
                    guard !current.paused else { return false }
                    current.paused = true
                    current.key = key
                    return true
                }
                guard shouldPause else { return }
                entered.fulfill()
                var iterator = barrier.stream.makeAsyncIterator()
                _ = await iterator.next()
            }

            func capturedKey() -> GitWorkspaceAuthorityRepositoryKey? {
                state.withLock { $0.key }
            }

            func open() {
                barrier.continuation.finish()
            }
        }

        private func makeGitStore(authority: GitWorkspaceStateAuthority) -> WorkspaceFileContextStore {
            let gitService = GitService(workspaceStateAuthority: authority)
            let ignoreRulesManager = IgnoreRulesManager(
                globalIgnoreProvider: { "" },
                ignorePolicyResolver: { rootURL in
                    let canonical = rootURL.resolvingSymlinksInPath().standardizedFileURL
                    guard let layout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: canonical) else {
                        return .nonGitRoot
                    }
                    let prefix = try GitRepositoryRelativeRootPrefix("")
                    _ = layout
                    return .gitRoot(repositoryRelativeRootPrefix: prefix)
                },
                repositoryRootValidator: { root in
                    guard let layout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: root) else { return false }
                    return layout.workTreeRoot.resolvingSymlinksInPath().standardizedFileURL == root
                },
                repositoryExcludeURL: { root in
                    guard let layout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: root) else { return nil }
                    return layout.commonDir.appendingPathComponent("info/exclude")
                }
            )
            let host = WorkspaceFileContextHost(
                rootReusableSnapshotCoordinator: WorkspaceRootReusableSnapshotCoordinator(
                    gitService: gitService,
                    authority: authority
                ),
                rootMaterializationHintEvaluator: WorkspaceRootMaterializationHintEvaluator(
                    gitService: gitService,
                    authority: authority
                ),
                rootSeedPlanner: WorkspaceRootSeedPlanner(
                    gitService: gitService,
                    authority: authority
                ),
                workspaceStateAuthority: authority,
                worktreeSeedGitService: gitService,
                fileSystemFactory: WorkspaceFileSystemServiceFactory { path, repo, cursor, symlinks, hierarchical in
                    try await FileSystemService(
                        path: path,
                        respectRepoIgnore: repo,
                        respectCursorignore: cursor,
                        skipSymlinks: symlinks,
                        enableHierarchicalIgnores: hierarchical,
                        ignoreRulesManager: ignoreRulesManager
                    )
                }
            )
            return WorkspaceFileContextStore(
                host: host,
                codemapRuntimeProvider: {
                    throw WorkspaceFileContextStoreTestSupportError.codemapRuntimeDisabledInNonGitTestHost
                },
                codemapGitEligibilityProbe: WorkspaceFileContextStoreTestSupport.makeNonGitEligibilityProbe(),
                codeMapsGloballyDisabled: true,
                codemapGraphIndexBuildLaunchPolicyForTesting: .disabled
            )
        }

        private struct DirectoryIdentity: Hashable {
            let device: dev_t
            let inode: ino_t
        }

        private static func directoryIdentities(for layout: GitRepositoryLayout) -> Set<DirectoryIdentity> {
            let urls = [
                layout.gitDir,
                layout.gitDir.appendingPathComponent("info"),
                layout.commonDir,
                layout.commonDir.appendingPathComponent("info")
            ]
            var result = Set<DirectoryIdentity>()
            for url in urls {
                var info = Darwin.stat()
                if stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR {
                    result.insert(DirectoryIdentity(device: info.st_dev, inode: info.st_ino))
                }
            }
            return result
        }

        private static func openDirectoryFDCount(matching targetIdentities: Set<DirectoryIdentity>) -> Int {
            var limits = rlimit()
            let upperBound: Int32 = if getrlimit(RLIMIT_NOFILE, &limits) == 0 {
                Int32(min(limits.rlim_cur, 16384))
            } else {
                4096
            }
            var count = 0
            for fd: Int32 in 0 ..< upperBound {
                var info = Darwin.stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
                if targetIdentities.contains(DirectoryIdentity(device: info.st_dev, inode: info.st_ino)) {
                    count += 1
                }
            }
            return count
        }
    }
#endif
