import AppKit
import Combine
import Foundation
import MCP
import Observation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
@testable import RepoPromptMCPServer
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI
import XCTest

#if DEBUG
    /// #1128: an untouched new window stays on the workspace chooser while the catalog loads and
    /// the initial System Default activation runs. Catalog projection must never invent a first
    /// non-System selection; explicit intent, queued restore, and established-selection recovery
    /// keep their semantics.
    @MainActor
    final class NewWindowInitialSelectionTests: XCTestCase {
        private typealias Fixture = NewWindowInitialSelectionFixture

        func testJoinedWorkspaceOpenRechecksTheExactDestinationAfterFolderValidation() async throws {
            typealias Result = WindowRoutingService.AgentWorkspaceOpenResult
            for result in [Result.opened(17), .alreadyOpen(17)] {
                let changed = try await result.confirmingDestination(
                    joining: true, destinationIsCurrent: { _ in false }, canDispatch: { true }, readyWindowID: { $0 }
                )
                XCTAssertEqual(changed, .unconfirmed(17))
                for remaining in [nil, 18, 17] as [Int?] {
                    var ready: Int? = 17
                    let confirmed = try await result.confirmingDestination(joining: true, destinationIsCurrent: { _ in
                        // The original window closes or switches while the folder check is outstanding.
                        await Task.yield()
                        ready = remaining
                        return true
                    }, canDispatch: { true }, readyWindowID: { requested in
                        XCTAssertEqual(requested, 17)
                        return ready
                    })
                    XCTAssertEqual(confirmed, remaining == 17 ? .alreadyOpen(17) : .unconfirmed(17))
                }
            }
        }

        func testCorrelatedOpenChecksAdmissionBeforeCallingTheOpener() async throws {
            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("open-admission-\(UUID()).json"),
                openMainWindow: { _ in XCTFail("A revoked request must never dispatch a SwiftUI open") },
                discardPendingIntent: { _ in }
            )
            do {
                _ = try await manager.openNewMainWindow(admitDispatch: { false })
                XCTFail("Expected cancellation at the dispatch boundary")
            } catch is CancellationError {}
        }

        func testAgentFolderCreatesOneSavedWorkspaceAndReusesItThroughSymlink() async throws {
            try await Fixture.run { f in
                let root = f.base.appendingPathComponent("project", isDirectory: true)
                let alias = f.base.appendingPathComponent("alias")
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                let path = try XCTUnwrap(DomainWorkspaceAuthorityClient.canonicalAgentFolder(alias.path))
                XCTAssertEqual(path, DomainWorkspaceAuthorityClient.canonicalAgentFolder(root.path))
                let denied = try await client.resolveAgentFolder(path, fileURL: f.workspaceURL(for:), canDispatch: { false })
                XCTAssertEqual(denied, .ineligible)
                let before = await client.store.catalogSummarySnapshot()
                XCTAssertEqual(before.entries.count, Fixture.standardSeeds.count)
                let first = try await client.resolveAgentFolder(path, fileURL: {
                    WorkspaceManagerViewModel.documentURL(for: $0, baseRoot: f.runtime.configuration.workspaceStorageDirectory)
                }, canDispatch: { true })
                guard case let .resolved(id) = first else { return XCTFail("Expected a new saved workspace") }
                let record = await client.canonicalWorkspaceSnapshot(id)
                XCTAssertEqual(record?.document.metadata.isSavedWorkspace, true)
                XCTAssertEqual(record?.document.metadata.repoPaths, [path])
                let manager = f.makeManager()
                let destination = await manager.savedAgentOpenDestination(id: id, client: client)
                XCTAssertEqual(destination?.id, id)
                let detached = await WorkspaceManagerViewModel.savedAgentOpenDestination(id: id, client: client, presenter: nil)
                XCTAssertEqual(detached?.agentOpenDestination, destination?.agentOpenDestination)
                let saved = try XCTUnwrap(detached)
                XCTAssertEqual(record?.document.fileURL, f.workspaceURL(for: saved))
                XCTAssertNotEqual(manager.activeWorkspaceID, id)
                let second = try await client.resolveAgentFolder(alias.path, fileURL: f.workspaceURL(for:), canDispatch: { true })
                XCTAssertEqual(second, .resolved(id))
                let after = await client.store.catalogSummarySnapshot()
                XCTAssertEqual(after.entries.count, before.entries.count + 1)
            }
        }

        func testAgentFolderApprovalCannotBeReusedForANewMultiRootMatch() async throws {
            try await Fixture.run { f in
                let root = f.base.appendingPathComponent("chosen", isDirectory: true)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                let approved = try await client.planAgentFolder(root.path).get()
                XCTAssertEqual(approved.destination?.repoPaths, [approved.folder.path])
                let competing = WorkspaceModel(name: "Other", repoPaths: [root.path, "/Applications"], isSavedWorkspace: true)
                let saved = try await client.create(competing, fileURL: f.workspaceURL(for: competing))
                XCTAssertEqual(saved.disposition, .applied)
                let result = try await client.resolveAgentFolder(
                    root.path, approved: approved, fileURL: f.workspaceURL(for:), canDispatch: { true }
                )
                XCTAssertEqual(result, .unavailable)
                let current = try await client.planAgentFolder(root.path).get()
                XCTAssertEqual(current.destination, competing.agentOpenDestination)
                let after = await client.store.catalogSummarySnapshot()
                XCTAssertEqual(after.entries.count, Fixture.standardSeeds.count + 1)
            }
        }

        func testAgentFolderChecksRouteAtCreationAndRejectsRetargetedSymlink() async throws {
            #if DEBUG
                @MainActor final class Gate {
                    var eligible = true
                }
                try await Fixture.run { f in
                    let gate = Gate()
                    let root = f.base.appendingPathComponent("origin", isDirectory: true)
                    let other = f.base.appendingPathComponent("elsewhere", isDirectory: true)
                    let alias = f.base.appendingPathComponent("link")
                    for url in [root, other] {
                        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    }
                    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
                    var client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                    let approved = try await client.planAgentFolder(alias.path).get()
                    client.commandWillExecuteForTesting = { _ in await MainActor.run { gate.eligible = false } }
                    let result = try await client.resolveAgentFolder(
                        alias.path, approved: approved, fileURL: f.workspaceURL(for:), canDispatch: { gate.eligible }
                    )
                    XCTAssertFalse(gate.eligible)
                    XCTAssertEqual(result, .ineligible)
                    client.commandWillExecuteForTesting = nil
                    try FileManager.default.removeItem(at: alias)
                    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: other)
                    let changed = try await client.resolveAgentFolder(
                        alias.path, approved: approved, fileURL: f.workspaceURL(for:), canDispatch: { true }
                    )
                    XCTAssertEqual(changed, .unavailable)
                    let after = await client.store.catalogSummarySnapshot()
                    XCTAssertEqual(after.entries.count, Fixture.standardSeeds.count)
                }
            #endif
        }

        func testAgentOpenRejectsRetargetedRootWhilePublishingWindow() async throws {
            try await Fixture.run(beforeRuntimeStart: { f in
                let root = f.base.appendingPathComponent("chosen", isDirectory: true)
                let alias = f.base.appendingPathComponent("shortcut")
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
                var saved = try XCTUnwrap(Fixture.standardSeeds.first { $0.id == Fixture.requestedID })
                saved.repoPaths = [alias.path]
                saved.isSavedWorkspace = true
                try f.writeDocument(saved)
            }) { f in
                let manager = f.makeManager()
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                let plan = try await client.planAgentFolder(f.base.appendingPathComponent("chosen").path).get()
                let lookup = await manager.savedAgentOpenDestination(id: Fixture.requestedID, client: client)
                let saved = try XCTUnwrap(lookup)
                XCTAssertEqual(plan.destination, saved.agentOpenDestination)
                let alias = f.base.appendingPathComponent("shortcut")
                let other = f.base.appendingPathComponent("replacement", isDirectory: true)
                try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
                var changed = false
                manager.agentOpenPublicationBoundaryForTesting = { _, entering in
                    guard entering, !changed else { return }
                    do {
                        try FileManager.default.removeItem(at: alias)
                        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: other)
                        changed = true
                    } catch { XCTFail(String(describing: error)) }
                }
                defer { manager.agentOpenPublicationBoundaryForTesting = nil }
                let accepted = await manager.agentOpenDestinationIsEligible(saved, agentFolder: plan.folder) {
                    XCTFail("A retargeted folder reached publication")
                    return true
                }
                XCTAssertTrue(changed)
                XCTAssertFalse(accepted)
            }
        }

        func testAgentFolderCreationRefusesANewMatchBehindTheApprovalGate() async throws {
            try await Fixture.run { f in
                let root = f.base.appendingPathComponent("new-match", isDirectory: true)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let other = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                let previous = await other.canonicalWorkspaceSnapshot(Fixture.requestedID)
                let record = try XCTUnwrap(previous)
                var saved = try XCTUnwrap(Fixture.standardSeeds.first { $0.id == Fixture.requestedID })
                saved.repoPaths = [root.path]
                saved.isSavedWorkspace = true
                let updated = saved
                let url = f.workspaceURL(for: updated)
                var client = other
                client.commandWillExecuteForTesting = { _ in
                    do {
                        let result = try await other.replaceWorking(
                            updated, fileURL: url, expectedWorkspaceRevision: record.revisions.workingRevision
                        )
                        XCTAssertEqual(result.disposition, .applied)
                    } catch { XCTFail(String(describing: error)) }
                }
                let result = try await client.resolveAgentFolder(root.path, fileURL: f.workspaceURL(for:), canDispatch: { true })
                XCTAssertEqual(result, .unavailable)
                let final = try await client.planAgentFolder(root.path).get()
                XCTAssertEqual(final.destination?.id, updated.id)
                let catalog = await client.store.catalogSummarySnapshot()
                XCTAssertEqual(catalog.entries.count, Fixture.standardSeeds.count)
            }
        }

        func testAgentFolderMatchesAnyExactRootAndRefusesTies() async throws {
            for ambiguous in [false, true] {
                var seeds = Fixture.standardSeeds
                seeds[1].repoPaths = ["/Users", "/Applications"]
                seeds[2].repoPaths = ["/Users"]
                seeds[2].isSavedWorkspace = ambiguous
                try await Fixture.run(seeds: seeds) { f in
                    let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                    let result = try await client.resolveAgentFolder("/Users", fileURL: f.workspaceURL(for:), canDispatch: { true })
                    if ambiguous {
                        guard case let .ambiguous(candidates) = result else { return XCTFail("Expected a choice of workspaces") }
                        XCTAssertEqual(Set(candidates.map(\.workspaceID)), Set(seeds.dropFirst().map(\.id)))
                        XCTAssertEqual(Set(candidates.map(\.name)), Set(seeds.dropFirst().map(\.name)))
                    } else {
                        XCTAssertEqual(result, .resolved(seeds[1].id))
                    }
                    let after = await client.store.catalogSummarySnapshot()
                    XCTAssertEqual(after.entries.count, seeds.count)
                }
            }
        }

        func testAgentFolderRejectsMissingPathsAndFilesWithoutCreating() async throws {
            try await Fixture.run { f in
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                let file = f.base.appendingPathComponent("regular-file")
                try Data().write(to: file)
                for path in [file.path, f.base.appendingPathComponent("missing").path] {
                    let result = try await client.resolveAgentFolder(path, fileURL: f.workspaceURL(for:), canDispatch: { true })
                    XCTAssertEqual(result, .unavailable)
                }
                let after = await client.store.catalogSummarySnapshot()
                XCTAssertEqual(after.entries.count, Fixture.standardSeeds.count)
            }
        }

        func testAgentOpenAcceptsLegacySavedWorkspaceAtLookupAndPublication() async throws {
            var destination = Fixture.model(id: Fixture.requestedID, name: "Legacy saved project")
            // Use an existing macOS directory outside the test runner's temporary tree.
            destination.repoPaths = ["/Users"]
            destination.isEphemeral = false
            destination.isSavedWorkspace = nil

            XCTAssertTrue(WorkspaceManagerViewModel.qualifiesAsAgentOpenDestination(destination))
            try await Fixture.run(seeds: [Fixture.standardSeeds[0], destination]) { f in
                let manager = f.makeManager()
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                let snapshot = await client.canonicalWorkspaceSnapshot(destination.id)
                let metadata = try XCTUnwrap(snapshot?.document.metadata)
                XCTAssertNil(metadata.isSavedWorkspace)
                XCTAssertEqual(metadata.repoPaths, destination.repoPaths)

                // Pass the model gate even if it regresses, so this also tests the canonical gate independently.
                var candidate = destination
                candidate.isSavedWorkspace = true
                var didPublish = false
                let eligible = await manager.agentOpenDestinationIsEligible(candidate) {
                    didPublish = true
                    return true
                }
                XCTAssertTrue(eligible)
                XCTAssertTrue(didPublish)
            }
        }

        func testAgentOpenRejectsAChangedNameOrRootListAtPublication() async throws {
            var current = Fixture.model(id: Fixture.requestedID, name: "Current")
            current.repoPaths = ["/Users"]
            current.isEphemeral = false
            current.isSavedWorkspace = true
            try await Fixture.run(seeds: [Fixture.standardSeeds[0], current]) { f in
                let manager = f.makeManager()
                var renamed = current
                renamed.name = "Shown for approval"
                var relocated = current
                relocated.repoPaths = ["/Library"]
                for displayed in [renamed, relocated] {
                    XCTAssertNotEqual(displayed.agentOpenDestination, current.agentOpenDestination)
                    let accepted = await manager.agentOpenDestinationIsEligible(displayed) {
                        XCTFail("A different saved destination reached publication")
                        return true
                    }
                    XCTAssertFalse(accepted)
                }
                let accepted = await manager.agentOpenDestinationIsEligible(current)
                XCTAssertTrue(accepted)
            }
        }

        func testAgentOpenRejectsTemporaryAndExcludedDestinations() {
            let exclusions: [(String, (inout WorkspaceModel) -> Void)] = [
                ("ephemeral", { $0.isEphemeral = true }),
                ("explicitly unsaved", { $0.isSavedWorkspace = false }),
                ("legacy temporary root", { $0.repoPaths = ["/tmp/project"] }),
                ("legacy RepoPrompt worktree", { $0.repoPaths = ["/Users/test/.repoprompt-worktrees/project"] }),
                ("legacy Codex worktree", { $0.repoPaths = ["/Users/test/.codex/worktrees/project"] }),
                ("system", { $0.isSystemWorkspace = true }),
                ("hidden", { $0.isHiddenInMenus = true }),
                ("consolidated", { $0.consolidatedIntoWorkspaceID = Fixture.defaultID })
            ]
            for (label, exclude) in exclusions {
                var workspace = Fixture.model(id: Fixture.requestedID, name: "Legacy saved project")
                workspace.repoPaths = ["/Users/test/project"]
                exclude(&workspace)
                XCTAssertFalse(WorkspaceManagerViewModel.qualifiesAsAgentOpenDestination(workspace), label)
            }
        }

        func testAgentOpenRefusesWorkspaceHiddenAfterReloadBeforePublication() async throws {
            let seeds = Fixture.standardSeeds.map { workspace in
                var saved = workspace
                if saved.id == Fixture.requestedID { saved.isSavedWorkspace = true }
                return saved
            }
            try await Fixture.run(seeds: seeds) { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await manager.awaitInitialized()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                let destination = try XCTUnwrap(manager.workspaces.first { $0.id == Fixture.requestedID })
                let eligible = await manager.agentOpenDestinationIsEligible(destination)
                XCTAssertTrue(eligible)

                let entered = Signal("agent open reached active workspace publication")
                let gate = f.makeGate()
                manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting { id in
                    guard id == destination.id else { return }
                    entered.fire()
                    await gate.wait()
                }
                defer {
                    manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting(nil)
                    gate.release()
                }
                let recorder = f.makeRecorder(manager: manager)
                let opening = f.startOwned {
                    await manager.requestWorkspaceSwitch(to: destination, silent: true, requiresEligibleAgentDestination: true)
                }
                try await f.wait(entered)
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                let snapshot = await client.canonicalWorkspaceSnapshot(destination.id)
                let record = try XCTUnwrap(snapshot)
                var hidden = destination
                hidden.isHiddenInMenus = true
                let document = try DomainWorkspaceAuthorityClient.document(for: hidden, fileURL: record.document.fileURL)
                let result = try await client.saveFailClosed(
                    document, expectedWorkspaceRevision: record.revisions.workingRevision,
                    expectedContentDigest: record.document.contentDigest
                )
                XCTAssertEqual(result.saved?.disposition, .applied)
                gate.release()
                let switchResult = await opening.value
                XCTAssertEqual(switchResult, .blocked("Saved workspace is unavailable."))
                XCTAssertNotEqual(manager.activeWorkspaceID, destination.id)
                XCTAssertFalse(recorder.emittedIDs.contains(destination.id))

                manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting(nil)
                let ordinarySwitch = await manager.requestWorkspaceSwitch(to: destination, silent: true)
                XCTAssertTrue(ordinarySwitch.didSwitch, "Ordinary switches still allow an explicitly selected hidden workspace")
                XCTAssertEqual(manager.activeWorkspaceID, destination.id)
            }
        }

        func testAgentOpenRefusesRootRemovedWhilePublicationGateIsHeld() async throws {
            var destination = Fixture.model(id: Fixture.requestedID, name: "Saved project")
            destination.isSavedWorkspace = true
            try await Fixture.run(seeds: [Fixture.standardSeeds[0], destination], beforeRuntimeStart: { f in
                let root = f.base.appendingPathComponent("repo", isDirectory: true)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                var rooted = destination
                rooted.repoPaths = [root.path]
                try f.writeDocument(rooted)
            }) { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await manager.awaitInitialized()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                let requested = try XCTUnwrap(manager.workspace(withID: destination.id))
                let root = try XCTUnwrap(requested.repoPaths.first)
                let ready = Signal("agent open reached catalog gate")
                let held = Signal("catalog gate occupied")
                let enter = f.makeGate()
                let release = f.makeGate()
                var attempts = 0
                manager.agentOpenPublicationBoundaryForTesting = { id, entering in
                    guard id == requested.id, entering else { return }
                    attempts += 1
                    guard attempts == 2 else { return }
                    ready.fire()
                    await enter.wait()
                }
                defer {
                    manager.agentOpenPublicationBoundaryForTesting = nil
                    enter.release()
                    release.release()
                }
                var listenerCalls = 0
                let token = manager.addWorkspaceDidSwitchListener(label: "Agent open removed root test") { workspace in
                    if workspace?.id == requested.id { listenerCalls += 1 }
                }
                defer { manager.removeWorkspaceDidSwitchListener(token) }
                let opening = f.startOwned {
                    await manager.requestWorkspaceSwitch(to: requested, silent: true, requiresEligibleAgentDestination: true)
                }
                try await f.wait(ready)
                let store = try XCTUnwrap(f.runtime).workspaceStore
                let holder = f.startOwned {
                    await store.withCanonicalWorkspacePublication(requested.id) { _, _ in
                        await held.fire()
                        await release.wait()
                    }
                }
                try await f.wait(held)
                let queued = Signal("agent open queued behind catalog gate")
                let queuedExpectation = queued.expectation
                await store.testSetCanonicalPublicationQueued { queuedExpectation.fulfill() }
                enter.release()
                try await f.wait(queued)
                await store.testSetCanonicalPublicationQueued(nil)
                try FileManager.default.removeItem(atPath: root)
                release.release()
                await holder.value
                let result = await opening.value
                XCTAssertEqual(result, .blocked("Saved workspace is unavailable."))
                XCTAssertEqual(listenerCalls, 0)
                XCTAssertNotEqual(manager.activeWorkspaceID, requested.id)
            }
        }

        func testAgentOpenOrdersListenerPublicationAgainstHide() async throws {
            for hideBeforePublication in [true, false] {
                var destination = Fixture.model(id: Fixture.requestedID, name: "Saved project")
                destination.isSavedWorkspace = true
                try await Fixture.run(seeds: [Fixture.standardSeeds[0], destination]) { f in
                    let window = f.makeWindow()
                    let manager = window.workspaceManager
                    await manager.awaitInitialized()
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                    let requested = try XCTUnwrap(manager.workspace(withID: destination.id))
                    let reached = Signal("agent open reached listener publication boundary")
                    let gate = f.makeGate()
                    var publicationAttempts = 0
                    manager.agentOpenPublicationBoundaryForTesting = { id, entering in
                        guard id == requested.id else { return }
                        if entering { publicationAttempts += 1 }
                        guard publicationAttempts == 2, entering == hideBeforePublication else { return }
                        reached.fire()
                        await gate.wait()
                    }
                    var listenerCalls = 0
                    let token = manager.addWorkspaceDidSwitchListener(label: "Agent open ordering test") { workspace in
                        if workspace?.id == requested.id {
                            XCTAssertTrue(DomainWorkspacePublicationFence.isHeldForTesting)
                            listenerCalls += 1
                        }
                    }
                    defer {
                        manager.removeWorkspaceDidSwitchListener(token)
                        manager.agentOpenPublicationBoundaryForTesting = nil
                        gate.release()
                    }
                    let opening = f.startOwned {
                        await manager.requestWorkspaceSwitch(to: requested, silent: true, requiresEligibleAgentDestination: true)
                    }
                    try await f.wait(reached)
                    XCTAssertEqual(listenerCalls, hideBeforePublication ? 0 : 1)
                    let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                    let snapshot = await client.canonicalWorkspaceSnapshot(requested.id)
                    let record = try XCTUnwrap(snapshot)
                    var hidden = requested
                    hidden.isHiddenInMenus = true
                    let document = try DomainWorkspaceAuthorityClient.document(for: hidden, fileURL: record.document.fileURL)
                    let saved = try await client.saveFailClosed(
                        document, expectedWorkspaceRevision: record.revisions.workingRevision,
                        expectedContentDigest: record.document.contentDigest
                    )
                    XCTAssertEqual(saved.saved?.disposition, .applied)
                    gate.release()
                    let result = await opening.value
                    XCTAssertEqual(result, hideBeforePublication ? .blocked("Saved workspace is unavailable.") : .switched)
                    XCTAssertEqual(listenerCalls, hideBeforePublication ? 0 : 1)
                }
            }
        }

        // MARK: Workspace links

        func testWorkspaceLinkWaitsForRestoringWindowBeforeOpeningAnother() async throws {
            try await Fixture.run { f in
                let window = f.makeWindow()
                let workspaceManager = window.workspaceManager
                await window.joinDomainWorkspaceBridgeForTesting()

                let windowStates = WindowStatesManager.makeForTesting(
                    windowSessionFileURL: FileManager.default.temporaryDirectory
                        .appendingPathComponent("workspace-link-\(UUID()).json")
                )
                window.windowStatesManager = windowStates
                windowStates.registerWindowState(window)
                defer { windowStates.unregisterWindowState(window) }

                let targetID = Fixture.requestedID
                window.applyWindowRestoreEntry(f.restoreEntry(for: targetID, window: window))
                let routeWaiting = Signal("workspace link waiting for restore")
                let routeFinished = Signal("workspace link finished")
                var opened = 0
                var focused: [Int] = []
                let route = Task {
                    defer { routeFinished.fire() }
                    await AppDeepLinkRouter.routeWorkspaceTarget(resolve: { targetID }, matchingWindow: {
                        workspaceManager.activeWorkspaceID == targetID && !window.hasUnfinishedRestoreExecution
                            ? window.windowID : nil
                    }, waitForRestore: {
                        routeWaiting.fire()
                        return await windowStates.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: targetID)
                    }, open: { _ in
                        opened += 1
                        return nil
                    }, show: { focused.append($0) })
                }
                defer { route.cancel() }
                try await f.wait(routeWaiting)
                XCTAssertEqual(opened, 0)
                XCTAssertTrue(focused.isEmpty)
                await workspaceManager.awaitInitialized()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCatalogProjection(window)
                try await f.wait(routeFinished)
                await route.value
                XCTAssertEqual(workspaceManager.activeWorkspaceID, targetID)
                XCTAssertEqual(opened, 0)
                XCTAssertEqual(focused, [window.windowID])
            }
        }

        func testWorkspaceLinkSilentSwitchRestoresTabsAndIgnoresMissingSession() async throws {
            final class ActiveWork: WorkspaceSwitchSessionProvider {
                var count = 1
                var cancellations = 0
                func switchSessionItems() -> [WorkspaceSwitchSessionItem] {
                    [WorkspaceSwitchSessionItem(id: "test", count: count, singularLabel: "test session", pluralLabel: "test sessions")]
                }

                func cancelSwitchSessions() async {
                    cancellations += 1
                }
            }
            let defaultWorkspace = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)
            let tabs = [ComposeTabState(name: "Saved first"), ComposeTabState(name: "Saved second")]
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Saved workspace")
            workspace.composeTabs = tabs
            workspace.activeComposeTabID = tabs[0].id
            try await Fixture.run(seeds: [defaultWorkspace, workspace]) { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await manager.awaitInitialized()
                _ = try await f.awaitCaughtUpWithCatalogBaseline(window)
                let work = ActiveWork()
                manager.registerSwitchSessionProvider(work)
                let blocked = await manager.requestWorkspaceSwitch(
                    to: workspace, reason: "workspaceDeepLink", silent: true
                )
                XCTAssertFalse(blocked.didSwitch)
                XCTAssertNil(manager.activeWorkspaceID)
                XCTAssertFalse(manager.hasPendingSwitchConfirmation)
                XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice)
                XCTAssertEqual(work.cancellations, 0)

                work.count = 0
                let reopened = await manager.requestWorkspaceSwitch(
                    to: workspace, reason: "workspaceDeepLink", silent: true
                )
                XCTAssertTrue(reopened.didSwitch)
                XCTAssertEqual(window.promptManager.activeComposeTabID, tabs[0].id)
                let stale = await window.navigateAgentDeepLinkTab(
                    tabs[1].id, sessionID: UUID(), workspaceID: workspace.id, workspaceLink: true
                )
                XCTAssertEqual(stale, .sessionUnavailable)
                XCTAssertEqual(window.promptManager.activeComposeTabID, tabs[0].id)
            }
        }

        func testTablessSessionRoutesWaitForInitialCatalogEvenWithoutARestoreSlot() async throws {
            for endpoint in ["agent/session", "workspace/open"] {
                try await Fixture.run(deferredStart: true) { f in
                    let cold = await f.holdColdBootstrap()
                    let window = f.makeWindow()
                    guard await XCTWaiter.fulfillment(of: [cold.entered], timeout: 15) == .completed else {
                        throw Fixture.Failure.timedOut("cold bootstrap entry")
                    }
                    let registry = WindowStatesManager.makeForTesting(
                        windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("cold-link-\(UUID()).json")
                    )
                    window.windowStatesManager = registry
                    registry.registerWindowState(window)
                    defer { registry.unregisterWindowState(window) }
                    registry.loadWindowRestoreSessionIfNeeded()
                    let router = AppDeepLinkRouter(windowStatesManager: registry, workspaceStore: f.runtime.workspaceStore)
                    let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                    let url = try XCTUnwrap(URL(string: "repoprompt-ce://\(endpoint)?workspace_id=\(Fixture.requestedID)&session_id=\(UUID())"))
                    f.startRuntime()
                    await window.workspaceManager.awaitInitialized()
                    let route = f.startOwned { await router.route(url: url) }
                    try await AsyncTestWait.waitUntil("the session lookup joins cold catalog bootstrap") {
                        bridge.initialProjectionWaiterCountForTesting == 1
                    }
                    await cold.gate.release()
                    try await f.joinRuntimeStartAndValidateSeeds()
                    await route.value
                    XCTAssertNotNil(window.workspaceManager.workspace(withID: Fixture.requestedID))
                    XCTAssertEqual(registry.allWindows.count, 1, "An unknown session cannot open a new window")
                }
            }
        }

        func testTablessSessionLinksNavigateSavedThenLiveSessionAndIgnoreUnknownTargets() async throws {
            let tabs = [ComposeTabState(name: "Selected"), ComposeTabState(name: "Destination")]
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Saved workspace")
            workspace.composeTabs = tabs
            workspace.activeComposeTabID = tabs[0].id
            let sessionID = UUID()
            let defaultWorkspace = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)
            try await Fixture.run(seeds: [defaultWorkspace, workspace]) { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await manager.awaitInitialized()
                _ = try await f.awaitCaughtUpWithCatalogBaseline(window)
                let windowStates = WindowStatesManager.makeForTesting(
                    windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("session-link-\(UUID()).json")
                )
                window.windowStatesManager = windowStates
                windowStates.registerWindowState(window)
                defer { windowStates.unregisterWindowState(window) }
                windowStates.loadWindowRestoreSessionIfNeeded()
                let router = AppDeepLinkRouter(windowStatesManager: windowStates, workspaceStore: f.runtime.workspaceStore)
                let switched = await manager.requestWorkspaceSwitch(to: workspace, silent: true)
                XCTAssertTrue(switched.didSwitch)
                let active = try XCTUnwrap(manager.activeWorkspace)
                let payload = AgentSession(id: sessionID, workspaceID: active.id, composeTabID: tabs[1].id, name: "Saved", agentKind: AgentProviderKind.claudeCode.rawValue)
                _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: active)
                func url(_ endpoint: String, workspaceID: UUID, sessionID: UUID) throws -> URL {
                    try XCTUnwrap(URL(string: "repoprompt-ce://\(endpoint)?workspace_id=\(workspaceID)&session_id=\(sessionID)"))
                }
                try await router.route(url: url("agent/session", workspaceID: active.id, sessionID: UUID()))
                try await router.route(url: url("agent/session", workspaceID: defaultWorkspace.id, sessionID: sessionID))
                XCTAssertEqual(manager.activeWorkspaceID, active.id)
                XCTAssertEqual(window.promptManager.activeComposeTabID, tabs[0].id)
                XCTAssertFalse(manager.hasPendingSwitchConfirmation)
                XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice)

                try await router.route(url: url("agent/session", workspaceID: active.id, sessionID: sessionID))
                XCTAssertEqual(window.promptManager.activeComposeTabID, tabs[1].id)
                XCTAssertEqual(manager.activeAgentSessionID(forTabID: tabs[1].id), sessionID)

                await window.promptManager.switchComposeTab(tabs[0].id)
                try await router.route(url: url("workspace/open", workspaceID: active.id, sessionID: sessionID))
                XCTAssertEqual(window.promptManager.activeComposeTabID, tabs[1].id)
            }
        }

        func testTablessSessionOpensClosedWorkspaceWithoutSwitchingExistingWindow() async throws {
            let original = Fixture.model(id: Fixture.aardvarkID, name: "Original")
            var destination = Fixture.model(id: Fixture.requestedID, name: "Saved workspace")
            let tab = ComposeTabState(name: "Destination")
            destination.composeTabs = [tab]
            destination.activeComposeTabID = tab.id
            try await Fixture.run(seeds: [original, destination]) { f in
                let window = f.makeWindow()
                await window.workspaceManager.awaitInitialized()
                _ = try await f.awaitCaughtUpWithCatalogBaseline(window)
                let switched = await window.workspaceManager.requestWorkspaceSwitch(to: original, silent: true)
                XCTAssertTrue(switched.didSwitch)
                let oldTabID = window.promptManager.activeComposeTabID
                let saved = try XCTUnwrap(window.workspaceManager.workspace(withID: destination.id))
                let session = AgentSession(id: UUID(), workspaceID: saved.id, composeTabID: tab.id, name: "Saved", agentKind: AgentProviderKind.claudeCode.rawValue)
                _ = try await AgentSessionDataService.shared.saveAgentSession(session, for: saved)
                var opened: WindowState?
                var open: ((MainWindowOpenIntent) -> Void)?
                let registry = WindowStatesManager.makeForTesting(
                    windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("closed-session-link-\(UUID()).json"),
                    openMainWindow: { open?($0) }
                )
                window.windowStatesManager = registry
                registry.registerWindowState(window)
                open = { intent in
                    let newWindow = f.makeWindow(intent: intent, registry: registry)
                    opened = newWindow
                    registry.registerWindowState(newWindow)
                }
                defer {
                    open = nil
                    if let opened { registry.unregisterWindowState(opened) }
                    registry.unregisterWindowState(window)
                }
                registry.loadWindowRestoreSessionIfNeeded()
                let router = AppDeepLinkRouter(windowStatesManager: registry, workspaceStore: f.runtime.workspaceStore)
                let url = try XCTUnwrap(URL(string: "repoprompt-ce://agent/session?workspace_id=\(saved.id)&session_id=\(session.id)&window_id=\(window.windowID)"))
                await router.route(url: url)
                XCTAssertEqual(window.workspaceManager.activeWorkspaceID, original.id)
                XCTAssertEqual(window.promptManager.activeComposeTabID, oldTabID)
                let target = try XCTUnwrap(opened)
                XCTAssertEqual(target.workspaceManager.activeWorkspaceID, destination.id)
                XCTAssertEqual(target.promptManager.activeComposeTabID, tab.id)
                XCTAssertEqual(target.agentModeViewModel.sessions[tab.id]?.activeAgentSessionID, session.id)
            }
        }

        func testTablessSessionRestoresStashedTabWithoutAnAttachedRuntime() async throws {
            let original = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Saved workspace")
            let selected = ComposeTabState(name: "Selected")
            let sessionID = UUID()
            var tab = ComposeTabState(name: "Stashed")
            tab.activeAgentSessionID = sessionID
            workspace.composeTabs = [selected]
            workspace.activeComposeTabID = selected.id
            workspace.stashedTabs = [StashedTab(tab: tab)]
            var restoredHost: AgentSessionRuntimeHost?
            try await Fixture.run(seeds: [original, workspace]) { f in
                let window = f.makeWindow()
                await window.workspaceManager.awaitInitialized()
                _ = try await f.awaitCaughtUpWithCatalogBaseline(window)
                let switched = await window.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                XCTAssertTrue(switched.didSwitch)
                let active = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                let session = AgentSession(id: sessionID, workspaceID: active.id, composeTabID: tab.id, name: "Saved", agentKind: AgentProviderKind.claudeCode.rawValue)
                _ = try await AgentSessionDataService.shared.saveAgentSession(session, for: active)
                XCTAssertNil(window.agentModeViewModel.sessions[tab.id])
                let registry = WindowStatesManager.makeForTesting(
                    windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("stashed-session-link-\(UUID()).json")
                )
                window.windowStatesManager = registry
                registry.registerWindowState(window)
                defer { registry.unregisterWindowState(window) }
                registry.loadWindowRestoreSessionIfNeeded()
                let router = AppDeepLinkRouter(windowStatesManager: registry, workspaceStore: f.runtime.workspaceStore)
                let url = try XCTUnwrap(URL(string: "repoprompt-ce://agent/session?workspace_id=\(active.id)&session_id=\(sessionID)"))
                let originalStash = try XCTUnwrap(active.stashedTabs.first)
                await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook { id in
                    if id == sessionID { throw CancellationError() }
                }
                await router.route(url: url)
                await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
                XCTAssertEqual(window.promptManager.activeComposeTabID, selected.id)
                XCTAssertEqual(window.workspaceManager.activeWorkspace?.stashedTabs.map(\.id), [originalStash.id])
                XCTAssertFalse(window.workspaceManager.activeWorkspace?.composeTabs.contains(where: { $0.id == tab.id }) ?? true)
                await window.workspaceManager.awaitOwnSavesForWindowClose()
                let snapshot = await f.runtime.workspaceStore.canonicalWorkspaceSnapshot(active.id)
                let document = try XCTUnwrap(snapshot?.document)
                let persisted = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: document.documentBytes, fileURL: document.fileURL, preserveUnreadableDocument: false
                )
                XCTAssertEqual(persisted.stashedTabs.map(\.id), [originalStash.id])
                XCTAssertFalse(persisted.composeTabs.contains { $0.id == tab.id })

                await router.route(url: url)
                XCTAssertEqual(window.promptManager.activeComposeTabID, tab.id)
                XCTAssertEqual(window.workspaceManager.activeWorkspace?.stashedTabs.count, 0)
                XCTAssertEqual(window.agentModeViewModel.sessions[tab.id]?.activeAgentSessionID, sessionID)
                XCTAssertEqual(window.agentModeViewModel.sessions[tab.id]?.hasLoadedPersistedState, true)
                restoredHost = window.agentModeViewModel.runtimeHost
            }
            let host = try XCTUnwrap(restoredHost)
            XCTAssertTrue(host.scope.hasReleasedWriterClaims)
            XCTAssertNil(host.scope.retainedDrain)
        }

        func testTablessSessionRefusesAmbiguousStashesAcrossWindows() async throws {
            try await assertTablessSessionRefusesAmbiguousStashes(secondWindowArrivesDuringHydration: false)
        }

        func testTablessSessionRefusesASecondStashAppearingDuringHydration() async throws {
            try await assertTablessSessionRefusesAmbiguousStashes(secondWindowArrivesDuringHydration: true)
        }

        func testTablessSessionRefusesConflictingStashBindings() async throws {
            try await assertTablessSessionRefusesAmbiguousStashes(secondWindowArrivesDuringHydration: false, requiresRebind: true)
        }

        func testTablessSessionRefusesDuplicateStashWrapperBeforeRestoringAnotherTab() async throws {
            try await assertTablessSessionRefusesAmbiguousStashes(secondWindowArrivesDuringHydration: false, duplicateWrapper: true)
        }

        private func assertTablessSessionRefusesAmbiguousStashes(
            secondWindowArrivesDuringHydration: Bool, requiresRebind: Bool = false, duplicateWrapper: Bool = false
        ) async throws {
            let original = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Saved workspace")
            let selected = ComposeTabState(name: "Selected")
            let sessionID = UUID()
            let originalSessionID = requiresRebind ? UUID() : sessionID
            let tab = ComposeTabState(name: "Stashed", activeAgentSessionID: originalSessionID)
            let stash = StashedTab(tab: tab)
            workspace.composeTabs = [selected]
            workspace.activeComposeTabID = selected.id
            let unrelated = StashedTab(id: stash.id, tab: ComposeTabState(name: "Unrelated", activeAgentSessionID: UUID()))
            let stashes = duplicateWrapper ? [unrelated, stash] : [stash]
            workspace.stashedTabs = stashes
            try await Fixture.run(seeds: [original, workspace]) { f in
                let first = f.makeWindow()
                let second = f.makeWindow()
                let registry = WindowStatesManager.makeForTesting(
                    windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("ambiguous-session-link-\(UUID()).json")
                )
                for window in [first, second] {
                    await window.workspaceManager.awaitInitialized()
                    _ = try await f.awaitCaughtUpWithCatalogBaseline(window)
                    let switched = await window.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                    XCTAssertTrue(switched.didSwitch)
                    XCTAssertNil(window.agentModeViewModel.sessions[tab.id])
                    window.windowStatesManager = registry
                    if window === first || (!duplicateWrapper && !secondWindowArrivesDuringHydration) { registry.registerWindowState(window) }
                }
                defer {
                    if registry.allWindows.contains(where: { $0 === second }) { registry.unregisterWindowState(second) }
                    registry.unregisterWindowState(first)
                }
                registry.loadWindowRestoreSessionIfNeeded()
                let active = try XCTUnwrap(first.workspaceManager.activeWorkspace)
                let session = AgentSession(id: sessionID, workspaceID: active.id, composeTabID: tab.id, name: "Saved", agentKind: AgentProviderKind.claudeCode.rawValue)
                _ = try await AgentSessionDataService.shared.saveAgentSession(session, for: active)
                let router = AppDeepLinkRouter(windowStatesManager: registry, workspaceStore: f.runtime.workspaceStore)
                let url = try XCTUnwrap(URL(string: "repoprompt-ce://agent/session?workspace_id=\(workspace.id)&session_id=\(sessionID)&window_id=\(first.windowID)"))

                for window in [first, second] {
                    await window.workspaceManager.awaitOwnSavesForWindowClose()
                    window.workspaceManager.resetWorkspaceSaveDiagnosticsForTesting()
                }
                let before = await f.runtime.workspaceStore.canonicalWorkspaceSnapshot(active.id)
                XCTAssertNotNil(before)
                XCTAssertNil(before?.revisions.dirtyRevision)
                if secondWindowArrivesDuringHydration {
                    await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook { id in
                        if id == sessionID { await MainActor.run { registry.registerWindowState(second) } }
                    }
                    await router.route(url: url)
                    await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
                    XCTAssertTrue(registry.allWindows.contains { $0 === second }, "The competing carrier arrived during hydration")
                } else {
                    await router.route(url: url)
                    XCTAssertNil(first.agentModeViewModel.sessions[tab.id], "Ambiguity must stop hydration")
                }
                XCTAssertNil(second.agentModeViewModel.sessions[tab.id])
                for window in [first, second] {
                    XCTAssertEqual(window.promptManager.activeComposeTabID, selected.id)
                    XCTAssertEqual(window.workspaceManager.activeWorkspace?.stashedTabs.map(\.id), stashes.map(\.id))
                    XCTAssertEqual(window.workspaceManager.activeWorkspace?.stashedTabs.map(\.tab.id), stashes.map(\.tab.id))
                    XCTAssertEqual(window.workspaceManager.activeWorkspace?.stashedTabs.last?.tab.activeAgentSessionID, originalSessionID)
                    XCTAssertFalse(window.workspaceManager.activeWorkspace?.composeTabs.contains { $0.id == tab.id } ?? true)
                    await window.workspaceManager.awaitOwnSavesForWindowClose()
                    XCTAssertEqual(window.workspaceManager.workspaceSaveDiagnosticsForTesting(workspaceID: active.id).attemptCount, 0)
                }
                let snapshot = await f.runtime.workspaceStore.canonicalWorkspaceSnapshot(active.id)
                let document = try XCTUnwrap(snapshot?.document)
                let persisted = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: document.documentBytes, fileURL: document.fileURL, preserveUnreadableDocument: false
                )
                XCTAssertEqual(persisted.stashedTabs.map(\.id), stashes.map(\.id))
                XCTAssertEqual(persisted.stashedTabs.map(\.tab.id), stashes.map(\.tab.id))
                XCTAssertEqual(persisted.stashedTabs.last?.tab.activeAgentSessionID, originalSessionID)
                XCTAssertNil(snapshot?.revisions.dirtyRevision)
                XCTAssertEqual(snapshot?.revisions.workingRevision, before?.revisions.workingRevision)
                XCTAssertFalse(persisted.composeTabs.contains { $0.id == tab.id })
            }
        }

        func testWorkspaceLinkRefusesPreparedOwnerAppearingDuringHydration() async throws {
            final class Registry: PreparedAgentSessionRuntimeRegistry {
                var preparedID: UUID?
                var visits = 0
                var issuedIntents = 0
                var currentIntent: UUID?

                func hasPreparedRuntime(_ sessionID: UUID) -> Bool {
                    preparedID == sessionID
                }

                func claimPreparedRuntimeVisit(_ sessionID: UUID) -> Bool {
                    visits += 1
                    return false
                }

                func finishPreparedRuntimeVisit(_ sessionID: UUID) {}
                func releasePreparedOversightOwnerForVisit(sessionID: UUID, preparingReplacement: Bool) async -> Bool {
                    visits += 1
                    return preparedID != sessionID
                }

                func queuePreparedRuntimeVisit(_ sessionID: UUID, resume: @escaping @MainActor () async -> Void) {
                    visits += 1
                }

                func beginRuntimeVisitIntent(_: UUID) -> UUID? {
                    issuedIntents += 1
                    let intent = UUID()
                    currentIntent = intent
                    return intent
                }

                func isRuntimeVisitIntentCurrent(_: UUID, intent: UUID?) -> Bool {
                    currentIntent == intent
                }

                func beginPreparedOversightPreparation(_ id: UUID) {}
                func endPreparedOversightPreparation(_ id: UUID) {}
                func prepareScopedSavedTarget(_ sessionID: UUID, isStillAuthorized: @escaping @MainActor () -> Bool) async -> Bool {
                    false
                }
            }

            let tabs = [ComposeTabState(name: "Selected"), ComposeTabState(name: "Destination")]
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Saved workspace")
            workspace.composeTabs = tabs
            workspace.activeComposeTabID = tabs[0].id
            let requestedSessionID = UUID()
            try await Fixture.run(seeds: [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true), workspace]) { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await manager.awaitInitialized()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                let switched = await manager.requestWorkspaceSwitch(to: workspace, silent: true)
                XCTAssertTrue(switched.didSwitch)
                let active = try XCTUnwrap(manager.activeWorkspace)
                let payload = AgentSession(id: requestedSessionID, workspaceID: active.id, composeTabID: tabs[1].id, name: "Saved", agentKind: AgentProviderKind.claudeCode.rawValue)
                _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: active)
                let bindingBefore = manager.activeAgentSessionID(forTabID: tabs[1].id)
                let registry = Registry()
                window.agentModeViewModel.preparedSessionRuntimes = registry
                await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook { id in
                    guard id == requestedSessionID else { return }
                    await MainActor.run { registry.preparedID = id }
                }
                let result = await window.navigateAgentDeepLinkTab(tabs[1].id, sessionID: requestedSessionID, workspaceID: active.id, workspaceLink: true)
                await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
                XCTAssertEqual(registry.preparedID, requestedSessionID)
                XCTAssertEqual(registry.visits, 0)
                XCTAssertEqual(result, .blockedByActiveDifferentSession)
                XCTAssertEqual(manager.activeAgentSessionID(forTabID: tabs[1].id), bindingBefore)
                XCTAssertEqual(window.promptManager.activeComposeTabID, tabs[0].id)

                registry.preparedID = nil
                let explicitVisit = await window.navigateAgentDeepLinkTab(tabs[1].id, sessionID: requestedSessionID, workspaceID: active.id)
                XCTAssertEqual(explicitVisit, .routed)
                XCTAssertEqual(window.promptManager.activeComposeTabID, tabs[1].id)
                XCTAssertEqual(registry.issuedIntents, 1, "One explicit route must share its intent across both activation passes")

                registry.preparedID = requestedSessionID
                let visitsBeforeProbe = registry.visits
                _ = await window.agentModeViewModel.ensureSessionReady(tabID: tabs[1].id)
                XCTAssertEqual(registry.visits, visitsBeforeProbe, "Passive readiness must leave a prepared visit to its explicit owner")
                XCTAssertEqual(registry.issuedIntents, 1)

                let tabVisit = await window.navigateAgentDeepLinkTab(tabs[1].id, sessionID: nil, workspaceID: active.id)
                XCTAssertEqual(tabVisit, .blockedByActiveDifferentSession)
                XCTAssertEqual(registry.visits, visitsBeforeProbe + 1, "A tab-only route can still request the saved session handoff")
                XCTAssertEqual(registry.issuedIntents, 2)
            }
        }

        func testSidebarAndOverseerReadTheRunningRetainedSessionWithoutTakingItsWriter() async throws {
            let foreground = ComposeTabState(name: "Foreground")
            let sessionID = UUID()
            let lane = ComposeTabState(name: "Running lane", activeAgentSessionID: sessionID)
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Running lane workspace")
            workspace.composeTabs = [foreground, lane]
            workspace.activeComposeTabID = foreground.id
            try await Fixture.run(seeds: [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true), workspace]) { fixture in
                try await fixture.withScopedRuntime {
                    let window = fixture.makeWindow()
                    let manager = WindowStatesManager.shared
                    await window.workspaceManager.awaitInitialized()
                    try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                    let switched = await window.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                    XCTAssertTrue(switched.didSwitch)
                    let active = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                    let original = AgentChatItem(kind: .user, text: "Original lane message", sequenceIndex: 0)
                    _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                        id: sessionID, workspaceID: workspace.id, composeTabID: lane.id, name: lane.name,
                        items: [AgentChatItemPersist(from: original)]
                    ), for: active)

                    manager.sessionLinkHost.beginPreparedOversightPreparation(sessionID)
                    defer { manager.sessionLinkHost.endPreparedOversightPreparation(sessionID) }
                    let writer = try await manager.sessionLinkHost.prepareSavedOversightTarget(sessionID, isStillAuthorized: { true }).get()
                    try fixture.ownSavedHostForCleanup(XCTUnwrap(writer.scope.executableHost), sessionID: sessionID)
                    let viewModel = window.agentModeViewModel
                    let adopted = await viewModel.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                    XCTAssertTrue(adopted)
                    fixture.ownAgentHostForCleanup(viewModel.runtimeHost)
                    viewModel.setAgentModeActive(true)
                    let store = viewModel.ui.runningSessionTranscript
                    let sidebarUI = viewModel.ui.sessionSidebar
                    @MainActor func projection(_ snapshot: AgentSessionSidebarSnapshot? = nil) -> AgentModeViewModel.SidebarListProjection {
                        viewModel.sidebarListProjection(
                            workspaceID: active.id, composeTabs: active.composeTabs, stashedTabs: active.stashedTabs,
                            currentTabID: foreground.id, sidebarSnapshot: snapshot ?? sidebarUI.snapshot,
                            archivedSessionsExpanded: false, showComposeTabsWithoutAgentSessions: true
                        )
                    }
                    viewModel.syncSidebarUIState(refresh: true)
                    sidebarUI.setSidebarTab(.active)
                    // An unrelated live writer must not become an observation dependency of
                    // a sidebar showing only drafts or a different bound session.
                    let runtime = viewModel.runtimeSessionStore.store
                    let unrelatedChanges = OSAllocatedUnfairLock(initialState: 0)
                    var visits = 0
                    runtime.test_onWriterScopeVisit = { visits += 1 }
                    withObservationTracking {
                        _ = viewModel.memoizedComposeTabMetadataSignatures(for: [foreground])
                        _ = viewModel.memoizedComposeTabMetadataSignatures(for: [
                            ComposeTabState(name: "Other", activeAgentSessionID: UUID())
                        ])
                    } onChange: {
                        unrelatedChanges.withLock { $0 += 1 }
                    }
                    runtime.test_onWriterScopeVisit = nil
                    XCTAssertEqual(visits, 0)
                    let frozen = sidebarUI.snapshot
                    XCTAssertFalse(projection(frozen).filteredSessions.contains { $0.tabID == lane.id })
                    let beforeRun = frozen.rowContentRevision
                    writer.session.isPreparingInitialWorktree = true
                    XCTAssertFalse(viewModel.presentRunningSessionTranscript(tabID: lane.id, expectedSessionID: sessionID, in: active))
                    writer.session.isPreparingInitialWorktree = false

                    let runID = UUID()
                    writer.session.installRunID(runID)
                    writer.session.runState = .running
                    XCTAssertEqual(unrelatedChanges.withLock { $0 }, 0)
                    // The same buffers and snapshot must reflect a writer transition even before
                    // the asynchronous sidebar invalidation runs.
                    let immediate = projection(frozen)
                    let laneRow = immediate.filteredSessions.first { $0.tabID == lane.id }
                    XCTAssertEqual(laneRow?.searchFieldSource.runState, .running)
                    writer.session.selectedAgent = .claudeCode
                    writer.session.selectedModelRaw = "claude-opus-4-6"
                    writer.session.selectedClaudeEffortRaw = "high"
                    var releasedWriter = false
                    defer {
                        if !releasedWriter {
                            writer.session.waitingPrompt = nil
                            writer.session.clearPendingApprovals()
                            _ = writer.session.clearRunID(ifCurrent: runID)
                            writer.session.runState = .completed
                        }
                    }
                    // A projection can read live state before the sidebar has observed the writer.
                    // The first observation seeds the baseline and cannot itself raise a badge.
                    try await AsyncTestWait.waitUntil("the sidebar observes the exact running background writer") {
                        guard let observed = viewModel.sidebarWriters.observed[lane.id] else { return false }
                        return sidebarUI.snapshot.rowContentRevision > beforeRun
                            && viewModel.currentTabID == foreground.id
                            && observed.identity == writer.identity
                            && observed.state == .running
                    }
                    let running = projection()
                    let row = try XCTUnwrap(running.filteredSessions.first { $0.tabID == lane.id })
                    let state = viewModel.sidebarRunState(for: row, in: running)
                    XCTAssertEqual(state, .running)
                    XCTAssertEqual(row.searchFieldSource.runState, .running)
                    // A late initial approval snapshot reconciles the writer before the sidebar
                    // can consume its next change. Back the wait with a real prompt.
                    writer.session.waitingPrompt = "Continue?"
                    AgentSessionInteractionRuntime.reconcileInteractiveRunState(writer.session)
                    let interactions = try XCTUnwrap(writer.scope.installedInteractions)
                    interactions.applyApprovalSnapshot(
                        .init(scope: interactions.approvalScope(for: writer.session), autoEditEnabled: writer.session.autoEditEnabled, pendingReview: nil),
                        to: writer.session
                    )
                    XCTAssertEqual(writer.session.runState, .waitingForUser)
                    try await AsyncTestWait.waitUntil("a background writer requests attention") {
                        sidebarUI.snapshot.attentionRunStateByTabID[lane.id] == .waitingForUser
                    }
                    writer.session.waitingPrompt = nil
                    AgentSessionInteractionRuntime.reconcileInteractiveRunState(writer.session)
                    XCTAssertEqual(writer.session.runState, .running)
                    try await AsyncTestWait.waitUntil("the resumed writer clears its badge") {
                        sidebarUI.snapshot.attentionRunStateByTabID[lane.id] == nil
                    }
                    let route = AgentSessionDeepLinkRoute(workspaceID: workspace.id, tabID: lane.id, sessionID: sessionID)
                    let routed = await window.routeToAgentSession(route, validatedWorkspace: active, canReadRunningTranscript: true)
                    XCTAssertEqual(routed, .routed)
                    XCTAssertNil(store.transcript, "Active-tab retained sessions should open in-pane instead of the read-only modal sheet")
                    XCTAssertEqual(window.promptManager.activeComposeTabID, lane.id)
                    let overseerProjection = try XCTUnwrap(viewModel.ui.sharedSession.current)
                    XCTAssertEqual(overseerProjection.tabID, lane.id)
                    XCTAssertTrue(overseerProjection.isRetainedSession)
                    XCTAssertEqual(overseerProjection.transcript.snapshot?.workingRows.first?.text, original.text)
                    XCTAssertEqual(overseerProjection.transcript.snapshot?.effortDisplayName, "High")

                    // Switching away detaches the projection while leaving the running writer untouched.
                    await window.promptManager.switchComposeTab(foreground.id)
                    XCTAssertEqual(window.promptManager.activeComposeTabID, foreground.id)
                    XCTAssertNil(viewModel.ui.sharedSession.current)
                    XCTAssertTrue(writer.isCurrent)
                    XCTAssertEqual(writer.session.runID, runID)

                    let sidebar = AgentSidebarActiveRowActions()
                    sidebar.bind(agentModeVM: viewModel, promptManager: window.promptManager)
                    sidebar.select(.init(
                        session: row, workspaceID: workspace.id, isActive: false, runState: state,
                        attentionRunState: nil, oversight: .none, isSelected: false, showsSelectionPresentation: false,
                        isInteractionEnabled: true, commandProgressKind: nil
                    ))
                    try await AsyncTestWait.waitUntil("sidebar opens the retained session in-pane") {
                        viewModel.ui.sharedSession.current?.tabID == lane.id
                    }
                    XCTAssertNil(store.transcript, "Clicking a running active-tab session in the sidebar must not pop up the read-only modal")
                    XCTAssertEqual(window.promptManager.activeComposeTabID, lane.id)
                    let sidebarProjection = try XCTUnwrap(viewModel.ui.sharedSession.current)
                    XCTAssertEqual(sidebarProjection.transcript.snapshot?.workingRows.first?.text, original.text)

                    let reader = sidebarProjection.transcript
                    let prefix = "Reply while"
                    let suffix = " the reader is open"
                    @MainActor func flushAssistantText(_ text: String) {
                        writer.scope.stream.enqueueAssistantDelta(text, session: writer.session)
                        writer.scope.stream.flushPendingAssistantDelta(writer.session)
                    }
                    flushAssistantText(prefix)
                    XCTAssertEqual(writer.session.items.last?.text, prefix)
                    XCTAssertEqual(writer.session.items.last?.isStreaming, true)
                    try await AsyncTestWait.waitUntil("partial assistant text reaches the in-pane projection without a run state change") {
                        reader.snapshot?.workingRows.last?.text == prefix && reader.snapshot?.runState == .running
                    }
                    flushAssistantText(suffix)
                    let approval = AgentApprovalRequest(
                        requestID: .acp("transcript-approval"),
                        method: "session/request_permission",
                        kind: .commandExecution,
                        threadID: "transcript-thread",
                        turnID: "transcript-turn",
                        itemID: "transcript-tool",
                        plainApproveAvailable: true
                    )
                    writer.session.enqueuePendingApproval(approval)
                    AgentSessionInteractionRuntime.reconcileInteractiveRunState(writer.session)
                    try await AsyncTestWait.waitUntil("the completed chunk and pending approval reach the projection") {
                        guard reader.snapshot?.workingRows.last?.text == prefix + suffix,
                              reader.snapshot?.runState == .waitingForApproval,
                              case let .approval(pending, _) = reader.snapshot?.pendingInteraction
                        else { return false }
                        return pending == approval
                    }
                    XCTAssertEqual(viewModel.sidebarRunState(for: row, in: projection()), .waitingForApproval)
                    XCTAssertNil(sidebarUI.snapshot.attentionRunStateByTabID[lane.id])
                    // Resolving the approval in-pane delegates directly to the writer's interaction runtime.
                    let carriers = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                    let duplicate = ComposeTabState(name: "Stash", activeAgentSessionID: sessionID)
                    XCTAssertTrue(window.workspaceManager.replaceComposeTabCarriers(
                        workspaceID: workspace.id, composeTabs: carriers.composeTabs,
                        stashedTabs: carriers.stashedTabs + [StashedTab(tab: duplicate)]
                    ))
                    XCTAssertFalse(AgentWindowSessionProjection.canPresent(viewModel, tabID: lane.id, expectedSessionID: sessionID))
                    XCTAssertNil(viewModel.sidebarWriters.resolve(in: viewModel, tabID: lane.id, sessionID: sessionID))
                    sidebarProjection.submitApprovalDecision(requestID: approval.id, decision: .decline)
                    XCTAssertEqual(writer.session.pendingApproval?.id, approval.id)
                    XCTAssertTrue(window.workspaceManager.replaceComposeTabCarriers(
                        workspaceID: workspace.id, composeTabs: carriers.composeTabs, stashedTabs: carriers.stashedTabs
                    ))
                    let resolver = viewModel.ui.sharedSession.resolveActions
                    viewModel.ui.sharedSession.resolveActions = { _, _ in nil }
                    sidebarProjection.submitApprovalDecision(requestID: approval.id, decision: .decline)
                    XCTAssertEqual(writer.session.pendingApproval?.id, approval.id)
                    viewModel.ui.sharedSession.resolveActions = resolver
                    sidebarProjection.submitApprovalDecision(requestID: approval.id, decision: .accept)
                    try await AsyncTestWait.waitUntil("in-pane approval decision clears the pending approval") {
                        writer.session.pendingApproval == nil && reader.snapshot?.pendingInteraction == nil && reader.snapshot?.runState == .running
                    }

                    XCTAssertNil(viewModel.sessions[lane.id])
                    XCTAssertFalse(writer.scope.presentation.hasPresenter(for: writer.session))
                    XCTAssertFalse(writer.scope.isRetiring)
                    XCTAssertTrue(writer.isCurrent)
                    XCTAssertEqual(writer.session.runID, runID)

                    XCTAssertTrue(writer.session.runLifecycle.beginTerminalCommit())
                    var publishedAfterBarrier = false
                    let barrierObservation = writer.scope.presentation.observeTranscriptChanges(for: writer.session) {
                        if !writer.session.terminalCommitInProgress { publishedAfterBarrier = true }
                    }
                    defer { barrierObservation.cancel() }
                    writer.scope.stream.endActiveAssistantSegment(writer.session)
                    XCTAssertEqual(writer.session.items.last?.isStreaming, false)
                    writer.session.clearPendingApprovals()
                    _ = writer.session.clearRunID(ifCurrent: runID)
                    writer.session.runState = .completed
                    writer.session.runLifecycle.completeTerminalCommit()
                    XCTAssertTrue(publishedAfterBarrier, "The reader must get a fresh event when the terminal barrier releases")
                    try await AsyncTestWait.waitUntil("reader sees the settled reply and completion") {
                        reader.snapshot?.workingRows.last?.text == prefix + suffix && reader.snapshot?.runState == .completed
                    }
                    releasedWriter = true
                }
            }
        }

        func testSharedSubagentQuestionOpensAcrossWorkspacesAndDraftFollowsTheExactSuccessor() async throws {
            try await verifySharedSessionHandoff(childSelectedOnEntry: false, lateCleanup: false)
            try await verifySharedSessionHandoff(childSelectedOnEntry: true, lateCleanup: true)
        }

        func testSharedQuestionDoesNotRevealAfterChangingTabsDuringProjection() async throws {
            try await verifySharedSessionHandoff(childSelectedOnEntry: false, lateCleanup: false, switchDuringLoad: true)
        }

        /// Deliver the real release notification while the visit is suspended, then simulate
        /// a cleanup deadline. The writer and the handoff still use the production registry.
        private final class LateCleanupVisit: PreparedAgentSessionRuntimeRegistry {
            let manager = WindowStatesManager.shared
            let transcript: AgentRunningSessionTranscript
            var endedPreparation = false
            var sawRelease = false

            init(_ reader: AgentWindowSessionProjection) {
                transcript = reader.transcript
            }

            func hasPreparedRuntime(_ id: UUID) -> Bool {
                manager.sessionLinkHost.hasPreparedRuntime(id)
            }

            func claimPreparedRuntimeVisit(_ id: UUID) -> Bool {
                manager.sessionLinkHost.claimPreparedRuntimeVisit(id)
            }

            func finishPreparedRuntimeVisit(_ id: UUID) {
                manager.sessionLinkHost.finishPreparedRuntimeVisit(id)
            }

            func beginPreparedOversightPreparation(_ id: UUID) {
                manager.sessionLinkHost.beginPreparedOversightPreparation(id)
            }

            func endPreparedOversightPreparation(_ id: UUID) {
                manager.sessionLinkHost.endPreparedOversightPreparation(id)
            }

            func releasePreparedOversightOwnerForVisit(sessionID: UUID, preparingReplacement: Bool) async -> Bool {
                guard !endedPreparation, sessionID == transcript.sessionID, !preparingReplacement else {
                    return await manager.sessionLinkHost.releasePreparedOversightOwnerForVisit(sessionID: sessionID, preparingReplacement: preparingReplacement)
                }
                endedPreparation = true
                XCTAssertNotNil(transcript.snapshot)
                manager.sessionLinkHost.endPreparedOversightPreparation(sessionID)
                _ = await manager.sessionLinkHost.releasePreparedOversightOwnerForVisit(sessionID: sessionID)
                do {
                    try await AsyncTestWait.waitUntil("writer release delivered during handoff") {
                        self.transcript.snapshot == nil && !self.manager.sessionLinkHost.hasPreparedRuntime(sessionID)
                    }
                    sawRelease = true
                } catch {
                    XCTFail("Missing release while the visit was waiting. \(error)")
                }
                return false
            }

            func queuePreparedRuntimeVisit(_ id: UUID, resume: @escaping @MainActor () async -> Void) {
                manager.sessionLinkHost.queuePreparedRuntimeVisit(id, resume: resume)
            }

            func prepareScopedSavedTarget(_ id: UUID, isStillAuthorized: @escaping @MainActor () -> Bool) async -> Bool {
                await manager.sessionLinkHost.prepareScopedSavedTarget(id, isStillAuthorized: isStillAuthorized)
            }
        }

        private func verifySharedSessionHandoff(childSelectedOnEntry: Bool, lateCleanup: Bool, switchDuringLoad: Bool = false) async throws {
            let foreground = ComposeTabState(name: "Foreground")
            let sessionID = UUID()
            let lane = ComposeTabState(name: "Child", activeAgentSessionID: sessionID)
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Child workspace")
            workspace.composeTabs = [foreground, lane]
            workspace.activeComposeTabID = childSelectedOnEntry ? lane.id : foreground.id
            try await Fixture.run(seeds: [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true), workspace]) { fixture in
                try await fixture.withScopedRuntime {
                    let first = fixture.makeWindow()
                    let second = fixture.makeWindow()
                    for window in [first, second] {
                        await window.workspaceManager.awaitInitialized()
                        try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                    }
                    // Cover both a local tab visit and opening the workspace with the live child
                    // already selected. In the latter case its writer must predate both windows' visits.
                    if !childSelectedOnEntry {
                        let switched = await first.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                        XCTAssertTrue(switched.didSwitch)
                    }
                    let active = try XCTUnwrap(first.workspaceManager.workspace(withID: workspace.id))
                    XCTAssertEqual(active.activeComposeTabID, workspace.activeComposeTabID)
                    XCTAssertNotEqual(second.workspaceManager.activeWorkspaceID, workspace.id)
                    let original = AgentChatItem(kind: .user, text: "Question from a saved agent", sequenceIndex: 0)
                    _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                        id: sessionID, workspaceID: workspace.id, composeTabID: lane.id, name: lane.name,
                        items: [AgentChatItemPersist(from: original)]
                    ), for: active)
                    let manager = WindowStatesManager.shared
                    manager.sessionLinkHost.beginPreparedOversightPreparation(sessionID)
                    var held = true
                    var visit: LateCleanupVisit?
                    defer {
                        first.agentModeViewModel.preparedSessionRuntimes = manager.sessionLinkHost
                        if held, visit?.endedPreparation != true { manager.sessionLinkHost.endPreparedOversightPreparation(sessionID) }
                    }
                    let writer = try await manager.sessionLinkHost.prepareSavedOversightTarget(sessionID, isStillAuthorized: { true }).get()
                    try fixture.ownSavedHostForCleanup(XCTUnwrap(writer.scope.executableHost), sessionID: sessionID)
                    let originalRun = UUID()
                    writer.session.installRunID(originalRun)
                    writer.session.runState = .running
                    defer {
                        if writer.session.runID == originalRun {
                            writer.session.clearPendingApprovals()
                            _ = writer.session.clearRunID(ifCurrent: originalRun)
                            writer.session.runState = .completed
                        }
                    }
                    let approval = AgentApprovalRequest(
                        requestID: .acp("shared-approval"), method: "session/request_permission",
                        kind: .commandExecution, threadID: "t", turnID: "turn", itemID: "tool", plainApproveAvailable: true
                    )
                    writer.session.enqueuePendingApproval(approval)
                    AgentSessionInteractionRuntime.reconcileInteractiveRunState(writer.session)
                    let route = AgentSessionDeepLinkRoute(
                        workspaceID: workspace.id, tabID: lane.id, sessionID: sessionID, interactionID: approval.id
                    )
                    if switchDuringLoad {
                        let model = first.agentModeViewModel
                        model.setAgentModeActive(true)
                        let gate = fixture.makeGate()
                        let entered = OSAllocatedUnfairLock(initialState: false)
                        writer.session.displayProjectionTranscriptRevision = nil
                        AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: lane.id) { _ in
                            entered.withLock { $0 = true }
                            await gate.wait()
                        }
                        defer {
                            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: lane.id, nil)
                            gate.release()
                        }
                        let reveals = model.notificationAttention.revealRequests.sink { tabID in
                            XCTAssertNotEqual(tabID, lane.id, "A superseded route must not reveal the pending approval")
                        }
                        defer { reveals.cancel() }
                        let pending = Task { await first.routeToAgentSession(route, validatedWorkspace: active) }
                        defer { pending.cancel() }
                        try await AsyncTestWait.waitUntil("the selected reader is building its first snapshot") {
                            entered.withLock { $0 } && model.ui.sharedSession.current?.transcript.isLoading == true
                        }
                        fixture.ownAgentHostForCleanup(model.runtimeHost)
                        XCTAssertNil(model.ui.sharedSession.current?.transcript.snapshot)
                        await first.promptManager.switchComposeTab(foreground.id)
                        gate.release()
                        let result = await pending.value
                        XCTAssertEqual(result, .tabUnavailable)
                        XCTAssertEqual(first.promptManager.activeComposeTabID, foreground.id)
                        XCTAssertNil(model.ui.sharedSession.current)
                        XCTAssertEqual(writer.session.pendingApproval?.id, approval.id)
                        XCTAssertTrue(writer.isCurrent)
                        return
                    }
                    for window in [first, second] {
                        let model = window.agentModeViewModel
                        model.setAgentModeActive(true)
                        let routed = await window.routeToAgentSession(route, validatedWorkspace: active)
                        fixture.ownAgentHostForCleanup(model.runtimeHost)
                        XCTAssertFalse(model.runtimeHost === writer.scope.executableHost, "A child host cannot own the entire window")
                        XCTAssertFalse(writer.scope.presentation.hasPresenter(for: writer.session))
                        XCTAssertTrue(writer.isCurrent)
                        XCTAssertEqual(routed, .routed)
                        XCTAssertTrue(model.isAgentSessionDisplayed(tabID: lane.id, sessionID: sessionID))
                        XCTAssertNil(model.sessions[lane.id])
                    }
                    let activeReader = try XCTUnwrap(first.agentModeViewModel.ui.sharedSession.current)
                    let hidden = second.agentModeViewModel
                    let oldReader = try XCTUnwrap(hidden.ui.sharedSession.current)
                    activeReader.draft.text = "first reader"
                    oldReader.draft.text = "second reader"
                    hidden.setAgentModeActive(false)
                    oldReader.submitApprovalDecision(requestID: approval.id, decision: .decline)
                    XCTAssertEqual(writer.session.pendingApproval?.id, approval.id)
                    let inactiveSend = await oldReader.send("second reader")
                    guard case .blocked = inactiveSend else { return XCTFail("A hidden reader must not send") }
                    if lateCleanup {
                        visit = LateCleanupVisit(activeReader)
                        first.agentModeViewModel.preparedSessionRuntimes = visit
                    }
                    activeReader.submitApprovalDecision(requestID: approval.id, decision: .accept)
                    XCTAssertNil(writer.session.pendingApproval)
                    _ = writer.session.clearRunID(ifCurrent: originalRun)
                    writer.session.runState = .completed
                    writer.scope.presentation.runStateChanged(writer.session)
                    if !lateCleanup {
                        manager.sessionLinkHost.endPreparedOversightPreparation(sessionID)
                        held = false
                    }
                    try await AsyncTestWait.waitUntil("visible reader takes over after release", timeout: 15) {
                        first.agentModeViewModel.sessions[lane.id]?.hasLoadedPersistedState == true
                            && first.agentModeViewModel.draftRuntime.text(for: lane.id) == "first reader"
                    }
                    if lateCleanup { XCTAssertEqual(visit?.sawRelease, true) }
                    XCTAssertNil(hidden.sessions[lane.id])
                    hidden.setAgentModeActive(true)
                    let successor = try XCTUnwrap(hidden.ui.sharedSession.current)
                    XCTAssertFalse(successor === oldReader)
                    XCTAssertTrue(successor.isCurrent())
                    XCTAssertFalse(oldReader.isCurrent())
                    XCTAssertFalse(successor.isRetainedSession)
                    XCTAssertEqual(successor.draft.text, "second reader")
                    XCTAssertEqual(first.agentModeViewModel.draftRuntime.text(for: lane.id), "first reader")
                    XCTAssertNil(hidden.sessions[lane.id])
                }
            }
        }

        func testOverseerOpensIdleHistoryNormallyAndReadsExactRunningHistory() async throws {
            let foreground = ComposeTabState(name: "Foreground")
            let currentID = UUID()
            let idleID = UUID()
            let runningID = UUID()
            let carrier = ComposeTabState(name: "Current chat", activeAgentSessionID: currentID)
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Historical session workspace")
            workspace.composeTabs = [foreground, carrier]
            workspace.activeComposeTabID = foreground.id
            try await Fixture.run(seeds: [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true), workspace]) { fixture in
                try await fixture.withScopedRuntime {
                    let window = fixture.makeWindow()
                    let manager = WindowStatesManager.shared
                    await window.workspaceManager.awaitInitialized()
                    try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                    let switched = await window.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                    XCTAssertTrue(switched.didSwitch)
                    let active = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                    for (sessionID, title) in [(currentID, "Current chat"), (idleID, "Idle history"), (runningID, "Running history")] {
                        _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                            id: sessionID, workspaceID: workspace.id, composeTabID: carrier.id, name: title,
                            items: [AgentChatItemPersist(from: .user(title, sequenceIndex: 0))]
                        ), for: active)
                    }

                    let idleRoute = AgentSessionDeepLinkRoute(workspaceID: workspace.id, tabID: carrier.id, sessionID: idleID)
                    let idle = await window.routeToAgentSession(idleRoute, validatedWorkspace: active, canReadRunningTranscript: true)
                    XCTAssertEqual(idle, .routed)
                    XCTAssertEqual(window.promptManager.activeComposeTabID, carrier.id)
                    let viewModel = window.agentModeViewModel
                    fixture.ownAgentHostForCleanup(viewModel.runtimeHost)
                    let idleSession = try XCTUnwrap(viewModel.sessions[carrier.id])
                    XCTAssertEqual(idleSession.activeAgentSessionID, idleID)
                    XCTAssertNil(viewModel.ui.runningSessionTranscript.transcript)
                    await window.workspaceManager.debugDrainScheduledSaves()

                    manager.sessionLinkHost.beginPreparedOversightPreparation(runningID)
                    defer { manager.sessionLinkHost.endPreparedOversightPreparation(runningID) }
                    let writer = try await manager.sessionLinkHost.prepareSavedOversightTarget(runningID, isStillAuthorized: { true }).get()
                    try fixture.ownSavedHostForCleanup(XCTUnwrap(writer.scope.executableHost), sessionID: runningID)
                    let runID = UUID()
                    writer.session.installRunID(runID)
                    writer.session.runState = .running
                    defer {
                        _ = writer.session.clearRunID(ifCurrent: runID)
                        writer.session.runState = .completed
                    }

                    let runningRoute = AgentSessionDeepLinkRoute(workspaceID: workspace.id, tabID: carrier.id, sessionID: runningID)
                    let running = await window.routeToAgentSession(runningRoute, validatedWorkspace: active, canReadRunningTranscript: true)
                    XCTAssertEqual(running, .routed)
                    let reader = try XCTUnwrap(viewModel.ui.runningSessionTranscript.transcript)
                    try await AsyncTestWait.waitUntil("the running history reader publishes its initial snapshot") {
                        reader.snapshot != nil
                    }
                    XCTAssertTrue(viewModel.ui.runningSessionTranscript.transcript === reader)
                    XCTAssertEqual(viewModel.ui.runningSessionTranscript.transcript?.snapshot?.workingRows.first?.text, "Running history")
                    XCTAssertTrue(viewModel.sessions[carrier.id] === idleSession)
                    XCTAssertEqual(idleSession.activeAgentSessionID, idleID)
                    XCTAssertEqual(writer.session.runID, runID)
                    XCTAssertTrue(writer.isCurrent)
                    XCTAssertFalse(writer.scope.presentation.hasPresenter(for: writer.session))
                }
            }
        }

        func testDetachedChildProjectsLineageBeforeAndAfterItsFirstSave() async throws {
            let parentID = UUID()
            let parent = ComposeTabState(name: "Parent", activeAgentSessionID: parentID)
            let peerForeground = ComposeTabState(name: "Peer foreground")
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Detached children")
            workspace.composeTabs = [parent, peerForeground]
            workspace.activeComposeTabID = parent.id
            try await Fixture.run(seeds: [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true), workspace]) { fixture in
                try await fixture.withScopedRuntime {
                    let window = fixture.makeWindow()
                    let peer = fixture.makeWindow()
                    let manager = window.workspaceManager
                    let vm = window.agentModeViewModel
                    // Establish both catalog subscriptions before either window changes the workspace.
                    await manager.awaitInitialized()
                    await peer.workspaceManager.awaitInitialized()
                    try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                    try await fixture.awaitCaughtUpWithCatalogBaseline(peer)
                    let registered = try XCTUnwrap(manager.workspace(withID: workspace.id))
                    _ = try await AgentSessionDataService.shared.saveAgentSession(
                        AgentSession(id: parentID, workspaceID: workspace.id, composeTabID: parent.id, name: parent.name), for: registered
                    )
                    let opened = await manager.requestWorkspaceSwitch(to: workspace, silent: true)
                    XCTAssertTrue(opened.didSwitch)
                    let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                    XCTAssertTrue(adopted)
                    vm.setAgentModeActive(true)
                    let host = vm.runtimeHost
                    fixture.ownAgentHostForCleanup(host)
                    let source = await vm.ensureSessionReady(tabID: parent.id, reconnectActiveProviders: false, expectedWorkspaceID: workspace.id)
                    XCTAssertEqual(source.activeAgentSessionID, parentID)
                    XCTAssertTrue(source.qualifiedRestorationReadiness.isAuthoritative)
                    try await AsyncTestWait.waitUntil("parent index and initial selection settled") {
                        vm.sessionListCacheReady && vm.sessionIndexStore.sidebarRestoreBaseline == nil
                    }
                    let runID = UUID()
                    source.installRunID(runID)
                    defer { _ = source.clearRunID(ifCurrent: runID) }
                    let switched = await peer.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                    XCTAssertTrue(switched.didSwitch)
                    let peerVM = peer.agentModeViewModel
                    let ready = await peerVM.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                    XCTAssertTrue(ready)
                    fixture.ownAgentHostForCleanup(peerVM.runtimeHost)
                    peerVM.setAgentModeActive(true)
                    // The shared parent has no local hydration attempt in this window. Selecting a
                    // different tab settles the initial selection while the index finishes normally.
                    await peer.promptManager.switchComposeTab(peerForeground.id)
                    XCTAssertEqual(peer.promptManager.activeComposeTabID, peerForeground.id)
                    XCTAssertNil(peerVM.sessions[parent.id])
                    try await AsyncTestWait.waitUntil("peer index settled") {
                        peerVM.sessionListCacheReady && peerVM.sessionIndexStore.sidebarRestoreBaseline == nil
                    }
                    XCTAssertEqual(peerVM.ownerValidatedSessionIndex[parentID]?.tabID, parent.id)
                    // Finish the peer's foreground change before pausing its replica.
                    try await fixture.acknowledgeWindowObservers(peer)
                    await peer.workspaceManager.debugDrainScheduledSaves()
                    await peer.workspaceManager.debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: workspace.id)
                    // Pause only the peer's carrier feed. It must receive the save first.
                    let bridge = try XCTUnwrap(peer.domainWorkspacePresentationBridgeForTesting)
                    await bridge.stopAndJoinForTesting()
                    let admission = try await childAdmission(host: host, source: source, tab: parent, workspaceID: workspace.id, runID: runID)
                    let child = try await AgentHostSessionCreation.publish(from: admission, name: "Detached")
                    let id = child.command.identity.sessionID
                    let session = child.command.writer.session
                    fixture.ownSavedHostForCleanup(child.host, sessionID: id)
                    let owners = WindowStatesManager.shared.sessionLinkHost
                    do {
                        // Production retains control across configuration. Keep this idle
                        // fixture's writer until the peer has observed both saves.
                        owners.beginPreparedOversightPreparation(id)
                        defer { owners.endPreparedOversightPreparation(id) }
                        try await AsyncTestWait.waitUntil("source window projects the published child carrier", timeout: 15) {
                            guard let active = manager.activeWorkspace, active.id == workspace.id else { return false }
                            return active.composeTabs.contains { $0.id == session.tabID && $0.activeAgentSessionID == id }
                        }
                        let tabs = try XCTUnwrap(manager.activeWorkspace?.composeTabs)
                        XCTAssertNil(vm.ownerValidatedSessionIndex[id])
                        let row = try XCTUnwrap(vm.agentChatsSidebarSessions(for: tabs).first { $0.sessionID == id })
                        XCTAssertEqual(row.parentSessionID, parentID)
                        XCTAssertEqual(row.depth, 1)
                        await window.promptManager.switchComposeTab(session.tabID)
                        let reader = try XCTUnwrap(vm.ui.sharedSession.current?.transcript)
                        XCTAssertTrue(reader.isLoading)
                        XCTAssertNil(reader.snapshot)
                        let configured = try await child.commitConfiguredCreation()
                        XCTAssertEqual(configured.writer.identity, child.command.writer.identity)
                        let committedRow = try XCTUnwrap(vm.agentChatsSidebarSessions(for: tabs).first { $0.sessionID == id })
                        XCTAssertEqual(committedRow.parentSessionID, parentID)
                        XCTAssertEqual(committedRow.depth, 1)
                        try await AsyncTestWait.waitUntil("configured child leaves loading") { reader.snapshot != nil }
                        XCTAssertEqual(vm.ownerValidatedSessionIndex[id]?.parentSessionID, parentID)
                        XCTAssertNil(peer.workspaceManager.composeTab(with: session.tabID))
                        XCTAssertEqual(peerVM.ownerValidatedSessionIndex[id]?.parentSessionID, parentID)
                        XCTAssertEqual(peerVM.sessionIndexStore.sessionIndexEntriesApplyingLocalOverlay(to: [:])[id]?.parentSessionID, parentID)
                        // A lagging peer can also know the tab before it learns the binding.
                        let peerIndex = try XCTUnwrap(peer.workspaceManager.workspaces.firstIndex { $0.id == workspace.id })
                        let empty = ComposeTabState(id: session.tabID, name: "Empty")
                        peer.workspaceManager.workspaces[peerIndex].composeTabs.append(empty)
                        session.runState = .completed
                        session.isDirty = true
                        try await child.host.scope.persistence.flushSaveRequired(writer: configured.writer).get()
                        XCTAssertNotNil(peerVM.ui.peerSessionIndex.pendingPeerBindings[session.tabID])
                        XCTAssertNotEqual(peerVM.ownerValidatedSessionIndex[id]?.lastRunStateRaw, AgentSessionRunState.completed.rawValue)
                        bridge.start()
                        try await AsyncTestWait.waitUntil("peer carrier projected after save") {
                            peer.workspaceManager.composeTab(with: session.tabID)?.activeAgentSessionID == id
                                && peerVM.ownerValidatedSessionIndex[id]?.lastRunStateRaw == AgentSessionRunState.completed.rawValue
                        }
                        XCTAssertNil(vm.sessions[session.tabID])
                        XCTAssertTrue(child.command.writer.isCurrent)
                    } catch {
                        await child.discardIfProvisional()
                        throw error
                    }
                    let drain = owners.startSavedHostRetirement(child.host, sessionID: id, destructive: false)
                    let outcome = await drain.wait(until: .now.advanced(by: .seconds(5)))
                    XCTAssertEqual(outcome, .released)
                    let rows = vm.agentChatsSidebarSessions(for: window.promptManager.currentComposeTabs)
                    XCTAssertEqual(rows.first { $0.sessionID == id }?.depth, 1)
                    let peerRows = peerVM.agentChatsSidebarSessions(for: peer.promptManager.currentComposeTabs)
                    XCTAssertEqual(peerRows.first { $0.sessionID == id }?.depth, 1)
                    XCTAssertEqual(window.promptManager.activeComposeTabID, session.tabID)
                    try await AsyncTestWait.waitUntil("released child hydrates without reselecting the tab") {
                        vm.sessions[session.tabID]?.qualifiedRestorationReadiness.isAuthoritative == true
                    }
                    XCTAssertFalse(child.command.writer.isCurrent)
                    XCTAssertEqual(vm.sessions[session.tabID]?.activeAgentSessionID, id)
                    XCTAssertEqual(vm.sessions[session.tabID]?.parentSessionID, parentID)
                    XCTAssertNil(vm.ui.sharedSession.current)
                }
            }
        }

        private func childAdmission(
            host: AgentSessionRuntimeHost, source: AgentTabSession, tab: ComposeTabState, workspaceID: UUID, runID: UUID
        ) async throws -> AgentRunHostAdmission {
            let command = try host.scope.admit(session: source, expectedWorkspaceID: workspaceID)
            let connectionID = UUID()
            var context = MCPTabContextSnapshot(
                tabID: tab.id, windowID: host.routeID, workspaceID: workspaceID, promptText: "", selection: tab.selection,
                selectedMetaPromptIDs: [], tabName: tab.name, runID: runID, activeAgentSessionID: command.identity.sessionID, explicitlyBound: false
            )
            context.routeOwnerIdentity = ObjectIdentifier(host.route)
            context.modelWriterAtBinding = .captured(command.identity)
            host.route.runRouteBindings.tabContextByConnectionID[connectionID] = context
            host.route.publishBinding(connectionID: connectionID, context: context)
            await host.route.settleRoutingPublications()
            await ServerNetworkManager.shared.debugSeedConnectionRunRouting(
                connectionID: connectionID, runID: runID, purpose: .agentModeRun, windowID: host.routeID
            )
            addTeardownBlock { @MainActor in
                await ServerNetworkManager.shared.cleanupRunRoutingState(for: runID, windowID: host.routeID)
            }
            let metadata = MCPRequestMetadata(connectionID: connectionID, clientName: nil, windowID: host.routeID)
            return try await AgentRunHostAdmission(host: host, invocation: .trustedLocal(toolName: "agent_run", metadata: metadata))
        }

        func testUnopenedManagedLaneKeepsPeerIndexIsolatedAndOpensInteractively() async throws {
            let workspace = Fixture.model(id: Fixture.requestedID, name: "Managed lanes")
            try await Fixture.run(seeds: [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true), workspace]) { fixture in
                try await fixture.withScopedRuntime {
                    let peer = fixture.makeWindow(), local = fixture.makeWindow()
                    for window in [peer, local] {
                        await window.workspaceManager.awaitInitialized()
                        try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                        let opened = await window.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                        XCTAssertTrue(opened.didSwitch)
                        let vm = window.agentModeViewModel
                        let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                        XCTAssertTrue(adopted)
                        vm.setAgentModeActive(true)
                        fixture.ownAgentHostForCleanup(vm.runtimeHost)
                    }
                    let peerVM = peer.agentModeViewModel
                    try await AsyncTestWait.waitUntil("earlier workspace replica has settled") {
                        peerVM.sessionListCacheReady && peerVM.sessionIndexStore.sidebarRestoreBaseline == nil
                    }
                    let peerIndex = peerVM.ownerValidatedSessionIndex
                    local.apiSettingsViewModel.isOpenCodeConnected = true
                    let host = local.agentModeViewModel.runtimeHost
                    let models = try XCTUnwrap(host.workspaceActivation?.modelAvailability)
                    let creator = UUID()
                    let result = try await host.createManagedLane(
                        workspaceID: workspace.id, creatorSessionID: creator, sessionName: "Independent lane",
                        selection: .init(
                            role: .pair, agentRaw: "openCode", modelRaw: AgentModelCatalog.defaultModelRaw(for: .openCode, availability: models),
                            reasoningEffortRaw: nil, modelParameterSelections: []
                        ), authorizesPublication: { true }
                    )
                    guard case let .created(id, tabID, _) = result else { return XCTFail("Lane creation did not commit") }
                    let lane = try XCTUnwrap(host.scope.sessions[tabID])
                    XCTAssertEqual(lane.createdByOverseerSessionID, creator)
                    XCTAssertNil(lane.parentSessionID)
                    try await fixture.awaitCaughtUpWithCatalogBaseline(peer)
                    XCTAssertEqual(peer.workspaceManager.composeTab(with: tabID)?.activeAgentSessionID, id)
                    XCTAssertNil(peerVM.sessions[tabID])
                    XCTAssertEqual(peerVM.ownerValidatedSessionIndex, peerIndex)
                    for window in [local, peer] {
                        try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                        await window.promptManager.switchComposeTab(tabID)
                        XCTAssertNil(window.agentModeViewModel.ui.sharedSession.unavailableTabID)
                    }
                    XCTAssertEqual(local.agentModeViewModel.sessions[tabID]?.activeAgentSessionID, id)
                    XCTAssertEqual(peer.agentModeViewModel.ui.sharedSession.current?.tabID, tabID)
                    XCTAssertNil(peer.agentModeViewModel.sessions[tabID])
                }
            }
        }

        func testRetainedChildDetailFollowsTheExactWriterThroughTerminalCommit() async throws {
            let foreground = ComposeTabState(name: "Foreground")
            let id = UUID()
            let child = ComposeTabState(name: "Child", activeAgentSessionID: id)
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Retained child")
            workspace.composeTabs = [foreground, child]
            workspace.activeComposeTabID = foreground.id
            try await Fixture.run(seeds: [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true), workspace]) { fixture in
                try await fixture.withScopedRuntime {
                    let window = fixture.makeWindow()
                    let vm = window.agentModeViewModel
                    let manager = WindowStatesManager.shared
                    await window.workspaceManager.awaitInitialized()
                    try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                    let opened = await window.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                    XCTAssertTrue(opened.didSwitch)
                    let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                    XCTAssertTrue(adopted)
                    vm.setAgentModeActive(true)
                    let active = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                    XCTAssertEqual(active.id, workspace.id)
                    let message = AgentChatItem(kind: .user, text: "Retained child message", sequenceIndex: 0)
                    _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                        id: id, workspaceID: workspace.id, composeTabID: child.id, name: child.name,
                        items: [AgentChatItemPersist(from: message)], parentSessionID: UUID()
                    ), for: active)
                    manager.sessionLinkHost.beginPreparedOversightPreparation(id)
                    defer { manager.sessionLinkHost.endPreparedOversightPreparation(id) }
                    let writer = try await manager.sessionLinkHost.prepareSavedOversightTarget(id, isStillAuthorized: { true }).get()
                    try fixture.ownSavedHostForCleanup(XCTUnwrap(writer.scope.executableHost), sessionID: id)
                    let peerUpdates = PassthroughSubject<Void, Never>()
                    vm.ui.sharedSession.carrierChanges = peerUpdates.eraseToAnyPublisher()
                    vm.ui.sharedSession.resolveActions = { _, _ in nil }
                    for state in [AgentSessionRunState.running, .completed, .failed, .cancelled] {
                        writer.session.runState = state
                        await window.promptManager.switchComposeTab(child.id)
                        let reader = try XCTUnwrap(vm.ui.sharedSession.current?.transcript)
                        try await AsyncTestWait.waitUntil("the retained child reader publishes its initial snapshot") {
                            reader.snapshot != nil
                        }
                        XCTAssertTrue(vm.ui.sharedSession.current?.transcript === reader)
                        XCTAssertEqual(reader.snapshot?.workingRows.first?.text, message.text)
                        XCTAssertEqual(reader.snapshot?.runState, state)
                        XCTAssertEqual(vm.ui.sharedSession.current?.hasInteractiveRoute, false)
                        if state == .running {
                            let snapshot = reader.snapshot
                            peerUpdates.send()
                            let updates = OSAllocatedUnfairLock(initialState: 0)
                            @MainActor
                            func observeRoute() {
                                withObservationTracking {
                                    _ = vm.ui.sharedSession.current?.hasInteractiveRoute
                                } onChange: {
                                    updates.withLock { $0 += 1 }
                                }
                            }
                            observeRoute()
                            peerUpdates.send()
                            XCTAssertEqual(updates.withLock { $0 }, 0, "An unchanged route should not invalidate the composer")
                            vm.ui.sharedSession.resolveActions = { _, _ in
                                .init(submit: { _, _ in .blocked(message: "Not submitted") }, stop: { _ in false })
                            }
                            peerUpdates.send()
                            XCTAssertEqual(updates.withLock { $0 }, 1)
                            XCTAssertEqual(vm.ui.sharedSession.current?.hasInteractiveRoute, true)
                            observeRoute()
                            vm.ui.sharedSession.resolveActions = { _, _ in nil }
                            peerUpdates.send()
                            XCTAssertEqual(updates.withLock { $0 }, 2)
                            XCTAssertEqual(vm.ui.sharedSession.current?.hasInteractiveRoute, false)
                            XCTAssertEqual(reader.snapshot, snapshot)
                        }
                        XCTAssertNil(vm.sessions[child.id])
                        XCTAssertTrue(writer.isCurrent)
                        XCTAssertFalse(writer.scope.presentation.hasPresenter(for: writer.session))
                        await window.promptManager.switchComposeTab(foreground.id)
                        XCTAssertNil(vm.ui.sharedSession.current)
                    }
                    XCTAssertTrue(writer.session.runLifecycle.beginTerminalCommit())
                    await window.promptManager.switchComposeTab(child.id)
                    let loading = vm.ui.sharedSession.current?.transcript
                    XCTAssertTrue(loading?.isLoading == true)
                    XCTAssertNil(loading?.snapshot)
                    writer.session.runLifecycle.completeTerminalCommit()
                    try await AsyncTestWait.waitUntil("terminal rows visible after barrier release") {
                        loading?.snapshot?.workingRows.first?.text == message.text
                    }
                    let registry = AgentSessionDeletionRegistry.shared
                    let attempt = try registry.beginDurableDeletion(sessionID: id)
                    vm.onTabChanged(child.id)
                    XCTAssertEqual(vm.ui.sharedSession.unavailableTabID, child.id)
                    XCTAssertNil(vm.ui.sharedSession.current?.transcript)
                    registry.didFailDurableDeletion(attempt)
                    try await AsyncTestWait.waitUntil("failed deletion restores the selected reader") {
                        vm.ui.sharedSession.current?.transcript != nil
                    }
                    let reader = try XCTUnwrap(vm.ui.sharedSession.current?.transcript)
                    XCTAssertEqual(reader.snapshot?.workingRows.first?.text, message.text)
                    let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == workspace.id })
                    window.workspaceManager.workspaces[index].composeTabs[1].activeAgentSessionID = UUID()
                    try await AsyncTestWait.waitUntil("rebound carrier loses access to the original rows") { reader.snapshot == nil }
                    window.workspaceManager.workspaces[index].composeTabs[1].activeAgentSessionID = id
                    try await AsyncTestWait.waitUntil("restored carrier revalidates the exact writer") {
                        reader.snapshot?.workingRows.first?.text == message.text
                    }
                    let duplicate = StashedTab(tab: ComposeTabState(name: "Stale copy", activeAgentSessionID: id))
                    window.workspaceManager.workspaces[index].stashedTabs.append(duplicate)
                    vm.onTabChanged(child.id)
                    XCTAssertEqual(vm.ui.sharedSession.unavailableTabID, child.id)
                    XCTAssertNil(vm.ui.sharedSession.current)
                    window.workspaceManager.workspaces[index].stashedTabs.removeAll { $0.id == duplicate.id }
                    try await AsyncTestWait.waitUntil("removing a duplicate restores the reader without another writer event") {
                        vm.ui.sharedSession.current?.transcript.snapshot?.workingRows.first?.text == message.text
                    }
                    XCTAssertTrue(writer.isCurrent)
                }
            }
        }

        func testSavedHostVisitResumesLatestPresenterOnlyAfterExplicitFailedSaveRecovery() async throws {
            let foreground = ComposeTabState(name: "Foreground")
            let targetID = UUID()
            let carrier = ComposeTabState(name: "Deferred saved visit", activeAgentSessionID: targetID)
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Saved visit workspace")
            workspace.composeTabs = [foreground]
            workspace.stashedTabs = [StashedTab(tab: carrier)]
            workspace.activeComposeTabID = foreground.id
            try await Fixture.run(seeds: [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true), workspace]) { fixture in
                try await fixture.withScopedRuntime {
                    let manager = WindowStatesManager.shared
                    let first = fixture.makeWindow(), latest = fixture.makeWindow()
                    for window in [first, latest] {
                        await window.workspaceManager.awaitInitialized()
                        try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                        let result = await window.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                        XCTAssertTrue(result.didSwitch)
                        window.agentModeViewModel.preparedSessionRuntimes = manager.sessionLinkHost
                        XCTAssertEqual(window.promptManager.activeComposeTabID, foreground.id)
                    }
                    let active = try XCTUnwrap(latest.workspaceManager.activeWorkspace)
                    let file = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                        id: targetID, workspaceID: workspace.id, composeTabID: carrier.id, name: "Saved payload title",
                        items: [AgentChatItemPersist(from: AgentChatItem(kind: .assistant, text: "Original durable transcript", sequenceIndex: 0))]
                    ), for: active)
                    manager.sessionLinkHost.beginPreparedOversightPreparation(targetID)
                    var holdingPreparation = true
                    @MainActor func releasePreparation() {
                        if holdingPreparation {
                            holdingPreparation = false
                            manager.sessionLinkHost.endPreparedOversightPreparation(targetID)
                        }
                    }
                    defer { releasePreparation() }
                    let writer = try await manager.sessionLinkHost.prepareSavedOversightTarget(targetID, isStillAuthorized: { true }).get()
                    let host = try XCTUnwrap(writer.scope.executableHost)
                    fixture.ownSavedHostForCleanup(host, sessionID: targetID)
                    let links = try XCTUnwrap(host.scope.linkExecution)
                    let endpoint = try XCTUnwrap(links.agentSessionLinkObserverEndpoint(tabID: carrier.id))
                    let candidate = try XCTUnwrap(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: true))
                    XCTAssertEqual(candidate.displayName, "Saved payload title")
                    XCTAssertEqual(candidate.locationLabel, "\(workspace.name) (main)")
                    XCTAssertNil(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: false)?.locationLabel)
                    let parent = UUID()
                    do {
                        let firstVisit = await first.navigateAgentDeepLinkTab(carrier.id, sessionID: targetID, workspaceID: workspace.id)
                        XCTAssertEqual(firstVisit, .blockedByActiveDifferentSession)
                        XCTAssertTrue(writer.scope.executableHost === host)
                        XCTAssertFalse(writer.scope.isRetiring, "A visit cannot retire an admitted preparation")
                        XCTAssertNil(first.agentModeViewModel.sessions[carrier.id])
                        try FileManager.default.removeItem(at: file)
                        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
                        writer.session.organizationalParentID = parent
                        writer.session.isDirty = true
                        releasePreparation()
                        try await AsyncTestWait.waitUntil("saved host drain reached retained failure") {
                            if case .retained? = writer.scope.retainedDrain?.outcome { return true }
                            return false
                        }
                        let drain = try XCTUnwrap(writer.scope.retainedDrain)
                        XCTAssertFalse(host.route.isClosing)
                        XCTAssertFalse(writer.scope.hasReleasedWriterClaims)
                        let secondVisit = await latest.navigateAgentDeepLinkTab(carrier.id, sessionID: targetID, workspaceID: workspace.id)
                        XCTAssertEqual(secondVisit, .blockedByActiveDifferentSession)
                        XCTAssertTrue(writer.scope.retainedDrain === drain)
                        XCTAssertEqual(first.promptManager.activeComposeTabID, foreground.id)
                        XCTAssertEqual(latest.promptManager.activeComposeTabID, foreground.id)
                        XCTAssertNil(latest.agentModeViewModel.sessions[carrier.id])
                        try FileManager.default.removeItem(at: file)
                        let warningID = AppAgentSessionLinkHost.agentHostRecoveryWarningPrefix + drain.recoveryID.uuidString
                        await manager.sessionLinkHost.retryRetainedAgentHostDrain(warningID: warningID)
                        try await AsyncTestWait.waitUntil("latest deferred visit attaches the durable transcript") {
                            latest.promptManager.activeComposeTabID == carrier.id
                                && latest.agentModeViewModel.sessions[carrier.id]?.permitsBoundOperationAndSave == true
                        }
                        XCTAssertEqual(first.promptManager.activeComposeTabID, foreground.id)
                        XCTAssertNil(first.agentModeViewModel.sessions[carrier.id])
                        fixture.ownAgentHostForCleanup(latest.agentModeViewModel.runtimeHost)
                        let reattached = try XCTUnwrap(latest.agentModeViewModel.sessions[carrier.id])
                        XCTAssertFalse(reattached === writer.session)
                        XCTAssertEqual(reattached.activeAgentSessionID, targetID)
                        XCTAssertEqual(reattached.organizationalParentID, parent)
                        XCTAssertNil(reattached.activeRunOwnership)
                        XCTAssertTrue(writer.scope.hasReleasedWriterClaims)
                        XCTAssertTrue(host.route.isClosing)
                        let saved = try await AgentSessionDataService.shared.loadAgentSession(id: targetID, for: active)
                        XCTAssertEqual(saved?.organizationalParentID, parent)
                        XCTAssertEqual(drain.outcome, .released)
                    } catch {
                        releasePreparation()
                        if (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                            try? FileManager.default.removeItem(at: file)
                        }
                        let drain = host.beginFinalShutdown()
                        drain.attemptRecovery()
                        _ = await drain.wait(until: .now.advanced(by: .seconds(5)))
                        throw error
                    }
                }
            }
        }

        // MARK: Off-main catalog preparation and its new suspension boundary

        func testInitialCatalogSurvivesRepeatedLocalWitnessChangesWithStaleLegacyIndex() async throws {
            try await Fixture.run { f in
                let system = try XCTUnwrap(Fixture.standardSeeds.first { $0.id == Fixture.defaultID })
                try f.writeLegacyIndex([system])
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                XCTAssertTrue(manager.workspaces.isEmpty, "authority-backed init skips synchronous legacy corpus load")
                manager.workspaces = [system]
                XCTAssertFalse(manager.hasAcceptedDomainCatalogForRestoration)
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { wasOnMainThread in
                    XCTAssertFalse(wasOnMainThread)
                    preparations += 1
                    manager.markWorkspaceDirty(workspaceID: Fixture.defaultID)
                }
                window.restartDomainWorkspaceProjectionForTesting()
                let accepted = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(accepted.catalogReceipt?.kind, .full)
                XCTAssertEqual(accepted.catalogReceipt?.completeness, .complete)
                XCTAssertEqual(Set(manager.workspaces.map(\.id)), Fixture.standardIDs)
                XCTAssertTrue(manager.hasAcceptedDomainCatalogForRestoration)
                XCTAssertTrue(manager.isWorkspaceAvailableForWindowRestoration(Fixture.requestedID))
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
                XCTAssertEqual(preparations, 1, "local witness changes must not discard immutable canonical decodes")
                XCTAssertEqual(try f.legacyIDs(), [Fixture.defaultID], "restoration readiness must come from the authority, not an index rewrite")
            }
        }

        func testProgrammaticWorkspaceRoutingJoinsCatalogAfterFastDefaultInitialization() async throws {
            try await Fixture.run { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let gate = f.makeGate()
                let entered = Signal("first catalog projection held before applying")
                bridge.catalogPreparationDidFinishForTesting = { _ in
                    entered.fire()
                    await gate.wait()
                }
                try await f.wait(entered)
                await manager.awaitInitialized()
                XCTAssertNil(manager.activeWorkspaceID)
                XCTAssertNil(manager.workspace(withID: Fixture.requestedID))

                let route = f.startOwned {
                    await window.awaitWorkspaceRoutingReadiness()
                    return manager.workspace(withID: Fixture.requestedID)
                }
                let cancelledRoute = f.startOwned {
                    await window.awaitWorkspaceRoutingReadiness()
                    return Task.isCancelled
                }
                try await AsyncTestWait.waitUntil("both routes join the held initial catalog") {
                    bridge.initialProjectionWaiterCountForTesting == 2
                }
                cancelledRoute.cancel()
                try await AsyncTestWait.waitUntil("cancellation releases only its route") {
                    bridge.initialProjectionWaiterCountForTesting == 1
                }
                let wasCancelled = await cancelledRoute.value
                XCTAssertTrue(wasCancelled)
                XCTAssertNil(manager.workspace(withID: Fixture.requestedID))

                gate.release()
                let target = await route.value
                let workspace = try XCTUnwrap(target)
                XCTAssertEqual(workspace.id, Fixture.requestedID)
                let activation = await manager.requestWorkspaceSwitch(to: workspace, saveState: true)
                XCTAssertTrue(activation.didSwitch)
                XCTAssertEqual(manager.activeWorkspaceID, Fixture.requestedID)
            }
        }

        func testCatalogPreparationCannotOverwriteNewerPointObservedHealthWithoutRevisionChange() async throws {
            try await Fixture.run { f in
                let (window, manager, _, events) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let initial = await f.runtime.workspaceStore.snapshot()
                let original = try XCTUnwrap(initial.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                let gate = f.makeGate()
                let entered = Signal("canonical preparation held before health-only authority change")
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { _ in
                    preparations += 1
                    guard preparations == 1 else { return }
                    entered.fire()
                    await gate.wait()
                }
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.wait(entered)

                try Data("malformed externally edited workspace".utf8).write(to: original.document.fileURL, options: .atomic)
                _ = await f.runtime.workspaceStore.reloadExternalChanges()
                let latest = await f.runtime.workspaceStore.snapshot()
                let degraded = try XCTUnwrap(latest.workspaces.first { $0.document.workspaceID == original.document.workspaceID })
                XCTAssertEqual(degraded.health, .degradedReadOnly(reason: "external_workspace_decode_failed"))
                XCTAssertEqual(degraded.revisions, original.revisions)
                XCTAssertEqual(degraded.document.contentDigest, original.document.contentDigest)
                XCTAssertEqual(latest.catalogRevision, initial.catalogRevision)
                XCTAssertGreaterThan(latest.publicationSequence, initial.publicationSequence)
                manager.applyDomainAuthorityBaseline(
                    workspaceID: degraded.document.workspaceID, revisions: degraded.revisions,
                    digest: degraded.document.contentDigest, health: degraded.health,
                    catalogRevision: latest.catalogRevision
                )
                var acceptedHealth: [DomainAuthorityHealth?] = []
                let observation = bridge.projectionObservationPublisherForTesting.sink { event in
                    guard case .applied = event else { return }
                    acceptedHealth.append(manager.catalogPreparationWitness.health[original.document.workspaceID])
                }
                defer { observation.cancel() }
                gate.release()
                let accepted = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(accepted.publicationSequence, latest.publicationSequence)
                XCTAssertEqual(events.catalogCheckpoints.map(\.publicationSequence), [latest.publicationSequence], "an older writable catalog must not be accepted after a newer degraded point observation")
                XCTAssertEqual(acceptedHealth, [degraded.health])
                XCTAssertEqual(preparations, 2, "a health-only authority transition uses the existing single refetch")
                XCTAssertEqual(manager.catalogPreparationWitness.health[original.document.workspaceID], degraded.health)
            }
        }

        func testCatalogAttemptFencesHealthObservedAfterReadForFullAndMetadataApplications() async throws {
            for metadataOnly in [false, true] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let initial = await f.runtime.workspaceStore.snapshot()
                    let models = try f.decoded(initial)
                    let baseline = try XCTUnwrap(manager.applyDomainWorkspaceCatalog(
                        initial, projection: .full(models), preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .snapshotMetadata
                    ).receipt)
                    let original = try XCTUnwrap(initial.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                    let originalBytes = try Data(contentsOf: original.document.fileURL)
                    // This is the snapshot-return/preparation window from the review: the attempt
                    // predates the read, but the point observation precedes any decode witness.
                    let attempt = manager.beginDomainCatalogAttempt()
                    let stale = await f.runtime.workspaceStore.snapshot()
                    try Data("malformed externally edited workspace".utf8).write(to: original.document.fileURL, options: .atomic)
                    _ = await f.runtime.workspaceStore.reloadExternalChanges()
                    let latest = await f.runtime.workspaceStore.snapshot()
                    let degraded = try XCTUnwrap(latest.workspaces.first { $0.document.workspaceID == original.document.workspaceID })
                    XCTAssertEqual(degraded.health, .degradedReadOnly(reason: "external_workspace_decode_failed"))
                    XCTAssertEqual(degraded.revisions, original.revisions)
                    XCTAssertEqual(degraded.document.contentDigest, original.document.contentDigest)
                    XCTAssertEqual(latest.catalogRevision, initial.catalogRevision)
                    XCTAssertGreaterThan(latest.publicationSequence, stale.publicationSequence)
                    manager.applyDomainAuthorityBaseline(
                        workspaceID: degraded.document.workspaceID, revisions: degraded.revisions,
                        digest: degraded.document.contentDigest, health: degraded.health,
                        catalogRevision: latest.catalogRevision
                    )
                    let projection: DomainCatalogProjection = metadataOnly
                        ? .metadata(baselineGeneration: baseline.reconciliationGeneration) : .full(models)
                    let before = manager.workspaceChooserPresentation
                    XCTAssertEqual(manager.catalogReadRejection(stale, attempt: attempt), .superseded)
                    let rejected = manager.applyDomainWorkspaceCatalog(
                        stale, projection: projection, preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .snapshotMetadata, attempt: attempt
                    )
                    XCTAssertEqual(rejected.rejection, .superseded)
                    XCTAssertEqual(manager.domainCatalogReconciliationGeneration, baseline.reconciliationGeneration)
                    XCTAssertEqual(manager.workspaceChooserPresentation, before)
                    XCTAssertEqual(manager.catalogPreparationWitness.health[original.document.workspaceID], degraded.health)

                    // A later read may legitimately recover health without changing any document
                    // revision. Do not make disagreement with the existing baseline a permanent fence.
                    let recoveryAttempt = manager.beginDomainCatalogAttempt()
                    try originalBytes.write(to: original.document.fileURL, options: .atomic)
                    _ = await f.runtime.workspaceStore.reloadExternalChanges()
                    let recovered = await f.runtime.workspaceStore.snapshot()
                    let healthy = try XCTUnwrap(recovered.workspaces.first { $0.document.workspaceID == original.document.workspaceID })
                    XCTAssertEqual(healthy.health, .writable)
                    XCTAssertEqual(healthy.revisions, original.revisions)
                    XCTAssertEqual(recovered.catalogRevision, initial.catalogRevision)
                    let accepted = manager.applyDomainWorkspaceCatalog(
                        recovered, projection: projection, preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .snapshotMetadata, attempt: recoveryAttempt
                    )
                    XCTAssertEqual(accepted.receipt?.kind, metadataOnly ? .metadata : .full)
                    XCTAssertEqual(manager.catalogPreparationWitness.health[original.document.workspaceID], .writable)
                }
            }
        }

        func testCatalogAttemptRejectsIntermediateHealthAfterSameValuePointObservation() async throws {
            for observesIntermediateHealth in [false, true] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let initial = await f.runtime.workspaceStore.snapshot()
                    let baseline = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                        initial, projection: .full(f.decoded(initial)), preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .snapshotMetadata
                    ).receipt)
                    let original = try XCTUnwrap(initial.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                    let originalBytes = try Data(contentsOf: original.document.fileURL)
                    let attempt = manager.beginDomainCatalogAttempt()
                    try Data("malformed externally edited workspace".utf8).write(to: original.document.fileURL, options: .atomic)
                    _ = await f.runtime.workspaceStore.reloadExternalChanges()
                    let stale = await f.runtime.workspaceStore.snapshot()
                    let degraded = try XCTUnwrap(stale.workspaces.first { $0.document.workspaceID == original.document.workspaceID })
                    XCTAssertEqual(degraded.health, .degradedReadOnly(reason: "external_workspace_decode_failed"))
                    if observesIntermediateHealth {
                        manager.applyDomainAuthorityBaseline(
                            workspaceID: degraded.document.workspaceID, revisions: degraded.revisions,
                            digest: degraded.document.contentDigest, health: degraded.health,
                            catalogRevision: stale.catalogRevision
                        )
                    }
                    try originalBytes.write(to: original.document.fileURL, options: .atomic)
                    _ = await f.runtime.workspaceStore.reloadExternalChanges()
                    let recovered = await f.runtime.workspaceStore.snapshot()
                    let healthy = try XCTUnwrap(recovered.workspaces.first { $0.document.workspaceID == original.document.workspaceID })
                    XCTAssertEqual(healthy.health, original.health)
                    XCTAssertEqual(healthy.revisions, degraded.revisions)
                    XCTAssertEqual(recovered.catalogRevision, stale.catalogRevision)
                    XCTAssertGreaterThan(recovered.publicationSequence, stale.publicationSequence)
                    // Without the intermediate point read this equals the manager's existing value.
                    // It is still newer evidence than the suspended degraded snapshot.
                    manager.applyDomainAuthorityBaseline(
                        workspaceID: healthy.document.workspaceID, revisions: healthy.revisions,
                        digest: healthy.document.contentDigest, health: healthy.health,
                        catalogRevision: recovered.catalogRevision
                    )
                    let rejected = manager.applyDomainWorkspaceCatalog(
                        stale, projection: .metadata(baselineGeneration: baseline.reconciliationGeneration),
                        preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata, attempt: attempt
                    )
                    XCTAssertEqual(rejected.rejection, .superseded)
                    XCTAssertEqual(manager.domainCatalogReconciliationGeneration, baseline.reconciliationGeneration)
                    XCTAssertEqual(manager.catalogPreparationWitness.health[original.document.workspaceID], .writable)
                }
            }
        }

        func testCoveringManagerReconciliationDuringPreparationCreditsBridgeWithoutReadoptingModels() async throws {
            for coveringPreparation in [1, 2] {
                try await Fixture.run { f in
                    let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                    let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                    let gate = f.makeGate()
                    let entered = Signal("initial preparation ready before manager reconciliation")
                    var preparations = 0
                    bridge.catalogPreparationDidFinishForTesting = { _ in
                        preparations += 1
                        if preparations < coveringPreparation {
                            // Local edits no longer discard immutable canonical decodes. Exercise
                            // the final refetch using a real competing resolved catalog attempt.
                            manager.markWorkspaceDirty(workspaceID: Fixture.aardvarkID)
                            let catalog = await f.runtime.workspaceStore.snapshot()
                            XCTAssertTrue(manager.reportDomainCatalogFailure(
                                .modelProjection("competing attempt before handoff"), snapshot: catalog,
                                attempt: manager.beginDomainCatalogAttempt()
                            ))
                            return
                        }
                        entered.fire()
                        await gate.wait()
                    }
                    window.restartDomainWorkspaceProjectionForTesting()
                    try await f.wait(entered)
                    let catalog = await f.runtime.workspaceStore.snapshot()
                    let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                        catalog, projection: .full(f.decoded(catalog)), preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .snapshotMetadata
                    ).receipt)
                    let workspace = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                    let tab = try XCTUnwrap(workspace.composeTabs.first)
                    let title = "Local descendant of the covering reconciliation"
                    manager.updateComposeTabPresentation(workspaceID: workspace.id, tabIDs: [tab.id]) { _, value in
                        value.name = title
                    }
                    manager.markWorkspaceDirty(workspaceID: workspace.id)
                    let adoptions = catalog.workspaces.map {
                        manager.adoptedFullDocumentGeneration(workspaceID: $0.document.workspaceID, contentDigest: $0.document.contentDigest)
                    }
                    gate.release()
                    let accepted = try await f.awaitCatalogProjection(window)
                    XCTAssertEqual(preparations, coveringPreparation, "handoff must not trigger a third decode")
                    XCTAssertEqual(receipt.kind, .full)
                    XCTAssertEqual(accepted.catalogReceipt?.kind, .metadata)
                    XCTAssertEqual(catalog.workspaces.map {
                        manager.adoptedFullDocumentGeneration(workspaceID: $0.document.workspaceID, contentDigest: $0.document.contentDigest)
                    }, adoptions, "the bridge must not replace already-qualified document lineages")
                    XCTAssertEqual(manager.workspace(withID: workspace.id)?.composeTabs.first?.name, title)
                    XCTAssertNil(manager.workspaceChooserPresentation.failure)
                }
            }
        }

        func testFinalPreparationHandoffPreservesNewerCatalogFailure() async throws {
            try await Fixture.run { f in
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let gate = f.makeGate()
                let entered = Signal("final preparation ready before covering reconciliation")
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { _ in
                    preparations += 1
                    if preparations == 1 {
                        // Force authority-attempt supersession, not the redundant local-edit
                        // decode retry removed by canonical preparation reuse.
                        manager.markWorkspaceDirty(workspaceID: Fixture.aardvarkID)
                        let catalog = await f.runtime.workspaceStore.snapshot()
                        XCTAssertTrue(manager.reportDomainCatalogFailure(
                            .modelProjection("competing attempt before final preparation"), snapshot: catalog,
                            attempt: manager.beginDomainCatalogAttempt()
                        ))
                        return
                    }
                    entered.fire()
                    await gate.wait()
                }
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.wait(entered)
                let catalog = await f.runtime.workspaceStore.snapshot()
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    catalog, projection: .full(f.decoded(catalog)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                XCTAssertTrue(manager.reportDomainCatalogFailure(
                    .modelProjection("newer independent failure"), snapshot: catalog,
                    attempt: manager.beginDomainCatalogAttempt()
                ))
                let failure = manager.workspaceChooserPresentation.failure
                let issue = manager.domainWorkspaceAuthorityIssue
                gate.release()
                let accepted = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(accepted.catalogReceipt?.kind, .metadata)
                XCTAssertEqual(preparations, 2)
                XCTAssertNotNil(failure)
                XCTAssertEqual(manager.workspaceChooserPresentation.failure, failure)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue, issue)
            }
        }

        func testFinalPreparationHandoffCannotRefreshItsHealthObservationWitness() async throws {
            try await Fixture.run { f in
                let (window, manager, _, events) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let gate = f.makeGate()
                let entered = Signal("final preparation held before covering catalog and health observation")
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { _ in
                    preparations += 1
                    if preparations == 1 {
                        let catalog = await f.runtime.workspaceStore.snapshot()
                        XCTAssertTrue(manager.reportDomainCatalogFailure(
                            .modelProjection("competing attempt before final preparation"), snapshot: catalog,
                            attempt: manager.beginDomainCatalogAttempt()
                        ))
                        return
                    }
                    if preparations == 2 {
                        entered.fire()
                        await gate.wait()
                    }
                }
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.wait(entered)
                let catalog = await f.runtime.workspaceStore.snapshot()
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    catalog, projection: .full(f.decoded(catalog)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                let original = try XCTUnwrap(catalog.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                try Data("malformed externally edited workspace".utf8).write(to: original.document.fileURL, options: .atomic)
                _ = await f.runtime.workspaceStore.reloadExternalChanges()
                let latest = await f.runtime.workspaceStore.snapshot()
                let degraded = try XCTUnwrap(latest.workspaces.first { $0.document.workspaceID == original.document.workspaceID })
                XCTAssertEqual(degraded.health, .degradedReadOnly(reason: "external_workspace_decode_failed"))
                XCTAssertEqual(degraded.revisions, original.revisions)
                XCTAssertEqual(latest.catalogRevision, catalog.catalogRevision)
                manager.applyDomainAuthorityBaseline(
                    workspaceID: degraded.document.workspaceID, revisions: degraded.revisions,
                    digest: degraded.document.contentDigest, health: degraded.health,
                    catalogRevision: latest.catalogRevision
                )
                var acceptedHealth: [DomainAuthorityHealth?] = []
                let observation = bridge.projectionObservationPublisherForTesting.sink { event in
                    guard case .applied = event else { return }
                    acceptedHealth.append(manager.catalogPreparationWitness.health[original.document.workspaceID])
                }
                defer { observation.cancel() }
                gate.release()
                let accepted = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(accepted.publicationSequence, latest.publicationSequence)
                XCTAssertEqual(events.catalogCheckpoints.map(\.publicationSequence), [latest.publicationSequence], "the covered handoff cannot certify the older writable health")
                XCTAssertEqual(acceptedHealth, [degraded.health])
                XCTAssertEqual(preparations, 3, "two preparations use the original budget; the real degraded publication triggers the next projection")
            }
        }

        func testFinalPreparationHandoffRejectsRevokedFullDocumentBaseline() async throws {
            try await Fixture.run { f in
                let (window, manager, _, events) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let gate = f.makeGate()
                let entered = Signal("final preparation ready before covering reconciliation")
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { _ in
                    preparations += 1
                    if preparations == 1 {
                        // Force authority-attempt supersession, not the redundant local-edit
                        // decode retry removed by canonical preparation reuse.
                        manager.markWorkspaceDirty(workspaceID: Fixture.aardvarkID)
                        let catalog = await f.runtime.workspaceStore.snapshot()
                        XCTAssertTrue(manager.reportDomainCatalogFailure(
                            .modelProjection("competing attempt before final preparation"), snapshot: catalog,
                            attempt: manager.beginDomainCatalogAttempt()
                        ))
                        return
                    }
                    entered.fire()
                    await gate.wait()
                }
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.wait(entered)
                let catalog = await f.runtime.workspaceStore.snapshot()
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    catalog, projection: .full(f.decoded(catalog)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                let models = manager.workspaces
                let repair = Task { @MainActor in
                    await manager.reconcileDuplicateCleanupAuthorityAfterFailedSaveForTesting()
                }
                repair.cancel()
                let reconciled = await repair.value
                XCTAssertFalse(reconciled)
                XCTAssertTrue(manager.requiresFullCatalogReconciliation)
                let resolved = events.resolution(through: catalog.publicationSequence)
                gate.release()
                try await f.wait(resolved)
                XCTAssertEqual(preparations, 2, "a revoked baseline must not authorize a third decode")
                XCTAssertTrue(events.catalogCheckpoints.isEmpty)
                XCTAssertNil(bridge.projectionObservationStateForTesting.checkpoint)
                XCTAssertEqual(manager.workspaces, models)
                XCTAssertTrue(manager.requiresFullCatalogReconciliation)
            }
        }

        func testPointAdoptedDescendantSurvivesFirstBridgeCatalogPreparation() async throws {
            try await Fixture.run { f in
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                let catalog = await f.runtime.workspaceStore.snapshot()
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    catalog, projection: .full(f.decoded(catalog)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                let workspace = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                let tab = try XCTUnwrap(workspace.composeTabs.first)
                let title = "Point-adopted descendant before first bridge projection"
                manager.updateComposeTabPresentation(workspaceID: workspace.id, tabIDs: [tab.id]) { _, value in
                    value.name = title
                }
                manager.markWorkspaceDirty(workspaceID: workspace.id)
                let adoptions = catalog.workspaces.map {
                    manager.adoptedFullDocumentGeneration(workspaceID: $0.document.workspaceID, contentDigest: $0.document.contentDigest)
                }
                window.restartDomainWorkspaceProjectionForTesting()
                let accepted = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(accepted.catalogReceipt?.kind, .full)
                XCTAssertEqual(manager.workspace(withID: workspace.id)?.composeTabs.first?.name, title)
                XCTAssertEqual(catalog.workspaces.map {
                    manager.adoptedFullDocumentGeneration(workspaceID: $0.document.workspaceID, contentDigest: $0.document.contentDigest)
                }, adoptions)
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
            }
        }

        func testCancelledRepairFenceDuringPreparationForcesUnchangedRecordDecode() async throws {
            try await Fixture.run { f in
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCatalogProjection(window)
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let gate = f.makeGate()
                let entered = Signal("partial decode plan ready before independent repair fence")
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { _ in
                    preparations += 1
                    manager.markWorkspaceDirty(workspaceID: Fixture.defaultID)
                    if preparations == 1 {
                        entered.fire()
                        await gate.wait()
                    }
                }
                let added = try await f.commitWorkspace(named: "Repair fence race", window: window, awaitProjection: false)
                try await f.wait(entered)
                var fencedDecodes = 0
                manager.setCatalogRecordDecodeFailureForTesting { id in
                    guard id == Fixture.aardvarkID else { return nil }
                    fencedDecodes += 1
                    return NSError(domain: "PreparationFenceRegression", code: 1)
                }
                // This real repair raises its independent fence before observing cancellation.
                // It accepts no catalog and changes no model, dirty counter or publication floor.
                let repair = Task { @MainActor in
                    await manager.reconcileDuplicateCleanupAuthorityAfterFailedSaveForTesting()
                }
                repair.cancel()
                let reconciled = await repair.value
                XCTAssertFalse(reconciled)
                XCTAssertTrue(manager.requiresFullCatalogReconciliation)
                let readsBeforeRelease = fencedDecodes
                gate.release()
                try await f.awaitCatalogProjection(window)
                XCTAssertGreaterThan(fencedDecodes, readsBeforeRelease, "the pre-fence reuse plan must not certify an unchanged cached member")
                XCTAssertGreaterThan(preparations, 1)
                XCTAssertNotNil(manager.workspaceChooserPresentation.failure)
                XCTAssertNotNil(manager.workspace(withID: added.id))
            }
        }

        func testPointAuthorityOutcomeInvalidatesPreparationWithoutPublishingModels() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                await manager.awaitInitialized()
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12060)
                let initial = await client.snapshot()
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    initial, projection: .full(f.decoded(initial)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                let record = try XCTUnwrap(initial.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                var changed = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                changed.currentPromptText = "A peer's canonical working edit"
                let outcome = try await client.replaceWorkingFailClosed(
                    changed, fileURL: record.document.fileURL,
                    expectedWorkspaceRevision: record.revisions.workingRevision
                )
                XCTAssertEqual(outcome.disposition, .applied)
                let latest = await client.snapshot()
                let canonical = try XCTUnwrap(latest.workspaces.first { $0.document.workspaceID == changed.id })
                let witness = manager.catalogPreparationWitness
                let models = manager.workspaces
                let reconciliation = manager.domainCatalogReconciliationGeneration
                manager.applyDomainAuthorityBaseline(
                    workspaceID: changed.id, revisions: canonical.revisions,
                    digest: canonical.document.contentDigest, health: canonical.health,
                    catalogRevision: latest.catalogRevision
                )
                XCTAssertEqual(manager.workspaces, models, "a point outcome has not adopted the peer's full document")
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, reconciliation)
                XCTAssertEqual(manager.catalogPreparationWitness.publicationSerial, witness.publicationSerial)
                XCTAssertNil(manager.qualifiedDomainWorkspaceDescendant(canonical), "point revision knowledge must never certify an unadopted document")
                XCTAssertNotEqual(manager.catalogPreparationWitness, witness, "revision/digest knowledge invalidates suspended cache reuse independently")
            }
        }

        func testLargePreparedDocumentPreservesBytesCASAndDurableSelectedTab() async throws {
            try await Fixture.run { f in
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12061)
                let initial = await client.snapshot()
                let record = try XCTUnwrap(initial.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                var workspace = try XCTUnwrap(f.decoded(initial).first { $0.id == Fixture.aardvarkID })
                let date = Date(timeIntervalSince1970: 1_234_567_890)
                workspace.composeTabs = (0 ..< 1603).map { index in
                    ComposeTabState(name: "Session \(index)", lastModified: date, promptText: String(repeating: "immutable preparation ", count: 48))
                }
                workspace.activeComposeTabID = workspace.composeTabs[1100].id
                let document = try await WorkspaceFileDecodeCache.shared.documentPreparation.document(for: workspace, fileURL: record.document.fileURL)
                let reference = try DomainWorkspaceAuthorityClient.document(for: workspace, fileURL: record.document.fileURL)
                XCTAssertEqual(document.documentBytes, reference.documentBytes)
                XCTAssertEqual(document.contentDigest, reference.contentDigest)
                let saved = try await client.saveFailClosed(
                    document, expectedWorkspaceRevision: record.revisions.workingRevision,
                    expectedContentDigest: record.document.contentDigest
                )
                XCTAssertEqual(saved.working?.disposition, .applied)
                XCTAssertEqual(saved.saved?.disposition, .applied)
                let durable = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: Data(contentsOf: record.document.fileURL), fileURL: record.document.fileURL
                )
                XCTAssertEqual(durable.composeTabs, workspace.composeTabs)
                XCTAssertEqual(durable.activeComposeTabID, workspace.activeComposeTabID)
                let stale = try await client.replaceWorkingFailClosed(
                    reference, expectedWorkspaceRevision: record.revisions.workingRevision
                )
                XCTAssertEqual(stale.disposition, .conflict, "prepared bytes must not bypass the original CAS baseline")
                XCTAssertEqual(try Data(contentsOf: record.document.fileURL), document.documentBytes)
            }
        }

        func testCatalogPreparationRunsOffMainAndKeepsInitialAuthorityMembership() async throws {
            try await Fixture.run { f in
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { wasOnMainThread in
                    XCTAssertFalse(wasOnMainThread, "the real catalog decoder must not run on main")
                    preparations += 1
                }
                window.restartDomainWorkspaceProjectionForTesting()
                let accepted = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(accepted.catalogReceipt?.kind, .full)
                XCTAssertGreaterThan(preparations, 0)
                XCTAssertTrue(Fixture.standardIDs.isSubset(of: Set(manager.workspaces.map(\.id))))
            }
        }

        func testLocalEditDuringCatalogPreparationIsNotRolledBackByPreparedOverlay() async throws {
            try await Fixture.run { f in
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCatalogProjection(window)
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let original = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                let tab = try XCTUnwrap(original.composeTabs.first)
                let gate = f.makeGate()
                let entered = Signal("real decode completed before main-actor application")
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { wasOnMainThread in
                    XCTAssertFalse(wasOnMainThread)
                    preparations += 1
                    if preparations == 1 {
                        entered.fire()
                        await gate.wait()
                    }
                }
                let added = try await f.commitWorkspace(named: "Preparation race", window: window, awaitProjection: false)
                try await f.wait(entered)
                let title = "Local edit while CPU preparation was suspended"
                XCTAssertEqual(manager.updateComposeTabPresentation(workspaceID: original.id, tabIDs: [tab.id]) { _, value in
                    value.name = title
                }, [tab.id])
                manager.markWorkspaceDirty(workspaceID: original.id)
                gate.release()
                try await f.awaitCatalogProjection(window)
                XCTAssertEqual(preparations, 1, "a current local descendant needs no authority refetch or repeated canonical decode")
                XCTAssertEqual(manager.workspace(withID: original.id)?.composeTabs.first?.name, title)
                XCTAssertNotNil(manager.workspace(withID: added.id))
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
            }
        }

        func testStoppedCatalogPreparationCannotPublishOrCreditItsOldRun() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let gate = f.makeGate()
                let entered = Signal("initial projection prepared but not applied")
                bridge.catalogPreparationDidFinishForTesting = { wasOnMainThread in
                    XCTAssertFalse(wasOnMainThread)
                    entered.fire()
                    await gate.wait()
                }
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.wait(entered)
                let emissions = chooser.emitted.count
                bridge.stop()
                gate.release()
                await bridge.stopAndJoinForTesting()
                XCTAssertEqual(chooser.emitted.count, emissions)
                XCTAssertEqual(manager.workspaceChooserPresentation, .loading)
                XCTAssertTrue(events.catalogCheckpoints.isEmpty)
                XCTAssertNil(bridge.projectionObservationStateForTesting.checkpoint)
            }
        }

        // MARK: 1. Empty-window startup & bridge checkpoint lifecycle

        func testUntouchedWindowStartsEmptyWithoutDefaultSwitch() async throws {
            // Aardvark sorts before legacy Default in the runtime catalog: neither is auto-selected.
            try await Fixture.run { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                let projectionObserver = f.projectionObserver(for: window)
                let (route, recorder) = f.makeRecordedRoute(for: window)
                let routeStart = recorder.routes.count
                route.evaluateInitialRouteIfNeeded()
                XCTAssertEqual(route.rootRoute, .workspaceEntry)
                XCTAssertTrue(manager.isInitialized)
                XCTAssertNil(manager.activeWorkspaceID)
                XCTAssertNil(manager.activeWorkspaceSwitch)

                let zeroCheckpoint = await projectionObserver.waitForProjection(afterGeneration: 0, through: 0)
                XCTAssertNotNil(zeroCheckpoint, "Sequence zero must still require a real bridge application")
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                XCTAssertTrue(Fixture.standardIDs.isSubset(of: Set(manager.workspaces.map(\.id))))
                try await f.acknowledgeRouteConsumption(recorder)
                XCTAssertNil(manager.activeWorkspaceID)
                XCTAssertEqual(route.rootRoute, .workspaceEntry)
                f.assertNoUnsolicitedSelection(recorder, routeStart: routeStart, context: "after catalog projection")

                // Bridge checkpoint journeys: timeout, caller cancellation, stop, and restart.
                let applied = try XCTUnwrap(f.projectionState(for: window).checkpoint)
                XCTAssertEqual(applied.generation, f.projectionState(for: window).generation)
                let unsatisfiable = UInt64.max - 1
                let timedOut = await projectionObserver.waitForProjection(
                    afterGeneration: unsatisfiable, timeout: .milliseconds(50)
                )
                XCTAssertNil(timedOut, "A deadline resolves an unsatisfied wait with nil")
                XCTAssertEqual(projectionObserver.pendingWaiterCount, 0)
                let cancelledWait = f.startOwned {
                    await projectionObserver.waitForProjection(afterGeneration: unsatisfiable, timeout: .seconds(30))
                }
                try await f.awaitPendingProjectionWaiter(projectionObserver)
                cancelledWait.cancel()
                let cancelledResult = await cancelledWait.value
                XCTAssertNil(cancelledResult, "A registered waiter resolves nil on caller cancellation")
                let stoppedWait = f.startOwned {
                    await projectionObserver.waitForProjection(afterGeneration: unsatisfiable, timeout: .seconds(30))
                }
                try await f.awaitPendingProjectionWaiter(projectionObserver)
                let generation = f.projectionState(for: window).generation
                await window.joinDomainWorkspaceBridgeForTesting()
                let stoppedResult = await stoppedWait.value
                XCTAssertNil(stoppedResult, "Stop resolves a registered wait unsuccessfully")
                XCTAssertEqual(projectionObserver.pendingWaiterCount, 0)
                XCTAssertNil(f.projectionState(for: window).checkpoint, "Stop clears checkpoint validity")
                XCTAssertEqual(f.projectionState(for: window).generation, generation)
                window.restartDomainWorkspaceProjectionForTesting()
                let restartedCheckpoint = await projectionObserver.waitForProjection(
                    afterGeneration: generation, timeout: .seconds(15)
                )
                let restarted = try XCTUnwrap(restartedCheckpoint)
                XCTAssertNotEqual(restarted.runID, applied.runID, "A restarted incarnation is not credited to the old run")
                XCTAssertGreaterThan(restarted.generation, generation, "Generation stays monotonic across stop/start")
                XCTAssertNil(manager.activeWorkspaceID)
            }
        }

        // MARK: 2. Explicit intent retires pending restore

        func testExplicitOpenRetiresQueuedRestoreWhileCatalogIsHeld() async throws {
            // Explicit intent retires a queued, not-yet-dispatched restore (successful and rejected).
            for rejectsExplicitTarget in [false, true] {
                try await Fixture.run { f in
                    let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                    let snapshot = await f.runtime.workspaceStore.snapshot()
                    let models = try f.decoded(snapshot)
                    manager.workspaces = models
                    let recorder = f.makeRecorder(manager: manager)
                    let entry = f.restoreEntry(for: Fixture.requestedID, window: window)
                    var completions = 0
                    window.applyWindowRestoreEntry(entry) { completions += 1 }
                    XCTAssertEqual(completions, 0)
                    if rejectsExplicitTarget {
                        manager.setActiveConsolidatedRestoreProtectionForTesting(Fixture.aardvarkID, isProtected: true)
                    }
                    let explicitTarget = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                    let result = await manager.requestWorkspaceSwitch(to: explicitTarget)
                    XCTAssertEqual(completions, 1, "Pending restore completes once without dispatch")
                    XCTAssertFalse(window.hasPendingRestoreEntryForTesting)
                    manager.setActiveConsolidatedRestoreProtectionForTesting(Fixture.aardvarkID, isProtected: false)
                    window.restartDomainWorkspaceProjectionForTesting()
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                    try await f.acknowledgeWindowObservers(window)
                    XCTAssertEqual(completions, 1)
                    XCTAssertFalse(recorder.emittedIDs.contains(Fixture.requestedID), "Restore never dispatched")
                    if rejectsExplicitTarget {
                        guard case .blocked = result else { return XCTFail("Expected blocked, got \(result)") }
                        XCTAssertNil(manager.activeWorkspaceID)
                        XCTAssertEqual(window.protectedRestoreEntryForTesting?.workspaceID, Fixture.requestedID)
                        XCTAssertEqual(
                            window.sessionCaptureCandidate().entry?.workspaceID,
                            Fixture.requestedID
                        )
                    } else {
                        XCTAssertTrue(result.didSwitch, "\(result)")
                        XCTAssertEqual(manager.activeWorkspaceID, Fixture.aardvarkID)
                        XCTAssertNil(window.protectedRestoreEntryForTesting)
                    }
                }
            }
        }

        func testWindowCloseJoinsPublishedGitDataRootsBeforeTheirUIHandoff() async throws {
            // Include a cancelled predecessor: a later switch must not erase its cleanup owner.
            for loadCount in [1, 2] {
                try await Fixture.run { f in
                    let window = f.makeWindow()
                    let manager = window.workspaceManager
                    let files = window.workspaceFilesViewModel
                    await manager.awaitInitialized()
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                    let targets = try [Fixture.requestedID, Fixture.aardvarkID].prefix(loadCount).map {
                        try XCTUnwrap(manager.workspace(withID: $0))
                    }
                    let paths = targets.map { manager.gitDataDirectory(for: $0).path }
                    let entered = paths.map { Signal("store published git-data root before UI handoff: \($0)") }
                    let gate = f.makeGate()
                    var stores: [UUID: WorkspaceFileContextStore] = [:]
                    manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { workspaceID in
                        guard let index = targets.firstIndex(where: { $0.id == workspaceID }) else { return }
                        let store = files.workspaceFileContextStore
                        stores[workspaceID] = store
                        let expectedPath = paths[index]
                        let signal = entered[index]
                        await store.setRootLoadWillReturnHandlerForTesting { path, _ in
                            guard path == expectedPath else { return }
                            await Task { @MainActor in
                                await gate.wait { signal.fire() }
                            }.value
                        }
                    }
                    defer { manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting(nil) }
                    for (index, target) in targets.enumerated() {
                        let result = await manager.requestWorkspaceSwitch(to: target)
                        XCTAssertTrue(result.didSwitch, "\(result)")
                        try await f.wait(entered[index])
                        let store = try XCTUnwrap(stores[target.id])
                        let published = await store.roots()
                        XCTAssertEqual(published.map(\.standardizedFullPath), [paths[index]])
                    }
                    XCTAssertTrue(files.rootFolders.isEmpty, "the published roots have not reached their UI owner")

                    let joining = Signal("window teardown joins every post-switch load")
                    let finished = Signal("window teardown completed")
                    var joinedCount: Int?
                    manager.postSwitchGitDataLoadShutdownWillJoinForTesting = { count in
                        joinedCount = count
                        joining.fire()
                    }
                    defer { manager.postSwitchGitDataLoadShutdownWillJoinForTesting = nil }
                    let close = f.startOwned {
                        await window.tearDown()
                        f.markTornDown(window)
                        finished.fire()
                    }
                    try await f.wait(joining)
                    XCTAssertEqual(joinedCount, loadCount, "cancelled predecessors retain their task owner")
                    XCTAssertEqual(finished.count, 0, "teardown cannot finish ahead of owned root cleanup")
                    gate.release()
                    await close.value
                    for store in stores.values {
                        await store.setRootLoadWillReturnHandlerForTesting(nil)
                        let remaining = await store.roots()
                        XCTAssertTrue(remaining.isEmpty, "cancelled loads must unload their exact published roots")
                    }
                    XCTAssertTrue(files.rootFolders.isEmpty, "closing must not publish a late UI root")
                    await manager.ensureGitDataRootLoadedForActiveWorkspace(reason: "closed-window regression")
                    for store in stores.values {
                        let afterLateRequest = await store.roots()
                        XCTAssertTrue(afterLateRequest.isEmpty, "a closed window cannot admit a new git-data load")
                    }
                }
            }
        }

        // MARK: 3. Never-established projection policy

        func testNeverEstablishedProjectionNeverAutoSelectsWorkspace() async throws {
            try await Fixture.run(seeds: []) { f in
                let aardvark = Fixture.model(id: Fixture.aardvarkID, name: "Aardvark")
                let requested = Fixture.model(id: Fixture.requestedID, name: "Z requested")
                let system = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)

                let manager = f.makeManager()
                f.project(manager, [aardvark, system, requested], preferred: aardvark.id)
                XCTAssertNil(manager.activeWorkspaceID, "Never-established projection stays empty")
                XCTAssertFalse(manager.hasEstablishedWorkspaceSelectionForTesting)
                XCTAssertEqual(Set(manager.workspaces.map(\.id)), Set([aardvark.id, system.id, requested.id]))

                f.projectMetadata(manager, [aardvark, system, requested])
                XCTAssertNil(manager.activeWorkspaceID, "Metadata projection never invents a first selection")
                XCTAssertFalse(manager.hasEstablishedWorkspaceSelectionForTesting)

                let closing = f.makeManager()
                closing.prepareForWindowClose()
                f.project(closing, [aardvark, system])
                XCTAssertNil(closing.activeWorkspaceID)
            }
        }

        // MARK: 4. Established-selection loss returns to empty window

        func testProjectionClearsEstablishedSelectionLossToEmptyWindow() async throws {
            try await Fixture.run(seeds: []) { f in
                let aardvark = Fixture.model(id: Fixture.aardvarkID, name: "Aardvark")
                let requested = Fixture.model(id: Fixture.requestedID, name: "Z requested")
                let system = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)
                var consolidatedRequested = requested
                consolidatedRequested.consolidatedIntoWorkspaceID = Fixture.aardvarkID

                @MainActor
                func establishedManager(coordinator: WorkspaceActivityCoordinator? = nil) -> WorkspaceManagerViewModel {
                    let manager = f.makeManager(coordinator: coordinator)
                    f.project(manager, [requested, aardvark])
                    XCTAssertNil(manager.activeWorkspaceID)
                    XCTAssertFalse(manager.hasEstablishedWorkspaceSelectionForTesting)
                    manager.activeWorkspace = manager.workspace(withID: requested.id)
                    XCTAssertTrue(manager.hasEstablishedWorkspaceSelectionForTesting)
                    XCTAssertEqual(manager.activeWorkspaceID, requested.id)
                    return manager
                }

                var manager = establishedManager()
                f.project(manager, [aardvark, system])
                XCTAssertNil(manager.activeWorkspaceID, "omitted established ID clears to empty window")

                manager = establishedManager()
                manager.activeWorkspace = nil
                XCTAssertTrue(manager.hasEstablishedWorkspaceSelectionForTesting, "nil never erases history")
                f.project(manager, [aardvark, system])
                XCTAssertNil(manager.activeWorkspaceID, "explicitly cleared selection stays empty")

                manager = establishedManager()
                f.project(manager, [consolidatedRequested, aardvark, system])
                XCTAssertNil(manager.activeWorkspaceID, "consolidated active record clears to empty window")

                manager = establishedManager()
                manager.setActiveConsolidatedRestoreProtectionForTesting(requested.id, isProtected: true)
                f.project(manager, [requested, aardvark, system])
                XCTAssertNil(manager.activeWorkspaceID, "pending-restore active record clears to empty window")
                manager.setActiveConsolidatedRestoreProtectionForTesting(requested.id, isProtected: false)

                manager = establishedManager()
                f.project(manager, [aardvark, requested], dirty: [requested.id], preferred: requested.id)
                XCTAssertEqual(manager.activeWorkspaceID, requested.id, "dirty current preserved")

                manager = establishedManager()
                f.project(manager, [aardvark, requested], dirty: [aardvark.id], preferred: aardvark.id)
                XCTAssertEqual(manager.activeWorkspaceID, requested.id, "dirty non-current preferred rejected")

                manager = establishedManager()
                f.project(manager, [aardvark, requested], preferred: aardvark.id)
                XCTAssertEqual(manager.activeWorkspaceID, aardvark.id, "clean preferred adopted")

                manager = establishedManager()
                f.project(manager, [aardvark, system], preferred: system.id)
                XCTAssertNil(manager.activeWorkspaceID, "legacy System workspace is never adopted")
            }
        }

        // MARK: 6. Queued restore after startup

        func testWorkspaceColorsRestoreAcrossThirtyFiveWindows() async throws {
            let colors = WorkspaceColor.allCases.map { Optional($0.rawValue) } + [nil, "future-color"]
            let coloredSeeds = colors.enumerated().map { index, color in
                let suffix = String(format: "%012d", index + 100)
                let id = UUID(uuidString: "C0100000-0000-0000-0000-" + suffix)!
                var model = Fixture.model(id: id, name: "Color fixture \(index)")
                model.color = color
                return model
            }
            let seeds = Fixture.standardSeeds.filter(\.isSystemWorkspace) + coloredSeeds
            let targets = coloredSeeds + coloredSeeds + [coloredSeeds[0], coloredSeeds[6], coloredSeeds[13]]
            XCTAssertEqual(targets.count, 35)
            try await Fixture.run(seeds: seeds) { f in
                let restores = targets.map { target in
                    let window = f.makeWindow()
                    let completion = Signal("workspace color restore for window \(window.windowID)")
                    window.applyWindowRestoreEntry(f.restoreEntry(for: target.id, window: window)) {
                        completion.fire()
                    }
                    return (window, completion, target)
                }
                for (window, completion, target) in restores {
                    try await f.wait(completion)
                    try await f.acknowledgeWindowObservers(window)
                    let resolved = Signal("coherent workspace color for window \(window.windowID)")
                    if window.workspaceAccent.state.workspaceID != target.id {
                        window.setWindowTitleResolutionDidCompleteHandlerForTesting {
                            if window.workspaceAccent.state.workspaceID == target.id { resolved.fire() }
                        }
                        defer { window.setWindowTitleResolutionDidCompleteHandlerForTesting(nil) }
                        try await f.wait(resolved)
                    }
                    XCTAssertEqual(window.workspaceManager.activeWorkspaceID, target.id)
                    XCTAssertEqual(window.workspaceManager.activeWorkspace?.color, target.color)
                    XCTAssertEqual(window.workspaceAccent.state, .init(workspaceID: target.id, color: target.workspaceColor))
                    XCTAssertTrue(window.displayedWindowTitle.contains(target.name))
                }
                let (writer, _, edited) = try XCTUnwrap(restores.first)
                let saved = Signal("workspace color saved")
                let changes = NotificationCenter.default.publisher(for: .workspaceListDidChange)
                    .filter { $0.userInfo?["managerID"] is UUID }
                    .first().sink { _ in saved.fire() }
                defer { changes.cancel() }
                writer.workspaceManager.setWorkspaceColor(edited, color: .blue)
                try await f.wait(saved)
                for (window, _, target) in restores {
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                    let expected = target.id == edited.id ? WorkspaceColor.blue : target.workspaceColor
                    let resolved = Signal("workspace color after peer save for window \(window.windowID)")
                    if window.workspaceAccent.state.color != expected {
                        window.setWindowTitleResolutionDidCompleteHandlerForTesting {
                            if window.workspaceAccent.state.color == expected { resolved.fire() }
                        }
                        defer { window.setWindowTitleResolutionDidCompleteHandlerForTesting(nil) }
                        try await f.wait(resolved)
                    }
                    XCTAssertEqual(window.workspaceAccent.state, .init(workspaceID: target.id, color: expected))
                }
                for target in coloredSeeds {
                    let document = try Data(contentsOf: f.workspaceURL(for: target))
                    let persisted = try JSONDecoder().decode(WorkspaceModel.self, from: document)
                    XCTAssertEqual(persisted.color, target.id == edited.id ? "blue" : target.color)
                }
            }
        }

        func testQueuedRestoreWaitsForAcceptedCatalogAfterInitializationWithRecoveryTwinInStaleIndex() async throws {
            var recovery = Fixture.model(id: Fixture.namesakeID, name: "Z requested")
            recovery.consolidatedIntoWorkspaceID = Fixture.requestedID
            let seeds = Fixture.standardSeeds + [recovery]
            try await Fixture.run(seeds: seeds) { f in
                let system = try XCTUnwrap(seeds.first { $0.isSystemWorkspace })
                try f.writeLegacyIndex([system, recovery])
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await window.joinDomainWorkspaceBridgeForTesting()
                XCTAssertNil(manager.workspace(withID: Fixture.requestedID))
                XCTAssertNil(manager.workspace(withID: recovery.id), "authority-backed init skips stale legacy index")

                let entry = f.restoreEntry(for: Fixture.requestedID, window: window)
                let restored = Signal("catalog-gated restore completion")
                window.applyWindowRestoreEntry(entry) { restored.fire() }
                await manager.awaitInitialized()
                try await f.acknowledgeWindowObservers(window)
                XCTAssertTrue(manager.isInitialized)
                XCTAssertFalse(manager.hasAcceptedDomainCatalogForRestoration)
                XCTAssertTrue(window.hasPendingRestoreEntryForTesting)
                XCTAssertEqual(restored.count, 0)
                XCTAssertEqual(window.sessionCaptureCandidate().entry?.workspaceID, Fixture.requestedID)

                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCatalogProjection(window)
                try await f.wait(restored)
                try await f.acknowledgeWindowObservers(window)
                XCTAssertEqual(restored.count, 1)
                XCTAssertEqual(manager.activeWorkspaceID, Fixture.requestedID)
                XCTAssertFalse(window.hasPendingRestoreEntryForTesting)
                XCTAssertNil(window.protectedRestoreEntryForTesting)
                XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice)
                XCTAssertEqual(try f.legacyIDs(), [system.id, recovery.id])
            }
        }

        /// A registered window whose catalog fails before acceptance must not hold the run-wide
        /// restore persistence gate, while its saved identity stays protected and still restores
        /// if a catalog is later accepted. The gate mirrors `WindowStatesManager`'s completion.
        func testCatalogFailureReleasesRestorePersistenceGateButKeepsIdentityWaiting() async throws {
            try await Fixture.run { f in
                let failed = f.makeWindow()
                let failedManager = failed.workspaceManager
                let healthy = f.makeWindow()
                await failed.joinDomainWorkspaceBridgeForTesting()
                await failedManager.awaitInitialized()
                await healthy.workspaceManager.awaitInitialized()
                try await f.awaitCatalogProjection(healthy)
                XCTAssertFalse(failedManager.hasAcceptedDomainCatalogForRestoration)

                var gate = WindowSessionRestorePersistenceGate()
                gate.beginRestoreSessionLoad()
                gate.finishRestoreSessionLoad(pendingEntryCount: 2)
                let failedDone = Signal("failed catalog releases its restore obligation")
                let healthyDone = Signal("healthy restore completion")
                for (window, done) in [(failed, failedDone), (healthy, healthyDone)] {
                    let windowID = window.windowID
                    gate.consumePendingRestoreEntry()
                    gate.beginRestoringWindow(windowID)
                    let target = window === failed ? Fixture.requestedID : Fixture.aardvarkID
                    window.applyWindowRestoreEntry(f.restoreEntry(for: target, window: window)) {
                        gate.finishRestoringWindow(windowID)
                        done.fire()
                    }
                }
                try await f.wait(healthyDone)
                XCTAssertEqual(healthy.workspaceManager.activeWorkspaceID, Fixture.aardvarkID)
                XCTAssertFalse(gate.shouldPersistNow(reason: "unrelated session change"))
                XCTAssertEqual(failedDone.count, 0, "an unresolved catalog still waits")

                let catalog = await f.runtime.workspaceStore.snapshot()
                XCTAssertTrue(failedManager.reportDomainCatalogFailure(
                    .catalogChangedDuringRefresh, snapshot: catalog, attempt: failedManager.beginDomainCatalogAttempt()
                ))
                try await f.wait(failedDone)
                try await f.acknowledgeWindowObservers(failed)
                XCTAssertFalse(gate.isRestoreInProgress, "a failed catalog cannot hold session persistence for the run")
                XCTAssertEqual(gate.takeFlushableDeferredReason(), "unrelated session change")
                XCTAssertTrue(gate.shouldPersistNow(reason: "termination"))
                XCTAssertTrue(failed.hasPendingRestoreEntryForTesting, "failure releases the obligation, not the entry")
                XCTAssertEqual(failed.protectedRestoreEntryForTesting?.workspaceID, Fixture.requestedID)
                XCTAssertEqual(failed.sessionCaptureCandidate().entry?.workspaceID, Fixture.requestedID)
                XCTAssertNotEqual(failedManager.activeWorkspaceID, Fixture.requestedID)
                XCTAssertNil(failedManager.pendingWorkspaceSwitchBlockedNotice, "failure is not reported as absence")

                let switched = Signal("recovered catalog dispatches the waiting restore")
                let observation = failedManager.events.activeWorkspaceIDChanges.sink { id in
                    if id == Fixture.requestedID { switched.fire() }
                }
                failed.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCatalogProjection(failed)
                try await f.wait(switched)
                observation.cancel()
                try await f.acknowledgeWindowObservers(failed)
                XCTAssertFalse(failed.hasPendingRestoreEntryForTesting)
                XCTAssertNil(failed.protectedRestoreEntryForTesting)
                XCTAssertEqual(failedDone.count, 1, "the released completion is never invoked again")
                XCTAssertEqual(healthyDone.count, 1)
            }
        }

        /// A reconciliation fence raised after a dispatch is enqueued, but before its task runs, is
        /// temporary unreadiness rather than absence: the entry waits for the next acceptance.
        func testReconciliationFenceBetweenEnqueueAndDispatchKeepsRestorePending() async throws {
            try await Fixture.run { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await manager.awaitInitialized()
                try await f.awaitCatalogProjection(window)
                XCTAssertTrue(manager.hasAcceptedDomainCatalogForRestoration)
                let base = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(base)

                let restored = Signal("fenced restore completion")
                window.applyWindowRestoreEntry(f.restoreEntry(for: Fixture.requestedID, window: window)) {
                    restored.fire()
                }
                XCTAssertTrue(window.hasPendingRestoreEntryForTesting, "enqueueing a dispatch does not claim it")
                // No suspension between enqueue and the fence: the dispatch task has not run yet.
                manager.replaceWorkspacesFromUnacceptedImport(models)
                XCTAssertFalse(manager.hasAcceptedDomainCatalogForRestoration)
                try await f.acknowledgeWindowObservers(window)
                XCTAssertEqual(restored.count, 0)
                XCTAssertTrue(window.hasPendingRestoreEntryForTesting)
                XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice, "no premature unavailable notice")

                XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(
                    base, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).receipt)
                try await f.wait(restored)
                try await f.acknowledgeWindowObservers(window)
                XCTAssertEqual(restored.count, 1)
                XCTAssertEqual(manager.activeWorkspaceID, Fixture.requestedID)
                XCTAssertFalse(window.hasPendingRestoreEntryForTesting)
                XCTAssertNil(window.protectedRestoreEntryForTesting)
                XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice)
            }
        }

        func testQueuedRestoreRechecksPendingAcceptanceBeforeTaskStarts() async throws {
            for closes in [false, true] {
                try await Fixture.run { f in
                    let window = f.makeWindow()
                    let manager = window.workspaceManager
                    await window.joinDomainWorkspaceBridgeForTesting()
                    window.restartDomainWorkspaceProjectionForTesting()
                    try await f.awaitCatalogProjection(window)
                    await manager.awaitInitialized()
                    var completions = 0
                    window.applyWindowRestoreEntry(f.restoreEntry(for: Fixture.requestedID, window: window)) {
                        completions += 1
                    }
                    XCTAssertTrue(window.hasPendingRestoreEntryForTesting, "enqueue must not consume the acceptance")
                    let newest = Signal("newest acceptance or close")
                    if closes {
                        window.beginClose()
                        newest.fire()
                    } else {
                        window.applyWindowRestoreEntry(f.restoreEntry(for: Fixture.aardvarkID, window: window)) {
                            newest.fire()
                        }
                    }
                    XCTAssertEqual(completions, 1)
                    try await f.wait(newest)
                    try await f.acknowledgeWindowObservers(window)
                    XCTAssertEqual(completions, 1)
                    XCTAssertNotEqual(manager.activeWorkspaceID, Fixture.requestedID)
                    if !closes { XCTAssertEqual(manager.activeWorkspaceID, Fixture.aardvarkID) }
                }
            }
        }

        func testFailedWorkspaceAssignmentReleasesOversightDiscoveryForRestoredWindow() async throws {
            try await Fixture.run { f in
                let restored = f.makeWindow()
                let unassigned = f.makeWindow()
                let windows = WindowStatesManager.makeForTesting(windowSessionFileURL: f.base.appendingPathComponent("windows.json"))
                windows.allWindows = [restored, unassigned]
                defer { windows.allWindows = [] }

                let ready = Signal("workspace restored")
                restored.applyWindowRestoreEntry(f.restoreEntry(for: Fixture.requestedID, window: restored)) { ready.fire() }
                try await f.wait(ready)
                XCTAssertEqual(restored.workspaceManager.activeWorkspaceID, Fixture.requestedID)
                try await AsyncTestWait.waitUntil("restored workspace discovery completed") {
                    restored.agentModeViewModel.agentSessionLinkDiscoveryState.isComplete
                }

                let failed = Signal("missing workspace restore finished")
                unassigned.applyWindowRestoreEntry(f.restoreEntry(for: UUID(), window: unassigned)) { failed.fire() }
                XCTAssertTrue(windows.sessionLinkHost.agentSessionLinkDiscoveryStates().contains { !$0.isComplete })
                try await f.wait(failed)
                XCTAssertNil(unassigned.workspaceManager.activeWorkspaceID)
                XCTAssertEqual(unassigned.agentModeViewModel.agentSessionLinkDiscoveryState.epoch.generation, 0)

                let discovery = windows.sessionLinkHost.agentSessionLinkDiscoveryStates()
                XCTAssertEqual(discovery.map(\.epoch.windowID), [restored.windowID])
                XCTAssertTrue(discovery.allSatisfy(\.isComplete))
            }
        }

        func testMissingSavedWorkspaceIDNeverSubstitutesMatchingPathOrName() async throws {
            for matchesPath in [false, true] {
                for isRecovery in [false, true] {
                    var twin = Fixture.model(id: Fixture.namesakeID, name: "Saved project")
                    twin.consolidatedIntoWorkspaceID = isRecovery ? Fixture.requestedID : nil
                    let system = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)
                    try await Fixture.run(seeds: [system, twin], beforeRuntimeStart: { f in
                        let root = f.base.appendingPathComponent("repo", isDirectory: true)
                        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                        var rootedTwin = twin
                        rootedTwin.repoPaths = [root.path]
                        try f.writeDocument(rootedTwin)
                    }) { f in
                        let window = f.makeWindow()
                        let manager = window.workspaceManager
                        await manager.awaitInitialized()
                        try await f.awaitCatalogProjection(window)
                        XCTAssertNil(manager.workspace(withID: Fixture.requestedID))
                        XCTAssertNotNil(manager.workspace(withID: twin.id))

                        let entry = f.restoreEntry(
                            for: Fixture.requestedID, window: window,
                            workspaceName: matchesPath ? "Previous project name" : twin.name,
                            primaryRepoPath: matchesPath ? f.base.appendingPathComponent("repo").path : nil
                        )
                        let restored = Signal("missing identity restore completion")
                        window.applyWindowRestoreEntry(entry) { restored.fire() }
                        try await f.wait(restored)
                        try await f.acknowledgeWindowObservers(window)

                        XCTAssertEqual(restored.count, 1)
                        XCTAssertNil(manager.activeWorkspaceID)
                        XCTAssertFalse(window.hasPendingRestoreEntryForTesting)
                        XCTAssertEqual(window.protectedRestoreEntryForTesting?.workspaceID, entry.workspaceID)
                        let captured = try XCTUnwrap(window.sessionCaptureCandidate().entry)
                        XCTAssertEqual(captured.workspaceID, entry.workspaceID)
                        XCTAssertEqual(captured.workspaceName, entry.workspaceName)
                        XCTAssertEqual(captured.primaryRepoPath, entry.primaryRepoPath)
                        let issue = try XCTUnwrap(manager.domainWorkspaceAuthorityIssue)
                        XCTAssertEqual(issue.operation, "window_restore")
                        XCTAssertEqual(issue.workspaceID, entry.workspaceID)
                        XCTAssertFalse(try XCTUnwrap(issue.diagnostic).isEmpty)
                        let notice = try XCTUnwrap(manager.pendingWorkspaceSwitchBlockedNotice)
                        XCTAssertTrue(try notice.message.contains(XCTUnwrap(entry.workspaceName)))
                        XCTAssertTrue(notice.message.contains(Fixture.requestedID.uuidString))
                    }
                }
            }
        }

        func testUnavailableSavedWorkspaceIDReportsFailureAndPreservesRestoreEntry() async throws {
            try await Fixture.run(unavailableSeedIDs: [Fixture.requestedID]) { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await manager.awaitInitialized()
                try await f.awaitCatalogProjection(window)
                XCTAssertTrue(manager.hasAcceptedDomainCatalogForRestoration)
                XCTAssertFalse(manager.isWorkspaceAvailableForWindowRestoration(Fixture.requestedID))
                let entry = f.restoreEntry(for: Fixture.requestedID, window: window)
                let restored = Signal("unavailable identity restore completion")
                window.applyWindowRestoreEntry(entry) { restored.fire() }
                try await f.wait(restored)
                try await f.acknowledgeWindowObservers(window)

                XCTAssertEqual(restored.count, 1)
                XCTAssertNil(manager.activeWorkspaceID)
                XCTAssertEqual(window.protectedRestoreEntryForTesting?.workspaceID, Fixture.requestedID)
                XCTAssertEqual(window.sessionCaptureCandidate().entry?.workspaceID, Fixture.requestedID)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.operation, "window_restore")
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.workspaceID, Fixture.requestedID)
                let notice = try XCTUnwrap(manager.pendingWorkspaceSwitchBlockedNotice)
                XCTAssertTrue(notice.message.contains(Fixture.requestedID.uuidString))
            }
        }

        func testLegacySystemRestoreEntryIsSkippedCleanly() async throws {
            for exists in [false, true] {
                try await Fixture.run { f in
                    let window = f.makeWindow()
                    let manager = window.workspaceManager
                    await manager.awaitInitialized()
                    try await f.awaitCatalogProjection(window)
                    let systemID = exists ? Fixture.defaultID : UUID()
                    let entry = f.restoreEntry(
                        for: systemID, window: window, workspaceName: "Default", isSystemWorkspace: true
                    )
                    let restored = Signal("legacy system restore skipped")
                    window.applyWindowRestoreEntry(entry) { restored.fire() }
                    try await f.wait(restored)
                    try await f.acknowledgeWindowObservers(window)

                    XCTAssertEqual(restored.count, 1)
                    XCTAssertNil(manager.activeWorkspaceID)
                    XCTAssertNil(window.protectedRestoreEntryForTesting)
                    XCTAssertNil(window.sessionCaptureCandidate().entry)
                    XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice)
                }
            }
        }

        func testRestoreExcludesRecoveryCopiesAndAmbiguousLegacyMatches() async throws {
            enum Scenario: CaseIterable {
                case legacyUnique, legacyAmbiguous, legacyPathUnique, legacyPathAmbiguous, legacyRecoveryOnly, savedRecoveryID
            }
            for scenario in Scenario.allCases {
                let system = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)
                let live = Fixture.model(id: Fixture.requestedID, name: "Shared project")
                let matchesPath = scenario == .legacyPathUnique || scenario == .legacyPathAmbiguous
                let isAmbiguous = scenario == .legacyAmbiguous || scenario == .legacyPathAmbiguous
                var twin = Fixture.model(
                    id: Fixture.namesakeID,
                    name: scenario == .legacyPathAmbiguous ? "Other project at the same root" : live.name
                )
                twin.consolidatedIntoWorkspaceID = isAmbiguous ? nil : live.id
                let candidates = scenario == .legacyRecoveryOnly ? [twin] : [twin, live]
                try await Fixture.run(seeds: [system] + candidates, beforeRuntimeStart: { f in
                    guard matchesPath else { return }
                    let root = f.base.appendingPathComponent("repo", isDirectory: true)
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                    for var candidate in candidates {
                        candidate.repoPaths = [root.path]
                        try f.writeDocument(candidate)
                    }
                }) { f in
                    let window = f.makeWindow()
                    let manager = window.workspaceManager
                    await manager.awaitInitialized()
                    try await f.awaitCatalogProjection(window)
                    let entry = f.restoreEntry(
                        for: scenario == .savedRecoveryID ? twin.id : nil,
                        window: window, workspaceName: live.name,
                        primaryRepoPath: matchesPath ? f.base.appendingPathComponent("repo").path : nil
                    )
                    let restored = Signal("legacy or recovery identity restore completion")
                    window.applyWindowRestoreEntry(entry) { restored.fire() }
                    try await f.wait(restored)
                    try await f.acknowledgeWindowObservers(window)

                    XCTAssertEqual(restored.count, 1)
                    if scenario == .legacyUnique || scenario == .legacyPathUnique {
                        XCTAssertEqual(manager.activeWorkspaceID, live.id)
                        XCTAssertNil(window.protectedRestoreEntryForTesting)
                        XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice)
                    } else {
                        XCTAssertNil(manager.activeWorkspaceID)
                        let protected = try XCTUnwrap(window.protectedRestoreEntryForTesting)
                        XCTAssertEqual(protected.workspaceID, entry.workspaceID)
                        XCTAssertEqual(protected.workspaceName, entry.workspaceName)
                        XCTAssertEqual(window.sessionCaptureCandidate().entry?.workspaceName, entry.workspaceName)
                        XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.operation, "window_restore")
                        let notice = try XCTUnwrap(manager.pendingWorkspaceSwitchBlockedNotice)
                        XCTAssertTrue(notice.message.contains(live.name))
                    }
                }
            }
        }

        func testLegacyManagerRestorationDoesNotWaitForDomainCatalog() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager(withAuthority: false)
                await manager.awaitInitialized()
                XCTAssertTrue(manager.hasAcceptedDomainCatalogForRestoration)
                XCTAssertTrue(manager.isWorkspaceAvailableForWindowRestoration(Fixture.requestedID))
            }
        }

        func testQueuedRestoreRunsAfterInitialCatalogProjectionCompletes() async throws {
            try await Fixture.run { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await window.joinDomainWorkspaceBridgeForTesting()
                let (route, routeRecorder) = f.makeRecordedRoute(for: window)
                route.evaluateInitialRouteIfNeeded()

                let entry = f.restoreEntry(for: Fixture.requestedID, window: window)
                let restored = Signal("restore completion")
                window.applyWindowRestoreEntry(entry) { restored.fire() }
                XCTAssertEqual(window.protectedRestoreEntryForTesting?.workspaceID, Fixture.requestedID, "armed at acceptance")
                XCTAssertEqual(
                    window.sessionCaptureCandidate().entry?.workspaceID,
                    Fixture.requestedID,
                    "nil-active capture re-emits the protected entry"
                )
                XCTAssertEqual(restored.count, 0, "No restore before accepted catalog")
                XCTAssertTrue(window.hasPendingRestoreEntryForTesting)

                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCatalogProjection(window)
                try await f.wait(restored)
                try await f.acknowledgeRouteConsumption(routeRecorder)
                try await f.acknowledgeWindowObservers(window)
                XCTAssertEqual(restored.count, 1)
                XCTAssertEqual(manager.activeWorkspaceID, Fixture.requestedID)
                XCTAssertEqual(route.rootRoute, .main)
                XCTAssertNil(window.protectedRestoreEntryForTesting)
                // This composition fixture deliberately never registers a window manager.
                // Durable capture needs a qualified assignment; selection alone cannot invent it.
                XCTAssertNil(window.sessionCaptureCandidate().entry)
                window.setWorkspaceInstanceAssignment(.init(workspaceID: Fixture.requestedID, number: 1))
                XCTAssertEqual(
                    window.sessionCaptureCandidate().entry?.workspaceID,
                    Fixture.requestedID,
                    "successful selection captures its target"
                )

                _ = try await f.commitWorkspace(named: "Later user record", window: window)
                XCTAssertEqual(manager.activeWorkspaceID, Fixture.requestedID, "Projection preserves active selection")
            }
        }

        /// A selection published before a restore acceptance must not release that acceptance's
        /// protection, even when the window's observer delivers the selection afterwards.
        func testSelectionPublishedBeforeRestoreAcceptanceKeepsItsProtection() async throws {
            try await Fixture.run { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                try await f.awaitCatalogProjection(window)
                let base = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(base)
                // Hold restore dispatch behind an unaccepted import fence while models are present.
                manager.replaceWorkspacesFromUnacceptedImport(models)
                XCTAssertFalse(manager.hasAcceptedDomainCatalogForRestoration)

                // Publish a real selection and accept a restore in the same MainActor turn, so the
                // observer's RunLoop delivery lands after the acceptance. The setter publishes
                // synchronously; a requested switch suspends and could let the observer drain first.
                manager.activeWorkspace = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                // Unregistered fixture: install the otherwise manager-owned coherent assignment.
                window.setWorkspaceInstanceAssignment(.init(workspaceID: Fixture.aardvarkID, number: 1))
                let entry = f.restoreEntry(for: Fixture.requestedID, window: window)
                let restored = Signal("restore completion")
                window.applyWindowRestoreEntry(entry) { restored.fire() }
                XCTAssertTrue(window.hasPendingRestoreEntryForTesting)
                try await f.acknowledgeWindowObservers(window)

                XCTAssertEqual(
                    window.protectedRestoreEntryForTesting?.workspaceID,
                    Fixture.requestedID,
                    "A late-delivered pre-acceptance selection keeps the newer protection"
                )
                XCTAssertEqual(
                    window.sessionCaptureCandidate().entry?.workspaceID,
                    Fixture.aardvarkID,
                    "Protection never overrides a real live selection"
                )

                XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(
                    base, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).receipt)
                try await f.wait(restored)
                try await f.acknowledgeWindowObservers(window)
                XCTAssertEqual(restored.count, 1)
                XCTAssertEqual(manager.activeWorkspaceID, Fixture.requestedID)
                XCTAssertNil(window.protectedRestoreEntryForTesting, "Post-acceptance selection releases protection")
                XCTAssertNil(window.workspaceInstanceNumber(for: Fixture.requestedID))
                XCTAssertNil(window.sessionCaptureCandidate().entry, "a settled unregistered restore cannot retain outgoing identity")
                window.setWorkspaceInstanceAssignment(.init(workspaceID: Fixture.requestedID, number: 1))
                XCTAssertEqual(window.sessionCaptureCandidate().entry?.workspaceID, Fixture.requestedID)
            }
        }

        /// A displaced completion runs after the newer acceptance is installed, so reentrant
        /// acceptance or close sees it, and every acceptance completes exactly once.
        func testDisplacedRestoreCompletionReentrancy() async throws {
            for reentrantClose in [false, true] {
                try await Fixture.run { f in
                    let window = f.makeWindow()
                    await window.joinDomainWorkspaceBridgeForTesting()

                    var log: [String] = []
                    let reentrantID = UUID()
                    window.applyWindowRestoreEntry(f.restoreEntry(for: Fixture.requestedID, window: window)) {
                        log.append("A")
                        XCTAssertEqual(
                            window.protectedRestoreEntryForTesting?.workspaceID,
                            Fixture.aardvarkID,
                            "Newer acceptance is visible to the displaced completion"
                        )
                        if reentrantClose {
                            window.beginClose()
                        } else {
                            window.applyWindowRestoreEntry(f.restoreEntry(for: reentrantID, window: window)) {
                                log.append("B")
                            }
                        }
                    }
                    window.applyWindowRestoreEntry(f.restoreEntry(for: Fixture.aardvarkID, window: window)) {
                        log.append("C")
                    }

                    XCTAssertEqual(log, ["A", "C"], "Displaced C completes once, by reentrant displacement or close")
                    XCTAssertEqual(window.hasPendingRestoreEntryForTesting, !reentrantClose)
                    XCTAssertEqual(
                        window.protectedRestoreEntryForTesting?.workspaceID,
                        reentrantClose ? Fixture.aardvarkID : reentrantID,
                        "Retirement by close keeps protection; reentrant acceptance replaces it"
                    )

                    let teardown = f.startOwned { await window.tearDown() }
                    f.markTornDown(window)
                    await teardown.value
                    XCTAssertEqual(log, reentrantClose ? ["A", "C"] : ["A", "C", "B"], "Each acceptance completes exactly once")
                }
            }
        }

        // MARK: 7. Empty and user-only catalogs stay empty without creating synthetic Default

        func testEmptyAndUserOnlyCatalogsStayEmptyWithoutCreatingDefault() async throws {
            for seeds in [[], Fixture.userOnlySeeds] {
                try await Fixture.run(seeds: seeds) { f in
                    let window = f.makeWindow()
                    let manager = window.workspaceManager
                    let (route, recorder) = f.makeRecordedRoute(for: window)
                    let routeStart = recorder.routes.count
                    route.evaluateInitialRouteIfNeeded()
                    await manager.awaitInitialized()
                    try await f.awaitCatalogProjection(window)
                    try await f.acknowledgeRouteConsumption(recorder)

                    XCTAssertNil(manager.activeWorkspaceID)
                    XCTAssertEqual(route.rootRoute, .workspaceEntry)
                    f.assertNoUnsolicitedSelection(recorder, routeStart: routeStart, context: "empty or user-only startup")
                    let canonical = await f.runtime.workspaceStore.snapshot()
                    XCTAssertFalse(
                        canonical.workspaces.contains { $0.document.metadata.isSystemWorkspace },
                        "Startup must not create a synthetic Default workspace"
                    )
                    XCTAssertEqual(Set(canonical.workspaces.map(\.document.workspaceID)), Set(seeds.map(\.id)))
                }
            }
        }

        // MARK: 8. Non-System namesake is never automatically activated

        func testNamesakeDefaultWorkspaceIsNeverAutoActivatedAndRemainsSelectable() async throws {
            for seeds in [
                Fixture.namesakeSeeds,
                Fixture.namesakeSeeds + [Fixture.model(id: Fixture.defaultID, name: "System", isSystem: true)]
            ] {
                try await Fixture.run(seeds: seeds) { f in
                    let window = f.makeWindow()
                    let manager = window.workspaceManager
                    await manager.awaitInitialized()
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                    XCTAssertNil(manager.activeWorkspaceID, "Neither namesake nor legacy System auto-activates on startup")
                    XCTAssertNil(manager.domainWorkspaceAuthorityIssue, "A user namesake is not an authority failure")
                    XCTAssertEqual(manager.workspaces.count, seeds.count, "No synthetic System workspace is created")
                    let namesake = try XCTUnwrap(manager.workspace(withID: Fixture.namesakeID))
                    XCTAssertFalse(namesake.isSystemWorkspace, "Namesake is not reclassified")
                    XCTAssertEqual(namesake.name, "Default")
                    let canonical = await f.runtime.workspaceStore.snapshot()
                    XCTAssertEqual(
                        canonical.workspaces.first { $0.document.workspaceID == Fixture.namesakeID }?.document.metadata.isSystemWorkspace,
                        false
                    )
                    let result = await manager.requestWorkspaceSwitch(to: namesake)
                    XCTAssertTrue(result.didSwitch, "Explicit activation of the user namesake stays allowed: \(result)")
                }
            }
        }

        // MARK: 9. Close finishes pending restore without activation

        func testWindowCloseFinishesPendingRestoreWithoutActivation() async throws {
            try await Fixture.run { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await window.joinDomainWorkspaceBridgeForTesting()
                let recovery = f.countRecoveryBegins(manager)
                let recorder = f.makeRecorder(manager: manager)

                let entry = f.restoreEntry(for: Fixture.requestedID, window: window)
                let closeCompleted = Signal("pending restore completed by close")
                window.applyWindowRestoreEntry(entry) { closeCompleted.fire() }
                XCTAssertEqual(
                    window.sessionCaptureCandidate().entry?.workspaceID,
                    Fixture.requestedID,
                    "nil-active capture keeps the protected entry before close"
                )

                let teardown = f.startOwned { await window.tearDown() }
                f.markTornDown(window)
                try await f.wait(closeCompleted)
                await teardown.value
                await manager.awaitInitialized()

                XCTAssertEqual(closeCompleted.count, 1, "pending completion fires exactly once")
                XCTAssertFalse(recorder.emittedIDs.contains(Fixture.requestedID), "restore never dispatched")
                XCTAssertEqual(recovery.count, 0, "no recovery during close")
                XCTAssertFalse(manager.test_isPollTimerActive, "timers stay stopped")
                XCTAssertNil(manager.activeWorkspaceID, "no late initial selection")
                XCTAssertEqual(window.protectedRestoreEntryForTesting?.workspaceID, Fixture.requestedID)
                let candidate = window.sessionCaptureCandidate()
                XCTAssertEqual(candidate.entry?.workspaceID, Fixture.requestedID, "protected entry survives close")
                let snapshot = WindowSessionSnapshotBuilder.build(
                    version: 4,
                    candidates: [candidate],
                    excludedWindowIDs: [window.windowID]
                )
                XCTAssertTrue(snapshot.windows.isEmpty, "explicitly closed windows stay excluded")

                var lateCompletions = 0
                window.applyWindowRestoreEntry(entry) { lateCompletions += 1 }
                XCTAssertEqual(lateCompletions, 1, "restore ingress after close completes immediately")
                XCTAssertFalse(window.hasPendingRestoreEntryForTesting)
            }

            // Close while an explicit switch is suspended in recovery after cancellation.
            try await Fixture.run { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                try await f.awaitCatalogProjection(window)
                let hydration = f.holdHydrationSpawn(manager, of: Fixture.aardvarkID)
                let recoveryGate = f.makeGate()
                let recoveryEntered = Signal("switch recovery began")
                manager.setWorkspaceSwitchRecoveryWillBeginHandlerForTesting {
                    recoveryEntered.fire()
                    await recoveryGate.wait()
                }
                let recorder = f.makeRecorder(manager: manager)
                let aardvark = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                let switchTask = f.startOwned { await manager.requestWorkspaceSwitch(to: aardvark) }
                try await f.wait(hydration.entered)
                XCTAssertEqual(manager.activeWorkspaceID, Fixture.aardvarkID, "switch published before recovery")

                let entry = f.restoreEntry(for: Fixture.requestedID, window: window)
                let closeCompleted = Signal("pending restore completed by close during recovery")
                await window.joinDomainWorkspaceBridgeForTesting()
                manager.replaceWorkspacesFromUnacceptedImport(manager.workspaces)
                window.applyWindowRestoreEntry(entry) { closeCompleted.fire() }

                await manager.cancelCurrentWorkspaceSwitchAndReturnToEmpty()
                hydration.gate.release()
                try await f.wait(recoveryEntered)
                XCTAssertFalse(manager.hasCommittedRequestedWorkspaceSwitch, "Fallback recovery does not own the requested destination")

                let teardown = f.startOwned { await window.tearDown() }
                f.markTornDown(window)
                try await f.wait(closeCompleted)
                recoveryGate.release()
                _ = await switchTask.value
                await teardown.value
                await manager.awaitInitialized()

                XCTAssertEqual(closeCompleted.count, 1)
                XCTAssertFalse(recorder.emittedIDs.contains(Fixture.requestedID), "Restore never dispatched")
                XCTAssertNil(manager.activeWorkspaceSwitch)
                XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice, "No blocked notice on close")
                XCTAssertFalse(manager.test_isPollTimerActive)
            }
        }

        // MARK: - Fixture gate cancellation

        func testGateCancellationLeavesOtherWaitersHeldUntilRelease() async {
            let gate = Gate()
            let entered = (0 ..< 3).map { Signal("gate waiter \($0) registered") }
            let completed = (0 ..< 3).map { Signal("gate waiter \($0) completed") }
            let tasks = (0 ..< 3).map { index in
                Task {
                    await gate.wait(onWaiting: { entered[index].fire() })
                    completed[index].fire()
                }
            }
            let registration = await XCTWaiter.fulfillment(of: entered.map(\.expectation), timeout: 15)
            XCTAssertEqual(registration, .completed)
            tasks[0].cancel()
            let cancellation = await XCTWaiter.fulfillment(of: [completed[0].expectation], timeout: 15)
            XCTAssertEqual(cancellation, .completed)
            XCTAssertEqual(completed.map(\.count), [1, 0, 0], "Cancellation must only resume its own waiter")
            gate.release()
            let released = await XCTWaiter.fulfillment(of: completed.dropFirst().map(\.expectation), timeout: 15)
            XCTAssertEqual(released, .completed, "Release must resume every remaining waiter")
            for task in tasks {
                await task.value
            }
            XCTAssertEqual(completed.map(\.count), [1, 1, 1])
        }

        func testGateReleaseCancellationRaceCompletesExactlyOnce() async {
            // Both actor orderings also exercise a queued cancellation handler arriving after release.
            for cancelFirst in [true, false] {
                let gate = Gate()
                let entered = Signal("race waiter registered, cancelFirst=\(cancelFirst)")
                let completed = Signal("race waiter completed, cancelFirst=\(cancelFirst)")
                let task = Task {
                    await gate.wait(onWaiting: { entered.fire() })
                    completed.fire()
                }
                let registration = await XCTWaiter.fulfillment(of: [entered.expectation], timeout: 15)
                XCTAssertEqual(registration, .completed)
                if cancelFirst {
                    task.cancel()
                    gate.release()
                } else {
                    gate.release()
                    task.cancel()
                }
                task.cancel()
                gate.release()
                let completion = await XCTWaiter.fulfillment(of: [completed.expectation], timeout: 15)
                XCTAssertEqual(completion, .completed, "cancelFirst=\(cancelFirst)")
                gate.release()
                await task.value
                XCTAssertEqual(completed.count, 1, "cancelFirst=\(cancelFirst)")
            }
        }

        func testGateRepeatedReleaseKeepsFutureWaitersUnblocked() async {
            let gate = Gate()
            gate.release()
            gate.release()
            let entered = Counter()
            let completed = Signal("wait after repeated release completed")
            let task = Task {
                await gate.wait(onWaiting: { entered.increment() })
                completed.fire()
            }
            let completion = await XCTWaiter.fulfillment(of: [completed.expectation], timeout: 15)
            XCTAssertEqual(completion, .completed)
            gate.release()
            await task.value
            XCTAssertEqual(entered.count, 0, "An open gate must not register new waiters")
            XCTAssertEqual(completed.count, 1)
        }

        func testGateCancellationBeforeRegistrationDoesNotEnterWait() async {
            let gate = Gate()
            let entered = Counter()
            let completed = Signal("pre-cancelled gate waiter completed")
            let task = Task {
                await gate.wait(onWaiting: { entered.increment() })
                completed.fire()
            }
            // MainActor cannot run the task body until this method yields.
            task.cancel()
            let cancellation = await XCTWaiter.fulfillment(of: [completed.expectation], timeout: 15)
            XCTAssertEqual(cancellation, .completed)
            XCTAssertEqual(entered.count, 0, "A pre-cancelled task must not register a waiter")
            gate.release()
            await task.value
            XCTAssertEqual(completed.count, 1)
        }

        // MARK: #1142 Actual chooser consumption (warm first application, not cold bootstrap)

        func testTrueEmptyAuthorityAcceptsEmptyChooserAndRemovesLegacyGhostWithoutCreatingDefault() async throws {
            let ghost = Fixture.model(id: Fixture.requestedID, name: "Deleted sole ghost")
            try await Fixture.run(seeds: [ghost]) { f in
                try await f.deleteAndRestoreLegacyGhost(ghost)
                let before = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(before.health, .writable)
                XCTAssertTrue(before.workspaces.isEmpty)
                XCTAssertTrue(before.unavailableWorkspaceIDs.isEmpty)
                let window = f.makeWindow()
                let manager = window.workspaceManager
                let chooser = f.makeChooserRecorder(manager: manager)
                XCTAssertNil(manager.workspace(withID: ghost.id), "authority-backed init skips legacy ghost")
                manager.workspaces = [ghost]
                await window.joinDomainWorkspaceBridgeForTesting()
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                let receipt = try XCTUnwrap(checkpoint.catalogReceipt)
                let reread = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(reread.health, .writable)
                XCTAssertTrue(reread.workspaces.isEmpty, "Empty catalog stays empty without creating Default")
                XCTAssertTrue(reread.unavailableWorkspaceIDs.isEmpty)
                XCTAssertEqual(reread.catalogRevision, before.catalogRevision, "Projection must not mutate empty authority")
                XCTAssertEqual(reread.publicationSequence, before.publicationSequence)
                XCTAssertEqual(receipt.kind, .full)
                XCTAssertEqual(receipt.completeness, .complete)
                XCTAssertEqual(receipt.catalogRevision, reread.catalogRevision)
                XCTAssertEqual(receipt.publicationSequence, reread.publicationSequence)
                XCTAssertNil(manager.workspace(withID: ghost.id))
                XCTAssertTrue(manager.workspaces.isEmpty)
                guard case let .ready(catalog, refresh) = try XCTUnwrap(chooser.emitted.last) else {
                    return XCTFail("True empty must emit ready, not catalog failure")
                }
                XCTAssertTrue(catalog.workspaces.isEmpty)
                XCTAssertEqual(refresh, .current)
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .ready)
                    XCTAssertEqual(value.orderedIDs, [])
                    XCTAssertNil(value.failureID)
                    XCTAssertEqual(value.source, .authority(.init(
                        publicationSequence: receipt.publicationSequence, catalogRevision: receipt.catalogRevision,
                        reconciliationGeneration: receipt.reconciliationGeneration, isComplete: true
                    )))
                }
                XCTAssertFalse(chooser.emitted.contains {
                    if case let .ready(catalog, _) = $0 { return !catalog.workspaces.isEmpty }
                    return false
                })
                XCTAssertNil(manager.activeWorkspaceID)
            }
        }

        // MARK: Genuine cold bootstrap (not warm Bridge first application)

        func testColdBootstrapKeepsRealWindowChoosersLoadingUntilSharedPersistenceCompletes() async throws {
            var checkedSeedBytes = false
            try await Fixture.run(deferredStart: true, beforeRuntimeStart: { f in
                XCTAssertEqual(try f.legacyIDs(), Fixture.standardIDs)
                let bytes = try Data(contentsOf: f.workspaceURL(for: Fixture.standardSeeds[1]))
                XCTAssertEqual(try JSONDecoder().decode(WorkspaceModel.self, from: bytes).id, Fixture.aardvarkID)
                checkedSeedBytes = true
            }) { f in
                XCTAssertTrue(checkedSeedBytes)
                let cold = await f.holdColdBootstrap()
                let windows = [f.makeWindow(), f.makeWindow()]
                let choosers = windows.map { f.makeChooserRecorder(manager: $0.workspaceManager) }
                f.startRuntime()
                guard await XCTWaiter.fulfillment(of: [cold.entered], timeout: 15) == .completed else {
                    throw Fixture.Failure.timedOut("cold bootstrap entry")
                }
                let heldEntries = await cold.gate.entries
                XCTAssertEqual(heldEntries, 1)
                for (window, chooser) in zip(windows, choosers) {
                    XCTAssertTrue(
                        window.workspaceManager.workspaces.isEmpty,
                        "Authority-backed init must not synchronously load legacy constructor rows while authority is held"
                    )
                    XCTAssertNil(f.projectionState(for: window).catalogCheckpoint)
                    XCTAssertEqual(chooser.emitted, [.loading])
                    XCTAssertTrue(window.workspaceManager.workspacesForMenu().isEmpty, "picker hides unaccepted constructor rows")
                    for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                        let value = try chooser.consume(query)
                        XCTAssertEqual(value.kind, .loading)
                        XCTAssertEqual(value.orderedIDs, [])
                        XCTAssertNil(value.source)
                        XCTAssertNil(value.failureID)
                    }
                }
                // Never snapshot before this release: snapshot is itself a bootstrap caller.
                await cold.gate.release()
                try await f.joinRuntimeStartAndValidateSeeds()
                for (window, chooser) in zip(windows, choosers) {
                    let checkpoint = try await f.awaitCatalogProjection(window)
                    let receipt = try XCTUnwrap(checkpoint.catalogReceipt)
                    XCTAssertEqual(receipt.kind, .full)
                    XCTAssertEqual(receipt.completeness, .complete)
                    for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                        let value = try chooser.consume(query)
                        XCTAssertEqual(value.kind, .ready)
                        XCTAssertEqual(Set(value.orderedIDs), [Fixture.aardvarkID, Fixture.requestedID])
                        XCTAssertEqual(value.source, .authority(.init(
                            publicationSequence: receipt.publicationSequence, catalogRevision: receipt.catalogRevision,
                            reconciliationGeneration: receipt.reconciliationGeneration, isComplete: true
                        )))
                        XCTAssertNil(value.failureID)
                    }
                }
                let completedEntries = await cold.gate.entries
                XCTAssertEqual(completedEntries, 1, "Runtime, both subscriptions and snapshots share one bootstrap task")
            }
        }

        func testClosingColdBootstrapSubscriberDoesNotCancelSurvivingWindow() async throws {
            try await Fixture.run(deferredStart: true) { f in
                let cold = await f.holdColdBootstrap()
                let closing = f.makeWindow()
                let closedChooser = f.makeChooserRecorder(manager: closing.workspaceManager)
                // Only this Window's Bridge can enter bootstrap: the runtime-start task has not yet been created.
                guard await XCTWaiter.fulfillment(of: [cold.entered], timeout: 15) == .completed else {
                    throw Fixture.Failure.timedOut("cold bootstrap entry")
                }
                let survivor = f.makeWindow()
                let chooser = f.makeChooserRecorder(manager: survivor.workspaceManager)
                f.startRuntime()
                closing.beginClose()
                // beginClose fences publication; stopping its real Bridge cancels the waiting subscriber.
                closing.stopDomainWorkspaceProjectionForTesting()
                XCTAssertNil(f.projectionState(for: closing).runID)
                let closedEmissions = closedChooser.emitted
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).kind, .loading)
                await cold.gate.release()
                try await f.joinRuntimeStartAndValidateSeeds()
                let checkpoint = try await f.awaitCatalogProjection(survivor)
                let receipt = try XCTUnwrap(checkpoint.catalogReceipt)
                XCTAssertEqual(receipt.kind, .full)
                XCTAssertEqual(receipt.completeness, .complete)
                XCTAssertEqual(
                    try Set(chooser.consume(.expanded(collection: .saved, searchText: "")).orderedIDs),
                    [Fixture.aardvarkID, Fixture.requestedID]
                )
                await closing.joinDomainWorkspaceBridgeForTesting()
                XCTAssertEqual(closedChooser.emitted, closedEmissions, "Closed subscriber cannot publish after release")
                XCTAssertNil(f.projectionState(for: closing).catalogCheckpoint)
                let entries = await cold.gate.entries
                XCTAssertEqual(entries, 1)
                let sharedTaskWasCancelled = await cold.gate.wasCancelled
                XCTAssertFalse(sharedTaskWasCancelled, "Closing a subscriber must not cancel the shared bootstrap hook")
            }
        }

        func testColdBootstrapFailureExitReleasesAndJoinsEvenWhenOuterStartIsCancelled() async throws {
            enum ExpectedExit: Error { case held }
            for cancelOuterStart in [false, true] {
                var storage: URL?
                do {
                    try await Fixture.run(deferredStart: true) { f in
                        storage = f.base
                        let cold = await f.holdColdBootstrap()
                        _ = f.makeWindow()
                        f.startRuntime()
                        guard await XCTWaiter.fulfillment(of: [cold.entered], timeout: 15) == .completed else {
                            throw Fixture.Failure.timedOut("cold bootstrap entry")
                        }
                        if cancelOuterStart { f.cancelRuntimeStart() }
                        throw ExpectedExit.held
                    }
                    XCTFail("Expected fixture failure exit")
                } catch ExpectedExit.held {
                    let removed = try XCTUnwrap(storage)
                    XCTAssertFalse(
                        FileManager.default.fileExists(atPath: removed.path),
                        "Failure cleanup must release, join bootstrap, tear down and remove isolated storage"
                    )
                }
            }
        }

        func testActualChooserConsumesAuthorityOnlyWorkspaceAtItsExistingRank() async throws {
            var seeds = Fixture.standardSeeds
            for index in seeds.indices {
                seeds[index].lastUsed = Date(timeIntervalSince1970: Double(100 + index))
            }
            try await Fixture.run(seeds: seeds) { f in
                var c = Fixture.model(id: UUID(), name: "Authority-only C")
                c.lastUsed = Date(timeIntervalSince1970: 101.5)
                let author = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -11420)
                _ = try await author.create(c, fileURL: f.workspaceURL(for: c), operationID: UUID())
                let canonical = await f.runtime.workspaceStore.snapshot()
                XCTAssertTrue(canonical.workspaces.contains { $0.document.workspaceID == c.id })
                XCTAssertFalse(try f.legacyIDs().contains(c.id), "C must discriminate authority from constructor membership")

                let window = f.makeWindow()
                let manager = window.workspaceManager
                let (route, selection) = f.makeRecordedRoute(for: window)
                route.evaluateInitialRouteIfNeeded()
                let routeStart = selection.routes.count
                let chooser = f.makeChooserRecorder(manager: manager)
                await window.joinDomainWorkspaceBridgeForTesting()
                XCTAssertFalse(manager.workspaces.contains { $0.id == c.id })
                XCTAssertEqual(chooser.emitted.last, .loading)
                for query in [WorkspaceChooserQuery.compact(maxRecent: 2), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .loading)
                    XCTAssertEqual(value.orderedIDs, [])
                    XCTAssertNil(value.source)
                    XCTAssertNil(value.failureID)
                }
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                let receipt = try XCTUnwrap(checkpoint.catalogReceipt)
                XCTAssertEqual(receipt.kind, .full)
                XCTAssertEqual(receipt.completeness, .complete)
                let expected = [Fixture.requestedID, c.id, Fixture.aardvarkID]
                for query in [WorkspaceChooserQuery.compact(maxRecent: 2), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .ready)
                    XCTAssertEqual(value.orderedIDs, value.collection == .recent ? Array(expected.prefix(2)) : expected)
                    XCTAssertEqual(value.source, .authority(.init(
                        publicationSequence: receipt.publicationSequence, catalogRevision: receipt.catalogRevision,
                        reconciliationGeneration: receipt.reconciliationGeneration, isComplete: true
                    )))
                }
                XCTAssertFalse(chooser.emitted.contains { presentation in
                    guard case let .ready(catalog, _) = presentation else { return false }
                    return !catalog.workspaces.contains { $0.id == c.id }
                }, "Emitted arguments never expose the constructor-only list")
                try await f.acknowledgeRouteConsumption(selection)
                f.assertNoUnsolicitedSelection(selection, routeStart: routeStart, context: "authority-only chooser")
                XCTAssertEqual(route.rootRoute, .workspaceEntry)
            }
        }

        func testActualChooserNeverConsumesDeletedLegacyGhost() async throws {
            try await Fixture.run { f in
                let ghost = try XCTUnwrap(Fixture.standardSeeds.first { $0.id == Fixture.requestedID })
                try await f.deleteAndRestoreLegacyGhost(ghost)
                let window = f.makeWindow()
                let manager = window.workspaceManager
                let (route, selection) = f.makeRecordedRoute(for: window)
                route.evaluateInitialRouteIfNeeded()
                let routeStart = selection.routes.count
                let chooser = f.makeChooserRecorder(manager: manager)
                XCTAssertNil(manager.workspace(withID: ghost.id), "Authority-backed constructor must not load stale legacy ghost")
                await window.joinDomainWorkspaceBridgeForTesting()
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .loading)
                    XCTAssertEqual(value.orderedIDs, [])
                }
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(checkpoint.catalogReceipt?.kind, .full)
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .ready)
                    XCTAssertEqual(value.orderedIDs, [Fixture.aardvarkID])
                }
                XCTAssertFalse(chooser.consumed.contains { $0.kind == .ready && $0.orderedIDs.contains(ghost.id) })
                XCTAssertFalse(chooser.emitted.contains {
                    if case let .ready(catalog, _) = $0 { return catalog.workspaces.contains { $0.id == ghost.id } }
                    return false
                })
                try await f.acknowledgeRouteConsumption(selection)
                f.assertNoUnsolicitedSelection(selection, routeStart: routeStart, context: "deleted ghost chooser")
                XCTAssertEqual(route.rootRoute, .workspaceEntry)
            }
        }

        func testDeletedWorkspaceFolderLeavesChooserAndStaleRowCannotOpenIt() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Chooser-root-\(UUID())")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            var project = Fixture.model(id: UUID(), name: "Temporary project saved to the library")
            project.repoPaths = [folder.path]
            project.isSavedWorkspace = true

            try await Fixture.run(seeds: Fixture.standardSeeds + [project]) { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                await manager.awaitWorkspaceOpeningAvailabilityForTesting()
                let query = WorkspaceChooserQuery.expanded(collection: .saved, searchText: project.name)
                XCTAssertEqual(try chooser.consume(query).orderedIDs, [project.id])
                let staleRow = try XCTUnwrap(manager.workspace(withID: project.id))
                let currentSelection = manager.activeWorkspaceID

                try FileManager.default.removeItem(at: folder)
                let result = await manager.openWorkspaceFromLibrary(staleRow)
                let message = try XCTUnwrap(WorkspaceOpeningAvailability.foldersUnavailable.errorDescription)
                XCTAssertEqual(result, .blocked(message))
                await manager.awaitWorkspaceOpeningAvailabilityForTesting()
                XCTAssertEqual(manager.activeWorkspaceID, currentSelection)
                XCTAssertFalse(manager.isSwitchingWorkspace)
                XCTAssertEqual(try chooser.consume(query).orderedIDs, [])
                XCTAssertNotNil(manager.workspace(withID: project.id), "The saved workspace remains available for recovery")

                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                manager.refreshWorkspaceOpeningAvailability()
                await manager.awaitWorkspaceOpeningAvailabilityForTesting()
                XCTAssertEqual(try chooser.consume(query).orderedIDs, [project.id])
            }
        }

        func testOffscreenLandingLayoutsInvalidateFromLoadingToAcceptedRows() async throws {
            for layout in [WorkspaceLandingView.LayoutStyle.compact, .expanded] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let chooser = f.makeChooserRecorder(manager: manager)
                    var folderOpens = 0
                    let landing = WorkspaceLandingView(
                        workspaceManager: manager, onOpenWorkspace: { _ in }, onManageWorkspaces: {},
                        onSelectFolder: { folderOpens += 1 }, maxRecent: 1, maxWidth: 700, layoutStyle: layout
                    )
                    let host = NSHostingView(rootView: landing)
                    host.frame = NSRect(x: 0, y: 0, width: 800, height: 650)
                    host.layoutSubtreeIfNeeded()
                    XCTAssertNil(host.window, "Offscreen hosting must never create an NSWindow")
                    XCTAssertEqual(chooser.consumed.last?.kind, .loading, "Actual Landing descendant must consume loading")
                    XCTAssertEqual(chooser.consumed.last?.orderedIDs, [])
                    landing.onSelectFolder()
                    XCTAssertEqual(folderOpens, 1, "Open Folder remains callable during loading")

                    let snapshot = await f.runtime.workspaceStore.snapshot()
                    let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                        snapshot, projection: .full(f.decoded(snapshot)), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels
                    ).receipt)
                    XCTAssertEqual(receipt.completeness, .complete)
                    // Re-layout this SAME host: no root replacement or direct child-body evaluation.
                    for _ in 0 ..< 20 {
                        host.needsLayout = true
                        host.layoutSubtreeIfNeeded()
                        if chooser.consumed.last?.kind == .ready { break }
                        let drain = Signal("offscreen chooser run-loop drain")
                        RunLoop.main.schedule { drain.fire() }
                        try await f.wait(drain)
                    }
                    let value = chooser.consumed.last
                    XCTAssertEqual(value?.kind, .ready)
                    XCTAssertEqual(value?.orderedIDs, layout == .compact ? [Fixture.aardvarkID] : [Fixture.aardvarkID, Fixture.requestedID])
                    XCTAssertEqual(value?.layout, layout == .compact ? .compact : .expanded)
                    XCTAssertEqual(value?.collection, layout == .compact ? .recent : .saved)
                    XCTAssertEqual(value?.source, .authority(.init(
                        publicationSequence: receipt.publicationSequence, catalogRevision: receipt.catalogRevision,
                        reconciliationGeneration: receipt.reconciliationGeneration, isComplete: true
                    )))
                    XCTAssertTrue(chooser.emitted.allSatisfy {
                        if case let .ready(catalog, _) = $0 { return Set(catalog.workspaces.map(\.id)) == Fixture.standardIDs }
                        return $0 == .loading
                    }, "Unchanged authority/legacy control never invents a ready membership transition")
                }
            }
        }

        func testActualResultsQueriesPreserveIncompleteWarningEvenWithNoVisibleRows() async throws {
            let temporaryID = try XCTUnwrap(UUID(uuidString: "F0000000-0000-0000-0000-000000000005"))
            let hiddenID = try XCTUnwrap(UUID(uuidString: "F0000000-0000-0000-0000-000000000006"))
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Chooser-results-\(UUID())")
            let folder = directory.appendingPathComponent("Folder-Path")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            var saved = Fixture.model(id: Fixture.aardvarkID, name: "Z Alpha saved")
            saved.repoPaths = [folder.path]
            saved.isSavedWorkspace = true
            saved.lastUsed = Date(timeIntervalSince1970: 100)
            var temporary = Fixture.model(id: temporaryID, name: "Temporary project")
            temporary.isSavedWorkspace = false
            temporary.lastUsed = Date(timeIntervalSince1970: 200)
            var hidden = Fixture.model(id: hiddenID, name: "Hidden newest")
            hidden.isHiddenInMenus = true
            hidden.lastUsed = Date(timeIntervalSince1970: 300)
            let seeds = [Fixture.standardSeeds[0], saved, temporary, hidden, Fixture.standardSeeds[2]]
            try await Fixture.run(seeds: seeds, unavailableSeedIDs: [Fixture.requestedID]) { f in
                let manager = f.makeManager()
                let chooser = f.makeChooserRecorder(manager: manager)
                let snapshot = await f.runtime.workspaceStore.snapshot()
                let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                    snapshot, projection: .full(f.decoded(snapshot)), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels
                ).receipt)
                await manager.awaitWorkspaceOpeningAvailabilityForTesting()
                let failure = try XCTUnwrap(receipt.completeness.failure)
                let cases: [(WorkspaceChooserQuery, [UUID], String)] = [
                    (.compact(maxRecent: 1), [Fixture.aardvarkID], ""),
                    (.compact(maxRecent: 0), [], ""),
                    (.expanded(collection: .saved, searchText: "  aLPHa \n"), [Fixture.aardvarkID], "aLPHa"),
                    (.expanded(collection: .saved, searchText: "  folder-PATH  "), [Fixture.aardvarkID], "folder-PATH"),
                    (.expanded(collection: .temporary, searchText: ""), [temporaryID], ""),
                    (.expanded(collection: .saved, searchText: "not present"), [], "not present"),
                    (.expanded(collection: .temporary, searchText: "not present"), [], "not present")
                ]
                for (query, expected, trimmed) in cases {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .ready)
                    XCTAssertEqual(value.orderedIDs, expected, "\(query)")
                    XCTAssertEqual(value.failureID, failure.id, "Zero filtered rows must not become healthy empty")
                    XCTAssertEqual(value.failure?.kind, .unavailableMembers([Fixture.requestedID]))
                    XCTAssertEqual(value.recovery, .idle)
                    XCTAssertEqual(value.source, .authority(.init(
                        publicationSequence: receipt.publicationSequence, catalogRevision: receipt.catalogRevision,
                        reconciliationGeneration: receipt.reconciliationGeneration, isComplete: false
                    )))
                    XCTAssertEqual(value.trimmedQuery, trimmed)
                    if case let .expanded(_, raw) = query { XCTAssertEqual(value.rawQuery, raw) }
                }
                XCTAssertEqual(manager.workspacesForMenu().map(\.id), [Fixture.aardvarkID], "Nonchooser forwarding retains default policy")
                XCTAssertEqual(manager.workspacesForMenu(.init(includeTemporary: true)).map(\.id), [temporaryID, Fixture.aardvarkID])
            }
        }

        // MARK: #1142 Accepted catalog application and completeness

        func testCatalogSnapshotReportsUnavailableMembersSeparatelyFromAggregateHealth() async throws {
            try await Fixture.run(unavailableSeedIDs: [Fixture.requestedID]) { f in
                let snapshot = await f.runtime.workspaceStore.snapshot()
                XCTAssertTrue(snapshot.isBootstrapped)
                XCTAssertEqual(snapshot.health, .writable, "A missing document does not degrade aggregate health")
                XCTAssertEqual(Set(snapshot.workspaces.map(\.document.workspaceID)), [Fixture.defaultID, Fixture.aardvarkID])
                XCTAssertEqual(snapshot.unavailableWorkspaceIDs, [Fixture.requestedID])
            }
            try await Fixture.run { f in
                let snapshot = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(snapshot.unavailableWorkspaceIDs, [], "Complete control")
            }
        }

        func testCatalogApplicationReturnsReceiptsAndRejectsWithoutMutation() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let base = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(base)
                @MainActor func apply(
                    _ snapshot: DomainWorkspaceCatalogSnapshot,
                    _ projection: DomainCatalogProjection
                ) -> DomainCatalogApplicationResult {
                    manager.applyDomainWorkspaceCatalog(
                        snapshot, projection: projection, preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                    )
                }
                @MainActor func assertRejected(
                    _ result: @MainActor @autoclosure () -> DomainCatalogApplicationResult, _ reason: DomainCatalogRejection,
                    _ context: String, line: UInt = #line
                ) {
                    let before = (manager.workspaces, manager.domainCatalogReconciliationGeneration)
                    XCTAssertEqual(result(), .rejected(reason), context, line: line)
                    XCTAssertEqual(manager.workspaces, before.0, "\(context): rejection must not mutate", line: line)
                    XCTAssertEqual(manager.domainCatalogReconciliationGeneration, before.1, context, line: line)
                }
                let s5 = f.catalog(base, sequence: 5, catalogRevision: 5)
                assertRejected(apply(s5, .metadata(baselineGeneration: 0)), .fullProjectionRequired, "metadata cannot establish a first catalog")
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, 0)
                assertRejected(apply(s5, .full(Array(models.dropLast()))), .invalidCatalog("model_set_mismatch"), "partial model set")
                assertRejected(
                    apply(f.catalog(base, sequence: 5, catalogRevision: 5, bootstrapped: false), .full(models)),
                    .invalidCatalog("not_bootstrapped"),
                    "not bootstrapped"
                )

                let first = try XCTUnwrap(apply(s5, .full(models)).receipt)
                XCTAssertEqual(first, .init(kind: .full, publicationSequence: 5, catalogRevision: 5, reconciliationGeneration: 1, completeness: .complete))
                XCTAssertEqual(Set(manager.workspaces.map(\.id)), Fixture.standardIDs)
                XCTAssertEqual(apply(s5, .full(models)).receipt?.reconciliationGeneration, 2, "Equal-sequence recovery is accepted")
                assertRejected(apply(f.catalog(base, sequence: 4, catalogRevision: 5), .full(models)), .stalePublication, "older sequence")
                assertRejected(
                    apply(f.catalog(base, sequence: 6, catalogRevision: 4), .full(models)),
                    .staleCatalogRevision,
                    "older catalog revision with a newer sequence"
                )
                assertRejected(apply(s5, .metadata(baselineGeneration: 1)), .fullProjectionRequired, "stale metadata baseline")
                let withoutAardvark = f.catalog(base, sequence: 6, catalogRevision: 6, dropping: [Fixture.aardvarkID])
                assertRejected(
                    apply(withoutAardvark, .metadata(baselineGeneration: 2)),
                    .fullProjectionRequired,
                    "metadata cannot replace membership"
                )
                XCTAssertEqual(
                    apply(f.catalog(base, sequence: 6, catalogRevision: 6), .metadata(baselineGeneration: 2)).receipt,
                    .init(kind: .metadata, publicationSequence: 6, catalogRevision: 6, reconciliationGeneration: 3, completeness: .complete)
                )

                // Incompleteness never blocks internal reconciliation; completeness is a separate fact.
                let unavailable = f.catalog(base, sequence: 7, catalogRevision: 7, dropping: [Fixture.aardvarkID], unavailable: [Fixture.aardvarkID])
                let incomplete = try XCTUnwrap(try apply(unavailable, .full(f.decoded(unavailable))).receipt)
                guard case let .incomplete(failure) = incomplete.completeness else { return XCTFail("writable+unavailable is incomplete") }
                XCTAssertEqual(failure.kind, .unavailableMembers([Fixture.aardvarkID]))
                XCTAssertEqual(incomplete.reconciliationGeneration, 4)
                XCTAssertTrue(manager.workspaces.contains { $0.id == Fixture.aardvarkID }, "Unavailable authority member retains its last-known model")
                let degradedHealth = DomainAuthorityHealth.degradedReadOnly(reason: "workspace_index_decode_failed")
                let degraded = try XCTUnwrap(apply(f.catalog(base, sequence: 8, catalogRevision: 8, health: degradedHealth), .full(models)).receipt)
                XCTAssertEqual(degraded.completeness.failure?.kind, .authorityUnavailable(degradedHealth))
                XCTAssertEqual(Set(manager.workspaces.map(\.id)), Fixture.standardIDs, "Degraded aggregate still reconciles")

                manager.prepareForWindowClose()
                assertRejected(apply(f.catalog(base, sequence: 9, catalogRevision: 9), .full(models)), .closing, "closing")
            }
        }

        func testChooserPresentationPublishesOnlyAcceptedAuthorityRows() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                var emitted: [WorkspaceChooserPresentation] = []
                let token = manager.events.workspaceChooserPresentationChanges.sink { emitted.append($0) }
                defer { token.cancel() }
                XCTAssertEqual(emitted, [.loading], "Constructor-loaded legacy rows are not accepted membership")
                XCTAssertTrue(manager.workspacesForMenu().isEmpty)
                f.project(manager, Fixture.standardSeeds)
                XCTAssertEqual(emitted.last, .loading, "Direct low-level reconciliation cannot promote the chooser")

                let base = await f.runtime.workspaceStore.snapshot()
                /// Real changes emit one coherent value; equivalent retained warnings only refresh witnesses.
                @MainActor func accept(
                    _ snapshot: DomainWorkspaceCatalogSnapshot, expectPublication: Bool = true, line: UInt = #line
                ) throws -> (DomainCatalogApplicationReceipt, WorkspaceChooserCatalog, WorkspaceChooserRefresh) {
                    let start = emitted.count
                    let receipt = try XCTUnwrap(manager.applyDomainWorkspaceCatalog(
                        snapshot, projection: .full(f.decoded(snapshot)), preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .snapshotMetadata
                    ).receipt, line: line)
                    let transition = emitted[start...]
                    let final: WorkspaceChooserPresentation
                    if expectPublication {
                        final = try XCTUnwrap(transition.last, "changed accepted catalog must publish", line: line)
                        XCTAssertTrue(transition.allSatisfy { $0 == final }, "no intermediate chooser value", line: line)
                    } else {
                        XCTAssertTrue(transition.isEmpty, "equivalent retained warning must not republish UI", line: line)
                        final = manager.workspaceChooserPresentation
                    }
                    guard case let .ready(catalog, refresh) = final else {
                        XCTFail("accepted catalog publishes ready rows, got \(final)", line: line)
                        throw Fixture.Failure.seedMismatch("not ready")
                    }
                    return (receipt, catalog, refresh)
                }
                func stamp(_ receipt: DomainCatalogApplicationReceipt, complete: Bool) -> WorkspaceChooserCatalog.Source {
                    .authority(.init(
                        publicationSequence: receipt.publicationSequence, catalogRevision: receipt.catalogRevision,
                        reconciliationGeneration: receipt.reconciliationGeneration, isComplete: complete
                    ))
                }

                // Initial incomplete: available authority rows, stamped incomplete with a warning.
                let missingRequested = f.catalog(
                    base,
                    sequence: 10,
                    catalogRevision: 10,
                    dropping: [Fixture.requestedID],
                    unavailable: [Fixture.requestedID]
                )
                let (r10, c10, refresh10) = try accept(missingRequested)
                XCTAssertEqual(c10.source, stamp(r10, complete: false))
                XCTAssertEqual(Set(c10.workspaces.map(\.id)), [Fixture.defaultID, Fixture.aardvarkID])
                XCTAssertEqual(refresh10, try .failed(XCTUnwrap(r10.completeness.failure)))
                // A later incomplete receipt before any complete baseline replaces the available subset.
                let missingTwo = f.catalog(
                    base,
                    sequence: 11,
                    catalogRevision: 11,
                    dropping: [Fixture.requestedID, Fixture.aardvarkID],
                    unavailable: [Fixture.requestedID, Fixture.aardvarkID]
                )
                let (r11, c11, refresh11) = try accept(missingTwo)
                XCTAssertEqual(c11.workspaces.map(\.id), [Fixture.defaultID])
                XCTAssertEqual(c11.source, stamp(r11, complete: false))
                XCTAssertEqual(refresh11, try .failed(XCTUnwrap(r11.completeness.failure)))

                // First complete baseline: final reconciled rows, current.
                let (r12, c12, refresh12) = try accept(f.catalog(base, sequence: 12, catalogRevision: 12))
                XCTAssertEqual(c12.source, stamp(r12, complete: true))
                XCTAssertEqual(c12.workspaces, manager.workspaces)
                XCTAssertEqual(Set(c12.workspaces.map(\.id)), Fixture.standardIDs)
                XCTAssertEqual(refresh12, .current)
                let readyComplete = emitted.last
                let rejectedStart = emitted.count
                XCTAssertNil(try manager.applyDomainWorkspaceCatalog(
                    missingTwo, projection: .full(f.decoded(missingTwo)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                XCTAssertEqual(emitted.count, rejectedStart, "A rejection publishes nothing")
                XCTAssertEqual(manager.workspaceChooserPresentation, readyComplete)

                // Later incompleteness retains the last complete list (and stamp) with a warning.
                let missingAardvark = f.catalog(
                    base,
                    sequence: 13,
                    catalogRevision: 13,
                    dropping: [Fixture.aardvarkID],
                    unavailable: [Fixture.aardvarkID]
                )
                let (r13, c13, refresh13) = try accept(missingAardvark)
                XCTAssertEqual(c13.workspaces, c12.workspaces, "retain known members for recovery")
                XCTAssertEqual(c13.source, c12.source)
                XCTAssertFalse(c13.selectableWorkspaces.contains { $0.id == Fixture.aardvarkID })
                XCTAssertTrue(manager.workspaces.contains { $0.id == Fixture.aardvarkID }, "unknown decode is not removal")
                let failure13 = try XCTUnwrap(r13.completeness.failure)
                XCTAssertEqual(refresh13, .failed(failure13))
                let (r14, _, refresh14) = try accept(f.catalog(
                    base,
                    sequence: 14,
                    catalogRevision: 14,
                    dropping: [Fixture.aardvarkID],
                    unavailable: [Fixture.aardvarkID]
                ), expectPublication: false)
                XCTAssertGreaterThan(try XCTUnwrap(r14.completeness.failure).reportVersion, failure13.reportVersion)
                let actualChooser = f.makeChooserRecorder(manager: manager)
                XCTAssertEqual(try actualChooser.consume(.compact(maxRecent: 5)).failure, r14.completeness.failure)
                XCTAssertEqual(r14.completeness.failure?.id, failure13.id, "an equivalent failure keeps its identity")
                XCTAssertEqual(refresh14, try .failed(XCTUnwrap(r14.completeness.failure)))

                // A local edit while retained updates only the touched row; untouched retained rows stay.
                let defaultIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == Fixture.defaultID })
                manager.workspaces[defaultIndex].currentPromptText = "local edit"
                guard case let .ready(edited, editedRefresh) = manager.workspaceChooserPresentation else {
                    return XCTFail("local edit must keep the ready chooser")
                }
                XCTAssertEqual(edited.source, c12.source)
                XCTAssertEqual(Set(edited.workspaces.map(\.id)), Fixture.standardIDs)
                XCTAssertEqual(edited.workspaces.first { $0.id == Fixture.defaultID }?.currentPromptText, "local edit")
                XCTAssertEqual(editedRefresh, refresh14)

                let (r15, c15, refresh15) = try accept(f.catalog(base, sequence: 15, catalogRevision: 15))
                XCTAssertEqual(c15.source, stamp(r15, complete: true))
                XCTAssertEqual(c15.workspaces, manager.workspaces)
                XCTAssertEqual(refresh15, .current)
            }
        }

        func testBridgeCheckpointCarriesAcceptedIncompleteReceipt() async throws {
            try await Fixture.run(unavailableSeedIDs: [Fixture.requestedID]) { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                var emitted: [WorkspaceChooserPresentation] = []
                let token = manager.events.workspaceChooserPresentationChanges.sink { emitted.append($0) }
                defer { token.cancel() }
                let checkpoint = try await f.awaitCatalogProjection(window)
                let receipt = try XCTUnwrap(checkpoint.catalogReceipt)
                XCTAssertEqual(receipt.kind, .full, "The first application is a full reconciliation")
                XCTAssertEqual(receipt.completeness.failure?.kind, .unavailableMembers([Fixture.requestedID]))
                XCTAssertEqual(receipt.reconciliationGeneration, manager.domainCatalogReconciliationGeneration)
                guard case let .ready(catalog, refresh) = manager.workspaceChooserPresentation else {
                    return XCTFail("accepted incomplete rows are usable: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(Set(catalog.workspaces.map(\.id)), [Fixture.defaultID, Fixture.aardvarkID])
                XCTAssertEqual(catalog.source, .authority(.init(
                    publicationSequence: receipt.publicationSequence, catalogRevision: receipt.catalogRevision,
                    reconciliationGeneration: receipt.reconciliationGeneration, isComplete: false
                )))
                XCTAssertEqual(refresh, try .failed(XCTUnwrap(receipt.completeness.failure)))
                XCTAssertEqual(emitted.first, .loading)
                let certifiedComplete = emitted.contains { value in
                    guard case let .ready(catalog, _) = value, case let .authority(stamp) = catalog.source else { return false }
                    return stamp.isComplete
                }
                XCTAssertFalse(certifiedComplete, "An incomplete catalog is never certified complete")
            }
        }

        func testCatalogBaselineCatchUpAcceptsSelfEchoWithoutRecertifyingMembership() async throws {
            try await Fixture.run { f in
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                let baseline = try await f.awaitCatalogProjection(window)
                var edited = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                edited.currentPromptText = "Owned edit after the accepted catalog"
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == edited.id })
                manager.workspaces[index] = edited
                _ = try await manager.saveWorkspaceToFileAsync(edited)

                let caughtUp = try await f.awaitCaughtUpWithCatalogBaseline(window)
                XCTAssertEqual(caughtUp.application, .selfEchoBaseline)
                XCTAssertNil(caughtUp.catalogReceipt, "An owned echo is not a catalog certification")
                XCTAssertGreaterThan(caughtUp.publicationSequence, baseline.publicationSequence)
                XCTAssertEqual(f.projectionState(for: window).catalogCheckpoint, baseline)
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, baseline.catalogReceipt?.reconciliationGeneration)
            }
        }

        func testBridgeStaleCatalogRejectionAdvancesNoCacheOrCheckpoint() async throws {
            try await Fixture.run { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await manager.awaitInitialized()
                // Startup may have advanced the current checkpoint with an owned self-echo.
                // Require current catch-up AND the accepted catalog baseline, not a new catalog
                // receipt through the echo's sequence. No new membership has been published yet.
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                let initialCheckpoint = try XCTUnwrap(f.projectionState(for: window).catalogCheckpoint)
                let initial = try XCTUnwrap(initialCheckpoint.catalogReceipt)
                XCTAssertEqual(initial.completeness, .complete)
                let events = f.recordProjectionEvents(window)
                let before = await f.runtime.workspaceStore.snapshot()
                let system = try XCTUnwrap(before.workspaces.first { $0.document.workspaceID == Fixture.defaultID })
                // A command outcome taught this manager a catalog baseline newer than the next publication.
                manager.applyDomainAuthorityBaseline(
                    workspaceID: Fixture.defaultID, revisions: system.revisions, digest: system.document.contentDigest,
                    health: system.health, catalogRevision: before.catalogRevision + 2
                )
                let stale = try await f.commitWorkspace(named: "Stale C", window: window, awaitProjection: false)
                let afterStale = await f.runtime.workspaceStore.snapshot()
                guard afterStale.catalogRevision == before.catalogRevision + 1 else {
                    throw Fixture.Failure.seedMismatch("create must advance the catalog revision by one")
                }
                try await f.wait(events.resolution(through: afterStale.publicationSequence))
                XCTAssertTrue(
                    events.catalogCheckpoints.isEmpty,
                    "A rejected application must not emit a checkpoint: \(events.events)"
                )
                XCTAssertTrue(try events.events.contains(.rejected(
                    runID: XCTUnwrap(f.projectionState(for: window).runID),
                    publicationSequence: afterStale.publicationSequence, reason: .staleCatalogRevision
                )))
                XCTAssertNil(manager.workspace(withID: stale.id))
                XCTAssertEqual(f.projectionState(for: window).catalogCheckpoint, initialCheckpoint)

                let current = try await f.commitWorkspace(named: "Current D", window: window)
                let accepted = try XCTUnwrap(events.catalogCheckpoints.last?.catalogReceipt)
                XCTAssertEqual(accepted.kind, .full)
                XCTAssertEqual(accepted.completeness, .complete)
                XCTAssertNotNil(manager.workspace(withID: stale.id), "the uncommitted cache still decodes C")
                XCTAssertNotNil(manager.workspace(withID: current.id))
                guard case let .ready(catalog, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("complete catalog is ready: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertTrue(Set([stale.id, current.id]).isSubset(of: Set(catalog.workspaces.map(\.id))))
            }
        }

        func testAuthorityReloadPreservesTabRenameMadeDuringPreparation() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                manager.reloadWorkspacesFromDisk()
                await manager.awaitWorkspaceReloadForTesting()
                let original = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                let tab = try XCTUnwrap(original.composeTabs.first)
                let generation = manager.domainCatalogReconciliationGeneration
                let gate = f.makeGate()
                let entered = Signal("reload decoded the original title")
                manager.didPrepareFullCatalogForTesting = { onMain in
                    XCTAssertFalse(onMain)
                    entered.fire()
                    await gate.wait()
                }
                defer { manager.didPrepareFullCatalogForTesting = nil }
                manager.reloadWorkspacesFromDisk()
                try await f.wait(entered)
                let title = "Local rename during reload"
                XCTAssertEqual(manager.updateComposeTabPresentation(workspaceID: original.id, tabIDs: [tab.id]) { _, value in
                    value.name = title
                }, [tab.id])
                manager.markWorkspaceDirty(workspaceID: original.id)
                gate.release()
                await manager.awaitWorkspaceReloadForTesting()
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, generation + 1)
                XCTAssertEqual(manager.workspace(withID: original.id)?.composeTabs.first?.name, title)
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
            }
        }

        func testFailedSaveRefetchesAndRejectsOlderPointRevisionWithoutCatalogChange() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                manager.reloadWorkspacesFromDisk()
                await manager.awaitWorkspaceReloadForTesting()
                let generation = manager.domainCatalogReconciliationGeneration
                let snapshot = await f.runtime.workspaceStore.snapshot()
                let record = try XCTUnwrap(snapshot.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                let revision = record.revisions.workingRevision + 1
                var preparations = 0
                manager.didPrepareFullCatalogForTesting = { [weak manager] onMain in
                    XCTAssertFalse(onMain)
                    preparations += 1
                    guard preparations == 1 else { return }
                    manager?.applyDomainAuthorityBaseline(
                        workspaceID: record.document.workspaceID,
                        revisions: .init(workingRevision: revision, savedRevision: record.revisions.savedRevision, dirtyRevision: revision),
                        digest: record.document.contentDigest, health: record.health, catalogRevision: snapshot.catalogRevision
                    )
                }
                defer { manager.didPrepareFullCatalogForTesting = nil }
                let accepted = await manager.reconcileDuplicateCleanupAuthorityAfterFailedSaveForTesting()
                XCTAssertFalse(accepted)
                XCTAssertEqual(preparations, 2)
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, generation)
                XCTAssertTrue(manager.requiresFullCatalogReconciliation)
                XCTAssertTrue(manager.isOlderDomainRevision(record.revisions, workspaceID: record.document.workspaceID))
            }
        }

        func testAuthorityReloadAppliesNothingWhenAnyCatalogRecordFailsToDecode() async throws {
            struct InjectedDecodeFailure: Error {}
            try await Fixture.run { f in
                let manager = f.makeManager()
                manager.reloadWorkspacesFromDisk()
                await manager.awaitWorkspaceReloadForTesting()
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, 1, "a reload is an accepted full reconciliation")
                if case let .ready(catalog, .current) = manager.workspaceChooserPresentation {
                    XCTAssertEqual(Set(catalog.workspaces.map(\.id)), Fixture.standardIDs)
                } else {
                    XCTFail("complete reload publishes ready rows: \(manager.workspaceChooserPresentation)")
                }
                let presented = manager.workspaceChooserPresentation
                let generation = manager.domainCatalogReconciliationGeneration

                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                manager.reloadWorkspacesFromDisk()
                await manager.awaitWorkspaceReloadForTesting()
                XCTAssertNotNil(manager.workspace(withID: Fixture.aardvarkID), "a partial decode must not remove membership")
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, generation)
                // #1142 slice 5: the rejection keeps the accepted rows and attaches a scoped warning.
                guard case let .ready(previous, _) = presented,
                      case let .ready(retained, .failed(failure)) = manager.workspaceChooserPresentation,
                      case .modelProjection = failure.kind
                else { return XCTFail("later decode failure retains rows with a warning: \(manager.workspaceChooserPresentation)") }
                XCTAssertEqual(retained, previous)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.kind, .projectionFailure)
                XCTAssertEqual(failure.legacyIssue?.issueID, manager.domainWorkspaceAuthorityIssue?.id)
            }
        }

        func testWorkspaceDirtyVersionIsLocalAndDoesNotInvalidateActiveSelection() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let other = f.makeManager()
                let row = Fixture.model(id: UUID(), name: "Shared")
                for window in [manager, other] {
                    window.workspaces = [row]
                    window.setActiveWorkspaceID(row.id)
                }

                let invalidations = OSAllocatedUnfairLock(initialState: 0)
                let otherVersion = other.debugStateVersionForWorkspace(row.id)
                let (selection, version) = withObservationTracking {
                    (manager.activeWorkspace?.id, manager.debugStateVersionForWorkspace(row.id))
                } onChange: {
                    invalidations.withLock { $0 += 1 }
                }
                XCTAssertEqual(selection, row.id)

                manager.markWorkspaceDirty(workspaceID: row.id)
                XCTAssertEqual(manager.debugStateVersionForWorkspace(row.id), version + 1)
                XCTAssertEqual(other.debugStateVersionForWorkspace(row.id), otherVersion)
                XCTAssertEqual(invalidations.withLock { $0 }, 0)

                manager.setActiveWorkspaceID(nil)
                XCTAssertEqual(invalidations.withLock { $0 }, 1)
                XCTAssertEqual(other.activeWorkspace?.id, row.id)
            }
        }

        func testMissingActiveWorkspaceInvalidatesWhenItsRowArrives() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let row = Fixture.model(id: UUID(), name: "Restored")
                let invalidations = OSAllocatedUnfairLock(initialState: 0)
                manager.setActiveWorkspaceID(row.id)
                let initial = withObservationTracking {
                    manager.activeWorkspace
                } onChange: {
                    invalidations.withLock { $0 += 1 }
                }
                XCTAssertNil(initial)
                manager.workspaces = [row]
                XCTAssertEqual(invalidations.withLock { $0 }, 1)
                XCTAssertEqual(manager.activeWorkspaceID, row.id)
                XCTAssertEqual(manager.activeWorkspace?.name, row.name)
            }
        }

        func testActiveWorkspaceReplayReadsCommittedSelectionAfterNestedChange() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let first = Fixture.model(id: UUID(), name: "Outer")
                let second = Fixture.model(id: UUID(), name: "Inner")
                manager.workspaces = [first, second]
                let changes = manager.events.activeWorkspaceIDChanges
                var received: [UUID?] = []
                let observer = changes.dropFirst().sink { id in
                    received.append(id)
                    if id == first.id {
                        XCTAssertNil(manager.activeWorkspaceID)
                        manager.setActiveWorkspaceID(second.id)
                    }
                }
                manager.setActiveWorkspaceID(first.id)
                observer.cancel()
                XCTAssertEqual(received, [first.id, second.id])
                XCTAssertEqual(manager.activeWorkspaceID, first.id)
                var replay: [UUID?] = []
                changes.first().sink { replay.append($0) }.cancel()
                XCTAssertEqual(replay, [manager.activeWorkspaceID])
            }
        }

        func testUnacceptedImportInvalidatesInitialChooserBeforeAnyAcceptedRows() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                let entries = snapshot.workspaces.map { DomainWorkspaceCatalogEntry(from: $0) }
                XCTAssertFalse(entries.isEmpty)
                manager.initialChooser = .init(entries: entries) { _ in nil }
                let invalidations = OSAllocatedUnfairLock(initialState: 0)
                let visible = withObservationTracking {
                    manager.workspaceChooserPresentation == .loading && manager.initialChooser != nil
                        && !manager.isPreparingForWindowClose && !manager.requiresFullCatalogReconciliation
                } onChange: {
                    invalidations.withLock { $0 += 1 }
                }
                XCTAssertTrue(visible)
                manager.replaceWorkspacesFromUnacceptedImport([Fixture.model(id: UUID(), name: "Imported")])
                XCTAssertEqual(invalidations.withLock { $0 }, 1)
                XCTAssertTrue(manager.requiresFullCatalogReconciliation)
                XCTAssertEqual(manager.workspaceChooserPresentation, .loading)
            }
        }

        func testUnacceptedImportNeverReachesChooserUntilFullReconciliation() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let base = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(base)
                @MainActor func apply(_ sequence: UInt64, _ projection: DomainCatalogProjection) -> DomainCatalogApplicationResult {
                    manager.applyDomainWorkspaceCatalog(
                        f.catalog(base, sequence: sequence, catalogRevision: sequence), projection: projection,
                        preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                    )
                }
                let accepted = try XCTUnwrap(apply(5, .full(models)).receipt)
                let presented = manager.workspaceChooserPresentation
                XCTAssertTrue(manager.admitsDomainSelfEcho(baselineGeneration: accepted.reconciliationGeneration))

                let ghost = Fixture.model(id: UUID(), name: "Imported ghost")
                manager.replaceWorkspacesFromUnacceptedImport(models + [ghost])
                XCTAssertNotNil(manager.workspace(withID: ghost.id), "the internal assignment is unchanged")
                XCTAssertEqual(manager.workspaceChooserPresentation, presented, "unaccepted rows never reach the chooser")
                XCTAssertFalse(manager.admitsDomainSelfEcho(baselineGeneration: accepted.reconciliationGeneration))
                XCTAssertEqual(
                    Set(manager.workspacesForMenu(.init(includeSystem: true, includeTemporary: true)).map(\.id)),
                    Fixture.standardIDs,
                    "picker also hides imported ghost until acceptance"
                )
                XCTAssertEqual(apply(6, .metadata(baselineGeneration: accepted.reconciliationGeneration)), .rejected(.fullProjectionRequired))
                manager.workspaces[0].currentPromptText = "local edit after import"
                XCTAssertEqual(manager.workspaceChooserPresentation, presented, "the fence also holds local mirroring")

                let recovered = try XCTUnwrap(apply(7, .full(models)).receipt)
                XCTAssertNil(manager.workspace(withID: ghost.id))
                if case let .ready(catalog, .current) = manager.workspaceChooserPresentation {
                    XCTAssertEqual(catalog.workspaces, manager.workspaces)
                    XCTAssertEqual(Set(catalog.workspaces.map(\.id)), Fixture.standardIDs)
                } else {
                    XCTFail("accepted full reconciliation clears the fence: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertTrue(manager.admitsDomainSelfEcho(baselineGeneration: recovered.reconciliationGeneration))
            }
        }

        // MARK: #1142 Failure identity and explicit recovery

        func testInitialDecodeFailureKeepsValidRowsAndReportsFailedMember() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                var attempts = 0
                manager.setCatalogRecordDecodeFailureForTesting { id in
                    guard id == Fixture.aardvarkID else { return nil }
                    attempts += 1
                    return InjectedDecodeFailure()
                }
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(checkpoint.catalogReceipt?.kind, .full)
                XCTAssertEqual(Set(manager.workspaces.map(\.id)), [Fixture.defaultID, Fixture.requestedID])
                let failure = try XCTUnwrap(manager.workspaceChooserPresentation.failure)
                XCTAssertEqual(failure.kind, .unavailableMembers([Fixture.aardvarkID]))
                XCTAssertEqual(failure.recovery, .idle)
                XCTAssertNil(manager.domainWorkspaceAuthorityIssue)
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .ready)
                    XCTAssertEqual(value.orderedIDs, [Fixture.requestedID])
                    XCTAssertEqual(value.failureID, failure.id)
                    guard case let .authority(stamp) = value.source else { return XCTFail("authority subset") }
                    XCTAssertFalse(stamp.isComplete)
                }
                let before = attempts
                manager.retryWorkspaceChooser()
                await f.awaitCatalogRefresh(window)
                XCTAssertGreaterThan(attempts, before, "unchanged failed digest must not take the metadata fast path")
                XCTAssertEqual(events.catalogCheckpoints.last?.catalogReceipt?.kind, .full)
                XCTAssertEqual(manager.workspaceChooserPresentation.failure?.kind, failure.kind)
                let durable = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(Set(durable.workspaces.map(\.document.workspaceID)), Fixture.standardIDs)
            }
        }

        func testEstablishedActiveMemberDecodeFailureRetainsModelSelectionAndDegradedChooser() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                manager.activeWorkspace = manager.workspace(withID: Fixture.aardvarkID)
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == Fixture.aardvarkID })
                manager.workspaces[index].currentPromptText = "Last-known local prompt"
                let retained = try XCTUnwrap(manager.activeWorkspace)
                let acceptedChooser = manager.workspaceChooserPresentation
                var selections: [UUID?] = []
                let subscription = manager.events.activeWorkspaceIDChanges.sink { selections.append($0) }
                defer { subscription.cancel() }
                var attempts = 0
                manager.setCatalogRecordDecodeFailureForTesting { id in
                    guard id == Fixture.aardvarkID else { return nil }
                    attempts += 1
                    return InjectedDecodeFailure()
                }
                let authority = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12050)
                let initialCatalog = await authority.snapshot()
                let initialRecord = try XCTUnwrap(initialCatalog.workspaces.first { $0.document.workspaceID == retained.id })
                var changed = Fixture.standardSeeds[1]
                changed.name = "Updated authoritative Aardvark"
                let changedOutcome = try await authority.replaceWorking(
                    changed, fileURL: initialRecord.document.fileURL,
                    expectedWorkspaceRevision: initialRecord.revisions.workingRevision
                )
                XCTAssertEqual(changedOutcome.disposition, .applied)
                let changedCheckpoint = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(changedCheckpoint.catalogReceipt?.completeness.failure?.kind, .unavailableMembers([retained.id]))
                XCTAssertEqual(manager.activeWorkspaceID, retained.id)
                XCTAssertEqual(manager.workspace(withID: retained.id), retained, "changed-digest failure retains the local model")
                // A new subscription incarnation cannot reuse the previous decode cache.
                await window.joinDomainWorkspaceBridgeForTesting()
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(checkpoint.catalogReceipt?.completeness.failure?.kind, .unavailableMembers([retained.id]))
                XCTAssertEqual(manager.activeWorkspaceID, retained.id)
                XCTAssertEqual(manager.workspace(withID: retained.id), retained)
                XCTAssertTrue(selections.allSatisfy { $0 == retained.id }, "no unload or replacement selection")
                guard case let .ready(previous, _) = acceptedChooser,
                      case let .ready(rows, .failed(failure)) = manager.workspaceChooserPresentation
                else { return XCTFail("last complete rows must remain degraded") }
                XCTAssertEqual(rows.workspaces, previous.workspaces)
                XCTAssertEqual(rows.source, previous.source)
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertFalse(value.orderedIDs.contains(retained.id))
                    XCTAssertEqual(value.failureID, failure.id)
                }
                let beforeRetry = attempts
                manager.retryWorkspaceChooser()
                await f.awaitCatalogRefresh(window)
                XCTAssertGreaterThan(attempts, beforeRetry, "retaining a model must not cache a failed decode as successful")
                XCTAssertEqual(manager.activeWorkspaceID, retained.id)
                XCTAssertEqual(manager.workspace(withID: retained.id), retained)
                manager.setCatalogRecordDecodeFailureForTesting(nil)
                manager.retryWorkspaceChooser()
                await f.awaitCatalogRefresh(window)
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
                XCTAssertEqual(manager.activeWorkspaceID, retained.id)
                XCTAssertEqual(manager.workspace(withID: retained.id)?.currentPromptText, Fixture.standardSeeds[1].currentPromptText, "successful decode replaces the retained model")
                let durable = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(Set(durable.workspaces.map(\.document.workspaceID)), Fixture.standardIDs)
                XCTAssertEqual(manager.workspace(withID: retained.id)?.name, changed.name)
                let currentRecord = try XCTUnwrap(durable.workspaces.first { $0.document.workspaceID == retained.id })
                let deleted = await authority.delete(
                    workspaceID: retained.id, expectedCatalogRevision: durable.catalogRevision,
                    expectedWorkspaceRevision: currentRecord.revisions.workingRevision
                )
                XCTAssertEqual(deleted.disposition, .applied)
                try await f.awaitCatalogProjection(window)
                XCTAssertNil(manager.workspace(withID: retained.id), "a real authority deletion still removes the established model")
                XCTAssertNil(manager.activeWorkspaceID)
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertFalse(value.orderedIDs.contains(retained.id))
                    XCTAssertNil(value.failure)
                }
            }
        }

        func testUnavailableMemberRetainsAuthorityBaselineButTrueRemovalReconcilesSelection() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let base = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(base)
                XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(
                    base, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).receipt)
                manager.activeWorkspace = manager.workspace(withID: Fixture.aardvarkID)
                let retained = try XCTUnwrap(manager.activeWorkspace)
                let record = try XCTUnwrap(base.workspaces.first { $0.document.workspaceID == retained.id })
                let dirtyRevision = record.revisions.workingRevision + 1
                manager.applyDomainAuthorityBaseline(
                    workspaceID: retained.id,
                    revisions: .init(workingRevision: dirtyRevision, savedRevision: record.revisions.savedRevision, dirtyRevision: dirtyRevision),
                    digest: record.document.contentDigest, health: record.health, catalogRevision: base.catalogRevision
                )
                // Saved bytes cannot classify a member whose current projection is unknown.
                try Data("{unreadable saved phase".utf8).write(to: record.document.fileURL, options: .atomic)
                let baseline = manager.debugDomainAuthorityBaseline(for: retained.id)
                var repairBaselines: [UUID: AgentSessionLifecycleAuthority.ProjectionRepairBaseline] = [:]
                let lifecycle = AgentSessionLifecycleAuthority()
                manager.setAgentSessionProjectionReconciler { projected, current, baselines in
                    repairBaselines = baselines
                    return lifecycle.reconcileProjection(
                        projectedWorkspaces: projected, currentWorkspaces: current, claims: [], repairBaselines: baselines
                    )
                }
                let unavailable = f.catalog(
                    base, sequence: base.publicationSequence + 1, catalogRevision: base.catalogRevision + 1,
                    dropping: [retained.id], unavailable: [retained.id]
                )
                var receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                    unavailable, projection: .full(f.decoded(unavailable)), preferredActiveWorkspaceID: retained.id,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                XCTAssertFalse(manager.pendingConsolidatedRestoreIDs.contains(retained.id), "unknown projection must not create a restore guard from unreadable saved bytes")
                XCTAssertNil(repairBaselines[retained.id], "unknown is neither an absence nor a fresh working repair baseline")
                let metadata = f.catalog(
                    unavailable, sequence: unavailable.publicationSequence + 1, catalogRevision: unavailable.catalogRevision + 1,
                    unavailable: [retained.id]
                )
                receipt = try XCTUnwrap(manager.applyDomainWorkspaceCatalog(
                    metadata, projection: .metadata(baselineGeneration: receipt.reconciliationGeneration),
                    preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).receipt)
                await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                XCTAssertFalse(manager.pendingConsolidatedRestoreIDs.contains(retained.id))
                let repeated = f.catalog(
                    metadata, sequence: metadata.publicationSequence + 1, catalogRevision: metadata.catalogRevision + 1,
                    unavailable: [retained.id]
                )
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    repeated, projection: .full(f.decoded(repeated)), preferredActiveWorkspaceID: retained.id,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                XCTAssertEqual(manager.activeWorkspaceID, retained.id)
                XCTAssertEqual(manager.workspace(withID: retained.id), retained)
                let preservedBaseline = manager.debugDomainAuthorityBaseline(for: retained.id)
                XCTAssertEqual(preservedBaseline.revisions, baseline.revisions)
                XCTAssertEqual(preservedBaseline.digest, baseline.digest)
                XCTAssertEqual(preservedBaseline.health, baseline.health)
                XCTAssertEqual(manager.workspaceFileURL(for: retained), base.workspaces.first { $0.document.workspaceID == retained.id }?.document.fileURL)

                // Same decoded records/digests, but the unavailable ID is now genuinely absent.
                let absent = f.catalog(
                    repeated, sequence: repeated.publicationSequence + 1, catalogRevision: repeated.catalogRevision + 1
                )
                XCTAssertEqual(manager.applyDomainWorkspaceCatalog(
                    absent, projection: .metadata(baselineGeneration: manager.domainCatalogReconciliationGeneration),
                    preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).rejection, .fullProjectionRequired, "changed unknown membership must not take the metadata fast path")

                // Another unavailable member must not hide the active member's genuine removal.
                let removed = f.catalog(
                    base, sequence: repeated.publicationSequence + 1, catalogRevision: repeated.catalogRevision + 1,
                    dropping: [retained.id, Fixture.requestedID], unavailable: [Fixture.requestedID]
                )
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    removed, projection: .full(f.decoded(removed)), preferredActiveWorkspaceID: retained.id,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                XCTAssertNil(manager.workspace(withID: retained.id))
                XCTAssertNil(manager.activeWorkspaceID)
                XCTAssertEqual(repairBaselines[retained.id], .absent)
                XCTAssertNil(manager.debugDomainAuthorityBaseline(for: retained.id).revisions)
                XCTAssertNotNil(manager.workspace(withID: Fixture.requestedID), "only the still-authoritative unknown member is retained")
                let completeRemoval = f.catalog(
                    base, sequence: removed.publicationSequence + 1, catalogRevision: removed.catalogRevision + 1,
                    dropping: [retained.id]
                )
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    completeRemoval, projection: .full(f.decoded(completeRemoval)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                guard case let .ready(rows, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("complete removal must repair the degraded chooser")
                }
                XCTAssertFalse(rows.workspaces.contains { $0.id == retained.id })
            }
        }

        func testInventoryRefreshPreservesUnknownRestoreClassificationUntilDecodeRecovers() async throws {
            for initiallyPending in [true, false] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12051)
                    let base = await client.snapshot()
                    let record = try XCTUnwrap(base.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                    var working = try XCTUnwrap(f.decoded(base).first { $0.id == Fixture.aardvarkID })
                    working.currentPromptText = "Dirty working phase"
                    let outcome = try await client.replaceWorking(
                        working, fileURL: record.document.fileURL, expectedWorkspaceRevision: record.revisions.workingRevision
                    )
                    XCTAssertEqual(outcome.disposition, .applied)
                    let dirty = await client.snapshot()
                    XCTAssertNotNil(dirty.workspaces.first { $0.document.workspaceID == working.id }?.revisions.dirtyRevision)
                    var saved = working
                    saved.consolidatedIntoWorkspaceID = initiallyPending ? Fixture.requestedID : nil
                    try f.writeDocument(saved)
                    XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                        dirty, projection: .full(f.decoded(dirty)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                    ).receipt)
                    await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                    XCTAssertEqual(manager.pendingConsolidatedRestoreIDs.contains(working.id), initiallyPending)

                    // Opposite saved-phase evidence is stale while this member cannot decode.
                    saved.consolidatedIntoWorkspaceID = initiallyPending ? nil : Fixture.requestedID
                    try f.writeDocument(saved)
                    manager.setCatalogRecordDecodeFailureForTesting { id in
                        id == working.id ? NSError(domain: "InjectedMemberDecode", code: 1) : nil
                    }
                    let inventory = await manager.loadWorkspaceSnapshotFromDisk()
                    XCTAssertFalse(inventory.contains { $0.id == working.id }, "inventory remains a decoded authority view")
                    XCTAssertEqual(
                        manager.pendingConsolidatedRestoreIDs.contains(working.id),
                        initiallyPending,
                        "an inventory read must neither clear nor invent unknown restore classification"
                    )

                    manager.setCatalogRecordDecodeFailureForTesting(nil)
                    let recovered = await manager.loadWorkspaceSnapshotFromDisk()
                    XCTAssertTrue(recovered.contains { $0.id == working.id })
                    XCTAssertEqual(
                        manager.pendingConsolidatedRestoreIDs.contains(working.id),
                        !initiallyPending,
                        "decoded recovery can classify the current saved phase again"
                    )
                }
            }
        }

        func testIncompleteFullKeepsUnacceptedImportFenceUntilCompleteReconciliation() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let base = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(base)
                XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(
                    base, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).receipt)
                var imported = models
                let index = try XCTUnwrap(imported.firstIndex { $0.id == Fixture.aardvarkID })
                imported[index].currentPromptText = "Unaccepted imported prompt"
                manager.replaceWorkspacesFromUnacceptedImport(imported)
                let unknown = f.catalog(
                    base,
                    sequence: base.publicationSequence,
                    catalogRevision: base.catalogRevision,
                    dropping: [Fixture.aardvarkID],
                    unavailable: [Fixture.aardvarkID]
                )
                let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                    unknown, projection: .full(f.decoded(unknown)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).receipt)
                XCTAssertEqual(manager.workspace(withID: Fixture.aardvarkID), imported[index])
                XCTAssertTrue(manager.requiresFullCatalogReconciliation)
                XCTAssertFalse(manager.admitsDomainSelfEcho(baselineGeneration: receipt.reconciliationGeneration))
                XCTAssertEqual(manager.applyDomainWorkspaceCatalog(
                    unknown, projection: .metadata(baselineGeneration: receipt.reconciliationGeneration),
                    preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).rejection, .fullProjectionRequired, "even the current generation cannot certify unresolved imported state")
                let complete = try XCTUnwrap(manager.applyDomainWorkspaceCatalog(
                    base, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                ).receipt)
                XCTAssertFalse(manager.requiresFullCatalogReconciliation)
                XCTAssertEqual(manager.workspace(withID: Fixture.aardvarkID), models[index])
                XCTAssertTrue(manager.admitsDomainSelfEcho(baselineGeneration: complete.reconciliationGeneration))
            }
        }

        /// Two real dirty authority members ensure the bulk read suspends even when A is unknown.
        func testAgentDeepLinkDepartureDoesNotSaveUntouchedStartupDefault() async throws {
            let agentTabs = (0 ..< 2).map { ComposeTabState(name: "Agent \($0)", activeAgentSessionID: UUID()) }
            var target = Fixture.model(id: Fixture.requestedID, name: "Link target")
            target.composeTabs = agentTabs
            target.activeComposeTabID = agentTabs[0].id
            let defaultWorkspace = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)
            let chats = (0 ..< 30).map { index in
                var row = Fixture.model(id: UUID(), name: "Saved \(index)")
                row.composeTabs = (0 ..< 10).map { ComposeTabState(name: "Chat \($0)", activeChatSessionID: UUID()) }
                row.activeComposeTabID = row.composeTabs[0].id
                return row
            }
            let seeds = [defaultWorkspace, target] + chats
            try await Fixture.run(seeds: seeds) { f in
                let initial = await f.runtime.workspaceStore.snapshot()
                let targetRecord = try XCTUnwrap(initial.workspaces.first { $0.document.workspaceID == target.id })
                var located = try JSONDecoder().decode(WorkspaceModel.self, from: targetRecord.document.documentBytes)
                located.customStoragePath = targetRecord.document.fileURL.deletingLastPathComponent()
                let seedClient = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -11800)
                let seedSave = try await seedClient.save(
                    located, fileURL: targetRecord.document.fileURL,
                    expectedWorkspaceRevision: targetRecord.revisions.workingRevision,
                    expectedContentDigest: targetRecord.document.contentDigest
                )
                XCTAssertEqual(seedSave.disposition, .applied)
                for tab in agentTabs {
                    let payload = try AgentSession(
                        id: XCTUnwrap(tab.activeAgentSessionID), workspaceID: target.id,
                        composeTabID: tab.id, name: tab.name, agentKind: AgentProviderKind.claudeCode.rawValue
                    )
                    _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: located)
                }

                let peers = (0 ..< 36).map { _ in f.makeManager() }
                let peerBridges = peers.enumerated().map { index, peer in
                    DomainWorkspacePresentationBridge(
                        workspaceManager: peer, client: .init(store: f.runtime.workspaceStore, windowID: -11900 - index)
                    )
                }
                let observers = peerBridges.map { DomainWorkspaceProjectionObserver(bridge: $0) }
                peerBridges.forEach { $0.start() }
                @MainActor func joinPeers() async {
                    peerBridges.forEach { $0.stop() }
                    for bridge in peerBridges {
                        await bridge.stopAndJoinForTesting()
                    }
                    for peer in peers {
                        await peer.debugDrainScheduledSaves()
                    }
                }

                @MainActor func catchUpPeers(through sequence: UInt64) async throws {
                    for observer in observers {
                        let checkpoint = await observer.waitForProjection(
                            afterGeneration: 0, through: sequence, requireCatalogApplication: true, timeout: .seconds(15)
                        )
                        _ = try XCTUnwrap(checkpoint, "peer did not converge through \(sequence)")
                    }
                }
                @MainActor func peerGenerations() -> UInt64 {
                    peerBridges.reduce(0) { $0 + $1.projectionObservationStateForTesting.generation }
                }
                do {
                    let baseline = await f.runtime.workspaceStore.snapshot()
                    try await catchUpPeers(through: baseline.publicationSequence)
                    var peerPublishes = 0
                    let peerSubscriptions = peers.map { peer in
                        peer.events.workspacesChanges.dropFirst().sink { _ in peerPublishes += 1 }
                    }
                    defer { peerSubscriptions.forEach { $0.cancel() } }
                    let clock = ContinuousClock()
                    let start = clock.now
                    let coldPeerGenerations = peerGenerations()
                    let owner = f.makeWindow()
                    let manager = owner.workspaceManager
                    // Exclude independent timer ticks, not explicit route or tab-switch saves.
                    manager.pollTimerWindowCountOverrideForTesting = 2
                    var ownerPublishes = 0
                    let ownerSubscription = manager.events.workspacesChanges.dropFirst().sink { _ in ownerPublishes += 1 }
                    defer { ownerSubscription.cancel() }
                    await manager.awaitInitialized()
                    await manager.debugDrainScheduledSaves()
                    let cold = await f.runtime.workspaceStore.snapshot()
                    try await catchUpPeers(through: cold.publicationSequence)
                    let coldOwner = try await f.awaitCaughtUpWithCatalogBaseline(owner)
                    let coldSaves = seeds.reduce(0) { $0 + manager.workspaceSaveDiagnosticsForTesting(workspaceID: $1.id).attemptCount }
                    print("LINK_OPEN_BASELINE phase=initialWindow saveAttempts=\(coldSaves) ownerProjection=\(coldOwner.generation) peerProjection=\(peerGenerations() - coldPeerGenerations) ownerPublishes=\(ownerPublishes) peerPublishes=\(peerPublishes) authorityEvents=\(cold.publicationSequence - baseline.publicationSequence) elapsed=\(start.duration(to: clock.now))")
                    XCTAssertNil(manager.activeWorkspaceID)

                    @MainActor func activate(_ tab: ComposeTabState) async throws {
                        let workspace = try XCTUnwrap(manager.activeWorkspace)
                        let sessionID = try XCTUnwrap(tab.activeAgentSessionID)
                        let result = await owner.agentModeViewModel.activateRoutedAgentSession(
                            tabID: tab.id, sessionID: sessionID, workspace: workspace
                        )
                        XCTAssertEqual(result, .ready)
                    }

                    @MainActor func measure(
                        _ phase: String, sample: Int, _ operation: () async throws -> Void
                    ) async throws -> DomainWorkspaceCatalogSnapshot {
                        let prior = await f.runtime.workspaceStore.snapshot()
                        let beforeOwnerGeneration = f.projectionState(for: owner).generation
                        let beforePeerGeneration = peerGenerations()
                        let beforeOwnerPublishes = ownerPublishes
                        let beforePeerPublishes = peerPublishes
                        manager.resetWorkspaceSaveDiagnosticsForTesting()
                        let started = clock.now
                        try await operation()
                        let operationElapsed = started.duration(to: clock.now)
                        await manager.debugDrainScheduledSaves()
                        let after = await f.runtime.workspaceStore.snapshot()
                        try await catchUpPeers(through: after.publicationSequence)
                        let ownerCheckpoint = try await f.awaitCaughtUpWithCatalogBaseline(owner)
                        let settledElapsed = started.duration(to: clock.now)
                        let saves = seeds.reduce(0) { $0 + manager.workspaceSaveDiagnosticsForTesting(workspaceID: $1.id).attemptCount }
                        let peerProjection = peerGenerations() - beforePeerGeneration
                        let events = after.publicationSequence - prior.publicationSequence
                        let ownerPublication = ownerPublishes - beforeOwnerPublishes
                        let peerPublication = peerPublishes - beforePeerPublishes
                        let defaults = manager.workspaceSaveDiagnosticsForTesting(workspaceID: defaultWorkspace.id)
                        print("LINK_OPEN_BASELINE phase=\(phase) sample=\(sample) saveAttempts=\(saves) defaultSaves=\(defaults.attemptCount) defaultCapturePublishes=\(defaults.capturePublicationCount) ownerProjection=\(ownerCheckpoint.generation - beforeOwnerGeneration) peerProjection=\(peerProjection) ownerPublishes=\(ownerPublication) peerPublishes=\(peerPublication) authorityEvents=\(events) operation=\(operationElapsed) settled=\(settledElapsed)")
                        XCTAssertLessThan(settledElapsed, .seconds(15), "offscreen fixture budget, not a UI latency target")
                        if phase == "sameTab" || phase == "defaultToSaved" {
                            XCTAssertEqual(saves, 0)
                            XCTAssertEqual(ownerCheckpoint.generation, beforeOwnerGeneration)
                            XCTAssertEqual(events, 0)
                            XCTAssertEqual(peerProjection, 0)
                            XCTAssertEqual(peerPublication, 0)
                            if phase == "sameTab" { XCTAssertEqual(ownerPublication, 0) }
                        } else if phase == "crossTab" {
                            XCTAssertGreaterThan(saves, 0)
                            XCTAssertGreaterThanOrEqual(peerProjection, UInt64(peers.count))
                        }
                        return after
                    }

                    // The real WindowState entry point would activate AppKit even without an NSWindow.
                    // Run its production model calls in order, without the focus or URL side effects.
                    _ = try await measure("defaultToSaved", sample: 1) {
                        let destination = try XCTUnwrap(manager.workspace(withID: target.id))
                        let result = await owner.requestAgentDeepLinkWorkspaceSwitch(to: destination)
                        XCTAssertTrue(result.didSwitch)
                        try await activate(agentTabs[0])
                        try await activate(agentTabs[0])
                    }
                    for sample in 1 ... 4 {
                        let from = agentTabs[(sample - 1) % 2]
                        let to = agentTabs[sample % 2]
                        _ = try await measure("sameTab", sample: sample) {
                            XCTAssertEqual(owner.promptManager.activeComposeTabID, from.id)
                            try await activate(from)
                            try await activate(from)
                        }
                        let committed = try await measure("crossTab", sample: sample) {
                            try await activate(to)
                            await owner.promptManager.switchComposeTab(to.id)
                            XCTAssertEqual(owner.promptManager.activeComposeTabID, to.id)
                            try await activate(to)
                        }
                        let record = try XCTUnwrap(committed.workspaces.first { $0.document.workspaceID == target.id })
                        let durable = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: record.document.fileURL))
                        XCTAssertNil(record.revisions.dirtyRevision)
                        XCTAssertEqual(durable.activeComposeTabID, to.id, "a real selection change must persist")
                    }
                } catch {
                    await joinPeers()
                    throw error
                }
                await joinPeers()
            }
        }

        func testAgentDeepLinkDepartureSavesActiveDraftFlushedByBeforeSaveListener() async throws {
            try await Fixture.run { f in
                let owner = f.makeWindow()
                let peer = f.makeWindow()
                for window in [owner, peer] {
                    await window.workspaceManager.awaitInitialized()
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                }
                let manager = owner.workspaceManager
                let origin = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                let openedOrigin = await manager.requestWorkspaceSwitch(to: origin, silent: true)
                XCTAssertTrue(openedOrigin.didSwitch)
                XCTAssertEqual(manager.activeWorkspaceID, Fixture.aardvarkID)
                try await f.awaitCaughtUpWithCatalogBaseline(peer)
                let draft = "Edited active workspace draft"
                let listener = manager.addBeforeSaveListener { workspace in
                    if workspace.id == Fixture.aardvarkID { owner.promptManager.promptText = draft }
                }
                defer { manager.removeBeforeSaveListener(listener) }
                let before = f.projectionState(for: peer).generation
                var observedDrafts: [String] = []
                let subscription = peer.workspaceManager.events.workspacesChanges.dropFirst().sink { workspaces in
                    if let text = workspaces.first(where: { $0.id == Fixture.aardvarkID })?.composeTabs.first?.promptText {
                        observedDrafts.append(text)
                    }
                }
                defer { subscription.cancel() }
                let target = try XCTUnwrap(manager.workspace(withID: Fixture.requestedID))
                let result = await owner.requestAgentDeepLinkWorkspaceSwitch(to: target)
                XCTAssertTrue(result.didSwitch)
                let projected = try await f.awaitCaughtUpWithCatalogBaseline(peer)
                XCTAssertGreaterThan(projected.generation, before)
                XCTAssertTrue(observedDrafts.contains(draft))
                let saved = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: f.workspaceURL(for: XCTUnwrap(peer.workspaceManager.workspace(withID: Fixture.aardvarkID)))))
                XCTAssertEqual(saved.composeTabs.first?.promptText, draft)
            }
        }

        private func prepareRestoreClassificationRace(
            _ f: Fixture,
            manager: WorkspaceManagerViewModel,
            initiallyPending: Bool
        ) async throws -> (DomainWorkspaceCatalogSnapshot, WorkspaceModel) {
            let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12052)
            let base = await client.snapshot()
            manager.workspaces = try f.decoded(base)
            manager.activeWorkspace = manager.workspace(withID: Fixture.defaultID)
            var target: WorkspaceModel?
            for id in [Fixture.aardvarkID, Fixture.requestedID] {
                let record = try XCTUnwrap(base.workspaces.first { $0.document.workspaceID == id })
                var working = try XCTUnwrap(f.decoded(base).first { $0.id == id })
                working.currentPromptText = "Dirty race working phase"
                let outcome = try await client.replaceWorking(
                    working, fileURL: record.document.fileURL, expectedWorkspaceRevision: record.revisions.workingRevision
                )
                XCTAssertEqual(outcome.disposition, .applied)
                var saved = working
                saved.consolidatedIntoWorkspaceID = id == Fixture.aardvarkID && initiallyPending ? Fixture.requestedID : nil
                try f.writeDocument(saved)
                if id == Fixture.aardvarkID { target = working }
            }
            let dirty = await client.snapshot()
            XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                dirty, projection: .full(f.decoded(dirty)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
            ).receipt)
            await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
            XCTAssertEqual(manager.pendingConsolidatedRestoreIDs.contains(Fixture.aardvarkID), initiallyPending)
            manager.activeWorkspace = manager.workspace(withID: Fixture.aardvarkID)
            return try (dirty, XCTUnwrap(target))
        }

        func testInventoryReclassifiesOnceAfterScopedSupersessionWithoutSpinning() async throws {
            for missingScopedRecord in [false, true] {
                // Zero completes; two supersedes the retry; three holds unfinished scoped work.
                for supersessions in 0 ... 3 where supersessions != 3 || !missingScopedRecord {
                    try await Fixture.run { f in
                        let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                        let previousWindows = WindowStatesManager.shared.allWindows
                        WindowStatesManager.shared.allWindows = [window]
                        defer { WindowStatesManager.shared.allWindows = previousWindows }
                        let service = WindowRoutingService(windowStates: .shared, networkMgr: .shared)
                        await service.prepareDomainTools()
                        let tools = await service.tools
                        let list = try XCTUnwrap(tools.first { $0.name == "manage_workspaces" })
                        let invocation = ToolInvocationContext.trustedLocal(
                            toolName: "manage_workspaces", metadata: MCPRequestMetadata(connectionID: UUID(), clientName: "Inventory fixture", windowID: window.windowID)
                        )
                        let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: window.windowID)
                        let clean = await client.snapshot()
                        let models = try f.decoded(clean)
                        XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(
                            clean, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                        ).receipt)
                        await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                        let aRecord = try XCTUnwrap(clean.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                        var a = try XCTUnwrap(models.first { $0.id == Fixture.aardvarkID })
                        a.currentPromptText = "Scoped A newly dirty"
                        let aOutcome = try await client.replaceWorking(
                            a, fileURL: aRecord.document.fileURL, expectedWorkspaceRevision: aRecord.revisions.workingRevision
                        )
                        XCTAssertEqual(aOutcome.disposition, .applied)
                        var savedA = a
                        if supersessions == 3 { savedA.consolidatedIntoWorkspaceID = Fixture.requestedID }
                        try f.writeDocument(savedA)
                        let bRecord = try XCTUnwrap(clean.workspaces.first { $0.document.workspaceID == Fixture.requestedID })
                        var b = try XCTUnwrap(models.first { $0.id == Fixture.requestedID })
                        b.currentPromptText = "B newly dirty, saved phase still marked"
                        let bOutcome = try await client.replaceWorking(
                            b, fileURL: bRecord.document.fileURL, expectedWorkspaceRevision: bRecord.revisions.workingRevision
                        )
                        XCTAssertEqual(bOutcome.disposition, .applied)
                        var savedB = b
                        savedB.consolidatedIntoWorkspaceID = Fixture.aardvarkID
                        try f.writeDocument(savedB)
                        if missingScopedRecord {
                            // Delete before inventory captures its snapshot: scoped unowned A
                            // supersedes at the SAME sequence, rather than testing stale retry refusal.
                            let current = await client.snapshot()
                            let record = try XCTUnwrap(current.workspaces.first { $0.document.workspaceID == a.id })
                            let deleted = await client.delete(
                                workspaceID: a.id, expectedCatalogRevision: current.catalogRevision,
                                expectedWorkspaceRevision: record.revisions.workingRevision
                            )
                            XCTAssertEqual(deleted.disposition, .applied)
                        }
                        XCTAssertFalse(manager.pendingConsolidatedRestoreIDs.contains(b.id))
                        manager.activeWorkspace = manager.workspace(withID: Fixture.defaultID)
                        let entered = Signal("first inventory classification gated")
                        let retryOrFinished = Signal("retry entered or inventory returned")
                        let scopedEntered = Signal("scoped classification still unfinished")
                        let scopedGate = f.makeGate()
                        var unfinishedScoped: Task<Void, Never>?
                        let firstGate = f.makeGate()
                        let retryGate = f.makeGate()
                        var bulkReads = 0
                        manager.beforeAuthorityRestoreSavedReadForTesting = { id in
                            if id == a.id, supersessions == 3 {
                                await scopedGate.wait { scopedEntered.fire() }
                            }
                            guard id == nil else { return }
                            bulkReads += 1
                            if bulkReads == 1, supersessions > 0 {
                                await firstGate.wait { entered.fire() }
                            } else if bulkReads == 2, supersessions == 2 {
                                await retryGate.wait { retryOrFinished.fire() }
                            }
                        }
                        defer { manager.beforeAuthorityRestoreSavedReadForTesting = nil }
                        let inventory = f.startOwned { () -> [String: Any]? in
                            defer { retryOrFinished.fire() }
                            do {
                                let result = try await MCPInvocationContextBridge.withInvocation(invocation) {
                                    try await list(["action": .string("list")])
                                }
                                return try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any]
                            } catch {
                                XCTFail("bounded retry preserves the existing successful inventory response: \(error)")
                                return nil
                            }
                        }
                        if supersessions > 0 {
                            try await f.wait(entered)
                            if !missingScopedRecord, supersessions != 3 {
                                manager.setCatalogRecordDecodeFailureForTesting { $0 == a.id ? InjectedDecodeFailure() : nil }
                            }
                            if supersessions == 3 {
                                unfinishedScoped = f.startOwned {
                                    let scoped = await manager.requestWorkspaceSwitch(to: a, saveState: false)
                                    XCTAssertFalse(scoped.didSwitch)
                                }
                                try await f.wait(scopedEntered)
                            } else {
                                let scoped = await manager.requestWorkspaceSwitch(to: a, saveState: false)
                                XCTAssertFalse(scoped.didSwitch)
                            }
                            firstGate.release()
                            if supersessions == 2 {
                                // On the broken implementation inventory finishes instead of
                                // entering a retry; either signal makes this test finite and red.
                                try await f.wait(retryOrFinished)
                                if bulkReads == 2 {
                                    let secondScoped = await manager.requestWorkspaceSwitch(to: a, saveState: false)
                                    XCTAssertFalse(secondScoped.didSwitch)
                                }
                                retryGate.release()
                            }
                        }
                        let inventoryResponse = await inventory.value
                        let response = try XCTUnwrap(inventoryResponse)
                        XCTAssertEqual(response["status"] as? String, "ok")
                        let rows = try XCTUnwrap(response["workspaces"] as? [[String: Any]])
                        let exposesB = rows.contains { ($0["id"] as? String)?.lowercased() == b.id.uuidString.lowercased() }
                        let completed = supersessions < 2
                        XCTAssertEqual(exposesB, !completed, "visible inventory (missing=\(missingScopedRecord), supersessions=\(supersessions))")
                        XCTAssertEqual(manager.pendingConsolidatedRestoreIDs.contains(b.id), completed)
                        XCTAssertEqual(bulkReads, supersessions == 0 || supersessions == 3 ? 1 : 2, "exactly one retry, never a third attempt")
                        let deleteInventory = WindowRoutingService.workspaceInventoryModels(
                            [b], authorityIncompleteWorkspaceIDs: manager.pendingConsolidatedRestoreIDs, includeHidden: true
                        )
                        if completed {
                            XCTAssertThrowsError(try WindowRoutingService.test_resolveWorkspaceReference(
                                b.name, workspaces: deleteInventory, includeHiddenForName: false, action: "delete"
                            )) { error in
                                XCTAssertTrue(String(describing: error).contains("hidden"))
                            }
                        } else {
                            XCTAssertEqual(try WindowRoutingService.test_resolveWorkspaceReference(
                                b.name, workspaces: deleteInventory, includeHiddenForName: false, action: "delete"
                            ).id, b.id, "refusal or second supersession intentionally preserves today's fallback behavior")
                        }
                        if let unfinishedScoped {
                            // Inventory returned without waiting for or revoking the scoped owner.
                            XCTAssertFalse(manager.pendingConsolidatedRestoreIDs.contains(a.id))
                            scopedGate.release()
                            await unfinishedScoped.value
                            XCTAssertTrue(manager.pendingConsolidatedRestoreIDs.contains(a.id), "unfinished scoped result still owns its publication")
                        }
                    }
                }
            }
        }

        func testSameSequenceScopedRecoveryCannotBeOverwrittenByBulkClassification() async throws {
            for inventoryPath in [false, true] {
                for initiallyPending in [false, true] {
                    try await Fixture.run { f in
                        let manager = f.makeManager()
                        let (dirty, target) = try await prepareRestoreClassificationRace(f, manager: manager, initiallyPending: initiallyPending)
                        let unknown = f.catalog(
                            dirty,
                            sequence: dirty.publicationSequence,
                            catalogRevision: dirty.catalogRevision,
                            dropping: [target.id],
                            unavailable: [target.id]
                        )
                        if inventoryPath {
                            XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                                unknown, projection: .full(f.decoded(unknown)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                            ).receipt)
                            await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                            manager.setCatalogRecordDecodeFailureForTesting { $0 == target.id ? InjectedDecodeFailure() : nil }
                        }
                        let entered = Signal("bulk saved-phase read captured same-sequence unknown")
                        let gate = f.makeGate()
                        manager.beforeAuthorityRestoreSavedReadForTesting = { id in
                            if id == nil { await gate.wait { entered.fire() } }
                        }
                        defer { manager.beforeAuthorityRestoreSavedReadForTesting = nil }
                        let operation: Task<Void, Never>
                        if inventoryPath {
                            operation = f.startOwned { _ = await manager.loadWorkspaceSnapshotFromDisk() }
                        } else {
                            XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                                unknown, projection: .full(f.decoded(unknown)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                            ).receipt)
                            let joining = Signal("join captured scheduled classifier")
                            operation = f.startOwned {
                                joining.fire()
                                await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                            }
                            try await f.wait(joining)
                        }
                        try await f.wait(entered)
                        var saved = target
                        saved.consolidatedIntoWorkspaceID = initiallyPending ? nil : Fixture.requestedID
                        try f.writeDocument(saved)
                        manager.setCatalogRecordDecodeFailureForTesting(nil)
                        manager.activeWorkspace = manager.workspace(withID: target.id)
                        let result = await manager.requestWorkspaceSwitch(to: target, saveState: false)
                        XCTAssertFalse(result.didSwitch, "already-active or restore-blocked, without activation side effects")
                        XCTAssertEqual(manager.pendingConsolidatedRestoreIDs.contains(target.id), !initiallyPending)
                        gate.release()
                        await operation.value
                        XCTAssertEqual(
                            manager.pendingConsolidatedRestoreIDs.contains(target.id),
                            !initiallyPending,
                            "older bulk must not resurrect or erase the same-sequence scoped result (inventory=\(inventoryPath))"
                        )
                    }
                }
            }
        }

        func testSameSequenceUnknownAcceptanceRevokesAwaitedAvailableClassification() async throws {
            for initiallyPending in [false, true] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let (dirty, target) = try await prepareRestoreClassificationRace(f, manager: manager, initiallyPending: initiallyPending)
                    var saved = target
                    saved.consolidatedIntoWorkspaceID = initiallyPending ? nil : Fixture.requestedID
                    try f.writeDocument(saved)
                    let entered = Signal("inventory captured available candidate")
                    let gate = f.makeGate()
                    var holdFirst = true
                    manager.beforeAuthorityRestoreSavedReadForTesting = { id in
                        if id == nil, holdFirst {
                            holdFirst = false
                            await gate.wait { entered.fire() }
                        }
                    }
                    defer { manager.beforeAuthorityRestoreSavedReadForTesting = nil }
                    let inventory = f.startOwned { _ = await manager.loadWorkspaceSnapshotFromDisk() }
                    try await f.wait(entered)
                    let unknown = f.catalog(
                        dirty,
                        sequence: dirty.publicationSequence,
                        catalogRevision: dirty.catalogRevision,
                        dropping: [target.id],
                        unavailable: [target.id]
                    )
                    XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                        unknown, projection: .full(f.decoded(unknown)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                    ).receipt)
                    await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                    XCTAssertEqual(manager.pendingConsolidatedRestoreIDs.contains(target.id), initiallyPending)
                    gate.release()
                    await inventory.value
                    XCTAssertEqual(
                        manager.pendingConsolidatedRestoreIDs.contains(target.id),
                        initiallyPending,
                        "a superseded inventory read cannot publish stale saved evidence for a now-unknown member"
                    )
                }
            }
        }

        func testSameSequenceBulkAcceptanceRevokesScopedSavedClassification() async throws {
            for initiallyPending in [false, true] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let (dirty, target) = try await prepareRestoreClassificationRace(f, manager: manager, initiallyPending: initiallyPending)
                    var saved = target
                    saved.consolidatedIntoWorkspaceID = initiallyPending ? nil : Fixture.requestedID
                    try f.writeDocument(saved)
                    let entered = Signal("scoped saved-phase read captured available candidate")
                    let gate = f.makeGate()
                    manager.beforeAuthorityRestoreSavedReadForTesting = { id in
                        if id == target.id { await gate.wait { entered.fire() } }
                    }
                    defer { manager.beforeAuthorityRestoreSavedReadForTesting = nil }
                    let scoped = f.startOwned { await manager.requestWorkspaceSwitch(to: target, saveState: false) }
                    try await f.wait(entered)
                    let unknown = f.catalog(
                        dirty,
                        sequence: dirty.publicationSequence,
                        catalogRevision: dirty.catalogRevision,
                        dropping: [target.id],
                        unavailable: [target.id]
                    )
                    XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                        unknown, projection: .full(f.decoded(unknown)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                    ).receipt)
                    await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                    XCTAssertEqual(manager.pendingConsolidatedRestoreIDs.contains(target.id), initiallyPending)
                    manager.activeWorkspace = manager.workspace(withID: target.id)
                    gate.release()
                    let result = await scoped.value
                    XCTAssertFalse(result.didSwitch)
                    XCTAssertEqual(
                        manager.pendingConsolidatedRestoreIDs.contains(target.id),
                        initiallyPending,
                        "new accepted unknown evidence revokes an older same-sequence scoped saved read"
                    )
                }
            }
        }

        func testScopedUnknownResultRevokesOlderBulkSavedClassification() async throws {
            for inventoryPath in [false, true] {
                for missingRecord in [false, true] {
                    for initiallyPending in [false, true] {
                        try await Fixture.run { f in
                            let manager = f.makeManager()
                            let (dirty, target) = try await prepareRestoreClassificationRace(f, manager: manager, initiallyPending: initiallyPending)
                            let entered = Signal("bulk captured available target before scoped unknown result")
                            let gate = f.makeGate()
                            manager.beforeAuthorityRestoreSavedReadForTesting = { id in
                                if id == nil { await gate.wait { entered.fire() } }
                            }
                            defer { manager.beforeAuthorityRestoreSavedReadForTesting = nil }
                            let operation: Task<Void, Never>
                            if inventoryPath {
                                operation = f.startOwned { _ = await manager.loadWorkspaceSnapshotFromDisk() }
                            } else {
                                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                                    dirty, projection: .full(f.decoded(dirty)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                                ).receipt)
                                let joining = Signal("joined older scheduled classifier")
                                operation = f.startOwned {
                                    joining.fire()
                                    await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
                                }
                                try await f.wait(joining)
                            }
                            try await f.wait(entered)
                            var saved = target
                            saved.consolidatedIntoWorkspaceID = initiallyPending ? nil : Fixture.requestedID
                            try f.writeDocument(saved)
                            if missingRecord {
                                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12053)
                                let record = try XCTUnwrap(dirty.workspaces.first { $0.document.workspaceID == target.id })
                                let outcome = await client.delete(
                                    workspaceID: target.id,
                                    expectedCatalogRevision: dirty.catalogRevision,
                                    expectedWorkspaceRevision: record.revisions.workingRevision
                                )
                                XCTAssertEqual(outcome.disposition, .applied)
                                // Deletion removes the saved file. Recreate stale saved bytes so an
                                // obsolete bulk attempt can discriminate both guard directions.
                                try f.writeDocument(saved)
                            } else {
                                manager.setCatalogRecordDecodeFailureForTesting { $0 == target.id ? InjectedDecodeFailure() : nil }
                            }
                            manager.activeWorkspace = manager.workspace(withID: target.id)
                            let result = await manager.requestWorkspaceSwitch(to: target, saveState: false)
                            XCTAssertFalse(result.didSwitch)
                            XCTAssertEqual(manager.pendingConsolidatedRestoreIDs.contains(target.id), initiallyPending)
                            gate.release()
                            await operation.value
                            XCTAssertEqual(
                                manager.pendingConsolidatedRestoreIDs.contains(target.id),
                                initiallyPending,
                                "unknown scoped evidence revokes older bulk (inventory=\(inventoryPath), missing=\(missingRecord))"
                            )
                        }
                    }
                }
            }
        }

        func testRetainedUnavailableMemberReregistersScopedReadAfterCanonicalTransition() async throws {
            for metadataOnly in [false, true] {
                for pendingRegistration in [false, true] {
                    try await Fixture.run { f in
                        let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                        let previousWindows = WindowStatesManager.shared.allWindows
                        WindowStatesManager.shared.allWindows = [window]
                        defer { WindowStatesManager.shared.allWindows = previousWindows }
                        let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: window.windowID)
                        let base = await client.snapshot()
                        XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                            base, projection: .full(f.decoded(base)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                        ).receipt)
                        manager.activeWorkspace = manager.workspace(withID: Fixture.aardvarkID)
                        let retained = try XCTUnwrap(manager.activeWorkspace)
                        // Establish the retained/unknown membership before registering D1. A
                        // subsequent unchanged membership can legitimately use the metadata path.
                        let initiallyUnavailable = f.catalog(
                            base, sequence: base.publicationSequence, catalogRevision: base.catalogRevision,
                            dropping: [retained.id], unavailable: [retained.id]
                        )
                        XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                            initiallyUnavailable, projection: .full(f.decoded(initiallyUnavailable)),
                            preferredActiveWorkspaceID: retained.id, rootMapPolicy: .snapshotMetadata
                        ).receipt)
                        let tabID = try XCTUnwrap(retained.activeComposeTabID)
                        let invocation = ToolInvocationContext.trustedLocal(
                            toolName: "workspace_context",
                            metadata: MCPRequestMetadata(
                                connectionID: UUID(), clientName: "Retained read fixture", windowID: window.windowID,
                                tabContextHint: MCPTabContextHint(tabID: tabID, workspaceID: retained.id, windowID: window.windowID)
                            )
                        )
                        let firstRead = try await window.mcpServer.resolveDomainReadContext(
                            route: window.mcpServer.routeResources,
                            toolName: "workspace_context",
                            requirement: .workspaceRequired,
                            invocationContext: invocation
                        )
                        window.mcpServer.releaseDomainReadAppExecutionContext(for: firstRead)
                        XCTAssertTrue(manager.debugDomainReadRegistrationStateExistsForWorkspace(retained.id))
                        var pending: WorkspaceManagerViewModel.DomainReadRegistrationToken?
                        if pendingRegistration {
                            manager.invalidateDomainReadRegistration(for: retained.id)
                            pending = manager.domainReadRegistrationToken(for: retained, fileURL: manager.workspaceFileURL(for: retained))
                            XCTAssertNotNil(pending)
                            _ = try await client.registerForRead(retained, fileURL: manager.workspaceFileURL(for: retained))
                        }
                        let original = try XCTUnwrap(base.workspaces.first { $0.document.workspaceID == retained.id })
                        var changed = retained
                        changed.currentPromptText = "Canonical D2 is not the retained window D1"
                        changed.composeTabs[0].name = "Canonical D2 context"
                        let outcome = try await client.replaceWorking(
                            changed, fileURL: original.document.fileURL, expectedWorkspaceRevision: original.revisions.workingRevision
                        )
                        XCTAssertEqual(outcome.disposition, .applied)
                        let beforeProjectionSnapshot = await client.workspaceSnapshot(retained.id)
                        let beforeProjectionRead = try XCTUnwrap(beforeProjectionSnapshot)
                        XCTAssertEqual(try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                            documentBytes: beforeProjectionRead.document.documentBytes, fileURL: beforeProjectionRead.document.fileURL
                        ).currentPromptText, changed.currentPromptText, "canonical transition removed the existing D1 read overlay")
                        let canonical = await client.snapshot()
                        let unavailable = f.catalog(
                            canonical, sequence: canonical.publicationSequence, catalogRevision: canonical.catalogRevision,
                            dropping: [retained.id], unavailable: [retained.id]
                        )
                        XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                            unavailable, projection: metadataOnly ? .metadata(baselineGeneration: manager.domainCatalogReconciliationGeneration) : .full(f.decoded(unavailable)),
                            preferredActiveWorkspaceID: retained.id, rootMapPolicy: .snapshotMetadata
                        ).receipt)
                        XCTAssertEqual(manager.activeWorkspaceID, retained.id)
                        XCTAssertEqual(manager.activeWorkspace?.currentPromptText, retained.currentPromptText)
                        XCTAssertNotNil(manager.workspaceChooserPresentation.failure)
                        XCTAssertFalse(manager.debugDomainReadRegistrationStateExistsForWorkspace(retained.id))
                        if let pending { manager.confirmDomainReadRegistration(pending) }
                        XCTAssertFalse(manager.debugDomainReadRegistrationStateExistsForWorkspace(retained.id), "old pending token cannot re-confirm after projection invalidation")
                        let nextRead = try await window.mcpServer.resolveDomainReadContext(
                            route: window.mcpServer.routeResources,
                            toolName: "workspace_context",
                            requirement: .workspaceRequired,
                            invocationContext: invocation
                        )
                        defer { window.mcpServer.releaseDomainReadAppExecutionContext(for: nextRead) }
                        let handle = try XCTUnwrap(nextRead.handle)
                        let contextSnapshot = await f.runtime.contextStore.snapshot(handle.context)
                        XCTAssertEqual(contextSnapshot?.metadata.name, retained.composeTabs[0].name, "real scoped context read must match retained window D1")
                        let routedSnapshot = await f.runtime.contextStore.workspaceSnapshot(retained.id)
                        let readSnapshot = try XCTUnwrap(routedSnapshot)
                        XCTAssertEqual(
                            try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                                documentBytes: readSnapshot.document.documentBytes, fileURL: readSnapshot.document.fileURL
                            ).currentPromptText,
                            retained.currentPromptText,
                            "scoped read must represent retained D1, not canonical D2 (metadata=\(metadataOnly), pending=\(pendingRegistration))"
                        )
                        XCTAssertNil(manager.domainReadRegistrationToken(
                            for: retained, fileURL: manager.workspaceFileURL(for: retained)
                        ), "steady reads still reuse the newly confirmed registration")
                        let canonicalRead = await client.canonicalWorkspaceSnapshot(retained.id)
                        let durable = try XCTUnwrap(canonicalRead)
                        XCTAssertEqual(durable.document.contentDigest, beforeProjectionRead.document.contentDigest, "read registration must not mutate canonical D2")
                    }
                }
            }
        }

        func testScopedRestoreDecodeFailurePreservesGuardWithoutSavedRead() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let (_, target) = try await prepareRestoreClassificationRace(f, manager: manager, initiallyPending: true)
                try f.writeDocument(target)
                var savedReads = 0
                manager.beforeAuthorityRestoreSavedReadForTesting = { id in if id == target.id { savedReads += 1 } }
                defer { manager.beforeAuthorityRestoreSavedReadForTesting = nil }
                manager.setCatalogRecordDecodeFailureForTesting { $0 == target.id ? InjectedDecodeFailure() : nil }
                let blocked = await manager.requestWorkspaceSwitch(to: target, saveState: false)
                XCTAssertFalse(blocked.didSwitch)
                XCTAssertTrue(manager.pendingConsolidatedRestoreIDs.contains(target.id))
                XCTAssertEqual(savedReads, 0, "unknown working identity cannot authorize saved-phase evidence")
                manager.setCatalogRecordDecodeFailureForTesting(nil)
                _ = await manager.requestWorkspaceSwitch(to: target, saveState: false)
                XCTAssertFalse(manager.pendingConsolidatedRestoreIDs.contains(target.id))
                XCTAssertEqual(savedReads, 1)
            }
        }

        func testStartupUnavailableMembersWithoutAcceptedModelsDoNotInventRows() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                XCTAssertNil(manager.activeWorkspaceID)
                let base = await f.runtime.workspaceStore.snapshot()
                let unknownID = UUID()
                let unavailable = f.catalog(
                    base, sequence: base.publicationSequence + 1, catalogRevision: base.catalogRevision + 1,
                    dropping: [Fixture.aardvarkID], unavailable: [Fixture.aardvarkID, unknownID]
                )
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    unavailable, projection: .full(f.decoded(unavailable)), preferredActiveWorkspaceID: Fixture.aardvarkID,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                XCTAssertNil(manager.workspace(withID: Fixture.aardvarkID), "a disk row is not an accepted model")
                XCTAssertNil(manager.workspace(withID: unknownID))
                XCTAssertNil(manager.activeWorkspaceID, "unavailable startup target stays empty without inventing rows")
                let chooser = f.makeChooserRecorder(manager: manager)
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.orderedIDs, [Fixture.requestedID])
                    XCTAssertEqual(value.failure?.kind, .unavailableMembers([Fixture.aardvarkID, unknownID]))
                }
            }
        }

        func testCorruptWorkspaceFileAmongValidMembersKeepsAvailableChooserRows() async throws {
            try await Fixture.run(unavailableSeedIDs: [Fixture.aardvarkID], beforeRuntimeStart: { f in
                let url = f.workspaceURL(for: Fixture.standardSeeds[1])
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("{broken workspace".utf8).write(to: url, options: .atomic)
            }) { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(checkpoint.catalogReceipt?.completeness.failure?.kind, .unavailableMembers([Fixture.aardvarkID]))
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).orderedIDs, [Fixture.requestedID])
                XCTAssertEqual(try chooser.consume(.expanded(collection: .saved, searchText: "")).orderedIDs, [Fixture.requestedID])
                try f.writeSeedDocument(Fixture.aardvarkID)
                manager.retryWorkspaceChooser()
                await f.awaitCatalogRefresh(window)
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).orderedIDs, [Fixture.aardvarkID, Fixture.requestedID])
            }
        }

        func testAllModelDecodesFailAsIncompleteEmptyWithoutCreatingDefault() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                manager.setCatalogRecordDecodeFailureForTesting { _ in InjectedDecodeFailure() }
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(checkpoint.catalogReceipt?.completeness.failure?.kind, .unavailableMembers(Fixture.standardIDs))
                let value = try chooser.consume(.compact(maxRecent: 5))
                XCTAssertEqual(value.kind, .ready)
                XCTAssertEqual(value.orderedIDs, [])
                XCTAssertEqual(value.failure?.kind, .unavailableMembers(Fixture.standardIDs))
                let durable = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(Set(durable.workspaces.map(\.document.workspaceID)), Fixture.standardIDs)
            }
        }

        func testRetryAfterRepairReachesAcceptedMembershipAndRepeatedRequestsCoalesce() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                window.restartDomainWorkspaceProjectionForTesting()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                try await f.wait(events.resolution(through: snapshot.publicationSequence))
                let failure = try XCTUnwrap(manager.workspaceChooserPresentation.failure)

                manager.setCatalogRecordDecodeFailureForTesting(nil)
                manager.retryWorkspaceChooser()
                guard case let .ready(_, .failed(retrying)) = manager.workspaceChooserPresentation,
                      case let .retrying(retryID) = retrying.recovery
                else { return XCTFail("Retry must mark the failure retrying: \(manager.workspaceChooserPresentation)") }
                XCTAssertEqual(retrying.id, failure.id, "retrying keeps the failure identity")
                let consumed = try chooser.consume(.expanded(collection: .saved, searchText: ""))
                XCTAssertEqual(consumed.kind, .ready)
                XCTAssertEqual(consumed.orderedIDs, [Fixture.requestedID])
                XCTAssertEqual(consumed.recovery, .retrying(retryID))
                manager.retryWorkspaceChooser()
                XCTAssertEqual(manager.workspaceChooserPresentation.failure?.recovery, .retrying(retryID), "a repeated click coalesces")

                await f.awaitCatalogRefresh(window)
                let receipts = events.catalogCheckpoints.compactMap(\.catalogReceipt)
                XCTAssertEqual(receipts.count, 2, "initial incomplete plus one coalesced repair: \(receipts)")
                XCTAssertEqual(receipts.last?.kind, .full)
                XCTAssertEqual(receipts.last?.completeness, .complete)
                guard case let .ready(catalog, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("repaired retry reaches accepted membership: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(Set(catalog.workspaces.map(\.id)), Fixture.standardIDs)
                XCTAssertNil(manager.domainWorkspaceAuthorityIssue, "the covered projection issue recovers")
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .ready)
                    XCTAssertEqual(value.orderedIDs, [Fixture.aardvarkID, Fixture.requestedID])
                    XCTAssertNil(value.failure)
                }
            }
        }

        func testCatalogAttemptsOrderBySequenceThenGenerationAndClearOnlyTheirWitnesses() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let base = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(base)
                @MainActor func snapshot(_ sequence: UInt64, health: DomainAuthorityHealth = .writable) -> DomainWorkspaceCatalogSnapshot {
                    f.catalog(base, sequence: sequence, catalogRevision: sequence, health: health)
                }
                @MainActor func full(_ sequence: UInt64, _ attempt: DomainCatalogAttempt, health: DomainAuthorityHealth = .writable)
                    -> DomainCatalogApplicationResult
                {
                    manager.applyDomainWorkspaceCatalog(
                        snapshot(sequence, health: health), projection: .full(models), preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .decodedModels, attempt: attempt
                    )
                }
                @MainActor func metadata(_ sequence: UInt64, _ attempt: DomainCatalogAttempt) -> DomainCatalogApplicationResult {
                    manager.applyDomainWorkspaceCatalog(
                        snapshot(sequence),
                        projection: .metadata(baselineGeneration: manager.domainCatalogReconciliationGeneration),
                        preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels, attempt: attempt
                    )
                }
                @MainActor func report(_ diagnostic: String, _ sequence: UInt64, _ attempt: DomainCatalogAttempt) -> Bool {
                    manager.reportDomainCatalogFailure(.modelProjection(diagnostic), snapshot: snapshot(sequence), attempt: attempt)
                }
                var presentedFailure: WorkspaceChooserFailure? {
                    manager.workspaceChooserPresentation.failure
                }

                // Sequence first, then attempt generation: a late same-sequence attempt never replaces.
                let a1 = manager.beginDomainCatalogAttempt()
                let a2 = manager.beginDomainCatalogAttempt()
                XCTAssertTrue(report("cause", 5, a2))
                let f1 = try XCTUnwrap(presentedFailure)
                guard case .failed = manager.workspaceChooserPresentation else { return XCTFail("no accepted catalog: no rows") }
                let l1 = try XCTUnwrap(manager.domainWorkspaceAuthorityIssue?.id)
                XCTAssertEqual(f1.legacyIssue?.issueID, l1)
                XCTAssertFalse(report("other cause", 5, a1), "an older same-sequence attempt cannot replace a newer report")
                XCTAssertEqual(presentedFailure, f1)
                let a3 = manager.beginDomainCatalogAttempt()
                XCTAssertTrue(report("cause", 5, a3))
                let f1v2 = try XCTUnwrap(presentedFailure)
                XCTAssertEqual(f1v2.id, f1.id, "an equivalent cause keeps its stable ID")
                XCTAssertGreaterThan(f1v2.reportVersion, f1.reportVersion)
                XCTAssertEqual(f1v2.legacyIssue?.issueID, l1, "the deduplicated legacy issue keeps its actual ID")
                XCTAssertNotEqual(f1v2.legacyIssue?.reportGeneration, f1.legacyIssue?.reportGeneration)

                // An attempt that began before a newer equivalent report updates rows but cannot clear it.
                let a4 = manager.beginDomainCatalogAttempt()
                let a5 = manager.beginDomainCatalogAttempt()
                XCTAssertTrue(report("cause", 5, a5))
                let f1v3 = try XCTUnwrap(presentedFailure)
                XCTAssertTrue(full(6, a4).receipt?.completeness == .complete)
                guard case let .ready(catalog6, .failed(retained)) = manager.workspaceChooserPresentation else {
                    return XCTFail("old success must keep the newer warning: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(Set(catalog6.workspaces.map(\.id)), Fixture.standardIDs, "accepted rows still update")
                XCTAssertEqual(retained, f1v3)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.id, l1, "older full cannot clear the newer report")
                let a6 = manager.beginDomainCatalogAttempt()
                XCTAssertNotNil(full(6, a6).receipt, "equal-sequence retry is accepted")
                guard case .ready(_, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("a current witness clears: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertNil(manager.domainWorkspaceAuthorityIssue, "matching full clears the chooser's projection issue")
                XCTAssertEqual(full(6, a4), .rejected(.superseded), "late older completion at the same sequence")

                // Legacy non-catalog projection issue: same-payload newer report survives an older witness.
                struct NonCatalogFailure: LocalizedError {
                    var errorDescription: String? {
                        "non-catalog folder projection failure"
                    }
                }
                manager.reportDomainProjectionFailure(NonCatalogFailure())
                let l2 = try XCTUnwrap(manager.domainWorkspaceAuthorityIssue?.id)
                let b1 = manager.beginDomainCatalogAttempt()
                manager.reportDomainProjectionFailure(NonCatalogFailure())
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.id, l2, "publisher deduplicates the same payload")
                XCTAssertNotNil(full(7, b1).receipt)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.id, l2, "same-payload newer report survives")
                XCTAssertNotNil(full(7, manager.beginDomainCatalogAttempt()).receipt)
                XCTAssertNil(manager.domainWorkspaceAuthorityIssue, "prior non-catalog projection issue clears on matching full")

                // Command issues have their own owner; catalog success never clears them.
                manager.reportDomainAuthorityFailure(NonCatalogFailure(), workspaceID: nil, operation: "fixture_command")
                XCTAssertNotNil(full(8, manager.beginDomainCatalogAttempt()).receipt)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.kind, .commandFailure)

                // Metadata clears only a chooser-owned recovered projection issue.
                manager.reportDomainProjectionFailure(NonCatalogFailure())
                let l3 = try XCTUnwrap(manager.domainWorkspaceAuthorityIssue?.id)
                XCTAssertEqual(metadata(9, manager.beginDomainCatalogAttempt()).receipt?.kind, .metadata)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.id, l3, "metadata never clears a non-chooser issue")
                XCTAssertTrue(report("changed digest", 9, manager.beginDomainCatalogAttempt()))
                let owned = try XCTUnwrap(presentedFailure)
                XCTAssertEqual(owned.legacyIssue?.issueID, manager.domainWorkspaceAuthorityIssue?.id)
                guard case .ready(_, .failed) = manager.workspaceChooserPresentation else {
                    return XCTFail("later failure retains accepted rows with a warning")
                }
                XCTAssertEqual(metadata(10, manager.beginDomainCatalogAttempt()).receipt?.completeness, .complete)
                guard case .ready(_, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("unchanged-digest recovery clears the eligible failure")
                }
                XCTAssertNil(manager.domainWorkspaceAuthorityIssue, "metadata clears the chooser-owned recovered issue")

                // Health-only failure: an older attempt cannot clear it; a current metadata recovery can.
                let d0 = manager.beginDomainCatalogAttempt()
                let degraded = DomainAuthorityHealth.degradedReadOnly(reason: "workspace_index_decode_failed")
                XCTAssertEqual(
                    full(11, manager.beginDomainCatalogAttempt(), health: degraded).receipt?.completeness.failure?.kind,
                    .authorityUnavailable(degraded)
                )
                let healthFailure = try XCTUnwrap(presentedFailure)
                XCTAssertEqual(metadata(12, d0).receipt?.completeness, .complete)
                XCTAssertEqual(presentedFailure, healthFailure, "an older completion never clears a newer error")
                XCTAssertEqual(metadata(13, manager.beginDomainCatalogAttempt()).receipt?.kind, .metadata)
                guard case let .ready(recovered, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("current health recovery clears: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(Set(recovered.workspaces.map(\.id)), Fixture.standardIDs)
            }
        }

        func testStaleFirstApplicationRefetchesOnceThenFailsVisiblyAndUnsuccessfulRetryReturnsIdle() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                let before = await f.runtime.workspaceStore.snapshot()
                let system = try XCTUnwrap(before.workspaces.first { $0.document.workspaceID == Fixture.defaultID })
                // A baseline-only command outcome taught the manager a floor above the current catalog.
                manager.applyDomainAuthorityBaseline(
                    workspaceID: Fixture.defaultID, revisions: system.revisions, digest: system.document.contentDigest,
                    health: system.health, catalogRevision: before.catalogRevision + 2
                )
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.wait(events.resolution(through: before.publicationSequence))
                XCTAssertTrue(events.catalogCheckpoints.isEmpty)
                XCTAssertEqual(
                    events.events.count(where: { if case .rejected = $0 { true } else { false } }),
                    1,
                    "one refetch, then one resolved rejection: \(events.events)"
                )
                guard case let .failed(failure) = manager.workspaceChooserPresentation else {
                    return XCTFail("a blocked first application must not stay loading: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(failure.kind, .catalogChangedDuringRefresh)
                XCTAssertEqual(failure.recovery, .idle)
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).orderedIDs, [])

                manager.retryWorkspaceChooser()
                XCTAssertEqual(manager.workspaceChooserPresentation.failure?.recovery.isRetrying, true)
                await f.awaitCatalogRefresh(window)
                guard case let .failed(again) = manager.workspaceChooserPresentation else {
                    return XCTFail("an unsuccessful retry keeps the failure without rows: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(again.id, failure.id, "equivalent cause keeps its stable ID")
                XCTAssertGreaterThan(again.reportVersion, failure.reportVersion)
                XCTAssertEqual(again.recovery, .idle, "terminal failure returns to an enabled Retry")
                XCTAssertEqual(try chooser.consume(.expanded(collection: .saved, searchText: "")).recovery, .idle)

                // Real commits reach the floor; the event's current witness clears the covered failure.
                let c = try await f.commitWorkspace(named: "Floor C", window: window, awaitProjection: false)
                let d = try await f.commitWorkspace(named: "Floor D", window: window)
                XCTAssertEqual(events.catalogCheckpoints.last?.catalogReceipt?.completeness, .complete)
                guard case let .ready(catalog, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("accepted current catalog clears the failure: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(Set(catalog.workspaces.map(\.id)), Fixture.standardIDs.union([c.id, d.id]))
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 10)).kind, .ready)
            }
        }

        func testInitialIncompleteCatalogRendersAvailableRowsInBothLayoutsAndRetryRepairsMissingDocuments() async throws {
            let missingCID = try XCTUnwrap(UUID(uuidString: "C0000000-0000-0000-0000-000000000007"))
            let ghostID = try XCTUnwrap(UUID(uuidString: "6B000000-0000-0000-0000-000000000008"))
            let missingC = Fixture.model(id: missingCID, name: "Missing C")
            let ghost = Fixture.model(id: ghostID, name: "Legacy ghost G")
            let seeds = Fixture.standardSeeds + [missingC, ghost]
            try await Fixture.run(seeds: seeds, unavailableSeedIDs: [Fixture.requestedID, missingCID]) { f in
                try await f.deleteAndRestoreLegacyGhost(ghost)
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                XCTAssertNil(manager.workspace(withID: ghostID), "authority-backed constructor skips legacy ghost")
                manager.workspaces = [ghost]
                let hosts = [WorkspaceLandingView.LayoutStyle.compact, .expanded].map { layout in
                    let host = NSHostingView(rootView: WorkspaceLandingView(
                        workspaceManager: manager, onOpenWorkspace: { _ in }, onManageWorkspaces: {}, onSelectFolder: {},
                        maxRecent: 5, maxWidth: 700, layoutStyle: layout
                    ))
                    host.frame = NSRect(x: 0, y: 0, width: 800, height: 650)
                    return host
                }
                window.restartDomainWorkspaceProjectionForTesting()
                let initialCheckpoint = try await f.awaitCatalogProjection(window)
                let initial = try XCTUnwrap(initialCheckpoint.catalogReceipt)
                XCTAssertEqual(initial.kind, .full)
                let unavailable = try XCTUnwrap(initial.completeness.failure)
                XCTAssertEqual(unavailable.kind, .unavailableMembers([Fixture.requestedID, missingCID]))
                let catalogRevision = await f.runtime.workspaceStore.snapshot().catalogRevision

                /// Latest actual Landing consumption per layout after re-laying out the same hosts.
                @MainActor func landing(
                    _ expected: [UUID], failure: WorkspaceChooserFailure.Kind?, complete: Bool, _ context: String
                ) async throws {
                    try await f.relayout(hosts) {
                        [.compact, .expanded].allSatisfy { layout in
                            chooser.consumed.last { $0.layout == layout }.map {
                                $0.kind == .ready && $0.orderedIDs == expected && $0.failure?.kind == failure
                            } ?? false
                        }
                    }
                    for layout in [WorkspaceChooserConsumption.Layout.compact, .expanded] {
                        let value = try XCTUnwrap(chooser.consumed.last { $0.layout == layout }, context)
                        XCTAssertEqual(value.kind, .ready, "\(context) \(layout)")
                        XCTAssertEqual(value.orderedIDs, expected, "\(context) \(layout)")
                        XCTAssertEqual(value.failure?.kind, failure, "\(context) \(layout)")
                        guard case let .authority(stamp) = value.source else { return XCTFail("\(context): authority rows") }
                        XCTAssertEqual(stamp.isComplete, complete, "\(context) \(layout)")
                    }
                }
                try await landing([Fixture.aardvarkID], failure: unavailable.kind, complete: false, "initial incomplete")
                let afterAcceptance = chooser.consumed.count

                // A later rejected decode (real authority reload) retains the accepted subset and warning.
                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                manager.reloadWorkspacesFromDisk()
                await manager.awaitWorkspaceReloadForTesting()
                manager.setCatalogRecordDecodeFailureForTesting(nil)
                let rejected = WorkspaceChooserFailure.Kind.modelProjection(InjectedDecodeFailure.diagnostic)
                try await landing([Fixture.aardvarkID], failure: rejected, complete: false, "later rejection")

                // Retry after repairing B: the accepted subset gains B; C keeps the warning.
                try f.writeSeedDocument(Fixture.requestedID)
                manager.retryWorkspaceChooser()
                XCTAssertEqual(manager.workspaceChooserPresentation.failure?.recovery.isRetrying, true)
                await f.awaitCatalogRefresh(window)
                try await f.awaitCatalogProjection(window)
                try await landing(
                    [Fixture.aardvarkID, Fixture.requestedID], failure: .unavailableMembers([missingCID]), complete: false, "B repaired"
                )

                // Retry after repairing C: complete health removes the covered warning.
                try f.writeSeedDocument(missingCID)
                manager.retryWorkspaceChooser()
                await f.awaitCatalogRefresh(window)
                try await f.awaitCatalogProjection(window)
                try await landing(
                    [Fixture.aardvarkID, missingCID, Fixture.requestedID], failure: nil, complete: true, "C repaired"
                )
                let repaired = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(repaired.catalogRevision, catalogRevision, "document recovery needs no catalog mutation")
                XCTAssertEqual(repaired.unavailableWorkspaceIDs, [])
                XCTAssertFalse(chooser.consumed.contains { $0.kind == .ready && $0.orderedIDs.contains(ghostID) }, "G never consumed")
                XCTAssertFalse(
                    chooser.consumed[afterAcceptance...].contains { $0.kind != .ready },
                    "after acceptance, rejection/retry never falls back to loading or row-less failure"
                )
            }
        }

        func testDegradedAndSystemOnlyIncompleteCatalogsNeverRenderHealthyEmpty() async throws {
            @MainActor func assertIncompleteEmpty(
                _ chooser: ChooserRecorder, _ kind: WorkspaceChooserFailure.Kind, _ context: String
            ) throws {
                for query in [
                    WorkspaceChooserQuery.compact(maxRecent: 5),
                    .expanded(collection: .saved, searchText: ""),
                    .expanded(collection: .temporary, searchText: ""),
                    .expanded(collection: .saved, searchText: "none")
                ] {
                    let value = try chooser.consume(query)
                    XCTAssertEqual(value.kind, .ready, "\(context) \(query)")
                    XCTAssertEqual(value.orderedIDs, [], "\(context) \(query)")
                    XCTAssertEqual(value.failure?.kind, kind, "\(context): available-empty keeps the warning")
                    guard case let .authority(stamp) = value.source else { return XCTFail("\(context): authority source") }
                    XCTAssertFalse(stamp.isComplete, "\(context): never healthy empty")
                }
            }
            // Malformed isolated legacy index before startup: aggregate degradation with zero records.
            try await Fixture.run(seeds: [], beforeRuntimeStart: { try $0.writeLegacyIndex(nil) }) { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                let degraded = DomainAuthorityHealth.degradedReadOnly(reason: "workspace_index_decode_failed")
                XCTAssertEqual(checkpoint.catalogReceipt?.completeness.failure?.kind, .authorityUnavailable(degraded))
                try assertIncompleteEmpty(chooser, .authorityUnavailable(degraded), "degraded aggregate")

                let repaired = Fixture.model(id: Fixture.aardvarkID, name: "Aardvark")
                try f.writeDocument(repaired)
                try f.writeLegacyIndex([repaired])
                manager.retryWorkspaceChooser()
                await f.awaitCatalogRefresh(window)
                try await f.awaitCatalogProjection(window)
                guard case let .ready(catalog, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("repaired aggregate recovers through Retry: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(catalog.workspaces.map(\.id), [Fixture.aardvarkID])
            }
            // Writable aggregate whose only available record is System, with an unavailable member.
            try await Fixture.run(
                seeds: [Fixture.standardSeeds[0], Fixture.standardSeeds[1]], unavailableSeedIDs: [Fixture.aardvarkID]
            ) { f in
                let (window, _, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(checkpoint.catalogReceipt?.completeness.failure?.kind, .unavailableMembers([Fixture.aardvarkID]))
                try assertIncompleteEmpty(chooser, .unavailableMembers([Fixture.aardvarkID]), "System-only incomplete")
            }
        }

        func testRetryCancellationByStopOrClosePublishesNoArtificialError() async throws {
            // Stop before close: the matching retry returns to idle; rows/identity/version unchanged.
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                window.restartDomainWorkspaceProjectionForTesting()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                try await f.wait(events.resolution(through: snapshot.publicationSequence))
                let idle = manager.workspaceChooserPresentation
                XCTAssertNotNil(idle.failure)
                manager.retryWorkspaceChooser()
                XCTAssertEqual(manager.workspaceChooserPresentation.failure?.recovery.isRetrying, true)
                await window.joinDomainWorkspaceBridgeForTesting()
                XCTAssertEqual(manager.workspaceChooserPresentation, idle, "cancellation preserves prior rows, warning, and witnesses")
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).recovery, .idle)
            }
            // Close: cancellation runs after closing is marked; nothing publishes afterwards.
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                window.restartDomainWorkspaceProjectionForTesting()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                try await f.wait(events.resolution(through: snapshot.publicationSequence))
                manager.retryWorkspaceChooser()
                let retrying = manager.workspaceChooserPresentation
                XCTAssertEqual(retrying.failure?.recovery.isRetrying, true)
                let emittedAtClose = chooser.emitted.count
                window.beginClose()
                manager.retryWorkspaceChooser()
                await window.joinDomainWorkspaceBridgeForTesting()
                XCTAssertEqual(chooser.emitted.count, emittedAtClose, "no post-close idle/error/retry publication")
                XCTAssertEqual(manager.workspaceChooserPresentation, retrying)
            }
        }

        func testUnacceptedImportRequestsOneRefreshThatReconcilesFully() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                let accepted = manager.workspaceChooserPresentation
                let ghost = Fixture.model(id: UUID(), name: "Imported ghost")
                let acceptedBefore = events.catalogCheckpoints.count
                manager.replaceWorkspacesFromUnacceptedImport(manager.workspaces + [ghost])
                XCTAssertEqual(manager.workspaceChooserPresentation, accepted, "fence retains accepted rows")
                await f.awaitCatalogRefresh(window)
                let refreshed = events.catalogCheckpoints.dropFirst(acceptedBefore).compactMap(\.catalogReceipt)
                XCTAssertEqual(refreshed.map(\.kind), [.full], "the fence's one refresh is a full reconciliation")
                XCTAssertNil(manager.workspace(withID: ghost.id), "accepted full reconciliation replaces the import")
                guard case let .ready(catalog, .current) = manager.workspaceChooserPresentation else {
                    return XCTFail("refresh reconciles: \(manager.workspaceChooserPresentation)")
                }
                XCTAssertEqual(Set(catalog.workspaces.map(\.id)), Fixture.standardIDs)
                XCTAssertFalse(chooser.emitted.contains {
                    if case let .ready(catalog, _) = $0 { return catalog.workspaces.contains { $0.id == ghost.id } }
                    return false
                })
            }
        }

        // MARK: Stamp-only invalidation

        func testStampOnlyCompleteReconciliationKeepsManagerAuthorityAndSubjectDelivery() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(snapshot)
                XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(snapshot, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels).receipt)
                let initial = manager.workspaceChooserPresentation
                let generation = manager.domainCatalogReconciliationGeneration
                let invalidations = OSAllocatedUnfairLock(initialState: 0)
                var emitted: [WorkspaceChooserPresentation] = []
                withObservationTracking {
                    _ = manager.workspaceChooserPresentation
                    _ = manager.activeWorkspace?.name
                } onChange: {
                    invalidations.withLock { $0 += 1 }
                }
                let subject = manager.events.workspaceChooserPresentationChanges.dropFirst().sink { emitted.append($0) }
                defer { subject.cancel() }
                let receipt = try XCTUnwrap(manager.applyDomainWorkspaceCatalog(snapshot, projection: .metadata(baselineGeneration: manager.domainCatalogReconciliationGeneration), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata).receipt)
                XCTAssertEqual(invalidations.withLock { $0 }, 0)
                XCTAssertEqual(emitted, [manager.workspaceChooserPresentation])
                XCTAssertNotEqual(initial, manager.workspaceChooserPresentation)
                XCTAssertEqual(receipt.reconciliationGeneration, generation + 1)
                guard case let .ready(catalog, .current) = manager.workspaceChooserPresentation,
                      case let .authority(stamp) = catalog.source
                else { return XCTFail("expected healthy authority catalog") }
                XCTAssertEqual(catalog.workspaces, models)
                XCTAssertEqual(stamp.reconciliationGeneration, receipt.reconciliationGeneration)
                XCTAssertTrue(stamp.isComplete)
            }
        }

        func testStampOnlyReconciliationFanoutAt28ManagersAnd300ChatTabs() async throws {
            // Synthetic corpus and scheduler, NOT live startup/render timing. Real managers and
            // authority admission; the fake sidebar drains one coalesced metadata read per turn,
            // modeling AgentWorkspaceRootsSidebarStore's cancel/yield resnapshot (no production seam).
            var seeds = [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)]
            for index in 0 ..< 30 {
                var row = Fixture.model(id: UUID(), name: "Saved \(index)")
                row.composeTabs = (0 ..< 10).map { tab in
                    ComposeTabState(id: UUID(), name: "Chat \(tab)", activeChatSessionID: UUID())
                }
                row.activeComposeTabID = row.composeTabs.first?.id
                seeds.append(row)
            }
            XCTAssertEqual(seeds.filter { !$0.isSystemWorkspace }.flatMap(\.composeTabs).count, 300)
            try await Fixture.run(seeds: seeds) { f in
                let snapshot = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(snapshot)
                let managers = (0 ..< 28).map { _ in f.makeManager() }
                var invalidations = 0
                var deliveries = 0
                var qualifying = 0
                var pendingSidebar = Set<Int>()
                var sidebarResnapshots = 0
                var last = managers.map(\.workspaceChooserPresentation)
                var subscriptions: [AnyCancellable] = []
                for (index, manager) in managers.enumerated() {
                    subscriptions.append(manager.events.workspaceMetadataChanges.sink {
                        invalidations += 1
                        pendingSidebar.insert(index)
                    })
                    subscriptions.append(manager.events.workspaceChooserPresentationChanges.dropFirst().sink { next in
                        deliveries += 1
                        if case let .ready(oldCatalog, .current) = last[index],
                           case let .ready(newCatalog, .current) = next,
                           case let .authority(oldStamp) = oldCatalog.source,
                           case let .authority(newStamp) = newCatalog.source,
                           oldStamp.isComplete, newStamp.isComplete,
                           oldCatalog.workspaces == newCatalog.workspaces, oldStamp != newStamp
                        { qualifying += 1 }
                        last[index] = next
                    })
                    XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(snapshot, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels).receipt)
                }
                defer { subscriptions.forEach { $0.cancel() } }
                @MainActor func drainSidebarTurn() {
                    for index in pendingSidebar {
                        // Same metadata inputs as the production sidebar; no chooser stamp read.
                        _ = managers[index].activeWorkspace?.name
                        _ = managers[index].activeWorkspace?.isSystemWorkspace ?? true
                        sidebarResnapshots += 1
                    }
                    pendingSidebar.removeAll()
                }
                drainSidebarTurn()
                let baselineInvalidations = invalidations
                let baselineResnapshots = sidebarResnapshots
                let baselineDeliveries = deliveries
                let clock = ContinuousClock()
                let start = clock.now
                let reconciliationsPerManager = 28
                for round in 1 ... reconciliationsPerManager {
                    let next = f.catalog(snapshot, sequence: snapshot.publicationSequence + UInt64(round), catalogRevision: snapshot.catalogRevision)
                    for manager in managers {
                        XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(next, projection: .metadata(baselineGeneration: manager.domainCatalogReconciliationGeneration), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata).receipt)
                    }
                    // Four authority publications arrive in one modeled sidebar scheduler turn.
                    if round.isMultiple(of: 4) { drainSidebarTurn() }
                }
                drainSidebarTurn()
                let elapsed = start.duration(to: clock.now)
                let tailInvalidations = invalidations - baselineInvalidations
                let tailResnapshots = sidebarResnapshots - baselineResnapshots
                print("CHOOSER_SYNTHETIC managers=28 workspaceRows=31 chatLinkedTabs=300 K=28 qualifying=\(qualifying) subjectDeliveries=\(deliveries - baselineDeliveries) managerInvalidations=\(tailInvalidations) fakeSidebarResnapshots=\(tailResnapshots) initialInvalidations=\(baselineInvalidations) initialFakeSidebarResnapshots=\(baselineResnapshots) elapsed=\(elapsed)")
                XCTAssertEqual(qualifying, 28 * reconciliationsPerManager)
                XCTAssertEqual(deliveries - baselineDeliveries, qualifying)
                XCTAssertEqual(tailInvalidations, 0)
                XCTAssertEqual(tailResnapshots, 0)
                XCTAssertLessThan(elapsed, .seconds(15), "bounded fake reconciliation loop, not a live startup budget")
                for manager in managers {
                    XCTAssertEqual(manager.domainCatalogReconciliationGeneration, UInt64(reconciliationsPerManager + 1))
                    XCTAssertEqual(manager.workspaces, models)
                }
            }
        }

        // MARK: #1142 review regressions

        func testEquivalentFailureReportsAdvanceWitnessesWithoutRepublishingUnchangedChooser() async throws {
            for acceptedBaseline in [false, true] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let chooser = f.makeChooserRecorder(manager: manager)
                    let snapshot = await f.runtime.workspaceStore.snapshot()
                    let models = try f.decoded(snapshot)
                    if acceptedBaseline {
                        XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(snapshot, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels).receipt)
                    }
                    XCTAssertTrue(manager.reportDomainCatalogFailure(.modelProjection("equivalent cause"), snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt()))
                    let first = try XCTUnwrap(manager.workspaceChooserPresentation.failure)
                    let olderClearance = manager.beginDomainCatalogAttempt()
                    let emissions = chooser.emitted.count
                    let invalidations = OSAllocatedUnfairLock(initialState: 0)
                    withObservationTracking {
                        _ = manager.workspaceChooserPresentation
                    } onChange: {
                        invalidations.withLock { $0 += 1 }
                    }
                    let repeatedAttempt = manager.beginDomainCatalogAttempt()
                    XCTAssertTrue(manager.reportDomainCatalogFailure(.modelProjection("equivalent cause"), snapshot: snapshot, attempt: repeatedAttempt))
                    let latest = try XCTUnwrap(manager.workspaceChooserPresentation.failure)
                    XCTAssertEqual(latest.id, first.id)
                    XCTAssertGreaterThan(latest.reportVersion, first.reportVersion)
                    XCTAssertNotEqual(latest.legacyIssue, first.legacyIssue)
                    XCTAssertEqual(chooser.emitted.count, emissions, "witness-only report is not a chooser UI change")
                    XCTAssertEqual(invalidations.withLock { $0 }, 0, "witness-only report must not invalidate SwiftUI")
                    XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).failure, latest, "actual consumer reads fresh full witnesses")
                    var initialForNewSubscriber: WorkspaceChooserPresentation?
                    let newSubscriber = manager.events.workspaceChooserPresentationChanges.sink { initialForNewSubscriber = $0 }
                    newSubscriber.cancel()
                    XCTAssertEqual(initialForNewSubscriber?.failure, latest, "new subscriptions receive the latest stored value, not the last emitted value")

                    let covering = f.catalog(snapshot, sequence: snapshot.publicationSequence + 1, catalogRevision: snapshot.catalogRevision)
                    XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(covering, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels, attempt: olderClearance).receipt)
                    XCTAssertEqual(manager.workspaceChooserPresentation.failure, latest, "old captured witness cannot clear the silent newer report")
                    XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.id, latest.legacyIssue?.issueID)
                    let beforeRetry = chooser.emitted.count
                    XCTAssertTrue(manager.beginWorkspaceChooserRetry(UUID()))
                    XCTAssertEqual(chooser.emitted.count, beforeRetry + 1)
                    XCTAssertTrue(try chooser.consume(.compact(maxRecent: 5)).recovery.isRetrying)
                    XCTAssertTrue(manager.reportDomainCatalogFailure(.modelProjection("equivalent cause"), snapshot: covering, attempt: manager.beginDomainCatalogAttempt()))
                    let idle = try XCTUnwrap(manager.workspaceChooserPresentation.failure)
                    XCTAssertEqual(idle.id, latest.id)
                    XCTAssertGreaterThan(idle.reportVersion, latest.reportVersion)
                    XCTAssertEqual(idle.recovery, .idle)
                    XCTAssertEqual(chooser.emitted.count, beforeRetry + 2, "retrying-to-idle is a real UI change")
                    XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).recovery, .idle)
                    XCTAssertTrue(manager.beginWorkspaceChooserRetry(UUID()))
                    let currentRetry = manager.beginDomainCatalogAttempt()
                    XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(covering, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels, attempt: currentRetry).receipt)
                    XCTAssertNil(manager.workspaceChooserPresentation.failure)
                    XCTAssertNil(manager.domainWorkspaceAuthorityIssue)
                    XCTAssertNil(try chooser.consume(.compact(maxRecent: 5)).failure)
                }
            }
        }

        func testReentrantTerminalReportDuringRetryEmissionKeepsNewestIdleWitness() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let chooser = f.makeChooserRecorder(manager: manager)
                let snapshot = await f.runtime.workspaceStore.snapshot()
                XCTAssertTrue(manager.reportDomainCatalogFailure(.modelProjection("same cause"), snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt()))
                let first = try XCTUnwrap(manager.workspaceChooserPresentation.failure)
                var newer: WorkspaceChooserFailure?
                var fired = false
                let subscription = manager.events.workspaceChooserPresentationChanges.dropFirst().sink { value in
                    guard value.failure?.recovery.isRetrying == true, !fired else { return }
                    fired = true
                    // Getter is still idle, but the announced retry must be reset by this newer report.
                    XCTAssertEqual(manager.workspaceChooserPresentation.failure?.recovery, .idle)
                    XCTAssertTrue(manager.reportDomainCatalogFailure(.modelProjection("same cause"), snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt()))
                    newer = manager.workspaceChooserPresentation.failure
                }
                defer { subscription.cancel() }
                XCTAssertTrue(manager.beginWorkspaceChooserRetry(UUID()))
                XCTAssertTrue(fired)
                let latest = try XCTUnwrap(newer)
                XCTAssertEqual(latest.id, first.id)
                XCTAssertGreaterThan(latest.reportVersion, first.reportVersion)
                XCTAssertEqual(manager.workspaceChooserPresentation.failure, latest, "returning older setter cannot overwrite the reentrant report")
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).failure, latest)
                XCTAssertEqual(latest.recovery, .idle)
                XCTAssertTrue(chooser.emitted.contains { $0.failure == latest }, "newer idle must be emitted after the announced retry, regardless of subscriber order")
                var initial: WorkspaceChooserPresentation?
                let newSubscription = manager.events.workspaceChooserPresentationChanges.sink { initial = $0 }
                newSubscription.cancel()
                XCTAssertEqual(initial?.failure, latest)
            }
        }

        func testSynchronousRestartFromReadyRequiresNewRunFirstFullCatalog() async throws {
            try await Fixture.run { f in
                let (window, manager, _, events) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                var retiredRun: UUID?
                let restarted = Signal("restart from ready emission")
                var didRestart = false
                let observation = manager.events.workspaceChooserPresentationChanges.sink { value in
                    guard case .ready = value, !didRestart else { return }
                    didRestart = true
                    retiredRun = bridge.projectionObservationStateForTesting.runID
                    bridge.stop()
                    bridge.start()
                    restarted.fire()
                }
                defer { observation.cancel() }
                bridge.start()
                try await f.wait(restarted)
                let checkpoint = try await f.awaitCatalogProjection(window)
                XCTAssertNotEqual(checkpoint.runID, retiredRun)
                XCTAssertEqual(checkpoint.catalogReceipt?.kind, .full)
                XCTAssertFalse(events.catalogCheckpoints.contains { $0.runID == retiredRun })
            }
        }

        func testCrossedCatalogDocumentIdentitiesRejectDecoderAndIncompleteAdmission() async throws {
            // Decoder/admission defense, not end-to-end authority ingestion: bootstrap already rejects crossed seed IDs.
            try await Fixture.run { f in
                let manager = f.makeManager()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                var records: [DomainWorkspaceSnapshot] = []
                for record in snapshot.workspaces {
                    let id = record.document.workspaceID
                    let crossedID = id == Fixture.aardvarkID ? Fixture.requestedID : Fixture.aardvarkID
                    var bytes = try Data(contentsOf: record.document.fileURL)
                    if id != Fixture.defaultID {
                        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                        json["id"] = crossedID.uuidString
                        bytes = try JSONSerialization.data(withJSONObject: json)
                    }
                    let document = DomainWorkspaceDocument(workspaceID: id, fileURL: record.document.fileURL, documentBytes: bytes, metadata: record.document.metadata)
                    var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
                    envelope["document"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(document))
                    try records.append(JSONDecoder().decode(DomainWorkspaceSnapshot.self, from: JSONSerialization.data(withJSONObject: envelope)))
                }
                let unchecked = try records.map {
                    try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(documentBytes: $0.document.documentBytes, fileURL: $0.document.fileURL)
                }
                XCTAssertEqual(Set(unchecked.map(\.id)), Fixture.standardIDs, "set equality alone cannot detect crossed identities")
                for record in records where record.document.workspaceID != Fixture.defaultID {
                    XCTAssertThrowsError(try manager.decodeDomainWorkspaceCatalogRecord(record))
                }
                let decoded = records.compactMap { try? manager.decodeDomainWorkspaceCatalogRecord($0) }
                let result = manager.applyDomainWorkspaceCatalog(snapshot, projection: .full(decoded), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels)
                XCTAssertEqual(result.rejection, .invalidCatalog("model_set_mismatch"))
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, 0)
                XCTAssertNotNil(manager.workspaceChooserPresentation.failure)
            }
        }

        func testCatalogFailureRechecksCloseAndCancellationAfterLegacyIssueEmission() async throws {
            for closes in [true, false] {
                try await Fixture.run { f in
                    let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                    let snapshot = await f.runtime.workspaceStore.snapshot()
                    let interrupted = Signal("failure legacy issue reentered lifetime")
                    var emissionsAtInterruption: Int?
                    let observation = manager.events.domainWorkspaceAuthorityIssueChanges.sink { issue in
                        guard issue != nil else { return }
                        if closes { window.beginClose() } else { withUnsafeCurrentTask { $0?.cancel() } }
                        emissionsAtInterruption = chooser.emitted.count
                        interrupted.fire()
                    }
                    defer { observation.cancel() }
                    let report = Task { @MainActor in
                        manager.reportDomainCatalogFailure(
                            .modelProjection("catalog-wide failure"),
                            snapshot: snapshot,
                            attempt: manager.beginDomainCatalogAttempt()
                        )
                    }
                    let reported = await report.value
                    XCTAssertFalse(reported)
                    try await f.wait(interrupted)
                    await window.joinDomainWorkspaceBridgeForTesting()
                    XCTAssertEqual(chooser.emitted.count, emissionsAtInterruption)
                    XCTAssertEqual(manager.workspaceChooserPresentation, .loading)
                    XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).kind, .loading)
                    XCTAssertTrue(events.catalogCheckpoints.isEmpty)
                }
            }
        }

        func testHeldOlderReloadCannotReportDecodeFailureAfterRealSelfEcho() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                let initial = try await f.awaitCatalogProjection(window)
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let before = await f.runtime.workspaceStore.snapshot()
                XCTAssertTrue(before.workspaces.contains { $0.document.workspaceID == Fixture.aardvarkID })
                let gate = f.makeGate()
                let entered = Signal("older real reload held before application")
                let heldIO = f.startOwned { await gate.wait() }
                bridge.afterCatalogReloadForTesting = { entered.fire()
                    await heldIO.value
                }
                bridge.requestCatalogRefresh(isRetry: false)
                try await f.wait(entered)
                var edited = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                edited.currentPromptText = "Newer self echo"
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == edited.id })
                manager.workspaces[index] = edited
                _ = try await manager.saveWorkspaceToFileAsync(edited)
                let current = await f.runtime.workspaceStore.snapshot()
                let echo = await f.projectionObserver(for: window).waitForProjection(afterGeneration: initial.generation, through: current.publicationSequence)
                XCTAssertEqual(echo?.application, .selfEchoBaseline)
                let caughtUp = try await f.awaitCaughtUpWithCatalogBaseline(window)
                XCTAssertEqual(caughtUp.publicationSequence, current.publicationSequence)
                XCTAssertEqual(caughtUp.application, .selfEchoBaseline)
                let currentCatalog = await f.projectionObserver(for: window).waitForProjection(afterGeneration: 0, through: current.publicationSequence, requireCatalogApplication: true, timeout: .zero)
                XCTAssertNil(currentCatalog, "current catch-up is not a current completeness receipt")
                var staleDecodes = 0
                manager.setCatalogRecordDecodeFailureForTesting { id in
                    guard id == Fixture.aardvarkID else { return nil }
                    staleDecodes += 1
                    return InjectedDecodeFailure()
                }
                gate.release()
                await f.awaitCatalogRefresh(window)
                XCTAssertEqual(staleDecodes, 0, "stale snapshot must be rejected before decode, then refetch current cache")
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
                XCTAssertNil(manager.domainWorkspaceAuthorityIssue)
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).kind, .ready)
                XCTAssertEqual(bridge.projectionObservationStateForTesting.catalogCheckpoint?.publicationSequence, initial.publicationSequence, "valid self echo catches up without certifying a newer catalog")
                bridge.afterCatalogReloadForTesting = nil
            }
        }

        func testOrdinaryCatalogFailureRejectsManagerPublicationAndCatalogFloors() async throws {
            for publicationFloor in [true, false] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let snapshot = await f.runtime.workspaceStore.snapshot()
                    let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(snapshot, projection: .full(f.decoded(snapshot)), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels).receipt)
                    let before = manager.workspaceChooserPresentation
                    let staleAttempt = manager.beginDomainCatalogAttempt()
                    let record = try XCTUnwrap(snapshot.workspaces.first)
                    if publicationFloor {
                        XCTAssertTrue(manager.acceptDomainAuthoritySelfEchoBaseline(
                            workspaceID: record.document.workspaceID, revisions: record.revisions,
                            digest: record.document.contentDigest, health: record.health, catalogRevision: snapshot.catalogRevision,
                            publicationSequence: snapshot.publicationSequence + 1, baselineGeneration: receipt.reconciliationGeneration,
                            authorityHealthGeneration: manager.domainAuthorityHealthGeneration,
                            operationID: nil, eventRevisions: record.revisions
                        ))
                    } else {
                        manager.applyDomainAuthorityBaseline(workspaceID: record.document.workspaceID, revisions: record.revisions, digest: record.document.contentDigest, health: record.health, catalogRevision: snapshot.catalogRevision + 1)
                    }
                    XCTAssertFalse(manager.reportDomainCatalogFailure(.modelProjection("older decode"), snapshot: snapshot, attempt: staleAttempt))
                    XCTAssertEqual(manager.workspaceChooserPresentation, before)
                    XCTAssertNil(manager.domainWorkspaceAuthorityIssue)
                }
            }
        }

        func testFailedSaveFenceInvalidatesCachedRecordsWhenUnrelatedDigestChanges() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                let snapshot = await f.runtime.workspaceStore.snapshot()
                let record = try XCTUnwrap(snapshot.workspaces.first)
                manager.beforeFailedSaveCatalogApplicationForTesting = { actual in
                    manager.applyDomainAuthorityBaseline(workspaceID: record.document.workspaceID, revisions: record.revisions, digest: record.document.contentDigest, health: record.health, catalogRevision: actual.catalogRevision + 1)
                }
                let reconciled = await manager.reconcileDuplicateCleanupAuthorityAfterFailedSaveForTesting()
                XCTAssertFalse(reconciled)
                manager.beforeFailedSaveCatalogApplicationForTesting = nil
                let applications = events.catalogCheckpoints.count
                var fencedDecodes = 0
                manager.setCatalogRecordDecodeFailureForTesting { id in
                    guard id == Fixture.aardvarkID else { return nil }
                    fencedDecodes += 1
                    return InjectedDecodeFailure()
                }
                let unrelated = try await f.commitWorkspace(named: "Unrelated changed record", window: window, awaitProjection: false)
                let changed = await f.runtime.workspaceStore.snapshot()
                try await f.wait(events.resolution(through: changed.publicationSequence))
                XCTAssertGreaterThan(fencedDecodes, 0, "the independent full-required fence must invalidate unchanged cached records")
                XCTAssertEqual(events.catalogCheckpoints.count, applications + 1, "available subset is accepted with a warning")
                XCTAssertNotNil(manager.workspaceChooserPresentation.failure)
                XCTAssertFalse(try chooser.consume(.compact(maxRecent: 10)).orderedIDs.contains(unrelated.id))
                manager.setCatalogRecordDecodeFailureForTesting(nil)
                manager.retryWorkspaceChooser()
                await f.awaitCatalogRefresh(window)
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
                XCTAssertTrue(try chooser.consume(.compact(maxRecent: 10)).orderedIDs.contains(unrelated.id))
            }
        }

        func testFailureReportCannotOverwriteNewerFailureFromLegacyIssueSubscriber() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                let older = manager.beginDomainCatalogAttempt()
                var newer: WorkspaceChooserFailure?
                var issueID: UUID?
                var fired = false
                let subscription = manager.events.domainWorkspaceAuthorityIssueChanges.dropFirst().sink { issue in
                    guard issue != nil, !fired else { return }
                    fired = true
                    XCTAssertTrue(manager.reportDomainCatalogFailure(.modelProjection("newer nested failure"), snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt()))
                    newer = manager.workspaceChooserPresentation.failure
                    issueID = manager.domainWorkspaceAuthorityIssue?.id
                }
                defer { subscription.cancel() }
                XCTAssertFalse(manager.reportDomainCatalogFailure(.modelProjection("older outer failure"), snapshot: snapshot, attempt: older))
                XCTAssertTrue(fired)
                XCTAssertEqual(manager.workspaceChooserPresentation.failure, newer)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.id, issueID)
                XCTAssertNotNil(issueID)
            }
        }

        func testReentrantNewerFailureSurvivesRecoveryReconciliationAndIssueClearance() async throws {
            for duringIssueClearance in [true, false] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let snapshot = await f.runtime.workspaceStore.snapshot()
                    let models = try f.decoded(snapshot)
                    XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(snapshot, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels).receipt)
                    XCTAssertTrue(manager.reportDomainCatalogFailure(.modelProjection("same failure"), snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt()))
                    var issueEmissions: [DomainWorkspaceAuthorityIssue?] = []
                    let issueObserver = manager.events.domainWorkspaceAuthorityIssueChanges.sink { issueEmissions.append($0) }
                    defer { issueObserver.cancel() }
                    let recovery = manager.beginDomainCatalogAttempt()
                    let intermediate = manager.beginDomainCatalogAttempt()
                    let generation = manager.domainCatalogReconciliationGeneration
                    var newer: WorkspaceChooserFailure?
                    var issueID: UUID?
                    var fired = false
                    @MainActor func reportNewer() {
                        guard !fired else { return }
                        fired = true
                        XCTAssertTrue(manager.reportDomainCatalogFailure(.modelProjection("same failure"), snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt()))
                        newer = manager.workspaceChooserPresentation.failure
                        issueID = manager.domainWorkspaceAuthorityIssue?.id
                    }
                    let subscription: AnyCancellable = if duringIssueClearance {
                        manager.events.domainWorkspaceAuthorityIssueChanges.dropFirst().sink { issue in
                            if issue == nil { reportNewer() }
                        }
                    } else {
                        manager.events.workspacesChanges.dropFirst().sink { _ in reportNewer() }
                    }
                    defer { subscription.cancel() }
                    let result = manager.applyDomainWorkspaceCatalog(snapshot, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels, attempt: recovery)
                    XCTAssertTrue(fired)
                    XCTAssertEqual(result.rejection, .superseded)
                    XCTAssertEqual(manager.domainCatalogReconciliationGeneration, generation)
                    XCTAssertEqual(manager.workspaceChooserPresentation.failure, newer)
                    XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.id, issueID)
                    XCTAssertNotNil(issueID)
                    let finalEmission = issueEmissions.last ?? nil
                    XCTAssertEqual(finalEmission?.id, issueID, "clearance must replay the nested same-payload report")
                    XCTAssertFalse(manager.reportDomainCatalogFailure(.modelProjection("intermediate must remain superseded"), snapshot: snapshot, attempt: intermediate))
                    XCTAssertEqual(manager.workspaceChooserPresentation.failure, newer)
                    XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.id, issueID)
                }
            }
        }

        // MARK: #1142 Slice 7 — independent lifecycle fences

        func testHeldRetryCancellationReturnsMatchingFailureToIdleBeforeIOCompletes() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                window.restartDomainWorkspaceProjectionForTesting()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                try await f.wait(events.resolution(through: snapshot.publicationSequence))
                let idle = manager.workspaceChooserPresentation
                XCTAssertNotNil(idle.failure)
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let gate = f.makeGate()
                let entered = Signal("real retry reload returned; completion held")
                let heldIO = f.startOwned { await gate.wait() }
                bridge.afterCatalogReloadForTesting = {
                    entered.fire()
                    await heldIO.value
                }
                manager.retryWorkspaceChooser()
                try await f.wait(entered)
                XCTAssertTrue(manager.workspaceChooserPresentation.failure?.recovery.isRetrying == true)
                bridge.cancelCatalogRefresh()
                XCTAssertEqual(manager.workspaceChooserPresentation, idle, "idle must publish before held I/O returns")
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).recovery, .idle)
                bridge.afterCatalogReloadForTesting = nil
                gate.release()
                await window.joinDomainWorkspaceBridgeForTesting()
                XCTAssertEqual(manager.workspaceChooserPresentation, idle)
            }
        }

        func testCloseWhileRetryHeldRejectsNewRefreshAndSubscriptionRevival() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                let (route, recorder) = f.makeRecordedRoute(for: window)
                route.evaluateInitialRouteIfNeeded()
                let routeStart = recorder.routes.count
                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                window.restartDomainWorkspaceProjectionForTesting()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                try await f.wait(events.resolution(through: snapshot.publicationSequence))
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let gate = f.makeGate()
                let entered = Signal("retry runtime I/O completed before close")
                let heldIO = f.startOwned { await gate.wait() }
                bridge.afterCatalogReloadForTesting = {
                    entered.fire()
                    await heldIO.value
                }
                manager.retryWorkspaceChooser()
                try await f.wait(entered)
                let presentationAtClose = manager.workspaceChooserPresentation
                let emissionCount = chooser.emitted.count
                let generationAtClose = bridge.projectionObservationStateForTesting.generation
                let activeAtClose = manager.activeWorkspaceID
                window.beginClose()
                var newRefreshes = 0
                bridge.afterCatalogReloadForTesting = { newRefreshes += 1 }
                bridge.requestCatalogRefresh(isRetry: false)
                manager.retryWorkspaceChooser()
                await f.awaitCatalogRefresh(window)
                XCTAssertEqual(newRefreshes, 0, "even nonretry refresh must be rejected before runtime I/O")
                bridge.stop()
                bridge.start()
                XCTAssertFalse(bridge.hasActiveSubscriptionForTesting, "close cannot revive the subscription")
                bridge.afterCatalogReloadForTesting = nil
                gate.release()
                await window.joinDomainWorkspaceBridgeForTesting()
                try await f.acknowledgeRouteConsumption(recorder)
                XCTAssertEqual(chooser.emitted.count, emissionCount)
                XCTAssertEqual(manager.workspaceChooserPresentation, presentationAtClose)
                XCTAssertEqual(bridge.projectionObservationStateForTesting.generation, generationAtClose)
                XCTAssertEqual(manager.activeWorkspaceID, activeAtClose)
                XCTAssertFalse(manager.test_isPollTimerActive)
                XCTAssertEqual(try chooser.consume(.expanded(collection: .saved, searchText: "")).kind, .ready)
                f.assertNoUnsolicitedSelection(recorder, routeStart: routeStart, context: "closed held retry")
            }
        }

        func testHeldOldRunRetryCannotCreditRestartedRun() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                window.restartDomainWorkspaceProjectionForTesting()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                try await f.wait(events.resolution(through: snapshot.publicationSequence))
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let oldRun = try XCTUnwrap(bridge.projectionObservationStateForTesting.runID)
                let gate = f.makeGate()
                let entered = Signal("old run real retry reload returned")
                let heldIO = f.startOwned { await gate.wait() }
                bridge.afterCatalogReloadForTesting = {
                    entered.fire()
                    await heldIO.value
                }
                manager.retryWorkspaceChooser()
                try await f.wait(entered)
                bridge.stop()
                XCTAssertEqual(manager.workspaceChooserPresentation.failure?.recovery, .idle)
                bridge.afterCatalogReloadForTesting = nil
                manager.setCatalogRecordDecodeFailureForTesting(nil)
                window.restartDomainWorkspaceProjectionForTesting()
                let checkpoint = try await f.awaitCatalogProjection(window)
                XCTAssertNotEqual(checkpoint.runID, oldRun)
                XCTAssertEqual(checkpoint.catalogReceipt?.kind, .full)
                let presentation = manager.workspaceChooserPresentation
                let emissions = chooser.emitted.count
                let applications = events.catalogCheckpoints.count
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).orderedIDs, [Fixture.aardvarkID, Fixture.requestedID])
                gate.release()
                await window.joinDomainWorkspaceBridgeForTesting()
                XCTAssertEqual(bridge.projectionObservationStateForTesting.generation, checkpoint.generation)
                XCTAssertEqual(events.catalogCheckpoints.count, applications, "old completion cannot credit the new run")
                XCTAssertEqual(chooser.emitted.count, emissions)
                XCTAssertEqual(manager.workspaceChooserPresentation, presentation)
            }
        }

        func testFailedSaveReconciliationRejectsStaleApplicationsAndKeepsFullRequiredFence() async throws {
            // Delegates to the real reconciliation routine; does not simulate a persistence save failure.
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                await window.joinDomainWorkspaceBridgeForTesting()
                let before = manager.workspaceChooserPresentation
                let generation = manager.domainCatalogReconciliationGeneration
                let applications = events.catalogCheckpoints.count
                let snapshot = await f.runtime.workspaceStore.snapshot()
                manager.workspaces = try f.decoded(snapshot)
                let system = try XCTUnwrap(snapshot.workspaces.first { $0.document.workspaceID == Fixture.defaultID })
                var reads = 0
                manager.beforeFailedSaveCatalogApplicationForTesting = { actual in
                    reads += 1
                    // A real baseline-only outcome can raise the floor without reconciling membership.
                    manager.applyDomainAuthorityBaseline(
                        workspaceID: Fixture.defaultID, revisions: system.revisions, digest: system.document.contentDigest,
                        health: system.health, catalogRevision: actual.catalogRevision + 1
                    )
                }
                let reconciled = await manager.reconcileDuplicateCleanupAuthorityAfterFailedSaveForTesting()
                manager.beforeFailedSaveCatalogApplicationForTesting = nil
                XCTAssertFalse(reconciled, "rejected applications must not be reported as reconciled")
                XCTAssertEqual(reads, 2, "one current refetch, then terminal rejection")
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, generation)
                XCTAssertEqual(events.catalogCheckpoints.count, applications)
                XCTAssertEqual(manager.workspaceChooserPresentation.failure?.kind, .catalogChangedDuringRefresh)
                guard case let .ready(retained, .failed(failure)) = manager.workspaceChooserPresentation,
                      case let .ready(original, _) = before
                else { return XCTFail("rejection must retain accepted rows with a warning") }
                XCTAssertEqual(retained, original)
                XCTAssertEqual(failure.recovery, .idle)
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).orderedIDs, [Fixture.aardvarkID, Fixture.requestedID])
                let covering = f.catalog(snapshot, sequence: snapshot.publicationSequence, catalogRevision: snapshot.catalogRevision + 1)
                let metadata = manager.applyDomainWorkspaceCatalog(
                    covering, projection: .metadata(baselineGeneration: generation), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .decodedModels
                )
                XCTAssertEqual(metadata.rejection, .fullProjectionRequired, "rejected repair must leave self-echo/metadata fenced")
                let full = try manager.applyDomainWorkspaceCatalog(
                    covering, projection: .full(f.decoded(covering)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .decodedModels
                )
                XCTAssertEqual(full.receipt?.kind, .full)
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
                XCTAssertNotNil(manager.applyDomainWorkspaceCatalog(
                    covering, projection: .metadata(baselineGeneration: manager.domainCatalogReconciliationGeneration),
                    preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels
                ).receipt, "only accepted full reconciliation clears the fence")
            }
        }

        func testCloseBeforeFirstCatalogRejectsProjectionAndKeepsLoadingCaptureIndependent() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                let (route, recorder) = f.makeRecordedRoute(for: window)
                route.evaluateInitialRouteIfNeeded()
                let routeStart = recorder.routes.count
                let snapshot = await f.runtime.workspaceStore.snapshot()
                let models = try f.decoded(snapshot)
                let beforeIDs = manager.workspaces.map(\.id)
                let emissions = chooser.emitted.count
                let entry = f.restoreEntry(for: Fixture.requestedID, window: window)
                var restoreCompletions = 0
                window.applyWindowRestoreEntry(entry) { restoreCompletions += 1 }
                XCTAssertEqual(window.sessionCaptureCandidate().entry?.workspaceID, Fixture.requestedID)
                window.beginClose()
                XCTAssertEqual(restoreCompletions, 1)
                XCTAssertEqual(manager.applyDomainWorkspaceCatalog(
                    snapshot, projection: .full(models), preferredActiveWorkspaceID: Fixture.requestedID,
                    rootMapPolicy: .decodedModels
                ).rejection, .closing)
                XCTAssertFalse(manager.applyDomainWorkspaceProjection(
                    [], fileURLsByWorkspaceID: [:], revisionsByWorkspaceID: [:], digestsByWorkspaceID: [:],
                    healthByWorkspaceID: [:], catalogRevision: snapshot.catalogRevision,
                    preferredActiveWorkspaceID: Fixture.requestedID, publicationSequence: snapshot.publicationSequence
                ))
                XCTAssertFalse(manager.applyDomainAuthorityMetadataProjection(
                    revisionsByWorkspaceID: [:], digestsByWorkspaceID: [:], healthByWorkspaceID: [:],
                    catalogRevision: snapshot.catalogRevision, publicationSequence: snapshot.publicationSequence
                ))
                manager.reportDomainCatalogFailure(.catalogChangedDuringRefresh, snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt())
                manager.retryWorkspaceChooser()
                window.restartDomainWorkspaceProjectionForTesting()
                await window.joinDomainWorkspaceBridgeForTesting()
                try await f.acknowledgeRouteConsumption(recorder)
                XCTAssertEqual(manager.workspaces.map(\.id), beforeIDs)
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, 0)
                XCTAssertEqual(chooser.emitted.count, emissions)
                for query in [WorkspaceChooserQuery.compact(maxRecent: 5), .expanded(collection: .saved, searchText: "")] {
                    XCTAssertEqual(try chooser.consume(query).kind, .loading)
                    XCTAssertEqual(try chooser.consume(query).orderedIDs, [])
                }
                XCTAssertNil(manager.activeWorkspaceID)
                XCTAssertFalse(manager.test_isPollTimerActive)
                XCTAssertNil(f.projectionState(for: window).runID)
                XCTAssertNil(f.projectionState(for: window).catalogCheckpoint)
                let candidate = window.sessionCaptureCandidate()
                XCTAssertEqual(candidate.entry?.workspaceID, Fixture.requestedID, "loading cannot overwrite protected capture")
                XCTAssertTrue(WindowSessionSnapshotBuilder.build(
                    version: 4, candidates: [candidate], excludedWindowIDs: [window.windowID]
                ).windows.isEmpty, "explicit close remains excluded from capture")
                f.assertNoUnsolicitedSelection(recorder, routeStart: routeStart, context: "close before first catalog")
            }
        }

        func testReentrantCloseDuringIssueClearanceCannotPublishReadyOrCreditCheckpoint() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                manager.setCatalogRecordDecodeFailureForTesting { $0 == Fixture.aardvarkID ? InjectedDecodeFailure() : nil }
                window.restartDomainWorkspaceProjectionForTesting()
                let snapshot = await f.runtime.workspaceStore.snapshot()
                try await f.wait(events.resolution(through: snapshot.publicationSequence))
                XCTAssertTrue(manager.reportDomainCatalogFailure(
                    .modelProjection("catalog-wide failure"),
                    snapshot: snapshot,
                    attempt: manager.beginDomainCatalogAttempt()
                ))
                XCTAssertNotNil(manager.domainWorkspaceAuthorityIssue)
                let acceptedCount = events.catalogCheckpoints.count
                let generation = f.projectionState(for: window).generation
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let closed = Signal("close reentered during covered issue clearance")
                var emissionsAtClose: Int?
                var presentationAtClose: WorkspaceChooserPresentation?
                let observation = manager.events.domainWorkspaceAuthorityIssueChanges.sink { issue in
                    guard issue == nil else { return }
                    window.beginClose()
                    emissionsAtClose = chooser.emitted.count
                    presentationAtClose = manager.workspaceChooserPresentation
                    closed.fire()
                }
                defer { observation.cancel() }
                manager.setCatalogRecordDecodeFailureForTesting(nil)
                manager.retryWorkspaceChooser()
                try await f.wait(closed)
                await window.joinDomainWorkspaceBridgeForTesting()
                XCTAssertEqual(chooser.emitted.count, emissionsAtClose)
                XCTAssertEqual(manager.workspaceChooserPresentation, presentationAtClose)
                XCTAssertEqual(events.catalogCheckpoints.count, acceptedCount, "close must fence the returning caller's acceptance checkpoint")
                XCTAssertEqual(bridge.projectionObservationStateForTesting.generation, generation)
                XCTAssertNil(manager.activeWorkspaceID)
                XCTAssertFalse(manager.test_isPollTimerActive)
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).kind, .ready)
            }
        }

        func testCloseFromReadyEmissionDoesNotCreditReturningBridgeCheckpoint() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let closed = Signal("close from accepted chooser emission")
                var acceptedBeforeClose: WorkspaceChooserPresentation?
                var emissionCount: Int?
                var observed: [WorkspaceChooserPresentation] = []
                let observation = manager.events.workspaceChooserPresentationChanges.sink { value in
                    observed.append(value)
                    guard case .ready = value else { return }
                    acceptedBeforeClose = value
                    emissionCount = observed.count
                    window.beginClose()
                    closed.fire()
                }
                defer { observation.cancel() }
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.wait(closed)
                await window.joinDomainWorkspaceBridgeForTesting()
                XCTAssertEqual(manager.workspaceChooserPresentation, acceptedBeforeClose, "the ready emission preceded close")
                XCTAssertEqual(observed.count, emissionCount, "no further chooser publication after close")
                XCTAssertEqual(chooser.emitted, observed, "subscriber order cannot change the emitted content")
                XCTAssertTrue(events.catalogCheckpoints.isEmpty, "the returning Bridge cannot credit an application after close")
                XCTAssertEqual(bridge.projectionObservationStateForTesting.generation, 0)
                XCTAssertFalse(manager.test_isPollTimerActive)
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 5)).orderedIDs, [Fixture.aardvarkID, Fixture.requestedID])
            }
        }

        // MARK: #1142 Slice 6 — production mutations and chooser policy

        func testRealAuthorityMembershipAndLibraryOpenUpdateBothChooserQueries() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                let compact = WorkspaceChooserQuery.compact(maxRecent: 10)
                let expanded = WorkspaceChooserQuery.expanded(collection: .saved, searchText: "")
                for query in [compact, expanded] {
                    XCTAssertEqual(try chooser.consume(query).orderedIDs, [Fixture.aardvarkID, Fixture.requestedID])
                }

                let inserted = try await f.commitWorkspace(named: "M inserted", window: window)
                for query in [compact, expanded] {
                    XCTAssertEqual(try chooser.consume(query).orderedIDs, [Fixture.aardvarkID, inserted.id, Fixture.requestedID])
                }
                f.releaseAllGates()
                let requested = try XCTUnwrap(manager.workspace(withID: Fixture.requestedID))
                let oldRecency = requested.lastUsed
                let opened = await manager.openWorkspaceFromLibrary(requested)
                XCTAssertTrue(opened.didSwitch)
                XCTAssertGreaterThan(try XCTUnwrap(manager.workspace(withID: requested.id)).lastUsed, oldRecency)
                for query in [compact, expanded] {
                    XCTAssertEqual(try chooser.consume(query).orderedIDs, [requested.id, Fixture.aardvarkID, inserted.id])
                }
                let deleted = try await manager.deleteWorkspaceAsync(XCTUnwrap(manager.workspace(withID: inserted.id)))
                XCTAssertTrue(deleted)
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                for query in [compact, expanded] {
                    XCTAssertEqual(try chooser.consume(query).orderedIDs, [requested.id, Fixture.aardvarkID])
                }
            }
        }

        func testProductionChooserRankingSearchVisibilityAndLibraryCollectionTransitions() async throws {
            var newest = Fixture.model(id: UUID(), name: "Z newest")
            newest.lastUsed = Date(timeIntervalSince1970: 1_780_000_020)
            var alphaLow = try Fixture.model(id: XCTUnwrap(UUID(uuidString: "10000000-0000-0000-0000-000000000001")), name: "alpha")
            var alphaHigh = try Fixture.model(id: XCTUnwrap(UUID(uuidString: "20000000-0000-0000-0000-000000000001")), name: "ALPHA")
            var beta = Fixture.model(id: UUID(), name: "Beta")
            alphaLow.lastUsed = Date(timeIntervalSince1970: 1_780_000_010)
            alphaHigh.lastUsed = alphaLow.lastUsed
            beta.lastUsed = alphaLow.lastUsed
            let parent = FileManager.default.temporaryDirectory.appendingPathComponent("Chooser-search-\(UUID())")
            let folder = parent.appendingPathComponent("CaseNeedle")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: parent) }
            beta.repoPaths = [folder.path]
            beta.isSavedWorkspace = true
            var hidden = Fixture.model(id: UUID(), name: "Hidden")
            hidden.isHiddenInMenus = true
            hidden.lastUsed = Date(timeIntervalSince1970: 1_780_000_050)
            var temporary = Fixture.model(id: UUID(), name: "Temporary")
            temporary.isSavedWorkspace = false
            temporary.lastUsed = Date(timeIntervalSince1970: 1_780_000_060)
            let seeds = [Fixture.standardSeeds[0], alphaHigh, hidden, beta, newest, temporary, alphaLow]
            try await Fixture.run(seeds: seeds) { f in
                let (window, manager, chooser, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                await manager.awaitWorkspaceOpeningAvailabilityForTesting()
                let saved = WorkspaceChooserQuery.expanded(collection: .saved, searchText: "")
                let temp = WorkspaceChooserQuery.expanded(collection: .temporary, searchText: "")
                let ranked = [newest.id, alphaLow.id, alphaHigh.id, beta.id]
                XCTAssertEqual(try chooser.consume(saved).orderedIDs, ranked, "recency, localized name, then UUID")
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 2)).orderedIDs, [newest.id, alphaLow.id])
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 0)).orderedIDs, [])
                XCTAssertEqual(try chooser.consume(temp).orderedIDs, [temporary.id])
                let name = try chooser.consume(.expanded(collection: .saved, searchText: " \nAlPhA\t "))
                XCTAssertEqual(name.orderedIDs, [alphaLow.id, alphaHigh.id])
                XCTAssertEqual(name.trimmedQuery, "AlPhA")
                let path = try chooser.consume(.expanded(collection: .saved, searchText: "  caseneedle\n"))
                XCTAssertEqual(path.orderedIDs, [beta.id])
                let noMatch = try chooser.consume(.expanded(collection: .saved, searchText: "  absent  "))
                XCTAssertEqual(noMatch.kind, .ready)
                XCTAssertEqual(noMatch.orderedIDs, [])
                XCTAssertEqual(noMatch.collection, .saved)
                XCTAssertEqual(noMatch.trimmedQuery, "absent")
                XCTAssertNil(noMatch.failure)
                XCTAssertEqual(try chooser.consume(.expanded(collection: .saved, searchText: " \n\t")).orderedIDs, ranked)

                try await manager.setWorkspaceLibraryMembership(XCTUnwrap(manager.workspace(withID: newest.id)), saved: false)
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                XCTAssertEqual(try chooser.consume(saved).orderedIDs, [alphaLow.id, alphaHigh.id, beta.id])
                XCTAssertEqual(try chooser.consume(temp).orderedIDs, [temporary.id, newest.id])
                XCTAssertEqual(try chooser.consume(.compact(maxRecent: 2)).orderedIDs, [alphaLow.id, alphaHigh.id])
                try await manager.setWorkspaceLibraryMembership(XCTUnwrap(manager.workspace(withID: newest.id)), saved: true)
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                XCTAssertEqual(try chooser.consume(saved).orderedIDs, ranked)
                XCTAssertEqual(try chooser.consume(temp).orderedIDs, [temporary.id])
            }
        }

        func testLocalDeltasPreserveIncompleteWarningsAndUntouchedRetainedMembership() async throws {
            let introduced = Fixture.model(id: UUID(), name: "C partial-only")
            for retainsComplete in [false, true] {
                try await Fixture.run(seeds: Fixture.standardSeeds + [introduced]) { f in
                    let manager = f.makeManager()
                    let chooser = f.makeChooserRecorder(manager: manager)
                    let base = await f.runtime.workspaceStore.snapshot()
                    if retainsComplete {
                        let complete = f.catalog(base, sequence: 10, catalogRevision: 10, dropping: [introduced.id])
                        XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                            complete, projection: .full(f.decoded(complete)), preferredActiveWorkspaceID: nil,
                            rootMapPolicy: .snapshotMetadata
                        ).receipt)
                    }
                    let partial = f.catalog(
                        base, sequence: 11, catalogRevision: 11,
                        dropping: [Fixture.requestedID], unavailable: [Fixture.requestedID]
                    )
                    let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                        partial, projection: .full(f.decoded(partial)), preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .snapshotMetadata
                    ).receipt)
                    let failure = try XCTUnwrap(receipt.completeness.failure)
                    let saved = WorkspaceChooserQuery.expanded(collection: .saved, searchText: "")
                    let compact = WorkspaceChooserQuery.compact(maxRecent: 10)
                    let expected = retainsComplete ? [Fixture.aardvarkID] : [Fixture.aardvarkID, introduced.id]
                    let before = try chooser.consume(saved)
                    XCTAssertEqual(before.orderedIDs, expected)
                    XCTAssertEqual(before.failureID, failure.id)
                    XCTAssertEqual(manager.workspaces.contains { $0.id == Fixture.requestedID }, retainsComplete, "retain only a last-known accepted unavailable member")
                    XCTAssertTrue(manager.workspaces.contains { $0.id == introduced.id })

                    let a = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == Fixture.aardvarkID })
                    manager.workspaces[a].lastUsed = Date(timeIntervalSince1970: 1_780_000_100)
                    let local = manager.createWorkspace(name: "Local temporary", repoPaths: [], ephemeral: true, savedInLibrary: false)
                    for query in [saved, compact] {
                        let consumed = try chooser.consume(query)
                        XCTAssertEqual(consumed.orderedIDs, expected)
                        XCTAssertEqual(consumed.source, before.source)
                        XCTAssertEqual(consumed.failure, failure, "local deltas never recertify the incomplete reconciliation")
                    }
                    XCTAssertEqual(try chooser.consume(.expanded(collection: .temporary, searchText: "")).orderedIDs, [local.id])
                    guard case let .ready(rows, .failed(warning)) = manager.workspaceChooserPresentation else {
                        return XCTFail("local changes must preserve warning and accepted rows")
                    }
                    XCTAssertEqual(rows.workspaces.first { $0.id == Fixture.aardvarkID }?.lastUsed, Date(timeIntervalSince1970: 1_780_000_100))
                    XCTAssertEqual(warning, failure)

                    // The partial-only row is not a local insertion; editing it must not add it to retained membership.
                    let c = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == introduced.id })
                    manager.workspaces[c].currentPromptText = "local edit to partial row"
                    manager.workspaces.removeAll { $0.id == Fixture.aardvarkID }
                    let remaining = retainsComplete ? [] : [introduced.id]
                    if case let .ready(catalog, _) = manager.workspaceChooserPresentation {
                        XCTAssertEqual(catalog.workspaces.contains { $0.id == Fixture.requestedID }, retainsComplete)
                    }
                    for query in [saved, compact] {
                        let consumed = try chooser.consume(query)
                        XCTAssertEqual(consumed.orderedIDs, remaining, "a local removal leaves only available, accepted rows")
                        XCTAssertEqual(consumed.source, before.source)
                        XCTAssertEqual(consumed.failure, failure)
                    }
                }
            }
        }

        func testAcceptedCatalogPreservesOwnedEphemeralsAndPendingCreationButNotLegacyGhost() async throws {
            let ghost = Fixture.model(id: UUID(), name: "Legacy ghost")
            try await Fixture.run(seeds: Fixture.standardSeeds + [ghost]) { f in
                try await f.deleteAndRestoreLegacyGhost(ghost)
                let manager = f.makeManager()
                let chooser = f.makeChooserRecorder(manager: manager)
                XCTAssertNil(manager.workspace(withID: ghost.id), "authority-backed constructor skips legacy ghost")
                manager.workspaces = [ghost]
                let base = await f.runtime.workspaceStore.snapshot()
                let gate = f.makeGate()
                let prepared = Signal("pending creation stopped before authority publication")
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { _, _, _ in
                    await prepared.fire()
                    await gate.wait()
                }
                defer { manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil) }
                let pending = manager.createWorkspace(name: "Pending saved", repoPaths: [])
                let join = f.startOwned { await manager.finishWorkspaceCreation(workspaceIDs: [pending.id]) }
                try await f.wait(prepared)
                let local = manager.createWorkspace(name: "Local temporary", repoPaths: [], ephemeral: true, savedInLibrary: false)
                var decoded = try f.decoded(base)
                let incoming = try XCTUnwrap(decoded.firstIndex { $0.id == Fixture.requestedID })
                decoded[incoming].isEphemeral = true
                let receipt = try XCTUnwrap(manager.applyDomainWorkspaceCatalog(
                    base, projection: .full(decoded), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels
                ).receipt)
                XCTAssertEqual(receipt.completeness, .complete)
                XCTAssertNil(manager.workspace(withID: ghost.id), "legacy membership is not a pending creation")
                XCTAssertNil(manager.workspace(withID: Fixture.requestedID), "incoming ephemeral is excluded")
                XCTAssertNotNil(manager.workspace(withID: pending.id), "owned pending publication survives")
                XCTAssertNotNil(manager.workspace(withID: local.id), "local ephemeral survives")
                for query in [WorkspaceChooserQuery.compact(maxRecent: 10), .expanded(collection: .saved, searchText: "")] {
                    XCTAssertEqual(try chooser.consume(query).orderedIDs, [pending.id, Fixture.aardvarkID])
                }
                XCTAssertEqual(try chooser.consume(.expanded(collection: .temporary, searchText: "")).orderedIDs, [local.id])
                gate.release()
                await join.value
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                let current = await f.runtime.workspaceStore.snapshot()
                XCTAssertTrue(current.workspaces.contains { $0.document.workspaceID == pending.id }, "the real creation completes")
            }
        }

        func testPassivePinnedCatalogFollowsOwningWindowUnpinArchiveAndRestore() async throws {
            var seeds = Fixture.standardSeeds
            let targetWorkspaceIndex = try XCTUnwrap(seeds.firstIndex { $0.id == Fixture.aardvarkID })
            var target = ComposeTabState(name: "Archive target")
            let sessionID = UUID()
            target.activeAgentSessionID = sessionID
            target.isPinned = true
            seeds[targetWorkspaceIndex].composeTabs.append(target)
            try await Fixture.run(seeds: seeds) { f in
                let initial = await f.runtime.workspaceStore.snapshot()
                let registered = try XCTUnwrap(initial.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                var located = try JSONDecoder().decode(WorkspaceModel.self, from: registered.document.documentBytes)
                located.customStoragePath = registered.document.fileURL.deletingLastPathComponent()
                let seedClient = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -1363)
                let locationSaved = try await seedClient.save(
                    located,
                    fileURL: registered.document.fileURL,
                    expectedWorkspaceRevision: registered.revisions.workingRevision,
                    expectedContentDigest: registered.document.contentDigest
                )
                XCTAssertEqual(locationSaved.disposition, .applied)
                let payload = AgentSession(
                    id: sessionID,
                    workspaceID: located.id,
                    composeTabID: target.id,
                    name: target.name,
                    agentKind: AgentProviderKind.claudeCode.rawValue
                )
                let payloadURL = try await AgentSessionDataService.shared.saveAgentSession(payload, for: located)
                XCTAssertEqual(
                    payloadURL.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL,
                    registered.document.fileURL.deletingLastPathComponent().standardizedFileURL
                )
                let owner = f.makeWindow()
                let mirror = f.makeWindow()
                for window in [owner, mirror] {
                    await window.workspaceManager.awaitInitialized()
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                }
                let selected = try XCTUnwrap(owner.workspaceManager.workspace(withID: Fixture.aardvarkID))
                let switched = await owner.workspaceManager.switchWorkspace(to: selected, saveState: false)
                XCTAssertTrue(switched.didSwitch)
                let restored = await owner.agentModeViewModel.ensureSessionReady(tabID: target.id, reconnectActiveProviders: false)
                XCTAssertEqual(restored.activeAgentSessionID, sessionID)
                XCTAssertTrue(restored.qualifiedRestorationReadiness.isAuthoritative)
                XCTAssertEqual(owner.agentModeViewModel.ownerValidatedSessionIndex[sessionID]?.tabID, target.id)
                let ownerHost = owner.agentModeViewModel.runtimeHost
                XCTAssertTrue(ownerHost.scope.sessions[target.id] === restored)
                XCTAssertFalse(mirror.agentModeViewModel.runtimeHost === ownerHost)
                XCTAssertNotEqual(mirror.workspaceManager.activeWorkspaceID, selected.id)
                XCTAssertEqual(mirror.workspaceManager.workspace(withID: selected.id)?.composeTabs.last?.isPinned, true)
                let originalMirrorVersion = mirror.workspaceManager.debugStateVersionForWorkspace(selected.id)
                let organizer = OpenWindowsAgentSessionOrganizer(windows: { [owner, mirror] })

                @MainActor
                func acknowledgeOwnerSave() async throws {
                    // A real owner persistence acknowledgement, not a test-only queue flush.
                    let outcome = await owner.workspaceManager.pollAndSaveStateWithOutcomeAsync()
                    XCTAssertTrue(outcome.acceptedForLifecycleAdmission, "\(outcome)")
                    for window in [owner, mirror] {
                        try await f.awaitCaughtUpWithCatalogBaseline(window)
                    }
                }
                @MainActor
                func assertCarrier(archived: Bool) async throws {
                    let catalog = await f.runtime.workspaceStore.snapshot()
                    let record = try XCTUnwrap(catalog.workspaces.first { $0.document.workspaceID == selected.id })
                    let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: record.document.documentBytes)
                    let disk = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: record.document.fileURL))
                    let ownerProjection = try XCTUnwrap(owner.workspaceManager.workspace(withID: selected.id))
                    let mirrorProjection = try XCTUnwrap(mirror.workspaceManager.workspace(withID: selected.id))
                    for (source, workspace) in [("canonical", canonical), ("disk", disk), ("owner", ownerProjection), ("mirror", mirrorProjection)] {
                        XCTAssertEqual(workspace.composeTabs.contains { $0.id == target.id }, !archived, source)
                        XCTAssertEqual(workspace.stashedTabs.contains { $0.tab.id == target.id }, archived, source)
                        let carrier = try XCTUnwrap(
                            workspace.composeTabs.first { $0.id == target.id }
                                ?? workspace.stashedTabs.first { $0.tab.id == target.id }?.tab
                        )
                        XCTAssertFalse(carrier.isPinned, source)
                        XCTAssertEqual(carrier.activeAgentSessionID, sessionID, source)
                    }
                    XCTAssertEqual(organizer.state(of: sessionID)?.isArchived, archived)
                    XCTAssertEqual(
                        mirror.workspaceManager.debugStateVersionForWorkspace(selected.id),
                        originalMirrorVersion,
                        "A passive catalog must not request a repair of another window's accepted mutation"
                    )
                }

                XCTAssertEqual(organizer.setPinned(false, sessionIDs: [sessionID]), [sessionID])
                try await acknowledgeOwnerSave()
                try await assertCarrier(archived: false)
                let archived = await organizer.archive([sessionID], isAuthorized: { _ in true })
                XCTAssertEqual(archived.archived, [sessionID])
                try await acknowledgeOwnerSave()
                try await assertCarrier(archived: true)

                // A later full catalog projection must not re-arm the old pin or revive its tab.
                var unrelated = try XCTUnwrap(owner.workspaceManager.workspace(withID: Fixture.requestedID))
                unrelated.name = "Unrelated catalog update"
                let before = await f.runtime.workspaceStore.snapshot()
                let prior = try XCTUnwrap(before.workspaces.first { $0.document.workspaceID == unrelated.id })
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -1363)
                let saved = try await client.save(
                    unrelated,
                    fileURL: prior.document.fileURL,
                    expectedWorkspaceRevision: prior.revisions.workingRevision,
                    expectedContentDigest: prior.document.contentDigest
                )
                XCTAssertEqual(saved.disposition, .applied)
                for window in [owner, mirror] {
                    try await f.awaitCatalogProjection(window)
                }
                try await assertCarrier(archived: true)

                // Archive undo uses this same unarchive owner path; verify canonical and disk readback.
                let unarchived = await organizer.unarchive([sessionID], isAuthorized: { _ in true })
                XCTAssertEqual(unarchived.restored, [sessionID])
                XCTAssertTrue(unarchived.failures.isEmpty)
                // No caller-triggered save may be needed to make an acknowledged restore durable.
                for window in [owner, mirror] {
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                }
                try await assertCarrier(archived: false)
                await owner.workspaceManager.debugDrainScheduledSaves()
                for window in [owner, mirror] {
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                }
                try await assertCarrier(archived: false)
            }
        }

        func testCanonicalOversightDisplaySurvivesRestoreRenameAndPresenterDeparture() async throws {
            var seeds = Fixture.standardSeeds
            let index = try XCTUnwrap(seeds.firstIndex { $0.id == Fixture.aardvarkID })
            let sessionID = UUID()
            let tab = ComposeTabState(name: "Restored oversight lane", activeAgentSessionID: sessionID)
            seeds[index].composeTabs.append(tab)
            try await Fixture.run(seeds: seeds) { fixture in
                let window = fixture.makeWindow()
                let workspaceManager = window.workspaceManager
                let vm = window.agentModeViewModel
                await workspaceManager.awaitInitialized()
                try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                let workspace = try XCTUnwrap(workspaceManager.workspace(withID: Fixture.aardvarkID))
                let payload = AgentSession(id: sessionID, workspaceID: workspace.id, composeTabID: tab.id, name: tab.name)
                _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace)
                let opened = await workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                XCTAssertTrue(opened.didSwitch)
                let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                let host = try XCTUnwrap(adopted ? vm.runtimeHost : nil)
                fixture.ownAgentHostForCleanup(host)
                let restored = await vm.ensureSessionReady(tabID: tab.id, reconnectActiveProviders: false, expectedWorkspaceID: workspace.id)
                XCTAssertEqual(restored.activeAgentSessionID, sessionID)
                let links = try XCTUnwrap(host.scope.linkExecution)
                let endpoint = try XCTUnwrap(links.agentSessionLinkObserverEndpoint(tabID: tab.id))
                let manager = WindowStatesManager.shared
                let restoredCandidate = try XCTUnwrap(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: true))
                XCTAssertEqual(restoredCandidate.displayName, tab.name)
                XCTAssertEqual(restoredCandidate.locationLabel, "\(workspace.name) (main)")

                window.promptManager.renameComposeTab(tab.id, to: "Renamed oversight lane")
                workspaceManager.renameWorkspace(workspace, newName: "Renamed oversight workspace")
                await workspaceManager.debugDrainScheduledSaves()
                try await AsyncTestWait.waitUntil("local renames reached canonical workspace metadata") {
                    let metadata = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspace.id)?.document.metadata
                    return metadata?.name == "Renamed oversight workspace"
                        && metadata?.contexts.first(where: { $0.identity.contextID == tab.id })?.name == "Renamed oversight lane"
                }
                try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                let candidates = manager.sessionLinkHost.agentSessionLinkCandidates(forSessionIDs: [sessionID], includeLocation: true)[sessionID]
                XCTAssertEqual(candidates?.count, 1)
                let renamed = try XCTUnwrap(candidates?.first)
                XCTAssertEqual(renamed.domainEndpoint, endpoint)
                XCTAssertEqual(renamed.displayName, "Renamed oversight lane")
                XCTAssertEqual(renamed.locationLabel, "Renamed oversight workspace (main)")

                // Labels come from the live binding, even when its checkout is not on disk.
                let worktreeID = UUID().uuidString
                vm.test_commitWorktreeBindings([.init(
                    id: worktreeID, repositoryID: worktreeID, repoKey: "test",
                    logicalRootPath: workspace.repoPaths.first ?? "/nonexistent/test-root", worktreeID: worktreeID,
                    worktreeRootPath: "/nonexistent/oversight-test-worktree", visualLabel: "Review checkout", source: "test"
                )], to: restored)
                let bound = try XCTUnwrap(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: true))
                XCTAssertEqual(bound.locationLabel, "Review checkout")
                try assertNewLaneUpdate(target: bound, label: "Review checkout: Renamed oversight lane")
                vm.test_commitWorktreeBindings([], to: restored)

                let other = try XCTUnwrap(workspaceManager.workspace(withID: Fixture.requestedID))
                let switched = await workspaceManager.requestWorkspaceSwitch(to: other, silent: true)
                XCTAssertTrue(switched.didSwitch)
                let otherReady = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: other.id)
                XCTAssertTrue(otherReady)
                XCTAssertFalse(host.scope.presentation.hasPresenter(for: restored))
                let retained = try XCTUnwrap(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: true))
                XCTAssertEqual(retained.displayName, renamed.displayName)
                XCTAssertEqual(retained.locationLabel, renamed.locationLabel)

                // Take the external editor's revision only after the outgoing window's writes.
                // Working-document commits are tracked separately from scheduled saves.
                try await fixture.acknowledgeWindowObservers(window)
                await workspaceManager.debugDrainScheduledSaves()
                await workspaceManager.debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: workspace.id)
                try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                let authority = DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: -1828)
                let snapshot = await authority.canonicalWorkspaceSnapshot(workspace.id)
                let record = try XCTUnwrap(snapshot)
                var changed = try JSONDecoder().decode(WorkspaceModel.self, from: record.document.documentBytes)
                changed.name = "Canonical workspace name"
                let tabIndex = try XCTUnwrap(changed.composeTabs.firstIndex { $0.id == tab.id })
                changed.composeTabs[tabIndex].name = "Canonical lane name"
                let saved = try await authority.save(
                    changed, fileURL: record.document.fileURL, expectedWorkspaceRevision: record.revisions.workingRevision,
                    expectedContentDigest: record.document.contentDigest
                )
                guard saved.disposition == .applied else {
                    return XCTFail("Canonical rename failed: \(saved.disposition), \(String(describing: saved.errorCode))")
                }
                try await fixture.awaitCatalogProjection(window)
                let reloaded = try XCTUnwrap(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: true))
                XCTAssertEqual(reloaded.displayName, "Canonical lane name")
                XCTAssertEqual(reloaded.locationLabel, "Canonical workspace name (main)")

                try await assertCanonicalOversightLabelsThroughCoveredReconciliations(
                    window: window, endpoint: endpoint, authority: authority, fixture: fixture
                )
            }
        }

        func testWorkspaceAdoptionMarksReadyAndRecordsLifecycleOwnerBeforeProjectionNotification() async throws {
            try await Fixture.run(seeds: Fixture.standardSeeds) { fixture in
                let window = fixture.makeWindow()
                let workspaceManager = window.workspaceManager
                let vm = window.agentModeViewModel
                await workspaceManager.awaitInitialized()
                try await fixture.awaitCaughtUpWithCatalogBaseline(window)

                let workspace = try XCTUnwrap(workspaceManager.workspace(withID: Fixture.aardvarkID))
                var observations: [(awaiting: Bool, matchesOwner: Bool)] = []
                let observer = NotificationCenter.default.addObserver(
                    forName: .agentSessionLinkOverseerProjectionDidChange,
                    object: vm,
                    queue: nil
                ) { _ in
                    MainActor.assumeIsolated {
                        guard vm.runtimeHost.workspaceActivation?.key.owner.workspaceID == workspace.id else { return }
                        observations.append((
                            awaiting: vm.isAwaitingWorkspaceAdoption,
                            matchesOwner: vm.runtimeHost.workspaceActivation?.lifecycleProjectionOwner === vm.sessionIndexStore
                        ))
                    }
                }
                defer { NotificationCenter.default.removeObserver(observer) }

                let opened = await workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                XCTAssertTrue(opened.didSwitch)
                let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                XCTAssertTrue(adopted)
                fixture.ownAgentHostForCleanup(vm.runtimeHost)

                XCTAssertFalse(observations.isEmpty, "Expected synchronous projection notification during workspace adoption")
                for observed in observations {
                    XCTAssertFalse(observed.awaiting, "Destination must not still report isAwaitingWorkspaceAdoption when projection notifies")
                    XCTAssertTrue(observed.matchesOwner, "Destination must record lifecycleProjectionOwner before projection notifies")
                }
            }
        }

        func testWorkspaceAdoptionReusesUnpinnedRetainedHostWhenActiveTabIsUnloaded() async throws {
            var seeds = Fixture.standardSeeds
            let index = try XCTUnwrap(seeds.firstIndex { $0.id == Fixture.aardvarkID })
            let sessionID1 = UUID()
            let sessionID2 = UUID()
            let tab1 = ComposeTabState(name: "Retained tab", activeAgentSessionID: sessionID1)
            let tab2 = ComposeTabState(name: "Unloaded active tab", activeAgentSessionID: sessionID2)
            seeds[index].composeTabs = [tab1, tab2]
            seeds[index].activeComposeTabID = tab1.id
            try await Fixture.run(seeds: seeds) { fixture in
                let window = fixture.makeWindow()
                let workspaceManager = window.workspaceManager
                let vm = window.agentModeViewModel
                await workspaceManager.awaitInitialized()
                try await fixture.awaitCaughtUpWithCatalogBaseline(window)

                let workspace = try XCTUnwrap(workspaceManager.workspace(withID: Fixture.aardvarkID))
                _ = try await AgentSessionDataService.shared.saveAgentSession(
                    AgentSession(id: sessionID1, workspaceID: workspace.id, composeTabID: tab1.id, name: tab1.name),
                    for: workspace
                )
                _ = try await AgentSessionDataService.shared.saveAgentSession(
                    AgentSession(id: sessionID2, workspaceID: workspace.id, composeTabID: tab2.id, name: tab2.name),
                    for: workspace
                )

                // Visit aardvark and hydrate only tab1, leaving tab2 unloaded.
                let opened = await workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                XCTAssertTrue(opened.didSwitch)
                let adoptedInitial = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                XCTAssertTrue(adoptedInitial)
                let originalHost = vm.runtimeHost
                fixture.ownAgentHostForCleanup(originalHost)
                let restored1 = await vm.ensureSessionReady(tabID: tab1.id, reconnectActiveProviders: false, expectedWorkspaceID: workspace.id)
                XCTAssertEqual(restored1.activeAgentSessionID, sessionID1)
                XCTAssertNil(originalHost.scope.sessions[tab2.id], "tab2 should remain unloaded on originalHost")

                // Switch away to requested so originalHost detaches while retaining tab1.
                let other = try XCTUnwrap(workspaceManager.workspace(withID: Fixture.requestedID))
                let switchedAway = await workspaceManager.requestWorkspaceSwitch(to: other, silent: true)
                XCTAssertTrue(switchedAway.didSwitch)
                let adoptedOther = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: other.id)
                XCTAssertTrue(adoptedOther)

                // Advance aardvark's canonical activeComposeTabID to unloaded tab2 while away.
                await workspaceManager.debugDrainScheduledSaves()
                let authority = DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: -1829)
                let snapshot = await authority.canonicalWorkspaceSnapshot(workspace.id)
                let record = try XCTUnwrap(snapshot)
                var updated = try JSONDecoder().decode(WorkspaceModel.self, from: record.document.documentBytes)
                updated.activeComposeTabID = tab2.id
                let saved = try await authority.save(
                    updated, fileURL: record.document.fileURL,
                    expectedWorkspaceRevision: record.revisions.workingRevision,
                    expectedContentDigest: record.document.contentDigest
                )
                XCTAssertEqual(saved.disposition, .applied)
                try await fixture.awaitCatalogProjection(window)

                // Switching back to aardvark whose active tab is unloaded must re-adopt originalHost
                // (which still owns tab1) instead of creating a duplicate host for the same workspace.
                let reloadedAardvark = try XCTUnwrap(workspaceManager.workspace(withID: Fixture.aardvarkID))
                let switchedBack = await workspaceManager.requestWorkspaceSwitch(to: reloadedAardvark, silent: true)
                XCTAssertTrue(switchedBack.didSwitch)
                let adoptedReturn = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                XCTAssertTrue(adoptedReturn)
                XCTAssertTrue(vm.runtimeHost === originalHost, "Returning to a workspace whose active tab is unloaded must reuse its unpinned retained host")

                let restored2 = await vm.ensureSessionReady(tabID: tab2.id, reconnectActiveProviders: false, expectedWorkspaceID: workspace.id)
                XCTAssertEqual(restored2.activeAgentSessionID, sessionID2)
                XCTAssertTrue(restored2.permitsBoundOperationAndSave)

                let leftAgain = await workspaceManager.requestWorkspaceSwitch(to: other, silent: true)
                XCTAssertTrue(leftAgain.didSwitch)
                let adoptedAway = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: other.id)
                XCTAssertTrue(adoptedAway)

                // The active tab still has its exact writer. An inactive retained tab that
                // cannot present its session must not veto adoption of the active writer.
                restored1.hasLoadedPersistedState = false
                defer { restored1.hasLoadedPersistedState = true }
                let returnedAgain = await workspaceManager.requestWorkspaceSwitch(to: reloadedAardvark, silent: true)
                XCTAssertTrue(returnedAgain.didSwitch)
                let adoptedExactWriter = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                XCTAssertTrue(adoptedExactWriter)
                XCTAssertTrue(vm.runtimeHost === originalHost)
            }
        }

        private func assertCanonicalOversightLabelsThroughCoveredReconciliations(
            window: WindowState, endpoint: DomainAgentSessionLinkEndpointIdentity,
            authority: DomainWorkspaceAuthorityClient, fixture: Fixture
        ) async throws {
            let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
            let workspaceManager = window.workspaceManager
            let manager = WindowStatesManager.shared
            for coveringPreparation in [1, 2] {
                await window.joinDomainWorkspaceBridgeForTesting()
                let previous = try XCTUnwrap(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: true))
                let snapshot = await authority.canonicalWorkspaceSnapshot(endpoint.workspaceID)
                let record = try XCTUnwrap(snapshot)
                let workspaceName = "Covered workspace \(coveringPreparation)"
                let laneName = "Covered lane \(coveringPreparation)"
                var changed = try JSONDecoder().decode(WorkspaceModel.self, from: record.document.documentBytes)
                changed.name = workspaceName
                let tabIndex = try XCTUnwrap(changed.composeTabs.firstIndex { $0.id == endpoint.tabID })
                changed.composeTabs[tabIndex].name = laneName
                let saved = try await authority.save(
                    changed, fileURL: record.document.fileURL, expectedWorkspaceRevision: record.revisions.workingRevision,
                    expectedContentDigest: record.document.contentDigest
                )
                XCTAssertEqual(saved.disposition, .applied)

                let catalog = await fixture.runtime.workspaceStore.snapshot()
                let gate = fixture.makeGate()
                let entered = Signal("preparation held before covering oversight metadata")
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { _ in
                    preparations += 1
                    if preparations < coveringPreparation {
                        XCTAssertTrue(workspaceManager.reportDomainCatalogFailure(
                            .modelProjection("competing attempt before final preparation"), snapshot: catalog,
                            attempt: workspaceManager.beginDomainCatalogAttempt()
                        ))
                        return
                    }
                    entered.fire()
                    await gate.wait()
                }
                defer {
                    bridge.catalogPreparationDidFinishForTesting = nil
                    gate.release()
                }
                window.restartDomainWorkspaceProjectionForTesting()
                try await fixture.wait(entered)
                let covering = try XCTUnwrap(try workspaceManager.applyDomainWorkspaceCatalog(
                    catalog, projection: .full(fixture.decoded(catalog)), preferredActiveWorkspaceID: workspaceManager.activeWorkspaceID,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                XCTAssertEqual(covering.kind, .full)
                let stillRetained = try XCTUnwrap(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: true))
                XCTAssertEqual(stillRetained.displayName, previous.displayName)
                XCTAssertEqual(stillRetained.locationLabel, previous.locationLabel)
                gate.release()

                let accepted = try await fixture.awaitCatalogProjection(window)
                XCTAssertEqual(preparations, coveringPreparation)
                XCTAssertEqual(accepted.catalogReceipt?.kind, .metadata)
                let reloaded = try XCTUnwrap(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: true))
                XCTAssertEqual(reloaded.displayName, laneName)
                XCTAssertEqual(reloaded.locationLabel, "\(workspaceName) (main)")
            }
        }

        private func assertNewLaneUpdate(target: AgentSessionLinkEndpointCandidate, label: String) throws {
            let observer = DomainAgentSessionLinkEndpointIdentity(
                windowID: target.windowID, workspaceID: target.workspaceID, tabID: UUID(), sessionID: UUID(),
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
            )
            let ref = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
            let observation = WindowStatesManager.shared.sessionLinkHost.agentSessionLinkObservationSnapshot(for: target)
            let inventory = AgentSessionLinkPromptInventory(observerSessionID: observer.sessionID, linkSetRevision: 1, items: [
                .init(targetSessionID: target.sessionID, displayName: observation.displayName, capabilityNames: ["poll", "read", "wait"])
            ])
            let pending = AgentSessionLinkPassiveStatusNotices.Snapshot(
                observerEndpoint: observer, queueEpoch: UUID(), queueRevision: 1, linkSetRevision: 1,
                isEnabled: true, isDeliverable: true, entries: [.init(
                    reference: ref, targetEndpoint: target.domainEndpoint, targetSessionID: target.sessionID,
                    displayName: observation.displayName, fromStatus: .running, toStatus: .idle, changeSequence: 1
                )], unacknowledgedOverflowCount: 0, overflowProduced: 0
            )
            let wakeID = UUID()
            let claim = try XCTUnwrap(AgentSessionLinkOutboundPromptClaimStore().claim(
                dispatchID: .autoWake(wakeID: wakeID), epoch: .init(endpoint: observer, allowsSupplement: true),
                inventory: inventory, passiveNotices: pending,
                locationLabelsByReference: target.locationLabel.map { [ref: $0] } ?? [:], render: AgentSessionLinkPrompts.rendered
            ))
            let row = AgentChatItem.laneUpdateAutoWake(
                wakeID: wakeID, acceptedAt: .now, sequenceIndex: 0, displayAttribution: claim.passive?.displayAttribution
            )
            XCTAssertEqual(row.laneUpdateDisplayAttribution?.labels, [label])
            XCTAssertFalse(claim.fragment.contains("Review checkout"))
        }

        func testProductionLifecycleClaimsStillProtectOwnedPinsAndInactiveLiveSessions() async throws {
            for inactiveLiveSession in [false, true] {
                var seeds = Fixture.standardSeeds
                let index = try XCTUnwrap(seeds.firstIndex { $0.id == Fixture.aardvarkID })
                var target = ComposeTabState(name: "Protected target")
                let sessionID = UUID()
                target.activeAgentSessionID = sessionID
                target.isPinned = !inactiveLiveSession
                seeds[index].composeTabs.append(target)
                try await Fixture.run(seeds: seeds) { f in
                    let window = f.makeWindow()
                    let manager = window.workspaceManager
                    await manager.awaitInitialized()
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                    let workspace = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                    let vm = window.agentModeViewModel
                    if inactiveLiveSession {
                        let payload = AgentSession(
                            id: sessionID, workspaceID: workspace.id, composeTabID: target.id, name: target.name,
                            autoWakeOnOversightUpdates: false
                        )
                        _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace)
                    }
                    let opened = await manager.requestWorkspaceSwitch(to: workspace, silent: true)
                    XCTAssertTrue(opened.didSwitch)
                    let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                    let host = try XCTUnwrap(adopted ? vm.runtimeHost : nil)
                    f.ownAgentHostForCleanup(host)
                    if inactiveLiveSession {
                        let session = await vm.ensureSessionReady(tabID: target.id, reconnectActiveProviders: false, expectedWorkspaceID: workspace.id)
                        XCTAssertEqual(session.activeAgentSessionID, sessionID)
                        XCTAssertTrue(session.permitsBoundOperationAndSave)
                        XCTAssertFalse(session.runState.isActive, "An idle live owner still needs protection during workspace teardown")
                        let other = try XCTUnwrap(manager.workspace(withID: Fixture.requestedID))
                        let switched = await manager.requestWorkspaceSwitch(to: other, saveState: false, silent: true)
                        XCTAssertTrue(switched.didSwitch)
                        let otherReady = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: other.id)
                        XCTAssertTrue(otherReady)
                        XCTAssertNotEqual(manager.activeWorkspaceID, Fixture.aardvarkID)
                        XCTAssertFalse(host === vm.runtimeHost)
                        XCTAssertTrue(host.scope.sessions[target.id] === session)
                        XCTAssertFalse(host.scope.presentation.hasPresenter(for: session))
                    } else {
                        XCTAssertNotEqual(
                            manager.activeWorkspace?.activeComposeTabID,
                            target.id,
                            "Every cold pin in the owned workspace is protected, not only the selected tab"
                        )
                        XCTAssertNil(try vm.authoritativeLiveSession(for: sessionID))
                    }
                    let originalVersion = manager.debugStateVersionForWorkspace(Fixture.aardvarkID)
                    let before = await f.runtime.workspaceStore.snapshot()
                    let record = try XCTUnwrap(before.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                    var damaged = try JSONDecoder().decode(WorkspaceModel.self, from: record.document.documentBytes)
                    damaged.composeTabs.removeAll { $0.id == target.id }
                    damaged.stashedTabs.append(StashedTab(tab: target))
                    let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -1363)
                    let saved = try await client.save(
                        damaged,
                        fileURL: record.document.fileURL,
                        expectedWorkspaceRevision: record.revisions.workingRevision,
                        expectedContentDigest: record.document.contentDigest
                    )
                    XCTAssertEqual(saved.disposition, .applied)
                    try await f.awaitCatalogProjection(window)
                    let repaired = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                    XCTAssertEqual(repaired.composeTabs.first { $0.id == target.id }, target)
                    XCTAssertFalse(repaired.stashedTabs.contains { $0.tab.id == target.id })
                    XCTAssertGreaterThan(manager.debugStateVersionForWorkspace(Fixture.aardvarkID), originalVersion)
                }
            }
        }

        func testCallerRootMapContractsAndProductionLifecycleOverlayReachChooser() async throws {
            try await Fixture.run { f in
                let base = await f.runtime.workspaceStore.snapshot()
                for policy in [DomainCatalogRootMapPolicy.snapshotMetadata, .decodedModels] {
                    let manager = f.makeManager()
                    let chooser = f.makeChooserRecorder(manager: manager)
                    manager.workspaces = try f.decoded(base)
                    let a = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == Fixture.aardvarkID })
                    var protectedTab = try XCTUnwrap(manager.workspaces[a].composeTabs.first)
                    protectedTab.name = "Protected local tab"
                    protectedTab.activeAgentSessionID = UUID()
                    manager.workspaces[a].composeTabs[0] = protectedTab
                    let lifecycle = AgentSessionLifecycleAuthority()
                    let claim = AgentSessionLifecycleAuthority.ProtectionClaim(
                        identity: .init(
                            workspaceID: Fixture.aardvarkID, tabID: protectedTab.id,
                            sessionID: protectedTab.activeAgentSessionID, persistentBindingGeneration: nil,
                            bindingTransitionGeneration: 0
                        ),
                        tab: protectedTab, isLive: true, isActive: true, isPinned: false, hasActiveRun: true
                    )
                    manager.setAgentSessionProjectionReconciler { projected, current, repairBaselines in
                        lifecycle.reconcileProjection(
                            projectedWorkspaces: projected, currentWorkspaces: current, claims: [claim], repairBaselines: repairBaselines
                        )
                    }
                    var models = try f.decoded(base)
                    let projectedA = try XCTUnwrap(models.firstIndex { $0.id == Fixture.aardvarkID })
                    models[projectedA].repoPaths = ["/isolated/cached-overlay"]
                    let receipt = try XCTUnwrap(manager.applyDomainWorkspaceCatalog(
                        base, projection: .full(models), preferredActiveWorkspaceID: nil, rootMapPolicy: policy
                    ).receipt)
                    XCTAssertEqual(receipt.completeness, .complete)
                    let expectedRoots = policy == .snapshotMetadata ? [] : ["/isolated/cached-overlay"]
                    let reconciled = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                    XCTAssertEqual(reconciled.repoPaths, expectedRoots, "Bridge uses metadata; manager callers preserve decoded roots")
                    XCTAssertEqual(reconciled.composeTabs.first, protectedTab, "real lifecycle policy preserves the owned live tab")
                    guard case let .ready(catalog, .current) = manager.workspaceChooserPresentation else {
                        return XCTFail("accepted overlay must reach the coherent chooser catalog")
                    }
                    let row = try XCTUnwrap(catalog.workspaces.first { $0.id == Fixture.aardvarkID })
                    XCTAssertEqual(row.repoPaths, expectedRoots)
                    XCTAssertEqual(row.composeTabs.first, protectedTab)
                    await manager.awaitWorkspaceOpeningAvailabilityForTesting()
                    for query in [WorkspaceChooserQuery.compact(maxRecent: 10), .expanded(collection: .saved, searchText: "")] {
                        XCTAssertEqual(
                            try chooser.consume(query).orderedIDs,
                            policy == .snapshotMetadata ? [Fixture.aardvarkID, Fixture.requestedID] : [Fixture.requestedID]
                        )
                    }
                    let pathMatch = try chooser.consume(.expanded(collection: .saved, searchText: " cached-overlay "))
                    XCTAssertEqual(pathMatch.orderedIDs, [])
                }
            }
        }

        func testImportFenceSuppressesLocalMirroringUntilAvailableCatalogAcceptance() async throws {
            try await Fixture.run { f in
                let (window, manager, chooser, events) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                let saved = WorkspaceChooserQuery.expanded(collection: .saved, searchText: "")
                let compact = WorkspaceChooserQuery.compact(maxRecent: 10)
                let before = try chooser.consume(saved)
                let ghost = Fixture.model(id: UUID(), name: "Imported ghost")
                let generation = manager.domainCatalogReconciliationGeneration
                let acceptedCount = events.catalogCheckpoints.count
                manager.setCatalogRecordDecodeFailureForTesting { id in
                    id == Fixture.aardvarkID ? InjectedDecodeFailure() : nil
                }
                manager.replaceWorkspacesFromUnacceptedImport(manager.workspaces + [ghost])
                XCTAssertEqual(try chooser.consume(saved), before, "unaccepted replacement never mirrors")
                let a = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == Fixture.aardvarkID })
                manager.workspaces[a].name = "Unaccepted local rename"
                let local = manager.createWorkspace(name: "Local during fence", repoPaths: [], ephemeral: true, savedInLibrary: false)
                XCTAssertEqual(try chooser.consume(saved), before, "subsequent local mutations stay fenced")
                XCTAssertEqual(try chooser.consume(.expanded(collection: .temporary, searchText: "")).orderedIDs, [])
                await f.awaitCatalogRefresh(window)
                XCTAssertEqual(events.catalogCheckpoints.count, acceptedCount + 1, "valid members are accepted independently of a decode failure")
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, generation + 1)
                let failure = try XCTUnwrap(manager.workspaceChooserPresentation.failure)
                XCTAssertEqual(failure.kind, .unavailableMembers([Fixture.aardvarkID]))
                let snapshot = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(manager.applyDomainWorkspaceCatalog(
                    snapshot, projection: .metadata(baselineGeneration: generation), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).rejection, .fullProjectionRequired, "metadata cannot repair an import baseline")
                for query in [saved, compact] {
                    let consumed = try chooser.consume(query)
                    XCTAssertEqual(consumed.orderedIDs, [Fixture.requestedID])
                    XCTAssertEqual(consumed.source, before.source)
                    XCTAssertEqual(consumed.failureID, failure.id)
                }

                manager.setCatalogRecordDecodeFailureForTesting(nil)
                manager.retryWorkspaceChooser()
                XCTAssertTrue(manager.workspaceChooserPresentation.failure?.recovery.isRetrying == true)
                await f.awaitCatalogRefresh(window)
                let applications = events.catalogCheckpoints.dropFirst(acceptedCount).compactMap(\.catalogReceipt)
                XCTAssertEqual(applications.map(\.kind), [.full, .full], "Retry must force full, not reuse Bridge metadata caches")
                XCTAssertNil(manager.workspace(withID: ghost.id))
                XCTAssertEqual(manager.workspace(withID: Fixture.aardvarkID)?.name, "Aardvark")
                for query in [saved, compact] {
                    let consumed = try chooser.consume(query)
                    XCTAssertEqual(consumed.orderedIDs, [Fixture.aardvarkID, Fixture.requestedID])
                    XCTAssertNil(consumed.failure)
                }
                XCTAssertEqual(try chooser.consume(.expanded(collection: .temporary, searchText: "")).orderedIDs, [local.id])
                XCTAssertFalse(chooser.emitted.contains {
                    if case let .ready(catalog, _) = $0 { return catalog.workspaces.contains { $0.id == ghost.id } }
                    return false
                })
            }
        }

        func testNonAuthorityManagerIsLocallyReadyWithoutBridgeAndKeepsLocalMutationsVisible() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager(withAuthority: false)
                let chooser = f.makeChooserRecorder(manager: manager)
                let saved = WorkspaceChooserQuery.expanded(collection: .saved, searchText: "")
                let temp = WorkspaceChooserQuery.expanded(collection: .temporary, searchText: "")
                for query in [WorkspaceChooserQuery.compact(maxRecent: 10), saved] {
                    let initial = try chooser.consume(query)
                    XCTAssertEqual(initial.kind, .ready)
                    XCTAssertEqual(initial.source, .local)
                    XCTAssertNil(initial.failure)
                    XCTAssertEqual(initial.orderedIDs, [Fixture.aardvarkID, Fixture.requestedID])
                }
                let local = manager.createWorkspace(name: "Local temporary", repoPaths: [], ephemeral: true, savedInLibrary: false)
                XCTAssertEqual(try chooser.consume(temp).orderedIDs, [local.id])
                try await manager.setWorkspaceLibraryMembership(XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID)), saved: false)
                XCTAssertEqual(try chooser.consume(saved).orderedIDs, [Fixture.requestedID])
                XCTAssertEqual(try chooser.consume(temp).orderedIDs, [local.id, Fixture.aardvarkID])
                manager.reloadWorkspacesFromDisk()
                let reloaded = try chooser.consume(saved)
                XCTAssertEqual(reloaded.source, .local)
                XCTAssertNil(reloaded.failure)
                XCTAssertEqual(reloaded.orderedIDs, [Fixture.requestedID])
                XCTAssertEqual(try chooser.consume(temp).orderedIDs, [local.id, Fixture.aardvarkID])
            }
        }

        func testUnregisteredSameWindowDocumentCommitRequiresFreshProjection() async throws {
            try await Fixture.run { f in
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                let initial = try await f.awaitCatalogProjection(window)
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: window.windowID)
                let currentRecord = await client.canonicalWorkspaceSnapshot(Fixture.aardvarkID)
                let record = try XCTUnwrap(currentRecord)
                var submitted = try manager.decodeDomainWorkspaceCatalogRecord(record)
                submitted.currentPromptText = "Canonical document submitted outside this manager"
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == submitted.id })
                manager.workspaces[index].currentPromptText = "Unrelated local overlay"
                var targetDecodes = 0
                manager.setCatalogRecordDecodeFailureForTesting { id in
                    if id == Fixture.aardvarkID { targetDecodes += 1 }
                    return nil
                }
                defer { manager.setCatalogRecordDecodeFailureForTesting(nil) }

                let outcome = try await client.replaceWorkingFailClosed(
                    submitted, fileURL: record.document.fileURL,
                    expectedWorkspaceRevision: record.revisions.workingRevision
                )
                XCTAssertEqual(outcome.disposition, .applied)
                let current = await client.snapshot()
                let observed = await f.projectionObserver(for: window).waitForProjection(
                    afterGeneration: initial.generation, through: current.publicationSequence
                )
                let checkpoint = try XCTUnwrap(observed)
                XCTAssertEqual(
                    checkpoint.catalogReceipt?.kind,
                    .full,
                    "matching a window ID does not prove that the manager adopted the submitted bytes"
                )
                XCTAssertEqual(targetDecodes, 1, "an unproven newer document must be freshly decoded")
                XCTAssertEqual(manager.workspace(withID: submitted.id)?.currentPromptText, submitted.currentPromptText)
                let canonical = try XCTUnwrap(outcome.workspace)
                XCTAssertTrue(manager.hasAdoptedFullDocumentBaseline(
                    workspaceID: submitted.id, contentDigest: canonical.document.contentDigest
                ))
            }
        }

        func testEarlierOwnEventCannotAdoptANewerPeerDocumentFromItsPointRead() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let initial = await f.runtime.workspaceStore.snapshot()
                let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                    initial, projection: .full(f.decoded(initial)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .decodedModels
                ).receipt)
                let subscription = await f.runtime.workspaceStore.subscribe()
                var events = subscription.events.makeAsyncIterator()
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == Fixture.aardvarkID })
                manager.workspaces[index].currentPromptText = "Own submitted document"
                _ = try await manager.saveWorkspaceToFileAsync(manager.workspaces[index])
                let observedWorkingEvent = await events.next()
                XCTAssertEqual(observedWorkingEvent?.kind, .workingStateCommitted)
                let observedOwnEvent = await events.next()
                let ownEvent = try XCTUnwrap(observedOwnEvent)
                XCTAssertEqual(ownEvent.workspaceID, Fixture.aardvarkID)
                XCTAssertEqual(ownEvent.kind, .savedDocumentCommitted)

                let peer = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -11280)
                let ownRecord = await peer.canonicalWorkspaceSnapshot(Fixture.aardvarkID)
                let own = try XCTUnwrap(ownRecord)
                XCTAssertTrue(manager.acceptDomainAuthoritySelfEchoBaseline(
                    workspaceID: Fixture.aardvarkID, revisions: own.revisions,
                    digest: own.document.contentDigest, health: own.health,
                    catalogRevision: ownEvent.catalogRevision, publicationSequence: ownEvent.sequence,
                    baselineGeneration: receipt.reconciliationGeneration,
                    authorityHealthGeneration: manager.domainAuthorityHealthGeneration,
                    operationID: ownEvent.operationID, eventRevisions: ownEvent.revisions
                ), "the same event is admissible while its canonical document is still current")
                var replacement = try manager.decodeDomainWorkspaceCatalogRecord(own)
                replacement.currentPromptText = "Newer peer document"
                let peerOutcome = try await peer.replaceWorkingFailClosed(
                    replacement, fileURL: own.document.fileURL,
                    expectedWorkspaceRevision: own.revisions.workingRevision
                )
                XCTAssertEqual(peerOutcome.disposition, .applied)
                let newestRecord = await peer.canonicalWorkspaceSnapshot(Fixture.aardvarkID)
                let newest = try XCTUnwrap(newestRecord)
                let before = manager.debugDomainAuthorityBaseline(for: Fixture.aardvarkID)
                XCTAssertFalse(manager.acceptDomainAuthoritySelfEchoBaseline(
                    workspaceID: Fixture.aardvarkID, revisions: newest.revisions,
                    digest: newest.document.contentDigest, health: newest.health,
                    catalogRevision: ownEvent.catalogRevision, publicationSequence: ownEvent.sequence,
                    baselineGeneration: receipt.reconciliationGeneration,
                    authorityHealthGeneration: manager.domainAuthorityHealthGeneration,
                    operationID: ownEvent.operationID, eventRevisions: ownEvent.revisions
                ), "the point read may advance while the event still names an older own operation")
                let after = manager.debugDomainAuthorityBaseline(for: Fixture.aardvarkID)
                XCTAssertEqual(after.revisions, before.revisions)
                XCTAssertEqual(after.digest, before.digest)
                XCTAssertEqual(manager.workspace(withID: Fixture.aardvarkID)?.currentPromptText, "Own submitted document")
                XCTAssertFalse(manager.hasAdoptedFullDocumentBaseline(
                    workspaceID: Fixture.aardvarkID, contentDigest: newest.document.contentDigest
                ))
            }
        }

        func testUnrelatedCatalogProjectionPreservesCurrentLocalDescendantOfCachedDocument() async throws {
            try await Fixture.run { f in
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCatalogProjection(window)
                let initialSnapshot = await f.runtime.workspaceStore.canonicalWorkspaceSnapshot(Fixture.aardvarkID)
                let initial = try XCTUnwrap(initialSnapshot)
                let original = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                let target = try XCTUnwrap(original.composeTabs.first)
                let generation = try XCTUnwrap(manager.adoptedFullDocumentGeneration(
                    workspaceID: original.id, contentDigest: initial.document.contentDigest
                ))
                let restoredTitle = "Restored local title awaiting its save"
                let changed = manager.updateComposeTabPresentation(workspaceID: original.id, tabIDs: [target.id]) { _, tab in
                    tab.name = restoredTitle
                }
                XCTAssertEqual(changed, [target.id])
                manager.markWorkspaceDirty(workspaceID: original.id)
                let dirtyVersion = manager.debugStateVersionForWorkspace(original.id)
                XCTAssertEqual(manager.adoptedFullDocumentGeneration(
                    workspaceID: original.id, contentDigest: initial.document.contentDigest
                ), generation, "a local descendant retains its adopted canonical ancestor")
                var targetDecodes = 0
                manager.setCatalogRecordDecodeFailureForTesting { id in
                    if id == original.id { targetDecodes += 1 }
                    return nil
                }
                defer { manager.setCatalogRecordDecodeFailureForTesting(nil) }

                // A real new record forces a full catalog application while this target's
                // canonical document is unchanged. No save or flush can mask the local rollback.
                let unrelated = try await f.commitWorkspace(named: "Unrelated catalog member", window: window)
                let accepted = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(accepted.catalogReceipt?.kind, .full)
                let after = try XCTUnwrap(manager.workspace(withID: original.id))
                XCTAssertEqual(after.composeTabs.first { $0.id == target.id }?.name, restoredTitle)
                XCTAssertNotNil(manager.workspace(withID: unrelated.id))
                XCTAssertEqual(manager.debugStateVersionForWorkspace(original.id), dirtyVersion)
                XCTAssertEqual(targetDecodes, 0, "the same-lineage target must not be decoded again")
                let unchangedSnapshot = await f.runtime.workspaceStore.canonicalWorkspaceSnapshot(original.id)
                let unchanged = try XCTUnwrap(unchangedSnapshot)
                XCTAssertEqual(unchanged.revisions, initial.revisions)
                XCTAssertEqual(unchanged.document.contentDigest, initial.document.contentDigest)

                // The retained descendant must still be writable through the real owner.
                _ = try await manager.saveWorkspaceToFileAsync(after)
                let savedSnapshot = await f.runtime.workspaceStore.canonicalWorkspaceSnapshot(original.id)
                let saved = try XCTUnwrap(savedSnapshot)
                let canonical = try manager.decodeDomainWorkspaceCatalogRecord(saved)
                let disk = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: saved.document.fileURL))
                XCTAssertEqual(canonical.composeTabs.first { $0.id == target.id }?.name, restoredTitle)
                XCTAssertEqual(disk.composeTabs.first { $0.id == target.id }?.name, restoredTitle)
                XCTAssertNil(saved.revisions.dirtyRevision)
            }
        }

        func testDegradedAcceptedCatalogsAdmitSelfEchoWithoutClearingWarnings() async throws {
            for state in 0 ..< 3 {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    XCTAssertFalse(manager.admitsDomainSelfEcho(baselineGeneration: 0))
                    let base = await f.runtime.workspaceStore.snapshot()
                    let snapshot = f.catalog(
                        base, sequence: 5, catalogRevision: 5,
                        health: state == 1 ? .degradedReadOnly(reason: "aggregate_unavailable") : .writable,
                        dropping: state == 0 ? [Fixture.requestedID] : [],
                        unavailable: state == 0 ? [Fixture.requestedID] : []
                    )
                    let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                        snapshot, projection: .full(f.decoded(snapshot)), preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .decodedModels
                    ).receipt)
                    if state == 2 {
                        XCTAssertTrue(manager.reportDomainCatalogFailure(.catalogChangedDuringRefresh, snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt()))
                    }
                    let presented = manager.workspaceChooserPresentation
                    XCTAssertNotNil(presented.failure)
                    let record = try XCTUnwrap(snapshot.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                    XCTAssertTrue(manager.admitsDomainSelfEcho(baselineGeneration: receipt.reconciliationGeneration))
                    XCTAssertFalse(manager.admitsDomainSelfEcho(baselineGeneration: receipt.reconciliationGeneration + 1))
                    XCTAssertTrue(manager.acceptDomainAuthoritySelfEchoBaseline(
                        workspaceID: Fixture.aardvarkID, revisions: record.revisions, digest: record.document.contentDigest,
                        health: record.health, catalogRevision: 6, publicationSequence: 6,
                        baselineGeneration: receipt.reconciliationGeneration,
                        authorityHealthGeneration: manager.domainAuthorityHealthGeneration,
                        operationID: nil, eventRevisions: record.revisions
                    ))
                    XCTAssertEqual(manager.domainCatalogReconciliationGeneration, receipt.reconciliationGeneration, "an echo is not a catalog reconciliation")
                    XCTAssertEqual(manager.workspaceChooserPresentation, presented, "an echo cannot erase degradation or certify freshness")
                    let recovered = f.catalog(base, sequence: 7, catalogRevision: 7)
                    XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                        recovered, projection: .full(f.decoded(recovered)), preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .decodedModels
                    ).receipt)
                    XCTAssertNil(manager.workspaceChooserPresentation.failure)
                    manager.prepareForWindowClose()
                    XCTAssertFalse(manager.admitsDomainSelfEcho(baselineGeneration: manager.domainCatalogReconciliationGeneration))
                }
            }
        }

        func testRealSelfEchoWithUnavailableMemberAndFailedRefreshAvoidsCatalogReconciliation() async throws {
            try await Fixture.run(unavailableSeedIDs: [Fixture.requestedID]) { f in
                let (window, manager, _, events) = await f.makeWindowWithHeldInitialProjection()
                window.restartDomainWorkspaceProjectionForTesting()
                var checkpoint = try await f.awaitCatalogProjection(window)
                let initial = await f.runtime.workspaceStore.snapshot()
                XCTAssertEqual(manager.workspaceChooserPresentation.failure?.kind, .unavailableMembers([Fixture.requestedID]))
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: window.windowID)
                for failRefresh in [false, true] {
                    if failRefresh {
                        let snapshot = await client.snapshot()
                        XCTAssertTrue(manager.reportDomainCatalogFailure(.catalogChangedDuringRefresh, snapshot: snapshot, attempt: manager.beginDomainCatalogAttempt()))
                    }
                    let failure = manager.workspaceChooserPresentation.failure
                    let generation = manager.domainCatalogReconciliationGeneration
                    let applications = events.catalogCheckpoints.count
                    var edited = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                    edited.currentPromptText = failRefresh ? "Echo after failed refresh" : "Echo with missing peer"
                    let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == edited.id })
                    manager.workspaces[index] = edited
                    _ = try await manager.saveWorkspaceToFileAsync(edited)
                    let current = await client.snapshot()
                    let echo = await f.projectionObserver(for: window).waitForProjection(
                        afterGeneration: checkpoint.generation, through: current.publicationSequence
                    )
                    checkpoint = try XCTUnwrap(echo)
                    XCTAssertEqual(checkpoint.application, .selfEchoBaseline)
                    XCTAssertEqual(events.catalogCheckpoints.count, applications)
                    XCTAssertEqual(manager.domainCatalogReconciliationGeneration, generation)
                    XCTAssertEqual(manager.workspaceChooserPresentation.failure, failure)
                }
                XCTAssertEqual(initial.unavailableWorkspaceIDs, [Fixture.requestedID])
            }
        }

        func testSelfEchoBaselineRequiresCatalogFloorAndUncancelledAdmission() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let base = await f.runtime.workspaceStore.snapshot()
                let current = f.catalog(base, sequence: 5, catalogRevision: 5)
                let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                    current, projection: .full(f.decoded(current)), preferredActiveWorkspaceID: nil, rootMapPolicy: .decodedModels
                ).receipt)
                let record = try XCTUnwrap(base.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                @MainActor func accept(catalogRevision: UInt64, sequence: UInt64) -> Bool {
                    manager.acceptDomainAuthoritySelfEchoBaseline(
                        workspaceID: Fixture.aardvarkID, revisions: record.revisions, digest: record.document.contentDigest,
                        health: record.health, catalogRevision: catalogRevision, publicationSequence: sequence,
                        baselineGeneration: receipt.reconciliationGeneration,
                        authorityHealthGeneration: manager.domainAuthorityHealthGeneration,
                        operationID: nil, eventRevisions: record.revisions
                    )
                }
                XCTAssertFalse(accept(catalogRevision: 4, sequence: 6), "an echo below the catalog floor is stale")
                let cancelled = Task { @MainActor in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return accept(catalogRevision: 6, sequence: 6)
                }
                let cancelledResult = await cancelled.value
                XCTAssertFalse(cancelledResult, "cancelled admission never advances the baseline")
                XCTAssertTrue(accept(catalogRevision: 6, sequence: 6), "current, uncancelled control")
            }
        }

        func testSelfEchoBaselineRejectsHealthObservedAfterItsCanonicalRead() async throws {
            try await Fixture.run { f in
                let manager = f.makeManager()
                let initial = await f.runtime.workspaceStore.snapshot()
                let baseline = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                    initial, projection: .full(f.decoded(initial)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                let authorityHealthGeneration = manager.domainAuthorityHealthGeneration
                let staleRead = await f.runtime.workspaceStore.canonicalWorkspaceSnapshot(Fixture.aardvarkID)
                let stale = try XCTUnwrap(staleRead)
                XCTAssertEqual(stale.health, .writable)
                try Data("malformed externally edited workspace".utf8).write(to: stale.document.fileURL, options: .atomic)
                _ = await f.runtime.workspaceStore.reloadExternalChanges()
                let latest = await f.runtime.workspaceStore.snapshot()
                let degraded = try XCTUnwrap(latest.workspaces.first { $0.document.workspaceID == stale.document.workspaceID })
                XCTAssertEqual(degraded.health, .degradedReadOnly(reason: "external_workspace_decode_failed"))
                XCTAssertEqual(degraded.revisions, stale.revisions)
                XCTAssertEqual(degraded.document.contentDigest, stale.document.contentDigest)
                manager.applyDomainAuthorityBaseline(
                    workspaceID: degraded.document.workspaceID, revisions: degraded.revisions,
                    digest: degraded.document.contentDigest, health: degraded.health,
                    catalogRevision: latest.catalogRevision
                )
                XCTAssertFalse(manager.acceptDomainAuthoritySelfEchoBaseline(
                    workspaceID: stale.document.workspaceID, revisions: stale.revisions,
                    digest: stale.document.contentDigest, health: stale.health,
                    catalogRevision: initial.catalogRevision, publicationSequence: initial.publicationSequence,
                    baselineGeneration: baseline.reconciliationGeneration,
                    authorityHealthGeneration: authorityHealthGeneration,
                    operationID: nil, eventRevisions: stale.revisions
                ))
                XCTAssertEqual(manager.domainCatalogReconciliationGeneration, baseline.reconciliationGeneration)
                XCTAssertEqual(manager.catalogPreparationWitness.health[stale.document.workspaceID], degraded.health)
            }
        }
    }

    private struct InjectedDecodeFailure: LocalizedError {
        static let diagnostic = "injected catalog record decode failure"
        var errorDescription: String? {
            Self.diagnostic
        }
    }

    // MARK: - Fixture

    @MainActor
    private final class Signal {
        let expectation: XCTestExpectation
        private(set) var count = 0

        init(_ description: String) {
            expectation = XCTestExpectation(description: description)
        }

        func fire() {
            count += 1
            if count == 1 { expectation.fulfill() }
        }
    }

    @MainActor
    private final class Gate {
        private var opened = false
        private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

        func wait(onWaiting: (() -> Void)? = nil) async {
            guard !opened else { return }
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation {
                    guard !opened, !Task.isCancelled else {
                        $0.resume()
                        return
                    }
                    waiters[id] = $0
                    onWaiting?()
                }
            } onCancel: {
                Task { @MainActor in
                    self.waiters.removeValue(forKey: id)?.resume()
                }
            }
        }

        func release() {
            opened = true
            let pending = waiters
            waiters.removeAll()
            pending.values.forEach { $0.resume() }
        }
    }

    /// Sendable, instance-owned adaptation of Gate for the runtime's non-MainActor bootstrap hook.
    private actor BootstrapGate {
        private var opened = false
        private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        private(set) var entries = 0
        private(set) var wasCancelled = false

        func wait(onWaiting: @Sendable () -> Void) async {
            entries += 1
            guard !opened else { return }
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation {
                    guard !opened, !Task.isCancelled else {
                        $0.resume()
                        return
                    }
                    waiters[id] = $0
                    onWaiting()
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
            wasCancelled = Task.isCancelled
        }

        private func cancel(_ id: UUID) {
            waiters.removeValue(forKey: id)?.resume()
        }

        func release() {
            opened = true
            let pending = waiters
            waiters.removeAll()
            pending.values.forEach { $0.resume() }
        }
    }

    @MainActor
    private struct Hold {
        let gate: Gate
        let entered: Signal
    }

    @MainActor
    private final class Counter {
        private(set) var count = 0
        func increment() {
            count += 1
        }
    }

    /// Records publisher arguments (never getter snapshots inside willSet callbacks).
    /// Records every bridge observation event; resolves when an attempt through a sequence was
    /// either accepted (checkpoint) or rejected, so absence of a checkpoint is never inferred by time.
    @MainActor
    private final class ProjectionEventRecorder {
        private(set) var events: [DomainWorkspacePresentationBridge.ProjectionObservationEvent] = []
        private var token: AnyCancellable?
        private var pending: (sequence: UInt64, signal: Signal)?

        init(bridge: DomainWorkspacePresentationBridge) {
            token = bridge.projectionObservationPublisherForTesting.sink { [weak self] event in
                guard let self else { return }
                events.append(event)
                if let pending, Self.resolves(event, through: pending.sequence) { pending.signal.fire() }
            }
        }

        var catalogCheckpoints: [DomainWorkspacePresentationBridge.ProjectionCheckpoint] {
            events.compactMap { if case let .applied(checkpoint) = $0, checkpoint.catalogReceipt != nil { checkpoint } else { nil } }
        }

        func resolution(through sequence: UInt64) -> Signal {
            let signal = Signal("bridge resolved publication \(sequence)")
            if events.contains(where: { Self.resolves($0, through: sequence) }) { signal.fire() }
            pending = (sequence, signal)
            return signal
        }

        func detach() {
            token?.cancel()
            token = nil
        }

        private static func resolves(
            _ event: DomainWorkspacePresentationBridge.ProjectionObservationEvent, through sequence: UInt64
        ) -> Bool {
            switch event {
            case let .applied(checkpoint): checkpoint.publicationSequence >= sequence
            case let .rejected(_, rejectedSequence, _): rejectedSequence >= sequence
            case .stopped: false
            }
        }
    }

    @MainActor
    private final class SelectionRecorder {
        private(set) var emittedIDs: [UUID?] = []
        private(set) var routes: [AppRootRoute] = []
        private(set) var consumedIDs: [UUID?] = []
        private var consumptionWaiters: [(target: Int, signal: Signal)] = []
        private var cancellables: Set<AnyCancellable> = []
        private weak var observedRoute: ContentViewModel?

        init(manager: WorkspaceManagerViewModel, route: ContentViewModel?) {
            manager.events.activeWorkspaceIDChanges
                .sink { [weak self] in self?.emittedIDs.append($0) }
                .store(in: &cancellables)
            guard let route else { return }
            observedRoute = route
            route.setRootRouteChangeHandlerForTesting { [weak self] in self?.routes.append($0) }
            route.setWorkspaceRouteConsumptionHandlerForTesting { [weak self] id in
                guard let self else { return }
                XCTAssertLessThan(consumedIDs.count, emittedIDs.count, "Route consumed without a matching active-ID emission")
                consumedIDs.append(id)
                let consumedCount = consumedIDs.count
                let ready = consumptionWaiters.filter { consumedCount >= $0.target }
                consumptionWaiters.removeAll { consumedCount >= $0.target }
                ready.forEach { $0.signal.fire() }
            }
        }

        func signalWhenConsumed(through target: Int) -> Signal? {
            guard consumedIDs.count < target else { return nil }
            let signal = Signal("route consumed active-ID emissions through count \(target)")
            consumptionWaiters.append((target, signal))
            return signal
        }

        func detach() {
            observedRoute?.setRootRouteChangeHandlerForTesting(nil)
            observedRoute = nil
            cancellables.removeAll()
            consumptionWaiters.removeAll()
        }
    }

    @MainActor
    private final class ChooserRecorder {
        let manager: WorkspaceManagerViewModel
        private(set) var emitted: [WorkspaceChooserPresentation] = []
        private(set) var consumed: [WorkspaceChooserConsumption] = []
        private var token: AnyCancellable?

        init(manager: WorkspaceManagerViewModel) {
            self.manager = manager
            token = manager.events.workspaceChooserPresentationChanges.sink { [weak self] value in
                self?.emitted.append(value)
            }
            manager.setWorkspaceChooserConsumptionHandlerForTesting { [weak self] value in
                self?.consumed.append(value)
            }
        }

        func consume(_ query: WorkspaceChooserQuery) throws -> WorkspaceChooserConsumption {
            let start = consumed.count
            _ = WorkspaceChooserResultsView(workspaceManager: manager, query: query, onOpenWorkspace: { _ in }).body
            XCTAssertGreaterThan(consumed.count, start, "The real results body must emit its branch inputs")
            return try XCTUnwrap(consumed.last)
        }

        func detach() {
            manager.setWorkspaceChooserConsumptionHandlerForTesting(nil)
            token?.cancel()
            token = nil
        }
    }

    @MainActor
    private final class NewWindowInitialSelectionFixture {
        enum Failure: Error {
            case timedOut(String)
            case isolation(String)
            case seedMismatch(String)
        }

        static let defaultID = UUID(uuidString: "D0000000-0000-0000-0000-000000000001")!
        static let aardvarkID = UUID(uuidString: "A0000000-0000-0000-0000-000000000002")!
        static let requestedID = UUID(uuidString: "E0000000-0000-0000-0000-000000000003")!
        static let namesakeID = UUID(uuidString: "B0000000-0000-0000-0000-000000000004")!
        private static let fixedDate = Date(timeIntervalSince1970: 1_780_000_000)

        static func model(id: UUID, name: String, isSystem: Bool = false) -> WorkspaceModel {
            let tabID = UUID(uuidString: "7AB00000-0000-0000-0000-" + String(id.uuidString.suffix(12)))!
            return WorkspaceModel(
                id: id,
                dateModified: fixedDate,
                name: name,
                repoPaths: [],
                lastUsed: fixedDate,
                isSystemWorkspace: isSystem,
                composeTabs: [ComposeTabState(id: tabID, name: "Fixture")],
                activeComposeTabID: tabID
            )
        }

        static var standardSeeds: [WorkspaceModel] {
            [
                model(id: defaultID, name: "Default", isSystem: true),
                model(id: aardvarkID, name: "Aardvark"),
                model(id: requestedID, name: "Z requested")
            ]
        }

        static var standardIDs: Set<UUID> {
            Set(standardSeeds.map(\.id))
        }

        static var defaultFirstSeeds: [WorkspaceModel] {
            [
                model(id: defaultID, name: "Default", isSystem: true),
                model(id: aardvarkID, name: "Mango"),
                model(id: requestedID, name: "Z requested")
            ]
        }

        static let earlierSystemID = UUID(uuidString: "5B000000-0000-0000-0000-000000000006")!

        /// A second System sorting before Default makes startup recovery target a different ID.
        static var twoSystemSeeds: [WorkspaceModel] {
            standardSeeds + [model(id: earlierSystemID, name: "Aaa System", isSystem: true)]
        }

        static var userOnlySeeds: [WorkspaceModel] {
            [model(id: aardvarkID, name: "Aardvark"), model(id: requestedID, name: "Z requested")]
        }

        static var namesakeSeeds: [WorkspaceModel] {
            [model(id: aardvarkID, name: "Aardvark"), model(id: namesakeID, name: "Default"), model(id: requestedID, name: "Z requested")]
        }

        let base: URL
        let storage: URL
        private let seeds: [WorkspaceModel]
        /// Indexed seeds written without a document: the runtime imports them as unavailable members.
        private let unavailableSeedIDs: Set<UUID>
        private(set) var runtime: MCPDomainRuntime!
        private let polling = CodexModelPollingService(client: EmptyModelClient())
        private var windows: [WindowState] = []
        private var projectionObserversByWindowID: [Int: DomainWorkspaceProjectionObserver] = [:]
        private var tornDownWindowIDs: Set<Int> = []
        private var routes: [ContentViewModel] = []
        private var recorders: [SelectionRecorder] = []
        private var chooserRecorders: [ChooserRecorder] = []
        private var projectionEventRecorders: [ProjectionEventRecorder] = []
        private var managers: [WorkspaceManagerViewModel] = []
        private var gates: [Gate] = []
        private var ownedJoins: [() async -> Void] = []
        private var cleanupHostIDs: Set<ObjectIdentifier> = []
        private var canRemoveStorage = true
        private var bootstrapGate: BootstrapGate?
        private var runtimeStartTask: Task<Void, Error>?
        private var previousStoragePreference: Any?
        private var previousOnboardingPreference: Any?
        private var changedDefaults = false
        private var networkWasRunning = true
        private var publicationSequence: UInt64 = 0
        private var didShutdown = false

        private init(sandbox: URL, seeds: [WorkspaceModel], unavailableSeedIDs: Set<UUID>) {
            base = sandbox.appendingPathComponent("new-window-selection-\(UUID().uuidString)", isDirectory: true)
            storage = AppProfileLocations.current.customWorkspaceDirectory(
                selectedDirectory: base.appendingPathComponent("Workspaces", isDirectory: true)
            )
            self.seeds = seeds
            self.unavailableSeedIDs = unavailableSeedIDs
        }

        static func run(
            seeds: [WorkspaceModel]? = nil,
            unavailableSeedIDs: Set<UUID> = [],
            deferredStart: Bool = false,
            beforeRuntimeStart: ((NewWindowInitialSelectionFixture) throws -> Void)? = nil,
            _ body: (NewWindowInitialSelectionFixture) async throws -> Void
        ) async throws {
            // Must precede settings, singleton, sidecar, key, and store access.
            let sandbox = try WorkspaceTestProcessSandbox.validate()
            let fixture = NewWindowInitialSelectionFixture(
                sandbox: sandbox, seeds: seeds ?? standardSeeds, unavailableSeedIDs: unavailableSeedIDs
            )
            do {
                try await fixture.setUp(sandbox: sandbox, deferredStart: deferredStart, beforeRuntimeStart: beforeRuntimeStart)
                try await body(fixture)
                await fixture.shutdown()
            } catch {
                await fixture.shutdown()
                throw error
            }
        }

        private func setUp(
            sandbox: URL, deferredStart: Bool,
            beforeRuntimeStart: ((NewWindowInitialSelectionFixture) throws -> Void)?
        ) async throws {
            guard !GlobalSettingsStore.shared.mcpAutoStart() else { throw Failure.isolation("MCP auto-start enabled") }
            guard AppLaunchConfiguration.current.forcedRootRoute == nil,
                  !AppLaunchConfiguration.current.forcesMCPAutoStart
            else { throw Failure.isolation("forced launch configuration") }
            let agentStorage = await AgentSessionDataService.shared.test_workspaceRootURL().resolvingSymlinksInPath()
            let chatStorage = ChatDataService.test_workspaceRootURL().resolvingSymlinksInPath()
            guard agentStorage.path.hasPrefix(sandbox.path + "/"), chatStorage.path.hasPrefix(sandbox.path + "/") else {
                throw Failure.isolation("sidecar storage outside sandbox")
            }
            try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
            previousStoragePreference = UserDefaults.standard.object(forKey: "GlobalCustomStorageURL")
            previousOnboardingPreference = UserDefaults.standard.object(forKey: "agentOnboardingHasSeen")
            changedDefaults = true
            UserDefaults.standard.set(storage.path, forKey: "GlobalCustomStorageURL")
            // Keep route evaluation off the process-wide onboarding presentation slot.
            UserDefaults.standard.set(true, forKey: "agentOnboardingHasSeen")
            networkWasRunning = await ServerNetworkManager.shared.isRunning()

            for seed in seeds where !unavailableSeedIDs.contains(seed.id) {
                let url = workspaceURL(for: seed)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(seed).write(to: url, options: .atomic)
            }
            try JSONEncoder().encode(seeds.map {
                WorkspaceIndexEntry(
                    id: $0.id, name: $0.name, customStoragePath: nil,
                    isSystemWorkspace: $0.isSystemWorkspace, isHiddenInMenus: $0.isHiddenInMenus
                )
            }).write(to: indexURL, options: .atomic)

            try beforeRuntimeStart?(self)
            runtime = MCPDomainRuntime(configuration: .init(
                mode: .app, profileIdentifier: "issue1128-\(UUID().uuidString)",
                storageDirectory: base.appendingPathComponent("runtime"), workspaceStorageDirectory: storage,
                eventDirectory: base.appendingPathComponent("events"), temporaryDirectory: base.appendingPathComponent("tmp"),
                externalReloadInterval: nil
            ))
            if !deferredStart {
                startRuntime()
                try await joinRuntimeStartAndValidateSeeds()
            }
        }

        func holdColdBootstrap() async -> (gate: BootstrapGate, entered: XCTestExpectation) {
            precondition(runtimeStartTask == nil)
            let gate = BootstrapGate()
            let entered = XCTestExpectation(description: "shared bootstrap entered before persistence")
            bootstrapGate = gate
            await runtime.workspaceStore.testSetBeforeBootstrapPersistence {
                await gate.wait { entered.fulfill() }
            }
            return (gate, entered)
        }

        func startRuntime() {
            precondition(runtimeStartTask == nil)
            let runtime = runtime!
            runtimeStartTask = Task { try await runtime.start() }
        }

        func cancelRuntimeStart() {
            runtimeStartTask?.cancel()
        }

        func joinRuntimeStartAndValidateSeeds() async throws {
            try await runtimeStartTask?.value
            // Verify canonical import only after the held bootstrap gate has been released.
            // A snapshot also joins shared bootstrap if the outer runtime-start task was cancelled.
            try await validateBootstrapSeeds()
        }

        private func validateBootstrapSeeds() async throws {
            // Verify the actual canonical import before any Window exists in warm fixtures; otherwise the initial
            // bridge path could exit and turn the regression into a timeout.
            let snapshot = await runtime.workspaceStore.snapshot()
            guard snapshot.isBootstrapped else { throw Failure.seedMismatch("runtime not bootstrapped") }
            let imported = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map { ($0.document.workspaceID, $0) })
            let available = seeds.filter { !unavailableSeedIDs.contains($0.id) }
            guard imported.count == available.count else { throw Failure.seedMismatch("imported \(imported.count) of \(available.count)") }
            for seed in available {
                guard let record = imported[seed.id],
                      record.document.metadata.isSystemWorkspace == seed.isSystemWorkspace,
                      record.revisions.dirtyRevision == nil
                else { throw Failure.seedMismatch(seed.name) }
            }
            if available.contains(where: { $0.id == Self.aardvarkID }), available.contains(where: { $0.id == Self.defaultID }) {
                let order = snapshot.workspaces.map(\.document.workspaceID)
                let expectsAardvarkFirst = seeds.first { $0.id == Self.aardvarkID }?.name == "Aardvark"
                guard (order.firstIndex(of: Self.aardvarkID)! < order.firstIndex(of: Self.defaultID)!) == expectsAardvarkFirst else {
                    throw Failure.seedMismatch("unexpected runtime catalog order")
                }
            }
        }

        /// Restore only this fixture's stale migration index/document after a real tombstoned delete.
        func deleteAndRestoreLegacyGhost(_ ghost: WorkspaceModel) async throws {
            let indexBytes = try Data(contentsOf: indexURL)
            let documentURL = workspaceURL(for: ghost)
            let documentBytes = try Data(contentsOf: documentURL)
            XCTAssertEqual(try JSONDecoder().decode(WorkspaceModel.self, from: documentBytes).id, ghost.id)
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -11421)
            let catalog = await client.snapshot()
            let record = await client.canonicalWorkspaceSnapshot(ghost.id)
            let canonical = try XCTUnwrap(record)
            let outcome = await client.delete(
                workspaceID: ghost.id, expectedCatalogRevision: catalog.catalogRevision,
                expectedWorkspaceRevision: canonical.revisions.workingRevision
            )
            XCTAssertEqual(outcome.disposition, .applied)
            let deleted = await client.snapshot()
            XCTAssertFalse(deleted.workspaces.contains { $0.document.workspaceID == ghost.id })
            XCTAssertFalse(deleted.unavailableWorkspaceIDs.contains(ghost.id))
            let missing = await client.canonicalWorkspaceSnapshot(ghost.id)
            XCTAssertNil(missing)
            try FileManager.default.createDirectory(at: documentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try documentBytes.write(to: documentURL, options: .atomic)
            try indexBytes.write(to: indexURL, options: .atomic)
            XCTAssertTrue(try legacyIDs().contains(ghost.id))
        }

        func legacyIDs() throws -> Set<UUID> {
            try Set(JSONDecoder().decode([WorkspaceIndexEntry].self, from: Data(contentsOf: indexURL)).map(\.id))
        }

        private var indexURL: URL {
            storage.appendingPathComponent("workspacesIndex.json")
        }

        func workspaceURL(for workspace: WorkspaceModel) -> URL {
            storage.appendingPathComponent(DomainWorkspaceStoragePath.directoryName(name: workspace.name, id: workspace.id))
                .appendingPathComponent("workspace.json")
        }

        // MARK: Construction

        func makeWindow(intent: MainWindowOpenIntent, registry: WindowStatesManager) -> WindowState {
            let window = WindowState(openIntentOverride: intent, windowStatesManager: registry, domainRuntime: runtime)
            windows.append(window)
            return window
        }

        /// Production composition with its sole bridge; no NSWindow, registration, or server.
        func makeWindow(configureOracle: (@MainActor (OracleViewModel) -> Void)? = nil) -> WindowState {
            let window = WindowState(
                contextBuilderProviderFactory: { _, _, _, _ in
                    UnsupportedHeadlessAgentProvider(reason: "NewWindowInitialSelection fixture never streams")
                },
                domainRuntime: runtime,
                keyManager: KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())),
                codexModelPollingService: polling,
                loadStoredAPISettingsDataOnInit: false
            )
            configureOracle?(window.oracleViewModel)
            guard let bridge = window.domainWorkspacePresentationBridgeForTesting else {
                preconditionFailure("Window fixture requires a domain workspace presentation bridge")
            }
            projectionObserversByWindowID[window.windowID] = DomainWorkspaceProjectionObserver(bridge: bridge)
            windows.append(window)
            return window
        }

        func projectionObserver(for window: WindowState) -> DomainWorkspaceProjectionObserver {
            guard let observer = projectionObserversByWindowID[window.windowID] else {
                preconditionFailure("Window fixture is missing its projection observer")
            }
            return observer
        }

        func projectionState(
            for window: WindowState
        ) -> DomainWorkspacePresentationBridge.ProjectionObservationState {
            guard let bridge = window.domainWorkspacePresentationBridgeForTesting else {
                preconditionFailure("Window fixture is missing its projection bridge")
            }
            return bridge.projectionObservationStateForTesting
        }

        /// Constructs the route and installs its sole recorder synchronously, before any test yield
        /// can let the route's initial RunLoop.main delivery run.
        func makeRecordedRoute(for window: WindowState) -> (route: ContentViewModel, recorder: SelectionRecorder) {
            let route = ContentViewModel(state: window)
            let recorder = SelectionRecorder(manager: window.workspaceManager, route: route)
            routes.append(route)
            recorders.append(recorder)
            return (route, recorder)
        }

        /// Real Window with its sole Bridge stopped/joined, so DEBUG seams are installed
        /// before the restarted Bridge's first projection.
        func makeWindowWithHeldInitialProjection(configureOracle: (@MainActor (OracleViewModel) -> Void)? = nil) async -> (
            WindowState, WorkspaceManagerViewModel, ChooserRecorder, ProjectionEventRecorder
        ) {
            let window = makeWindow(configureOracle: configureOracle)
            let chooser = makeChooserRecorder(manager: window.workspaceManager)
            await window.joinDomainWorkspaceBridgeForTesting()
            return (window, window.workspaceManager, chooser, recordProjectionEvents(window))
        }

        /// Re-lays out the SAME offscreen hosts until `done` (bounded; drains the run loop, no sleeps).
        func relayout(_ hosts: [NSView], until done: () -> Bool) async throws {
            for _ in 0 ..< 20 {
                for host in hosts {
                    host.needsLayout = true
                    host.layoutSubtreeIfNeeded()
                }
                if done() { return }
                let drain = Signal("offscreen chooser run-loop drain")
                RunLoop.main.schedule { drain.fire() }
                try await wait(drain)
            }
        }

        /// Repairs an unavailable seed by writing its document bytes into isolated storage.
        func writeSeedDocument(_ id: UUID) throws {
            try writeDocument(XCTUnwrap(seeds.first { $0.id == id }))
        }

        func writeDocument(_ workspace: WorkspaceModel) throws {
            let url = workspaceURL(for: workspace)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(workspace).write(to: url, options: .atomic)
        }

        /// Writes the isolated legacy index; nil writes malformed bytes (aggregate degradation).
        func writeLegacyIndex(_ workspaces: [WorkspaceModel]?) throws {
            let bytes = try workspaces.map { workspaces in
                try JSONEncoder().encode(workspaces.map {
                    WorkspaceIndexEntry(
                        id: $0.id, name: $0.name, customStoragePath: nil,
                        isSystemWorkspace: $0.isSystemWorkspace, isHiddenInMenus: $0.isHiddenInMenus
                    )
                })
            } ?? Data("not-a-workspace-index".utf8)
            try bytes.write(to: indexURL, options: .atomic)
        }

        func awaitCatalogRefresh(_ window: WindowState) async {
            await window.domainWorkspacePresentationBridgeForTesting?.awaitCatalogRefreshForTesting()
        }

        func makeChooserRecorder(manager: WorkspaceManagerViewModel) -> ChooserRecorder {
            let recorder = ChooserRecorder(manager: manager)
            chooserRecorders.append(recorder)
            return recorder
        }

        func makeRecorder(manager: WorkspaceManagerViewModel) -> SelectionRecorder {
            let recorder = SelectionRecorder(manager: manager, route: nil)
            recorders.append(recorder)
            return recorder
        }

        /// Manager-level fixture with startup disabled and no competing live bridge.
        func makeManager(
            withAuthority: Bool = true,
            coordinator: WorkspaceActivityCoordinator? = nil
        ) -> WorkspaceManagerViewModel {
            let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
            let files = WorkspaceFilesViewModel()
            let api = APISettingsViewModel(aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false)
            let windowID = -1128 - managers.count
            let prompt = PromptViewModel(
                fileManager: files, apiSettingsViewModel: api, windowID: windowID,
                settingsManager: WindowSettingsManager(windowID: windowID)
            )
            let manager = WorkspaceManagerViewModel(
                fileManager: files,
                promptViewModel: prompt,
                domainWorkspaceAuthorityClient: withAuthority
                    ? DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: windowID)
                    : nil,
                workspaceActivityCoordinator: coordinator ?? WorkspaceActivityCoordinator(),
                performInitialWorkspaceActivation: false
            )
            managers.append(manager)
            return manager
        }

        func makeGate() -> Gate {
            let gate = Gate()
            gates.append(gate)
            return gate
        }

        /// The windows and session writers borrow the selected runtime. Join them
        /// on both exits before the composition restores its normal registry.
        func withScopedRuntime(_ body: () async throws -> Void) async throws {
            try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
                do {
                    try await body()
                } catch {
                    await shutdown()
                    throw error
                }
                await shutdown()
            }
        }

        func ownSavedHostForCleanup(_ host: AgentSessionRuntimeHost, sessionID: UUID) {
            // Ending a preparation schedules cleanup but does not await the writer.
            joinHostForCleanup(host) {
                WindowStatesManager.shared.sessionLinkHost.startSavedHostRetirement(host, sessionID: sessionID, destructive: false)
            }
        }

        func ownAgentHostForCleanup(_ host: AgentSessionRuntimeHost) {
            joinHostForCleanup(host) { host.beginAuthorizedRetirement() }
        }

        private func joinHostForCleanup(_ host: AgentSessionRuntimeHost, start: @escaping @MainActor () -> AgentSessionHostDrainRuntime) {
            guard cleanupHostIDs.insert(ObjectIdentifier(host)).inserted else { return }
            ownedJoins.append { [weak self] in
                // Resource cleanup can outlive the writer claim. Join an existing drain first.
                guard host.scope.retainedDrain != nil || !host.scope.hasReleasedWriterClaims else { return }
                let drain = host.scope.retainedDrain ?? start()
                let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
                if result != .released { self?.canRemoveStorage = false }
                XCTAssertEqual(result, .released)
            }
        }

        func startOwned<Value>(_ operation: @escaping @MainActor () async -> Value) -> Task<Value, Never> {
            let task = Task { await operation() }
            ownedJoins.append { _ = await task.value }
            return task
        }

        func markTornDown(_ window: WindowState) {
            tornDownWindowIDs.insert(window.windowID)
        }

        // MARK: Hooks

        func holdPublication(_ manager: WorkspaceManagerViewModel, of workspaceID: UUID) -> Hold {
            let hold = Hold(gate: makeGate(), entered: Signal("switch reached publication"))
            manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting { id in
                guard id == workspaceID, hold.entered.count == 0 else { return }
                hold.entered.fire()
                await hold.gate.wait()
            }
            return hold
        }

        func holdHydrationSpawn(_ manager: WorkspaceManagerViewModel, of workspaceID: UUID) -> Hold {
            let hold = Hold(gate: makeGate(), entered: Signal("published switch reached hydration spawn"))
            manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { id in
                guard id == workspaceID, hold.entered.count == 0 else { return }
                hold.entered.fire()
                await hold.gate.wait()
            }
            return hold
        }

        func countRecoveryBegins(_ manager: WorkspaceManagerViewModel) -> Counter {
            let counter = Counter()
            manager.setWorkspaceSwitchRecoveryWillBeginHandlerForTesting { counter.increment() }
            return counter
        }

        // MARK: Observation

        /// A deadline detects failed progress; it never establishes ordering.
        func wait(_ signal: Signal, timeout: TimeInterval = 15) async throws {
            guard await XCTWaiter.fulfillment(of: [signal.expectation], timeout: timeout) == .completed else {
                releaseAllGates()
                throw Failure.timedOut(signal.expectation.expectationDescription)
            }
        }

        /// Acknowledges that a bridge waiter is registered (bounded; no sleeps).
        func awaitPendingProjectionWaiter(_ observer: DomainWorkspaceProjectionObserver) async throws {
            for _ in 0 ..< 10000 {
                if observer.pendingWaiterCount > 0 { return }
                await Task.yield()
            }
            releaseAllGates()
            throw Failure.timedOut("projection waiter registration")
        }

        /// Requires an accepted catalog THROUGH the current authority sequence. Receipt/completeness
        /// assertions must use this, never a silently older receipt beneath a later self echo.
        @discardableResult
        func awaitCatalogProjection(
            _ window: WindowState
        ) async throws -> DomainWorkspacePresentationBridge.ProjectionCheckpoint {
            let catalog = await runtime.workspaceStore.snapshot()
            guard let accepted = await projectionObserver(for: window).waitForProjection(
                afterGeneration: 0, through: catalog.publicationSequence,
                requireCatalogApplication: true, timeout: .seconds(15)
            ) else {
                releaseAllGates()
                throw Failure.timedOut("bridge catalog projection through \(catalog.publicationSequence)")
            }
            return accepted
        }

        /// Route/lifecycle journeys need current catch-up over an existing accepted baseline, not a
        /// new catalog receipt for a valid self echo. Returns the actual current checkpoint, not the baseline.
        @discardableResult
        func awaitCaughtUpWithCatalogBaseline(
            _ window: WindowState
        ) async throws -> DomainWorkspacePresentationBridge.ProjectionCheckpoint {
            let catalog = await runtime.workspaceStore.snapshot()
            guard let caughtUp = await projectionObserver(for: window).waitForProjection(
                afterGeneration: 0, through: catalog.publicationSequence, timeout: .seconds(15)
            ), projectionState(for: window).catalogCheckpoint != nil else {
                releaseAllGates()
                throw Failure.timedOut("bridge catch-up with catalog baseline through \(catalog.publicationSequence)")
            }
            return caughtUp
        }

        func recordProjectionEvents(_ window: WindowState) -> ProjectionEventRecorder {
            guard let bridge = window.domainWorkspacePresentationBridgeForTesting else {
                preconditionFailure("Window fixture is missing its projection bridge")
            }
            let recorder = ProjectionEventRecorder(bridge: bridge)
            projectionEventRecorders.append(recorder)
            return recorder
        }

        /// Captures the real active-ID emission count, then waits until the route subscription has
        /// consumed every emission through that fixed target.
        func acknowledgeRouteConsumption(_ recorder: SelectionRecorder) async throws {
            let target = recorder.emittedIDs.count
            if let signal = recorder.signalWhenConsumed(through: target) {
                try await wait(signal)
            }
            XCTAssertGreaterThanOrEqual(recorder.consumedIDs.count, target)
        }

        /// WindowState's active-ID observer also schedules on RunLoop.main. Enqueueing directly on
        /// that scheduler acknowledges all observer work scheduled before this call without adding
        /// another route model or relying on a final-state-only wait.
        func acknowledgeWindowObservers(_: WindowState) async throws {
            let acknowledged = Signal("window active-ID observers drained")
            RunLoop.main.schedule { acknowledged.fire() }
            try await wait(acknowledged)
        }

        @discardableResult
        func assertNoUnsolicitedSelection(
            _ recorder: SelectionRecorder,
            routeStart: Int,
            context: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) -> Bool {
            let nonSystemIDs = Set(seeds.filter { !$0.isSystemWorkspace }.map(\.id))
            let emitted = recorder.emittedIDs.compactMap(\.self).filter { nonSystemIDs.contains($0) }
            XCTAssertTrue(emitted.isEmpty, "\(context): unsolicited non-System emission \(emitted)", file: file, line: line)
            let consumed = recorder.consumedIDs.compactMap(\.self).filter { nonSystemIDs.contains($0) }
            XCTAssertTrue(consumed.isEmpty, "\(context): route consumed non-System \(consumed)", file: file, line: line)
            let routes = recorder.routes.dropFirst(routeStart)
            let publishedMain = routes.contains(.main)
            XCTAssertFalse(publishedMain, "\(context): post-chooser .main publication \(Array(routes))", file: file, line: line)
            return emitted.isEmpty && consumed.isEmpty && !publishedMain
        }

        // MARK: Canonical updates

        /// Commits a new canonical record through a distinct authority window (no self-echo bypass)
        /// and waits for the window's bridge to apply it.
        @discardableResult
        func commitWorkspace(
            named name: String, isSystem: Bool = false, window: WindowState, awaitProjection: Bool = true
        ) async throws -> WorkspaceModel {
            let model = Self.model(id: UUID(), name: name, isSystem: isSystem)
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -11280)
            _ = try await client.create(model, fileURL: workspaceURL(for: model), operationID: UUID())
            if awaitProjection { try await awaitCatalogProjection(window) }
            return model
        }

        func restoreEntry(
            for workspaceID: UUID?, window: WindowState,
            workspaceName: String? = nil, primaryRepoPath: String? = nil,
            isSystemWorkspace: Bool? = nil
        ) -> WindowSessionEntry {
            let seed = workspaceID.flatMap { id in seeds.first { $0.id == id } }
            return WindowSessionEntry(
                windowKind: window.kind,
                workspaceID: workspaceID,
                workspaceName: workspaceName ?? seed?.name,
                isSystemWorkspace: isSystemWorkspace ?? seed?.isSystemWorkspace ?? false,
                isEphemeral: false,
                primaryRepoPath: primaryRepoPath,
                lastFocused: true,
                workspaceInstanceNumber: nil
            )
        }

        /// Re-stamps a real runtime snapshot so ordering/completeness permutations keep real records.
        func catalog(
            _ base: DomainWorkspaceCatalogSnapshot,
            sequence: UInt64,
            catalogRevision: UInt64,
            bootstrapped: Bool = true,
            health: DomainAuthorityHealth = .writable,
            dropping: Set<UUID> = [],
            unavailable: Set<UUID> = []
        ) -> DomainWorkspaceCatalogSnapshot {
            DomainWorkspaceCatalogSnapshot(
                runtimeIdentity: base.runtimeIdentity, isBootstrapped: bootstrapped, publicationSequence: sequence,
                catalogRevision: catalogRevision, health: health,
                workspaces: base.workspaces.filter { !dropping.contains($0.document.workspaceID) },
                unavailableWorkspaceIDs: unavailable
            )
        }

        func decoded(_ snapshot: DomainWorkspaceCatalogSnapshot) throws -> [WorkspaceModel] {
            try snapshot.workspaces.map {
                try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: $0.document.documentBytes, fileURL: $0.document.fileURL
                )
            }
        }

        private func nextSequence() -> UInt64 {
            publicationSequence += 1
            return publicationSequence
        }

        private func revisions(_ models: [WorkspaceModel], dirty: Set<UUID>, sequence: UInt64) -> [UUID: DomainRevisionState] {
            Dictionary(uniqueKeysWithValues: models.map { model in
                (model.id, DomainRevisionState(
                    workingRevision: sequence,
                    savedRevision: dirty.contains(model.id) ? sequence - 1 : sequence,
                    dirtyRevision: dirty.contains(model.id) ? sequence : nil
                ))
            })
        }

        /// Production full projection with explicit revision inputs and no file-URL mappings.
        func project(
            _ manager: WorkspaceManagerViewModel,
            _ models: [WorkspaceModel],
            dirty: Set<UUID> = [],
            preferred: UUID? = nil
        ) {
            let sequence = nextSequence()
            manager.applyDomainWorkspaceProjection(
                models,
                fileURLsByWorkspaceID: [:],
                revisionsByWorkspaceID: revisions(models, dirty: dirty, sequence: sequence),
                digestsByWorkspaceID: Dictionary(uniqueKeysWithValues: models.map { ($0.id, "digest-\($0.id)") }),
                healthByWorkspaceID: Dictionary(uniqueKeysWithValues: models.map { ($0.id, DomainAuthorityHealth.writable) }),
                catalogRevision: sequence,
                preferredActiveWorkspaceID: preferred,
                publicationSequence: sequence
            )
        }

        /// Metadata-only projection with unchanged digests.
        func projectMetadata(
            _ manager: WorkspaceManagerViewModel,
            _ models: [WorkspaceModel],
            dirty: Set<UUID> = []
        ) {
            let sequence = nextSequence()
            let revisions = revisions(models, dirty: dirty, sequence: sequence)
            let digests = Dictionary(uniqueKeysWithValues: models.map { ($0.id, "digest-\($0.id)") })
            let health = Dictionary(uniqueKeysWithValues: models.map { ($0.id, DomainAuthorityHealth.writable) })
            manager.applyDomainAuthorityMetadataProjection(
                revisionsByWorkspaceID: revisions, digestsByWorkspaceID: digests, healthByWorkspaceID: health,
                catalogRevision: sequence, publicationSequence: sequence
            )
        }

        // MARK: Cleanup

        func releaseAllGates() {
            gates.forEach { $0.release() }
        }

        /// Joined teardown on every exit: gates → hooks → owned work → observers → bridge →
        /// window teardown and drains → polling/runtime → writers → defaults → storage.
        func shutdown() async {
            guard !didShutdown else { return }
            didShutdown = true
            // Close before releasing startup so a failure path cannot dispatch late restore work.
            for window in windows where !tornDownWindowIDs.contains(window.windowID) {
                window.beginClose()
            }
            releaseAllGates()
            await bootstrapGate?.release()
            if let runtime { await runtime.workspaceStore.testSetBeforeBootstrapPersistence(nil) }
            for manager in windows.map(\.workspaceManager) + managers {
                manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting(nil)
                manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting(nil)
                manager.setWorkspaceSwitchRecoveryWillBeginHandlerForTesting(nil)
                manager.setCatalogRecordDecodeFailureForTesting(nil)
                manager.beforeAuthorityRestoreSavedReadForTesting = nil
                manager.beforeFailedSaveCatalogApplicationForTesting = nil
                for id in manager.pendingConsolidatedRestoreIDs {
                    manager.setActiveConsolidatedRestoreProtectionForTesting(id, isProtected: false)
                }
            }
            for window in windows {
                window.domainWorkspacePresentationBridgeForTesting?.afterCatalogReloadForTesting = nil
                window.domainWorkspacePresentationBridgeForTesting?.catalogPreparationDidFinishForTesting = nil
                await window.workspaceFileContextStore.setRootLoadWillReturnHandlerForTesting(nil)
                window.workspaceManager.postSwitchGitDataLoadShutdownWillJoinForTesting = nil
            }
            if let runtimeStartTask {
                do { try await runtimeStartTask.value } catch { XCTFail("Fixture runtime start failed: \(error)") }
            }
            if bootstrapGate != nil, let runtime {
                let joined = await runtime.workspaceStore.snapshot()
                XCTAssertTrue(joined.isBootstrapped, "Released shared bootstrap must join before storage removal")
            }
            runtimeStartTask = nil
            bootstrapGate = nil
            // Closing a presenter deliberately leaves independent Agent writers alive.
            // Include windows that the test already closed, even when they had no roots.
            for window in windows {
                if let host = window.detachedAgentExecutionAtClose?.host {
                    ownAgentHostForCleanup(host)
                }
            }
            for join in ownedJoins {
                await join()
            }
            ownedJoins.removeAll()
            for window in windows {
                await window.workspaceManager.awaitInitialized()
            }
            chooserRecorders.forEach { $0.detach() }
            chooserRecorders.removeAll()
            recorders.forEach { $0.detach() }
            recorders.removeAll()
            projectionEventRecorders.forEach { $0.detach() }
            projectionEventRecorders.removeAll()
            for route in routes {
                route.setWorkspaceRouteConsumptionHandlerForTesting(nil)
            }
            routes.removeAll()
            var closingStores: [ObjectIdentifier: WorkspaceFileContextStore] = [:]
            for window in windows {
                let store = window.workspaceFileContextStore
                closingStores[ObjectIdentifier(store)] = store
                let manager = window.workspaceManager
                await window.joinDomainWorkspaceBridgeForTesting()
                if !tornDownWindowIDs.contains(window.windowID) {
                    await window.tearDown()
                }
                await manager.waitUntilPostSwitchGitDataLoadComplete()
                await manager.debugDrainScheduledSaves()
                for workspace in manager.workspaces where !workspace.isEphemeral {
                    await manager.debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: workspace.id)
                }
                if let registry = window.workspaceRuntimeRegistry {
                    let attached = await registry.runtime(for: .window(window.windowID))
                    XCTAssertNil(attached, "A closed window must release its viewport")
                }
            }
            for store in closingStores.values {
                do {
                    try await AsyncTestWait.waitUntil("all fixture windows and idle Agent hosts release their roots") {
                        await store.roots().isEmpty
                    }
                } catch {
                    XCTFail("Fixture root cleanup failed: \(error)")
                }
            }
            windows.removeAll()
            projectionObserversByWindowID.removeAll()
            for manager in managers {
                await manager.debugDrainScheduledSaves()
                manager.prepareForWindowClose()
                await manager.awaitRootReconciliationShutdown()
            }
            managers.removeAll()
            await polling.shutdown()
            if !networkWasRunning { await ServerNetworkManager.shared.stop() }
            if let runtime {
                let result = await runtime.shutdown()
                XCTAssertEqual(result.finalLifecycle, .stopped)
            }
            runtime = nil
            for seed in seeds {
                let document = workspaceURL(for: seed)
                await WorkspaceDiskWriterComposition.processWriter.flush(url: document)
                if canRemoveStorage {
                    await AgentSessionDataService.shared.test_drainWorkspaceSidecarIO(
                        forAgentSessionsFolder: document.deletingLastPathComponent().appendingPathComponent("AgentSessions", isDirectory: true)
                    )
                }
            }
            await WorkspaceDiskWriterComposition.processWriter.flush(url: indexURL)
            if changedDefaults {
                restore(previousStoragePreference, forKey: "GlobalCustomStorageURL")
                restore(previousOnboardingPreference, forKey: "agentOnboardingHasSeen")
            }
            guard canRemoveStorage else { return }
            do {
                if FileManager.default.fileExists(atPath: base.path) {
                    try FileManager.default.removeItem(at: base)
                }
            } catch {
                XCTFail("Fixture directory cleanup failed: \(error)")
            }
        }

        private func restore(_ value: Any?, forKey key: String) {
            if let value {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        private actor EmptyModelClient: CodexModelListingClient {
            func listModels(limit: Int) async throws -> [CodexAppServerClient.RemoteModel] {
                []
            }

            func stop() async {}
        }
    }
#endif

// MARK: - WindowRestoreLifetime contract

/// Contract tests for `WindowRestoreLifetime`: execution and protection are independent
/// lifetimes, protection is fenced by acceptance order, and capture follows the documented
/// precedence. Window/manager journeys live in `NewWindowInitialSelectionTests` above.
final class WindowRestoreLifetimeTests: XCTestCase {
    private func entry(_ id: UUID = UUID(), isSystem: Bool = false) -> WindowSessionEntry {
        WindowSessionEntry(
            windowKind: .standard,
            workspaceID: id,
            workspaceName: nil,
            isSystemWorkspace: isSystem,
            isEphemeral: false,
            primaryRepoPath: nil,
            lastFocused: false,
            workspaceInstanceNumber: nil
        )
    }

    private func preservedID(_ disposition: WindowRestoreLifetime.CaptureDisposition) -> UUID? {
        if case let .preserve(entry) = disposition { return entry.workspaceID }
        return nil
    }

    private func isOmit(_ disposition: WindowRestoreLifetime.CaptureDisposition) -> Bool {
        if case .omit = disposition { return true }
        return false
    }

    private func isCaptureLive(_ disposition: WindowRestoreLifetime.CaptureDisposition) -> Bool {
        if case .captureLive = disposition { return true }
        return false
    }

    func testRetirementEndsExecutionButKeepsProtection() {
        var lifetime = WindowRestoreLifetime()
        let requested = entry()
        var completions = 0
        XCTAssertNil(lifetime.accept(requested) { completions += 1 })

        let retired = lifetime.retirePending()
        retired?()
        XCTAssertEqual(completions, 1)
        XCTAssertFalse(lifetime.hasPendingEntry)
        XCTAssertEqual(lifetime.protectedEntry?.workspaceID, requested.workspaceID, "Explicit intent wins over dispatch only")
        XCTAssertNil(lifetime.retirePending(), "Execution ends exactly once")
        XCTAssertNil(lifetime.takePendingForDispatch())
    }

    func testReleasedCompletionKeepsEntryPendingAndRunsOnce() throws {
        var lifetime = WindowRestoreLifetime()
        let requested = entry()
        var completions = 0
        _ = lifetime.accept(requested) { completions += 1 }

        lifetime.releasePendingCompletion()?()
        XCTAssertEqual(completions, 1)
        XCTAssertTrue(lifetime.hasPendingEntry, "Releasing the obligation does not end execution")
        XCTAssertEqual(lifetime.protectedEntry?.workspaceID, requested.workspaceID)
        XCTAssertNil(lifetime.releasePendingCompletion())

        let dispatch = try XCTUnwrap(lifetime.takePendingForDispatch())
        XCTAssertEqual(dispatch.entry.workspaceID, requested.workspaceID)
        XCTAssertNil(dispatch.completion, "A released completion is never invoked again")
        _ = lifetime.accept(requested) { completions += 1 }
        lifetime.releasePendingCompletion()?()
        XCTAssertNil(lifetime.retirePending())
        XCTAssertEqual(completions, 2)
    }

    func testDispatchOwnsItsCompletionAcrossNewerAcceptance() throws {
        var lifetime = WindowRestoreLifetime()
        var log: [String] = []
        _ = lifetime.accept(entry()) { log.append("first") }
        let dispatch = try XCTUnwrap(lifetime.takePendingForDispatch())
        XCTAssertNil(lifetime.accept(entry()) { log.append("second") }, "A dispatched completion is never displaced")
        dispatch.completion?()
        let retired = lifetime.retirePending()
        retired?()
        XCTAssertEqual(log, ["first", "second"])
    }

    func testNewerAcceptanceReturnsDisplacedCompletionAndReplacesProtection() {
        var lifetime = WindowRestoreLifetime()
        var log: [String] = []
        _ = lifetime.accept(entry()) { log.append("displaced") }
        let newer = entry()
        let displaced = lifetime.accept(newer) { log.append("newer") }
        XCTAssertEqual(lifetime.protectedEntry?.workspaceID, newer.workspaceID, "Installed before the caller runs displaced")
        displaced?()
        XCTAssertEqual(log, ["displaced"])
    }

    func testSelectionPublishedBeforeAcceptanceCannotReleaseIt() {
        var lifetime = WindowRestoreLifetime()
        let staleWitness = lifetime.selectionWitness
        let requested = entry()
        _ = lifetime.accept(requested, completion: nil)

        lifetime.noteRealSelectionPublished(staleWitness)
        XCTAssertEqual(lifetime.protectedEntry?.workspaceID, requested.workspaceID)

        // Same target accepted twice: workspace identity is not acceptance identity.
        let witnessAfterFirst = lifetime.selectionWitness
        _ = lifetime.accept(requested, completion: nil)
        lifetime.noteRealSelectionPublished(witnessAfterFirst)
        XCTAssertNotNil(lifetime.protectedEntry, "A re-acceptance of the same target is still newer")

        lifetime.noteRealSelectionPublished(lifetime.selectionWitness)
        XCTAssertNil(lifetime.protectedEntry, "A selection published after acceptance releases it")
    }

    func testCaptureDispositionPrecedence() {
        var lifetime = WindowRestoreLifetime()
        XCTAssertTrue(isOmit(lifetime.captureDisposition(for: .none)), "No selection, no protection: omit")
        XCTAssertTrue(isOmit(lifetime.captureDisposition(for: .ephemeral)))
        XCTAssertTrue(isCaptureLive(lifetime.captureDisposition(for: .persistent)))

        let requested = entry()
        _ = lifetime.accept(requested, completion: nil)
        XCTAssertEqual(preservedID(lifetime.captureDisposition(for: .none)), requested.workspaceID)
        XCTAssertTrue(isOmit(lifetime.captureDisposition(for: .ephemeral)), "Ephemeral exclusion wins over protection")
        XCTAssertTrue(
            isCaptureLive(lifetime.captureDisposition(for: .persistent)),
            "Protection never overrides a real live selection"
        )
    }
}

@MainActor
final class WorkspaceChooserPublicationTests: XCTestCase {
    @MainActor
    private final class Owner {
        private let publication: WorkspaceChooserPublication

        var presentation: WorkspaceChooserPresentation {
            get { publication.current }
            set { publication.current = newValue }
        }

        var presentationChanges: AnyPublisher<WorkspaceChooserPresentation, Never> {
            publication.publisher
        }

        init(_ initial: WorkspaceChooserPresentation) {
            publication = WorkspaceChooserPublication(wrappedValue: initial)
        }
    }

    private func ready(
        generation: UInt64, complete: Bool = true,
        rows: [WorkspaceModel] = [], refresh: WorkspaceChooserRefresh = .current
    ) -> WorkspaceChooserPresentation {
        .ready(.init(workspaces: rows, source: .authority(.init(
            publicationSequence: generation, catalogRevision: generation,
            reconciliationGeneration: generation, isComplete: complete
        ))), refresh: refresh)
    }

    func testStampOnlyChangeDeliversSubjectAndStoresCurrentStampWithoutManagerInvalidation() {
        let initial = ready(generation: 1)
        let next = ready(generation: 2)
        let owner = Owner(initial)
        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        var emitted: [WorkspaceChooserPresentation] = []
        var gettersDuringDelivery: [WorkspaceChooserPresentation] = []
        withObservationTracking {
            _ = owner.presentation
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }
        let subject = owner.presentationChanges.dropFirst().sink {
            emitted.append($0)
            gettersDuringDelivery.append(owner.presentation)
        }
        defer { subject.cancel() }
        owner.presentation = next
        XCTAssertEqual(invalidations.withLock { $0 }, 0)
        XCTAssertEqual(emitted, [next])
        XCTAssertEqual(gettersDuringDelivery, [initial], "delivery retains preassignment semantics")
        XCTAssertEqual(owner.presentation, next)
        var newSubscriberValue: WorkspaceChooserPresentation?
        let newSubscriber = owner.presentationChanges.sink { newSubscriberValue = $0 }
        newSubscriber.cancel()
        XCTAssertEqual(newSubscriberValue, next)
        owner.presentation = next
        XCTAssertEqual(emitted, [next], "identical values retain existing deduplication")
        let third = ready(generation: 3)
        owner.presentation = third
        XCTAssertEqual(invalidations.withLock { $0 }, 0)
        XCTAssertEqual(emitted, [next, third])
        let changedRows = ready(generation: 4, rows: [WorkspaceModel(id: UUID(), name: "Visible change", repoPaths: [])])
        owner.presentation = changedRows
        XCTAssertEqual(invalidations.withLock { $0 }, 1, "stamp chain must not swallow a later row change")
        XCTAssertEqual(emitted, [next, third, changedRows])
        XCTAssertEqual(gettersDuringDelivery, [initial, next, third])
        XCTAssertEqual(owner.presentation, changedRows)
    }

    func testNonStampChangesStillInvalidateAndDeliver() {
        let failure = WorkspaceChooserFailure(id: UUID(), kind: .notBootstrapped, publicationSequence: 1, catalogRevision: 1)
        let row = WorkspaceModel(id: UUID(), name: "Saved", repoPaths: [])
        let healthy = ready(generation: 1)
        let cases: [(String, WorkspaceChooserPresentation, WorkspaceChooserPresentation)] = [
            ("rows", healthy, ready(generation: 2, rows: [row])),
            ("refresh", healthy, ready(generation: 2, refresh: .failed(failure))),
            ("unhealthy stamps", ready(generation: 1, refresh: .failed(failure)), ready(generation: 2, refresh: .failed(failure))),
            ("incomplete stamps", ready(generation: 1, complete: false), ready(generation: 2, complete: false)),
            ("complete to incomplete", healthy, ready(generation: 2, complete: false)),
            ("incomplete to complete", ready(generation: 1, complete: false), ready(generation: 2)),
            ("local to authority", .ready(.init(workspaces: [], source: .local), refresh: .current), ready(generation: 2)),
            ("authority to local", healthy, .ready(.init(workspaces: [], source: .local), refresh: .current)),
            ("loading to ready", .loading, ready(generation: 2)),
            ("ready to loading", healthy, .loading),
            ("failed to ready", .failed(failure), ready(generation: 2))
        ]
        for (label, initial, next) in cases {
            let owner = Owner(initial)
            let invalidations = OSAllocatedUnfairLock(initialState: 0)
            var emitted: [WorkspaceChooserPresentation] = []
            withObservationTracking {
                _ = owner.presentation
            } onChange: {
                invalidations.withLock { $0 += 1 }
            }
            let subject = owner.presentationChanges.dropFirst().sink { emitted.append($0) }
            owner.presentation = next
            XCTAssertEqual(invalidations.withLock { $0 }, 1, label)
            XCTAssertEqual(emitted, [next], label)
            XCTAssertEqual(owner.presentation, next, label)
            subject.cancel()
        }
    }

    func testStampOnlySubjectReentrancyKeepsNewestWriteAndAnnouncedComparison() {
        let initial = ready(generation: 1)
        let announced = ready(generation: 2)
        let newest = ready(generation: 3)
        let owner = Owner(initial)
        var emitted: [WorkspaceChooserPresentation] = []
        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = owner.presentation
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }
        let subject = owner.presentationChanges.dropFirst().sink { value in
            emitted.append(value)
            if value == announced {
                XCTAssertEqual(owner.presentation, initial)
                owner.presentation = newest
            }
        }
        defer { subject.cancel() }
        owner.presentation = announced
        XCTAssertEqual(emitted, [announced, newest])
        XCTAssertEqual(owner.presentation, newest)
        XCTAssertEqual(invalidations.withLock { $0 }, 0)
    }

    func testReentrantStampOnlyWriteComparesAnnouncedRowsNotPreassignmentGetter() {
        let initial = ready(generation: 1)
        let rows = [WorkspaceModel(id: UUID(), name: "New row", repoPaths: [])]
        let announced = ready(generation: 2, rows: rows)
        let newest = ready(generation: 3, rows: rows)
        let owner = Owner(initial)
        var emitted: [WorkspaceChooserPresentation] = []
        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        @MainActor func armTracking() {
            withObservationTracking {
                _ = owner.presentation
            } onChange: {
                invalidations.withLock { $0 += 1 }
                MainActor.assumeIsolated { armTracking() }
            }
        }
        armTracking()
        let subject = owner.presentationChanges.dropFirst().sink { value in
            emitted.append(value)
            if value == announced {
                XCTAssertEqual(owner.presentation, initial)
                owner.presentation = newest
            }
        }
        defer { subject.cancel() }
        owner.presentation = announced
        XCTAssertEqual(emitted, [announced, newest])
        XCTAssertEqual(owner.presentation, newest)
        XCTAssertEqual(invalidations.withLock { $0 }, 1, "only the visible row change invalidates")
    }

    func testManagerInvalidationReentrancyStillPreventsOlderSubjectAndBackingWrite() {
        let initial = ready(generation: 1)
        let newest = ready(generation: 3)
        let owner = Owner(initial)
        var emitted: [WorkspaceChooserPresentation] = []
        let subject = owner.presentationChanges.dropFirst().sink { emitted.append($0) }
        let fired = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = owner.presentation
        } onChange: {
            let shouldFire = fired.withLock { flag -> Bool in
                guard !flag else { return false }
                flag = true
                return true
            }
            guard shouldFire else { return }
            MainActor.assumeIsolated {
                owner.presentation = newest
            }
        }
        defer { subject.cancel() }
        owner.presentation = .loading
        XCTAssertTrue(fired.withLock { $0 })
        XCTAssertEqual(emitted, [newest])
        XCTAssertEqual(owner.presentation, newest)
    }
}
