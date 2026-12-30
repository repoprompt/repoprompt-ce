import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
@testable import RepoPromptMCPServer
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

#if DEBUG
    @MainActor
    final class AgentAdmissionRecoveryTests: XCTestCase {
        func testIndependentAdmissionRecoverySavesOnlyItsFencedWorkingRemoval() async throws {
            try await checkIndependentAdmissionRecovery(superseded: false)
        }

        func testIndependentAdmissionRecoveryDoesNotSaveSupersedingWorkingRevision() async throws {
            try await checkIndependentAdmissionRecovery(superseded: true)
        }

        private func checkIndependentAdmissionRecovery(superseded: Bool) async throws {
            let sessionID = UUID()
            let provisional = ComposeTabState(name: "Provisional child", activeAgentSessionID: sessionID)
            let peer = ComposeTabState(name: "Peer", promptText: "preserve this exact peer")
            let workspace = WorkspaceModel(
                name: "Independent admission recovery", repoPaths: [],
                composeTabs: [peer, provisional], activeComposeTabID: peer.id
            )
            let store = try await seedIndependentWorkspace(workspace)
            let beforeRead = await store.canonicalWorkspaceSnapshot(workspace.id)
            let before = try XCTUnwrap(beforeRead)
            XCTAssertTrue(before.health.acceptsMutations)
            XCTAssertNil(before.revisions.dirtyRevision)

            let identity = AgentProvisionalAdmissionIdentity(
                recoveryID: UUID(), workspaceID: workspace.id, tabID: provisional.id,
                sessionID: sessionID, replacementTabID: UUID()
            )
            var ownedCommit: AgentAdmissionRecoveryWorkingCommit?
            let workingCommit = WorkspaceAgentAdmissionRecovery.WorkingCommit(
                read: { ownedCommit }, record: { ownedCommit = $0 }, forget: { ownedCommit = nil }
            )
            let origin = DomainCommandOrigin.appMCP(connectionID: UUID())
            let failedFirstSave = await WorkspaceAgentAdmissionRecovery.recover(
                identity: identity, mutation: .removeTab, store: store, origin: origin,
                decode: { try JSONDecoder().decode(WorkspaceModel.self, from: $0.documentBytes) },
                workingCommit: workingCommit, projection: WorkspaceAgentAdmissionRecovery.independentProjection,
                hooks: .init(allowWorkingSave: { _ in false })
            )
            let owned = try XCTUnwrap(ownedCommit)
            XCTAssertEqual(failedFirstSave, .retryablePartial(owned))
            XCTAssertEqual(owned.revision, before.revisions.workingRevision + 1)
            let dirtyRead = await store.canonicalWorkspaceSnapshot(workspace.id)
            let dirty = try XCTUnwrap(dirtyRead)
            XCTAssertEqual(dirty.revisions.dirtyRevision, owned.revision)
            XCTAssertEqual(dirty.document.contentDigest, owned.digest)
            var interveningDocument: DomainWorkspaceDocument?
            if superseded {
                var changed = try JSONDecoder().decode(WorkspaceModel.self, from: dirty.document.documentBytes)
                changed.composeTabs[0].promptText = "unrelated dirty peer edit"
                let document = try await WorkspaceFileDecodeCache.shared.documentPreparation.document(
                    for: changed, fileURL: dirty.document.fileURL
                )
                let competing = await WorkspaceAgentAdmissionDocument.execute(
                    .replaceWorkingDocument(document), store: store, origin: .appMCP(connectionID: UUID()),
                    expectedRevision: owned.revision
                )
                XCTAssertEqual(competing.disposition, .applied)
                interveningDocument = document
            }
            let result = await WorkspaceAgentAdmissionRecovery.recover(
                identity: identity, mutation: .removeTab, store: store, origin: origin,
                decode: { try JSONDecoder().decode(WorkspaceModel.self, from: $0.documentBytes) },
                workingCommit: workingCommit, projection: WorkspaceAgentAdmissionRecovery.independentProjection
            )
            XCTAssertNil(ownedCommit)
            let afterRead = await store.canonicalWorkspaceSnapshot(workspace.id)
            let after = try XCTUnwrap(afterRead)
            if let interveningDocument {
                XCTAssertEqual(result, .ownershipChanged)
                XCTAssertEqual(after.revisions.workingRevision, owned.revision + 1)
                XCTAssertEqual(after.revisions.dirtyRevision, after.revisions.workingRevision)
                XCTAssertEqual(after.document.contentDigest, interveningDocument.contentDigest)
                XCTAssertEqual(after.revisions.savedRevision, before.revisions.savedRevision)
                return
            }
            XCTAssertEqual(result, .recovered(revision: owned.revision, digest: owned.digest))
            XCTAssertNil(after.revisions.dirtyRevision)
            XCTAssertEqual(after.revisions.workingRevision, owned.revision, "Retry must not replace the owned working bytes")
            let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: after.document.documentBytes)
            XCTAssertEqual(canonical.composeTabs, [peer])
            XCTAssertEqual(canonical.activeComposeTabID, peer.id)
            let saved = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: after.document.fileURL))
            XCTAssertEqual(saved, canonical)
        }

        func testCanonicalBackgroundTabPublishesOnlyAfterBlockedWriterAndDiscardsExactly() async throws {
            let foreground = ComposeTabState(name: "Foreground", promptText: "preserve original foreground")
            let workspace = WorkspaceModel(
                name: "Independent child admission", repoPaths: [], composeTabs: [foreground], activeComposeTabID: foreground.id
            )
            let store = try await seedIndependentWorkspace(workspace)
            let allocation = AgentSessionCreationClaim(workspaceID: workspace.id)
            let runtimeStore = AgentSessionRuntimeStore()
            let scope = runtimeStore.makeScope()
            let tab = ComposeTabState(name: "Child", activeAgentSessionID: allocation.sessionID)
            var creationCommand: AgentSessionRuntimeStore.Command?
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let transaction = WorkspaceAgentCanonicalFreshAdmission(
                authority: .init(store: store, windowID: -910), connectionID: UUID(), coordinator: coordinator
            )
            let result = try await transaction.publish(workspaceID: workspace.id, sessionID: allocation.sessionID, adapters: .init(
                makeTab: { _ in tab }, prepareWriter: { candidate in
                    XCTAssertEqual(candidate, tab)
                    let session = scope.makeSession(tabID: candidate.id)
                    session.beginPersistentBindingTransition()
                    session.installPersistentSessionBinding(.init(
                        tabID: session.tabID, sessionID: allocation.sessionID, workspaceID: workspace.id
                    ))
                    guard let handle = session.acceptFreshCreation(allocation, workspaceID: workspace.id) else { return false }
                    scope.replaceSessions([session.tabID: session])
                    creationCommand = try? scope.admit(session: session, expectedWorkspaceID: workspace.id, requirement: .creation(handle))
                    XCTAssertNil(try? scope.admit(session: session, expectedWorkspaceID: workspace.id), "A provisional writer cannot run")
                    return creationCommand != nil
                }, ownsWriter: { creationCommand?.isCurrent == true }, validateSource: { true }, sourceIsCurrent: { true }
            ))
            guard case let .created(created, receipt, claim) = result else {
                return XCTFail("The exact independent carrier did not commit: \(result)")
            }
            XCTAssertEqual(created, tab)
            XCTAssertTrue(coordinator.hasActiveProvisionalSession(workspaceID: workspace.id, sessionID: allocation.sessionID))
            let savedRead = await store.canonicalWorkspaceSnapshot(workspace.id)
            let saved = try XCTUnwrap(savedRead)
            XCTAssertEqual(receipt.commitEvidence, .saved(revision: saved.revisions.savedRevision, digest: saved.document.contentDigest))
            let projected = try JSONDecoder().decode(WorkspaceModel.self, from: saved.document.documentBytes)
            XCTAssertEqual(projected.composeTabs, [foreground, tab])
            XCTAssertEqual(projected.activeComposeTabID, foreground.id, "Background admission may not select its carrier")
            let removal = await transaction.discard(claim) { creationCommand?.isCurrent == true }
            guard case .recovered = removal else { return XCTFail("Unexpected compensation: \(removal)") }
            let compensatedRead = await store.canonicalWorkspaceSnapshot(workspace.id)
            let compensated = try XCTUnwrap(compensatedRead)
            XCTAssertNil(compensated.revisions.dirtyRevision)
            let surviving = try JSONDecoder().decode(WorkspaceModel.self, from: compensated.document.documentBytes)
            XCTAssertEqual(surviving.composeTabs, [foreground])
            XCTAssertEqual(surviving.activeComposeTabID, foreground.id)
            XCTAssertFalse(coordinator.hasActiveProvisionalSession(workspaceID: workspace.id, sessionID: allocation.sessionID))
        }

        func testCanonicalChildAdmissionAndCompensationPreserveWorkingSelections() async throws {
            let foreground = ComposeTabState(name: "Parent", activeAgentSessionID: UUID())
            let sibling = ComposeTabState(name: "Sibling", activeAgentSessionID: UUID())
            let workspace = WorkspaceModel(
                name: "Child admission with changing selection", repoPaths: [],
                composeTabs: [foreground, sibling], activeComposeTabID: foreground.id
            )
            let store = try await seedIndependentWorkspace(workspace)
            let authority = DomainWorkspaceAuthorityClient(store: store, windowID: -910)
            let baseline = await store.canonicalWorkspaceSnapshot(workspace.id)
            let before = try XCTUnwrap(baseline)
            let savedBytes = try Data(contentsOf: before.document.fileURL)
            var working = workspace
            working.composeTabs[1].selection = .init(selectedPaths: ["first.swift"])
            let first = try await authority.replaceWorkingFailClosed(
                working, fileURL: before.document.fileURL, expectedWorkspaceRevision: before.revisions.workingRevision
            )
            XCTAssertEqual(first.disposition, .applied)
            let firstRevision = try XCTUnwrap(first.after?.workingRevision)

            let sessionID = UUID()
            let child = ComposeTabState(name: "Child", activeAgentSessionID: sessionID)
            let transaction = WorkspaceAgentCanonicalFreshAdmission(
                authority: authority, connectionID: UUID(), coordinator: WorkspaceAgentAdmissionCoordinator()
            )
            var writerReady = false
            var raced = false
            let result = try await transaction.publish(workspaceID: workspace.id, sessionID: sessionID, adapters: .init(
                makeTab: { _ in child }, prepareWriter: { _ in
                    XCTAssertFalse(writerReady, "Retry must retain its provisional writer")
                    writerReady = true
                    return true
                }, ownsWriter: { writerReady }, validateSource: {
                    if writerReady, !raced {
                        raced = true
                        working.composeTabs[1].selection = .init(selectedPaths: ["latest.swift"])
                        let peerWrite = try? await authority.replaceWorkingFailClosed(
                            working, fileURL: before.document.fileURL, expectedWorkspaceRevision: firstRevision
                        )
                        XCTAssertEqual(peerWrite?.disposition, .applied)
                    }
                    return true
                }, sourceIsCurrent: { true }
            ))
            guard case let .created(carrier, receipt, claim) = result else { return XCTFail("Expected a journaled child, got \(result)") }
            XCTAssertTrue(raced)
            XCTAssertEqual(carrier, child)
            let publishedValue = await store.canonicalWorkspaceSnapshot(workspace.id)
            let published = try XCTUnwrap(publishedValue)
            XCTAssertEqual(receipt.commitEvidence, .journaled(revision: published.revisions.workingRevision, digest: published.document.contentDigest))
            XCTAssertEqual(published.revisions.savedRevision, before.revisions.savedRevision)
            let withChild = try JSONDecoder().decode(WorkspaceModel.self, from: published.document.documentBytes)
            XCTAssertEqual(withChild.composeTabs, working.composeTabs + [child])
            XCTAssertEqual(withChild.activeComposeTabID, foreground.id)

            let outcome = await transaction.discard(claim) { writerReady }
            let afterValue = await store.canonicalWorkspaceSnapshot(workspace.id)
            let after = try XCTUnwrap(afterValue)
            XCTAssertEqual(outcome, .recovered(revision: after.revisions.workingRevision, digest: after.document.contentDigest))
            XCTAssertEqual(after.revisions.savedRevision, before.revisions.savedRevision)
            XCTAssertEqual(after.revisions.dirtyRevision, after.revisions.workingRevision)
            let recovered = try JSONDecoder().decode(WorkspaceModel.self, from: after.document.documentBytes)
            XCTAssertEqual(recovered.composeTabs, working.composeTabs)
            XCTAssertEqual(recovered.activeComposeTabID, foreground.id)
            XCTAssertEqual(try Data(contentsOf: before.document.fileURL), savedBytes)
        }

        func testCanonicalEmptyCarrierAdmissionRebasesConcurrentTabEdit() async throws {
            let foreground = ComposeTabState(name: "Source", activeAgentSessionID: UUID())
            let target = ComposeTabState(name: "Empty target", promptText: "Original draft")
            let workspace = WorkspaceModel(
                name: "Existing tab admission", repoPaths: [], composeTabs: [foreground, target], activeComposeTabID: foreground.id
            )
            let store = try await seedIndependentWorkspace(workspace)
            let authority = DomainWorkspaceAuthorityClient(store: store, windowID: -910)
            let baseline = await authority.canonicalWorkspaceSnapshot(workspace.id)
            let before = try XCTUnwrap(baseline)
            let savedBytes = try Data(contentsOf: before.document.fileURL)
            let sessionID = UUID()
            let transaction = WorkspaceAgentCanonicalFreshAdmission(
                authority: authority, connectionID: UUID(), bindingEmptyTabID: target.id,
                coordinator: WorkspaceAgentAdmissionCoordinator()
            )
            var preparedTab: ComposeTabState?
            var editedTab = target
            editedTab.name = "Renamed during admission"
            editedTab.isPinned = true
            editedTab.promptText = "Edited draft"
            editedTab.selection = .init(selectedPaths: ["new.swift"])
            var raced = false
            let result = try await transaction.publish(workspaceID: workspace.id, sessionID: sessionID, adapters: .init(
                makeTab: { _ in
                    XCTFail("Explicit admission must place the writer on the requested tab")
                    return nil
                }, prepareWriter: { candidate in
                    XCTAssertNil(preparedTab, "Retry must reuse the provisional writer")
                    XCTAssertEqual(candidate.id, target.id)
                    XCTAssertEqual(candidate.activeAgentSessionID, sessionID)
                    preparedTab = candidate
                    return true
                }, ownsWriter: { preparedTab != nil }, validateSource: {
                    if let preparedTab, !raced {
                        raced = true
                        editedTab.lastModified = preparedTab.lastModified.addingTimeInterval(1)
                        var edited = workspace
                        edited.composeTabs[1] = editedTab
                        edited.dateModified = editedTab.lastModified
                        let peerWrite = try? await authority.replaceWorkingFailClosed(
                            edited, fileURL: before.document.fileURL, expectedWorkspaceRevision: before.revisions.workingRevision
                        )
                        XCTAssertEqual(peerWrite?.disposition, .applied)
                    }
                    return true
                }, sourceIsCurrent: { true }
            ))
            guard case let .created(carrier, receipt, claim) = result else { return XCTFail("Expected the existing tab to bind, got \(result)") }
            XCTAssertTrue(raced)
            XCTAssertEqual(claim.identity.tabID, target.id)
            var expected = editedTab
            expected.activeAgentSessionID = sessionID
            XCTAssertEqual(carrier, expected)
            let publishedValue = await authority.canonicalWorkspaceSnapshot(workspace.id)
            let published = try XCTUnwrap(publishedValue)
            XCTAssertEqual(receipt.commitEvidence, .journaled(revision: published.revisions.workingRevision, digest: published.document.contentDigest))
            XCTAssertEqual(published.revisions.savedRevision, before.revisions.savedRevision)
            let persisted = try JSONDecoder().decode(WorkspaceModel.self, from: published.document.documentBytes)
            XCTAssertEqual(persisted.composeTabs, [foreground, expected])
            XCTAssertEqual(persisted.activeComposeTabID, foreground.id)
            XCTAssertEqual(try Data(contentsOf: before.document.fileURL), savedBytes)
        }

        func testCanonicalBackgroundAdmissionRetainsLegacyPromptAndSelectionAfterDiscard() async throws {
            let workspace = WorkspaceModel(name: "Before tabs", repoPaths: [])
            let selected = UUID()
            let store = try await seedIndependentWorkspace(workspace) { raw in
                raw.removeValue(forKey: "composeTabs")
                raw.removeValue(forKey: "activeComposeTabID")
                raw["currentPromptText"] = "original prompt"
                raw["selectedMetaPromptIDs"] = [selected.uuidString]
                raw["futureSetting"] = ["untouched": true]
            }
            let sessionID = UUID()
            let child = ComposeTabState(name: "Background", activeAgentSessionID: sessionID)
            let transaction = WorkspaceAgentCanonicalFreshAdmission(
                authority: .init(store: store, windowID: -910), connectionID: UUID(), coordinator: WorkspaceAgentAdmissionCoordinator()
            )
            let result = try await transaction.publish(workspaceID: workspace.id, sessionID: sessionID, adapters: .init(
                makeTab: { _ in child }, prepareWriter: { _ in true }, ownsWriter: { true }, validateSource: { true }, sourceIsCurrent: { true }
            ))
            guard case let .created(_, _, claim) = result else { return XCTFail("Expected a published carrier") }
            let during = await store.canonicalWorkspaceSnapshot(workspace.id)
            let published = try JSONDecoder().decode(WorkspaceModel.self, from: XCTUnwrap(during).document.documentBytes)
            XCTAssertEqual(published.composeTabs.map(\.name), ["T1", "Background"])
            let original = try XCTUnwrap(published.composeTabs.first)
            XCTAssertEqual(original.promptText, "original prompt")
            XCTAssertEqual(original.selectedMetaPromptIDs, [selected])
            XCTAssertEqual(published.activeComposeTabID, original.id)
            guard case .recovered = await transaction.discard(claim, ownsWriter: { true }) else { return XCTFail("Discard failed") }
            let after = await store.canonicalWorkspaceSnapshot(workspace.id)
            let bytes = try XCTUnwrap(after).document.documentBytes
            let restored = try JSONDecoder().decode(WorkspaceModel.self, from: bytes)
            XCTAssertEqual(restored.composeTabs, [original])
            XCTAssertEqual(restored.activeComposeTabID, original.id)
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(raw["futureSetting"] as? [String: Bool], ["untouched": true])
        }

        func testCanonicalEmptyCarrierDiscardRetainsUnknownFieldsAndOriginalDraft() async throws {
            var draft = ComposeTabState(name: "T1", promptText: "keep me")
            draft.isForegroundAgentDraft = true
            let other = ComposeTabState(name: "Other")
            let workspace = WorkspaceModel(name: "Opaque tabs", repoPaths: [], composeTabs: [draft, other], activeComposeTabID: other.id)
            let store = try await seedIndependentWorkspace(workspace) { raw in
                var tabs = try XCTUnwrap(raw["composeTabs"] as? [[String: Any]])
                tabs[0]["futureDraftField"] = ["data": 7]
                tabs[1]["futureSiblingField"] = "kept"
                raw["composeTabs"] = tabs
            }
            let transaction = WorkspaceAgentCanonicalFreshAdmission(
                authority: .init(store: store, windowID: -910), connectionID: UUID(), bindingEmptyTabID: draft.id,
                bindingEmptyTabName: "Provisional", coordinator: WorkspaceAgentAdmissionCoordinator()
            )
            let result = try await transaction.publish(workspaceID: workspace.id, sessionID: UUID(), adapters: .init(
                makeTab: { _ in nil }, prepareWriter: { _ in true }, ownsWriter: { true }, validateSource: { true }, sourceIsCurrent: { true }
            ))
            guard case let .created(bound, _, claim) = result else { return XCTFail("Expected a published binding") }
            XCTAssertEqual(bound.name, "Provisional")
            guard case .recovered = await transaction.discard(claim, ownsWriter: { true }) else { return XCTFail("Discard failed") }
            let after = await store.canonicalWorkspaceSnapshot(workspace.id)
            let bytes = try XCTUnwrap(after).document.documentBytes
            let restored = try JSONDecoder().decode(WorkspaceModel.self, from: bytes)
            let retained = try XCTUnwrap(restored.composeTabs.first)
            XCTAssertNil(retained.activeAgentSessionID)
            XCTAssertEqual(retained.id, draft.id)
            XCTAssertEqual(retained.name, draft.name)
            XCTAssertEqual(retained.promptText, draft.promptText)
            XCTAssertTrue(retained.isForegroundAgentDraft)
            XCTAssertEqual(restored.activeComposeTabID, other.id)
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let tabs = try XCTUnwrap(raw["composeTabs"] as? [[String: Any]])
            XCTAssertEqual(tabs.first?["futureDraftField"] as? [String: Int], ["data": 7])
            XCTAssertEqual(tabs.last?["futureSiblingField"] as? String, "kept")
        }

        func testCanonicalBindingRefusesAnEmptyTabRecreatedDuringAdmission() async throws {
            let source = ComposeTabState(name: "Source")
            let target = ComposeTabState(name: "Target")
            let workspace = WorkspaceModel(name: "Recreated tab", repoPaths: [], composeTabs: [source, target], activeComposeTabID: source.id)
            let store = try await seedIndependentWorkspace(workspace)
            let authority = DomainWorkspaceAuthorityClient(store: store, windowID: -910)
            let initial = await store.canonicalWorkspaceSnapshot(workspace.id)
            let baseline = try XCTUnwrap(initial)
            let sessionID = UUID()
            let transaction = WorkspaceAgentCanonicalFreshAdmission(
                authority: authority, connectionID: UUID(), bindingEmptyTabID: target.id, coordinator: WorkspaceAgentAdmissionCoordinator()
            )
            var prepared = false
            var replaced = false
            var recreated = target
            recreated.promptText = "new owner"
            let result = try await transaction.publish(workspaceID: workspace.id, sessionID: sessionID, adapters: .init(
                makeTab: { _ in nil }, prepareWriter: { _ in
                    prepared = true
                    return true
                }, ownsWriter: { prepared }, validateSource: {
                    if prepared, !replaced {
                        replaced = true
                        var peer = workspace
                        peer.composeTabs = [source]
                        let removed = try? await authority.replaceWorkingFailClosed(
                            peer, fileURL: baseline.document.fileURL, expectedWorkspaceRevision: baseline.revisions.workingRevision
                        )
                        guard let revision = removed?.after, removed?.disposition == .applied else {
                            XCTFail("Peer removal did not commit")
                            return false
                        }
                        peer.composeTabs.append(recreated)
                        let inserted = try? await authority.replaceWorkingFailClosed(
                            peer, fileURL: baseline.document.fileURL, expectedWorkspaceRevision: revision.workingRevision
                        )
                        XCTAssertEqual(inserted?.disposition, .applied)
                    }
                    return true
                }, sourceIsCurrent: { true }
            ))
            XCTAssertTrue(replaced)
            if case .created = result { XCTFail("A reused ID does not identify the original tab") }
            let after = await store.canonicalWorkspaceSnapshot(workspace.id)
            let current = try JSONDecoder().decode(WorkspaceModel.self, from: XCTUnwrap(after).document.documentBytes)
            XCTAssertEqual(current.composeTabs, [source, recreated])
        }

        func testCanonicalDiscardPreservesRestoredChildWithMatchingTabAndSessionIDs() async throws {
            let source = ComposeTabState(name: "Parent")
            let workspace = WorkspaceModel(name: "Restored child", repoPaths: [], composeTabs: [source], activeComposeTabID: source.id)
            let store = try await seedIndependentWorkspace(workspace)
            let authority = DomainWorkspaceAuthorityClient(store: store, windowID: -910)
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let sessionID = UUID()
            let child = ComposeTabState(name: "Child", activeAgentSessionID: sessionID)
            let transaction = WorkspaceAgentCanonicalFreshAdmission(authority: authority, connectionID: UUID(), coordinator: coordinator)
            let result = try await transaction.publish(workspaceID: workspace.id, sessionID: sessionID, adapters: .init(
                makeTab: { _ in child }, prepareWriter: { _ in true }, ownsWriter: { true }, validateSource: { true }, sourceIsCurrent: { true }
            ))
            guard case let .created(_, _, claim) = result else { return XCTFail("Expected a provisional child") }
            let initial = await store.canonicalWorkspaceSnapshot(workspace.id)
            let published = try XCTUnwrap(initial)
            var peer = workspace
            peer.stashedTabs = [StashedTab(tab: child)]
            let stashed = try await authority.replaceWorkingFailClosed(
                peer, fileURL: published.document.fileURL, expectedWorkspaceRevision: published.revisions.workingRevision
            )
            XCTAssertEqual(stashed.disposition, .applied)
            var restored = peer.stashedTabs.removeFirst().tab
            restored.promptText = "written after restore"
            peer.composeTabs.append(restored)
            peer.activeComposeTabID = restored.id
            let replacement = try await authority.replaceWorkingFailClosed(
                peer, fileURL: published.document.fileURL, expectedWorkspaceRevision: XCTUnwrap(stashed.after).workingRevision
            )
            XCTAssertEqual(replacement.disposition, .applied)
            let before = await store.canonicalWorkspaceSnapshot(workspace.id)
            let outcome = await transaction.discard(claim, ownsWriter: { true })
            XCTAssertEqual(outcome, .ownershipChanged)
            let after = await store.canonicalWorkspaceSnapshot(workspace.id)
            let current = try XCTUnwrap(after)
            XCTAssertEqual(current.revisions.workingRevision, try XCTUnwrap(before).revisions.workingRevision)
            XCTAssertEqual(current.document.contentDigest, before?.document.contentDigest)
            let final = try JSONDecoder().decode(WorkspaceModel.self, from: current.document.documentBytes)
            XCTAssertEqual(final.composeTabs, [source, restored])
            XCTAssertEqual(final.activeComposeTabID, restored.id)
            XCTAssertFalse(coordinator.hasActiveProvisionalSession(workspaceID: workspace.id, sessionID: sessionID))
        }

        func testCanonicalCancellationAtCarrierValidationCompensatesBeforeReturning() async throws {
            let foreground = ComposeTabState(name: "Source", promptText: "preserve")
            let workspace = WorkspaceModel(name: "Cancel child", repoPaths: [], composeTabs: [foreground], activeComposeTabID: foreground.id)
            let store = try await seedIndependentWorkspace(workspace)
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let transaction = WorkspaceAgentCanonicalFreshAdmission(
                authority: .init(store: store, windowID: -910), connectionID: UUID(), coordinator: coordinator
            )
            let sessionID = UUID()
            let child = ComposeTabState(name: "Background", activeAgentSessionID: sessionID)
            let task = Task { @MainActor in
                _ = try await transaction.publish(workspaceID: workspace.id, sessionID: sessionID, adapters: .init(
                    makeTab: { _ in child }, prepareWriter: { _ in true }, ownsWriter: { true }, validateSource: { true }, sourceIsCurrent: { true },
                    provesSourceInSnapshot: { snapshot in
                        if snapshot.document.metadata.contexts.contains(where: { $0.activeAgentSessionID == sessionID }) {
                            withUnsafeCurrentTask { $0?.cancel() }
                        }
                        return true
                    }
                ))
            }
            do {
                try await task.value
                XCTFail("Cancellation during final validation cannot accept a provisional session")
            } catch is CancellationError {}
            let after = await store.canonicalWorkspaceSnapshot(workspace.id)
            let restored = try JSONDecoder().decode(WorkspaceModel.self, from: XCTUnwrap(after).document.documentBytes)
            XCTAssertEqual(restored.composeTabs, [foreground])
            XCTAssertFalse(coordinator.hasActiveProvisionalSession(workspaceID: workspace.id, sessionID: sessionID))
        }

        private func seedIndependentWorkspace(
            _ workspace: WorkspaceModel,
            edit: ((inout [String: Any]) throws -> Void)? = nil
        ) async throws -> DomainWorkspaceStore {
            let url = try writeWorkspace(workspace)
            if let edit {
                var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                try edit(&object)
                try JSONSerialization.data(withJSONObject: object).write(to: url, options: .atomic)
            }
            try writeIndex([workspace])
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app, profileIdentifier: "independent-admission-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("independent-state", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("independent-events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("independent-tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            runtimes.append(runtime)
            try await runtime.start()
            return runtime.workspaceStore
        }

        func testAdmissionTimingUsesRealFreshAndExistingTabSaveScopes() async throws {
            for kind in [WorkspaceAgentAdmissionTiming.Kind.freshTab, .existingTab] {
                let coordinator = WorkspaceAgentAdmissionCoordinator()
                let fixture = try await establishCleanActiveWorkspaceBaseline(coordinator: coordinator)
                let manager = fixture.manager
                let workspaceID = fixture.workspaceA.id
                var now = Duration.zero
                var reports: [WorkspaceAgentAdmissionTiming.Report] = []
                var advancedSave = false
                var snapshotReads = 0
                manager.agentAdmissionTimingFactoryForTesting = {
                    WorkspaceAgentAdmissionTiming(now: { now }, emit: { report in
                        XCTAssertEqual(
                            coordinator.activeCount(for: workspaceID),
                            0,
                            "The actual production path must emit after releasing its lease"
                        )
                        reports.append(report)
                    })
                }
                manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { id in
                    snapshotReads += 1
                    now += .seconds(2)
                    return await fixture.client.canonicalWorkspaceSnapshot(id)
                }
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { @MainActor _, _, _ in
                    guard !advancedSave,
                          coordinator.activeCount(for: workspaceID) > 0
                    else { return }
                    advancedSave = true
                    now += .seconds(44)
                }
                var viewModel: AgentModeViewModel?
                do {
                    if kind == .freshTab {
                        let result = try await fixture.prompt.createDurableBackgroundAgentSessionTab(
                            name: "Timing fixture", sessionID: UUID(), expectedWorkspaceID: workspaceID,
                            lifecycleAuthority: AgentSessionLifecycleAuthority()
                        )
                        if case let .created(_, _, claim) = result {
                            claim.markAccepted()
                        } else {
                            XCTFail("Fresh admission must commit: \(result)")
                        }
                    } else {
                        let model = makeAgentModeViewModel(for: fixture)
                        viewModel = model
                        let target = try await model.mcpResolveOrCreateSessionTarget(
                            tabID: fixture.leftTab.id, sessionID: nil, createIfNeeded: true,
                            sessionName: "Timing fixture", expectedWorkspaceID: workspaceID
                        )
                        model.mcpAcceptSessionTarget(target)
                    }
                    XCTAssertTrue(advancedSave)
                    let report = try XCTUnwrap(reports.first)
                    XCTAssertEqual(reports.count, 1)
                    XCTAssertEqual(report.context.kind, kind)
                    XCTAssertEqual(report.outcome, .committed)
                    XCTAssertEqual(report.slowestPhase, .save)
                    XCTAssertEqual(
                        report.milliseconds[WorkspaceAgentAdmissionTiming.Phase.save.rawValue],
                        44000,
                        "Deleting the caller's save begin/end must break attribution"
                    )
                    XCTAssertEqual(report.saveAttempts, 1)
                    XCTAssertEqual(
                        report.counts[WorkspaceAgentAdmissionTiming.Phase.refresh.rawValue],
                        snapshotReads,
                        "A no-op write-baseline check must not count as another refresh"
                    )
                    XCTAssertEqual(report.totalMilliseconds, 44000 + Double(snapshotReads) * 2000)
                } catch {
                    await finishAdmissionTimingFixture(fixture, viewModel: viewModel, coordinator: coordinator)
                    throw error
                }
                await finishAdmissionTimingFixture(fixture, viewModel: viewModel, coordinator: coordinator)
            }
        }

        private func finishAdmissionTimingFixture(
            _ fixture: Fixture,
            viewModel: AgentModeViewModel?,
            coordinator: WorkspaceAgentAdmissionCoordinator
        ) async {
            fixture.manager.agentAdmissionTimingFactoryForTesting = nil
            fixture.manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil)
            fixture.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
            // Keep the cancelled producer handles so none can outlive this test's storage override.
            let session = viewModel?.session(for: fixture.leftTab.id, createIfNeeded: false)
            let loadTask = session?.persistedLoadTask
            let saveTask = session?.saveDebounceTask
            loadTask?.cancel()
            saveTask?.cancel()
            await viewModel?.test_retireAndCancelFixture()
            _ = await loadTask?.value
            _ = await saveTask?.value
            fixture.manager.prepareForWindowClose()
            await fixture.manager.awaitOwnSavesForWindowClose()
            await fixture.manager.debugDrainScheduledSaves()
            await fixture.manager.debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: fixture.workspaceA.id)
            // Each variant has its own authority; stop it before writing the next variant's index.
            _ = await fixture.runtime.shutdown()
            runtimes.removeAll { $0 === fixture.runtime }
            managers.removeAll { $0 === fixture.manager }
            let settled = coordinator.snapshot()
            XCTAssertEqual(settled.activeAdmissionCount, 0)
            XCTAssertEqual(settled.waiterCount, 0)
            XCTAssertEqual(settled.provisionalSessionCount, 0)
            XCTAssertEqual(settled.retainedRecoveryCount, 0)
        }

        func testToolAdmissionPolicySnapshotPreservesTaskRoleMapping() {
            let cases: [(AgentModelCatalog.TaskLabelKind?, MCPClientTaskRole)] = [
                (nil, .direct), (.explore, .explore), (.engineer, .engineer),
                (.pair, .engineer), (.design, .engineer)
            ]
            for (taskLabelKind, expectedRole) in cases {
                let snapshot = MCPToolAdmissionPolicy.clientPolicySnapshot(
                    restricted: ["git"],
                    additional: ["ask_user"],
                    taskLabelKind: taskLabelKind,
                    allowsAgentExternalControlTools: false
                )
                XCTAssertEqual(snapshot, MCPDomainClientPolicySnapshot(
                    restrictedToolNames: ["git"],
                    additionalToolNames: ["ask_user"],
                    role: expectedRole,
                    allowsAgentExternalControlTools: false,
                    hasExactAgentSessionLinkGrant: false
                ))
            }
        }

        func testToolAdmissionPolicySnapshotDoesNotPromoteAdditionalGrantToExactLinkAuthority() {
            let ordinaryGrant = MCPToolAdmissionPolicy.clientPolicySnapshot(
                restricted: ["agent_session_link"],
                additional: ["agent_session_link"],
                taskLabelKind: .explore,
                allowsAgentExternalControlTools: true
            )
            XCTAssertFalse(ordinaryGrant.hasExactAgentSessionLinkGrant)
            let exactGrant = MCPToolAdmissionPolicy.clientPolicySnapshot(
                restricted: ordinaryGrant.restrictedToolNames,
                additional: ordinaryGrant.additionalToolNames,
                taskLabelKind: .explore,
                allowsAgentExternalControlTools: true,
                hasExactAgentSessionLinkGrant: true
            )
            XCTAssertTrue(exactGrant.hasExactAgentSessionLinkGrant)
            XCTAssertEqual(exactGrant.role, ordinaryGrant.role)
            XCTAssertEqual(exactGrant.restrictedToolNames, ordinaryGrant.restrictedToolNames)
            XCTAssertEqual(exactGrant.additionalToolNames, ordinaryGrant.additionalToolNames)
            XCTAssertEqual(exactGrant.allowsAgentExternalControlTools, ordinaryGrant.allowsAgentExternalControlTools)
        }

        private actor RecoveryCoalescingGate {
            private var firstCallerSuspended = false
            private var firstCallerReleased = false
            private var coalescedCallerObserved = false
            private var firstCallerSuspensionWaiters: [CheckedContinuation<Void, Never>] = []
            private var firstCallerReleaseWaiters: [CheckedContinuation<Void, Never>] = []
            private var coalescedCallerWaiters: [CheckedContinuation<Void, Never>] = []

            func suspendFirstCaller() async {
                firstCallerSuspended = true
                firstCallerSuspensionWaiters.forEach { $0.resume() }
                firstCallerSuspensionWaiters.removeAll()
                guard !firstCallerReleased else { return }
                await withCheckedContinuation { continuation in
                    firstCallerReleaseWaiters.append(continuation)
                }
            }

            func waitUntilFirstCallerIsSuspended() async {
                guard !firstCallerSuspended else { return }
                await withCheckedContinuation { continuation in
                    firstCallerSuspensionWaiters.append(continuation)
                }
            }

            func observeCoalescedCaller() {
                coalescedCallerObserved = true
                coalescedCallerWaiters.forEach { $0.resume() }
                coalescedCallerWaiters.removeAll()
            }

            func waitUntilCoalescedCallerIsObserved() async {
                guard !coalescedCallerObserved else { return }
                await withCheckedContinuation { continuation in
                    coalescedCallerWaiters.append(continuation)
                }
            }

            func releaseFirstCaller() {
                firstCallerReleased = true
                firstCallerReleaseWaiters.forEach { $0.resume() }
                firstCallerReleaseWaiters.removeAll()
            }
        }

        private actor RecoveryInterleavingGate {
            private var started = false
            private var released = false
            private var startWaiters: [CheckedContinuation<Void, Never>] = []
            private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

            func markStarted() {
                started = true
                let waiters = startWaiters
                startWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }

            func markStartedAndWaitForRelease() async {
                markStarted()
                guard !released else { return }
                await withCheckedContinuation { releaseWaiters.append($0) }
            }

            func waitUntilStarted() async {
                guard !started else { return }
                await withCheckedContinuation { startWaiters.append($0) }
            }

            func release() {
                released = true
                let waiters = releaseWaiters
                releaseWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }

        private actor CancellationIgnoringReleaseFence {
            private var entered = false
            private var released = false
            private var entryWaiters: [CheckedContinuation<Void, Never>] = []
            private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

            func enterAndWaitIgnoringCancellationUntilRelease() async {
                entered = true
                entryWaiters.forEach { $0.resume() }
                entryWaiters.removeAll()
                guard !released else { return }
                await withCheckedContinuation { releaseWaiters.append($0) }
            }

            func waitUntilEntered() async {
                guard !entered else { return }
                await withCheckedContinuation { entryWaiters.append($0) }
            }

            func release() {
                released = true
                releaseWaiters.forEach { $0.resume() }
                releaseWaiters.removeAll()
            }
        }

        /// Holds the first save that reaches the authority's saved-persistence boundary (its working
        /// commit already applied). Cancelling that save's task releases it, as a cancelled
        /// persistence wait would, and is recorded so tests can tell an interrupted save apart.
        private actor FirstAuthoritySaveGate {
            private var gatedOnce = false
            private var entered = false
            private var released = false
            private var cancelled = false
            private var entryWaiters: [CheckedContinuation<Void, Never>] = []
            private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

            func enterFirst() async {
                guard !gatedOnce else { return }
                gatedOnce = true
                entered = true
                entryWaiters.forEach { $0.resume() }
                entryWaiters.removeAll()
                guard !released else { return }
                await withCheckedContinuation { releaseWaiters.append($0) }
            }

            func waitUntilEntered() async {
                guard !entered else { return }
                await withCheckedContinuation { entryWaiters.append($0) }
            }

            func release() {
                released = true
                releaseWaiters.forEach { $0.resume() }
                releaseWaiters.removeAll()
            }

            func releaseForCancellation() {
                cancelled = true
                release()
            }

            var observedCancellation: Bool {
                cancelled
            }
        }

        @MainActor
        private final class Observation {
            var count = 0
            var finished = false
        }

        private var originalMCPAutoStart = false
        private var originalStoragePath: String?
        private var storageRoot: URL!
        private var managers: [WorkspaceManagerViewModel] = []
        private var runtimes: [MCPDomainRuntime] = []

        override func setUp() async throws {
            try await super.setUp()
            originalMCPAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            originalStoragePath = UserDefaults.standard.string(forKey: "GlobalCustomStorageURL")
            storageRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("AgentAdmissionRecoveryTests-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent(MCPFilesystemIdentity.current.applicationStateDirectoryName, isDirectory: true)
            try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
            UserDefaults.standard.set(storageRoot.path, forKey: "GlobalCustomStorageURL")
            await WorkspaceDiskWriterComposition.processWriter.removeAllForTesting()
        }

        override func tearDown() async throws {
            managers.forEach { $0.prepareForWindowClose() }
            managers.removeAll()
            for runtime in runtimes {
                _ = await runtime.shutdown()
            }
            runtimes.removeAll()
            await WorkspaceDiskWriterComposition.processWriter.removeAllForTesting()
            try? FileManager.default.removeItem(at: storageRoot)
            if let originalStoragePath {
                UserDefaults.standard.set(originalStoragePath, forKey: "GlobalCustomStorageURL")
            } else {
                UserDefaults.standard.removeObject(forKey: "GlobalCustomStorageURL")
            }
            GlobalSettingsStore.shared.setMCPAutoStart(originalMCPAutoStart, commit: false)
            try await super.tearDown()
        }

        func testCanonicalDirtyAdmissionErrorIncludesEvidenceAndDoesNotMaskLaterFailure() async throws {
            let fixture = try await makeFixture()
            await fixture.manager.debugDrainScheduledSaves()
            var edited = fixture.workspaceA
            edited.currentPromptText = "diagnostic-private-prompt"
            let before = await fixture.client.canonicalWorkspaceSnapshot(edited.id)
            let update = try await fixture.client.replaceWorking(
                edited, fileURL: fixture.workspaceAURL, expectedWorkspaceRevision: before?.revisions.workingRevision
            )
            XCTAssertEqual(update.disposition, .applied)
            var invoked = false
            do {
                _ = try await fixture.manager.withAgentSessionAdmission(
                    workspaceID: edited.id, admissionID: UUID(), refreshCanonicalState: true, kind: .freshTab
                ) { invoked = true }
                XCTFail("Dirty canonical state must reject admission")
            } catch {
                let error = error as NSError
                XCTAssertEqual(error.domain, "RepoPrompt.AgentAdmission")
                XCTAssertEqual(error.code, 2)
                XCTAssertTrue(error.localizedDescription.contains("unsaved changes"))
                let json = try XCTUnwrap(error.localizedDescription.components(separatedBy: " Canonical diagnostic: ").last)
                let evidence = try JSONDecoder().decode(DomainWorkspaceTransitionDiagnostic.self, from: Data(json.utf8))
                XCTAssertEqual(evidence.revisions, update.after)
                XCTAssertEqual(evidence.admissionState, .dirtyWithoutLiveSave)
                XCTAssertEqual(evidence.dirtyOrigin?.operationID, update.operationID)
                for secret in [edited.name, fixture.workspaceAURL.path, "diagnostic-private-prompt"] {
                    XCTAssertFalse(error.localizedDescription.contains(secret))
                }
            }
            XCTAssertFalse(invoked)
            let save = try await fixture.client.save(
                edited, fileURL: fixture.workspaceAURL, expectedWorkspaceRevision: update.after?.workingRevision,
                expectedContentDigest: update.resultingDigest
            )
            XCTAssertNil(save.after?.dirtyRevision)
            do {
                _ = try await fixture.manager.withAgentSessionAdmission(
                    workspaceID: edited.id, admissionID: UUID(), refreshCanonicalState: true, kind: .freshTab
                ) { throw NSError(domain: "LaterRoutingBoundary", code: 91) }
                XCTFail("Expected the distinct later failure")
            } catch {
                XCTAssertEqual((error as NSError).domain, "LaterRoutingBoundary")
                XCTAssertEqual((error as NSError).code, 91)
            }
            let trace = await fixture.client.store.transitionDiagnostics(edited.id)
            XCTAssertEqual(trace.last?.transition, .admissionPassed)
        }

        func testInterruptedCaptureConvergesOnFirstAdmissionAttempt() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let workspaceID = fixture.workspaceA.id
            let lastSavedBefore = fixture.manager.debugLastSavedVersionForWorkspace(workspaceID)

            try prepareCaptureOnlyUIChange(
                manager: fixture.manager, prompt: fixture.prompt, workspaceID: workspaceID
            )
            await fixture.manager.debugCaptureActiveWorkspaceWithoutSave(workspaceID)
            let wedged = try await assertOwnedInterruptedWedge(fixture, workspaceID: workspaceID)

            // #1089: the very first admission attempt must converge, with no edit or relaunch.
            try await assertAdmissionPasses(fixture, workspaceID: workspaceID)

            try await assertConvergedToWedgedRevision(fixture, workspaceID: workspaceID, wedged: wedged)
            XCTAssertEqual(fixture.manager.debugLastSavedVersionForWorkspace(workspaceID), lastSavedBefore)
            let trace = await fixture.client.store.transitionDiagnostics(workspaceID)
            let convergedSave = try XCTUnwrap(trace.last { $0.operation == .saveWorkspace })
            XCTAssertEqual(convergedSave.transition, .saveCompleted)
            XCTAssertEqual(convergedSave.lastSave?.attemptedRevision, wedged.revisions.workingRevision)
            XCTAssertEqual(trace.last?.transition, .admissionPassed)
            XCTAssertEqual(trace.last?.admissionState, .clean)
        }

        func testCancelledScheduledSaveConvergesOnNextPollSave() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let workspaceID = fixture.workspaceA.id
            let stateVersion = fixture.manager.debugStateVersionForWorkspace(workspaceID)

            try prepareCaptureOnlyUIChange(
                manager: fixture.manager, prompt: fixture.prompt, workspaceID: workspaceID
            )
            fixture.manager.pollAndSaveState(source: .pollAndSaveState)
            let cancelled = await fixture.manager.debugCancelScheduledSaves(workspaceID: workspaceID)
            XCTAssertEqual(cancelled, 1, "The capture must have scheduled exactly one save to cancel.")
            await fixture.manager.debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: workspaceID)
            let wedged = try await assertOwnedInterruptedWedge(fixture, workspaceID: workspaceID)

            let outcome = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: workspaceID,
                source: .pollTimer,
                allowRetainedAgentAdmissionRecoveryRetry: false
            )

            XCTAssertEqual(outcome, .persisted(workspaceID: workspaceID, stateVersion: stateVersion))
            try await assertConvergedToWedgedRevision(fixture, workspaceID: workspaceID, wedged: wedged)
            try await assertAdmissionPasses(fixture, workspaceID: workspaceID)
        }

        /// Reproduces the observed #1089 tuple: the save reached the authority, was cancelled there
        /// (`saveCancelled`, `pendingSaveCount=0`, working > saved), and nothing replaced it.
        func testAuthorityCancelledSaveReproducesObservedTraceAndFirstAdmissionConverges() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let workspaceID = fixture.workspaceA.id
            let store = fixture.client.store
            let gate = RecoveryInterleavingGate()
            await store.testSetBeforeSavedPersistence { _ in
                await gate.markStartedAndWaitForRelease()
            }

            try prepareCaptureOnlyUIChange(
                manager: fixture.manager, prompt: fixture.prompt, workspaceID: workspaceID
            )
            fixture.manager.pollAndSaveState(source: .pollAndSaveState)
            await gate.waitUntilStarted()
            let cancelled = await fixture.manager.debugCancelScheduledSaves(workspaceID: workspaceID, join: false)
            XCTAssertEqual(cancelled, 1)
            await gate.release()
            await fixture.manager.debugDrainScheduledSaves()
            await store.testSetBeforeSavedPersistence(nil)

            let trace = await store.transitionDiagnostics(workspaceID)
            let cancelledSave = try XCTUnwrap(trace.last { $0.operation == .saveWorkspace })
            XCTAssertEqual(cancelledSave.transition, .saveCancelled)
            XCTAssertEqual(cancelledSave.pendingSaveCount, 0)
            XCTAssertEqual(cancelledSave.error, .cancelled)
            let wedged = try await assertOwnedInterruptedWedge(fixture, workspaceID: workspaceID)
            XCTAssertGreaterThan(wedged.revisions.workingRevision, wedged.revisions.savedRevision)
            XCTAssertEqual(cancelledSave.lastSave?.attemptedRevision, wedged.revisions.workingRevision)

            try await assertAdmissionPasses(fixture, workspaceID: workspaceID)

            try await assertConvergedToWedgedRevision(fixture, workspaceID: workspaceID, wedged: wedged)
        }

        func testOwnedConvergenceConflictReportsOwningCategoryAndNeverClobbers() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let workspaceID = fixture.workspaceA.id
            try prepareCaptureOnlyUIChange(
                manager: fixture.manager, prompt: fixture.prompt, workspaceID: workspaceID
            )
            await fixture.manager.debugCaptureActiveWorkspaceWithoutSave(workspaceID)
            let wedged = try await assertOwnedInterruptedWedge(fixture, workspaceID: workspaceID)
            let foreignClient = DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: -886)
            var foreign = try await canonicalModel(fixture)
            foreign.currentPromptText = "foreign-private-racing-edit"
            var foreignUpdate: DomainCommandOutcome?
            // A peer commits between the ownership proof and the pinned convergence save.
            fixture.manager.ownedWorkingConvergenceWillSaveHandlerForTesting = { _ in
                foreignUpdate = try? await foreignClient.replaceWorking(
                    foreign,
                    fileURL: fixture.workspaceAURL,
                    expectedWorkspaceRevision: wedged.revisions.workingRevision
                )
            }
            defer { fixture.manager.ownedWorkingConvergenceWillSaveHandlerForTesting = nil }

            let rejection = try await assertAdmissionRejectsDirtyCanonical(fixture, workspaceID: workspaceID)

            let raced = try XCTUnwrap(foreignUpdate)
            XCTAssertEqual(raced.disposition, .applied)
            XCTAssertEqual(
                rejection.error.userInfo[WorkspaceManagerViewModel.agentAdmissionCanonicalOwnershipKey] as? String,
                "owned_convergence_failed"
            )
            XCTAssertEqual(
                rejection.error.userInfo[WorkspaceManagerViewModel.agentAdmissionConvergenceFailureCategoryKey] as? String,
                WorkspacePersistenceFailureCategory.authorityRevisionConflict.rawValue
            )
            XCTAssertTrue(rejection.error.localizedDescription.contains("interrupted save could not be completed"))
            XCTAssertTrue(rejection.error.localizedDescription.contains("category=authority_revision_conflict"))
            XCTAssertEqual(rejection.evidence.revisions, raced.after)
            assertNoPrivateDetails(rejection.error, fixture: fixture, extra: ["foreign-private-racing-edit"])
            let afterSnapshot = await fixture.client.canonicalWorkspaceSnapshot(workspaceID)
            let after = try XCTUnwrap(afterSnapshot)
            XCTAssertEqual(after.revisions, raced.after, "The pinned save must not persist over the peer's revision.")
            XCTAssertEqual(after.document.contentDigest, raced.resultingDigest)

            // The peer now owns the dirty revision: later attempts report foreign ownership instead.
            fixture.manager.ownedWorkingConvergenceWillSaveHandlerForTesting = nil
            let second = try await assertAdmissionRejectsDirtyCanonical(fixture, workspaceID: workspaceID)
            XCTAssertEqual(
                second.error.userInfo[WorkspaceManagerViewModel.agentAdmissionCanonicalOwnershipKey] as? String,
                "not_owned_by_window"
            )
            let finalSnapshot = await fixture.client.canonicalWorkspaceSnapshot(workspaceID)
            XCTAssertEqual(finalSnapshot?.revisions, raced.after)
        }

        func testCancelledConvergenceReportsCancelledCategoryAndLaterAdmissionConverges() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let workspaceID = fixture.workspaceA.id
            try prepareCaptureOnlyUIChange(
                manager: fixture.manager, prompt: fixture.prompt, workspaceID: workspaceID
            )
            await fixture.manager.debugCaptureActiveWorkspaceWithoutSave(workspaceID)
            let wedged = try await assertOwnedInterruptedWedge(fixture, workspaceID: workspaceID)
            let store = fixture.client.store
            let gate = RecoveryInterleavingGate()
            await store.testSetBeforeSavedPersistence { _ in
                await gate.markStartedAndWaitForRelease()
            }
            let poll = Task { @MainActor in
                await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                    workspaceID: workspaceID,
                    source: .pollTimer,
                    allowRetainedAgentAdmissionRecoveryRetry: false
                )
            }
            // Never hang: a poll that finishes without reaching the authority also opens the wait.
            let watcher = Task {
                _ = await poll.value
                await gate.markStarted()
            }
            await gate.waitUntilStarted()
            poll.cancel()
            await gate.release()
            let outcome = await poll.value
            await watcher.value
            await store.testSetBeforeSavedPersistence(nil)

            XCTAssertEqual(outcome.normalizedFailureCategory, .cancelled)
            let trace = await store.transitionDiagnostics(workspaceID)
            XCTAssertEqual(trace.last { $0.operation == .saveWorkspace }?.transition, .saveCancelled)
            let stillWedged = try await assertOwnedInterruptedWedge(fixture, workspaceID: workspaceID)
            XCTAssertEqual(stillWedged.revisions, wedged.revisions)

            try await assertAdmissionPasses(fixture, workspaceID: workspaceID)
            try await assertConvergedToWedgedRevision(fixture, workspaceID: workspaceID, wedged: wedged)
        }

        func testForeignCanonicalWorkingStateStaysFailClosedWithDistinctMessage() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let workspaceID = fixture.workspaceA.id
            let beforeSnapshot = await fixture.client.canonicalWorkspaceSnapshot(workspaceID)
            let before = try XCTUnwrap(beforeSnapshot)
            var foreign = try XCTUnwrap(fixture.manager.workspace(withID: workspaceID))
            foreign.currentPromptText = "foreign-unsaved-working-edit"
            let update = try await fixture.client.replaceWorking(
                foreign,
                fileURL: fixture.workspaceAURL,
                expectedWorkspaceRevision: before.revisions.workingRevision
            )
            XCTAssertEqual(update.disposition, .applied)
            XCTAssertFalse(
                fixture.manager.debugHasUnsavedWorkingPublication(workspaceID),
                "Foreign working state is not this presentation's publication."
            )

            let outcome = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: workspaceID,
                source: .pollTimer,
                allowRetainedAgentAdmissionRecoveryRetry: false
            )

            XCTAssertEqual(outcome, .notRequired(workspaceID: workspaceID))
            let rejection = try await assertAdmissionRejectsDirtyCanonical(fixture, workspaceID: workspaceID)
            assertNotOwnedRejection(rejection, fixture: fixture, extra: ["foreign-unsaved-working-edit"])
            XCTAssertEqual(rejection.evidence.revisions, update.after)
            let afterSnapshot = await fixture.client.canonicalWorkspaceSnapshot(workspaceID)
            let after = try XCTUnwrap(afterSnapshot)
            XCTAssertEqual(after.revisions, update.after, "Neither poll nor admission may save foreign working state.")
            XCTAssertEqual(after.document.contentDigest, update.resultingDigest)
        }

        /// An agent host adds each file it reads to its tab selection as a working commit that no
        /// window owns. A later top-level start must save that commit instead of refusing it.
        func testAdmissionSavesWorkingStateWrittenOnlyByAgentTools() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let workspaceID = fixture.workspaceA.id
            try await commitAgentToolSelection(fixture, path: "/tmp/agent-read-1")
            let written = try await commitAgentToolSelection(fixture, path: "/tmp/agent-read-2")
            XCTAssertFalse(
                fixture.manager.debugHasUnsavedWorkingPublication(workspaceID),
                "The tool write is not this window's publication."
            )

            try await assertAdmissionPasses(fixture, workspaceID: workspaceID)

            try await assertAgentToolRevisionSaved(fixture, written: written, path: "/tmp/agent-read-2")
        }

        func testAgentToolAdmissionRefreshesAfterAnotherWindowWinsTheSave() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let id = fixture.workspaceA.id
            let written = try await commitAgentToolSelection(fixture, path: "/tmp/peer-saved-tool-read")
            let observed = await fixture.client.agentAdmissionSnapshot(id)
            XCTAssertNotNil(observed.snapshot?.revisions.dirtyRevision)
            let peer = DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: -885)
            let saved = await peer.saveAgentToolWorkingRevision(workspaceID: id)
            XCTAssertEqual(saved?.outcome.disposition, .applied)
            XCTAssertEqual(saved?.revision, written.revisions.workingRevision)

            // Admission already saw the dirty snapshot, but its first ownership
            // check now has nothing to save. That check must return fresh evidence.
            let result = await fixture.manager.saveAgentToolWorkingStateForAdmission(workspaceID: id, client: fixture.client)
            XCTAssertNil(result.ownership)
            XCTAssertEqual(result.refreshed?.diagnostic.admissionState, .clean)
            XCTAssertEqual(result.refreshed?.snapshot?.revisions.savedRevision, written.revisions.workingRevision)
        }

        func testExternalChangeStopsToolSaveAfterOneAttemptAndBlocksLifecycleSuccess() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let id = fixture.workspaceA.id
            let written = try await commitAgentToolSelection(fixture, path: "/tmp/pending-tool-read")
            var external = fixture.workspaceA
            external.currentPromptText = "independent document edit"
            let bytes = try JSONEncoder().encode(external)
            try bytes.write(to: fixture.workspaceAURL, options: .atomic)
            let before = await fixture.client.store.transitionDiagnostics(id)
            let rejection = try await assertAdmissionRejectsDirtyCanonical(fixture, workspaceID: id)
            XCTAssertEqual(
                rejection.error.userInfo[WorkspaceManagerViewModel.agentAdmissionCanonicalOwnershipKey] as? String,
                "agent_tool_save_failed"
            )
            XCTAssertEqual(
                rejection.error.userInfo[WorkspaceManagerViewModel.agentAdmissionConvergenceFailureCategoryKey] as? String,
                WorkspacePersistenceFailureCategory.authorityExternalConflict.rawValue
            )
            let after = await fixture.client.store.transitionDiagnostics(id)
            XCTAssertEqual(
                after.count(where: { $0.transition == .saveStarted }),
                before.count(where: { $0.transition == .saveStarted }) + 1
            )
            let outcome = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: id, source: .pollTimer, allowRetainedAgentAdmissionRecoveryRetry: false
            )
            guard case let .rejected(failure) = outcome else { return XCTFail("A failed tool save cannot authorize closing") }
            XCTAssertEqual(failure.category, .authorityExternalConflict)
            let current = await fixture.client.canonicalWorkspaceSnapshot(id)
            XCTAssertEqual(current?.revisions, written.revisions)
            XCTAssertEqual(try Data(contentsOf: fixture.workspaceAURL), bytes)
        }

        func testPollSavesWorkingStateWrittenOnlyByAgentTools() async throws {
            for windowCount in [1, 2] {
                let fixture = try await establishCleanActiveWorkspaceBaseline()
                fixture.manager.pollTimerWindowCountOverrideForTesting = windowCount
                let written = try await commitAgentToolSelection(fixture, path: "/tmp/agent-read")

                await fixture.manager.debugPerformPollTimerSave()

                try await assertAgentToolRevisionSaved(fixture, written: written, path: "/tmp/agent-read")
            }
        }

        /// A child start's provisional tab can sit in the same unsaved state as tool writes. If that
        /// start fails, its rollback must win whether the poll saved the tab before or after it.
        func testFailedChildStartRollbackSurvivesAgentToolSave() async throws {
            for savesBeforeRollback in [true, false] {
                let fixture = try await establishCleanActiveWorkspaceBaseline()
                try await commitAgentToolSelection(fixture, path: "/tmp/agent-read")
                if savesBeforeRollback { await fixture.manager.debugPerformPollTimerSave() }
                var ownedCommit: AgentAdmissionRecoveryWorkingCommit?

                let result = await WorkspaceAgentAdmissionRecovery.recover(
                    identity: fixture.identity, mutation: .removeTab, store: fixture.runtime.workspaceStore,
                    origin: .appMCP(connectionID: UUID()), preservePendingWorkingChanges: true,
                    decode: { try JSONDecoder().decode(WorkspaceModel.self, from: $0.documentBytes) },
                    workingCommit: .init(
                        read: { ownedCommit }, record: { ownedCommit = $0 }, forget: { ownedCommit = nil }
                    ),
                    projection: WorkspaceAgentAdmissionRecovery.independentProjection
                )
                guard case .recovered = result else { return XCTFail("Rollback failed: \(result)") }
                await fixture.manager.debugPerformPollTimerSave()

                let after = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
                XCTAssertNil(try XCTUnwrap(after).revisions.dirtyRevision)
                let saved = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                    at: fixture.workspaceAURL,
                    scheduleNormalizationWriteback: false
                )
                XCTAssertFalse(saved.composeTabs.contains { $0.id == fixture.identity.tabID })
                XCTAssertEqual(
                    saved.composeTabs.first { $0.id == fixture.rightTab.id }?.selection.selectedPaths, ["/tmp/agent-read"]
                )
            }
        }

        /// A tool commit on top of another writer's unsaved edit carries that edit's bytes, so
        /// saving it would persist an edit nobody asked to save.
        func testAgentToolWriteOverForeignEditStaysFailClosed() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let workspaceID = fixture.workspaceA.id
            let foreignClient = DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: -887)
            var foreign = try await canonicalModel(fixture)
            foreign.currentPromptText = "foreign-unsaved-working-edit"
            let edit = try await foreignClient.replaceWorking(
                foreign,
                fileURL: fixture.workspaceAURL,
                expectedWorkspaceRevision: fixture.client.canonicalWorkspaceSnapshot(workspaceID)?.revisions.workingRevision
            )
            XCTAssertEqual(edit.disposition, .applied)
            let written = try await commitAgentToolSelection(fixture, path: "/tmp/agent-read")

            await fixture.manager.debugPerformPollTimerSave()
            let rejection = try await assertAdmissionRejectsDirtyCanonical(fixture, workspaceID: workspaceID)

            assertNotOwnedRejection(rejection, fixture: fixture, extra: ["foreign-unsaved-working-edit"])
            let after = await fixture.client.canonicalWorkspaceSnapshot(workspaceID)
            XCTAssertEqual(after?.revisions, written.revisions, "Neither poll nor admission may save a foreign edit.")
        }

        func testOwnPublicationSupersededByForeignWriteNeverClobbersOnPollOrAdmission() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let workspaceID = fixture.workspaceA.id
            try prepareCaptureOnlyUIChange(
                manager: fixture.manager, prompt: fixture.prompt, workspaceID: workspaceID
            )
            await fixture.manager.debugCaptureActiveWorkspaceWithoutSave(workspaceID)
            let owned = try await assertOwnedInterruptedWedge(fixture, workspaceID: workspaceID)
            let foreignClient = DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: -887)
            var foreign = try await canonicalModel(fixture)
            foreign.currentPromptText = "foreign-superseding-edit"
            let update = try await foreignClient.replaceWorking(
                foreign,
                fileURL: fixture.workspaceAURL,
                expectedWorkspaceRevision: owned.revisions.workingRevision
            )
            XCTAssertEqual(update.disposition, .applied)
            let supersededSnapshot = await fixture.client.canonicalWorkspaceSnapshot(workspaceID)
            let superseded = try XCTUnwrap(supersededSnapshot)
            XCTAssertGreaterThan(superseded.revisions.workingRevision, owned.revisions.workingRevision)
            XCTAssertTrue(fixture.manager.debugHasUnsavedWorkingPublication(workspaceID))

            let pollOutcome = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: workspaceID,
                source: .pollTimer,
                allowRetainedAgentAdmissionRecoveryRetry: false
            )

            XCTAssertEqual(pollOutcome, .notRequired(workspaceID: workspaceID))
            XCTAssertFalse(
                fixture.manager.debugHasUnsavedWorkingPublication(workspaceID),
                "A superseded publication is no longer this window's to persist."
            )
            XCTAssertNil(fixture.manager.debugOwnWorkingCommitRevision(workspaceID))
            let rejection = try await assertAdmissionRejectsDirtyCanonical(fixture, workspaceID: workspaceID)
            assertNotOwnedRejection(rejection, fixture: fixture, extra: ["foreign-superseding-edit"])
            let afterSnapshot = await fixture.client.canonicalWorkspaceSnapshot(workspaceID)
            let after = try XCTUnwrap(afterSnapshot)
            XCTAssertEqual(after.revisions, superseded.revisions)
            XCTAssertEqual(after.document.contentDigest, superseded.document.contentDigest)
        }

        func testMultiWindowOnlyTheOwningWindowConvergesAndPeersNeverClobber() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let workspaceID = fixture.workspaceA.id
            let peerClient = DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: -885)
            let (peer, peerPrompt) = makeManager(client: peerClient, windowID: -885)
            await peer.awaitInitialized()
            try await adoptFullCanonicalCatalog(client: peerClient, manager: peer)
            let peerWorkspace = try XCTUnwrap(peer.workspace(withID: workspaceID))
            peer.activeWorkspace = peerWorkspace
            peerPrompt.loadComposeTabsFromWorkspace(peerWorkspace)
            await peer.debugDrainScheduledSaves()
            peer.pollTimerWindowCountOverrideForTesting = 2
            fixture.manager.pollTimerWindowCountOverrideForTesting = 2

            // The peer publishes first, then this window publishes over it: the peer has its own
            // unsaved publication, but canonical dirty state is exactly this window's.
            try prepareCaptureOnlyUIChange(manager: peer, prompt: peerPrompt, workspaceID: workspaceID)
            await peer.debugCaptureActiveWorkspaceWithoutSave(workspaceID)
            let peerCommitSnapshot = await fixture.client.canonicalWorkspaceSnapshot(workspaceID)
            let peerCommit = try XCTUnwrap(peerCommitSnapshot)
            XCTAssertEqual(peer.debugOwnWorkingCommitRevision(workspaceID), peerCommit.revisions.workingRevision)
            // Install the peer's actual document before publishing a local descendant. Metadata
            // alone cannot establish ownership of bytes that this window has never adopted.
            try await adoptFullCanonicalCatalog(client: fixture.client, manager: fixture.manager)
            try prepareCaptureOnlyUIChange(
                manager: fixture.manager, prompt: fixture.prompt, workspaceID: workspaceID
            )
            await fixture.manager.debugCaptureActiveWorkspaceWithoutSave(workspaceID)
            let wedged = try await assertOwnedInterruptedWedge(fixture, workspaceID: workspaceID)
            XCTAssertGreaterThan(wedged.revisions.workingRevision, peerCommit.revisions.workingRevision)
            XCTAssertTrue(peer.debugHasUnsavedWorkingPublication(workspaceID))

            // The peer can neither persist nor admit state it did not write.
            await peer.debugPerformPollTimerSave()
            let afterPeerPollSnapshot = await fixture.client.canonicalWorkspaceSnapshot(workspaceID)
            let afterPeerPoll = try XCTUnwrap(afterPeerPollSnapshot)
            XCTAssertEqual(afterPeerPoll.revisions, wedged.revisions, "A non-owning window must never write.")
            XCTAssertEqual(afterPeerPoll.document.contentDigest, wedged.document.contentDigest)
            XCTAssertFalse(
                peer.debugHasUnsavedWorkingPublication(workspaceID),
                "The peer's superseded publication is no longer its to persist."
            )
            let peerRejection = try await assertAdmissionRejectsDirtyCanonical(
                fixture,
                manager: peer,
                workspaceID: workspaceID
            )
            assertNotOwnedRejection(peerRejection, fixture: fixture)
            let afterPeerSnapshot = await fixture.client.canonicalWorkspaceSnapshot(workspaceID)
            XCTAssertEqual(afterPeerSnapshot?.revisions, wedged.revisions)

            // The owner converges from its multi-window poll tick without capturing new bytes.
            await fixture.manager.debugPerformPollTimerSave()
            try await assertConvergedToWedgedRevision(fixture, workspaceID: workspaceID, wedged: wedged)
            try await assertAdmissionPasses(fixture, manager: peer, workspaceID: workspaceID)
        }

        /// A writer in another runtime (another process) commits after this window's publication.
        /// This runtime still reports the old revision as ours, so the pinned save is attempted and
        /// must fail closed against the durable journal instead of persisting over the peer.
        func testCrossRuntimeForeignWriteMakesPinnedConvergenceFailClosed() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let workspaceID = fixture.workspaceA.id
            try prepareCaptureOnlyUIChange(
                manager: fixture.manager, prompt: fixture.prompt, workspaceID: workspaceID
            )
            await fixture.manager.debugCaptureActiveWorkspaceWithoutSave(workspaceID)
            _ = try await assertOwnedInterruptedWedge(fixture, workspaceID: workspaceID)
            let competitor = try await makeCompetingClient(fixture)
            let competitorBefore = await competitor.canonicalWorkspaceSnapshot(workspaceID)
            var foreign = try await canonicalModel(fixture)
            foreign.currentPromptText = "cross-runtime-private-edit"
            let update = try await competitor.replaceWorking(
                foreign,
                fileURL: fixture.workspaceAURL,
                expectedWorkspaceRevision: competitorBefore?.revisions.workingRevision
            )
            XCTAssertEqual(update.disposition, .applied)

            let rejection = try await assertAdmissionRejectsDirtyCanonical(fixture, workspaceID: workspaceID)

            XCTAssertEqual(
                rejection.error.userInfo[WorkspaceManagerViewModel.agentAdmissionCanonicalOwnershipKey] as? String,
                "owned_convergence_failed"
            )
            let category = rejection.error.userInfo[
                WorkspaceManagerViewModel.agentAdmissionConvergenceFailureCategoryKey
            ] as? String
            XCTAssertTrue(
                [
                    WorkspacePersistenceFailureCategory.authorityRevisionConflict.rawValue,
                    WorkspacePersistenceFailureCategory.authorityExternalConflict.rawValue
                ].contains(category ?? ""),
                "Unexpected convergence failure category: \(category ?? "nil")"
            )
            assertNoPrivateDetails(rejection.error, fixture: fixture, extra: ["cross-runtime-private-edit"])
            let competitorAfterSnapshot = await competitor.canonicalWorkspaceSnapshot(workspaceID)
            let competitorAfter = try XCTUnwrap(competitorAfterSnapshot)
            XCTAssertEqual(competitorAfter.document.contentDigest, update.resultingDigest)
            XCTAssertNotNil(competitorAfter.revisions.dirtyRevision, "The peer's working state must not be saved by us.")
            let saved = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            XCTAssertNotEqual(saved.currentPromptText, "cross-runtime-private-edit")
        }

        /// A relaunched presentation has no provenance for a dirty revision written before the
        /// relaunch, so it cannot prove the bytes are its own: admission stays fail-closed with
        /// the not-owned message and never writes.
        func testRestartedPresentationCannotClaimReconstructedDirtyState() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let workspaceID = fixture.workspaceA.id
            try prepareCaptureOnlyUIChange(
                manager: fixture.manager, prompt: fixture.prompt, workspaceID: workspaceID
            )
            await fixture.manager.debugCaptureActiveWorkspaceWithoutSave(workspaceID)
            let wedged = try await assertOwnedInterruptedWedge(fixture, workspaceID: workspaceID)

            try await withFreshRuntime(for: fixture) { freshClient in
                let reconstructedSnapshot = await freshClient.canonicalWorkspaceSnapshot(workspaceID)
                let reconstructed = try XCTUnwrap(reconstructedSnapshot)
                XCTAssertNotNil(reconstructed.revisions.dirtyRevision, "The dirty working revision survives relaunch.")
                XCTAssertEqual(reconstructed.revisions.workingRevision, wedged.revisions.workingRevision)
                XCTAssertEqual(reconstructed.document.contentDigest, wedged.document.contentDigest)
                let (relaunched, relaunchedPrompt) = makeManager(client: freshClient, windowID: -884)
                await relaunched.awaitInitialized()
                try await adoptFullCanonicalCatalog(client: freshClient, manager: relaunched)
                let relaunchedWorkspace = try XCTUnwrap(relaunched.workspace(withID: workspaceID))
                relaunched.activeWorkspace = relaunchedWorkspace
                relaunchedPrompt.loadComposeTabsFromWorkspace(relaunchedWorkspace)
                XCTAssertNil(relaunched.debugOwnWorkingCommitRevision(workspaceID))

                let rejection = try await assertAdmissionRejectsDirtyCanonical(
                    fixture,
                    manager: relaunched,
                    workspaceID: workspaceID
                )

                assertNotOwnedRejection(rejection, fixture: fixture)
                XCTAssertEqual(rejection.evidence.dirtyOrigin?.operation, .reconstruction)
                let afterSnapshot = await freshClient.canonicalWorkspaceSnapshot(workspaceID)
                XCTAssertEqual(afterSnapshot?.revisions, reconstructed.revisions, "Admission never writes it.")
                XCTAssertEqual(afterSnapshot?.document.contentDigest, reconstructed.document.contentDigest)
                await relaunched.debugDrainScheduledSaves()
            }
        }

        /// #1089 agent-start trigger, end to end. An MCP background tab creation publishes and
        /// schedules this window's save; an agent start's admission runs while that save is inside
        /// the authority; the discarded start's session-target recovery then drains the workspace.
        /// Before the fix, admission rejected `dirtySaveInFlight` and the drain cancelled the save
        /// after its working commit, leaving `saveCancelled` with no live save and every later
        /// admission rejected. Now admission awaits its own save and recovery never interrupts it.
        func testAgentStartDuringBackgroundTabSaveNeverWedgesAfterDiscardRecovery() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let workspaceID = fixture.workspaceA.id
            let store = fixture.client.store
            let gate = await installFirstAuthoritySaveGate(fixture)
            let awaitedOwnSaves = Observation()
            var now = Duration.zero
            var reports: [WorkspaceAgentAdmissionTiming.Report] = []
            let timing = WorkspaceAgentAdmissionTiming(now: { now }, emit: { reports.append($0) })
            fixture.manager.agentAdmissionWillAwaitOwnSavesHandlerForTesting = { id, count in
                if id == workspaceID {
                    awaitedOwnSaves.count = count
                    now += .seconds(8)
                }
            }

            let createdTab = await fixture.prompt.createBackgroundComposeTab(strategy: .blank, name: "Agent target")
            let backgroundTab = try XCTUnwrap(createdTab)
            await gate.waitUntilEntered()
            let inFlight = await fixture.client.agentAdmissionSnapshot(workspaceID)
            XCTAssertEqual(inFlight.diagnostic.admissionState, .dirtySaveInFlight)
            let tabCreationSave = try XCTUnwrap(inFlight.diagnostic.saveGeneration)

            let agentStart = Observation()
            let admission = Task { @MainActor () -> Error? in
                defer { agentStart.finished = true }
                do {
                    _ = try await fixture.manager.withAgentSessionAdmission(
                        workspaceID: workspaceID, admissionID: UUID(), refreshCanonicalState: true,
                        kind: .freshTab, timing: timing
                    ) { agentStart.count += 1 }
                    return nil
                } catch {
                    return error
                }
            }
            try await waitUntil("agent-start admission settles or awaits its own save") {
                agentStart.finished || awaitedOwnSaves.count > 0
            }

            let identity = AgentProvisionalAdmissionIdentity(
                recoveryID: UUID(),
                workspaceID: workspaceID,
                tabID: backgroundTab.id,
                sessionID: UUID(),
                replacementTabID: UUID()
            )
            let discard = Task { @MainActor in
                try await fixture.manager.withAgentSessionAdmission(
                    workspaceID: workspaceID,
                    admissionID: identity.recoveryID,
                    kind: .discard
                ) {
                    await fixture.manager.recoverProvisionalAgentSessionBinding(identity)
                }
            }
            try await waitUntil("discard recovery interrupts the save or queues behind the admission") {
                let interrupted = await gate.observedCancellation
                return interrupted || WorkspaceAgentAdmissionCoordinator.shared.waiterCount(for: workspaceID) > 0
            }
            await gate.release()
            let admissionError = await admission.value
            _ = try await discard.value
            await store.testSetBeforeSavedPersistence(nil)
            fixture.manager.agentAdmissionWillAwaitOwnSavesHandlerForTesting = nil

            try await assertSaveGenerationCompleted(
                fixture,
                workspaceID: workspaceID,
                generation: tabCreationSave,
                "The tab-creation save must never be interrupted after its working commit."
            )
            XCTAssertNil(admissionError, "Agent start must await its own in-flight save, not reject it.")
            XCTAssertEqual(agentStart.count, 1)
            XCTAssertEqual(awaitedOwnSaves.count, 1)
            let report = try XCTUnwrap(reports.first)
            XCTAssertEqual(reports.count, 1)
            XCTAssertEqual(report.slowestPhase, .save)
            XCTAssertEqual(report.milliseconds[WorkspaceAgentAdmissionTiming.Phase.save.rawValue], 8000)
            XCTAssertEqual(
                report.milliseconds[WorkspaceAgentAdmissionTiming.Phase.refresh.rawValue],
                0,
                "Real canonical refresh must exclude its nested own-save wait"
            )
            XCTAssertEqual(report.totalMilliseconds, 8000)
            XCTAssertEqual(report.counts[WorkspaceAgentAdmissionTiming.Phase.refresh.rawValue], 1)
            try await assertCanonicalCleanContainingTab(fixture, workspaceID: workspaceID, tabID: backgroundTab.id)
            try await assertAdmissionPasses(fixture, workspaceID: workspaceID)
        }

        func testDiscardRecoveryAwaitsOwnInFlightSaveInsteadOfCancellingIt() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let workspaceID = fixture.workspaceA.id
            let store = fixture.client.store
            let gate = await installFirstAuthoritySaveGate(fixture)
            let drain = Observation()
            fixture.manager.agentAdmissionRecoveryWillDrainOwnSavesHandlerForTesting = { id, count in
                // Recovery drains again after its in-memory removal; the first drain is the one
                // that meets the in-flight tab-creation save.
                guard id == workspaceID, !drain.finished else { return }
                drain.finished = true
                drain.count = count
            }

            let createdTab = await fixture.prompt.createBackgroundComposeTab(strategy: .blank, name: "Bound target")
            let backgroundTab = try XCTUnwrap(createdTab)
            await gate.waitUntilEntered()
            let inFlight = await fixture.client.agentAdmissionSnapshot(workspaceID)
            let tabCreationSave = try XCTUnwrap(inFlight.diagnostic.saveGeneration)
            let identity = AgentProvisionalAdmissionIdentity(
                recoveryID: UUID(),
                workspaceID: workspaceID,
                tabID: backgroundTab.id,
                sessionID: UUID(),
                replacementTabID: UUID()
            )

            let recovery = Task { @MainActor in
                await fixture.manager.recoverProvisionalAgentSessionBinding(identity)
            }
            try await waitUntil("recovery drains this window's saves") { drain.finished }
            await gate.release()
            _ = await recovery.value
            await store.testSetBeforeSavedPersistence(nil)
            fixture.manager.agentAdmissionRecoveryWillDrainOwnSavesHandlerForTesting = nil

            XCTAssertEqual(drain.count, 1, "The tab-creation save is this window's own tracked save.")
            try await assertSaveGenerationCompleted(
                fixture,
                workspaceID: workspaceID,
                generation: tabCreationSave,
                "Recovery must await, not cancel, a save already inside the authority."
            )
            try await assertCanonicalCleanContainingTab(fixture, workspaceID: workspaceID, tabID: backgroundTab.id)
            try await assertAdmissionPasses(fixture, workspaceID: workspaceID)
        }

        func testAdmissionDoesNotAwaitForeignInFlightSave() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let workspaceID = fixture.workspaceA.id
            let store = fixture.client.store
            let gate = await installFirstAuthoritySaveGate(fixture)
            let awaitedOwnSaves = Observation()
            fixture.manager.agentAdmissionWillAwaitOwnSavesHandlerForTesting = { _, count in
                awaitedOwnSaves.count += count
            }
            let foreignClient = DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: -888)
            let baseline = await fixture.client.canonicalWorkspaceSnapshot(workspaceID)
            var foreign = try await canonicalModel(fixture)
            foreign.currentPromptText = "foreign-in-flight-edit"
            let foreignSave = Task {
                try await foreignClient.save(
                    foreign,
                    fileURL: fixture.workspaceAURL,
                    expectedWorkspaceRevision: baseline?.revisions.workingRevision,
                    expectedContentDigest: baseline?.document.contentDigest
                )
            }
            await gate.waitUntilEntered()

            let rejection = try await assertAdmissionRejectsDirtyCanonical(
                fixture,
                workspaceID: workspaceID,
                expectedState: .dirtySaveInFlight
            )

            XCTAssertEqual(awaitedOwnSaves.count, 0, "A foreign save is not this window's to wait for.")
            XCTAssertEqual(rejection.evidence.pendingSaveCount, 1)
            assertNoPrivateDetails(rejection.error, fixture: fixture, extra: ["foreign-in-flight-edit"])
            await gate.release()
            let saved = try await foreignSave.value
            XCTAssertNil(saved.after?.dirtyRevision)
            await store.testSetBeforeSavedPersistence(nil)
            fixture.manager.agentAdmissionWillAwaitOwnSavesHandlerForTesting = nil
        }

        func testCancelledAgentStartStopsWaitingForOwnSaveWithoutInterruptingIt() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let workspaceID = fixture.workspaceA.id
            let store = fixture.client.store
            let gate = await installFirstAuthoritySaveGate(fixture)
            let awaitedOwnSaves = Observation()
            fixture.manager.agentAdmissionWillAwaitOwnSavesHandlerForTesting = { id, count in
                if id == workspaceID {
                    awaitedOwnSaves.count = count
                }
            }
            let createdTab = await fixture.prompt.createBackgroundComposeTab(strategy: .blank, name: "Cancelled start")
            let backgroundTab = try XCTUnwrap(createdTab)
            await gate.waitUntilEntered()
            let inFlight = await fixture.client.agentAdmissionSnapshot(workspaceID)
            let tabCreationSave = try XCTUnwrap(inFlight.diagnostic.saveGeneration)

            let admission = Task { @MainActor () -> Error? in
                do {
                    _ = try await fixture.manager.withAgentSessionAdmission(
                        workspaceID: workspaceID, admissionID: UUID(), refreshCanonicalState: true, kind: .freshTab
                    ) {}
                    return nil
                } catch {
                    return error
                }
            }
            try await waitUntil("admission awaits its own in-flight save") { awaitedOwnSaves.count > 0 }
            admission.cancel()
            // The save is still held at the authority: the cancelled start must not wait for it.
            let admissionError = await admission.value

            XCTAssertTrue(admissionError is CancellationError, String(describing: admissionError))
            let interrupted = await gate.observedCancellation
            XCTAssertFalse(interrupted, "Cancelling the waiter must not cancel the save it waited on.")
            let stillInFlight = await fixture.client.agentAdmissionSnapshot(workspaceID)
            XCTAssertEqual(stillInFlight.diagnostic.admissionState, .dirtySaveInFlight)
            await gate.release()
            await fixture.manager.debugDrainScheduledSaves()
            await store.testSetBeforeSavedPersistence(nil)
            fixture.manager.agentAdmissionWillAwaitOwnSavesHandlerForTesting = nil

            try await assertSaveGenerationCompleted(
                fixture,
                workspaceID: workspaceID,
                generation: tabCreationSave,
                "The own save completes after its cancelled waiter gave up."
            )
            try await assertCanonicalCleanContainingTab(fixture, workspaceID: workspaceID, tabID: backgroundTab.id)
            try await assertAdmissionPasses(fixture, workspaceID: workspaceID)
        }

        /// Window close (#1089 secondary trigger): `onDisappear` runs `beginClose()` →
        /// `prepareForWindowClose()` and then the final `pollAndSaveState()`. Close must not cancel an
        /// earlier own save that is already inside the authority, and teardown must let the final
        /// capture persist from a fresh baseline.
        func testWindowCloseFinishesInFlightOwnSaveAndPersistsFinalCapture() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let workspaceID = fixture.workspaceA.id
            let store = fixture.client.store
            let gate = await installFirstAuthoritySaveGate(fixture)

            let createdTab = await fixture.prompt.createBackgroundComposeTab(strategy: .blank, name: "Before close")
            let backgroundTab = try XCTUnwrap(createdTab)
            await gate.waitUntilEntered()
            let inFlight = await fixture.client.agentAdmissionSnapshot(workspaceID)
            let tabCreationSave = try XCTUnwrap(inFlight.diagnostic.saveGeneration)
            fixture.prompt.promptText = "final-edit-before-close"

            // WindowContentView.onDisappear: beginClose() → prepareForWindowClose(), then the final save.
            fixture.manager.prepareForWindowClose()
            fixture.manager.pollAndSaveState()
            await gate.release()
            // WindowState.tearDown()
            await fixture.manager.awaitOwnSavesForWindowClose()
            await fixture.manager.debugDrainScheduledSaves()
            await store.testSetBeforeSavedPersistence(nil)

            try await assertSaveGenerationCompleted(
                fixture,
                workspaceID: workspaceID,
                generation: tabCreationSave,
                "Window close must not cancel a save already inside the authority."
            )
            try await assertCanonicalCleanContainingTab(fixture, workspaceID: workspaceID, tabID: backgroundTab.id)
            let persisted = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            XCTAssertEqual(persisted.currentPromptText, "final-edit-before-close", "The final close capture must persist.")
            XCTAssertTrue(persisted.composeTabs.contains { $0.id == backgroundTab.id })
            try await assertAdmissionPasses(fixture, workspaceID: workspaceID)
        }

        func testDurableAdmissionDecisionUsesExactCommitBoundary() {
            let authority = AgentSessionLifecycleAuthority()
            let workspaceID = UUID()
            let saved = AgentAdmissionPersistenceReceipt(
                outcome: .rejected(reason: "cancelled"),
                commitEvidence: .saved(revision: 7, digest: "saved-digest")
            )
            let canonicalWorking = AgentAdmissionPersistenceReceipt(
                outcome: .rejected(reason: "persistence_failure"),
                commitEvidence: .canonicalWorking(revision: 8, digest: "working-digest")
            )
            let noCommit = AgentAdmissionPersistenceReceipt(
                outcome: .rejected(reason: "cancelled"),
                commitEvidence: .none
            )

            XCTAssertEqual(
                authority.decideDurableAdmission(
                    receipt: noCommit,
                    targetWorkspaceID: workspaceID,
                    bindingStillCurrent: true,
                    isCancelled: true
                ),
                .localRollback(.cancelled)
            )
            XCTAssertEqual(
                authority.decideDurableAdmission(
                    receipt: noCommit,
                    targetWorkspaceID: workspaceID,
                    bindingStillCurrent: true,
                    isCancelled: false
                ),
                .localRollback(.workspacePersistenceRejected)
            )
            XCTAssertEqual(
                authority.decideDurableAdmission(
                    receipt: AgentAdmissionPersistenceReceipt(
                        outcome: .persisted(workspaceID: workspaceID, stateVersion: 3),
                        commitEvidence: .none
                    ),
                    targetWorkspaceID: workspaceID,
                    bindingStillCurrent: true,
                    isCancelled: false
                ),
                .recoverWorkspace(.workspacePersistenceRejected),
                "A successful write with unavailable verification is durability-uncertain."
            )
            XCTAssertEqual(
                authority.decideDurableAdmission(
                    receipt: saved,
                    targetWorkspaceID: workspaceID,
                    bindingStillCurrent: true,
                    isCancelled: true
                ),
                .recoverWorkspace(.cancelled)
            )
            XCTAssertEqual(
                authority.decideDurableAdmission(
                    receipt: saved,
                    targetWorkspaceID: workspaceID,
                    bindingStillCurrent: false,
                    isCancelled: false
                ),
                .recoverWorkspace(.sessionIdentityChanged)
            )
            XCTAssertEqual(
                authority.decideDurableAdmission(
                    receipt: canonicalWorking,
                    targetWorkspaceID: workspaceID,
                    bindingStillCurrent: true,
                    isCancelled: false
                ),
                .recoverWorkspace(.workspacePersistenceRejected)
            )
            XCTAssertEqual(
                authority.decideDurableAdmission(
                    receipt: AgentAdmissionPersistenceReceipt(
                        outcome: .persisted(workspaceID: UUID(), stateVersion: 1),
                        commitEvidence: .saved(revision: 1, digest: "wrong-workspace")
                    ),
                    targetWorkspaceID: workspaceID,
                    bindingStillCurrent: true,
                    isCancelled: false
                ),
                .recoverWorkspace(.workspaceChanged)
            )
            XCTAssertEqual(
                authority.decideDurableAdmission(
                    receipt: AgentAdmissionPersistenceReceipt(
                        outcome: .notRequired(workspaceID: workspaceID),
                        commitEvidence: .none
                    ),
                    targetWorkspaceID: workspaceID,
                    bindingStillCurrent: true,
                    isCancelled: false
                ),
                .commit
            )
            XCTAssertEqual(
                authority.decideDurableAdmission(
                    receipt: saved,
                    targetWorkspaceID: workspaceID,
                    bindingStillCurrent: true,
                    isCancelled: false
                ),
                .commit,
                "Verified saved evidence must survive a lost or cancelled persistence response."
            )
        }

        func testPersistedStopResolutionRejectsWorkspaceSwitchAcrossSuspension() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let viewModel = makeAgentModeViewModel(for: fixture)
            let sessionID = UUID()
            _ = try await AgentSessionDataService.shared.saveAgentSession(
                AgentSession(
                    id: sessionID,
                    workspaceID: fixture.workspaceA.id,
                    composeTabID: fixture.rightTab.id,
                    name: "Persisted stop resolution",
                    savedAt: Date(timeIntervalSince1970: 1_800_000_600),
                    itemCount: 0,
                    autoEditEnabled: false
                ),
                for: fixture.workspaceA,
                preparation: .alreadyCanonicalTranscript,
                trustedCanonicalItemCount: 0
            )
            let gate = RecoveryInterleavingGate()
            viewModel.test_setAfterMCPPersistedSessionResolution { workspaceID in
                XCTAssertEqual(workspaceID, fixture.workspaceA.id)
                await gate.markStartedAndWaitForRelease()
            }
            defer { viewModel.test_setAfterMCPPersistedSessionResolution(nil) }

            let resolution = Task { @MainActor in
                try await viewModel.mcpResolveSessionID(
                    reference: sessionID.uuidString,
                    workspace: fixture.workspaceA
                )
            }
            await gate.waitUntilStarted()
            fixture.manager.activeWorkspace = fixture.workspaceB
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceB)
            await gate.release()

            do {
                _ = try await resolution.value
                XCTFail("A stop lookup must not survive an active-workspace switch.")
            } catch {
                XCTAssertTrue(
                    error.localizedDescription.contains("active workspace changed"),
                    String(describing: error)
                )
            }
        }

        func testProvisionalAdmissionClaimTransitionsAreClosedAndMonotonic() {
            let identity = AgentProvisionalAdmissionIdentity(
                recoveryID: UUID(),
                workspaceID: UUID(),
                tabID: UUID(),
                sessionID: UUID(),
                replacementTabID: UUID()
            )
            let recovered = AgentProvisionalAdmissionClaim(identity: identity)

            XCTAssertEqual(recovered.state, .provisional)
            XCTAssertTrue(recovered.beginWorkspaceRecovery())
            XCTAssertEqual(recovered.state, .recoveringWorkspace)
            XCTAssertFalse(recovered.beginWorkspaceRecovery())
            XCTAssertTrue(recovered.markWorkspaceRecovered())
            XCTAssertEqual(recovered.state, .workspaceRecovered)
            XCTAssertTrue(recovered.markComplete())
            XCTAssertEqual(recovered.state, .complete)
            XCTAssertFalse(recovered.markAccepted())
            XCTAssertFalse(recovered.beginWorkspaceRecovery())

            let accepted = AgentProvisionalAdmissionClaim(identity: AgentProvisionalAdmissionIdentity(
                recoveryID: UUID(),
                workspaceID: identity.workspaceID,
                tabID: UUID(),
                sessionID: UUID(),
                replacementTabID: UUID()
            ))
            XCTAssertTrue(accepted.markAccepted())
            XCTAssertEqual(accepted.state, .accepted)
            XCTAssertFalse(accepted.beginWorkspaceRecovery())
            XCTAssertFalse(accepted.markComplete())

            let blocked = AgentProvisionalAdmissionClaim(identity: identity)
            XCTAssertTrue(blocked.beginWorkspaceRecovery())
            XCTAssertTrue(blocked.markBlockedForManualRecovery(.unrecoverableDocument))
            XCTAssertEqual(blocked.state, .blockedManual(.unrecoverableDocument))
            XCTAssertFalse(blocked.markComplete())
            XCTAssertTrue(blocked.resumeBlockedWorkspaceRecovery())
            XCTAssertEqual(blocked.state, .recoveringWorkspace)
            XCTAssertTrue(blocked.markWorkspaceRecovered())
            XCTAssertTrue(blocked.markComplete())
        }

        func testPersistedAdmissionWithUnavailableVerificationEntersFencedRecovery() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            fixture.manager.setAgentAdmissionPersistenceVerificationHandlerForTesting { workspaceID in
                XCTAssertEqual(workspaceID, fixture.workspaceA.id)
                return false
            }

            let receipt = await fixture.manager.persistAgentAdmission(fixture.identity)

            guard case .persisted = receipt.outcome else {
                return XCTFail("Expected the injected verification loss after persistence: \(receipt.outcome)")
            }
            XCTAssertEqual(receipt.commitEvidence, .none)
            XCTAssertEqual(
                AgentSessionLifecycleAuthority().decideDurableAdmission(
                    receipt: receipt,
                    targetWorkspaceID: fixture.workspaceA.id,
                    bindingStillCurrent: true,
                    isCancelled: false
                ),
                .recoverWorkspace(.workspacePersistenceRejected)
            )

            fixture.manager.setAgentAdmissionPersistenceVerificationHandlerForTesting(nil)
            let recovered = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)
            guard case .recovered = recovered else {
                return XCTFail("Expected fenced recovery after verification loss, got \(recovered)")
            }
            let disk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            XCTAssertFalse(disk.composeTabs.contains {
                $0.id == fixture.identity.tabID
                    && $0.activeAgentSessionID == fixture.identity.sessionID
            })
        }

        func testActiveRecoveryIsStructurallyNarrowAndPersistsExactRemoval() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let unrelatedDiskBefore = try Data(contentsOf: fixture.workspaceBURL)
            let unrelatedBefore = fixture.manager.workspace(withID: fixture.workspaceB.id)

            let receipt = await fixture.manager.persistAgentAdmission(fixture.identity)
            guard case .saved = receipt.commitEvidence else {
                return XCTFail("Expected saved admission evidence, got \(receipt.commitEvidence)")
            }
            let canonicalBeforeRecovery = try await canonicalModel(fixture)

            let outcome = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)
            guard case .recovered = outcome else {
                return XCTFail("Expected recovery, got \(outcome)")
            }

            let canonical = try await canonicalModel(fixture)
            let disk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            let managerWorkspace = try XCTUnwrap(fixture.manager.workspace(withID: fixture.workspaceA.id))
            for recovered in [canonical, disk, managerWorkspace] {
                XCTAssertFalse(recovered.composeTabs.contains { $0.id == fixture.identity.tabID })
                XCTAssertFalse(recovered.composeTabs.contains {
                    $0.activeAgentSessionID == fixture.identity.sessionID
                })
                XCTAssertEqual(recovered.composeTabs.map(\.id), [fixture.leftTab.id, fixture.rightTab.id])
                XCTAssertEqual(recovered.activeComposeTabID, fixture.rightTab.id)
                assertNonComposeFieldsEqual(recovered, canonicalBeforeRecovery)
            }
            XCTAssertEqual(
                fixture.prompt.currentComposeTabs.map(\.id),
                [fixture.leftTab.id, fixture.rightTab.id]
            )
            XCTAssertEqual(fixture.prompt.activeComposeTabID, fixture.rightTab.id)
            XCTAssertEqual(fixture.manager.workspace(withID: fixture.workspaceB.id), unrelatedBefore)
            XCTAssertEqual(try Data(contentsOf: fixture.workspaceBURL), unrelatedDiskBefore)
            let snapshotValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let snapshot = try XCTUnwrap(snapshotValue)
            XCTAssertNil(snapshot.revisions.dirtyRevision)
        }

        func testInactiveRecoveryLeavesActivePromptAndWorkspaceUnchanged() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceB
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceB)
            let promptTabsBefore = fixture.prompt.currentComposeTabs
            let promptActiveBefore = fixture.prompt.activeComposeTabID
            let activeWorkspaceBefore = fixture.manager.workspace(withID: fixture.workspaceB.id)
            let activeDiskBefore = try Data(contentsOf: fixture.workspaceBURL)

            let outcome = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)
            guard case .recovered = outcome else {
                return XCTFail("Expected recovery, got \(outcome)")
            }

            XCTAssertEqual(fixture.prompt.currentComposeTabs, promptTabsBefore)
            XCTAssertEqual(fixture.prompt.activeComposeTabID, promptActiveBefore)
            XCTAssertEqual(fixture.manager.activeWorkspaceID, fixture.workspaceB.id)
            XCTAssertEqual(fixture.manager.workspace(withID: fixture.workspaceB.id), activeWorkspaceBefore)
            XCTAssertEqual(try Data(contentsOf: fixture.workspaceBURL), activeDiskBefore)
            let recoveredCanonical = try await canonicalModel(fixture)
            XCTAssertFalse(recoveredCanonical.composeTabs.contains {
                $0.id == fixture.identity.tabID
            })
        }

        func testActiveRecoveryPreservesUnrelatedLivePromptProjectionEdits() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            var liveWorkspace = fixture.workspaceA
            let rightIndex = try XCTUnwrap(liveWorkspace.composeTabs.firstIndex {
                $0.id == fixture.rightTab.id
            })
            let liveSelection = StoredSelection(selectedPaths: ["/tmp/live-selection"])
            liveWorkspace.composeTabs[rightIndex].promptText = "live tab prompt"
            liveWorkspace.composeTabs[rightIndex].selection = liveSelection
            liveWorkspace.composeTabs[rightIndex].isPinned = true
            liveWorkspace.composeTabs[rightIndex].contextOverrides = ContextBuilderOverrides(
                useOverridePrompt: true,
                overridePromptText: "live override"
            )
            let unrelatedStash = StashedTab(tab: ComposeTabState(
                name: "Live stash",
                promptText: "preserve stashed edit"
            ))
            liveWorkspace.stashedTabs = [unrelatedStash]
            fixture.prompt.loadComposeTabsFromWorkspace(liveWorkspace)

            let outcome = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)

            guard case .recovered = outcome else {
                return XCTFail("Expected recovery, got \(outcome)")
            }
            XCTAssertEqual(fixture.prompt.currentStashedTabs, [unrelatedStash])
            let preserved = try XCTUnwrap(fixture.prompt.currentComposeTabs.first {
                $0.id == fixture.rightTab.id
            })
            XCTAssertEqual(preserved.promptText, "live tab prompt")
            XCTAssertEqual(preserved.selection, liveSelection)
            XCTAssertTrue(preserved.isPinned)
            XCTAssertEqual(
                preserved.contextOverrides,
                ContextBuilderOverrides(
                    useOverridePrompt: true,
                    overridePromptText: "live override"
                )
            )
            XCTAssertFalse(fixture.prompt.currentComposeTabs.contains {
                $0.id == fixture.identity.tabID
            })
        }

        func testManagerProjectionConflictLeavesPromptAndSidebarProjectionsUnchanged() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let successorID = UUID()
            let managerIndex = try XCTUnwrap(fixture.manager.workspaces.firstIndex {
                $0.id == fixture.workspaceA.id
            })
            let tabIndex = try XCTUnwrap(fixture.manager.workspaces[managerIndex].composeTabs.firstIndex {
                $0.id == fixture.identity.tabID
            })
            fixture.manager.workspaces[managerIndex].composeTabs[tabIndex].activeAgentSessionID = successorID
            let managerBefore = fixture.manager.workspaces[managerIndex]
            let promptTabsBefore = fixture.prompt.currentComposeTabs
            let promptActiveBefore = fixture.prompt.activeComposeTabID
            let sidebarBefore = fixture.prompt.sidebarWorkspaceSnapshot

            let outcome = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)

            XCTAssertEqual(outcome, .ownershipChanged)
            XCTAssertEqual(fixture.manager.workspaces[managerIndex], managerBefore)
            XCTAssertEqual(fixture.prompt.currentComposeTabs, promptTabsBefore)
            XCTAssertEqual(fixture.prompt.activeComposeTabID, promptActiveBefore)
            XCTAssertEqual(fixture.prompt.sidebarWorkspaceSnapshot, sidebarBefore)
        }

        func testCurrentProjectionAlreadyAbsentStillReconcilesMatchingSidebarSnapshot() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let currentTabs = [fixture.leftTab, fixture.rightTab]
            fixture.prompt.setCurrentComposeTabsForAgentAdmissionRecoveryTesting(
                currentTabs,
                activeComposeTabID: fixture.rightTab.id
            )
            XCTAssertTrue(fixture.prompt.sidebarWorkspaceSnapshot?.composeTabs.contains {
                $0.id == fixture.identity.tabID
            } == true)

            let outcome = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)

            guard case .recovered = outcome else {
                return XCTFail("Expected recovery, got \(outcome)")
            }
            XCTAssertEqual(fixture.prompt.currentComposeTabs, currentTabs)
            XCTAssertEqual(fixture.prompt.activeComposeTabID, fixture.rightTab.id)
            XCTAssertEqual(
                fixture.prompt.sidebarWorkspaceSnapshot?.composeTabs.map(\.id),
                currentTabs.map(\.id)
            )
        }

        func testRecoveryPreservesSuccessorIdentityWithoutMutation() async throws {
            let fixture = try await makeFixture()
            let initialValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let initial = try XCTUnwrap(initialValue)
            let successorID = UUID()
            var successor = fixture.workspaceA
            let tabIndex = try XCTUnwrap(successor.composeTabs.firstIndex {
                $0.id == fixture.identity.tabID
            })
            successor.composeTabs[tabIndex].activeAgentSessionID = successorID
            let replaced = try await fixture.client.replaceWorking(
                successor,
                fileURL: fixture.workspaceAURL,
                expectedWorkspaceRevision: initial.revisions.workingRevision
            )
            let saved = try await fixture.client.save(
                successor,
                fileURL: fixture.workspaceAURL,
                expectedWorkspaceRevision: replaced.after?.workingRevision,
                expectedContentDigest: replaced.resultingDigest
            )
            XCTAssertEqual(saved.disposition, .applied)
            let managerIndex = try XCTUnwrap(fixture.manager.workspaces.firstIndex {
                $0.id == successor.id
            })
            fixture.manager.workspaces[managerIndex] = successor
            let beforeValue = await fixture.client.canonicalWorkspaceSnapshot(successor.id)
            let before = try XCTUnwrap(beforeValue)
            let digestBefore = before.document.contentDigest

            let outcome = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)

            XCTAssertEqual(outcome, .ownershipChanged)
            let afterValue = await fixture.client.canonicalWorkspaceSnapshot(successor.id)
            let after = try XCTUnwrap(afterValue)
            XCTAssertEqual(after.document.contentDigest, digestBefore)
            let successorCanonical = try await canonicalModel(fixture)
            XCTAssertEqual(successorCanonical.composeTabs.first {
                $0.id == fixture.identity.tabID
            }?.activeAgentSessionID, successorID)
        }

        func testCanonicalWorkingRecoveryRetriesSaveOnlyAndReplayIsIdempotent() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            var hookCount = 0
            fixture.manager.setAgentAdmissionRecoveryWorkingCommitHandlerForTesting { _, _ in
                hookCount += 1
                return false
            }

            let partialOutcome = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)
            guard case let .retryablePartial(owned) = partialOutcome else {
                return XCTFail("Expected retryable working commit, got \(partialOutcome)")
            }
            XCTAssertEqual(hookCount, 1)
            let dirtyValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let dirty = try XCTUnwrap(dirtyValue)
            XCTAssertEqual(dirty.revisions.workingRevision, owned.revision)
            XCTAssertEqual(dirty.document.contentDigest, owned.digest)
            XCTAssertEqual(dirty.revisions.dirtyRevision, owned.revision)
            let diskBeforeRetry = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            XCTAssertTrue(diskBeforeRetry.composeTabs.contains { $0.id == fixture.identity.tabID })

            let repeatedPartial = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)
            XCTAssertEqual(repeatedPartial, .retryablePartial(owned))
            XCTAssertEqual(hookCount, 2)

            fixture.manager.setAgentAdmissionRecoveryWorkingCommitHandlerForTesting(nil)
            let recovered = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)
            switch recovered {
            case .recovered, .alreadyRecovered:
                break
            default:
                return XCTFail("Expected save-only convergence, got \(recovered)")
            }
            let cleanValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let clean = try XCTUnwrap(cleanValue)
            XCTAssertEqual(clean.revisions.workingRevision, owned.revision)
            XCTAssertEqual(clean.revisions.savedRevision, owned.revision)
            XCTAssertNil(clean.revisions.dirtyRevision)
            XCTAssertEqual(clean.document.contentDigest, owned.digest)

            let replay = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)
            guard case .alreadyRecovered = replay else {
                return XCTFail("Expected idempotent replay, got \(replay)")
            }
            let replayedValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let replayed = try XCTUnwrap(replayedValue)
            XCTAssertEqual(replayed.revisions, clean.revisions)
            XCTAssertEqual(replayed.document.contentDigest, clean.document.contentDigest)
        }

        func testPromptCancellationRetainsExactFenceAcrossBoundedRetryBackoff() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let persistenceFence = CancellationIgnoringReleaseFence()
            let retryFence = CancellationIgnoringReleaseFence()
            let recoveryCompleted = expectation(description: "retained recovery completed")
            let coordinatorBaseline = WorkspaceAgentAdmissionCoordinator.shared.snapshot()
            let sessionID = UUID()
            var admissionIdentity: AgentProvisionalAdmissionIdentity?
            var recoveryOutcome: AgentAdmissionRecoveryOutcome?
            var admissionCompleted = false
            var workingAttemptCount = 0
            fixture.prompt.setAgentAdmissionPersistenceReceiptHandlerForTesting { identity, receipt in
                admissionIdentity = identity
                guard case .saved = receipt.commitEvidence else {
                    XCTFail("Cancellation gate requires saved evidence: \(receipt.commitEvidence)")
                    return
                }
                await persistenceFence.enterAndWaitIgnoringCancellationUntilRelease()
            }
            fixture.prompt.setAgentAdmissionRecoveryCompletedHandlerForTesting { _, outcome in
                recoveryOutcome = outcome
                switch outcome {
                case .recovered, .alreadyRecovered, .localOnly, .ownershipChanged:
                    recoveryCompleted.fulfill()
                case .retryablePartial, .failed, .blockedManual:
                    break
                }
            }
            fixture.prompt.setAgentAdmissionRecoveryRetryHandlerForTesting { attempt, outcome in
                XCTAssertEqual(attempt, 0)
                guard case .retryablePartial = outcome else {
                    return XCTFail("Expected a retained exact fence, got \(outcome)")
                }
                await retryFence.enterAndWaitIgnoringCancellationUntilRelease()
            }
            fixture.manager.setAgentAdmissionRecoveryWorkingCommitHandlerForTesting { workspaceID, _ in
                XCTAssertEqual(workspaceID, fixture.workspaceA.id)
                workingAttemptCount += 1
                return workingAttemptCount > 1
            }

            let admissionTask = Task { @MainActor in
                defer { admissionCompleted = true }
                return try await fixture.prompt.createDurableBackgroundAgentSessionTab(
                    name: "Persisted admission awaiting recovery",
                    sessionID: sessionID,
                    expectedWorkspaceID: fixture.workspaceA.id,
                    lifecycleAuthority: AgentSessionLifecycleAuthority()
                )
            }
            await persistenceFence.waitUntilEntered()
            admissionTask.cancel()
            await persistenceFence.release()
            await retryFence.waitUntilEntered()

            guard let identity = admissionIdentity else {
                await retryFence.release()
                _ = try? await admissionTask.value
                return XCTFail("Expected the persistence receipt to capture an admission identity")
            }
            XCTAssertEqual(workingAttemptCount, 1)
            do {
                let result = try await admissionTask.value
                if case let .recoveryRequired(retainedIdentity, _, _, recovery) = result {
                    XCTAssertEqual(retainedIdentity, identity)
                    guard case .retryablePartial = recovery else {
                        await retryFence.release()
                        return XCTFail("Cancellation must retain the incomplete recovery evidence")
                    }
                } else {
                    XCTFail("Cancellation must return retained recovery evidence, never a provider-facing target")
                }
            } catch {
                XCTFail("Cancellation erased the retained recovery evidence: \(error)")
            }
            XCTAssertTrue(admissionCompleted)
            guard case .retryablePartial = recoveryOutcome else {
                await retryFence.release()
                return XCTFail("Expected retained recovery handoff, got \(String(describing: recoveryOutcome))")
            }
            XCTAssertEqual(
                WorkspaceAgentAdmissionCoordinator.shared.snapshot().retainedRecoveryCount,
                coordinatorBaseline.retainedRecoveryCount + 1
            )
            XCTAssertEqual(
                WorkspaceAgentAdmissionCoordinator.shared.activeCount(for: fixture.workspaceA.id),
                0,
                "The cancelled request must release its workspace lease before retained recovery retries."
            )

            let dirtySnapshotValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let dirtySnapshot = try XCTUnwrap(dirtySnapshotValue)
            XCTAssertNotNil(dirtySnapshot.revisions.dirtyRevision)
            let dirtyCanonical = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: dirtySnapshot.document.documentBytes,
                fileURL: dirtySnapshot.document.fileURL
            )
            XCTAssertFalse(dirtyCanonical.composeTabs.contains {
                $0.id == identity.tabID && $0.activeAgentSessionID == identity.sessionID
            })
            let diskBeforeSettlement = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            XCTAssertTrue(diskBeforeSettlement.composeTabs.contains {
                $0.id == identity.tabID && $0.activeAgentSessionID == identity.sessionID
            })

            let successorSessionID = UUID()
            let successor = ComposeTabState(
                id: identity.tabID,
                name: "Successor",
                activeAgentSessionID: successorSessionID,
                promptText: "preserve successor"
            )
            let workspaceIndex = try XCTUnwrap(fixture.manager.workspaces.firstIndex {
                $0.id == fixture.workspaceA.id
            })
            fixture.manager.workspaces[workspaceIndex].composeTabs.append(successor)
            fixture.manager.markWorkspaceDirty(workspaceID: fixture.workspaceA.id)
            fixture.prompt.setCurrentComposeTabsForAgentAdmissionRecoveryTesting(
                fixture.manager.workspaces[workspaceIndex].composeTabs,
                activeComposeTabID: fixture.manager.workspaces[workspaceIndex].activeComposeTabID
            )
            await fixture.manager.debugPublishWorkingDocumentToDomainAuthority(
                fixture.manager.workspaces[workspaceIndex]
            )
            let suppressedSave = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspaceA.id,
                source: WorkspaceSaveSource("promptRecoveryGap")
            )
            XCTAssertEqual(suppressedSave.normalizedFailureCategory, .durabilityUncertain)
            let stillOwnedValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let stillOwned = try XCTUnwrap(stillOwnedValue)
            XCTAssertEqual(stillOwned.revisions, dirtySnapshot.revisions)
            XCTAssertEqual(stillOwned.document.contentDigest, dirtySnapshot.document.contentDigest)

            await retryFence.release()
            await fulfillment(of: [recoveryCompleted], timeout: 5)

            switch recoveryOutcome {
            case .recovered, .alreadyRecovered:
                break
            default:
                XCTFail("Expected exact-fence recovery to settle, got \(String(describing: recoveryOutcome))")
            }
            XCTAssertEqual(workingAttemptCount, 2)
            XCTAssertEqual(
                WorkspaceAgentAdmissionCoordinator.shared.snapshot().retainedRecoveryCount,
                coordinatorBaseline.retainedRecoveryCount
            )
            let cleanSnapshotValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let cleanSnapshot = try XCTUnwrap(cleanSnapshotValue)
            XCTAssertNil(cleanSnapshot.revisions.dirtyRevision)
            let diskAfterSettlement = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            XCTAssertFalse(diskAfterSettlement.composeTabs.contains {
                $0.id == identity.tabID && $0.activeAgentSessionID == identity.sessionID
            })
            XCTAssertTrue(fixture.manager.workspaces[workspaceIndex].composeTabs.contains {
                $0.id == identity.tabID && $0.activeAgentSessionID == successorSessionID
            })
            XCTAssertTrue(fixture.prompt.currentComposeTabs.contains {
                $0.id == identity.tabID && $0.activeAgentSessionID == successorSessionID
            })

            await fixture.manager.debugPublishWorkingDocumentToDomainAuthority(
                fixture.manager.workspaces[workspaceIndex]
            )
            let successorSave = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspaceA.id,
                source: WorkspaceSaveSource("promptRecoverySuccessor")
            )
            XCTAssertTrue(successorSave.acceptedForLifecycleAdmission)
            let finalDisk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            XCTAssertTrue(finalDisk.composeTabs.contains {
                $0.id == identity.tabID && $0.activeAgentSessionID == successorSessionID
            })

            fixture.prompt.setAgentAdmissionPersistenceReceiptHandlerForTesting(nil)
            fixture.prompt.setAgentAdmissionRecoveryCompletedHandlerForTesting(nil)
            fixture.prompt.setAgentAdmissionRecoveryRetryHandlerForTesting(nil)
            fixture.manager.setAgentAdmissionRecoveryWorkingCommitHandlerForTesting(nil)
            let freshCanonical = try await withFreshRuntime(for: fixture) { client in
                let snapshotValue = await client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
                let snapshot = try XCTUnwrap(snapshotValue)
                return try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: snapshot.document.documentBytes,
                    fileURL: snapshot.document.fileURL
                )
            }
            XCTAssertTrue(freshCanonical.composeTabs.contains {
                $0.id == identity.tabID && $0.activeAgentSessionID == successorSessionID
            })
            XCTAssertFalse(freshCanonical.composeTabs.contains {
                $0.activeAgentSessionID == identity.sessionID
            })
        }

        func testNonRetryablePromptRecoveryRemainsBlockedUntilRepairedAuthoritySettles() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let persistenceFence = CancellationIgnoringReleaseFence()
            let recoveryCompleted = expectation(description: "non-retryable recovery blocked")
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let coordinatorBaseline = coordinator.snapshot()
            let failureCategory = WorkspacePersistenceFailureCategory.unrecoverableDocument
            var admissionIdentity: AgentProvisionalAdmissionIdentity?
            var recoveryOutcome: AgentAdmissionRecoveryOutcome?
            var retryAttemptCount = 0
            fixture.prompt.setAgentAdmissionPersistenceReceiptHandlerForTesting { identity, receipt in
                admissionIdentity = identity
                guard case .saved = receipt.commitEvidence else {
                    XCTFail("Cancellation gate requires saved evidence: \(receipt.commitEvidence)")
                    return
                }
                await persistenceFence.enterAndWaitIgnoringCancellationUntilRelease()
            }
            fixture.prompt.setAgentAdmissionRecoveryCompletedHandlerForTesting { _, outcome in
                recoveryOutcome = outcome
                guard case let .blockedManual(category) = outcome,
                      category == failureCategory
                else {
                    return XCTFail("Expected a typed blocked disposition, got \(outcome)")
                }
                recoveryCompleted.fulfill()
            }
            fixture.prompt.setAgentAdmissionRecoveryRetryHandlerForTesting { attempt, outcome in
                XCTAssertEqual(attempt, 0)
                guard case let .blockedManual(category) = outcome,
                      category == failureCategory
                else {
                    return XCTFail("Expected the retained blocked disposition, got \(outcome)")
                }
                retryAttemptCount += 1
            }
            fixture.manager.setAgentAdmissionRecoveryFailureCategoryHandlerForTesting { workspaceID in
                XCTAssertEqual(workspaceID, fixture.workspaceA.id)
                return failureCategory
            }

            let admissionTask = Task { @MainActor in
                try await fixture.prompt.createDurableBackgroundAgentSessionTab(
                    name: "Persisted admission with non-retryable recovery",
                    sessionID: UUID(),
                    expectedWorkspaceID: fixture.workspaceA.id,
                    lifecycleAuthority: AgentSessionLifecycleAuthority()
                )
            }
            await persistenceFence.waitUntilEntered()
            admissionTask.cancel()
            await persistenceFence.release()
            do {
                let result = try await admissionTask.value
                if case let .recoveryRequired(retainedIdentity, _, _, recovery) = result {
                    XCTAssertEqual(retainedIdentity, admissionIdentity)
                    XCTAssertEqual(recovery, .blockedManual(failureCategory))
                } else {
                    XCTFail("Cancellation must return retained recovery evidence, never a provider-facing target")
                }
            } catch {
                XCTFail("Cancellation erased the retained recovery evidence: \(error)")
            }
            await fulfillment(of: [recoveryCompleted], timeout: 5)
            guard let identity = admissionIdentity else {
                return XCTFail("Expected the persistence receipt to capture an admission identity")
            }
            XCTAssertEqual(recoveryOutcome, .blockedManual(failureCategory))
            XCTAssertEqual(coordinator.activeCount(for: fixture.workspaceA.id), 0)
            XCTAssertTrue(fixture.manager.debugAgentAdmissionRecoveryOwns(identity))
            XCTAssertTrue(coordinator.hasActiveProvisionalSession(
                workspaceID: identity.workspaceID,
                sessionID: identity.sessionID
            ))
            XCTAssertEqual(
                coordinator.snapshot().retainedRecoveryCount,
                coordinatorBaseline.retainedRecoveryCount + 1
            )

            let leasedSave = try await fixture.manager.withAgentSessionAdmission(
                workspaceID: fixture.workspaceA.id,
                admissionID: UUID(),
                kind: .freshTab
            ) {
                await fixture.manager.persistAgentAdmission(
                    identity,
                    source: WorkspaceSaveSource("agentSessionLifecycleLeasedSave")
                )
            }
            XCTAssertEqual(leasedSave.outcome.normalizedFailureCategory, .durabilityUncertain)
            XCTAssertEqual(
                retryAttemptCount,
                0,
                "A leased admission save must not re-enter the retained recovery lease."
            )
            XCTAssertEqual(coordinator.activeCount(for: fixture.workspaceA.id), 0)

            let blockedCanonicalSnapshotValue = await fixture.client.canonicalWorkspaceSnapshot(
                fixture.workspaceA.id
            )
            let blockedCanonicalSnapshot = try XCTUnwrap(blockedCanonicalSnapshotValue)
            let canonicalBytesBeforeDirectSave = blockedCanonicalSnapshot.document.documentBytes
            let canonicalRevisionsBeforeDirectSave = blockedCanonicalSnapshot.revisions
            let diskBeforeDirectSave = try Data(contentsOf: fixture.workspaceAURL)
            let directWorkspace = try XCTUnwrap(
                fixture.manager.workspace(withID: fixture.workspaceA.id)
            )
            let retryAttemptCountBeforeDirectSave = retryAttemptCount
            var directSaveRejected = false
            do {
                _ = try await fixture.manager.saveWorkspaceToFileAsync(
                    directWorkspace,
                    source: WorkspaceSaveSource("directRecoverySuppressed")
                )
            } catch {
                directSaveRejected = true
            }
            XCTAssertTrue(
                directSaveRejected,
                "A direct save must fail closed while admission recovery owns the workspace."
            )
            let afterDirectSaveValue = await fixture.client.canonicalWorkspaceSnapshot(
                fixture.workspaceA.id
            )
            let afterDirectSave = try XCTUnwrap(afterDirectSaveValue)
            XCTAssertEqual(afterDirectSave.document.documentBytes, canonicalBytesBeforeDirectSave)
            XCTAssertEqual(afterDirectSave.revisions, canonicalRevisionsBeforeDirectSave)
            XCTAssertEqual(try Data(contentsOf: fixture.workspaceAURL), diskBeforeDirectSave)
            XCTAssertEqual(retryAttemptCount, retryAttemptCountBeforeDirectSave)
            XCTAssertTrue(fixture.manager.debugAgentAdmissionRecoveryOwns(identity))
            XCTAssertEqual(coordinator.activeCount(for: fixture.workspaceA.id), 0)
            XCTAssertEqual(
                coordinator.snapshot().retainedRecoveryCount,
                coordinatorBaseline.retainedRecoveryCount + 1
            )

            fixture.prompt.setAgentAdmissionRecoveryCompletedHandlerForTesting(nil)
            fixture.manager.setAgentAdmissionRecoveryFailureCategoryHandlerForTesting(nil)
            let corruptBytes = Data("corrupt workspace document".utf8)
            try corruptBytes.write(to: fixture.workspaceAURL, options: .atomic)
            _ = await fixture.client.reloadExternalChanges()
            let readOnlySnapshotValue = await fixture.client.canonicalWorkspaceSnapshot(
                fixture.workspaceA.id
            )
            let readOnlySnapshot = try XCTUnwrap(readOnlySnapshotValue)
            guard case .degradedReadOnly = readOnlySnapshot.health else {
                return XCTFail(
                    "Expected the actual external-document health gate to become read-only."
                )
            }
            let suppressedSave = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspaceA.id,
                source: WorkspaceSaveSource("nonRetryableRecoverySuppressed")
            )
            XCTAssertEqual(suppressedSave.normalizedFailureCategory, .durabilityUncertain)
            XCTAssertEqual(retryAttemptCount, retryAttemptCountBeforeDirectSave)
            let afterReadOnlyPollValue = await fixture.client.canonicalWorkspaceSnapshot(
                fixture.workspaceA.id
            )
            let afterReadOnlyPoll = try XCTUnwrap(afterReadOnlyPollValue)
            XCTAssertEqual(afterReadOnlyPoll.document.documentBytes, canonicalBytesBeforeDirectSave)
            XCTAssertEqual(afterReadOnlyPoll.revisions, canonicalRevisionsBeforeDirectSave)
            XCTAssertEqual(try Data(contentsOf: fixture.workspaceAURL), corruptBytes)
            XCTAssertTrue(fixture.manager.debugAgentAdmissionRecoveryOwns(identity))
            XCTAssertEqual(coordinator.activeCount(for: fixture.workspaceA.id), 0)
            XCTAssertEqual(
                coordinator.snapshot().retainedRecoveryCount,
                coordinatorBaseline.retainedRecoveryCount + 1
            )

            try diskBeforeDirectSave.write(to: fixture.workspaceAURL, options: .atomic)
            _ = await fixture.client.reloadExternalChanges()
            let repairedSnapshotValue = await fixture.client.canonicalWorkspaceSnapshot(
                fixture.workspaceA.id
            )
            let repairedSnapshot = try XCTUnwrap(repairedSnapshotValue)
            guard repairedSnapshot.health.acceptsMutations else {
                return XCTFail(
                    "Expected repaired authority health to re-enter the retained-recovery eligibility gate."
                )
            }
            _ = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: repairedSnapshot.document.documentBytes,
                fileURL: repairedSnapshot.document.fileURL
            )
            let issueAfterRepair = await fixture.manager.domainAuthorityAdmissionIssue(
                for: fixture.workspaceA.id
            )
            XCTAssertNil(issueAfterRepair)
            XCTAssertEqual(retryAttemptCount, retryAttemptCountBeforeDirectSave + 1)
            XCTAssertFalse(fixture.manager.debugAgentAdmissionRecoveryOwns(identity))
            XCTAssertFalse(coordinator.hasActiveProvisionalSession(
                workspaceID: identity.workspaceID,
                sessionID: identity.sessionID
            ))
            XCTAssertEqual(
                coordinator.snapshot().retainedRecoveryCount,
                coordinatorBaseline.retainedRecoveryCount
            )
            let settledCanonical = try await canonicalModel(fixture)
            XCTAssertFalse(settledCanonical.composeTabs.contains {
                $0.id == identity.tabID && $0.activeAgentSessionID == identity.sessionID
            })
            let settledDisk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            XCTAssertFalse(settledDisk.composeTabs.contains {
                $0.id == identity.tabID && $0.activeAgentSessionID == identity.sessionID
            })

            fixture.prompt.setAgentAdmissionPersistenceReceiptHandlerForTesting(nil)
            fixture.prompt.setAgentAdmissionRecoveryRetryHandlerForTesting(nil)
        }

        func testRetainedPromptRecoveryExhaustionRemainsBlockedUntilDurableSettlement() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let persistenceFence = CancellationIgnoringReleaseFence()
            let retainedRecoveryCompleted = expectation(description: "retained recovery exhausted")
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let coordinatorBaseline = coordinator.snapshot()
            var admissionIdentity: AgentProvisionalAdmissionIdentity?
            var notificationCount = 0
            var recoveryAttemptCount = 0
            fixture.prompt.setAgentAdmissionPersistenceReceiptHandlerForTesting { identity, receipt in
                admissionIdentity = identity
                guard case .saved = receipt.commitEvidence else {
                    XCTFail("Cancellation gate requires saved evidence: \(receipt.commitEvidence)")
                    return
                }
                await persistenceFence.enterAndWaitIgnoringCancellationUntilRelease()
            }
            fixture.prompt.setAgentAdmissionRecoveryCompletedHandlerForTesting { _, outcome in
                switch outcome {
                case let .failed(category):
                    XCTAssertEqual(category, .persistenceFailure)
                    notificationCount += 1
                case let .blockedManual(category):
                    XCTAssertEqual(category, .persistenceFailure)
                    notificationCount += 1
                    if notificationCount == 2 {
                        retainedRecoveryCompleted.fulfill()
                    }
                case .recovered, .alreadyRecovered, .localOnly, .ownershipChanged, .retryablePartial:
                    XCTFail("Expected failed then blocked recovery, got \(outcome)")
                }
            }
            fixture.prompt.setAgentAdmissionRecoveryRetryHandlerForTesting { attempt, outcome in
                XCTAssertEqual(attempt, recoveryAttemptCount)
                guard case .failed(.persistenceFailure) = outcome else {
                    return XCTFail("Expected failed retained recovery, got \(outcome)")
                }
                recoveryAttemptCount += 1
            }
            fixture.manager.setAgentAdmissionRecoveryReplacementPreparationHandlerForTesting { _ in false }

            let admissionTask = Task { @MainActor in
                try await fixture.prompt.createDurableBackgroundAgentSessionTab(
                    name: "Persisted admission with exhausted recovery",
                    sessionID: UUID(),
                    expectedWorkspaceID: fixture.workspaceA.id,
                    lifecycleAuthority: AgentSessionLifecycleAuthority()
                )
            }
            await persistenceFence.waitUntilEntered()
            admissionTask.cancel()
            await persistenceFence.release()
            do {
                let result = try await admissionTask.value
                if case let .recoveryRequired(retainedIdentity, _, _, recovery) = result {
                    XCTAssertEqual(retainedIdentity, admissionIdentity)
                    XCTAssertEqual(recovery, .failed(.persistenceFailure))
                } else {
                    XCTFail("Cancellation must return retained recovery evidence, never a provider-facing target")
                }
            } catch {
                XCTFail("Cancellation erased the retained recovery evidence: \(error)")
            }
            await fulfillment(of: [retainedRecoveryCompleted], timeout: 5)
            guard let identity = admissionIdentity else {
                return XCTFail("Expected the persistence receipt to capture an admission identity")
            }
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(5))
            let expectedBlockedState: AgentAdmissionRetainedRecoveryState? =
                .blockedManual(.persistenceFailure)
            while coordinator.retainedRecoveryState(recoveryID: identity.recoveryID)
                != expectedBlockedState
            {
                guard clock.now < deadline else {
                    return XCTFail("Retained recovery did not preserve its blocked disposition after exhaustion.")
                }
                await Task.yield()
            }
            XCTAssertEqual(recoveryAttemptCount, 4)
            XCTAssertEqual(coordinator.activeCount(for: fixture.workspaceA.id), 0)
            XCTAssertTrue(fixture.manager.debugAgentAdmissionRecoveryOwns(identity))
            XCTAssertTrue(coordinator.hasActiveProvisionalSession(
                workspaceID: identity.workspaceID,
                sessionID: identity.sessionID
            ))
            XCTAssertEqual(
                coordinator.snapshot().retainedRecoveryCount,
                coordinatorBaseline.retainedRecoveryCount + 1
            )
            recoveryAttemptCount = 0

            let blockedCanonical = try await canonicalModel(fixture)
            XCTAssertTrue(blockedCanonical.composeTabs.contains {
                $0.id == identity.tabID && $0.activeAgentSessionID == identity.sessionID
            })
            let blockedDisk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            XCTAssertTrue(blockedDisk.composeTabs.contains {
                $0.id == identity.tabID && $0.activeAgentSessionID == identity.sessionID
            })
            fixture.prompt.setAgentAdmissionRecoveryCompletedHandlerForTesting(nil)
            let suppressedSave = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspaceA.id,
                source: WorkspaceSaveSource("retainedRecoveryExhaustionSuppressed")
            )
            XCTAssertEqual(suppressedSave.normalizedFailureCategory, .durabilityUncertain)
            XCTAssertEqual(recoveryAttemptCount, 4)

            fixture.manager.setAgentAdmissionRecoveryReplacementPreparationHandlerForTesting(nil)
            fixture.prompt.setAgentAdmissionRecoveryRetryHandlerForTesting(nil)
            let issueAfterRepair = await fixture.manager.domainAuthorityAdmissionIssue(
                for: fixture.workspaceA.id
            )
            XCTAssertNil(issueAfterRepair)
            XCTAssertFalse(fixture.manager.debugAgentAdmissionRecoveryOwns(identity))
            XCTAssertFalse(coordinator.hasActiveProvisionalSession(
                workspaceID: identity.workspaceID,
                sessionID: identity.sessionID
            ))
            XCTAssertEqual(
                coordinator.snapshot().retainedRecoveryCount,
                coordinatorBaseline.retainedRecoveryCount
            )
            let settledCanonical = try await canonicalModel(fixture)
            XCTAssertFalse(settledCanonical.composeTabs.contains {
                $0.id == identity.tabID && $0.activeAgentSessionID == identity.sessionID
            })
            let settledDisk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            XCTAssertFalse(settledDisk.composeTabs.contains {
                $0.id == identity.tabID && $0.activeAgentSessionID == identity.sessionID
            })
        }

        func testLostCommitResponseConvergesThroughCanonicalReread() async throws {
            for isReplacement in [false, true] {
                let label = isReplacement ? "replacement" : "save"
                let fixture = try await makeFixture()
                fixture.manager.activeWorkspace = fixture.workspaceA
                fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
                var droppedResponseCount = 0
                let handler: @MainActor (UUID, DomainCommandOutcome) async -> Bool = { workspaceID, outcome in
                    XCTAssertEqual(workspaceID, fixture.workspaceA.id, label)
                    XCTAssertTrue(
                        outcome.disposition == .applied
                            || outcome.disposition == .unchanged
                            || outcome.disposition == .deduplicated,
                        label
                    )
                    droppedResponseCount += 1
                    return false
                }
                if isReplacement {
                    fixture.manager.setAgentAdmissionRecoveryReplacementResponseHandlerForTesting(handler)
                } else {
                    fixture.manager.setAgentAdmissionRecoverySaveResponseHandlerForTesting(handler)
                }

                let outcome = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)

                guard case .recovered = outcome else {
                    XCTFail("Expected canonical re-read convergence (\(label)), got \(outcome)")
                    continue
                }
                XCTAssertEqual(droppedResponseCount, 1, label)
                let snapshotValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
                let snapshot = try XCTUnwrap(snapshotValue, label)
                XCTAssertNil(snapshot.revisions.dirtyRevision, label)
                let canonical = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: snapshot.document.documentBytes,
                    fileURL: snapshot.document.fileURL
                )
                XCTAssertFalse(canonical.composeTabs.contains { $0.id == fixture.identity.tabID }, label)
                let baseline = fixture.manager.debugDomainAuthorityBaseline(for: fixture.workspaceA.id)
                XCTAssertEqual(baseline.revisions, snapshot.revisions, label)
                XCTAssertEqual(baseline.digest, snapshot.document.contentDigest, label)
                if !isReplacement {
                    let disk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                        at: fixture.workspaceAURL,
                        scheduleNormalizationWriteback: false
                    )
                    XCTAssertFalse(disk.composeTabs.contains { $0.id == fixture.identity.tabID }, label)
                }
            }
        }

        func testReleasedOwnershipDuringPreparationCannotRemoveProvisionalTab() async throws {
            let fixture = try await makeFixture()
            let manager = fixture.manager
            let identity = fixture.identity
            let before = try XCTUnwrap(manager.workspace(withID: identity.workspaceID))
            let initial = await fixture.client.canonicalWorkspaceSnapshot(identity.workspaceID)
            let original = try XCTUnwrap(initial)
            let disk = try Data(contentsOf: fixture.workspaceAURL)
            var released = false
            manager.setAgentAdmissionRecoveryReplacementPreparationHandlerForTesting { id in
                XCTAssertEqual(id, identity.workspaceID)
                manager.finishProvisionalAgentAdmissionRecovery(identity)
                released = true
                return true
            }
            defer { manager.setAgentAdmissionRecoveryReplacementPreparationHandlerForTesting(nil) }

            let result = await manager.recoverProvisionalAgentAdmission(identity)

            XCTAssertTrue(released)
            XCTAssertEqual(result, .ownershipChanged)
            XCTAssertEqual(manager.workspace(withID: identity.workspaceID), before)
            let after = await fixture.client.canonicalWorkspaceSnapshot(identity.workspaceID)
            XCTAssertEqual(after?.revisions, original.revisions)
            XCTAssertEqual(after?.document.contentDigest, original.document.contentDigest)
            XCTAssertEqual(try Data(contentsOf: fixture.workspaceAURL), disk)
        }

        func testReplacementPreparationFailureLeavesEveryProjectionAndCanonicalStateUnchanged() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let managerBefore = fixture.manager.workspace(withID: fixture.workspaceA.id)
            let promptTabsBefore = fixture.prompt.currentComposeTabs
            let promptActiveBefore = fixture.prompt.activeComposeTabID
            let sidebarBefore = fixture.prompt.sidebarWorkspaceSnapshot
            let canonicalBeforeValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let canonicalBefore = try XCTUnwrap(canonicalBeforeValue)
            let diskBefore = try Data(contentsOf: fixture.workspaceAURL)
            fixture.manager.setAgentAdmissionRecoveryReplacementPreparationHandlerForTesting { workspaceID in
                XCTAssertEqual(workspaceID, fixture.workspaceA.id)
                return false
            }

            let outcome = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)

            XCTAssertEqual(outcome, .failed(.persistenceFailure))
            XCTAssertEqual(fixture.manager.workspace(withID: fixture.workspaceA.id), managerBefore)
            XCTAssertEqual(fixture.prompt.currentComposeTabs, promptTabsBefore)
            XCTAssertEqual(fixture.prompt.activeComposeTabID, promptActiveBefore)
            XCTAssertEqual(fixture.prompt.sidebarWorkspaceSnapshot, sidebarBefore)
            let canonicalAfterValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let canonicalAfter = try XCTUnwrap(canonicalAfterValue)
            XCTAssertEqual(canonicalAfter.revisions, canonicalBefore.revisions)
            XCTAssertEqual(canonicalAfter.document.contentDigest, canonicalBefore.document.contentDigest)
            XCTAssertEqual(try Data(contentsOf: fixture.workspaceAURL), diskBefore)
        }

        func testUnavailablePostReplacementRereadRetainsAnticipatedFenceThenConverges() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let initialValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let initial = try XCTUnwrap(initialValue)
            var canonicalReadCount = 0
            fixture.manager.setAgentAdmissionRecoveryPostReplacementCanonicalReadHandlerForTesting { workspaceID in
                XCTAssertEqual(workspaceID, fixture.workspaceA.id)
                canonicalReadCount += 1
                return false
            }

            let partial = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)

            guard case let .retryablePartial(anticipated) = partial else {
                return XCTFail("Expected anticipated retry fence, got \(partial)")
            }
            XCTAssertEqual(anticipated.revision, initial.revisions.workingRevision &+ 1)
            XCTAssertEqual(canonicalReadCount, 1)
            let committedValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let committed = try XCTUnwrap(committedValue)
            XCTAssertEqual(committed.revisions.workingRevision, anticipated.revision)
            XCTAssertEqual(committed.document.contentDigest, anticipated.digest)
            XCTAssertEqual(committed.revisions.dirtyRevision, anticipated.revision)

            fixture.manager.setAgentAdmissionRecoveryPostReplacementCanonicalReadHandlerForTesting(nil)
            let retry = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)

            guard case .recovered = retry else {
                return XCTFail("Expected fenced save-only convergence, got \(retry)")
            }
            let finalValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let final = try XCTUnwrap(finalValue)
            XCTAssertEqual(final.revisions.workingRevision, anticipated.revision)
            XCTAssertEqual(final.revisions.savedRevision, anticipated.revision)
            XCTAssertNil(final.revisions.dirtyRevision)
            XCTAssertEqual(final.document.contentDigest, anticipated.digest)
        }

        func testReturnedReplacementNoncommitRetainsAnticipatedFenceThenRetriesOnce() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let initialValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let initial = try XCTUnwrap(initialValue)
            var dispatchCount = 0
            fixture.manager.setAgentAdmissionRecoveryReplacementDispatchHandlerForTesting { workspaceID, revision in
                XCTAssertEqual(workspaceID, fixture.workspaceA.id)
                XCTAssertEqual(revision, initial.revisions.workingRevision)
                dispatchCount += 1
                guard dispatchCount == 1 else { return nil }
                return DomainCommandOutcome(
                    operationID: UUID(),
                    disposition: .failed,
                    before: initial.revisions,
                    after: initial.revisions,
                    catalogRevision: 0,
                    resultingDigest: initial.document.contentDigest,
                    errorCode: .lockTimedOut,
                    diagnostic: "deterministic noncommit"
                )
            }

            let partial = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)

            guard case let .retryablePartial(anticipated) = partial else {
                return XCTFail("Expected anticipated retry fence, got \(partial)")
            }
            XCTAssertEqual(anticipated.revision, initial.revisions.workingRevision &+ 1)
            XCTAssertEqual(dispatchCount, 1)
            let unchangedValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let unchanged = try XCTUnwrap(unchangedValue)
            XCTAssertEqual(unchanged.revisions, initial.revisions)
            XCTAssertEqual(unchanged.document.contentDigest, initial.document.contentDigest)
            let unchangedModel = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: unchanged.document.documentBytes,
                fileURL: unchanged.document.fileURL
            )
            XCTAssertTrue(unchangedModel.composeTabs.contains {
                $0.id == fixture.identity.tabID
                    && $0.activeAgentSessionID == fixture.identity.sessionID
            })

            let retry = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)

            guard case .recovered = retry else {
                return XCTFail("Expected bounded replacement retry to converge, got \(retry)")
            }
            XCTAssertEqual(dispatchCount, 2)
            let finalValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let final = try XCTUnwrap(finalValue)
            XCTAssertEqual(final.revisions.workingRevision, anticipated.revision)
            XCTAssertEqual(final.revisions.savedRevision, anticipated.revision)
            XCTAssertNil(final.revisions.dirtyRevision)
            XCTAssertEqual(final.document.contentDigest, anticipated.digest)
        }

        func testCASConflictReconcilesDurableSuccessorBeforeOrdinarySave() async throws {
            for isReplacement in [true, false] {
                let label = isReplacement ? "replacement" : "save"
                let fixture = try await makeFixture()
                fixture.manager.activeWorkspace = fixture.workspaceA
                fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
                let competitor = try await makeCompetingClient(fixture)
                let successorSessionID = UUID()
                var competingCommitError: Error?
                var intercepted = false
                if isReplacement {
                    fixture.manager.setAgentAdmissionRecoveryReplacementDispatchHandlerForTesting { workspaceID, _ in
                        XCTAssertEqual(workspaceID, fixture.workspaceA.id, label)
                        intercepted = true
                        do {
                            _ = try await self.commitCanonicalSuccessor(
                                client: competitor,
                                fixture: fixture,
                                sessionID: successorSessionID,
                                marker: "\(label) CAS successor"
                            )
                        } catch {
                            competingCommitError = error
                        }
                        return nil
                    }
                } else {
                    fixture.manager.setAgentAdmissionRecoveryWorkingCommitHandlerForTesting { workspaceID, owned in
                        XCTAssertEqual(workspaceID, fixture.workspaceA.id, label)
                        intercepted = true
                        do {
                            let successor = try await self.commitCanonicalSuccessor(
                                client: competitor,
                                fixture: fixture,
                                sessionID: successorSessionID,
                                marker: "\(label) CAS successor"
                            )
                            XCTAssertGreaterThan(successor.revisions.workingRevision, owned.revision, label)
                        } catch {
                            competingCommitError = error
                        }
                        return true
                    }
                }

                let outcome = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)

                XCTAssertNil(competingCommitError, label)
                XCTAssertTrue(intercepted, label)
                XCTAssertEqual(outcome, .ownershipChanged, label)
                try assertSuccessorProjection(
                    fixture,
                    sessionID: successorSessionID,
                    marker: "\(label) CAS successor"
                )
                try await publishOrdinarySuccessorEdit(
                    fixture,
                    successorSessionID: successorSessionID,
                    marker: "ordinary save after \(label) conflict"
                )
            }
        }

        func testRecoveryUsesDeterministicReplacementWhenProvisionalTabIsOnlyTab() async throws {
            let fixture = try await makeFixture()
            let initialValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let initial = try XCTUnwrap(initialValue)
            let provisional = try XCTUnwrap(fixture.workspaceA.composeTabs.first {
                $0.id == fixture.identity.tabID
            })
            var singleTabWorkspace = fixture.workspaceA
            singleTabWorkspace.composeTabs = [provisional]
            singleTabWorkspace.activeComposeTabID = provisional.id
            let working = try await fixture.client.replaceWorking(
                singleTabWorkspace,
                fileURL: fixture.workspaceAURL,
                expectedWorkspaceRevision: initial.revisions.workingRevision
            )
            _ = try await fixture.client.save(
                singleTabWorkspace,
                fileURL: fixture.workspaceAURL,
                expectedWorkspaceRevision: working.after?.workingRevision,
                expectedContentDigest: working.resultingDigest
            )
            let managerIndex = try XCTUnwrap(fixture.manager.workspaces.firstIndex {
                $0.id == fixture.workspaceA.id
            })
            fixture.manager.workspaces[managerIndex] = singleTabWorkspace
            fixture.manager.activeWorkspace = singleTabWorkspace
            fixture.prompt.loadComposeTabsFromWorkspace(singleTabWorkspace)

            let outcome = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)
            guard case .recovered = outcome else {
                return XCTFail("Expected recovery, got \(outcome)")
            }

            let canonical = try await canonicalModel(fixture)
            XCTAssertEqual(canonical.composeTabs.map(\.id), [fixture.identity.replacementTabID])
            XCTAssertEqual(canonical.activeComposeTabID, fixture.identity.replacementTabID)
            XCTAssertNil(canonical.composeTabs.first?.activeAgentSessionID)
        }

        func testFinalManagerReconciliationPreservesConcurrentLocalEdit() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            fixture.manager.setAgentAdmissionRecoveryWorkingCommitHandlerForTesting { workspaceID, _ in
                if let index = fixture.manager.workspaces.firstIndex(where: {
                    $0.id == workspaceID
                }) {
                    fixture.manager.workspaces[index].lastSearchQuery = "concurrent local edit"
                    fixture.manager.markWorkspaceDirty(workspaceID: workspaceID)
                }
                return true
            }

            let outcome = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)
            guard case .recovered = outcome else {
                return XCTFail("Expected recovery, got \(outcome)")
            }

            let managerWorkspace = try XCTUnwrap(
                fixture.manager.workspace(withID: fixture.workspaceA.id)
            )
            XCTAssertEqual(managerWorkspace.lastSearchQuery, "concurrent local edit")
            XCTAssertFalse(managerWorkspace.composeTabs.contains { $0.id == fixture.identity.tabID })
            XCTAssertNotEqual(
                fixture.manager.debugLastSavedVersionForWorkspace(fixture.workspaceA.id),
                fixture.manager.debugStateVersionForWorkspace(fixture.workspaceA.id)
            )
        }

        func testRetryablePartialRetainsOwnershipUntilExplicitTerminalFailure() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            fixture.manager.setAgentAdmissionRecoveryWorkingCommitHandlerForTesting { _, _ in false }
            let partial = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)
            guard case let .retryablePartial(owned) = partial else {
                return XCTFail("Expected retryable partial, got \(partial)")
            }
            fixture.manager.setAgentAdmissionRecoveryWorkingCommitHandlerForTesting(nil)
            let workspaceIndex = try XCTUnwrap(fixture.manager.workspaces.firstIndex {
                $0.id == fixture.workspaceA.id
            })
            fixture.manager.workspaces[workspaceIndex].lastSearchQuery = "legitimate later edit"
            fixture.manager.markWorkspaceDirty(workspaceID: fixture.workspaceA.id)

            await fixture.manager.debugPublishWorkingDocumentToDomainAuthority(
                fixture.manager.workspaces[workspaceIndex]
            )
            let suppressedWorkingValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let suppressedWorking = try XCTUnwrap(suppressedWorkingValue)
            XCTAssertEqual(suppressedWorking.revisions.workingRevision, owned.revision)
            XCTAssertEqual(suppressedWorking.document.contentDigest, owned.digest)
            let suppressedSave = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspaceA.id,
                source: WorkspaceSaveSource("recoveryPartialSuppressed")
            )
            XCTAssertEqual(suppressedSave.normalizedFailureCategory, .durabilityUncertain)

            fixture.manager.finishProvisionalAgentAdmissionRecovery(fixture.identity)
            await fixture.manager.debugPublishWorkingDocumentToDomainAuthority(
                fixture.manager.workspaces[workspaceIndex]
            )
            let working = try await canonicalModel(fixture)
            XCTAssertEqual(working.lastSearchQuery, "legitimate later edit")
            let saved = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspaceA.id,
                source: WorkspaceSaveSource("recoveryPartialSuccessor")
            )
            XCTAssertTrue(saved.acceptedForLifecycleAdmission)
            let disk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            XCTAssertEqual(disk.lastSearchQuery, "legitimate later edit")
        }

        func testSupersededRetryFenceCannotSaveNewerWorkingRevision() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            fixture.manager.setAgentAdmissionRecoveryWorkingCommitHandlerForTesting { _, _ in false }
            let partial = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)
            guard case .retryablePartial = partial else {
                return XCTFail("Expected retryable partial, got \(partial)")
            }
            fixture.manager.setAgentAdmissionRecoveryWorkingCommitHandlerForTesting(nil)
            fixture.manager.finishProvisionalAgentAdmissionRecovery(fixture.identity)
            let workspaceIndex = try XCTUnwrap(fixture.manager.workspaces.firstIndex {
                $0.id == fixture.workspaceA.id
            })
            fixture.manager.workspaces[workspaceIndex].lastSearchQuery = "newer working revision"
            fixture.manager.markWorkspaceDirty(workspaceID: fixture.workspaceA.id)
            await fixture.manager.debugPublishWorkingDocumentToDomainAuthority(
                fixture.manager.workspaces[workspaceIndex]
            )
            let newerValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let newer = try XCTUnwrap(newerValue)
            XCTAssertNotNil(newer.revisions.dirtyRevision)

            let retry = await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)

            XCTAssertEqual(retry, .ownershipChanged)
            let afterValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let after = try XCTUnwrap(afterValue)
            XCTAssertEqual(after.revisions, newer.revisions)
            XCTAssertEqual(after.document.contentDigest, newer.document.contentDigest)
            let canonical = try await canonicalModel(fixture)
            XCTAssertEqual(canonical.lastSearchQuery, "newer working revision")
        }

        func testLegacyRecoveryPersistsDurableProjectionAndFencesWorkspaceIdentity() async throws {
            let sessionID = UUID()
            let provisional = ComposeTabState(activeAgentSessionID: sessionID)
            let workspace = WorkspaceModel(
                name: "Legacy durable recovery",
                repoPaths: ["/tmp/legacy-durable"],
                lastSearchQuery: "memory value",
                composeTabs: [provisional],
                activeComposeTabID: provisional.id
            )
            let fileURL = try writeWorkspace(workspace)
            try writeIndex([workspace])
            let (manager, prompt) = makeManager(client: nil)
            await manager.awaitInitialized()
            manager.activeWorkspace = workspace
            prompt.loadComposeTabsFromWorkspace(workspace)
            var durableNewer = workspace
            durableNewer.lastSearchQuery = "durable newer value"
            let durableBytes = try JSONEncoder().encode(durableNewer)
            try durableBytes.write(to: fileURL, options: .atomic)
            let identity = AgentProvisionalAdmissionIdentity(
                recoveryID: UUID(),
                workspaceID: workspace.id,
                tabID: provisional.id,
                sessionID: sessionID,
                replacementTabID: UUID()
            )

            let recovered = await manager.recoverProvisionalAgentAdmission(identity)

            guard case .recovered = recovered else {
                return XCTFail("Expected legacy recovery, got \(recovered)")
            }
            let recoveredDisk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fileURL,
                scheduleNormalizationWriteback: false
            )
            XCTAssertEqual(recoveredDisk.lastSearchQuery, "durable newer value")
            XCTAssertFalse(recoveredDisk.composeTabs.contains { $0.id == provisional.id })
            XCTAssertEqual(
                manager.workspace(withID: workspace.id)?.lastSearchQuery,
                "durable newer value"
            )

            let foreign = WorkspaceModel(
                id: UUID(),
                name: durableNewer.name,
                repoPaths: durableNewer.repoPaths,
                lastSearchQuery: durableNewer.lastSearchQuery,
                composeTabs: [provisional],
                activeComposeTabID: provisional.id
            )
            let foreignBytes = try JSONEncoder().encode(foreign)
            try foreignBytes.write(to: fileURL, options: .atomic)
            let foreignOutcome = await manager.recoverProvisionalAgentAdmission(
                AgentProvisionalAdmissionIdentity(
                    recoveryID: UUID(),
                    workspaceID: workspace.id,
                    tabID: provisional.id,
                    sessionID: sessionID,
                    replacementTabID: UUID()
                )
            )
            XCTAssertEqual(foreignOutcome, .ownershipChanged)
            XCTAssertEqual(try Data(contentsOf: fileURL), foreignBytes)
        }

        func testLegacyRecoveryFailsClosedWhenPersistedWorkspaceCannotBeDecoded() async throws {
            let sessionID = UUID()
            let provisional = ComposeTabState(activeAgentSessionID: sessionID)
            let workspace = WorkspaceModel(
                name: "Legacy corrupt recovery",
                repoPaths: ["/tmp/legacy-recovery"],
                composeTabs: [provisional],
                activeComposeTabID: provisional.id
            )
            let fileURL = try writeWorkspace(workspace)
            try writeIndex([workspace])
            let (manager, prompt) = makeManager(client: nil)
            await manager.awaitInitialized()
            manager.activeWorkspace = workspace
            prompt.loadComposeTabsFromWorkspace(workspace)
            let corrupt = Data("{not-json".utf8)
            try corrupt.write(to: fileURL, options: .atomic)
            let identity = AgentProvisionalAdmissionIdentity(
                recoveryID: UUID(),
                workspaceID: workspace.id,
                tabID: provisional.id,
                sessionID: sessionID,
                replacementTabID: UUID()
            )

            let outcome = await manager.recoverProvisionalAgentAdmission(identity)

            XCTAssertEqual(outcome, .failed(.unrecoverableDocument))
            manager.finishProvisionalAgentAdmissionRecovery(identity)
            XCTAssertEqual(try Data(contentsOf: fileURL), corrupt)
            XCTAssertTrue(manager.workspace(withID: workspace.id)?.composeTabs.contains {
                $0.id == provisional.id && $0.activeAgentSessionID == sessionID
            } == true)
        }

        func testLegacyRecoveryWriteFailureLeavesInMemoryProjectionUnchanged() async throws {
            let sessionID = UUID()
            let provisional = ComposeTabState(activeAgentSessionID: sessionID)
            let workspace = WorkspaceModel(
                name: "Legacy failed durable recovery",
                repoPaths: ["/tmp/legacy-recovery-write-failure"],
                composeTabs: [provisional],
                activeComposeTabID: provisional.id
            )
            let fileURL = try writeWorkspace(workspace)
            try writeIndex([workspace])
            let (manager, prompt) = makeManager(client: nil)
            await manager.awaitInitialized()
            manager.activeWorkspace = workspace
            prompt.loadComposeTabsFromWorkspace(workspace)
            let managerBefore = manager.workspace(withID: workspace.id)
            let promptTabsBefore = prompt.currentComposeTabs
            let promptActiveBefore = prompt.activeComposeTabID
            let sidebarBefore = prompt.sidebarWorkspaceSnapshot
            let identity = AgentProvisionalAdmissionIdentity(
                recoveryID: UUID(),
                workspaceID: workspace.id,
                tabID: provisional.id,
                sessionID: sessionID,
                replacementTabID: UUID()
            )
            await WorkspaceDiskWriterComposition.processWriter.setAtomicWriteGateForTesting {
                try? FileManager.default.removeItem(at: fileURL)
                try? FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: true)
            }

            let outcome = await manager.recoverProvisionalAgentAdmission(identity)
            await WorkspaceDiskWriterComposition.processWriter.setAtomicWriteGateForTesting(nil)

            XCTAssertEqual(outcome, .failed(.durabilityUncertain))
            XCTAssertEqual(manager.workspace(withID: workspace.id), managerBefore)
            XCTAssertEqual(prompt.currentComposeTabs, promptTabsBefore)
            XCTAssertEqual(prompt.activeComposeTabID, promptActiveBefore)
            XCTAssertEqual(prompt.sidebarWorkspaceSnapshot, sidebarBefore)
        }

        func testConcurrentRecoveryCallersCoalesceOneCanonicalMutation() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let gate = RecoveryCoalescingGate()
            var hookCount = 0
            fixture.manager.setAgentAdmissionRecoveryWorkingCommitHandlerForTesting { _, _ in
                hookCount += 1
                await gate.suspendFirstCaller()
                return true
            }
            fixture.manager.setAgentAdmissionRecoveryDidCoalesceHandlerForTesting { identity in
                XCTAssertEqual(identity, fixture.identity)
                await gate.observeCoalescedCaller()
            }

            let first = Task { @MainActor in
                await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)
            }
            await gate.waitUntilFirstCallerIsSuspended()
            let second = Task { @MainActor in
                await fixture.manager.recoverProvisionalAgentAdmission(fixture.identity)
            }
            await gate.waitUntilCoalescedCallerIsObserved()
            await gate.releaseFirstCaller()
            let outcomes = await [first.value, second.value]

            XCTAssertEqual(outcomes[0], outcomes[1])
            XCTAssertEqual(hookCount, 1)
            let finalSnapshot = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            XCTAssertNil(finalSnapshot?.revisions.dirtyRevision)
        }

        func testFrozenBoundAndExactSelectorsRejectBindingDriftWithoutRebinding() async throws {
            let beforeHydration = try await makeFixture()
            beforeHydration.manager.activeWorkspace = beforeHydration.workspaceA
            beforeHydration.prompt.loadComposeTabsFromWorkspace(beforeHydration.workspaceA)
            let boundViewModel = makeAgentModeViewModel(for: beforeHydration)
            let boundSession = boundViewModel.session(for: beforeHydration.identity.tabID)
            let boundIndexEntry = upsertIndexEntry(
                beforeHydration.identity.sessionID,
                tabID: beforeHydration.identity.tabID,
                in: boundViewModel
            )
            var authorityHookRan = false
            boundViewModel.test_setAfterMCPSessionTargetDiscardRetired { sessionID in
                guard sessionID == beforeHydration.identity.sessionID else { return }
                authorityHookRan = true
                _ = boundViewModel.test_installPersistentSessionBinding(
                    sessionID: nil,
                    on: boundSession,
                    compareAndSetInWorkspaceID: beforeHydration.workspaceA.id
                )
            }

            do {
                _ = try await boundViewModel.mcpResolveOrCreateSessionTarget(
                    tabID: beforeHydration.identity.tabID,
                    sessionID: nil,
                    createIfNeeded: true,
                    sessionName: nil,
                    expectedWorkspaceID: beforeHydration.workspaceA.id
                )
                XCTFail("A bound-tab selector must reject binding drift after authority acquisition.")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("selector was frozen"), error.localizedDescription)
            }
            XCTAssertTrue(authorityHookRan)
            XCTAssertNil(boundSession.activeAgentSessionID)
            XCTAssertNil(beforeHydration.manager.activeAgentSessionID(
                forTabID: beforeHydration.identity.tabID,
                inWorkspaceID: beforeHydration.workspaceA.id
            ))
            XCTAssertEqual(
                boundViewModel.test_ownerValidatedSessionIndex[beforeHydration.identity.sessionID],
                boundIndexEntry,
                "Frozen selector rejection must not rewrite the stale index fallback."
            )
            boundViewModel.test_setAfterMCPSessionTargetDiscardRetired(nil)

            let afterHydration = try await makeFixture()
            afterHydration.manager.activeWorkspace = afterHydration.workspaceA
            afterHydration.prompt.loadComposeTabsFromWorkspace(afterHydration.workspaceA)
            let exactViewModel = makeAgentModeViewModel(for: afterHydration)
            let exactSession = exactViewModel.session(for: afterHydration.identity.tabID)
            let exactIndexEntry = upsertIndexEntry(
                afterHydration.identity.sessionID,
                tabID: afterHydration.identity.tabID,
                in: exactViewModel
            )
            var hydrationHookRan = false
            exactViewModel.test_setAfterExplicitTabSessionReady {
                hydrationHookRan = true
                _ = exactViewModel.test_installPersistentSessionBinding(
                    sessionID: nil,
                    on: exactSession,
                    compareAndSetInWorkspaceID: afterHydration.workspaceA.id
                )
            }

            do {
                _ = try await exactViewModel.mcpResolveOrCreateSessionTarget(
                    tabID: afterHydration.identity.tabID,
                    sessionID: afterHydration.identity.sessionID,
                    createIfNeeded: false,
                    sessionName: nil,
                    expectedWorkspaceID: afterHydration.workspaceA.id
                )
                XCTFail("An exact selector must reject binding drift after hydration.")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("selector was frozen"), error.localizedDescription)
            }
            XCTAssertTrue(hydrationHookRan)
            XCTAssertNil(exactSession.activeAgentSessionID)
            XCTAssertNil(afterHydration.manager.activeAgentSessionID(
                forTabID: afterHydration.identity.tabID,
                inWorkspaceID: afterHydration.workspaceA.id
            ))
            XCTAssertEqual(
                exactViewModel.test_ownerValidatedSessionIndex[afterHydration.identity.sessionID],
                exactIndexEntry,
                "Exact selector rejection must not use the index to recreate the binding."
            )
            exactViewModel.test_setAfterExplicitTabSessionReady(nil)
        }

        func testIndexOnlySessionReconstructionIsClaimBearingAndRecoverable() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let viewModel = makeAgentModeViewModel(for: fixture)
            let reconstructedSessionID = UUID()
            let indexedTabID = fixture.leftTab.id
            // Only the index represents this session in memory; restoration still requires its
            // existing payload. An index entry alone must never authorize an empty replacement.
            let artifactURL = try await persistSessionArtifact(
                sessionID: reconstructedSessionID, tabID: indexedTabID, in: fixture
            )
            let restoreEntry = upsertIndexEntry(
                reconstructedSessionID,
                tabID: indexedTabID,
                in: viewModel
            )
            var artifactDeletionCount = 0
            viewModel.test_setAgentSessionDeleter { _, _ in
                artifactDeletionCount += 1
            }

            let target = try await viewModel.mcpResolveOrCreateSessionTarget(
                tabID: nil,
                sessionID: reconstructedSessionID,
                createIfNeeded: true,
                sessionName: "index-only reconstruction",
                expectedWorkspaceID: fixture.workspaceA.id
            )

            XCTAssertEqual(target.origin, .createdForSessionResume)
            XCTAssertNotNil(target.recoveryClaim)
            let restored = try XCTUnwrap(viewModel.session(for: target.tabID, createIfNeeded: false))
            XCTAssertTrue(restored.qualifiedRestorationReadiness.isAuthoritative)
            XCTAssertNotEqual(target.tabID, indexedTabID)
            XCTAssertNil(fixture.manager.activeAgentSessionID(
                forTabID: indexedTabID,
                inWorkspaceID: fixture.workspaceA.id
            ))
            let discard = await viewModel.mcpDiscardSessionTarget(target)
            XCTAssertEqual(discard, .complete)
            XCTAssertEqual(target.recoveryClaim?.state, .complete)
            XCTAssertEqual(viewModel.test_ownerValidatedSessionIndex[reconstructedSessionID], restoreEntry)
            XCTAssertEqual(artifactDeletionCount, 0)
            XCTAssertTrue(FileManager.default.fileExists(atPath: artifactURL.path))
            XCTAssertFalse(fixture.manager.workspace(withID: fixture.workspaceA.id)?.composeTabs.contains(where: {
                $0.id == target.tabID
            }) == true)
            XCTAssertNil(viewModel.session(for: target.tabID, createIfNeeded: false))
        }

        func testExistingTabAdmissionRejectsCompetingClaimsDuringRefreshAndAfterSave() async throws {
            for afterSave in [false, true] {
                let fixture = try await establishCleanActiveWorkspaceBaseline()
                let manager = fixture.manager
                let vm = makeAgentModeViewModel(for: fixture)
                let workspaceID = fixture.workspaceA.id
                let tabID = fixture.leftTab.id
                var competitor: WorkspaceModel?
                var observedInstall = false
                func publishConflict(_ tab: ComposeTabState) {
                    let copy = WorkspaceModel(name: "Competing owner", repoPaths: [], ephemeralFlag: true, composeTabs: [tab])
                    competitor = copy
                    manager.workspaces.append(copy)
                }
                manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { id in
                    let snapshot = await fixture.client.canonicalWorkspaceSnapshot(id)
                    if !afterSave, competitor == nil { publishConflict(fixture.leftTab) }
                    return snapshot
                }
                vm.test_setAfterProvisionalExistingTabBindingInstalled {
                    observedInstall = true
                    guard afterSave, let sessionID = manager.activeAgentSessionID(forTabID: tabID, inWorkspaceID: workspaceID) else { return }
                    publishConflict(ComposeTabState(name: "Other tab", activeAgentSessionID: sessionID))
                }
                defer {
                    manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil)
                    vm.test_setAfterProvisionalExistingTabBindingInstalled(nil)
                }
                do {
                    _ = try await vm.mcpResolveOrCreateSessionTarget(
                        tabID: tabID, sessionID: nil, createIfNeeded: true, sessionName: nil, expectedWorkspaceID: workspaceID
                    )
                    XCTFail("A competing physical claim must block existing-tab admission")
                } catch let error as MCPError {
                    let reason = afterSave ? "rejected by workspace persistence" : "target tab changed before Agent session admission"
                    XCTAssertTrue(error.localizedDescription.contains(reason), error.localizedDescription)
                }
                XCTAssertEqual(observedInstall, afterSave)
                let copy = try XCTUnwrap(competitor)
                XCTAssertEqual(manager.workspace(withID: copy.id), copy)
                XCTAssertNil(manager.activeAgentSessionID(forTabID: tabID, inWorkspaceID: workspaceID))
                let canonical = try await canonicalModel(fixture)
                let original = try XCTUnwrap(canonical.composeTabs.first { $0.id == tabID })
                XCTAssertNil(original.activeAgentSessionID)
            }
        }

        func testPostInstallCancellationRecoversCanonicalBindingWithoutLifecycleIdentity() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let viewModel = makeAgentModeViewModel(for: fixture)
            let targetTabID = fixture.leftTab.id
            let publicationGate = RecoveryInterleavingGate()
            var installedSessionID: UUID?
            var capturedTarget: AgentModeViewModel.MCPSessionTarget?
            viewModel.test_setAfterProvisionalExistingTabBindingInstalled {
                installedSessionID = fixture.manager.activeAgentSessionID(
                    forTabID: targetTabID,
                    inWorkspaceID: fixture.workspaceA.id
                )
                if let installedSessionID {
                    capturedTarget = viewModel.test_outstandingProvisionalMCPSessionTarget(
                        sessionID: installedSessionID
                    )
                }
                await publicationGate.markStartedAndWaitForRelease()
            }
            defer { viewModel.test_setAfterProvisionalExistingTabBindingInstalled(nil) }

            let resolution = Task { @MainActor in
                try await viewModel.mcpResolveOrCreateSessionTarget(
                    tabID: targetTabID,
                    sessionID: nil,
                    createIfNeeded: true,
                    sessionName: "post-install cancellation",
                    expectedWorkspaceID: fixture.workspaceA.id
                )
            }
            await publicationGate.waitUntilStarted()
            let sessionID = try XCTUnwrap(installedSessionID)
            let preLifecycleTarget = try XCTUnwrap(capturedTarget)
            let preLifecycleRuntime = try XCTUnwrap(viewModel.session(for: targetTabID, createIfNeeded: false))
            XCTAssertNil(preLifecycleTarget.lifecycleIdentity)
            let canonicalBeforeCancellation = try await canonicalModel(fixture)
            XCTAssertTrue(canonicalBeforeCancellation.composeTabs.contains {
                $0.id == targetTabID && $0.activeAgentSessionID == sessionID
            })

            resolution.cancel()
            await publicationGate.release()
            do {
                _ = try await resolution.value
                XCTFail("Cancellation after binding installation must reject the target.")
            } catch {
                XCTAssertTrue(error is CancellationError, String(describing: error))
            }

            XCTAssertEqual(preLifecycleTarget.recoveryClaim?.state, .complete)
            XCTAssertEqual(viewModel.test_pendingMCPSessionTargetDiscardCount, 0)
            XCTAssertEqual(viewModel.test_outstandingProvisionalMCPSessionTargetCount, 0)
            XCTAssertTrue(viewModel.session(for: targetTabID, createIfNeeded: false) === preLifecycleRuntime)
            XCTAssertNil(preLifecycleRuntime.activeAgentSessionID)
            let canonical = try await canonicalModel(fixture)
            let disk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            for workspace in try [
                XCTUnwrap(fixture.manager.workspace(withID: fixture.workspaceA.id)),
                canonical,
                disk
            ] {
                XCTAssertTrue(workspace.composeTabs.contains {
                    $0.id == targetTabID && $0.activeAgentSessionID == nil
                })
                XCTAssertFalse(workspace.composeTabs.contains {
                    $0.activeAgentSessionID == sessionID
                })
            }
        }

        func testCanonicalRecoveryPreservesRotatedRuntimeGeneration() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let viewModel = makeAgentModeViewModel(for: fixture)
            let target = try await viewModel.mcpResolveOrCreateSessionTarget(
                tabID: fixture.leftTab.id,
                sessionID: nil,
                createIfNeeded: true,
                sessionName: "rotated runtime generation",
                expectedWorkspaceID: fixture.workspaceA.id
            )
            let sessionID = try XCTUnwrap(target.sessionID)
            let originalLifecycle = try XCTUnwrap(target.lifecycleIdentity)
            let runtime = viewModel.session(for: target.tabID)
            _ = viewModel.test_installPersistentSessionBinding(
                sessionID: nil,
                on: runtime,
                compareAndSetInWorkspaceID: fixture.workspaceA.id
            )
            let rotatedBinding = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
                sessionID: sessionID,
                on: runtime,
                compareAndSetInWorkspaceID: fixture.workspaceA.id
            ))
            XCTAssertNotEqual(rotatedBinding.generation, originalLifecycle.persistentBindingGeneration)
            var artifactDeletionCount = 0
            viewModel.test_setAgentSessionDeleter { _, _ in
                artifactDeletionCount += 1
            }

            let discard = await viewModel.mcpDiscardSessionTarget(target)

            XCTAssertEqual(discard, .complete)
            XCTAssertEqual(target.recoveryClaim?.state, .complete)
            XCTAssertTrue(viewModel.session(for: target.tabID, createIfNeeded: false) === runtime)
            XCTAssertEqual(runtime.activeAgentSessionID, sessionID)
            XCTAssertEqual(runtime.persistentSessionBindingIdentity, rotatedBinding)
            XCTAssertEqual(artifactDeletionCount, 0)
            let canonical = try await canonicalModel(fixture)
            XCTAssertTrue(canonical.composeTabs.contains {
                $0.id == target.tabID && $0.activeAgentSessionID == nil
            })
            XCTAssertNil(fixture.manager.activeAgentSessionID(
                forTabID: target.tabID,
                inWorkspaceID: fixture.workspaceA.id
            ))
            XCTAssertEqual(viewModel.test_pendingMCPSessionTargetDiscardCount, 0)
            XCTAssertEqual(viewModel.test_outstandingProvisionalMCPSessionTargetCount, 0)
        }

        func testProvisionalParentIndexPublicationDoesNotBlockExactCleanup() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let viewModel = makeAgentModeViewModel(for: fixture)
            let targetTabID = fixture.rightTab.id
            let parentSessionID = fixture.identity.sessionID
            let target = try await viewModel.mcpResolveOrCreateSessionTarget(
                tabID: targetTabID,
                sessionID: nil,
                createIfNeeded: true,
                sessionName: "provisional indexed child",
                parentSessionID: parentSessionID,
                expectedWorkspaceID: fixture.workspaceA.id
            )
            let sessionID = try XCTUnwrap(target.sessionID)
            let provisionalIndexEntry = try XCTUnwrap(viewModel.test_ownerValidatedSessionIndex[sessionID])
            XCTAssertEqual(provisionalIndexEntry.tabID, targetTabID)
            XCTAssertEqual(provisionalIndexEntry.parentSessionID, parentSessionID)
            XCTAssertEqual(target.recoveryClaim?.state, .provisional)

            let artifactURL = try await AgentSessionDataService.shared.saveAgentSession(
                AgentSession(
                    id: sessionID,
                    workspaceID: fixture.workspaceA.id,
                    composeTabID: targetTabID,
                    name: "Provisional indexed child",
                    savedAt: Date(timeIntervalSince1970: 1_800_000_401),
                    itemCount: 0,
                    autoEditEnabled: false
                ),
                for: fixture.workspaceA,
                preparation: .alreadyCanonicalTranscript,
                trustedCanonicalItemCount: 0
            )
            let worktreeRoot = storageRoot.appendingPathComponent(
                "provisional-indexed-child-worktree",
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: worktreeRoot, withIntermediateDirectories: true)
            let store = fixture.prompt.workspaceFileContextStore
            let preparation = try await store.prepareSessionWorktreeOwnership(
                ownerID: sessionID,
                bindingFingerprint: "provisional-indexed-child",
                physicalRootPaths: [worktreeRoot.path]
            )
            _ = try await store.commitSessionWorktreeOwnership(preparation)
            var exactArtifactDeletionCount = 0
            viewModel.test_setAgentSessionDeleter { deletedSessionID, workspace in
                XCTAssertEqual(deletedSessionID, sessionID)
                XCTAssertEqual(workspace.id, fixture.workspaceA.id)
                exactArtifactDeletionCount += 1
                try await AgentSessionDataService.shared.deleteAgentSession(id: deletedSessionID, for: workspace)
            }

            let discard = await viewModel.mcpDiscardSessionTarget(target)

            XCTAssertEqual(discard, .complete)
            XCTAssertEqual(target.recoveryClaim?.state, .complete)
            XCTAssertEqual(exactArtifactDeletionCount, 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: artifactURL.path))
            XCTAssertNil(viewModel.test_ownerValidatedSessionIndex[sessionID])
            XCTAssertNil(viewModel.session(for: targetTabID, createIfNeeded: false))
            let releasedOwnership = await store.sessionWorktreeOwnershipDebugSnapshotForTesting()
            XCTAssertEqual(releasedOwnership.installedOwnerCount, 0)
            XCTAssertEqual(releasedOwnership.rootClaimCount, 0)
            XCTAssertEqual(
                fixture.manager.activeAgentSessionID(
                    forTabID: fixture.identity.tabID,
                    inWorkspaceID: fixture.workspaceA.id
                ),
                parentSessionID
            )
            let canonical = try await canonicalModel(fixture)
            XCTAssertTrue(canonical.composeTabs.contains {
                $0.id == targetTabID && $0.activeAgentSessionID == nil
            })
            XCTAssertTrue(canonical.composeTabs.contains {
                $0.id == fixture.identity.tabID && $0.activeAgentSessionID == parentSessionID
            })
            XCTAssertEqual(viewModel.test_pendingMCPSessionTargetDiscardCount, 0)
            XCTAssertEqual(viewModel.test_outstandingProvisionalMCPSessionTargetCount, 0)
        }

        func testBindingOnlyRecoveryClearsExactSessionAndPreservesTabContent() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let originalTab = try XCTUnwrap(
                fixture.workspaceA.composeTabs.first { $0.id == fixture.identity.tabID }
            )

            let outcome = await fixture.manager.recoverProvisionalAgentSessionBinding(fixture.identity)

            guard case .recovered = outcome else {
                return XCTFail("Expected durable binding recovery, received \(outcome).")
            }
            let canonical = try await canonicalModel(fixture)
            let disk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            for workspace in try [
                XCTUnwrap(fixture.manager.workspace(withID: fixture.workspaceA.id)),
                canonical,
                disk
            ] {
                let recoveredTab = try XCTUnwrap(
                    workspace.composeTabs.first { $0.id == fixture.identity.tabID }
                )
                XCTAssertNil(recoveredTab.activeAgentSessionID)
                XCTAssertEqual(recoveredTab.name, originalTab.name)
                XCTAssertEqual(recoveredTab.promptText, originalTab.promptText)
                XCTAssertEqual(recoveredTab.selection, originalTab.selection)
                XCTAssertEqual(recoveredTab.isPinned, originalTab.isPinned)
                XCTAssertEqual(workspace.composeTabs.count, fixture.workspaceA.composeTabs.count)
            }
            let promptTab = try XCTUnwrap(
                fixture.prompt.currentComposeTabs.first { $0.id == fixture.identity.tabID }
            )
            XCTAssertNil(promptTab.activeAgentSessionID)
            XCTAssertEqual(promptTab.promptText, originalTab.promptText)
            XCTAssertEqual(fixture.prompt.activeComposeTabID, fixture.workspaceA.activeComposeTabID)
        }

        func testDiscardedExplicitTabBindingRestoresDefaultName() async throws {
            try await checkDiscardedExplicitTabName(manualName: nil)
        }

        func testDiscardedExplicitTabBindingPreservesManualRename() async throws {
            try await checkDiscardedExplicitTabName(manualName: "Keep this title")
        }

        private func checkDiscardedExplicitTabName(manualName: String?) async throws {
            let fixture = try await makeFixture(leftName: "T7", leftIsDraft: true)
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let agent = makeAgentModeViewModel(for: fixture)
            let tabID = fixture.leftTab.id
            do {
                let target = try await agent.mcpResolveOrCreateSessionTarget(
                    tabID: tabID,
                    sessionID: nil,
                    createIfNeeded: true,
                    sessionName: "Provisional task",
                    expectedWorkspaceID: fixture.workspaceA.id
                )
                XCTAssertEqual(fixture.manager.composeTab(with: tabID)?.name, "Provisional task")
                if let manualName {
                    fixture.prompt.renameComposeTab(tabID, to: manualName)
                }
                await fixture.manager.debugDrainScheduledSaves()
                let result = await agent.mcpDiscardSessionTarget(target)
                XCTAssertEqual(result, .complete)
                let expected = manualName ?? fixture.leftTab.name
                let canonical = try await canonicalModel(fixture)
                let disk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                    at: fixture.workspaceAURL, scheduleNormalizationWriteback: false
                )
                for tabs in [canonical.composeTabs, disk.composeTabs, fixture.prompt.currentComposeTabs] {
                    let tab = try XCTUnwrap(tabs.first { $0.id == tabID })
                    XCTAssertNil(tab.activeAgentSessionID)
                    XCTAssertEqual(tab.name, expected)
                    XCTAssertTrue(tab.isForegroundAgentDraft)
                    XCTAssertTrue(tab.isPinned)
                    XCTAssertEqual(tab.promptText, fixture.leftTab.promptText)
                }
            } catch {
                await agent.test_retireAndCancelFixture()
                throw error
            }
            await agent.test_retireAndCancelFixture()
        }

        func testCancelledExplicitTabBindingRecoversExactlyAndPreservesAcceptedSuccessor() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let originalTab = fixture.leftTab
            let originalTabCount = fixture.workspaceA.composeTabs.count
            let agentModeVM = AgentModeViewModel(
                testWorkspacePath: storageRoot.path,
                codexControllerFactory: { _, _, _, _, _, _ in
                    AgentAdmissionNoopCodexController()
                },
                testWorkspaceFileContextStore: fixture.prompt.workspaceFileContextStore
            )
            agentModeVM.test_setSidebarAutoArchiveDependencies(
                promptManager: fixture.prompt,
                workspaceManager: fixture.manager
            )
            let indexOwner = AgentModeViewModel.SessionIndexOwner(
                workspaceID: fixture.workspaceA.id,
                activationEpoch: 1
            )
            agentModeVM.test_installSessionIndexSnapshot(
                [:],
                owner: indexOwner,
                latestOwner: indexOwner,
                activeWorkspace: fixture.workspaceA
            )

            let publicationGate = RecoveryInterleavingGate()
            let store = fixture.prompt.workspaceFileContextStore
            var cancelledSessionID: UUID?
            var staleTarget: AgentModeViewModel.MCPSessionTarget?
            var artifactURL: URL?
            var hookFailure: Error?
            var exactArtifactDeletionCount = 0
            let worktreeRoot = storageRoot.appendingPathComponent(
                "cancelled-explicit-tab-worktree",
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: worktreeRoot, withIntermediateDirectories: true)
            agentModeVM.test_setAgentSessionDeleter { sessionID, workspace in
                XCTAssertEqual(sessionID, cancelledSessionID)
                XCTAssertEqual(workspace.id, fixture.workspaceA.id)
                exactArtifactDeletionCount += 1
                try await AgentSessionDataService.shared.deleteAgentSession(id: sessionID, for: workspace)
            }
            agentModeVM.test_setAfterDurableExplicitTabSessionBinding {
                do {
                    let sessionID = try XCTUnwrap(
                        fixture.manager.activeAgentSessionID(
                            forTabID: originalTab.id,
                            inWorkspaceID: fixture.workspaceA.id
                        )
                    )
                    cancelledSessionID = sessionID
                    staleTarget = agentModeVM.test_outstandingProvisionalMCPSessionTarget(
                        sessionID: sessionID
                    )
                    let creationHandle = try XCTUnwrap(staleTarget?.creationHandle)
                    XCTAssertTrue(creationHandle.session.qualifiedRestorationReadiness.isCreating)
                    try await agentModeVM.mcpActivateControlContext(
                        forTabID: originalTab.id,
                        sessionID: sessionID,
                        originatingConnectionID: nil,
                        startPending: true,
                        creationHandle: creationHandle
                    )
                    try agentModeVM.mcpStageAgentRunOracleReviewSource(
                        .captured(.init(
                            sourceTabID: fixture.rightTab.id,
                            workspaceID: fixture.workspaceA.id,
                            sourceSelectionRevision: 1,
                            promptText: "cancelled explicit binding source",
                            selection: StoredSelection(),
                            lookupContext: .visibleWorkspace,
                            reviewGitContext: .automaticOnly(
                                base: "HEAD",
                                workspaceRootPaths: fixture.workspaceA.repoPaths
                            ),
                            sourceAgentSessionID: nil,
                            sourceAgentRunID: nil,
                            sourceWorktreeBindings: []
                        )),
                        targetTabID: originalTab.id,
                        targetSessionID: sessionID,
                        expectedParentSessionID: nil
                    )
                    artifactURL = try await AgentSessionDataService.shared.saveAgentSession(
                        AgentSession(
                            id: sessionID,
                            workspaceID: fixture.workspaceA.id,
                            composeTabID: originalTab.id,
                            name: "Cancelled explicit binding",
                            savedAt: Date(timeIntervalSince1970: 1_800_000_400),
                            itemCount: 0,
                            autoEditEnabled: false
                        ),
                        for: fixture.workspaceA,
                        preparation: .alreadyCanonicalTranscript,
                        trustedCanonicalItemCount: 0
                    )
                    let preparation = try await store.prepareSessionWorktreeOwnership(
                        ownerID: sessionID,
                        bindingFingerprint: "cancelled-explicit-binding",
                        physicalRootPaths: [worktreeRoot.path]
                    )
                    _ = try await store.commitSessionWorktreeOwnership(preparation)
                } catch {
                    hookFailure = error
                }
                await publicationGate.markStartedAndWaitForRelease()
            }
            defer { agentModeVM.test_setAfterDurableExplicitTabSessionBinding(nil) }

            let resolution = Task { @MainActor in
                try await agentModeVM.mcpResolveOrCreateSessionTarget(
                    tabID: originalTab.id,
                    sessionID: nil,
                    createIfNeeded: true,
                    sessionName: "cancelled explicit binding",
                    expectedWorkspaceID: fixture.workspaceA.id
                )
            }
            await publicationGate.waitUntilStarted()
            XCTAssertNil(hookFailure)
            let sessionID = try XCTUnwrap(cancelledSessionID)
            let recoveredStaleTarget = try XCTUnwrap(staleTarget)
            XCTAssertTrue(try FileManager.default.fileExists(atPath: XCTUnwrap(artifactURL).path))
            XCTAssertTrue(agentModeVM.mcpHasAgentRunOracleReviewContextExpectation(tabID: originalTab.id))
            let installedOwnership = await store.sessionWorktreeOwnershipDebugSnapshotForTesting()
            XCTAssertEqual(installedOwnership.installedOwnerCount, 1)
            XCTAssertEqual(installedOwnership.rootClaimCount, 1)
            for competitor in [(originalTab.id as UUID?, nil as UUID?), (nil, sessionID as UUID?)] {
                do {
                    _ = try await agentModeVM.mcpResolveOrCreateSessionTarget(
                        tabID: competitor.0,
                        sessionID: competitor.1,
                        createIfNeeded: true,
                        sessionName: "must not adopt provisional binding",
                        expectedWorkspaceID: fixture.workspaceA.id
                    )
                    XCTFail("A competing selector must not adopt a provisional explicit-tab binding.")
                } catch {
                    XCTAssertTrue(error.localizedDescription.contains("still provisional"), error.localizedDescription)
                }
            }

            resolution.cancel()
            await publicationGate.release()
            do {
                _ = try await resolution.value
                XCTFail("Cancellation after durable explicit-tab binding must reject resolution.")
            } catch {
                XCTAssertTrue(error is CancellationError, String(describing: error))
            }

            XCTAssertEqual(try XCTUnwrap(recoveredStaleTarget.recoveryClaim).state, .complete)
            XCTAssertEqual(exactArtifactDeletionCount, 1)
            XCTAssertFalse(try FileManager.default.fileExists(atPath: XCTUnwrap(artifactURL).path))
            XCTAssertNil(agentModeVM.session(for: originalTab.id, createIfNeeded: false))
            XCTAssertNil(agentModeVM.test_ownerValidatedSessionIndex[sessionID])
            XCTAssertFalse(agentModeVM.mcpHasAgentRunOracleReviewContextExpectation(tabID: originalTab.id))
            let cancelledRegistrationIsActive = await AgentRunSessionStore.hasActiveRegistration(
                sessionID: sessionID
            )
            XCTAssertFalse(cancelledRegistrationIsActive)
            let releasedOwnership = await store.sessionWorktreeOwnershipDebugSnapshotForTesting()
            XCTAssertEqual(releasedOwnership.installedOwnerCount, 0)
            XCTAssertEqual(releasedOwnership.rootClaimCount, 0)
            XCTAssertEqual(agentModeVM.test_outstandingProvisionalMCPSessionTargetCount, 0)
            XCTAssertEqual(agentModeVM.test_pendingMCPSessionTargetDiscardCount, 0)

            let canonical = try await canonicalModel(fixture)
            let disk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            let managerWorkspace = try XCTUnwrap(fixture.manager.workspace(withID: fixture.workspaceA.id))
            let promptWorkspace = try XCTUnwrap(fixture.prompt.sidebarWorkspaceSnapshot)
            for workspace in [managerWorkspace, canonical, disk] {
                XCTAssertEqual(workspace.composeTabs.count, originalTabCount)
                let recoveredTab = try XCTUnwrap(workspace.composeTabs.first { $0.id == originalTab.id })
                XCTAssertNil(recoveredTab.activeAgentSessionID)
                XCTAssertEqual(recoveredTab.name, originalTab.name)
                XCTAssertEqual(recoveredTab.promptText, originalTab.promptText)
                XCTAssertEqual(recoveredTab.selection, originalTab.selection)
                XCTAssertEqual(recoveredTab.isPinned, originalTab.isPinned)
            }
            XCTAssertEqual(promptWorkspace.composeTabs.count, originalTabCount)
            let sidebarTab = try XCTUnwrap(
                promptWorkspace.composeTabs.first { $0.id == originalTab.id }
            )
            XCTAssertNil(sidebarTab.activeAgentSessionID)
            XCTAssertEqual(sidebarTab.name, originalTab.name)
            XCTAssertEqual(sidebarTab.promptText, originalTab.promptText)
            XCTAssertEqual(sidebarTab.selection, originalTab.selection)
            XCTAssertEqual(sidebarTab.isPinned, originalTab.isPinned)
            let promptTab = try XCTUnwrap(
                fixture.prompt.currentComposeTabs.first { $0.id == originalTab.id }
            )
            XCTAssertNil(promptTab.activeAgentSessionID)
            XCTAssertEqual(promptTab.promptText, originalTab.promptText)
            XCTAssertEqual(promptTab.selection, originalTab.selection)

            agentModeVM.test_setAfterDurableExplicitTabSessionBinding(nil)
            let successor = try await agentModeVM.mcpResolveOrCreateSessionTarget(
                tabID: originalTab.id,
                sessionID: nil,
                createIfNeeded: true,
                sessionName: "accepted explicit-tab successor",
                expectedWorkspaceID: fixture.workspaceA.id
            )
            let successorSessionID = try XCTUnwrap(successor.sessionID)
            XCTAssertNotEqual(successorSessionID, sessionID)
            let committedSuccessor = await agentModeVM.commitConfiguredSessionCreation(target: successor)
            XCTAssertTrue(committedSuccessor, "The accepted successor must acknowledge its own first payload save.")
            agentModeVM.mcpAcceptSessionTarget(successor)
            let staleReplay = await agentModeVM.mcpDiscardSessionTarget(recoveredStaleTarget)
            XCTAssertEqual(staleReplay, .complete)
            XCTAssertEqual(exactArtifactDeletionCount, 1)
            let successorCanonical = try await canonicalModel(fixture)
            let successorDisk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            for workspace in try [
                XCTUnwrap(fixture.manager.workspace(withID: fixture.workspaceA.id)),
                successorCanonical,
                successorDisk
            ] {
                XCTAssertTrue(workspace.composeTabs.contains {
                    $0.id == originalTab.id && $0.activeAgentSessionID == successorSessionID
                })
            }
            XCTAssertTrue(fixture.prompt.currentComposeTabs.contains {
                $0.id == originalTab.id && $0.activeAgentSessionID == successorSessionID
            })
            XCTAssertTrue(fixture.prompt.sidebarWorkspaceSnapshot?.composeTabs.contains {
                $0.id == originalTab.id && $0.activeAgentSessionID == successorSessionID
            } == true)
            let settledLookup = try await agentModeVM.mcpResolveOrCreateSessionTarget(
                tabID: nil,
                sessionID: successorSessionID,
                createIfNeeded: false,
                sessionName: nil,
                expectedWorkspaceID: fixture.workspaceA.id
            )
            XCTAssertEqual(settledLookup.tabID, originalTab.id)
            XCTAssertNil(settledLookup.recoveryClaim)
            XCTAssertEqual(agentModeVM.test_outstandingProvisionalMCPSessionTargetCount, 0)
            XCTAssertEqual(agentModeVM.test_pendingMCPSessionTargetDiscardCount, 0)
            let freshCanonical = try await withFreshRuntime(for: fixture) { client in
                let snapshotValue = await client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
                let snapshot = try XCTUnwrap(snapshotValue)
                return try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: snapshot.document.documentBytes,
                    fileURL: snapshot.document.fileURL
                )
            }
            XCTAssertTrue(freshCanonical.composeTabs.contains {
                $0.id == originalTab.id && $0.activeAgentSessionID == successorSessionID
            })
            XCTAssertFalse(freshCanonical.composeTabs.contains {
                $0.activeAgentSessionID == sessionID
            })
        }

        func testInFlightCanonicalRecoveryRetiresBeforeSameSessionSuccessorAdmission() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let artifactURL = try await persistSessionArtifact(
                sessionID: fixture.identity.sessionID, tabID: fixture.identity.tabID, in: fixture
            )
            let agentModeVM = AgentModeViewModel(
                testWorkspacePath: storageRoot.path,
                codexControllerFactory: { _, _, _, _, _, _ in
                    AgentAdmissionNoopCodexController()
                },
                testWorkspaceFileContextStore: fixture.prompt.workspaceFileContextStore
            )
            agentModeVM.test_setSidebarAutoArchiveDependencies(
                promptManager: fixture.prompt,
                workspaceManager: fixture.manager
            )
            let indexOwner = AgentModeViewModel.SessionIndexOwner(
                workspaceID: fixture.workspaceA.id,
                activationEpoch: 1
            )
            agentModeVM.test_installSessionIndexSnapshot(
                [:],
                owner: indexOwner,
                latestOwner: indexOwner,
                activeWorkspace: fixture.workspaceA
            )
            let staleSession = agentModeVM.session(for: fixture.identity.tabID)
            let staleBinding = try XCTUnwrap(agentModeVM.test_installPersistentSessionBinding(
                sessionID: fixture.identity.sessionID,
                on: staleSession
            ))
            let staleAuthorityID = UUID()
            agentModeVM.test_installMCPSessionTargetDiscardAuthority(
                staleAuthorityID,
                sessionID: fixture.identity.sessionID
            )
            agentModeVM.upsertSessionIndex(
                sessionID: fixture.identity.sessionID,
                tabID: fixture.identity.tabID,
                name: "Provisional",
                lastUserMessageAt: nil,
                savedAt: Date(timeIntervalSince1970: 1_800_000_000),
                lastRunStateRaw: AgentSessionRunState.idle.rawValue,
                itemCount: 0,
                agentKindRaw: "codex",
                agentModelRaw: "test-model",
                agentReasoningEffortRaw: nil,
                autoEditEnabled: false
            )
            let staleIndexEntry = try XCTUnwrap(
                agentModeVM.test_ownerValidatedSessionIndex[fixture.identity.sessionID]
            )
            let staleClaim = AgentProvisionalAdmissionClaim(identity: fixture.identity)
            let staleTarget = AgentModeViewModel.MCPSessionTarget(
                tabID: fixture.identity.tabID,
                sessionID: fixture.identity.sessionID,
                origin: .createdNewTab,
                lifecycleIdentity: .init(
                    workspaceID: fixture.identity.workspaceID,
                    tabID: fixture.identity.tabID,
                    sessionID: fixture.identity.sessionID,
                    persistentBindingGeneration: staleBinding.generation,
                    bindingTransitionGeneration: staleSession.bindingTransitionGeneration
                ),
                recoveryClaim: staleClaim,
                discardAuthorityID: staleAuthorityID
            )
            agentModeVM.test_registerOutstandingProvisionalMCPSessionTarget(staleTarget)
            guard agentModeVM.test_provisionalRuntimeTargetIdentityCount == 1 else {
                return XCTFail("The synthetic target must carry the exact registered runtime identity.")
            }
            let canonicalRecoveryGate = RecoveryInterleavingGate()
            fixture.manager.setAgentAdmissionRecoveryReplacementDispatchHandlerForTesting { workspaceID, _ in
                XCTAssertEqual(workspaceID, fixture.workspaceA.id)
                await canonicalRecoveryGate.markStartedAndWaitForRelease()
                return nil
            }
            defer {
                fixture.manager.setAgentAdmissionRecoveryReplacementDispatchHandlerForTesting(nil)
                agentModeVM.test_setBeforeMCPSessionTargetDiscardAuthorityEstablishment(nil)
                agentModeVM.test_setAfterMCPSessionTargetDiscardRetired(nil)
            }
            agentModeVM.test_setAgentSessionsDeleter { _, _ in }

            let staleDiscard = Task { @MainActor in
                await agentModeVM.mcpDiscardSessionTarget(staleTarget)
            }
            await canonicalRecoveryGate.waitUntilStarted()

            let successorAuthorityGate = RecoveryInterleavingGate()
            agentModeVM.test_setBeforeMCPSessionTargetDiscardAuthorityEstablishment { sessionID in
                guard sessionID == fixture.identity.sessionID else { return }
                await successorAuthorityGate.markStarted()
            }
            agentModeVM.test_setAfterMCPSessionTargetDiscardRetired { sessionID in
                XCTAssertEqual(sessionID, fixture.identity.sessionID)
                XCTAssertFalse(fixture.manager.workspaces.contains { workspace in
                    workspace.composeTabs.contains { $0.activeAgentSessionID == sessionID }
                })
                XCTAssertFalse(fixture.prompt.currentComposeTabs.contains {
                    $0.activeAgentSessionID == sessionID
                })
                if let preservedRuntime = agentModeVM.session(
                    for: fixture.identity.tabID,
                    createIfNeeded: false
                ) {
                    XCTAssertEqual(preservedRuntime.activeAgentSessionID, sessionID)
                    _ = agentModeVM.test_installPersistentSessionBinding(
                        sessionID: nil,
                        on: preservedRuntime
                    )
                }
                if let preservedIndexEntry = agentModeVM.test_ownerValidatedSessionIndex[sessionID] {
                    XCTAssertEqual(preservedIndexEntry, staleIndexEntry)
                }
            }
            var successorResolutionCompleted = false
            let successorResolution = Task { @MainActor in
                let target = try await agentModeVM.mcpResolveOrCreateSessionTarget(
                    tabID: nil,
                    sessionID: fixture.identity.sessionID,
                    createIfNeeded: true,
                    sessionName: "canonical successor",
                    expectedWorkspaceID: fixture.workspaceA.id
                )
                successorResolutionCompleted = true
                return target
            }
            await successorAuthorityGate.waitUntilStarted()
            XCTAssertFalse(successorResolutionCompleted)

            await canonicalRecoveryGate.release()
            let staleDiscardResult = await staleDiscard.value
            XCTAssertEqual(staleDiscardResult, .complete)
            let successor = try await successorResolution.value
            XCTAssertTrue(FileManager.default.fileExists(atPath: artifactURL.path))
            let successorClaim = try XCTUnwrap(successor.recoveryClaim)
            let successorSession = try XCTUnwrap(agentModeVM.session(
                for: successor.tabID,
                createIfNeeded: false
            ))
            agentModeVM.upsertSessionIndex(
                sessionID: fixture.identity.sessionID,
                tabID: successor.tabID,
                name: "Canonical successor",
                lastUserMessageAt: nil,
                savedAt: Date(timeIntervalSince1970: 1_800_000_200),
                lastRunStateRaw: AgentSessionRunState.running.rawValue,
                itemCount: 1,
                agentKindRaw: "codex",
                agentModelRaw: "test-model",
                agentReasoningEffortRaw: nil,
                autoEditEnabled: false
            )
            try await agentModeVM.mcpActivateControlContext(
                forTabID: successor.tabID,
                sessionID: fixture.identity.sessionID,
                originatingConnectionID: nil,
                startPending: true
            )
            try agentModeVM.mcpStageAgentRunOracleReviewSource(
                .captured(.init(
                    sourceTabID: fixture.leftTab.id,
                    workspaceID: fixture.workspaceA.id,
                    sourceSelectionRevision: 1,
                    promptText: "canonical successor source",
                    selection: StoredSelection(),
                    lookupContext: .visibleWorkspace,
                    reviewGitContext: .automaticOnly(
                        base: "HEAD",
                        workspaceRootPaths: fixture.workspaceA.repoPaths
                    ),
                    sourceAgentSessionID: nil,
                    sourceAgentRunID: nil,
                    sourceWorktreeBindings: []
                )),
                targetTabID: successor.tabID,
                targetSessionID: fixture.identity.sessionID,
                expectedParentSessionID: nil
            )
            let successorRoot = storageRoot.appendingPathComponent("canonical-successor-root", isDirectory: true)
            try FileManager.default.createDirectory(at: successorRoot, withIntermediateDirectories: true)
            let store = fixture.prompt.workspaceFileContextStore
            let preparation = try await store.prepareSessionWorktreeOwnership(
                ownerID: fixture.identity.sessionID,
                bindingFingerprint: "canonical-successor-generation",
                physicalRootPaths: [successorRoot.path]
            )
            _ = try await store.commitSessionWorktreeOwnership(preparation)
            let successorIndexEntry = try XCTUnwrap(
                agentModeVM.test_ownerValidatedSessionIndex[fixture.identity.sessionID]
            )
            agentModeVM.mcpAcceptSessionTarget(successor)

            XCTAssertEqual(staleClaim.state, .complete)
            XCTAssertEqual(successorClaim.state, .accepted)
            XCTAssertTrue(agentModeVM.session(for: successor.tabID, createIfNeeded: false) === successorSession)
            XCTAssertTrue(agentModeVM.mcpHasAgentRunOracleReviewContextExpectation(tabID: successor.tabID))
            XCTAssertEqual(
                agentModeVM.test_ownerValidatedSessionIndex[fixture.identity.sessionID],
                successorIndexEntry
            )
            let ownership = await store.sessionWorktreeOwnershipDebugSnapshotForTesting()
            XCTAssertEqual(ownership.installedOwnerCount, 1)
            XCTAssertEqual(ownership.rootClaimCount, 1)
            let canonical = try await canonicalModel(fixture)
            let disk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            for workspace in try [
                XCTUnwrap(fixture.manager.workspace(withID: fixture.workspaceA.id)),
                canonical,
                disk
            ] {
                XCTAssertTrue(workspace.composeTabs.contains {
                    $0.id == successor.tabID
                        && $0.activeAgentSessionID == fixture.identity.sessionID
                })
            }
        }

        func testFreshTargetReservesRecoveryAgainstSessionAndTabSelectorsBeforeResolverReturns() async throws {
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let baselineTabIDs = fixture.workspaceA.composeTabs.map(\.id)
            let agentModeVM = AgentModeViewModel(
                testWorkspacePath: storageRoot.path,
                codexControllerFactory: { _, _, _, _, _, _ in
                    AgentAdmissionNoopCodexController()
                },
                testWorkspaceFileContextStore: fixture.prompt.workspaceFileContextStore
            )
            agentModeVM.test_setSidebarAutoArchiveDependencies(
                promptManager: fixture.prompt,
                workspaceManager: fixture.manager
            )
            let indexOwner = AgentModeViewModel.SessionIndexOwner(
                workspaceID: fixture.workspaceA.id,
                activationEpoch: 1
            )
            agentModeVM.test_installSessionIndexSnapshot(
                [:],
                owner: indexOwner,
                latestOwner: indexOwner,
                activeWorkspace: fixture.workspaceA
            )

            let publicationGate = RecoveryInterleavingGate()
            var publishedTabID: UUID?
            var publishedSessionID: UUID?
            var resolverReturned = false
            var artifactDeletionCount = 0
            var partialArtifactURL: URL?
            var publicationFailure: Error?
            agentModeVM.test_setAfterDurableChildTabCreation {
                let publishedTab = fixture.manager.workspace(withID: fixture.workspaceA.id)?.composeTabs.first(where: {
                    !baselineTabIDs.contains($0.id)
                })
                publishedTabID = publishedTab?.id
                publishedSessionID = publishedTab?.activeAgentSessionID
                XCTAssertNotNil(publishedTabID)
                XCTAssertNotNil(publishedSessionID)
                XCTAssertFalse(resolverReturned)
                XCTAssertEqual(agentModeVM.test_outstandingProvisionalMCPSessionTargetCount, 1)
                do {
                    // A partial payload can exist after carrier publication. This test's cleanup
                    // spy intentionally retains it so the later fixed-ID selector has real data
                    // to restore, while the provisional target must still reject every competitor.
                    partialArtifactURL = try await self.persistSessionArtifact(
                        sessionID: XCTUnwrap(publishedSessionID),
                        tabID: XCTUnwrap(publishedTabID),
                        in: fixture
                    )
                } catch {
                    publicationFailure = error
                }
                await publicationGate.markStartedAndWaitForRelease()
            }
            defer { agentModeVM.test_setAfterDurableChildTabCreation(nil) }
            agentModeVM.test_setAgentSessionsDeleter { tabID, workspace in
                XCTAssertEqual(tabID, publishedTabID)
                XCTAssertEqual(workspace.id, fixture.workspaceA.id)
                artifactDeletionCount += 1
            }

            let originalResolution = Task { @MainActor in
                let target = try await agentModeVM.mcpResolveOrCreateSessionTarget(
                    tabID: nil,
                    sessionID: nil,
                    createIfNeeded: true,
                    sessionName: "cancelled after durable publication",
                    expectedWorkspaceID: fixture.workspaceA.id
                )
                resolverReturned = true
                return target
            }
            await publicationGate.waitUntilStarted()

            XCTAssertNil(publicationFailure)
            let retainedArtifactURL = try XCTUnwrap(partialArtifactURL)
            XCTAssertTrue(FileManager.default.fileExists(atPath: retainedArtifactURL.path))
            let sessionID = try XCTUnwrap(publishedSessionID)
            let tabID = try XCTUnwrap(publishedTabID)
            XCTAssertFalse(resolverReturned)
            XCTAssertEqual(agentModeVM.test_outstandingProvisionalMCPSessionTargetCount, 1)
            XCTAssertEqual(agentModeVM.test_pendingMCPSessionTargetDiscardCount, 0)
            do {
                _ = try await agentModeVM.mcpResolveOrCreateSessionTarget(
                    tabID: nil,
                    sessionID: sessionID,
                    createIfNeeded: true,
                    sessionName: "must not steal fresh recovery",
                    expectedWorkspaceID: fixture.workspaceA.id
                )
                XCTFail("A same-session resolver must not acquire a durably published provisional target.")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("still provisional"), error.localizedDescription)
            }
            XCTAssertFalse(resolverReturned)
            XCTAssertEqual(agentModeVM.test_outstandingProvisionalMCPSessionTargetCount, 1)
            do {
                _ = try await agentModeVM.mcpResolveOrCreateSessionTarget(
                    tabID: tabID,
                    sessionID: nil,
                    createIfNeeded: true,
                    sessionName: "must not adopt fresh recovery by tab",
                    expectedWorkspaceID: fixture.workspaceA.id
                )
                XCTFail("A tab-only resolver must not adopt a durably published provisional target.")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("still provisional"), error.localizedDescription)
            }
            XCTAssertFalse(resolverReturned)
            XCTAssertEqual(agentModeVM.test_outstandingProvisionalMCPSessionTargetCount, 1)

            originalResolution.cancel()
            await publicationGate.release()
            do {
                _ = try await originalResolution.value
                XCTFail("Cancellation after durable publication must fail the original resolution.")
            } catch {
                XCTAssertTrue(error is CancellationError, String(describing: error))
            }

            XCTAssertFalse(resolverReturned)
            XCTAssertEqual(agentModeVM.test_outstandingProvisionalMCPSessionTargetCount, 0)
            XCTAssertEqual(agentModeVM.test_pendingMCPSessionTargetDiscardCount, 0)
            XCTAssertNil(agentModeVM.session(for: tabID, createIfNeeded: false))
            XCTAssertNil(agentModeVM.test_ownerValidatedSessionIndex[sessionID])
            XCTAssertEqual(artifactDeletionCount, 1)
            XCTAssertTrue(FileManager.default.fileExists(atPath: retainedArtifactURL.path))
            let canonical = try await canonicalModel(fixture)
            let disk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            for workspace in try [
                XCTUnwrap(fixture.manager.workspace(withID: fixture.workspaceA.id)),
                canonical,
                disk
            ] {
                XCTAssertEqual(workspace.composeTabs.map(\.id), baselineTabIDs)
                XCTAssertFalse(workspace.composeTabs.contains { $0.activeAgentSessionID == sessionID })
            }
            XCTAssertEqual(fixture.prompt.currentComposeTabs.map(\.id), baselineTabIDs)

            agentModeVM.test_setAfterDurableChildTabCreation(nil)
            let successor = try await agentModeVM.mcpResolveOrCreateSessionTarget(
                tabID: nil,
                sessionID: sessionID,
                createIfNeeded: true,
                sessionName: "accepted successor",
                expectedWorkspaceID: fixture.workspaceA.id
            )
            agentModeVM.mcpAcceptSessionTarget(successor)
            XCTAssertEqual(agentModeVM.test_outstandingProvisionalMCPSessionTargetCount, 0)
            let acceptedDiscardResult = await agentModeVM.mcpDiscardSessionTarget(successor)
            XCTAssertEqual(acceptedDiscardResult, .complete)
            XCTAssertNotNil(agentModeVM.session(for: successor.tabID, createIfNeeded: false))
            XCTAssertTrue(fixture.manager.workspace(withID: fixture.workspaceA.id)?.composeTabs.contains(where: {
                $0.id == successor.tabID && $0.activeAgentSessionID == sessionID
            }) == true)
            XCTAssertEqual(artifactDeletionCount, 1)

            let postAcceptanceLookup = try await agentModeVM.mcpResolveOrCreateSessionTarget(
                tabID: nil,
                sessionID: sessionID,
                createIfNeeded: false,
                sessionName: nil,
                expectedWorkspaceID: fixture.workspaceA.id
            )
            XCTAssertEqual(postAcceptanceLookup.tabID, successor.tabID)
            XCTAssertNil(postAcceptanceLookup.recoveryClaim)
        }

        func testComposerProjectionDoesNotMaterializeSavedSessionsAndStillPreparesFreshTabs() async throws {
            CodexGoalSupport.setEnabledForTesting(true)
            defer { CodexGoalSupport.setEnabledForTesting(nil) }
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let viewModel = makeAgentModeViewModel(for: fixture)

            let savedProps = viewModel.makeComposerProps(tabID: fixture.identity.tabID)
            XCTAssertNil(savedProps.submitTarget)
            _ = viewModel.makeStatusPillsSnapshot()
            XCTAssertNil(viewModel.sessions[fixture.identity.tabID])
            XCTAssertEqual(
                fixture.manager.activeAgentSessionID(forTabID: fixture.identity.tabID),
                fixture.identity.sessionID
            )

            let freshProps = viewModel.makeComposerProps(tabID: fixture.leftTab.id)
            let freshTarget = try XCTUnwrap(freshProps.submitTarget)
            XCTAssertEqual(freshTarget.route, .createAgentSessionFromSourceTab)
            XCTAssertNil(freshTarget.expectedSourceAgentSessionID)
            let freshRuntime = try XCTUnwrap(viewModel.sessions[fixture.leftTab.id])
            XCTAssertEqual(freshTarget.expectedSourceTabSessionIdentity, ObjectIdentifier(freshRuntime))
            XCTAssertNil(freshRuntime.activeAgentSessionID)
            XCTAssertNil(viewModel.sessions[fixture.identity.tabID])
        }

        func testFixedSessionReconstructionPublishesRecoveryBeforeParentInvalidation() async throws {
            CodexGoalSupport.setEnabledForTesting(true)
            defer { CodexGoalSupport.setEnabledForTesting(nil) }
            let fixture = try await makeFixture()
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            let baselineTabIDs = fixture.workspaceA.composeTabs.map(\.id)
            let parentTabID = fixture.identity.tabID
            let parentSessionID = fixture.identity.sessionID
            let reconstructedSessionID = UUID()
            let restoredTabID = UUID()
            let artifactURL = try await persistSessionArtifact(
                sessionID: reconstructedSessionID, tabID: restoredTabID, in: fixture
            )
            let agentModeVM = AgentModeViewModel(
                testWorkspacePath: storageRoot.path,
                codexControllerFactory: { _, _, _, _, _, _ in
                    AgentAdmissionNoopCodexController()
                },
                testWorkspaceFileContextStore: fixture.prompt.workspaceFileContextStore
            )
            agentModeVM.test_setSidebarAutoArchiveDependencies(
                promptManager: fixture.prompt,
                workspaceManager: fixture.manager
            )
            let indexOwner = AgentModeViewModel.SessionIndexOwner(
                workspaceID: fixture.workspaceA.id,
                activationEpoch: 1
            )
            agentModeVM.test_installSessionIndexSnapshot(
                [:],
                owner: indexOwner,
                latestOwner: indexOwner,
                activeWorkspace: fixture.workspaceA
            )
            agentModeVM.upsertSessionIndex(
                sessionID: reconstructedSessionID,
                tabID: restoredTabID,
                name: "Persisted reconstruction",
                lastUserMessageAt: nil,
                savedAt: Date(timeIntervalSince1970: 1_800_000_300),
                lastRunStateRaw: AgentSessionRunState.completed.rawValue,
                itemCount: 4,
                agentKindRaw: "codex",
                agentModelRaw: "test-model",
                agentReasoningEffortRaw: nil,
                autoEditEnabled: false
            )
            let restoreEntry = try XCTUnwrap(
                agentModeVM.test_ownerValidatedSessionIndex[reconstructedSessionID]
            )

            let publicationGate = RecoveryInterleavingGate()
            var publishedTabID: UUID?
            var staleTarget: AgentModeViewModel.MCPSessionTarget?
            var resolverReturned = false
            var artifactDeletionCount = 0
            agentModeVM.test_setAfterDurableChildTabCreation {
                let publishedTab = fixture.manager.workspace(withID: fixture.workspaceA.id)?.composeTabs.first(where: {
                    !baselineTabIDs.contains($0.id)
                })
                publishedTabID = publishedTab?.id
                staleTarget = agentModeVM.test_outstandingProvisionalMCPSessionTarget(
                    sessionID: reconstructedSessionID
                )
                XCTAssertEqual(publishedTab?.activeAgentSessionID, reconstructedSessionID)
                XCTAssertNotNil(staleTarget)
                XCTAssertFalse(resolverReturned)
                XCTAssertEqual(agentModeVM.test_outstandingProvisionalMCPSessionTargetCount, 1)
                await publicationGate.markStartedAndWaitForRelease()
            }
            defer { agentModeVM.test_setAfterDurableChildTabCreation(nil) }
            agentModeVM.test_setAgentSessionsDeleter { _, _ in
                artifactDeletionCount += 1
            }

            let reconstruction = Task { @MainActor in
                let target = try await agentModeVM.mcpResolveOrCreateSessionTarget(
                    tabID: nil,
                    sessionID: reconstructedSessionID,
                    createIfNeeded: true,
                    sessionName: "reconstructed after persistence",
                    parentSessionID: parentSessionID,
                    expectedWorkspaceID: fixture.workspaceA.id
                )
                resolverReturned = true
                return target
            }
            await publicationGate.waitUntilStarted()

            let childTabID = try XCTUnwrap(publishedTabID)
            let persistedTabs = try XCTUnwrap(
                fixture.manager.workspace(withID: fixture.workspaceA.id)?.composeTabs
            )
            let invalidatedPromptTabs = persistedTabs.filter { $0.id != parentTabID }
            fixture.prompt.setCurrentComposeTabsForAgentAdmissionRecoveryTesting(
                invalidatedPromptTabs,
                activeComposeTabID: childTabID
            )
            XCTAssertFalse(fixture.prompt.currentComposeTabs.contains { tab in
                tab.activeAgentSessionID == parentSessionID
            })
            XCTAssertTrue(fixture.prompt.currentComposeTabs.contains { tab in
                tab.id == childTabID && tab.activeAgentSessionID == reconstructedSessionID
            })

            await publicationGate.release()
            do {
                _ = try await reconstruction.value
                XCTFail("A reconstructed child must reject when its represented parent disappears.")
            } catch {
                XCTAssertTrue(
                    error.localizedDescription.contains("parent Agent session was removed"),
                    error.localizedDescription
                )
            }

            XCTAssertFalse(resolverReturned)
            let recoveredStaleTarget = try XCTUnwrap(staleTarget)
            XCTAssertEqual(try XCTUnwrap(recoveredStaleTarget.recoveryClaim).state, .complete)
            XCTAssertEqual(agentModeVM.test_outstandingProvisionalMCPSessionTargetCount, 0)
            XCTAssertEqual(agentModeVM.test_pendingMCPSessionTargetDiscardCount, 0)
            let recoveredRuntime = agentModeVM.sessions[childTabID]
            XCTAssertNil(recoveredRuntime, "Rejected reconstruction has no accepted successor that can retain its runtime.")
            if let preservedRuntime = recoveredRuntime {
                XCTAssertEqual(preservedRuntime.activeAgentSessionID, reconstructedSessionID)
                _ = agentModeVM.test_installPersistentSessionBinding(
                    sessionID: nil,
                    on: preservedRuntime
                )
            }
            let hasActiveRegistration = await AgentRunSessionStore.hasActiveRegistration(
                sessionID: reconstructedSessionID
            )
            XCTAssertFalse(hasActiveRegistration)
            XCTAssertEqual(
                agentModeVM.test_ownerValidatedSessionIndex[reconstructedSessionID],
                restoreEntry
            )
            XCTAssertEqual(
                artifactDeletionCount,
                0,
                "Reconstruction recovery preserves the pre-existing session artifact."
            )
            XCTAssertTrue(FileManager.default.fileExists(atPath: artifactURL.path))
            let canonical = try await canonicalModel(fixture)
            let disk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            for workspace in try [
                XCTUnwrap(fixture.manager.workspace(withID: fixture.workspaceA.id)),
                canonical,
                disk
            ] {
                XCTAssertEqual(workspace.composeTabs.map(\.id), baselineTabIDs)
                XCTAssertFalse(workspace.composeTabs.contains { tab in
                    tab.id == childTabID || tab.activeAgentSessionID == reconstructedSessionID
                })
            }
            XCTAssertEqual(
                fixture.prompt.currentComposeTabs.map(\.id),
                [fixture.leftTab.id, fixture.rightTab.id]
            )
            XCTAssertFalse(fixture.prompt.currentComposeTabs.contains { tab in
                tab.id == childTabID || tab.activeAgentSessionID == reconstructedSessionID
            })

            agentModeVM.test_setAfterDurableChildTabCreation(nil)
            let successor = try await agentModeVM.mcpResolveOrCreateSessionTarget(
                tabID: nil,
                sessionID: reconstructedSessionID,
                createIfNeeded: true,
                sessionName: "accepted reconstructed successor",
                expectedWorkspaceID: fixture.workspaceA.id
            )
            agentModeVM.mcpAcceptSessionTarget(successor)
            XCTAssertEqual(agentModeVM.test_outstandingProvisionalMCPSessionTargetCount, 0)

            let staleDiscardResult = await agentModeVM.mcpDiscardSessionTarget(recoveredStaleTarget)
            XCTAssertEqual(staleDiscardResult, .complete)
            XCTAssertNotNil(agentModeVM.session(for: successor.tabID, createIfNeeded: false))
            XCTAssertTrue(fixture.manager.workspace(withID: fixture.workspaceA.id)?.composeTabs.contains(where: { tab in
                tab.id == successor.tabID && tab.activeAgentSessionID == reconstructedSessionID
            }) == true)
            XCTAssertEqual(artifactDeletionCount, 0)

            let postAcceptanceLookup = try await agentModeVM.mcpResolveOrCreateSessionTarget(
                tabID: nil,
                sessionID: reconstructedSessionID,
                createIfNeeded: false,
                sessionName: nil,
                expectedWorkspaceID: fixture.workspaceA.id
            )
            XCTAssertEqual(postAcceptanceLookup.tabID, successor.tabID)
            XCTAssertNil(postAcceptanceLookup.recoveryClaim)
        }

        func testPerformWorkspaceAdoptionCancelWithoutSuccessorCompletesDiscoveryEpoch() async throws {
            let fixture = try await establishCleanActiveWorkspaceBaseline()
            let agent = makeAgentModeViewModel(for: fixture)
            defer {
                agent.runService.testBeforeCancellationCommit = nil
            }
            addTeardownBlock { @MainActor in
                await agent.test_retireAndCancelFixture()
            }

            let activeSession = agent.session(for: fixture.leftTab.id)
            activeSession.runState = .running
            activeSession.installRunID(UUID())

            var enteredCancellation = false
            var releaseCancellation: CheckedContinuation<Void, Never>?
            agent.runService.testBeforeCancellationCommit = { _ in
                enteredCancellation = true
                await withCheckedContinuation { continuation in
                    releaseCancellation = continuation
                }
            }

            let targetWorkspace = fixture.workspaceA
            let switchTask = Task { @MainActor in
                await agent.handleWorkspaceSwitch(targetWorkspace)
            }
            defer {
                releaseCancellation?.resume()
                releaseCancellation = nil
                switchTask.cancel()
            }

            try await AsyncTestWait.waitUntil("suspend legacy teardown inside cancelAgentRun") {
                enteredCancellation && releaseCancellation != nil
            }
            XCTAssertFalse(agent.agentSessionLinkDiscoveryState.isComplete)
            XCTAssertTrue(agent.workspaceSwitchInFlight)

            // Cancel the adoption task with NO successor switch; E8-E10 must settle discoveryEpoch.
            switchTask.cancel()
            releaseCancellation?.resume()
            releaseCancellation = nil
            await switchTask.value

            XCTAssertTrue(
                agent.agentSessionLinkDiscoveryState.isComplete,
                "Cancelling adoption without a successor must not leak an open discoveryEpoch"
            )
            XCTAssertEqual(agent.agentSessionLinkDiscoveryState.epoch.workspaceID, targetWorkspace.id)
            XCTAssertFalse(agent.workspaceSwitchInFlight)
            XCTAssertNil(agent.activeSessionLoadInProgressTabID)
            XCTAssertEqual(agent.test_sessionIndexOwner?.workspaceID, targetWorkspace.id)
        }

        func testAgentRunPollAndWaitSurfaceActivationFailureOnlyWhenUnregistered() async throws {
            let directory = storageRoot.appendingPathComponent("activation-poll-wait-\(UUID().uuidString)", isDirectory: true)
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "activation-poll-wait-\(UUID().uuidString)",
                storageDirectory: directory,
                workspaceStorageDirectory: directory.appendingPathComponent("workspaces", isDirectory: true),
                eventDirectory: directory.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: directory.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            addTeardownBlock {
                _ = await runtime.shutdown()
            }

            let transport = MCPService(
                controller: ServerController(),
                hostBootstrapOperation: {},
                controllerStartOperation: {},
                controllerFullShutdownOperation: {}
            )
            addTeardownBlock {
                await transport.fullShutdown()
            }

            let liveSessionID = UUID()
            let terminalSessionID = UUID()
            let unregisteredSessionID = UUID()
            let liveTab = ComposeTabState(name: "Live MCP", activeAgentSessionID: liveSessionID)
            let terminalTab = ComposeTabState(name: "Terminal MCP", activeAgentSessionID: terminalSessionID)
            var workspaceA = WorkspaceModel(
                name: "Activation Poll A",
                repoPaths: [],
                customStoragePath: directory.appendingPathComponent("sessions-a", isDirectory: true)
            )
            workspaceA.composeTabs = [liveTab, terminalTab]
            workspaceA.activeComposeTabID = liveTab.id

            let failedTab = ComposeTabState(name: "Failed Activation", activeAgentSessionID: unregisteredSessionID)
            var workspaceB = WorkspaceModel(
                name: "Activation Poll B",
                repoPaths: [],
                customStoragePath: directory.appendingPathComponent("sessions-b", isDirectory: true)
            )
            workspaceB.composeTabs = [failedTab]
            workspaceB.activeComposeTabID = failedTab.id

            let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
            _ = try await authority.create(
                workspaceA,
                fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspaceA)
            )
            _ = try await authority.create(
                workspaceB,
                fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspaceB)
            )
            _ = try await AgentSessionDataService.shared.saveAgentSession(
                AgentSession(
                    id: liveSessionID,
                    workspaceID: workspaceA.id,
                    composeTabID: liveTab.id,
                    name: "Live registered session",
                    itemCount: 0
                ),
                for: workspaceA
            )
            _ = try await AgentSessionDataService.shared.saveAgentSession(
                AgentSession(
                    id: terminalSessionID,
                    workspaceID: workspaceA.id,
                    composeTabID: terminalTab.id,
                    name: "Terminal registered session",
                    itemCount: 0
                ),
                for: workspaceA
            )
            _ = try await AgentSessionDataService.shared.saveAgentSession(
                AgentSession(
                    id: unregisteredSessionID,
                    workspaceID: workspaceB.id,
                    composeTabID: failedTab.id,
                    name: "Unregistered failed-workspace session",
                    itemCount: 0
                ),
                for: workspaceB
            )

            let window = WindowState(
                domainRuntime: runtime,
                visibleAgentProviderResources: .live(),
                mcpTransport: transport
            )
            WindowStatesManager.shared.registerWindowState(window)
            addTeardownBlock { @MainActor in
                let host = window.agentModeViewModel.runtimeHost
                if WindowStatesManager.shared.allWindows.contains(where: { $0 === window }) {
                    WindowStatesManager.shared.unregisterWindowState(window)
                    await window.tearDown()
                }
                if host.workspaceActivation != nil, !host.scope.hasReleasedWriterClaims {
                    _ = await AgentSessionHostDrainRuntime.shutdown([host.beginFinalShutdown()])
                }
            }

            let manager = window.workspaceManager
            let agent = window.agentModeViewModel
            try await AsyncTestWait.waitUntil("project canonical workspaces") {
                manager.workspace(withID: workspaceA.id) != nil && manager.workspace(withID: workspaceB.id) != nil
            }
            let switchToA = await manager.requestWorkspaceSwitch(
                to: workspaceA,
                reason: "activationPollWaitTestA",
                silent: true
            )
            XCTAssertTrue(switchToA.didSwitch)
            let adoptedA = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceA.id)
            XCTAssertTrue(adoptedA)
            let outgoingHost = agent.runtimeHost
            XCTAssertEqual(outgoingHost.workspaceActivation?.key.owner.workspaceID, workspaceA.id)

            let liveSession = await agent.ensureSessionReady(tabID: liveTab.id)
            liveSession.isMCPOriginated = true
            let liveContext = try await agent.mcpActivateControlContext(
                forTabID: liveTab.id,
                sessionID: liveSessionID,
                originatingConnectionID: nil,
                taskLabelKind: .pair,
                startPending: true
            )
            addTeardownBlock {
                await AgentRunSessionStore.cleanup(registration: liveContext.registration)
            }
            let liveBeginResult = await AgentRunSessionStore.beginEpoch(
                registration: liveContext.registration,
                activationID: liveContext.activationID,
                expectedCurrentEpoch: nil,
                transitionKind: .initial
            )
            guard case let .accepted(liveEpoch) = liveBeginResult else {
                return XCTFail("Expected accepted epoch for live test registration, got \(liveBeginResult)")
            }
            liveSession.mcpControlContext?.currentEpoch = liveEpoch
            // Publish the unmasked state. After the failed switch, a registered read
            // may use the domain snapshot instead of the window's live writer.
            liveSession.mcpFollowUpRunPending = false
            liveSession.runState = .waitingForUser
            XCTAssertEqual(agent.mcpSnapshot(registration: liveContext.registration)?.status, .waitingForInput)
            try await AsyncTestWait.waitUntil("publish waiting status for the registered live session") {
                await AgentRunSessionStore.snapshot(for: liveContext.registration)?.status == .waitingForInput
            }

            let terminalSession = await agent.ensureSessionReady(tabID: terminalTab.id)
            terminalSession.isMCPOriginated = true
            let terminalContext = try await agent.mcpActivateControlContext(
                forTabID: terminalTab.id,
                sessionID: terminalSessionID,
                originatingConnectionID: nil,
                taskLabelKind: .pair,
                startPending: true
            )
            addTeardownBlock {
                await AgentRunSessionStore.cleanup(registration: terminalContext.registration)
            }
            let beginResult = await AgentRunSessionStore.beginEpoch(
                registration: terminalContext.registration,
                activationID: terminalContext.activationID,
                expectedCurrentEpoch: nil,
                transitionKind: .initial
            )
            guard case let .accepted(terminalEpoch) = beginResult else {
                return XCTFail("Expected accepted epoch for terminal test registration, got \(beginResult)")
            }
            terminalSession.mcpControlContext?.currentEpoch = terminalEpoch
            // The terminal publication below owns completion for this epoch.
            terminalSession.runState = .running
            let terminalSnapshot = AgentRunMCPSnapshot(
                sessionID: terminalSessionID,
                tabID: terminalTab.id,
                sessionName: "Terminal registered session",
                agentRaw: AgentProviderKind.openCode.rawValue,
                agentDisplayName: AgentProviderKind.openCode.displayName,
                modelRaw: "test-model",
                reasoningEffortRaw: nil,
                status: .completed,
                statusText: nil,
                latestAssistantPreview: "Terminal authoritative result",
                interaction: nil,
                transcriptItemCount: 1,
                updatedAt: Date(),
                parentSessionID: nil,
                failureReason: nil,
                worktreeBindings: [],
                activeWorktreeMerges: []
            )
            let publishResult = await AgentRunSessionStore.publishTerminal(
                AgentRunTerminalPublicationEnvelope(epoch: terminalEpoch, snapshot: terminalSnapshot),
                registration: terminalContext.registration,
                commitID: UUID(),
                successorKind: nil
            )
            guard case .accepted = publishResult else {
                return XCTFail("Expected accepted terminal publication, got \(publishResult)")
            }
            let storedTerminalSnapshot = await AgentRunSessionStore.snapshot(for: terminalContext.registration)
            XCTAssertEqual(storedTerminalSnapshot, terminalSnapshot)

            let originalPrepare = try XCTUnwrap(agent.canonicalWorkspaceHostPreparation)
            agent.canonicalWorkspaceHostPreparation = { candidate, owner, activations in
                if candidate.id == workspaceB.id {
                    throw AgentHostWorkspaceResources.Failure.authorityUnavailable
                }
                return try await originalPrepare(candidate, owner, activations)
            }
            let switchToB = await manager.requestWorkspaceSwitch(
                to: workspaceB,
                reason: "activationPollWaitTestB",
                silent: true
            )
            XCTAssertTrue(switchToB.didSwitch)
            let adoptedB = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceB.id)
            XCTAssertFalse(adoptedB)
            XCTAssertEqual(agent.refusedWorkspaceActivationOwner?.workspaceID, workspaceB.id)
            XCTAssertTrue(agent.runtimeHost === outgoingHost)

            let expectedRefusalMessage = "Agent Mode could not start for this workspace. Use Retry in Agent Mode, then run this command again."
            if case let .invalidParams(message)? = agent.workspaceActivationRefusalMCPError(expectedWorkspaceID: workspaceB.id) {
                XCTAssertEqual(message, expectedRefusalMessage)
            } else {
                XCTFail("Expected activation refusal error for active refused workspace")
            }
            if case let .invalidParams(message)? = agent.workspaceActivationRefusalMCPError(expectedWorkspaceID: nil) {
                XCTAssertEqual(message, expectedRefusalMessage)
            } else {
                XCTFail("Expected activation refusal error when expectedWorkspaceID is nil")
            }
            XCTAssertNil(agent.workspaceActivationRefusalMCPError(expectedWorkspaceID: workspaceA.id))

            let service = AgentRunMCPToolService(
                toolName: MCPWindowToolName.agentRun,
                captureRequestMetadata: { .init(connectionID: nil, clientName: nil, windowID: window.windowID) },
                requireTargetWindow: { window },
                resolveRequestedTabID: { _ in nil },
                resolveSpawnParentSourceTabID: { _ in nil },
                resolveSpawnParentSessionID: { _, _ in nil },
                withHeartbeat: { _, _, _, _, operation in try await operation() },
                startRun: { _, _, _, _, _, _, _, _, _, _, _, _, _ in
                    throw MCPError.internalError("Unexpected run dispatch")
                }
            )

            for request: [String: Value] in [
                ["op": .string("poll"), "session_id": .string(unregisteredSessionID.uuidString)],
                ["op": .string("wait"), "session_id": .string(unregisteredSessionID.uuidString), "timeout": .int(1)],
                [
                    "op": .string("poll"),
                    "session_ids": .array([.string(liveSessionID.uuidString), .string(unregisteredSessionID.uuidString)])
                ],
                [
                    "op": .string("wait"),
                    "session_ids": .array([.string(liveSessionID.uuidString), .string(unregisteredSessionID.uuidString)]),
                    "timeout": .int(1)
                ]
            ] {
                do {
                    _ = try await service.execute(args: request)
                    XCTFail("Expected activation refusal error for unregistered request \(request)")
                } catch {
                    guard case let MCPError.invalidParams(message) = error else {
                        return XCTFail("Unexpected error for unregistered request: \(error)")
                    }
                    XCTAssertEqual(message, expectedRefusalMessage)
                }
            }

            for request: [String: Value] in [
                ["op": .string("poll"), "session_id": .string(liveSessionID.uuidString)],
                ["op": .string("wait"), "session_id": .string(liveSessionID.uuidString), "timeout": .int(1)]
            ] {
                let value = try await service.execute(args: request)
                XCTAssertEqual(value.objectValue?["session_id"], .string(liveSessionID.uuidString))
                XCTAssertEqual(value.objectValue?["status"], .string("waiting_for_input"))
            }

            for request: [String: Value] in [
                ["op": .string("poll"), "session_id": .string(terminalSessionID.uuidString)],
                ["op": .string("wait"), "session_id": .string(terminalSessionID.uuidString), "timeout": .int(1)]
            ] {
                let value = try await service.execute(args: request)
                XCTAssertEqual(value.objectValue?["session_id"], .string(terminalSessionID.uuidString))
                XCTAssertEqual(value.objectValue?["status"], .string("completed"))
                XCTAssertEqual(value.objectValue?["assistant_text"], .string("Terminal authoritative result"))
            }

            let multiPoll = try await service.execute(args: [
                "op": .string("poll"),
                "session_ids": .array([.string(liveSessionID.uuidString), .string(terminalSessionID.uuidString)])
            ])
            let polledSnapshots = try XCTUnwrap(multiPoll.objectValue?["snapshots"]?.arrayValue)
            XCTAssertEqual(polledSnapshots.count, 2)
            XCTAssertEqual(polledSnapshots[0].objectValue?["session_id"], .string(liveSessionID.uuidString))
            XCTAssertEqual(polledSnapshots[0].objectValue?["status"], .string("waiting_for_input"))
            XCTAssertEqual(polledSnapshots[1].objectValue?["session_id"], .string(terminalSessionID.uuidString))
            XCTAssertEqual(polledSnapshots[1].objectValue?["status"], .string("completed"))

            let multiWait = try await service.execute(args: [
                "op": .string("wait"),
                "session_ids": .array([.string(liveSessionID.uuidString), .string(terminalSessionID.uuidString)]),
                "timeout": .int(1)
            ])
            XCTAssertEqual(multiWait.objectValue?["session_id"], .string(liveSessionID.uuidString))
            XCTAssertEqual(multiWait.objectValue?["status"], .string("waiting_for_input"))
        }

        private struct Fixture {
            let runtime: MCPDomainRuntime
            let client: DomainWorkspaceAuthorityClient
            let manager: WorkspaceManagerViewModel
            let prompt: PromptViewModel
            let workspaceA: WorkspaceModel
            let workspaceB: WorkspaceModel
            let workspaceAURL: URL
            let workspaceBURL: URL
            let profileIdentifier: String
            let runtimeStorageDirectory: URL
            let identity: AgentProvisionalAdmissionIdentity
            let leftTab: ComposeTabState
            let rightTab: ComposeTabState
        }

        private func makeAgentModeViewModel(
            for fixture: Fixture,
            indexEntries: [UUID: AgentSessionIndexEntry] = [:]
        ) -> AgentModeViewModel {
            let viewModel = AgentModeViewModel(
                testWorkspacePath: storageRoot.path,
                codexControllerFactory: { _, _, _, _, _, _ in
                    AgentAdmissionNoopCodexController()
                },
                testWorkspaceFileContextStore: fixture.prompt.workspaceFileContextStore
            )
            viewModel.test_setSidebarAutoArchiveDependencies(
                promptManager: fixture.prompt,
                workspaceManager: fixture.manager
            )
            let owner = AgentModeViewModel.SessionIndexOwner(
                workspaceID: fixture.workspaceA.id,
                activationEpoch: 1
            )
            viewModel.test_installSessionIndexSnapshot(
                indexEntries,
                owner: owner,
                latestOwner: owner,
                activeWorkspace: fixture.workspaceA
            )
            return viewModel
        }

        private func upsertIndexEntry(
            _ sessionID: UUID,
            tabID: UUID,
            parentSessionID: UUID? = nil,
            in viewModel: AgentModeViewModel
        ) -> AgentSessionIndexEntry {
            viewModel.upsertSessionIndex(
                sessionID: sessionID,
                tabID: tabID,
                name: "Admission recovery test",
                lastUserMessageAt: nil,
                savedAt: Date(timeIntervalSince1970: 1_800_000_500),
                lastRunStateRaw: AgentSessionRunState.idle.rawValue,
                itemCount: 0,
                agentKindRaw: "codex",
                agentModelRaw: "test-model",
                agentReasoningEffortRaw: nil,
                autoEditEnabled: false,
                parentSessionID: parentSessionID
            )
            return viewModel.test_ownerValidatedSessionIndex[sessionID]!
        }

        private func persistSessionArtifact(
            sessionID: UUID,
            tabID: UUID,
            in fixture: Fixture
        ) async throws -> URL {
            let session = AgentSession(
                id: sessionID,
                workspaceID: fixture.workspaceA.id,
                composeTabID: tabID,
                name: "Admission recovery payload",
                agentKind: AgentProviderKind.codexExec.rawValue,
                agentModel: "test-model",
                autoEditEnabled: false
            )
            return try await AgentSessionDataService.shared.saveAgentSession(
                session, for: fixture.workspaceA,
                preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: 0
            )
        }

        private func makeFixture(
            coordinator: WorkspaceAgentAdmissionCoordinator = .shared,
            leftName: String = "Left",
            leftIsDraft: Bool = false
        ) async throws -> Fixture {
            let sessionID = UUID()
            let provisional = ComposeTabState(
                name: "Provisional",
                isPinned: true,
                activeAgentSessionID: sessionID,
                promptText: "remove only me"
            )
            var left = ComposeTabState(
                name: leftName,
                selection: StoredSelection(selectedPaths: ["/tmp/left"]),
                promptText: "left prompt"
            )
            left.isForegroundAgentDraft = leftIsDraft
            left.isPinned = leftIsDraft
            let right = ComposeTabState(
                name: "Right",
                selection: StoredSelection(selectedPaths: ["/tmp/right"]),
                promptText: "right prompt"
            )
            let workspaceA = WorkspaceModel(
                name: "Recovery A",
                repoPaths: ["/tmp/recovery-a"],
                lastSearchQuery: "keep search",
                selectedMetaPromptIDs: [UUID()],
                isHiddenInMenus: true,
                composeTabs: [left, provisional, right],
                activeComposeTabID: provisional.id
            )
            let workspaceBTab = ComposeTabState(name: "Unrelated", promptText: "untouched")
            let workspaceB = WorkspaceModel(
                name: "Recovery B",
                repoPaths: ["/tmp/recovery-b"],
                currentPromptText: "unrelated workspace",
                composeTabs: [workspaceBTab],
                activeComposeTabID: workspaceBTab.id
            )
            let workspaceAURL = try writeWorkspace(workspaceA)
            let workspaceBURL = try writeWorkspace(workspaceB)
            try writeIndex([workspaceA, workspaceB])

            let profileIdentifier = "agent-admission-recovery-\(UUID().uuidString)"
            let runtimeStorageDirectory = storageRoot.appendingPathComponent(
                "runtime-state-\(UUID().uuidString)",
                isDirectory: true
            )
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: profileIdentifier,
                storageDirectory: runtimeStorageDirectory,
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events-\(UUID().uuidString)", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp-\(UUID().uuidString)", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            runtimes.append(runtime)
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -882)
            let (manager, prompt) = makeManager(client: client, coordinator: coordinator)
            await manager.awaitInitialized()
            // Match production adoption before any recovery or later local mutation: authority
            // metadata alone does not prove that this manager installed the canonical document.
            let catalog = await client.snapshot()
            let decoded = try catalog.workspaces.map { try manager.decodeDomainWorkspaceCatalogRecord($0) }
            let receipt = try XCTUnwrap(manager.applyDomainWorkspaceCatalog(
                catalog,
                projection: .full(decoded),
                preferredActiveWorkspaceID: nil,
                rootMapPolicy: .snapshotMetadata
            ).receipt)
            XCTAssertEqual(receipt.kind, .full)
            return Fixture(
                runtime: runtime,
                client: client,
                manager: manager,
                prompt: prompt,
                workspaceA: workspaceA.registered(at: workspaceAURL),
                workspaceB: workspaceB.registered(at: workspaceBURL),
                workspaceAURL: workspaceAURL,
                workspaceBURL: workspaceBURL,
                profileIdentifier: profileIdentifier,
                runtimeStorageDirectory: runtimeStorageDirectory,
                identity: AgentProvisionalAdmissionIdentity(
                    recoveryID: UUID(),
                    workspaceID: workspaceA.id,
                    tabID: provisional.id,
                    sessionID: sessionID,
                    replacementTabID: UUID()
                ),
                leftTab: left,
                rightTab: right
            )
        }

        /// Active, fully persisted workspace A: canonical clean, local state version saved, and no
        /// unsaved presentation publication.
        private func establishCleanActiveWorkspaceBaseline(
            coordinator: WorkspaceAgentAdmissionCoordinator = .shared
        ) async throws -> Fixture {
            let fixture = try await makeFixture(coordinator: coordinator)
            let workspaceID = fixture.workspaceA.id
            fixture.manager.activeWorkspace = fixture.workspaceA
            fixture.prompt.loadComposeTabsFromWorkspace(fixture.workspaceA)
            await fixture.manager.debugDrainScheduledSaves()
            let baseline = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: workspaceID,
                source: .pollTimer,
                allowRetainedAgentAdmissionRecoveryRetry: false
            )
            switch baseline {
            case .persisted, .notRequired:
                break
            case .rejected:
                XCTFail("Baseline save must succeed: \(baseline)")
            }
            await fixture.manager.debugDrainScheduledSaves()
            await fixture.manager.debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: workspaceID)

            let snapshot = await fixture.client.canonicalWorkspaceSnapshot(workspaceID)
            XCTAssertNil(try XCTUnwrap(snapshot).revisions.dirtyRevision)
            XCTAssertEqual(
                fixture.manager.debugLastSavedVersionForWorkspace(workspaceID),
                fixture.manager.debugStateVersionForWorkspace(workspaceID)
            )
            XCTAssertFalse(fixture.manager.debugHasUnsavedWorkingPublication(workspaceID))
            return fixture
        }

        /// A real UI configuration edit that is persisted only by capture, without a dirty-version
        /// debounce. This preserves the interrupted-save case where the local version looks saved.
        private func prepareCaptureOnlyUIChange(
            manager: WorkspaceManagerViewModel,
            prompt: PromptViewModel,
            workspaceID: UUID,
            file: StaticString = #filePath,
            line: UInt = #line
        ) throws {
            let before = try XCTUnwrap(manager.workspace(withID: workspaceID), file: file, line: line)
            let stateVersion = manager.debugStateVersionForWorkspace(workspaceID)
            XCTAssertEqual(manager.activeWorkspace?.id, workspaceID, file: file, line: line)
            XCTAssertEqual(prompt.activeComposeTabID, before.activeComposeTabID, file: file, line: line)
            prompt.selectedChatPresetID = before.chatPresetId == ChatPreset.BuiltIn.chat.id
                ? ChatPreset.BuiltIn.manual.id : ChatPreset.BuiltIn.chat.id
            XCTAssertNotEqual(prompt.selectedChatPresetID, before.chatPresetId, file: file, line: line)
            XCTAssertEqual(manager.workspace(withID: workspaceID), before, file: file, line: line)
            XCTAssertEqual(manager.debugStateVersionForWorkspace(workspaceID), stateVersion, file: file, line: line)
        }

        /// Use the same full-document adoption boundary as the production presentation bridge.
        /// A metadata-only baseline cannot authorize a whole-document working publication.
        private func adoptFullCanonicalCatalog(
            client: DomainWorkspaceAuthorityClient,
            manager: WorkspaceManagerViewModel
        ) async throws {
            let catalog = await client.snapshot()
            let decoded = try catalog.workspaces.map { try manager.decodeDomainWorkspaceCatalogRecord($0) }
            let receipt = try XCTUnwrap(manager.applyDomainWorkspaceCatalog(
                catalog,
                projection: .full(decoded),
                preferredActiveWorkspaceID: manager.activeWorkspaceID,
                rootMapPolicy: .snapshotMetadata
            ).receipt)
            XCTAssertEqual(receipt.kind, .full)
        }

        /// #1089 wedge owned by `manager`: canonical is dirty with no live save at exactly the
        /// revision this window committed, while its local state version alone looks saved.
        @discardableResult
        private func assertOwnedInterruptedWedge(
            _ fixture: Fixture,
            manager: WorkspaceManagerViewModel? = nil,
            workspaceID: UUID,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws -> DomainWorkspaceSnapshot {
            let manager = manager ?? fixture.manager
            let admission = await fixture.client.agentAdmissionSnapshot(workspaceID)
            let wedged = try XCTUnwrap(admission.snapshot, file: file, line: line)
            let captured = try manager.decodeDomainWorkspaceCatalogRecord(wedged)
            XCTAssertEqual(
                captured.chatPresetId, manager.promptViewModel.selectedChatPresetID,
                "The interrupted publication contains the real capture-only UI edit.",
                file: file, line: line
            )
            XCTAssertNotNil(wedged.revisions.dirtyRevision, file: file, line: line)
            XCTAssertEqual(admission.diagnostic.admissionState, .dirtyWithoutLiveSave, file: file, line: line)
            XCTAssertEqual(admission.diagnostic.pendingSaveCount, 0, file: file, line: line)
            XCTAssertEqual(admission.diagnostic.pendingSaveState, .none, file: file, line: line)
            XCTAssertEqual(
                manager.debugLastSavedVersionForWorkspace(workspaceID),
                manager.debugStateVersionForWorkspace(workspaceID),
                "Precondition: the local state version alone looks saved.",
                file: file,
                line: line
            )
            XCTAssertTrue(manager.debugHasUnsavedWorkingPublication(workspaceID), file: file, line: line)
            XCTAssertEqual(
                manager.debugOwnWorkingCommitRevision(workspaceID),
                wedged.revisions.workingRevision,
                "The dirty revision is exactly this window's own commit.",
                file: file,
                line: line
            )
            return wedged
        }

        /// Convergence persists exactly the wedged bytes: no new working revision, nothing lost.
        private func assertConvergedToWedgedRevision(
            _ fixture: Fixture,
            manager: WorkspaceManagerViewModel? = nil,
            workspaceID: UUID,
            wedged: DomainWorkspaceSnapshot,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let manager = manager ?? fixture.manager
            let convergedSnapshot = await fixture.client.canonicalWorkspaceSnapshot(workspaceID)
            let converged = try XCTUnwrap(convergedSnapshot, file: file, line: line)
            XCTAssertNil(converged.revisions.dirtyRevision, file: file, line: line)
            XCTAssertEqual(converged.revisions.workingRevision, wedged.revisions.workingRevision, file: file, line: line)
            XCTAssertEqual(converged.revisions.savedRevision, wedged.revisions.workingRevision, file: file, line: line)
            XCTAssertEqual(converged.document.contentDigest, wedged.document.contentDigest, file: file, line: line)
            XCTAssertFalse(manager.debugHasUnsavedWorkingPublication(workspaceID), file: file, line: line)
            let trace = await fixture.client.store.transitionDiagnostics(workspaceID)
            XCTAssertEqual(
                trace.last { $0.operation == .saveWorkspace }?.transition,
                .saveCompleted,
                file: file,
                line: line
            )
        }

        private func assertAdmissionPasses(
            _ fixture: Fixture,
            manager: WorkspaceManagerViewModel? = nil,
            workspaceID: UUID,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let manager = manager ?? fixture.manager
            var invoked = false
            _ = try await manager.withAgentSessionAdmission(
                workspaceID: workspaceID, admissionID: UUID(), refreshCanonicalState: true, kind: .freshTab
            ) { invoked = true }
            XCTAssertTrue(invoked, file: file, line: line)
            let trace = await fixture.client.store.transitionDiagnostics(workspaceID)
            XCTAssertEqual(trace.last?.transition, .admissionPassed, file: file, line: line)
        }

        private struct AdmissionRejection {
            let error: NSError
            let evidence: DomainWorkspaceTransitionDiagnostic
        }

        @discardableResult
        private func assertAdmissionRejectsDirtyCanonical(
            _ fixture: Fixture,
            manager: WorkspaceManagerViewModel? = nil,
            workspaceID: UUID,
            expectedState: DomainWorkspaceTransitionDiagnostic.AdmissionState = .dirtyWithoutLiveSave,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws -> AdmissionRejection {
            let manager = manager ?? fixture.manager
            var invoked = false
            do {
                _ = try await manager.withAgentSessionAdmission(
                    workspaceID: workspaceID, admissionID: UUID(), refreshCanonicalState: true, kind: .freshTab
                ) { invoked = true }
                XCTFail("Dirty canonical state must reject admission", file: file, line: line)
            } catch {
                XCTAssertFalse(invoked, file: file, line: line)
                let error = error as NSError
                XCTAssertEqual(error.domain, "RepoPrompt.AgentAdmission", file: file, line: line)
                XCTAssertEqual(error.code, 2, file: file, line: line)
                XCTAssertTrue(error.localizedDescription.contains("unsaved changes"), file: file, line: line)
                let json = try XCTUnwrap(
                    error.localizedDescription.components(separatedBy: " Canonical diagnostic: ").last,
                    file: file,
                    line: line
                )
                let evidence = try JSONDecoder().decode(DomainWorkspaceTransitionDiagnostic.self, from: Data(json.utf8))
                XCTAssertEqual(evidence.admissionState, expectedState, file: file, line: line)
                return AdmissionRejection(error: error, evidence: evidence)
            }
            throw NSError(domain: "AgentAdmissionRecoveryTests", code: 1)
        }

        private func assertNotOwnedRejection(
            _ rejection: AdmissionRejection,
            fixture: Fixture,
            extra: [String] = [],
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            XCTAssertEqual(
                rejection.error.userInfo[WorkspaceManagerViewModel.agentAdmissionCanonicalOwnershipKey] as? String,
                "not_owned_by_window",
                file: file,
                line: line
            )
            XCTAssertNil(
                rejection.error.userInfo[WorkspaceManagerViewModel.agentAdmissionConvergenceFailureCategoryKey],
                file: file,
                line: line
            )
            XCTAssertTrue(
                rejection.error.localizedDescription.contains("not owned by this window"),
                file: file,
                line: line
            )
            assertNoPrivateDetails(rejection.error, fixture: fixture, extra: extra, file: file, line: line)
        }

        private func assertNoPrivateDetails(
            _ error: NSError,
            fixture: Fixture,
            extra: [String] = [],
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            let secrets = [
                fixture.workspaceA.name,
                fixture.workspaceAURL.path,
                fixture.leftTab.promptText,
                fixture.rightTab.promptText
            ] + extra
            for secret in secrets {
                XCTAssertFalse(error.localizedDescription.contains(secret), secret, file: file, line: line)
            }
        }

        private func installFirstAuthoritySaveGate(_ fixture: Fixture) async -> FirstAuthoritySaveGate {
            let gate = FirstAuthoritySaveGate()
            await fixture.client.store.testSetBeforeSavedPersistence { _ in
                await withTaskCancellationHandler {
                    await gate.enterFirst()
                } onCancel: {
                    Task { await gate.releaseForCancellation() }
                }
            }
            return gate
        }

        /// Bounded wait on a monotonic condition; fails instead of hanging.
        private func waitUntil(
            _ description: String,
            timeout: Duration = .seconds(10),
            file: StaticString = #filePath,
            line: UInt = #line,
            _ condition: @MainActor () async -> Bool
        ) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while await !condition() {
                guard ContinuousClock.now < deadline else {
                    XCTFail("Timed out waiting for: \(description)", file: file, line: line)
                    throw NSError(domain: "AgentAdmissionRecoveryTests.waitUntil", code: 1)
                }
                try await Task.sleep(for: .milliseconds(2))
            }
        }

        private func assertSaveGenerationCompleted(
            _ fixture: Fixture,
            workspaceID: UUID,
            generation: UInt64,
            _ message: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let terminals: Set<DomainWorkspaceTransitionDiagnostic.Transition> = [
                .saveCompleted, .saveCancelled, .saveFailed, .saveSuperseded
            ]
            let trace = await fixture.client.store.transitionDiagnostics(workspaceID)
            let terminal = trace.last {
                $0.operation == .saveWorkspace && $0.saveGeneration == generation && terminals.contains($0.transition)
            }
            XCTAssertEqual(terminal?.transition, .saveCompleted, message, file: file, line: line)
        }

        private func assertCanonicalCleanContainingTab(
            _ fixture: Fixture,
            workspaceID: UUID,
            tabID: UUID,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let admission = await fixture.client.agentAdmissionSnapshot(workspaceID)
            let snapshot = try XCTUnwrap(admission.snapshot, file: file, line: line)
            XCTAssertNil(snapshot.revisions.dirtyRevision, "Canonical must not be left dirty.", file: file, line: line)
            XCTAssertEqual(admission.diagnostic.pendingSaveCount, 0, file: file, line: line)
            let canonical = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: snapshot.document.documentBytes,
                fileURL: snapshot.document.fileURL
            )
            XCTAssertTrue(canonical.composeTabs.contains { $0.id == tabID }, file: file, line: line)
        }

        private func withFreshRuntime<T>(
            for fixture: Fixture,
            operation: (DomainWorkspaceAuthorityClient) async throws -> T
        ) async throws -> T {
            _ = await fixture.runtime.shutdown()
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: fixture.profileIdentifier,
                storageDirectory: fixture.runtimeStorageDirectory,
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent(
                    "events-fresh-\(UUID().uuidString)",
                    isDirectory: true
                ),
                temporaryDirectory: storageRoot.appendingPathComponent(
                    "tmp-fresh-\(UUID().uuidString)",
                    isDirectory: true
                ),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            runtimes.append(runtime)
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -884)
            do {
                let result = try await operation(client)
                _ = await runtime.shutdown()
                return result
            } catch {
                _ = await runtime.shutdown()
                throw error
            }
        }

        private func makeCompetingClient(
            _ fixture: Fixture
        ) async throws -> DomainWorkspaceAuthorityClient {
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: fixture.profileIdentifier,
                storageDirectory: fixture.runtimeStorageDirectory,
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent(
                    "events-competitor-\(UUID().uuidString)",
                    isDirectory: true
                ),
                temporaryDirectory: storageRoot.appendingPathComponent(
                    "tmp-competitor-\(UUID().uuidString)",
                    isDirectory: true
                ),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            runtimes.append(runtime)
            return DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -883)
        }

        private func commitCanonicalSuccessor(
            client: DomainWorkspaceAuthorityClient,
            fixture: Fixture,
            sessionID: UUID,
            marker: String
        ) async throws -> DomainWorkspaceSnapshot {
            for _ in 0 ..< 3 {
                _ = await client.reloadExternalChanges()
                let beforeValue = await client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
                let before = try XCTUnwrap(beforeValue)
                var successor = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: before.document.documentBytes,
                    fileURL: before.document.fileURL
                )
                if let provisionalIndex = successor.composeTabs.firstIndex(where: {
                    $0.id == fixture.identity.tabID
                }) {
                    successor.composeTabs[provisionalIndex].activeAgentSessionID = sessionID
                    successor.composeTabs[provisionalIndex].promptText = marker
                } else {
                    successor.composeTabs.insert(
                        ComposeTabState(
                            id: fixture.identity.tabID,
                            name: "Canonical successor",
                            activeAgentSessionID: sessionID,
                            promptText: marker
                        ),
                        at: min(1, successor.composeTabs.count)
                    )
                }
                successor.activeComposeTabID = fixture.identity.tabID
                let working = try await client.replaceWorking(
                    successor,
                    fileURL: fixture.workspaceAURL,
                    expectedWorkspaceRevision: before.revisions.workingRevision
                )
                if working.disposition == .conflict,
                   working.errorCode == .stateConflict
                {
                    continue
                }
                guard working.disposition == .applied || working.disposition == .unchanged else {
                    throw NSError(
                        domain: "AgentAdmissionRecoveryTests.CompetingWriter",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "working disposition \(working.disposition)"]
                    )
                }
                let saved = try await client.save(
                    successor,
                    fileURL: fixture.workspaceAURL,
                    expectedWorkspaceRevision: working.after?.workingRevision
                        ?? working.workspace?.revisions.workingRevision,
                    expectedContentDigest: working.resultingDigest
                )
                guard saved.disposition == .applied || saved.disposition == .unchanged else {
                    throw NSError(
                        domain: "AgentAdmissionRecoveryTests.CompetingWriter",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "save disposition \(saved.disposition)"]
                    )
                }
                let finalValue = await client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
                return try XCTUnwrap(finalValue)
            }
            throw NSError(
                domain: "AgentAdmissionRecoveryTests.CompetingWriter",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "unable to acquire successor revision"]
            )
        }

        private func assertSuccessorProjection(
            _ fixture: Fixture,
            sessionID: UUID,
            marker: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) throws {
            let managerWorkspace = try XCTUnwrap(
                fixture.manager.workspace(withID: fixture.workspaceA.id),
                file: file,
                line: line
            )
            XCTAssertTrue(managerWorkspace.composeTabs.contains {
                $0.id == fixture.identity.tabID
                    && $0.activeAgentSessionID == sessionID
                    && $0.promptText == marker
            }, file: file, line: line)
            XCTAssertTrue(fixture.prompt.currentComposeTabs.contains {
                $0.id == fixture.identity.tabID
                    && $0.activeAgentSessionID == sessionID
                    && $0.promptText == marker
            }, file: file, line: line)
            XCTAssertTrue(fixture.prompt.sidebarWorkspaceSnapshot?.composeTabs.contains {
                $0.id == fixture.identity.tabID
                    && $0.activeAgentSessionID == sessionID
                    && $0.promptText == marker
            } == true, file: file, line: line)
            XCTAssertFalse(managerWorkspace.composeTabs.contains {
                $0.activeAgentSessionID == fixture.identity.sessionID
            }, file: file, line: line)
            XCTAssertFalse(fixture.prompt.currentComposeTabs.contains {
                $0.activeAgentSessionID == fixture.identity.sessionID
            }, file: file, line: line)
        }

        private func publishOrdinarySuccessorEdit(
            _ fixture: Fixture,
            successorSessionID: UUID,
            marker: String
        ) async throws {
            let index = try XCTUnwrap(fixture.manager.workspaces.firstIndex {
                $0.id == fixture.workspaceA.id
            })
            fixture.manager.workspaces[index].lastSearchQuery = marker
            fixture.manager.markWorkspaceDirty(workspaceID: fixture.workspaceA.id)
            await fixture.manager.debugPublishWorkingDocumentToDomainAuthority(
                fixture.manager.workspaces[index]
            )
            let save = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspaceA.id,
                source: WorkspaceSaveSource("successorConflictOrdinarySave")
            )
            XCTAssertTrue(save.acceptedForLifecycleAdmission)

            let canonical = try await canonicalModel(fixture)
            let disk = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            for workspace in [canonical, disk] {
                XCTAssertEqual(workspace.lastSearchQuery, marker)
                XCTAssertTrue(workspace.composeTabs.contains {
                    $0.id == fixture.identity.tabID
                        && $0.activeAgentSessionID == successorSessionID
                })
                XCTAssertFalse(workspace.composeTabs.contains {
                    $0.activeAgentSessionID == fixture.identity.sessionID
                })
            }
        }

        private func makeManager(
            client: DomainWorkspaceAuthorityClient?,
            windowID: Int = -882,
            coordinator: WorkspaceAgentAdmissionCoordinator = .shared
        ) -> (WorkspaceManagerViewModel, PromptViewModel) {
            let keyManager = KeyManager(
                secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
            )
            let aiQueriesService = AIQueriesService(keyManager: keyManager)
            let fileManager = WorkspaceFilesViewModel()
            let apiSettings = APISettingsViewModel(
                aiQueriesService: aiQueriesService,
                keyManager: keyManager,
                loadStoredDataOnInit: false
            )
            let prompt = PromptViewModel(
                fileManager: fileManager,
                apiSettingsViewModel: apiSettings,
                windowID: windowID,
                settingsManager: WindowSettingsManager(windowID: windowID)
            )
            let manager = WorkspaceManagerViewModel(
                fileManager: fileManager,
                promptViewModel: prompt,
                domainWorkspaceAuthorityClient: client,
                workspaceAgentAdmissionCoordinator: coordinator,
                performInitialWorkspaceActivation: false
            )
            managers.append(manager)
            return (manager, prompt)
        }

        private func writeWorkspace(_ workspace: WorkspaceModel) throws -> URL {
            let url = storageRoot
                .appendingPathComponent(
                    DomainWorkspaceStoragePath.directoryName(name: workspace.name, id: workspace.id),
                    isDirectory: true
                )
                .appendingPathComponent("workspace.json")
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(workspace).write(to: url, options: .atomic)
            return url
        }

        private func writeIndex(_ workspaces: [WorkspaceModel]) throws {
            let entries = workspaces.map {
                WorkspaceIndexEntry(
                    id: $0.id,
                    name: $0.name,
                    customStoragePath: $0.customStoragePath,
                    isSystemWorkspace: $0.isSystemWorkspace,
                    isHiddenInMenus: $0.isHiddenInMenus
                )
            }
            try JSONEncoder().encode(entries).write(
                to: storageRoot.appendingPathComponent("workspacesIndex.json"),
                options: .atomic
            )
        }

        /// The commit an agent host makes after a file read: one tab's selection, `.appMCP` origin.
        @discardableResult
        private func commitAgentToolSelection(
            _ fixture: Fixture,
            path: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws -> DomainWorkspaceSnapshot {
            let store = fixture.runtime.workspaceStore
            let beforeValue = await store.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let before = try XCTUnwrap(beforeValue, file: file, line: line)
            var workspace = try await canonicalModel(fixture)
            let index = try XCTUnwrap(
                workspace.composeTabs.firstIndex { $0.id == fixture.rightTab.id }, file: file, line: line
            )
            workspace.composeTabs[index].selection = StoredSelection(selectedPaths: [path])
            let context = try XCTUnwrap(
                before.contexts.first { $0.metadata.identity.contextID == fixture.rightTab.id }, file: file, line: line
            )
            let outcome = try await store.replaceWorkingContext(
                document: .decode(documentBytes: JSONEncoder().encode(workspace), fileURL: before.document.fileURL),
                workspaceRevision: before.revisions.workingRevision,
                contextRevision: context.revisions.workingRevision,
                connectionID: UUID(),
                validatesOrigin: { true }
            )
            XCTAssertEqual(outcome.disposition, .applied, outcome.diagnostic ?? "", file: file, line: line)
            let written = try XCTUnwrap(outcome.workspace, file: file, line: line)
            XCTAssertNotNil(written.revisions.dirtyRevision, file: file, line: line)
            return written
        }

        private func assertAgentToolRevisionSaved(
            _ fixture: Fixture,
            written: DomainWorkspaceSnapshot,
            path: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let afterValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let after = try XCTUnwrap(afterValue, file: file, line: line)
            XCTAssertNil(after.revisions.dirtyRevision, file: file, line: line)
            XCTAssertEqual(after.revisions.savedRevision, written.revisions.workingRevision, file: file, line: line)
            XCTAssertEqual(after.document.contentDigest, written.document.contentDigest, file: file, line: line)
            let saved = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceAURL,
                scheduleNormalizationWriteback: false
            )
            XCTAssertEqual(
                saved.composeTabs.first { $0.id == fixture.rightTab.id }?.selection.selectedPaths, [path],
                file: file, line: line
            )
        }

        private func canonicalModel(_ fixture: Fixture) async throws -> WorkspaceModel {
            let snapshotValue = await fixture.client.canonicalWorkspaceSnapshot(fixture.workspaceA.id)
            let snapshot = try XCTUnwrap(snapshotValue)
            return try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: snapshot.document.documentBytes,
                fileURL: snapshot.document.fileURL
            )
        }

        private func assertNonComposeFieldsEqual(
            _ recovered: WorkspaceModel,
            _ original: WorkspaceModel,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            var normalizedRecovered = recovered
            normalizedRecovered.composeTabs = original.composeTabs
            normalizedRecovered.activeComposeTabID = original.activeComposeTabID
            normalizedRecovered.dateModified = original.dateModified
            XCTAssertEqual(normalizedRecovered, original, file: file, line: line)
        }
    }

    private final class AgentAdmissionNoopCodexController: CodexSessionControlling {
        private(set) var hasActiveThread = false

        var events: AsyncStream<CodexNativeSessionController.Event> {
            AsyncStream { _ in }
        }

        func ensureEventsStreamReady() {}

        func startOrResume(
            existing: CodexNativeSessionController.SessionRef?,
            baseInstructions: String
        ) async throws -> CodexNativeSessionController.SessionRef {
            try await startOrResume(
                existing: existing,
                baseInstructions: baseInstructions,
                model: nil,
                reasoningEffort: nil,
                serviceTier: nil
            )
        }

        func startOrResume(
            existing: CodexNativeSessionController.SessionRef?,
            baseInstructions: String,
            model: String?,
            reasoningEffort: String?
        ) async throws -> CodexNativeSessionController.SessionRef {
            try await startOrResume(
                existing: existing,
                baseInstructions: baseInstructions,
                model: model,
                reasoningEffort: reasoningEffort,
                serviceTier: nil
            )
        }

        func startOrResume(
            existing _: CodexNativeSessionController.SessionRef?,
            baseInstructions _: String,
            model: String?,
            reasoningEffort: String?,
            serviceTier _: String?
        ) async throws -> CodexNativeSessionController.SessionRef {
            hasActiveThread = true
            return CodexNativeSessionController.SessionRef(
                conversationID: "agent-admission-test",
                rolloutPath: nil,
                model: model,
                reasoningEffort: reasoningEffort
            )
        }

        func readThreadSnapshot(
            includeTurns _: Bool,
            timeout _: TimeInterval?
        ) async throws -> CodexNativeSessionController.ThreadSnapshot {
            CodexNativeSessionController.ThreadSnapshot(
                conversationID: "agent-admission-test",
                rolloutPath: nil,
                model: nil,
                reasoningEffort: nil,
                runtimeStatus: .idle,
                currentTurnID: nil,
                activeTurnIDs: [],
                latestTurnStatus: nil
            )
        }

        func setThreadName(_: String, threadID _: String?) async throws {}

        func startUserTurn(
            text _: String,
            attachments _: [AgentFileAttachment],
            model _: String?,
            reasoningEffort _: String?,
            serviceTier _: String?
        ) async throws -> CodexTurnStartReceipt {
            CodexTurnStartReceipt(provisionalSubmissionID: "agent-admission-test")
        }

        func steerUserTurn(
            text _: String,
            attachments _: [AgentFileAttachment],
            expectedTurnID: String
        ) async throws -> CodexTurnSteerReceipt {
            CodexTurnSteerReceipt(acceptedTurnID: expectedTurnID)
        }

        func prepareLifecycleAuthorityReconciliationAfterAcceptedMismatch(
            expectedCurrentTurnID _: String,
            acceptedDispatchTurnID _: String
        ) async -> Bool {
            true
        }

        func interruptUserTurn(expectedTurnID: String) async throws -> CodexTurnInterruptReceipt {
            CodexTurnInterruptReceipt(interruptedTurnID: expectedTurnID)
        }

        func interruptUserTurn(expectedThreadID _: String, expectedTurnID: String, answering _: CodexServerRequestReceipt) async throws -> CodexTurnInterruptReceipt {
            CodexTurnInterruptReceipt(interruptedTurnID: expectedTurnID)
        }

        func reconcileAndInterruptCurrentTurn() async throws -> CodexTurnInterruptReceipt {
            CodexTurnInterruptReceipt(interruptedTurnID: "agent-admission-test")
        }

        func compactThread() async throws {}

        func getThreadGoal() async throws -> CodexNativeSessionController.ThreadGoal? {
            nil
        }

        func setThreadGoalObjective(_: String) async throws -> CodexNativeSessionController.ThreadGoal {
            throw CancellationError()
        }

        func setThreadGoalStatus(
            _: CodexNativeSessionController.ThreadGoalStatus
        ) async throws -> CodexNativeSessionController.ThreadGoal {
            throw CancellationError()
        }

        func clearThreadGoal() async throws -> Bool {
            false
        }

        func pendingTurnFailure(
            turnID _: String?
        ) async -> CodexNativeSessionController.TurnFailure? {
            nil
        }

        func acknowledgePendingTurnFailure(
            turnID _: String?,
            failure _: CodexNativeSessionController.TurnFailure
        ) async {}

        func cancelCurrentTurn() async {}
        func shutdown() async {}
        func respondToServerRequest(receipt _: CodexServerRequestReceipt, result _: [String: Any]) async -> CodexServerResponseDelivery {
            .written
        }
    }
#endif
