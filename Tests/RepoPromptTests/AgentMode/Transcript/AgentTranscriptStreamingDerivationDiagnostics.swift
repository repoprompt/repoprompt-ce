import RepoPromptAgentRuntime
#if DEBUG
    import Foundation
    @testable import RepoPromptApp
    import XCTest

    /// Opt-in fake benchmark with advisory budgets, never an XCTest latency gate.
    /// The direct synchronous consumer differs from the scheduled A/B driver recorded in
    /// prompt-exports/optimize-streaming-transcript-runs.md.
    @MainActor
    final class AgentTranscriptStreamingDerivationDiagnostics: XCTestCase {
        private enum FixtureError: Error, Equatable { case drainLimit }
        private var ownedFixtures: [Fixture] = []

        override func tearDown() async throws {
            for fixture in ownedFixtures {
                await fixture.close()
            }
            ownedFixtures = []
            try await super.tearDown()
        }

        private func close(_ fixture: Fixture) async {
            await fixture.close()
            ownedFixtures.removeAll { $0 === fixture }
        }

        private static func id(_ value: Int) -> UUID {
            UUID(uuidString: String(format: "00000000-0000-4000-8000-%012x", value))!
        }

        private static func item(_ ordinal: Int, stream: Int, kind: AgentChatItemKind, call: Int = 0, tool: String? = nil) -> AgentChatItem {
            let names = ["read_file", "file_search", "apply_edits", "bash"]
            let name = tool ?? names[call % names.count]
            return AgentChatItem(
                id: id(100_000 + stream * 10000 + ordinal),
                timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(ordinal)),
                kind: kind, text: kind == .user ? "Fixture request \(ordinal)" : (kind == .assistant ? "Fixture answer \(ordinal)" : ""),
                toolName: kind == .toolCall || kind == .toolResult ? name : nil,
                toolInvocationID: kind == .toolCall || kind == .toolResult ? id(20_000_000 + stream * 10000 + call) : nil,
                toolArgsJSON: kind == .toolCall ? "{\"path\":\"Sources/Fixture\(call).swift\",\"limit\":40}" : nil,
                toolResultJSON: kind == .toolResult ? "{\"path\":\"Sources/Fixture\(call).swift\",\"content\":\"\(String(repeating: "fixture line;", count: 64))\"}" : nil,
                toolIsError: kind == .toolResult ? false : nil, sequenceIndex: ordinal
            )
        }

        @MainActor
        private final class Fixture {
            let vm: AgentModeViewModel
            let tabs: [ComposeTabState]
            let streams: [AgentModeViewModel.TabSession]
            let parent: AgentModeViewModel.TabSession?
            let children: [AgentModeViewModel.TabSession]

            init(sidebarCount: Int, streamCount: Int, childCount: Int, seedTurns: Int = 3, background: Bool = false, indexOnly: Bool = false) {
                vm = AgentModeViewModel(
                    testWindowID: -9917,
                    attachmentPersistenceIsSuppressed: { true },
                    codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Fake benchmark cannot launch Codex") },
                    claudeControllerFactory: { _, _, _, _ in preconditionFailure("Fake benchmark cannot launch Claude") },
                    headlessProviderFactory: { _, _ in preconditionFailure("Fake benchmark cannot launch a provider") },
                    acpProviderFactory: { _, _ in preconditionFailure("Fake benchmark cannot launch ACP") },
                    acpControllerFactory: { _, _ in preconditionFailure("Fake benchmark cannot construct ACP") },
                    connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in preconditionFailure("No MCP policy work") },
                    mcpRunRoutingCleaner: { _, _, _ in }, mcpServerEnabler: { false }
                )
                vm.test_setSuppressesAgentSessionPersistence(true)
                vm.test_setAllowsScheduledDerivedTranscriptRefreshWithoutPromptManager(true)
                let ordinaryCount = max(sidebarCount, streamCount)
                let total = ordinaryCount + (childCount > 0 ? childCount + 1 : 0)
                tabs = (0 ..< total).map {
                    var tab = ComposeTabState(id: id(1 + $0), name: "Fixture \($0)", activeAgentSessionID: id(10000 + $0))
                    tab.lastModified = Date(timeIntervalSince1970: 1_700_000_000)
                    return tab
                }
                if indexOnly {
                    let workspace = WorkspaceModel(name: "Index fixture", repoPaths: [], ephemeralFlag: true, composeTabs: tabs)
                    let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
                    let entries = tabs.enumerated().map { index, tab in
                        AgentSessionIndexEntry(
                            id: tab.activeAgentSessionID!, tabID: tab.id, name: tab.name,
                            lastUserMessageAt: nil, savedAt: tab.lastModified, lastRunStateRaw: nil,
                            itemCount: 1, agentKindRaw: nil, agentModelRaw: nil, agentReasoningEffortRaw: nil,
                            autoEditEnabled: false, parentSessionID: index > ordinaryCount ? id(10000 + ordinaryCount) : nil,
                            hasUnknownConversationContent: false, isMCPOriginated: false,
                            worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
                        )
                    }
                    vm.test_installSessionIndexSnapshot(
                        Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }),
                        owner: owner, latestOwner: owner, activeWorkspace: workspace
                    )
                }
                var live: [AgentModeViewModel.TabSession] = []
                for (index, tab) in tabs.enumerated() {
                    if indexOnly, index != ordinaryCount { continue }
                    let session = vm.session(for: tab.id)
                    _ = vm.test_installPersistentSessionBinding(sessionID: tab.activeAgentSessionID, on: session)
                    session.hasLoadedPersistedState = true
                    session.lastActivityAt = tab.lastModified
                    if index > ordinaryCount, childCount > 0 { session.parentSessionID = id(10000 + ordinaryCount) }
                    live.append(session)
                }
                streams = Array(live.prefix(streamCount))
                parent = childCount > 0 ? live[indexOnly ? 0 : ordinaryCount] : nil
                children = childCount > 0 && !indexOnly ? Array(live.suffix(childCount)) : []
                vm.test_setCurrentTabIDOverride(background ? id(99999) : tabs[0].id)
                for (stream, session) in streams.enumerated() {
                    var source: [AgentChatItem] = []
                    for turn in 0 ..< seedTurns {
                        source.append(item(source.count, stream: stream, kind: .user))
                        for call in 0 ..< 4 {
                            source.append(item(source.count, stream: stream, kind: .toolCall, call: turn * 4 + call))
                            source.append(item(source.count, stream: stream, kind: .toolResult, call: turn * 4 + call))
                        }
                        source.append(item(source.count, stream: stream, kind: .assistant))
                    }
                    source.append(item(source.count, stream: stream, kind: .user))
                    session.setItemsSilently(source, reason: .persistedSessionHydration)
                    session.runState = .running
                    vm.refreshDerivedTranscriptState(for: session, reason: .coldLoad)
                }
                if let parent {
                    parent.setItemsSilently([item(0, stream: 9, kind: .user)], reason: .persistedSessionHydration)
                    parent.runState = .running
                    vm.refreshDerivedTranscriptState(for: parent, reason: .coldLoad)
                }
                vm.syncSidebarUIState(refresh: true, reason: .runState, sidebarTabs: tabs)
            }

            func projection() -> AgentModeViewModel.SidebarListProjection {
                vm.sidebarListProjection(
                    workspaceID: nil, composeTabs: tabs, stashedTabs: [], currentTabID: vm.currentTabID,
                    sidebarSnapshot: vm.ui.sessionSidebar.snapshot, archivedSessionsExpanded: false,
                    showComposeTabsWithoutAgentSessions: true
                )
            }

            func close() async {
                await vm.prepareForWindowClose()
            }
        }

        private func drain(_ session: AgentModeViewModel.TabSession) async throws -> Int {
            for yields in 0 ..< 10000 {
                if session.derivedTranscriptRefreshTask == nil {
                    XCTAssertNil(session.pendingDerivedTranscriptRefreshReason)
                    XCTAssertNil(session.pendingSourceItemsMutationSummary)
                    return yields
                }
                await Task.yield()
            }
            XCTFail("Deterministic refresh drain exhausted")
            throw FixtureError.drainLimit
        }

        func testDescendantBadgeAndIndependentChildMutation() async throws {
            let fixture = Fixture(sidebarCount: 1, streamCount: 0, childCount: 4)
            ownedFixtures.append(fixture)
            let parent = try XCTUnwrap(fixture.parent)
            let children = fixture.children
            children[3].parentSessionID = children[0].activeAgentSessionID
            fixture.vm.test_setCurrentTabIDOverride(parent.tabID)
            fixture.vm.syncSidebarUIState(refresh: true, reason: .runState, sidebarTabs: fixture.tabs)
            let store = fixture.vm.ui.sessionSidebar
            let key = AgentSidebarThreadKey.key(sessionID: parent.activeAgentSessionID, tabID: parent.tabID)
            store.setThreadCollapsed(true, for: key)
            XCTAssertTrue(store.markRunStateAttention(tabID: children[3].tabID, state: .completed))
            XCTAssertTrue(store.markRunStateAttention(tabID: parent.tabID, state: .completed))
            let row = try XCTUnwrap(fixture.projection().filteredSessions.first { $0.tabID == parent.tabID })
            XCTAssertEqual(row.hiddenThreadDescendantCount, 4)
            XCTAssertEqual(row.hiddenThreadDescendantAttentionCount, 1)
            let parentItems = parent.items
            let parentBuilds = parent.transcriptPerformanceSnapshot.projectionBuildCount
            let child = children[0]
            let childBuilds = child.transcriptPerformanceSnapshot.projectionBuildCount
            let appended = Self.item(child.nextSequenceIndex, stream: 10, kind: .assistant)
            child.appendItem(appended)
            _ = try await drain(child)
            XCTAssertEqual(
                child.transcriptPerformanceSnapshot.projectionBuildCount,
                childBuilds,
                "Unobserved background child with no display readers must not perform display-only projection builds"
            )
            XCTAssertEqual(
                child.derivedTranscriptSyncState,
                AgentSessionTranscriptRuntime.syncState(
                    for: child,
                    projectionProtection: AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(for: child)
                )
            )
            let activity = try XCTUnwrap(child.transcript.turns.flatMap(\.allActivities).first { $0.id == appended.id })
            XCTAssertEqual(activity.text, appended.text)
            XCTAssertEqual(activity.itemKind, appended.kind)
            XCTAssertEqual(parent.items, parentItems)
            XCTAssertEqual(parent.transcriptPerformanceSnapshot.projectionBuildCount, parentBuilds)
            await close(fixture)
        }
    }
#endif
