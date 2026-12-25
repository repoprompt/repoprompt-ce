import Darwin
import Dispatch
import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptTestSupport
import RepoPromptVCS
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

#if DEBUG
    @MainActor
    final class MCPAskOracleWorktreeTests: XCTestCase {
        func testOracleSendContextKeepsConversationOwnerSeparateFromDelegatedPackagingSource() throws {
            let childTabID = UUID()
            let childWorkspaceID = UUID()
            let childSessionID = UUID()
            let childRunID = UUID()
            let sourceTabID = UUID()
            let sourceSessionID = UUID()
            let sourceRunID = UUID()
            let delegationID = UUID()
            let sourceSelection = StoredSelection(
                selectedPaths: ["/tmp/source/Sources/Feature.swift"],
                codemapAutoEnabled: false
            )
            let sourceCapability = SelectedGitArtifactCapability(
                workspaceID: childWorkspaceID,
                workspaceDirectoryPath: "/tmp/workspace",
                gitDataRoot: WorkspaceRootRef(
                    id: UUID(),
                    name: "_git_data",
                    fullPath: "/tmp/workspace/_git_data"
                ),
                creatorTabID: sourceTabID,
                sessionID: sourceSessionID,
                boundCheckouts: [],
                canonicalWorkspaceRootPaths: ["/tmp/source"]
            )
            let sourceReviewContext = FrozenPromptGitReviewContext(
                artifactCapability: sourceCapability,
                compareIntent: .uncommittedHEAD,
                displayContext: ReviewGitDisplayContext(roots: [])
            )
            let capturedSource = AgentRunOracleReviewSource.Captured(
                delegationID: delegationID,
                sourceTabID: sourceTabID,
                workspaceID: childWorkspaceID,
                sourceSelectionRevision: 42,
                promptText: "source prompt",
                selection: sourceSelection,
                lookupContext: .visibleWorkspace,
                reviewGitContext: sourceReviewContext,
                sourceAgentSessionID: sourceSessionID,
                sourceAgentRunID: sourceRunID,
                sourceWorktreeBindings: []
            )
            let delegated = DelegatedAgentRunOracleReviewContext(
                source: .captured(capturedSource),
                target: AgentRunOracleReviewTargetSnapshot(
                    tabID: childTabID,
                    workspaceID: childWorkspaceID,
                    agentSessionID: childSessionID,
                    activationID: UUID(),
                    expectedParentSessionID: sourceSessionID,
                    worktreeBindings: [],
                    validationFailure: nil
                ),
                targetRunID: childRunID
            )
            let packaging = try OracleSendPackagingContext(delegated: delegated)
            let context = OracleSendTabContext(
                tabID: childTabID,
                workspaceID: childWorkspaceID,
                origin: .askOracle,
                agentModeSessionID: childSessionID,
                agentModeRunID: childRunID,
                packaging: packaging
            )

            XCTAssertEqual(context.tabID, childTabID)
            XCTAssertEqual(context.agentModeSessionID, childSessionID)
            XCTAssertEqual(context.agentModeRunID, childRunID)
            XCTAssertEqual(context.packaging.sourceTabID, sourceTabID)
            XCTAssertEqual(context.packaging.sourceAgentSessionID, sourceSessionID)
            XCTAssertEqual(context.packaging.sourceAgentRunID, sourceRunID)
            XCTAssertEqual(context.packaging.selection, sourceSelection)
            XCTAssertEqual(context.packaging.provenance, .delegated(delegationID: delegationID))
            guard case let .delegated(artifactDelegation) = try XCTUnwrap(
                context.packaging.reviewGitContext.artifactCapability
            ).access else {
                return XCTFail("Expected delegated artifact capability")
            }
            XCTAssertEqual(artifactDelegation.sourceTabID, sourceTabID)
            XCTAssertEqual(artifactDelegation.targetTabID, childTabID)
            XCTAssertEqual(artifactDelegation.targetAgentSessionID, childSessionID)
            XCTAssertEqual(artifactDelegation.targetAgentRunID, childRunID)
            XCTAssertEqual(
                context.packaging.reviewGitContext.artifactDelegationConsumer,
                SelectedGitArtifactDelegationConsumer(
                    workspaceID: childWorkspaceID,
                    tabID: childTabID,
                    agentSessionID: childSessionID,
                    agentRunID: childRunID,
                    boundCheckouts: []
                )
            )
        }

        func testExplicitOracleContinuationRequiresExactAgentSessionAndRunOwner() {
            let tabID = UUID()
            let sessionID = UUID()
            let runID = UUID()
            let owned = ChatSession(
                composeTabID: tabID,
                agentModeSessionID: sessionID,
                agentModeRunID: runID
            )
            let unownedLegacy = ChatSession(composeTabID: tabID)

            XCTAssertTrue(
                OracleConversationHistory.sessionMatchesOracleOwnerForExplicitContinuation(
                    owned,
                    agentModeSessionID: sessionID,
                    agentModeRunID: runID
                )
            )
            XCTAssertFalse(
                OracleConversationHistory.sessionMatchesOracleOwnerForExplicitContinuation(
                    owned,
                    agentModeSessionID: sessionID,
                    agentModeRunID: UUID()
                )
            )
            XCTAssertFalse(
                OracleConversationHistory.sessionMatchesOracleOwnerForExplicitContinuation(
                    owned,
                    agentModeSessionID: UUID(),
                    agentModeRunID: runID
                )
            )
            XCTAssertFalse(
                OracleConversationHistory.sessionMatchesOracleOwnerForExplicitContinuation(
                    unownedLegacy,
                    agentModeSessionID: sessionID,
                    agentModeRunID: runID
                )
            )
            XCTAssertFalse(
                OracleConversationHistory.sessionMatchesOracleOwnerForExplicitContinuation(
                    owned,
                    agentModeSessionID: nil,
                    agentModeRunID: nil
                )
            )
            XCTAssertFalse(
                OracleConversationHistory.sessionMatchesOracleOwnerForExplicitContinuation(
                    owned,
                    agentModeSessionID: sessionID,
                    agentModeRunID: nil
                )
            )
            XCTAssertTrue(
                OracleConversationHistory.sessionMatchesOracleOwnerForExplicitContinuation(
                    unownedLegacy,
                    agentModeSessionID: nil,
                    agentModeRunID: nil
                )
            )
        }

        func testOracleLogLookupDoesNotAdoptLegacyOrSiblingRun() {
            let tabID = UUID()
            let sessionID = UUID()
            let runID = UUID()
            let exact = ChatSession(
                composeTabID: tabID,
                agentModeSessionID: sessionID,
                agentModeRunID: runID,
                savedAt: Date(timeIntervalSince1970: 1)
            )
            let newerSibling = ChatSession(
                composeTabID: tabID,
                agentModeSessionID: sessionID,
                agentModeRunID: UUID(),
                savedAt: Date(timeIntervalSince1970: 3)
            )
            let newestLegacy = ChatSession(
                composeTabID: tabID,
                savedAt: Date(timeIntervalSince1970: 4)
            )

            XCTAssertEqual(
                OracleViewModel.test_preferredOracleLogSession(
                    forTabID: tabID,
                    sessions: [newestLegacy, newerSibling, exact],
                    activeSessionID: newestLegacy.id,
                    agentModeSessionID: sessionID,
                    agentModeRunID: runID
                )?.id,
                exact.id
            )
            XCTAssertNil(
                OracleViewModel.test_preferredOracleLogSession(
                    forTabID: tabID,
                    sessions: [newestLegacy, newerSibling],
                    activeSessionID: newestLegacy.id,
                    agentModeSessionID: sessionID,
                    agentModeRunID: runID
                )
            )
        }

        func testOracleOwnerRefusalNamesTheRunLimitOnlyForTheCallersOwnAgentSession() {
            let sessionID = UUID()
            let runID = UUID()
            let earlierRun = ChatSession(agentModeSessionID: sessionID, agentModeRunID: UUID())
            let sessionOnlyStamp = ChatSession(agentModeSessionID: sessionID)
            let otherSession = ChatSession(agentModeSessionID: UUID(), agentModeRunID: runID)
            let generic = "Chat with ID 'c1' belongs to a different Agent Mode owner"

            for chat in [earlierRun, sessionOnlyStamp] {
                XCTAssertFalse(
                    OracleConversationHistory.sessionMatchesOracleOwnerForExplicitContinuation(
                        chat,
                        agentModeSessionID: sessionID,
                        agentModeRunID: runID
                    )
                )
                let message = OracleConversationHistory.oracleOwnerRefusalMessage(
                    chatID: "c1",
                    session: chat,
                    agentModeSessionID: sessionID
                )
                XCTAssertTrue(
                    message.hasPrefix("Chat with ID 'c1' belongs to this Agent session but not to its current run."),
                    message
                )
                XCTAssertTrue(message.contains("Start a new Oracle chat (new_chat: true)"), message)
            }
            XCTAssertEqual(
                OracleConversationHistory.oracleOwnerRefusalMessage(chatID: "c1", session: otherSession, agentModeSessionID: sessionID),
                generic
            )
            XCTAssertEqual(
                OracleConversationHistory.oracleOwnerRefusalMessage(chatID: "c1", session: earlierRun, agentModeSessionID: nil),
                generic
            )

            XCTAssertEqual(
                OracleConversationHistory.oracleChatLogNoEligibleChatMessage(agentModeSessionID: nil, agentModeRunID: nil),
                "No chats found in the current tab"
            )
            let scoped = OracleConversationHistory.oracleChatLogNoEligibleChatMessage(
                agentModeSessionID: sessionID,
                agentModeRunID: runID
            )
            XCTAssertTrue(scoped.hasPrefix("No Oracle chats from this Agent session's current run"), scoped)
            XCTAssertTrue(scoped.contains("oracle_chat_log cannot read chats from an earlier run"), scoped)
        }

        func testOracleRechecksSharedRootOwnershipAfterDiskReads() async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let git = try ReviewGitRepositoryFixture(name: "OracleOwner", parentDirectory: directory)
            let logical = try git.makeRepository(named: "repo", files: ["File.swift": "let a = 1"])
                .resolvingSymlinksInPath().standardizedFileURL
            let linked = git.sandbox.appendingPathComponent("linked")
            try git.runGit(["worktree", "add", "-b", "linked", linked.path], at: logical)
            let identity = try XCTUnwrap(GitWorktreeIdentityResolver.resolve(atWorkTreeRoot: linked))
            let binding = AgentSessionWorktreeBinding(
                id: "shared",
                repositoryID: identity.repository.repositoryID,
                repoKey: identity.repository.repoKey,
                logicalRootPath: logical.path,
                logicalRootName: logical.lastPathComponent,
                worktreeID: identity.worktreeID,
                worktreeRootPath: identity.worktreeRootPath,
                commonGitDir: identity.repository.commonGitDir,
                isMainWorktree: identity.isMain,
                source: "test"
            )
            let store = WorkspaceFileContextStore()
            let primary = try await store.loadRoot(path: logical.path)
            let first = UUID()
            let sibling = UUID()
            let materializer = WorkspaceRootBindingProjectionMaterializer(store: store)
            addTeardownBlock {
                await materializer.release(sessionID: first)
                await materializer.release(sessionID: sibling)
                await store.unloadRoot(id: primary.id)
                try? FileManager.default.removeItem(at: directory)
            }

            func lookup(_ owner: UUID) async throws -> WorkspaceLookupContext {
                try await AgentWorkspaceLookupContextResolver.requiredLookupContext(
                    source: AgentWorkspaceLookupContextSource(
                        activeAgentSessionID: owner,
                        worktreeBindingState: .hydrated([binding])
                    ),
                    store: store
                )
            }

            func capture(_ owner: UUID) async throws -> OracleBoundWorktreeScopeProof {
                let context = try await lookup(owner)
                let result = try await OracleBoundWorktreeScopeProof.capture(
                    lookup: context,
                    expectedSessionID: owner,
                    expectedBindings: [binding],
                    store: store,
                    checkVisibleRoots: true
                )
                return try XCTUnwrap(result)
            }

            let original = try await capture(first)
            let other = try await capture(sibling)
            XCTAssertEqual(original.authorizations.first?.lifetimeID, other.authorizations.first?.lifetimeID)
            func reinstallOwner(_ bindings: [AgentSessionWorktreeBinding], _ paths: [String]) async throws -> [OracleImagePhysicalRootCapture] {
                let roots = try await OracleBoundWorktreeScopeProof.readPhysicalRoots(bindings, paths)
                await materializer.release(sessionID: first)
                _ = try await lookup(first)
                return roots
            }

            let stillAuthorized = await original.isScopeCurrent(readRoots: reinstallOwner)
            XCTAssertFalse(stillAuthorized)
            XCTAssertTrue(original.isGenerationCurrent, "The sibling keeps the physical root alive")
            let replaced = try await capture(first)
            XCTAssertNotEqual(original.authorizations.first?.ownershipGeneration, replaced.authorizations.first?.ownershipGeneration)

            do {
                let context = try await lookup(first)
                _ = try await OracleBoundWorktreeScopeProof.capture(
                    lookup: context,
                    expectedSessionID: first,
                    expectedBindings: [binding],
                    store: store,
                    checkVisibleRoots: true,
                    readRoots: reinstallOwner
                )
                XCTFail("Capture must reject an owner replaced during the Git read")
            } catch let failure as MCPFileToolAuthorityFailure {
                XCTAssertEqual(failure, .worktreeScopeUnavailable)
            }
            let latest = try await capture(first)
            XCTAssertNotEqual(replaced.authorizations.first?.ownershipGeneration, latest.authorizations.first?.ownershipGeneration)
            let siblingCurrent = await other.isScopeCurrent()
            XCTAssertTrue(siblingCurrent)

            let extra = directory.appendingPathComponent("unrelated")
            try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: true)
            let visibleChanged = await latest.isScopeCurrent { bindings, paths in
                let roots = try await OracleBoundWorktreeScopeProof.readPhysicalRoots(bindings, paths)
                _ = try await store.loadRoot(path: extra.path)
                return roots
            }
            XCTAssertFalse(visibleChanged)
            let extraRef = await store.exactRootRef(path: extra.path, kind: .primaryWorkspace)
            let extraRoot = try XCTUnwrap(extraRef)
            await store.unloadRoot(id: extraRoot.id)
            let visibleRestored = await latest.isScopeCurrent()
            XCTAssertTrue(visibleRestored)
        }

        func testBoundOracleRejectsOwnScopeLoss() async throws {
            try await exerciseWindowOracle(.scopeChanges)
        }

        func testDelegatedWindowReviewExportsOnlyToTheCallerWhileAuthorized() async throws {
            try await exerciseWindowOracle(.delegatedExport)
        }

        private enum WindowScenario {
            case scopeChanges
            case delegatedExport
        }

        private func exerciseWindowOracle(_ scenario: WindowScenario) async throws {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("WindowOracleScope-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let git = try ReviewGitRepositoryFixture(name: "WindowOracleScope", parentDirectory: directory)
            let mainRootRaw = try git.makeRepository(named: "repo", files: [
                "Witness.swift": "let windowMarker = \"MAIN_MARKER\"\n"
            ])
            let mainRoot = mainRootRaw.resolvingSymlinksInPath().standardizedFileURL
            let wtA = git.sandbox.appendingPathComponent("wt-a", isDirectory: true)
            let wtB = git.sandbox.appendingPathComponent("wt-b", isDirectory: true)
            try git.runGit(["worktree", "add", "-b", "win-a", wtA.path], at: mainRoot)
            try git.runGit(["worktree", "add", "-b", "win-b", wtB.path], at: mainRoot)
            try "let windowMarker = \"WT_A_MARKER\"\n".write(
                to: wtA.appendingPathComponent("Witness.swift"),
                atomically: true,
                encoding: .utf8
            )
            try "let windowMarker = \"WT_B_MARKER\"\n".write(
                to: wtB.appendingPathComponent("Witness.swift"),
                atomically: true,
                encoding: .utf8
            )
            let identityA = try XCTUnwrap(GitWorktreeIdentityResolver.resolve(atWorkTreeRoot: wtA))
            let identityB = try XCTUnwrap(GitWorktreeIdentityResolver.resolve(atWorkTreeRoot: wtB))
            let bindingA = AgentSessionWorktreeBinding(
                id: "win-a",
                repositoryID: identityA.repository.repositoryID,
                repoKey: identityA.repository.repoKey,
                logicalRootPath: mainRoot.path,
                logicalRootName: mainRoot.lastPathComponent,
                worktreeID: identityA.worktreeID,
                worktreeRootPath: identityA.worktreeRootPath,
                commonGitDir: identityA.repository.commonGitDir,
                isMainWorktree: identityA.isMain,
                source: "test"
            )
            let bindingB = AgentSessionWorktreeBinding(
                id: "win-b",
                repositoryID: identityB.repository.repositoryID,
                repoKey: identityB.repository.repoKey,
                logicalRootPath: mainRoot.path,
                logicalRootName: mainRoot.lastPathComponent,
                worktreeID: identityB.worktreeID,
                worktreeRootPath: identityB.worktreeRootPath,
                commonGitDir: identityB.repository.commonGitDir,
                isMainWorktree: identityB.isMain,
                source: "test"
            )

            let witnessPath = mainRoot.appendingPathComponent("Witness.swift").path
            let standardizedWitnessPath = StandardizedPath.absolute(witnessPath)
            let fixture = try await AgentRunMCPControlledSessionContext.make(
                workspaceNamePrefix: "Window Oracle Scope",
                workspaceSwitchReason: "window oracle scope",
                clientName: "window-oracle-scope",
                unusedStartRunMessage: "unused",
                repoPaths: [mainRoot.path],
                initialSelection: StoredSelection(selectedPaths: [standardizedWitnessPath])
            )
            let window = fixture.window
            let session = fixture.session
            let store = window.promptManager.workspaceFileContextStore
            let visibleRoots = await store.rootRefs(scope: .visibleWorkspace)
            let workspaceID = try XCTUnwrap(window.workspaceManager.activeWorkspaceID)
            window.apiSettingsViewModel.openAIApiKey = "test-key"
            window.apiSettingsViewModel.isOpenAIKeyValid = true
            session.installRunID(UUID())
            _ = session.beginRunAttempt(source: "window-oracle-scope")
            session.runState = .running
            session.worktreeBindings = [bindingA]

            let ownerB = UUID()
            let materializer = WorkspaceRootBindingProjectionMaterializer(store: store)
            addTeardownBlock {
                await materializer.release(sessionID: ownerB)
                await materializer.release(sessionID: fixture.sessionID)
                await fixture.cleanup()
                try? FileManager.default.removeItem(at: directory)
            }
            defer { window.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting(nil) }

            let connectionID = UUID()
            var provideVirtualContext = true
            var latestStream: AsyncThrowingStream<ChatStreamOutput, Error>.Continuation?
            var lastPromptXML = ""
            var dispatchCount = 0
            window.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting { message, _ in
                dispatchCount += 1
                lastPromptXML = message.combinedXML
                let (stream, continuation) = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
                latestStream = continuation
                return (UUID(), stream)
            }

            func makeService(delegated: OracleSendPackagingContext? = nil, revoke: Bool = false) -> MCPPhysicalOracleToolService {
                MCPPhysicalOracleToolService(
                    askOracleToolName: MCPWindowToolName.askOracle,
                    oracleSendToolName: MCPWindowToolName.oracleSend,
                    oracleChatLogToolName: MCPWindowToolName.oracleChatLog,
                    promptVM: window.promptManager,
                    oracleVM: window.oracleViewModel,
                    liveRunPurpose: { id in id == connectionID ? .agentModeRun : .unknown },
                    resolveTabContextSnapshot: { _ in
                        .init(snapshot: MCPTabContextSnapshot(
                            tabID: session.tabID, windowID: window.windowID, workspaceID: workspaceID,
                            promptText: "", selection: StoredSelection(selectedPaths: [witnessPath]),
                            selectedMetaPromptIDs: [], tabName: "Window Scope", runID: session.runID,
                            activeAgentSessionID: fixture.sessionID,
                            worktreeBindingState: .hydrated(session.worktreeBindings),
                            explicitlyBound: true
                        ))
                    },
                    requireCurrentTabContext: { _ in
                        guard provideVirtualContext else {
                            throw MCPError.invalidParams("No virtual context for fallback branch")
                        }
                        return MCPTabContextSnapshot(
                            tabID: session.tabID, windowID: window.windowID, workspaceID: workspaceID,
                            promptText: "", selection: StoredSelection(selectedPaths: [witnessPath]),
                            selectedMetaPromptIDs: [], tabName: "Window Scope", runID: session.runID,
                            activeAgentSessionID: fixture.sessionID,
                            worktreeBindingState: .hydrated(session.worktreeBindings),
                            explicitlyBound: true
                        )
                    },
                    stabilizedVirtualContext: { $0 },
                    resolveDelegatedReviewPackaging: { _, _, _, _ in delegated },
                    rebindChatSessionIfNeeded: { _, _ in },
                    resolveTabIDForAgentMode: { _, _ in session.tabID },
                    requireTargetWindow: { window },
                    rawExplicitTabID: { _ in nil },
                    sendStageProgress: { _, _, _, _ in },
                    withHeartbeat: { _, _, _, _, operation in try await operation() },
                    sendChat: { args, _, tabContext in
                        let context = try XCTUnwrap(tabContext)
                        if let delegated {
                            XCTAssertEqual(context.packaging.provenance, delegated.provenance)
                            XCTAssertEqual(context.packaging.sourceTabID, delegated.sourceTabID)
                            XCTAssertEqual(context.packaging.lookupContext?.rootScope, .visibleWorkspace)
                            if revoke { session.worktreeBindings = [] }
                            return ["chat_id": .string("delegated"), "response": .string("Delegated review")]
                        }
                        return try await MCPPhysicalOracleToolService.sendWindowAskOracle(
                            args: args,
                            context: context,
                            oracleVM: window.oracleViewModel,
                            window: window,
                            requireCaller: {}
                        )
                    },
                    exportOracleResponse: { request in
                        try await GeneratedOracleExportFileWriter(store: store).exportOracleResponse(request)
                    }
                )
            }

            func makeInvocation() -> ToolInvocationContext {
                .trustedLocal(
                    toolName: MCPWindowToolName.askOracle,
                    metadata: .init(connectionID: connectionID, clientName: "window-oracle-scope", windowID: window.windowID, invocationID: UUID())
                )
            }

            if scenario == .delegatedExport {
                let parent = OracleSendPackagingContext(
                    sourceTabID: UUID(), sourceWorkspaceID: workspaceID, sourceSelectionRevision: 1,
                    sourceAgentSessionID: UUID(), sourceAgentRunID: UUID(), promptText: "Parent",
                    selection: StoredSelection(selectedPaths: [witnessPath]),
                    lookupContext: .visibleWorkspace,
                    reviewGitContext: .init(artifactCapability: nil, compareIntent: .uncommittedHEAD, displayContext: .init(roots: [])),
                    provenance: .delegated(delegationID: UUID())
                )
                let args: [String: Value] = [
                    "mode": .string("review"), "message": .string("Review"),
                    "model": .string(AIModel.gpt54Mini.rawValue),
                    "additional_oracles": .array([]), "export_response": .bool(true)
                ]
                let callerExports = wtA.appendingPathComponent("prompt-exports")
                let parentExports = mainRoot.appendingPathComponent("prompt-exports")
                var expected: Set<String> = []
                for usesVirtual in [true, false] {
                    provideVirtualContext = usesVirtual
                    let reply = try await makeService(delegated: parent).executeAskOracle(args: args, invocationContext: makeInvocation())
                    let logical = try XCTUnwrap(reply.objectValue?["oracle_export_path"]?.stringValue, "\(reply)")
                    let name = URL(fileURLWithPath: logical).lastPathComponent
                    XCTAssertTrue(expected.insert(name).inserted)
                    let content = try String(contentsOf: callerExports.appendingPathComponent(name), encoding: .utf8)
                    XCTAssertTrue(content.contains("Delegated review"))
                    XCTAssertFalse(FileManager.default.fileExists(atPath: logical))

                    do {
                        _ = try await makeService(delegated: parent, revoke: true).executeAskOracle(args: args, invocationContext: makeInvocation())
                        XCTFail("Revoking the caller must prevent the export")
                    } catch let failure as MCPFileToolAuthorityFailure {
                        XCTAssertEqual(failure, .worktreeScopeUnavailable)
                    }
                    session.worktreeBindings = [bindingA]
                    let files = try FileManager.default.contentsOfDirectory(atPath: callerExports.path)
                    XCTAssertEqual(Set(files.filter { $0.hasSuffix(".md") }), expected)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: parentExports.path))
                }
                return
            }

            // 1. Both captureAskOracle branches survive sibling B churn with only A's marker.
            for usesVirtual in [true, false] {
                provideVirtualContext = usesVirtual
                let service = makeService()
                let beforeCount = dispatchCount
                let task = Task { @MainActor in
                    try await service.executeAskOracle(
                        args: [
                            "message": .string("Window sibling \(usesVirtual)"),
                            "model": .string(AIModel.gpt54Mini.rawValue),
                            "additional_oracles": .array([])
                        ],
                        invocationContext: makeInvocation()
                    )
                }
                try await AsyncTestWait.waitUntil("window ask_oracle dispatched", timeout: 10) {
                    dispatchCount == beforeCount + 1
                }
                let sibling = await materializer.materialize(sessionID: ownerB, bindings: [bindingB], visibleRoots: visibleRoots)
                let projection = try XCTUnwrap(sibling)
                XCTAssertTrue(projection.isFullyMaterialized)
                let loaded = await store.exactRootRef(path: bindingB.worktreeRootPath, kind: .sessionWorktree)
                XCTAssertEqual(try XCTUnwrap(loaded), projection.physicalRootRefs.first)
                await materializer.release(sessionID: ownerB)
                let unloaded = await store.exactRootRef(path: bindingB.worktreeRootPath, kind: .sessionWorktree)
                XCTAssertNil(unloaded)
                latestStream?.yield(.init(text: "Window A OK", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
                latestStream?.finish()
                let reply = try await task.value
                XCTAssertEqual(reply.objectValue?["response"]?.stringValue, "Window A OK")
                XCTAssertTrue(lastPromptXML.contains("WT_A_MARKER"), "Missing WT_A_MARKER (usesVirtual=\(usesVirtual)): \(lastPromptXML.prefix(600))")
                XCTAssertFalse(lastPromptXML.contains("WT_B_MARKER"))
                XCTAssertFalse(lastPromptXML.contains("MAIN_MARKER"))
            }

            // 2. Both branches fail closed with worktreeScopeUnavailable on own unbind during streaming.
            for usesVirtual in [true, false] {
                provideVirtualContext = usesVirtual
                let service = makeService()
                let beforeCount = dispatchCount
                let task = Task { @MainActor in
                    try await service.executeAskOracle(
                        args: [
                            "message": .string("Window own unbind \(usesVirtual)"),
                            "model": .string(AIModel.gpt54Mini.rawValue),
                            "additional_oracles": .array([])
                        ],
                        invocationContext: makeInvocation()
                    )
                }
                try await AsyncTestWait.waitUntil("window own unbind dispatched", timeout: 10) {
                    dispatchCount == beforeCount + 1
                }
                session.worktreeBindings = []
                latestStream?.yield(.init(text: "Unauthorized window answer", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
                latestStream?.finish()
                do {
                    _ = try await task.value
                    XCTFail("Window route must reject own unbind with worktreeScopeUnavailable")
                } catch let failure as MCPFileToolAuthorityFailure {
                    XCTAssertEqual(failure, .worktreeScopeUnavailable)
                }
                session.worktreeBindings = [bindingA]
            }

            // 3. Retained background standalone on Window route fails closed when checkout dir is replaced at same path.
            do {
                provideVirtualContext = true
                let service = makeService()
                let beforeCount = dispatchCount
                let receipt = try await service.executeAskOracle(
                    args: [
                        "message": .string("Window background own loss"),
                        "model": .string(AIModel.gpt54Mini.rawValue),
                        "additional_oracles": .array([]),
                        "background": .bool(true)
                    ],
                    invocationContext: makeInvocation()
                )
                XCTAssertEqual(receipt.objectValue?["status"], .string("running"))
                let chatID = try XCTUnwrap(receipt.objectValue?["chat_id"])
                let turnID = try XCTUnwrap(receipt.objectValue?["oracle_turn_id"])
                try await AsyncTestWait.waitUntil("window background dispatched", timeout: 10) {
                    dispatchCount == beforeCount + 1
                }
                let owner = try XCTUnwrap(session.oracleBackgroundOwner)
                let ref = try XCTUnwrap(OracleBackgroundInvocationRegistry.shared.snapshot(for: owner).invocations.first?.reference)

                let backup = directory.appendingPathComponent("wtA-backup", isDirectory: true)
                try FileManager.default.moveItem(at: wtA, to: backup)
                try FileManager.default.createDirectory(at: wtA, withIntermediateDirectories: true)
                latestStream?.yield(.init(text: "Unauthorized window bg answer", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
                latestStream?.finish()
                try await OracleBackgroundInvocationRegistry.shared.join(owner: owner, reference: ref)

                try FileManager.default.removeItem(at: wtA)
                try FileManager.default.moveItem(at: backup, to: wtA)

                let collected = try await service.executeOracleChatLog(
                    args: ["op": .string("collect"), "chat_id": chatID, "oracle_turn_id": turnID],
                    invocationContext: makeInvocation()
                )
                XCTAssertEqual(collected.objectValue?["status"], .string("unavailable"))
                XCTAssertEqual(collected.objectValue?["answer_ready"], .bool(false))
                XCTAssertNil(collected.objectValue?["answer"])
            }

            // 4. Reject missing/mismatched sessionRootAuthorization in OracleBoundWorktreeScopeProof.capture.
            do {
                let logicalRef = try XCTUnwrap(visibleRoots.first)
                let wtARecord = try await store.loadRoot(path: wtA.path, kind: .sessionWorktree)
                let physicalRef = WorkspaceRootRef(id: wtARecord.id, name: wtARecord.name, fullPath: wtARecord.standardizedFullPath)
                let missingAuthProjection = WorkspaceRootBindingProjection(
                    sessionID: fixture.sessionID,
                    boundRoots: [.init(
                        logicalRoot: logicalRef,
                        physicalRoot: physicalRef,
                        binding: bindingA,
                        sessionRootAuthorization: nil
                    )],
                    visibleLogicalRoots: visibleRoots
                )
                let missingAuthLookup = WorkspaceLookupContext(
                    rootScope: missingAuthProjection.lookupRootScope,
                    bindingProjection: missingAuthProjection
                )
                do {
                    _ = try await OracleBoundWorktreeScopeProof.capture(
                        lookup: missingAuthLookup,
                        expectedSessionID: fixture.sessionID,
                        expectedBindings: [bindingA],
                        store: store
                    )
                    XCTFail("Missing sessionRootAuthorization must fail closed for bound Oracle sends")
                } catch let failure as MCPFileToolAuthorityFailure {
                    XCTAssertEqual(failure, .worktreeScopeUnavailable)
                }
            }
        }
    }
#endif

final class OracleImageAttachmentLoaderTests: XCTestCase {
    private var testRoot: URL!

    override func setUpWithError() throws {
        testRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("oracle-image-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: testRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let testRoot {
            try? FileManager.default.removeItem(at: testRoot)
        }
    }

    func testRootCaptureRejectsSymlinkSubstitutionBeforeAcquisition() throws {
        for substituteAncestor in [false, true] {
            let fixture = testRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let ancestor = fixture.appendingPathComponent("ancestor", isDirectory: true)
            let root = ancestor.appendingPathComponent("root", isDirectory: true)
            let outside = fixture.appendingPathComponent("outside", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside.appendingPathComponent("root"), withIntermediateDirectories: true)
            // Prove acquisition works before substitution, so rejection cannot be vacuous.
            _ = try OracleImagePhysicalRootCapture.capture(physicalRootPath: root.path, index: 0)
            let substituted = substituteAncestor ? ancestor : root
            let target = substituteAncestor ? outside : outside.appendingPathComponent("root")
            XCTAssertThrowsError(try OracleImagePhysicalRootCapture.capture(
                physicalRootPath: root.path,
                index: 0,
                beforeAcquiringResolvedRoot: {
                    try FileManager.default.moveItem(at: substituted, to: fixture.appendingPathComponent("original"))
                    try FileManager.default.createSymbolicLink(at: substituted, withDestinationURL: target)
                }
            )) { error in
                XCTAssertEqual(error as? OracleAttachmentLoadError, .unsafePath(index: 0))
            }
        }
    }

    func testRootCaptureLoadsThroughSearchOnlyAncestorAndPrivatePath() throws {
        let ancestor = testRoot.appendingPathComponent("search-only", isDirectory: true)
        let root = ancestor.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let image = root.appendingPathComponent("image.png")
        try Self.pngData.write(to: image)
        try FileManager.default.setAttributes([.posixPermissions: 0o111], ofItemAtPath: ancestor.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ancestor.path) }
        let projection = try OracleImagePhysicalRootCapture.capture(physicalRootPath: root.path, index: 0)
            .projection(logicalRootPath: root.path)
        XCTAssertTrue(projection.resolvedPhysicalRootPath.hasPrefix("/private/"))
        let privateCapture = try OracleImagePhysicalRootCapture.capture(
            physicalRootPath: projection.resolvedPhysicalRootPath,
            index: 0
        )
        XCTAssertEqual(privateCapture.rootIdentity, projection.rootIdentity)
        let images = try OracleAttachmentLoader().load(
            requests: [.init(index: 0, path: image.path, title: nil)],
            authority: OracleImageWorkspaceAuthority(roots: [projection])
        )
        XCTAssertEqual(images.first?.bytes, Self.pngData)
    }

    func testLoadsClassicFormatsAndPreservesOrderWithoutPaths() throws {
        let fixtures: [(String, Data, ImageMediaType)] = [
            ("one.png", Self.pngData, .png),
            ("two.JPG", Self.jpegData, .jpeg),
            ("three.gif", Self.gifData, .gif),
            ("four.webp", Self.webpData, .webp)
        ]
        let requests = try fixtures.enumerated().map { index, fixture in
            let url = testRoot.appendingPathComponent(fixture.0)
            try fixture.1.write(to: url)
            return OracleAttachmentRequest(index: index, path: url.path, title: "Image \(index + 1)")
        }

        let images = try OracleAttachmentLoader().load(
            requests: requests,
            authority: authority(logical: testRoot, physical: testRoot)
        )

        XCTAssertEqual(images.map(\.imageMediaType), fixtures.map { Optional($0.2) })
        XCTAssertEqual(images.map(\.bytes), fixtures.map(\.1))
        XCTAssertEqual(images.map(\.title), ["Image 1", "Image 2", "Image 3", "Image 4"])
    }

    func testImageOnlyLegacyRequestsLoadClassicImagesAndRefuseEverythingElse() throws {
        let images = try [("one.png", Self.pngData), ("two.webp", Self.webpData)].enumerated().map { index, fixture in
            let url = testRoot.appendingPathComponent(fixture.0)
            try fixture.1.write(to: url)
            return OracleAttachmentRequest(index: index, path: url.path, title: nil, imageOnly: true)
        }
        let loaded = try OracleAttachmentLoader().load(
            requests: images,
            authority: authority(logical: testRoot, physical: testRoot)
        )
        XCTAssertEqual(loaded.map(\.bytes), [Self.pngData, Self.webpData])

        let refused: [(String, Data)] = [
            ("notes.txt", Data("plain text".utf8)),
            ("report.pdf", Data("%PDF-1.4\n%%EOF\n".utf8))
        ]
        for (name, data) in refused {
            let url = testRoot.appendingPathComponent(name)
            try data.write(to: url)
            // The same file is accepted through `attachments`; only the legacy alias is image-bounded.
            XCTAssertNoThrow(try OracleAttachmentLoader().load(
                requests: [.init(index: 0, path: url.path, title: nil)],
                authority: authority(logical: testRoot, physical: testRoot)
            ), name)
            XCTAssertThrowsError(try OracleAttachmentLoader().load(
                requests: [.init(index: 1, path: url.path, title: nil, imageOnly: true)],
                authority: authority(logical: testRoot, physical: testRoot)
            )) { error in
                XCTAssertEqual(error as? OracleAttachmentLoadError, .legacyImagesRequiresImage(index: 1), name)
            }
        }
    }

    func testLogicalPathReadsBoundPhysicalWorktreeFile() throws {
        let logicalRoot = testRoot.appendingPathComponent("logical", isDirectory: true)
        let physicalRoot = testRoot.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: logicalRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: physicalRoot, withIntermediateDirectories: true)
        try Data("not an image".utf8).write(to: logicalRoot.appendingPathComponent("asset.png"))
        try Self.pngData.write(to: physicalRoot.appendingPathComponent("asset.png"))

        let images = try OracleAttachmentLoader().load(
            requests: [.init(
                index: 0,
                path: logicalRoot.appendingPathComponent("asset.png").path,
                title: nil
            )],
            authority: authority(logical: logicalRoot, physical: physicalRoot)
        )

        XCTAssertEqual(images.first?.bytes, Self.pngData)
    }

    func testRejectsNonCanonicalOutsideAndSymlinkPathsWithoutLeakingThem() throws {
        let imageURL = testRoot.appendingPathComponent("image.png")
        try Self.pngData.write(to: imageURL)
        let linkURL = testRoot.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: imageURL)
        let siblingURL = testRoot.deletingLastPathComponent().appendingPathComponent("outside-\(UUID()).png")
        try Self.pngData.write(to: siblingURL)
        defer { try? FileManager.default.removeItem(at: siblingURL) }

        let cases = [
            "relative.png",
            testRoot.appendingPathComponent("folder/../image.png").path,
            siblingURL.path,
            linkURL.path
        ]
        for path in cases {
            XCTAssertThrowsError(try OracleAttachmentLoader().load(
                requests: [.init(index: 0, path: path, title: nil)],
                authority: authority(logical: testRoot, physical: testRoot)
            )) { error in
                XCTAssertFalse(error.localizedDescription.contains(testRoot.path))
                XCTAssertFalse(error.localizedDescription.contains("image.png"))
                XCTAssertFalse(error.localizedDescription.contains("link.png"))
            }
        }
    }

    func testAllowsSymlinkedTrustedRootButRejectsSymlinksBelowIt() throws {
        let actualRoot = testRoot.appendingPathComponent("actual", isDirectory: true)
        try FileManager.default.createDirectory(at: actualRoot, withIntermediateDirectories: true)
        try Self.gifData.write(to: actualRoot.appendingPathComponent("image.gif"))

        let trustedRoot = testRoot.appendingPathComponent("trusted-root", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: trustedRoot, withDestinationURL: actualRoot)
        let pinnedAuthority = try authority(logical: trustedRoot, physical: trustedRoot)
        let images = try OracleAttachmentLoader().load(
            requests: [.init(
                index: 0,
                path: trustedRoot.appendingPathComponent("image.gif").path,
                title: nil
            )],
            authority: pinnedAuthority
        )
        XCTAssertEqual(images.first?.bytes, Self.gifData)

        let retargetedRoot = testRoot.appendingPathComponent("retargeted", isDirectory: true)
        try FileManager.default.createDirectory(at: retargetedRoot, withIntermediateDirectories: true)
        let retargetedData = Data(Array("GIF87a".utf8) + [2, 0, 1, 0])
        try retargetedData.write(to: retargetedRoot.appendingPathComponent("image.gif"))
        try FileManager.default.removeItem(at: trustedRoot)
        try FileManager.default.createSymbolicLink(at: trustedRoot, withDestinationURL: retargetedRoot)
        let pinnedImages = try OracleAttachmentLoader().load(
            requests: [.init(
                index: 0,
                path: trustedRoot.appendingPathComponent("image.gif").path,
                title: nil
            )],
            authority: pinnedAuthority
        )
        XCTAssertEqual(pinnedImages.first?.bytes, Self.gifData)

        let realDirectory = actualRoot.appendingPathComponent("real-directory", isDirectory: true)
        try FileManager.default.createDirectory(at: realDirectory, withIntermediateDirectories: true)
        try Self.gifData.write(to: realDirectory.appendingPathComponent("nested.gif"))
        try FileManager.default.createSymbolicLink(
            at: actualRoot.appendingPathComponent("linked-directory", isDirectory: true),
            withDestinationURL: realDirectory
        )
        XCTAssertThrowsError(try OracleAttachmentLoader().load(
            requests: [.init(
                index: 0,
                path: trustedRoot.appendingPathComponent("linked-directory/nested.gif").path,
                title: nil
            )],
            authority: pinnedAuthority
        )) { error in
            guard let loadError = error as? OracleAttachmentLoadError else {
                return XCTFail("Expected OracleAttachmentLoadError, got \(error)")
            }
            XCTAssertTrue(
                loadError == .unsafePath(index: 0)
                    || loadError == .missingOrUnreadable(index: 0)
            )
        }
    }

    func testParentCancellationCancelsDetachedLoad() async throws {
        let imageURL = testRoot.appendingPathComponent("cancel.gif")
        try Self.gifData.write(to: imageURL)
        let authority = try authority(logical: testRoot, physical: testRoot)
        let started = DispatchSemaphore(value: 0)
        let loader = OracleAttachmentLoader(afterFirstRead: { _ in
            started.signal()
            let deadline = Date().addingTimeInterval(2)
            while !Task.isCancelled, Date() < deadline {
                Darwin.usleep(1000)
            }
            guard Task.isCancelled else {
                throw CancellationProbeError.notPropagated
            }
            throw CancellationError()
        })
        let task = Task {
            try await OracleAttachmentLoader.loadDetached(
                requests: [.init(index: 0, path: imageURL.path, title: nil)],
                authority: authority,
                loader: loader
            )
        }

        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected: parent cancellation reached detached loader work.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testEnforcesPerImageAndTotalLimitsBeforeReturningPayloads() throws {
        let firstURL = testRoot.appendingPathComponent("first.gif")
        let secondURL = testRoot.appendingPathComponent("second.gif")
        try Self.gifData.write(to: firstURL)
        try Self.gifData.write(to: secondURL)

        let requests: [OracleAttachmentRequest] = [
            .init(index: 0, path: firstURL.path, title: nil),
            .init(index: 1, path: secondURL.path, title: nil)
        ]
        let images = try OracleAttachmentLoader(
            limits: .init(
                maxCount: requests.count,
                maxBytesPerFile: Self.gifData.count,
                maxTotalBytes: Self.gifData.count * 2,
                maxTitleLength: 200,
                maxInlineTextBytes: 1024
            )
        ).load(
            requests: requests,
            authority: authority(logical: testRoot, physical: testRoot)
        )
        XCTAssertEqual(images.map(\.bytes), [Self.gifData, Self.gifData])
        XCTAssertEqual(images.map(\.imageMediaType), [.gif, .gif])

        XCTAssertThrowsError(try OracleAttachmentLoader(
            limits: .init(
                maxCount: 10,
                maxBytesPerFile: Self.gifData.count - 1,
                maxTotalBytes: 100,
                maxTitleLength: 200,
                maxInlineTextBytes: 1024
            ),
            afterFirstRead: { _ in XCTFail("Oversized image must be rejected before reading bytes") }
        ).load(
            requests: [.init(index: 0, path: firstURL.path, title: nil)],
            authority: authority(logical: testRoot, physical: testRoot)
        )) { error in
            XCTAssertEqual(
                error as? OracleAttachmentLoadError,
                .tooLarge(index: 0, maximumBytes: Self.gifData.count - 1)
            )
        }

        XCTAssertThrowsError(try OracleAttachmentLoader(
            limits: .init(
                maxCount: 10,
                maxBytesPerFile: Self.gifData.count,
                maxTotalBytes: Self.gifData.count * 2 - 1,
                maxTitleLength: 200,
                maxInlineTextBytes: 1024
            ),
            afterFirstRead: { _ in XCTFail("Oversized aggregate must be rejected before reading any image bytes") }
        ).load(
            requests: [
                .init(index: 0, path: firstURL.path, title: nil),
                .init(index: 1, path: secondURL.path, title: nil)
            ],
            authority: authority(logical: testRoot, physical: testRoot)
        )) { error in
            XCTAssertEqual(
                error as? OracleAttachmentLoadError,
                .totalTooLarge(maximumBytes: Self.gifData.count * 2 - 1)
            )
        }
    }

    func testJPEGDetectionIsByteLevelAndToleratesTrailingBytes() throws {
        // Legal JPEGs may carry padding or appended metadata after the EOI marker; the loader
        // performs format sniffing (SOI + marker), not full decodability validation.
        let paddedJPEGURL = testRoot.appendingPathComponent("padded.jpg")
        try (Self.jpegData + Data([0x00, 0x00, 0xAA])).write(to: paddedJPEGURL)
        let truncatedJPEGURL = testRoot.appendingPathComponent("truncated.jpg")
        try Self.jpegData.dropLast(2).write(to: truncatedJPEGURL)

        let images = try OracleAttachmentLoader().load(
            requests: [
                .init(index: 0, path: paddedJPEGURL.path, title: nil),
                .init(index: 1, path: truncatedJPEGURL.path, title: nil)
            ],
            authority: authority(logical: testRoot, physical: testRoot)
        )
        XCTAssertEqual(images.map(\.imageMediaType), [.jpeg, .jpeg])
        XCTAssertEqual(images[0].bytes, Self.jpegData + Data([0x00, 0x00, 0xAA]))
    }

    func testDecodableMinimalPNGPassesFormatSniffing() throws {
        // A real 1x1 PNG fixture (valid IHDR/IDAT/IEND), not just a magic-byte header.
        let pngURL = testRoot.appendingPathComponent("pixel.png")
        try Self.realPNGData.write(to: pngURL)

        let images = try OracleAttachmentLoader().load(
            requests: [.init(index: 0, path: pngURL.path, title: nil)],
            authority: authority(logical: testRoot, physical: testRoot)
        )
        XCTAssertEqual(images.first?.imageMediaType, .png)
        XCTAssertEqual(images.first?.bytes, Self.realPNGData)
    }

    func testDeriveAuthorityIsolatesUnavailableRootsPerImage() throws {
        let missingRoot = testRoot.appendingPathComponent("missing-root", isDirectory: true)
        let authority = try OracleAttachmentLoader.deriveAuthority(rootSpecs: [
            OracleImageRootSpec(
                physicalRootPath: testRoot.path,
                logicalRootPaths: [testRoot.path]
            ),
            OracleImageRootSpec(
                physicalRootPath: missingRoot.path,
                logicalRootPaths: [missingRoot.path, testRoot.appendingPathComponent("alias").path]
            )
        ])
        XCTAssertEqual(authority.roots.count, 1)
        XCTAssertEqual(authority.unavailableRoots.count, 1)

        let imageURL = testRoot.appendingPathComponent("image.png")
        try Self.pngData.write(to: imageURL)
        let images = try OracleAttachmentLoader().load(
            requests: [.init(index: 0, path: imageURL.path, title: nil)],
            authority: authority
        )
        XCTAssertEqual(images.first?.bytes, Self.pngData)

        // A path under the unavailable root fails closed with an accurate per-image error.
        XCTAssertThrowsError(try OracleAttachmentLoader().load(
            requests: [.init(
                index: 7,
                path: missingRoot.appendingPathComponent("image.png").path,
                title: nil
            )],
            authority: authority
        )) { error in
            XCTAssertEqual(error as? OracleAttachmentLoadError, .missingOrUnreadable(index: 7))
        }
        // Unrelated paths still fail as outside authority.
        XCTAssertThrowsError(try OracleAttachmentLoader().load(
            requests: [.init(index: 3, path: "/nonexistent-outside/image.png", title: nil)],
            authority: authority
        )) { error in
            XCTAssertEqual(error as? OracleAttachmentLoadError, .outsideAuthority(index: 3))
        }
    }

    func testUnavailableNestedBindingFailsInsteadOfFallingBackToBroaderRoot() throws {
        // The nested binding's physical root is missing, but the same logical path also
        // exists inside the available parent. The unavailable binding is more specific, so
        // it must win the request and fail — not silently load the parent's copy.
        let nestedLogical = testRoot.appendingPathComponent("pkg", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedLogical, withIntermediateDirectories: true)
        try Self.pngData.write(to: nestedLogical.appendingPathComponent("diagram.png"))
        let missingPhysical = testRoot.appendingPathComponent("missing-worktree", isDirectory: true)

        let authority = try OracleAttachmentLoader.deriveAuthority(rootSpecs: [
            OracleImageRootSpec(
                physicalRootPath: testRoot.path,
                logicalRootPaths: [testRoot.path]
            ),
            OracleImageRootSpec(
                physicalRootPath: missingPhysical.path,
                logicalRootPaths: [nestedLogical.path]
            )
        ])
        XCTAssertEqual(authority.roots.count, 1)
        XCTAssertEqual(authority.unavailableRoots.count, 1)

        XCTAssertThrowsError(try OracleAttachmentLoader().load(
            requests: [.init(
                index: 4,
                path: nestedLogical.appendingPathComponent("diagram.png").path,
                title: nil
            )],
            authority: authority
        )) { error in
            XCTAssertEqual(error as? OracleAttachmentLoadError, .missingOrUnreadable(index: 4))
        }
    }

    func testUnavailableBindingAtEqualSpecificityFailsClosed() throws {
        // An available root and a failed binding claim the same logical prefix. The conflict
        // is ambiguous, so the request fails rather than trusting the available root.
        let missingPhysical = testRoot.appendingPathComponent("missing-worktree", isDirectory: true)
        let authority = try OracleAttachmentLoader.deriveAuthority(rootSpecs: [
            OracleImageRootSpec(
                physicalRootPath: testRoot.path,
                logicalRootPaths: [testRoot.path]
            ),
            OracleImageRootSpec(
                physicalRootPath: missingPhysical.path,
                logicalRootPaths: [testRoot.path]
            )
        ])
        XCTAssertEqual(authority.roots.count, 1)
        XCTAssertEqual(authority.unavailableRoots.count, 1)

        let imageURL = testRoot.appendingPathComponent("image.png")
        try Self.pngData.write(to: imageURL)
        XCTAssertThrowsError(try OracleAttachmentLoader().load(
            requests: [.init(index: 2, path: imageURL.path, title: nil)],
            authority: authority
        )) { error in
            XCTAssertEqual(error as? OracleAttachmentLoadError, .missingOrUnreadable(index: 2))
        }
    }

    func testLoadsPDFAndTextAsTheirOwnKindsAndKeepsImageNamedNonImagesAsErrors() throws {
        let pdfURL = testRoot.appendingPathComponent("report.pdf")
        let pdfBytes = Data("%PDF-1.4\n1 0 obj\n<< >>\nendobj\n%%EOF\n".utf8)
        try pdfBytes.write(to: pdfURL)
        let csvURL = testRoot.appendingPathComponent("data.csv")
        try Data("a,b\n1,2\n".utf8).write(to: csvURL)
        let blobURL = testRoot.appendingPathComponent("blob.dat")
        try Data([0x00, 0x01, 0x02, 0xFF]).write(to: blobURL)

        let loaded = try OracleAttachmentLoader().load(
            requests: [
                .init(index: 0, path: pdfURL.path, title: nil),
                .init(index: 1, path: csvURL.path, title: "Table"),
                .init(index: 2, path: blobURL.path, title: nil)
            ],
            authority: authority(logical: testRoot, physical: testRoot)
        )
        XCTAssertEqual(loaded.map(\.payload.kind), [.pdf, .text, .binary])
        XCTAssertEqual(loaded.map(\.fileName), ["report.pdf", "data.csv", "blob.dat"])
        XCTAssertEqual(loaded[0].bytes, pdfBytes)
        XCTAssertEqual(loaded[1].title, "Table")

        let fakeImageURL = testRoot.appendingPathComponent("notes.png")
        try Data("plain text, not a picture".utf8).write(to: fakeImageURL)
        XCTAssertThrowsError(try OracleAttachmentLoader().load(
            requests: [.init(index: 0, path: fakeImageURL.path, title: nil)],
            authority: authority(logical: testRoot, physical: testRoot)
        )) { error in
            XCTAssertEqual(
                error as? OracleAttachmentLoadError,
                .extensionMismatch(index: 0, fileName: "notes.png", detected: "text")
            )
            XCTAssertTrue(error.localizedDescription.contains("notes.png"))
        }
    }

    func testRejectsExtensionMismatchAndFileReplacementDuringRead() throws {
        let mismatchURL = testRoot.appendingPathComponent("wrong.jpg")
        try Self.pngData.write(to: mismatchURL)
        XCTAssertThrowsError(try OracleAttachmentLoader().load(
            requests: [.init(index: 0, path: mismatchURL.path, title: nil)],
            authority: authority(logical: testRoot, physical: testRoot)
        )) { error in
            XCTAssertEqual(
                error as? OracleAttachmentLoadError,
                .extensionMismatch(index: 0, fileName: "wrong.jpg", detected: "image/png")
            )
        }

        let changingURL = testRoot.appendingPathComponent("changing.gif")
        try Self.gifData.write(to: changingURL)
        let replacement = Data(Array("GIF87a".utf8) + [2, 0, 1, 0])
        let loader = OracleAttachmentLoader(afterFirstRead: { _ in
            try replacement.write(to: changingURL, options: .atomic)
        })
        XCTAssertThrowsError(try loader.load(
            requests: [.init(index: 0, path: changingURL.path, title: nil)],
            authority: authority(logical: testRoot, physical: testRoot)
        )) { error in
            XCTAssertEqual(error as? OracleAttachmentLoadError, .changedWhileReading(index: 0))
        }
    }

    func testPhysicalRootCapturePinsEveryAliasToOneIdentity() throws {
        let originalRoot = testRoot.appendingPathComponent("original", isDirectory: true)
        let retargetedRoot = testRoot.appendingPathComponent("retargeted", isDirectory: true)
        try FileManager.default.createDirectory(at: originalRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: retargetedRoot, withIntermediateDirectories: true)
        try Self.gifData.write(to: originalRoot.appendingPathComponent("image.gif"))
        let replacement = Data(Array("GIF87a".utf8) + [2, 0, 1, 0])
        try replacement.write(to: retargetedRoot.appendingPathComponent("image.gif"))

        let trustedRoot = testRoot.appendingPathComponent("trusted-root", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: trustedRoot, withDestinationURL: originalRoot)
        let capture = try OracleImagePhysicalRootCapture.capture(
            physicalRootPath: trustedRoot.path,
            index: 0
        )
        let firstAlias = testRoot.appendingPathComponent("alias-a", isDirectory: true)
        let firstProjection = capture.projection(logicalRootPath: firstAlias.path)

        try FileManager.default.removeItem(at: trustedRoot)
        try FileManager.default.createSymbolicLink(at: trustedRoot, withDestinationURL: retargetedRoot)
        let secondAlias = testRoot.appendingPathComponent("alias-b", isDirectory: true)
        let secondProjection = capture.projection(logicalRootPath: secondAlias.path)

        XCTAssertEqual(firstProjection.rootIdentity, secondProjection.rootIdentity)
        XCTAssertEqual(firstProjection.resolvedPhysicalRootPath, secondProjection.resolvedPhysicalRootPath)

        let images = try OracleAttachmentLoader().load(
            requests: [
                .init(index: 0, path: firstAlias.appendingPathComponent("image.gif").path, title: nil),
                .init(index: 1, path: secondAlias.appendingPathComponent("image.gif").path, title: nil),
                .init(index: 2, path: trustedRoot.appendingPathComponent("image.gif").path, title: nil)
            ],
            authority: OracleImageWorkspaceAuthority(roots: [
                firstProjection,
                secondProjection,
                capture.projection(logicalRootPath: trustedRoot.path)
            ])
        )
        XCTAssertEqual(images.map(\.bytes), [Self.gifData, Self.gifData, Self.gifData])
    }

    func testSessionAttachmentAuthorizesOnlyThatExactFileOutsideWorkspaceRoots() throws {
        let workspaceRoot = testRoot.appendingPathComponent("workspace", isDirectory: true)
        let store = testRoot.appendingPathComponent("agent_attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let attached = store.appendingPathComponent("ATTACHED.png")
        let sibling = store.appendingPathComponent("OTHER-SESSION.png")
        let outside = testRoot.appendingPathComponent("outside.png")
        try Self.pngData.write(to: attached)
        try Self.gifData.write(to: sibling)
        try Self.pngData.write(to: outside)

        let authority = try OracleAttachmentLoader.deriveAuthority(
            rootSpecs: [OracleImageRootSpec(physicalRootPath: workspaceRoot.path, logicalRootPaths: [workspaceRoot.path])],
            sessionAttachmentPaths: [attached.path]
        )

        let images = try OracleAttachmentLoader().load(
            requests: [.init(index: 0, path: attached.path, title: nil)],
            authority: authority
        )
        XCTAssertEqual(images.map(\.bytes), [Self.pngData])

        // The temp directory is reached through /var -> /private/var; both spellings name the file.
        let resolvedAttached = attached.resolvingSymlinksInPath().path
        XCTAssertEqual(
            try OracleAttachmentLoader().load(
                requests: [.init(index: 0, path: resolvedAttached, title: nil)],
                authority: authority
            ).map(\.bytes),
            [Self.pngData]
        )

        // Neither another file in the same managed store nor an arbitrary outside path is authorized.
        for (index, url) in [sibling, outside].enumerated() {
            XCTAssertThrowsError(try OracleAttachmentLoader().load(
                requests: [.init(index: index, path: url.path, title: nil)],
                authority: authority
            )) { error in
                XCTAssertEqual(error as? OracleAttachmentLoadError, .outsideAuthority(index: index))
            }
        }
        // Without the session allowance, the attached file itself is outside authority too.
        let rootsOnly = try OracleAttachmentLoader.deriveAuthority(rootSpecs: [
            OracleImageRootSpec(physicalRootPath: workspaceRoot.path, logicalRootPaths: [workspaceRoot.path])
        ])
        XCTAssertThrowsError(try OracleAttachmentLoader().load(
            requests: [.init(index: 0, path: attached.path, title: nil)],
            authority: rootsOnly
        )) { error in
            XCTAssertEqual(error as? OracleAttachmentLoadError, .outsideAuthority(index: 0))
        }
    }

    func testSessionAttachmentReplacedBySymlinkIsRejected() throws {
        let store = testRoot.appendingPathComponent("agent_attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let attached = store.appendingPathComponent("ATTACHED.png")
        let target = testRoot.appendingPathComponent("secret.png")
        try Self.pngData.write(to: target)
        try FileManager.default.createSymbolicLink(at: attached, withDestinationURL: target)

        let authority = try OracleAttachmentLoader.deriveAuthority(
            rootSpecs: [],
            sessionAttachmentPaths: [attached.path]
        )
        XCTAssertThrowsError(try OracleAttachmentLoader().load(
            requests: [.init(index: 0, path: attached.path, title: nil)],
            authority: authority
        ))
    }

    private func authority(logical: URL, physical: URL) throws -> OracleImageWorkspaceAuthority {
        let capture = try OracleImagePhysicalRootCapture.capture(
            physicalRootPath: physical.path,
            index: 0
        )
        return OracleImageWorkspaceAuthority(roots: [
            capture.projection(logicalRootPath: logical.path)
        ])
    }

    private enum CancellationProbeError: Error {
        case notPropagated
    }

    private static let pngData: Data = {
        var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        bytes += [0, 0, 0, 13]
        bytes += Array("IHDR".utf8)
        bytes += Array(repeating: 0, count: 17)
        return Data(bytes)
    }()

    /// A genuine 1x1 transparent PNG (signature + IHDR + IDAT + IEND).
    private static let realPNGData = Data(
        base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
    )!

    private static let jpegData = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0xFF, 0xD9])
    private static let gifData = Data(Array("GIF89a".utf8) + [1, 0, 1, 0])
    private static let webpData = Data(Array("RIFF".utf8) + [0, 0, 0, 0] + Array("WEBPVP8 ".utf8))
}
