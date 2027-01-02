import AppKit
import Observation
import os
@testable import RepoPromptApp
@testable import RepoPromptWorkspaceContext
import SwiftUI
import XCTest

@MainActor
final class AgentContextDrawerUIStoreTests: XCTestCase {
    func testPresentationStateDefaultsTogglesAndRetainsRuntimeValues() {
        let store = AgentContextDrawerUIStore()

        XCTAssertFalse(store.isPresented)
        XCTAssertFalse(store.presentation.isPresented)
        XCTAssertEqual(store.activeTab, .files)
        XCTAssertEqual(store.detail.activeTab, .files)
        XCTAssertEqual(store.filesSubtab, .files)
        XCTAssertEqual(store.detail.filesSubtab, .files)
        XCTAssertEqual(store.fileFilterText, "")
        XCTAssertEqual(store.detail.fileFilterText, "")
        XCTAssertEqual(store.selectionSort, .tokensDescending)
        XCTAssertEqual(store.detail.selectionSort, .tokensDescending)
        XCTAssertEqual(AgentContextDrawerUIStore.SelectionSort.allCases.map(\.label), [
            "Name A→Z",
            "Name Z→A",
            "Tokens ↓",
            "Tokens ↑"
        ])

        store.open()
        XCTAssertTrue(store.isPresented)
        XCTAssertTrue(store.presentation.isPresented)
        XCTAssertEqual(store.activeTab, .files)

        store.activeTab = .builder
        store.filesSubtab = .codemaps
        store.fileFilterText = "Sources"
        store.selectionSort = .nameAscending
        store.close()
        store.open()
        XCTAssertTrue(store.isPresented)
        XCTAssertEqual(store.activeTab, .builder)
        XCTAssertEqual(store.detail.activeTab, .builder)
        XCTAssertEqual(store.filesSubtab, .codemaps)
        XCTAssertEqual(store.detail.filesSubtab, .codemaps)
        XCTAssertEqual(store.fileFilterText, "Sources")
        XCTAssertEqual(store.detail.fileFilterText, "Sources")
        XCTAssertEqual(store.selectionSort, .nameAscending)
        XCTAssertEqual(store.detail.selectionSort, .nameAscending)

        store.toggle(tab: .prompt)
        XCTAssertTrue(store.isPresented)
        XCTAssertEqual(store.activeTab, .prompt)

        store.toggle(tab: .prompt)
        XCTAssertFalse(store.isPresented)
        XCTAssertEqual(store.activeTab, .prompt)

        let publicationStore = AgentContextDrawerUIStore()
        let presentationPublicationCount = OSAllocatedUnfairLock(initialState: 0)
        let filterPublicationCount = OSAllocatedUnfairLock(initialState: 0)
        let activeTabPublicationCount = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = publicationStore.presentation.isPresented
        } onChange: {
            presentationPublicationCount.withLock { $0 += 1 }
        }
        withObservationTracking {
            _ = publicationStore.detail.fileFilterText
        } onChange: {
            filterPublicationCount.withLock { $0 += 1 }
        }
        withObservationTracking {
            _ = publicationStore.detail.activeTab
        } onChange: {
            activeTabPublicationCount.withLock { $0 += 1 }
        }

        publicationStore.close()
        publicationStore.detail.fileFilterText = "Sources"
        publicationStore.detail.filesSubtab = .codemaps
        publicationStore.detail.selectionSort = .nameDescending
        XCTAssertEqual(presentationPublicationCount.withLock { $0 }, 0)
        XCTAssertEqual(filterPublicationCount.withLock { $0 }, 1)
        XCTAssertEqual(
            activeTabPublicationCount.withLock { $0 },
            0,
            "Per-property @Observable tracking on detail must not invalidate activeTab observers when filter/subtab/sort change"
        )

        publicationStore.open()
        XCTAssertEqual(presentationPublicationCount.withLock { $0 }, 1)
        XCTAssertEqual(filterPublicationCount.withLock { $0 }, 1)
        XCTAssertEqual(activeTabPublicationCount.withLock { $0 }, 0)

        publicationStore.detail.activeTab = .builder
        XCTAssertEqual(activeTabPublicationCount.withLock { $0 }, 1)

        withObservationTracking {
            _ = publicationStore.presentation.isPresented
        } onChange: {
            presentationPublicationCount.withLock { $0 += 1 }
        }
        publicationStore.open()
        XCTAssertEqual(presentationPublicationCount.withLock { $0 }, 1)
        publicationStore.close()
        XCTAssertEqual(presentationPublicationCount.withLock { $0 }, 2)
    }

    func testSelectionSortOrdersRowsDeterministically() throws {
        let rootA = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let rootB = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        let alphaAID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000101"))
        let alphaZID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000102"))
        let betaID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000103"))
        let omegaRootBID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000104"))
        let omegaRootAID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000105"))
        let gammaID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000106"))
        let unknownID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000107"))
        let zeroID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000108"))
        let rows = [
            makeRow(
                fileID: omegaRootBID,
                rootID: rootB,
                name: "Omega.swift",
                path: "Sources/Omega.swift",
                tokens: 1
            ),
            makeRow(
                fileID: alphaAID,
                rootID: rootA,
                name: "Alpha.swift",
                path: "Sources/A/Alpha.swift",
                tokens: 9
            ),
            makeRow(
                fileID: betaID,
                rootID: rootA,
                name: "Beta.swift",
                path: "Sources/Beta.swift",
                kind: .codemap,
                mode: .codemap,
                tokens: 20
            ),
            makeRow(
                fileID: alphaZID,
                rootID: rootA,
                name: "Alpha.swift",
                path: "Sources/Z/Alpha.swift",
                tokens: 4
            ),
            makeRow(
                fileID: omegaRootAID,
                rootID: rootA,
                name: "Omega.swift",
                path: "Sources/Omega.swift",
                tokens: 1
            ),
            makeRow(
                fileID: gammaID,
                rootID: rootB,
                name: "Gamma.swift",
                path: "Sources/Gamma.swift",
                tokens: 20
            ),
            makeRow(
                fileID: unknownID,
                rootID: rootA,
                name: "Delta.swift",
                path: "Sources/Delta.swift",
                metrics: .unknown
            ),
            makeRow(
                fileID: zeroID,
                rootID: rootA,
                name: "Zeta.swift",
                path: "Sources/Zeta.swift",
                tokens: 0
            )
        ]

        XCTAssertEqual(
            sortedPaths(rows, by: .tokensDescending),
            [
                "Sources/Beta.swift",
                "Sources/Gamma.swift",
                "Sources/A/Alpha.swift",
                "Sources/Z/Alpha.swift",
                "Sources/Omega.swift@00000000-0000-0000-0000-000000000001",
                "Sources/Omega.swift@00000000-0000-0000-0000-000000000002",
                "Sources/Delta.swift",
                "Sources/Zeta.swift"
            ]
        )
        XCTAssertEqual(
            sortedPaths(rows, by: .tokensAscending),
            [
                "Sources/Delta.swift",
                "Sources/Zeta.swift",
                "Sources/Omega.swift@00000000-0000-0000-0000-000000000001",
                "Sources/Omega.swift@00000000-0000-0000-0000-000000000002",
                "Sources/Z/Alpha.swift",
                "Sources/A/Alpha.swift",
                "Sources/Beta.swift",
                "Sources/Gamma.swift"
            ]
        )
        XCTAssertEqual(
            sortedPaths(rows, by: .nameAscending),
            [
                "Sources/A/Alpha.swift",
                "Sources/Z/Alpha.swift",
                "Sources/Beta.swift",
                "Sources/Delta.swift",
                "Sources/Gamma.swift",
                "Sources/Omega.swift@00000000-0000-0000-0000-000000000001",
                "Sources/Omega.swift@00000000-0000-0000-0000-000000000002",
                "Sources/Zeta.swift"
            ]
        )
        XCTAssertEqual(
            sortedPaths(rows, by: .nameDescending),
            [
                "Sources/Zeta.swift",
                "Sources/Omega.swift@00000000-0000-0000-0000-000000000001",
                "Sources/Omega.swift@00000000-0000-0000-0000-000000000002",
                "Sources/Gamma.swift",
                "Sources/Delta.swift",
                "Sources/Beta.swift",
                "Sources/Z/Alpha.swift",
                "Sources/A/Alpha.swift"
            ]
        )
    }

    private func sortedPaths(
        _ rows: [AgentContextExportRow],
        by sort: AgentContextDrawerUIStore.SelectionSort
    ) -> [String] {
        sort.sortedRows(rows).map { row in
            if row.displayPath == "Sources/Omega.swift" {
                return "\(row.displayPath)@\(row.rootID.uuidString)"
            }
            return row.displayPath
        }
    }

    private func makeRow(
        fileID: UUID,
        rootID: UUID,
        name: String,
        path: String,
        kind: AgentContextExportRow.Kind = .full,
        mode: PromptFileEntryMode = .fullFile,
        tokens: Int
    ) -> AgentContextExportRow {
        makeRow(
            fileID: fileID,
            rootID: rootID,
            name: name,
            path: path,
            kind: kind,
            mode: mode,
            metrics: .known(tokenCount: tokens, tokenPercentage: 0, lineCount: nil)
        )
    }

    private func makeRow(
        fileID: UUID,
        rootID: UUID,
        name: String,
        path: String,
        kind: AgentContextExportRow.Kind = .full,
        mode: PromptFileEntryMode = .fullFile,
        metrics: AgentContextExportRow.Metrics
    ) -> AgentContextExportRow {
        AgentContextExportRow(
            id: ResolvedPromptFileEntryID(fileID: fileID, mode: mode, lineRanges: nil),
            kind: kind,
            rootID: rootID,
            relativePath: path,
            displayPath: path,
            displayName: name,
            directoryDisplay: nil,
            lineRanges: nil,
            metrics: metrics,
            canRemove: true
        )
    }

    func testAgentRepromptUIStoreTracksPropertiesIndependently() {
        let store = AgentRepromptUIStore()
        let tabID = UUID()
        let presentationsChanged = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = store.presentations
        } onChange: {
            presentationsChanged.withLock { $0 += 1 }
        }

        store.requestComposerFocus(tabID: tabID)
        store.rememberCancelledDraft(tabID: tabID, text: "draft")
        store.draftPublications[tabID] = .init(operationID: UUID(), revision: 1)
        store.recover(tabID: tabID, text: "recovered", originalDraft: "orig", reason: "test", currentDraft: "orig")
        XCTAssertEqual(
            presentationsChanged.withLock { $0 },
            0,
            "Unrelated reprompt store mutations must not invalidate presentations observers"
        )

        store.presentations[tabID] = .init(id: UUID(), sourceTabID: tabID, original: "orig", modelName: "model")
        XCTAssertEqual(presentationsChanged.withLock { $0 }, 1)
    }

    func testAgentWorkflowStoreTracksPropertiesIndependentlyAndNotifiesCustomWorkflowListeners() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentWorkflowStoreObservableTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suiteName = "AgentWorkflowStoreObservableTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AgentWorkflowStore(workflowsDirectoryURL: dir, userDefaults: defaults)
        await store.waitForRefresh()

        let featuredChanged = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = store.featuredWorkflowIDs
        } onChange: {
            featuredChanged.withLock { $0 += 1 }
        }

        // Showing a non-featured built-in workflow mutates hiddenBuiltInIDs without touching featuredWorkflowIDs.
        store.setBuiltInVisibility(.build, isVisible: true)
        XCTAssertEqual(
            featuredChanged.withLock { $0 },
            0,
            "Mutating hiddenBuiltInIDs without changing featuredWorkflowIDs must not invalidate featuredWorkflowIDs observers"
        )

        var listenerCalls = 0
        let token = store.addCustomWorkflowsDidChangeListener {
            listenerCalls += 1
        }
        let created = try store.createWorkflow(name: "Custom Flow")
        XCTAssertEqual(listenerCalls, 1)

        store.removeCustomWorkflowsDidChangeListener(token)
        try store.deleteWorkflow(created)
        XCTAssertEqual(listenerCalls, 1)
    }

    func testSelectedFilePreviewCoordinatorTracksRowIDIndependentlyFromPreviewContent() async throws {
        let coordinator = AgentSelectedFilePreviewLoadCoordinator()
        let row = makeRow(fileID: UUID(), rootID: UUID(), name: "Sample.swift", path: "Sources/Sample.swift", tokens: 12)

        let gate = AsyncStream.makeStream(of: String?.self)
        coordinator.openPreview(row: row) { _, _ in
            var iterator = gate.stream.makeAsyncIterator()
            return await iterator.next() ?? nil
        }
        XCTAssertEqual(coordinator.activePreviewRowID, row.id)
        XCTAssertTrue(coordinator.isLoadingPreview)

        let activeRowChanged = OSAllocatedUnfairLock(initialState: 0)
        let previewTextChanged = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = coordinator.activePreviewRowID
        } onChange: {
            activeRowChanged.withLock { $0 += 1 }
        }
        withObservationTracking {
            _ = coordinator.previewText
        } onChange: {
            previewTextChanged.withLock { $0 += 1 }
        }

        gate.continuation.yield("let value = 42")
        gate.continuation.finish()
        try await AsyncTestWait.waitUntil("selected file preview", timeout: 5) { !coordinator.isLoadingPreview }

        XCTAssertFalse(coordinator.isLoadingPreview)
        XCTAssertEqual(coordinator.previewText, "let value = 42")
        XCTAssertEqual(
            activeRowChanged.withLock { $0 },
            0,
            "Finishing a preview load for the active row must not invalidate activePreviewRowID observers"
        )
        XCTAssertEqual(previewTextChanged.withLock { $0 }, 1)
    }
}

@MainActor
final class AgentContextFileBrowseModelTests: XCTestCase {
    func testSelectionAndRouteChangesInvalidateRowsWithoutChangingHierarchy() async throws {
        let (model, root, file) = try await makeBrowser()
        defer { model.end() }
        let rows = model.rows
        let originalRevision = model.displayRevision.rows
        let fileChanged = observe { _ = model.fileStatus(for: file) }
        let folderChanged = observe { _ = model.containerDisplayMembership(for: root) }
        let tokensChanged = observe { _ = model.tokenEstimate(for: root) }

        model.updateAuthoritativeSelection(.init(selectedPaths: [file.standardizedFullPath]), exportRows: [])
        XCTAssertEqual(model.rows, rows)
        XCTAssertTrue(fileChanged())
        XCTAssertTrue(folderChanged())
        XCTAssertFalse(tokensChanged())
        XCTAssertEqual(model.fileStatus(for: file).heldMode, .full)
        XCTAssertEqual(model.containerDisplayMembership(for: root), .all)

        let eligibilityChanged = observe { _ = model.fileStatus(for: file) }
        let previousStatus = model.displayRevision.status
        model.updateMutationRouteProof(nil)
        XCTAssertTrue(eligibilityChanged())
        XCTAssertNotEqual(model.displayRevision.status, previousStatus, "The AppKit bridge must receive route-only changes")
        XCTAssertEqual(model.displayRevision.rows, originalRevision, "Refreshing eligibility and badges must reuse the tree")
        XCTAssertEqual(model.fileStatus(for: file).toggleEligibility, .disabled(.routeUnavailable))
    }

    func testCollapsedContainerObservesStartAndCompletionOfMutation() async throws {
        let (model, root, _) = try await makeBrowser()
        defer { model.end() }
        model.toggleExpansion(root)
        let rows = model.rows
        let started = observe { _ = model.containerStatus(for: root) }
        XCTAssertTrue(model.toggleContainer(root))
        XCTAssertTrue(started())
        XCTAssertEqual(model.containerStatus(for: root)?.isInFlight, true)
        let finished = observe { _ = model.containerStatus(for: root) }
        try await AsyncTestWait.waitUntil("collapsed folder mutation") { model.pendingMutationIdentities.isEmpty }
        XCTAssertTrue(finished())
        XCTAssertEqual(model.containerStatus(for: root)?.isInFlight, false)
        XCTAssertEqual(model.containerDisplayMembership(for: root), .all)
        XCTAssertEqual(model.rows, rows)
    }

    func testFileAndContainerObserveEstimateLoadingAndCompletionWithoutSelectionChanges() async throws {
        let (model, root, file) = try await makeBrowser()
        defer { model.end() }
        let node = AgentContextFileBrowseNodeID.file(file.id)
        let statusChanged = observe { _ = model.containerStatus(for: root) }
        let fileStarted = observe { _ = model.tokenEstimate(for: node) }
        let rootStarted = observe { _ = model.tokenEstimate(for: root) }
        model.rowBecameVisible(node)
        XCTAssertEqual(model.tokenEstimate(for: node), .loading)
        XCTAssertEqual(model.tokenEstimate(for: root), .loading)
        XCTAssertTrue(fileStarted())
        XCTAssertTrue(rootStarted())

        let fileFinished = observe { _ = model.tokenEstimate(for: node) }
        let rootFinished = observe { _ = model.tokenEstimate(for: root) }
        try await AsyncTestWait.waitUntil("visible file estimate") { model.tokenEstimate(for: node) != .loading }
        XCTAssertTrue(fileFinished())
        XCTAssertTrue(rootFinished())
        XCTAssertFalse(statusChanged())
        guard case let .known(count) = model.tokenEstimate(for: node) else { return XCTFail("Expected a file estimate") }
        XCTAssertGreaterThan(count, 0)
        XCTAssertEqual(model.tokenEstimate(for: root), .known(count))
    }

    func testAppKitFileBrowserMountsBoundedNativeCellsWithoutHostingControllersAndRecyclesOnScroll() async throws {
        let (model, root, _) = try await makeBrowser(fileCount: 100)
        defer { model.end() }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 340),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: AgentContextFileBrowseView(model: model))
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        let scrollView = try XCTUnwrap(findView(ofType: AppKitContextBrowseScrollView.self, in: host))
        let document = scrollView.browseDocumentView

        XCTAssertGreaterThanOrEqual(document.totalRowCount, 100)
        XCTAssertGreaterThan(document.mountedRowCount, 0)
        XCTAssertLessThan(
            document.mountedRowCount, 40,
            "Pure AppKit file browser must mount only visible rows plus overscan"
        )
        XCTAssertEqual(
            nestedHostingViewCount(in: scrollView), 0,
            "Pure AppKit file browser cells must not embed NSHostingView instances"
        )

        let files = model.rows.compactMap { row -> AgentContextFileBrowseFile? in
            guard case let .file(file, _) = row else { return nil }
            return file
        }
        let lastFile = try XCTUnwrap(files.last)
        XCTAssertEqual(
            model.tokenEstimate(for: .file(lastFile.id)), .notRequested,
            "Offscreen rows must not request token estimates before scrolling into view"
        )

        // Let the clip notification drive real viewport changes, without a manual reconcile.
        let bottomY = max(0, document.frame.height - scrollView.contentView.bounds.height)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: bottomY))
        scrollView.reflectScrolledClipView(scrollView.contentView)

        XCTAssertGreaterThan(document.mountedRowCount, 0)
        XCTAssertLessThan(
            document.mountedRowCount, 40,
            "Scrolling must recycle offscreen native cells instead of accumulating views"
        )
        XCTAssertNotEqual(
            model.tokenEstimate(for: .file(lastFile.id)), .notRequested,
            "Scrolling to the bottom must trigger rowBecameVisible for newly visible rows"
        )

        model.toggleExpansion(root)
        scrollView.update(model: model, isSearchMode: false, fontPreset: .normal)
        XCTAssertEqual(document.totalRowCount, 1)
        XCTAssertEqual(document.mountedRowCount, 1, "Use the clamped viewport after collapsing a long tree")
        XCTAssertEqual(scrollView.contentView.bounds.minY, 0, accuracy: 0.5)
    }

    func testAppKitFileBrowserKeepsEditorFocusAndRefreshesRouteWithoutRebuildingRows() async throws {
        let (model, _, file) = try await makeBrowser()
        defer { model.end() }
        let identity = try XCTUnwrap(model.capturedIdentity)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 340),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let list = AppKitContextBrowseScrollView()
        list.frame = NSRect(x: 0, y: 80, width: 380, height: 260)
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 380, height: 80))
        window.contentView?.addSubview(list)
        window.contentView?.addSubview(editor)
        list.layoutSubtreeIfNeeded()
        func refresh() {
            list.update(model: model, isSearchMode: false, fontPreset: .normal)
        }
        refresh()
        model.focusPreviousRow()
        refresh()
        XCTAssertEqual(model.focusTarget, .row(.file(file.id)))
        XCTAssertTrue(window.firstResponder === list.browseDocumentView)
        let cell = try XCTUnwrap(list.browseDocumentView.subviews.first { $0.toolTip == file.projectedDisplayPath })
        let checkbox = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSButton }.first { !$0.isHidden })
        XCTAssertTrue(checkbox.isEnabled)

        XCTAssertTrue(window.makeFirstResponder(editor))
        let originalRevision = model.displayRevision.rows
        model.updateMutationRouteProof(nil)
        refresh()
        XCTAssertFalse(checkbox.isEnabled)
        XCTAssertFalse(model.toggleFocusedRow())
        model.updateMutationRouteProof(.init(identity: identity, lookupContext: .visibleWorkspace))
        refresh()
        XCTAssertTrue(checkbox.isEnabled)
        XCTAssertTrue(window.firstResponder === editor)

        model.setFocusTarget(.search)
        refresh()
        model.focusPreviousRow()
        refresh()
        XCTAssertTrue(window.firstResponder === list.browseDocumentView)
        let space = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        ))
        window.firstResponder?.keyDown(with: space)
        XCTAssertTrue(model.pendingMutationIdentities.contains(identity))
        XCTAssertTrue(window.makeFirstResponder(editor))
        try await AsyncTestWait.waitUntil("focused file added") { model.pendingMutationIdentities.isEmpty }
        refresh()
        XCTAssertEqual(model.heldMode(for: file), .full)
        XCTAssertEqual(model.displayRevision.rows, originalRevision)
        XCTAssertTrue(window.firstResponder === editor, "Passive status updates must not steal keystrokes")
    }

    func testAppKitFileBrowserReleasesPreviousVisibilityAndCannotRemountAfterDismantle() async throws {
        let (first, _, oldFile) = try await makeBrowser()
        defer { first.end() }
        let (second, _, newFile) = try await makeBrowser()
        defer { second.end() }
        let list = AppKitContextBrowseScrollView()
        list.frame = NSRect(x: 0, y: 0, width: 340, height: 200)
        list.layoutSubtreeIfNeeded()
        list.update(model: first, isSearchMode: false, fontPreset: .normal)
        XCTAssertEqual(first.tokenEstimate(for: .file(oldFile.id)), .loading)
        list.update(model: second, isSearchMode: false, fontPreset: .normal)
        XCTAssertEqual(first.tokenEstimate(for: .file(oldFile.id)), .notRequested)
        XCTAssertEqual(second.tokenEstimate(for: .file(newFile.id)), .loading)

        AppKitContextFileBrowseListView.dismantleNSView(list, coordinator: ())
        list.frame.size.height += 50
        list.layoutSubtreeIfNeeded()
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: list.contentView)
        XCTAssertEqual(list.browseDocumentView.mountedRowCount, 0)
        XCTAssertEqual(second.tokenEstimate(for: .file(newFile.id)), .notRequested)
    }

    private func findView<T: NSView>(ofType type: T.Type, in root: NSView) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let match = findView(ofType: type, in: subview) { return match }
        }
        return nil
    }

    private func nestedHostingViewCount(in root: NSView) -> Int {
        let className = String(describing: type(of: root))
        let selfCount = className.contains("NSHostingView") ? 1 : 0
        return selfCount + root.subviews.reduce(0) { $0 + nestedHostingViewCount(in: $1) }
    }

    private func observe(_ read: () -> Void) -> () -> Bool {
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking(read) {
            changed.withLock { $0 = true }
        }
        return { changed.withLock { $0 } }
    }

    private func makeBrowser(
        fileCount: Int = 1
    ) async throws -> (AgentContextFileBrowseModel, AgentContextFileBrowseNodeID, AgentContextFileBrowseFile) {
        let directory = try makeTestDirectory()
        for index in 0 ..< fileCount {
            let name = String(format: "File%03d.swift", index)
            try "let value = 42".write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let root = try await store.loadRoot(path: directory.path)
        let identity = WorkspaceSelectionIdentity(workspaceID: UUID(), tabID: UUID())
        let model = AgentContextFileBrowseModel(
            service: AgentContextFileBrowseService(store: store),
            estimator: AgentContextFileSizeEstimator()
        ) { paths, _, identity, _ in
            .init(identity: identity, before: StoredSelection(), after: StoredSelection(selectedPaths: paths), revision: 1)
        }
        model.updateMutationRouteProof(.init(identity: identity, lookupContext: .visibleWorkspace))
        await model.begin(
            target: .init(identity: identity, expectedSelection: StoredSelection()),
            lookupContext: .visibleWorkspace, exportRows: [], codeMapsGloballyDisabled: false
        )
        let node = AgentContextFileBrowseNodeID.root(root.id)
        model.toggleExpansion(node)
        try await AsyncTestWait.waitUntil("root hierarchy") { model.containerStatus(for: node) != nil }
        let file = try XCTUnwrap(model.rows.compactMap { row -> AgentContextFileBrowseFile? in
            guard case let .file(file, _) = row else { return nil }
            return file
        }.first)
        return (model, node, file)
    }
}
