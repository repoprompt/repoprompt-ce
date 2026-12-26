import Combine
import Foundation
import MCP
import os
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
@testable import RepoPromptMCPServer
import RepoPromptMCPToolOutput
import RepoPromptSettingsCore
@testable import RepoPromptWorkspaceContext
import XCTest

private enum OracleFoundationContext {
    @TaskLocal static var marker: Int?
}

@MainActor
private final class OracleFoundationGate {
    private(set) var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        opened = true
        let ready = waiters
        waiters.removeAll()
        ready.forEach { $0.resume() }
    }
}

private final class GatedDisposalProvider: BlankProvider {
    let started: XCTestExpectation
    let disposing: XCTestExpectation
    let wait: () async -> Void

    init(started: XCTestExpectation, disposing: XCTestExpectation, wait: @escaping () async -> Void) {
        self.started = started
        self.disposing = disposing
        self.wait = wait
    }

    override func streamMessage(_ aiMessage: AIMessage, model: AIModel, maxTokens: Int?) -> AsyncThrowingStream<AIStreamResult, Error> {
        started.fulfill()
        return AsyncThrowingStream { _ in }
    }

    override func dispose() async {
        disposing.fulfill()
        await wait()
    }
}

@MainActor
final class OracleGroupCancellationAdapterTests: XCTestCase {
    private func conversationFixture() async throws -> (OracleViewModel, OracleSendTabContext, WorkspaceModel) {
        let fixture = try await AgentRunMCPControlledSessionContext.make(workspaceNamePrefix: "Shared Oracle", workspaceSwitchReason: "Oracle history test", clientName: "Oracle", unusedStartRunMessage: "unused")
        addTeardownBlock { await fixture.cleanup() }
        let window = fixture.window
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        window.apiSettingsViewModel.openAIApiKey = "test-key"
        window.apiSettingsViewModel.isOpenAIKeyValid = true
        let preferences = GlobalSettingsStore.shared
        let previous = preferences.additionalOracleModelRaws()
        try preferences.setAdditionalOracleModelRaws([AIModel.gpt54.rawValue], commit: false)
        addTeardownBlock { @MainActor in try preferences.setAdditionalOracleModelRaws(previous, commit: false) }
        return (window.oracleViewModel, makeTabContext(workspaceID: workspace.id, tabID: fixture.session.tabID, lookup: .visibleWorkspace), workspace)
    }

    func testClearFencesUnsavedSingleAndEveryBackgroundOwner() async throws {
        let (oracle, context, workspace) = try await conversationFixture()
        let stream = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
        let provider = OracleFoundationGate()
        let entered = expectation(description: "provider admitted")
        oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
            entered.fulfill()
            await provider.wait()
            return (UUID(), stream.stream)
        }
        defer { provider.release()
            stream.continuation.finish()
        }
        let execution = try oracle.agentOracleExecution(context: context, requireCurrent: {})
        let args: [String: Value] = ["model": .string(AIModel.gpt54Mini.rawValue), "message": .string("pending"), "additional_oracles": .array([])]
        let foreground = Task { try await execution.send(args, context: context) }
        await fulfillment(of: [entered], timeout: 5)
        let singleID = try XCTUnwrap(oracle.streamingSessions.first)
        let initial = try await oracle.chatData.oracleSession(id: singleID, workspace: workspace)
        XCTAssertNil(initial)
        let groupArgs = args.merging(["additional_oracles": .array([.string(AIModel.gpt54.rawValue)])]) { _, new in new }
        let prepared = try await execution.prepareBackground(groupArgs, context: context, worker: execution)
        let registry = OracleBackgroundInvocationRegistry.shared
        func owner() -> OracleBackgroundInvocationRegistry.Owner {
            .init(workspaceID: workspace.id, binding: .init(tabID: UUID(), sessionID: UUID()))
        }
        let draining = owner(), drained = owner(), unseen = owner()
        await registry.close(drained).value
        let releaseDrain = OracleFoundationGate()
        defer { releaseDrain.release() }
        _ = try await registry.start(owner: draining, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { job in
            try await job.prepared(self.registryPrepared(job))
            await releaseDrain.wait()
        }
        let clear = Task { await oracle.clearAllChats() }
        try await AsyncTestWait.waitUntil("workspace clear has closed its known owners") { registry.admissionIsClosed(for: draining) }
        let control = execution.history.backgroundControl(store: execution.store)
        for target in [unseen, drained] {
            let caller = OracleBackgroundCaller(owner: target, runID: UUID(), validate: { true }, bindingIsCurrent: { true }, admitsStart: { true }, installStopOwner: { XCTFail("Invalidated preparation installed a Stop owner")
                return true
            }, settled: {})
            let refused = try await control.start(args: groupArgs, caller: caller, invocationID: UUID(), prepare: { prepared })
            XCTAssertEqual(refused.objectValue?["code"], .string("oracle_background_busy"))
            do {
                _ = try await execution.prepareBackground(groupArgs, context: context, worker: execution)
                XCTFail("Preparation during workspace clear must refuse")
            } catch is CancellationError {}
        }
        releaseDrain.release()
        await clear.value
        XCTAssertFalse(prepared.historyIsOpen())
        provider.release()
        stream.continuation.yield(.init(text: "obsolete", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
        stream.continuation.finish()
        do { _ = try await foreground.value
            XCTFail("Cleared foreground answer was delivered")
        } catch is CancellationError {}
        let late = try await oracle.chatData.oracleSession(id: singleID, workspace: workspace)
        XCTAssertNil(late)
        XCTAssertFalse(oracle.streamingSessions.contains(singleID))
        let fresh = try await execution.prepareBackground(groupArgs, context: context, worker: execution)
        XCTAssertTrue(fresh.historyIsOpen())
    }

    func testStandaloneDeletionFencesPreparedAndIncomingRequestsBeforeJoiningWorker() async throws {
        let (oracle, context, workspace) = try await conversationFixture()
        let execution = try oracle.agentOracleExecution(context: context, requireCurrent: {})
        let seed = ChatSession(workspaceID: workspace.id, composeTabID: context.tabID, preferredAIModel: AIModel.gpt54Mini.rawValue, oracleExecutionAuthority: .frozen)
        let file = try await oracle.chatData.saveChatSession(seed, for: workspace)
        let args: [String: Value] = ["message": .string("continue"), "chat_id": .string(seed.shortID)]
        let prepared = try await execution.prepareBackground(args, context: context, worker: execution)
        XCTAssertEqual(prepared.singleChatID, seed.id)
        XCTAssertTrue(prepared.historyIsOpen())

        let registry = OracleBackgroundInvocationRegistry.shared
        let owner = OracleBackgroundInvocationRegistry.Owner(workspaceID: workspace.id, binding: .init(tabID: context.tabID, sessionID: UUID()))
        let handle = OracleBackgroundInvocationRegistry.SingleHandle(chatID: seed.id, turnID: OracleBackgroundContract.makeStandaloneTurnID())
        let settling = AgentSessionLinkStopSignal<Void>()
        let resume = AgentSessionLinkStopSignal<Void>()
        defer { resume.finish(()) }
        _ = try await registry.start(
            owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true },
            settled: {
                settling.finish(())
                await resume.value()
            }
        ) { job in
            try job.reserveSingle(handle, mode: "chat")
            try await job.preparedSingle()
            job.recordSingleOutcome(.completed("private answer", saved: true))
        }
        await settling.value()
        XCTAssertNil(registry.singleReservation(chatID: seed.id))
        let started = AgentSessionLinkStopSignal<Void>()
        let deleting = Task { @MainActor in
            started.finish(())
            await oracle.deleteSession(seed)
        }
        await started.value()
        let admission = OracleHistoryAdmission.shared
        let duringDeletion = try admission.capture(workspaceID: workspace.id)
        XCTAssertFalse(prepared.historyIsOpen())
        XCTAssertFalse(admission.isCurrent(duringDeletion, sessionID: seed.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        resume.finish(())
        await deleting.value

        XCTAssertFalse(prepared.historyIsOpen())
        XCTAssertFalse(admission.isCurrent(duringDeletion, sessionID: seed.id))
        let fresh = try admission.capture(workspaceID: workspace.id)
        XCTAssertTrue(admission.isCurrent(fresh, sessionID: seed.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(registry.singleSnapshot(handle, owner: owner))
        await registry.close(owner).value
        try registry.remove(owner)
    }

    func testSingleProgressAndFinishAreBoundToExactQuery() async throws {
        let (oracle, context, workspace) = try await conversationFixture()
        var stream = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
        oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in (UUID(), stream.stream) }
        let execution = try oracle.agentOracleExecution(context: context, requireCurrent: {})
        let args: [String: Value] = ["model": .string(AIModel.gpt54Mini.rawValue), "message": .string("first"), "additional_oracles": .array([])]
        let first = Task { try await execution.send(args, context: context) }
        try await AsyncTestWait.waitUntil("unsaved single appeared") { !oracle.streamingSessions.isEmpty }
        let id = try XCTUnwrap(oracle.streamingSessions.first), query = try XCTUnwrap(oracle.activeQueryId(for: id))
        XCTAssertEqual(oracle.messagesSnapshot(for: id).last?.modelName, AIModel.gpt54Mini.displayName)
        stream.continuation.yield(.init(text: "one", reasoning: "think", tokens: .init()))
        stream.continuation.yield(.init(text: " two", reasoning: " twice", tokens: .init()))
        try await AsyncTestWait.waitUntil("accumulated live message") {
            let last = oracle.messagesSnapshot(for: id).last
            return last?.content == "one two" && last?.reasoningContent == "think twice"
        }
        let late = OracleViewModel(aiQueriesService: oracle.aiQueriesService, promptViewModel: oracle.promptViewModel, workspaceManager: oracle.workspaceManager, chatData: oracle.chatData)
        XCTAssertEqual(late.activeQueryId(for: id), query)
        XCTAssertEqual(late.messagesSnapshot(for: id).last?.content, "one two")
        XCTAssertEqual(late.messagesSnapshot(for: id).last?.modelName, AIModel.gpt54Mini.displayName)
        late.prepareChatSessionCatalog(for: workspace)
        late.prepareChatSessionCatalog(for: WorkspaceModel(name: "Away", repoPaths: []))
        XCTAssertFalse(late.streamingSessions.contains(id))
        late.prepareChatSessionCatalog(for: workspace)
        XCTAssertEqual(late.activeQueryId(for: id), query)
        XCTAssertEqual(late.messagesSnapshot(for: id).last?.reasoningContent, "think twice")
        stream.continuation.yield(.init(text: "", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
        stream.continuation.finish()
        let reply = try await first.value
        let saved = try await oracle.chatData.oracleSession(id: id, workspace: workspace)
        XCTAssertEqual(saved?.messages.last?.modelName, AIModel.gpt54Mini.displayName)
        XCTAssertEqual(saved?.preferredAIModel, AIModel.gpt54Mini.rawValue)
        XCTAssertFalse(late.streamingSessions.contains(id))
        XCTAssertFalse(oracle.streamingSessions.contains(id))
        stream = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
        let follow = Task { try await execution.send(["chat_id": XCTUnwrap(reply["chat_id"]), "message": .string("follow")], context: context) }
        try await AsyncTestWait.waitUntil("continued single appeared") { oracle.streamingSessions.contains(id) }
        execution.history.publish(.turnFinished(sessionID: id, queryID: query))
        XCTAssertTrue(oracle.streamingSessions.contains(id))
        follow.cancel()
        stream.continuation.finish()
        do { _ = try await follow.value
            XCTFail("Cancelled continuation delivered")
        } catch {}
        XCTAssertFalse(oracle.streamingSessions.contains(id))
    }

    func testWindowAndSharedOracleTakeTurnsOnTheSameChat() async throws {
        let (oracle, context, workspace) = try await conversationFixture()
        var seed = ChatSession(workspaceID: workspace.id, composeTabID: context.tabID, preferredAIModel: AIModel.gpt54Mini.rawValue, oracleExecutionAuthority: .frozen)
        seed.messages = [.init(isUser: true, rawText: "seed", sequenceIndex: 0)]
        seed.fileURL = try await oracle.chatData.saveChatSession(seed, for: workspace)
        oracle.sessions.append(seed)
        let id = seed.id
        let shortID = seed.shortID
        let windowStream = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
        let sharedStream = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
        let lastStream = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
        let pendingSave = OracleFoundationGate()
        var expectedStream: AsyncThrowingStream<ChatStreamOutput, Error>? = windowStream.stream
        var providerCalls = 0
        oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
            guard let stream = expectedStream else {
                XCTFail("A competing turn reached the provider")
                throw CancellationError()
            }
            expectedStream = nil
            providerCalls += 1
            return (UUID(), stream)
        }
        defer {
            pendingSave.release()
            windowStream.continuation.finish()
            sharedStream.continuation.finish()
            lastStream.continuation.finish()
            oracle.setOraclePostPackagingTransportOverrideForTesting(nil)
        }
        let execution = try oracle.agentOracleExecution(context: context, requireCurrent: {})

        func args(_ message: String) -> [String: Value] {
            ["chat_id": .string(shortID), "message": .string(message)]
        }
        func sendFromWindow(_ message: String) async throws -> [String: Value] {
            try await oracle.tool_chatSendWithConfiguredRoster(args: args(message), promptVM: oracle.promptViewModel, tabContext: context)
        }
        func finish(_ output: AsyncThrowingStream<ChatStreamOutput, Error>.Continuation, text: String) {
            output.yield(.init(text: text, reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            output.finish()
        }

        let physical = Task { try await sendFromWindow("window turn") }
        try await AsyncTestWait.waitUntil("the window owns the provider") { providerCalls == 1 }
        let physicalQuery = try XCTUnwrap(oracle.activeQueryId(for: id))
        do {
            _ = try await execution.send(args("blocked shared turn"), context: context)
            XCTFail("The shared route must not replace a live window turn")
        } catch let error as ChatToolError {
            XCTAssertEqual(error.code, .invalidParams)
            XCTAssertEqual(error.message, "An Oracle turn is already running for this chat")
        }
        XCTAssertEqual(oracle.activeQueryId(for: id), physicalQuery)

        oracle.scheduleTrackedAutosave(for: seed) { await pendingSave.wait() }
        finish(windowStream.continuation, text: "window answer")
        try await AsyncTestWait.waitUntil("the window finalized its answer while its save is held") {
            oracle.messagesSnapshot(for: id).last?.isFinalized == true
        }
        do {
            _ = try await execution.send(args("blocked during save"), context: context)
            XCTFail("The window must keep the chat through durable publication")
        } catch let error as ChatToolError {
            XCTAssertEqual(error.code, .invalidParams)
            XCTAssertEqual(error.message, "An Oracle turn is already running for this chat")
        }
        pendingSave.release()
        _ = try await physical.value

        expectedStream = sharedStream.stream
        let shared = Task { try await execution.send(args("shared turn"), context: context) }
        try await AsyncTestWait.waitUntil("the shared route owns the provider") { providerCalls == 2 }
        let sharedQuery = try XCTUnwrap(oracle.activeQueryId(for: id))
        do {
            _ = try await sendFromWindow("blocked window turn")
            XCTFail("The window route must not cancel a live shared turn")
        } catch let error as ChatToolError {
            XCTAssertEqual(error.code, .invalidParams)
            XCTAssertEqual(error.message, "An Oracle turn is already running for this chat")
        }
        XCTAssertEqual(oracle.activeQueryId(for: id), sharedQuery)
        finish(sharedStream.continuation, text: "shared answer")
        _ = try await shared.value

        expectedStream = lastStream.stream
        finish(lastStream.continuation, text: "window follow-up answer")
        _ = try await sendFromWindow("window follow-up")
        let saved = try await oracle.chatData.oracleSession(id: id, workspace: workspace)
        XCTAssertEqual(saved?.messages.map(\.rawText), [
            "seed", "window turn", "window answer", "shared turn", "shared answer", "window follow-up", "window follow-up answer"
        ])
        XCTAssertEqual(providerCalls, 3)
    }

    func testOwnerDrainJoinsProviderDisposal() async throws {
        let entered = expectation(description: "stream opened")
        let disposing = expectation(description: "provider disposing")
        let releaseDisposal = OracleFoundationGate()
        let provider = GatedDisposalProvider(started: entered, disposing: disposing, wait: { await releaseDisposal.wait() })
        let keys = KeyManager()
        let service = AIQueriesService(keyManager: keys, createProvider: { _ in provider })
        let runtime = OracleHeadlessRuntime(aiQueriesService: service)
        let registry = OracleBackgroundInvocationRegistry()
        let owner = registryOwner()
        let queryID = UUID()
        _ = try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { job in
            let document = try self.registryPrepared(job)
            try await job.prepared(document)
            let identity = OracleBackgroundInvocationRegistry.QueryIdentity(sessionID: document.members[0].memberID.rawValue, queryID: queryID)
            try job.registerQuery(laneIndex: 0, identity: identity, isCurrent: { $0 == identity }, cancel: { _ in await runtime.cancelStream(for: queryID) })
            _ = try await runtime.execute(message: AIMessage(systemPrompt: "", userMessage: "wait"), model: .gpt54, tabID: queryID, completionPolicy: .providerCompleted)
        }
        await fulfillment(of: [entered], timeout: 5)
        let drain = registry.close(owner)
        await fulfillment(of: [disposing], timeout: 5)
        let earlyExit = expectation(description: "host drain returned during disposal")
        earlyExit.isInverted = true
        let observer = Task {
            await drain.value
            if !releaseDisposal.opened { earlyExit.fulfill() }
        }
        await fulfillment(of: [earlyExit], timeout: 0.1)
        releaseDisposal.release()
        await observer.value
        XCTAssertFalse(registry.snapshot(for: owner).invocations.contains { $0.phase.isLive })
    }

    func testGroupedTranscriptsReplayBothLanesAndRecoverOnlyAnEmptySibling() async throws {
        let (oracle, context, workspace) = try await conversationFixture()
        var outputs: [AIModel: AsyncThrowingStream<ChatStreamOutput, Error>.Continuation] = [:]
        oracle.setOraclePostPackagingTransportOverrideForTesting { _, model in
            let stream = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
            outputs[model] = stream.continuation
            return (UUID(), stream.stream)
        }
        defer { outputs.values.forEach { $0.finish() } }
        let execution = try oracle.agentOracleExecution(context: context, requireCurrent: {})
        let group = Task { try await execution.send(["model": .string(AIModel.gpt54Mini.rawValue), "message": .string("group"), "additional_oracles": .array([.string(AIModel.gpt54.rawValue)])], context: context) }
        try await AsyncTestWait.waitUntil("both lanes opened") { outputs.count == 2 }
        let primary = try XCTUnwrap(oracle.sessions.first { $0.oracleLaneIndex == 0 })
        let sibling = try XCTUnwrap(oracle.sessions.first { $0.oracleLaneIndex == 1 })
        let members = [primary, sibling]
        let modelNames: [String?] = [AIModel.gpt54Mini.displayName, AIModel.gpt54.displayName]
        XCTAssertEqual(members.map { oracle.oracleMemberPresentation(for: $0).capturedModelName }, modelNames)
        outputs[.gpt54Mini]?.yield(.init(text: "primary", reasoning: nil, tokens: .init()))
        outputs[.gpt54]?.yield(.init(text: "", reasoning: "still thinking", tokens: .init()))
        try await AsyncTestWait.waitUntil("both transcripts arrived") {
            oracle.messagesSnapshot(for: primary.id).last?.content == "primary" && oracle.messagesSnapshot(for: sibling.id).last?.reasoningContent == "still thinking"
        }
        let late = OracleViewModel(aiQueriesService: oracle.aiQueriesService, promptViewModel: oracle.promptViewModel, workspaceManager: oracle.workspaceManager, chatData: oracle.chatData)
        XCTAssertEqual(late.streamingSessions, [primary.id, sibling.id])
        XCTAssertEqual(members.map { late.oracleMemberPresentation(for: $0).capturedModelName }, modelNames)
        XCTAssertEqual(late.messagesSnapshot(for: primary.id).last?.content, "primary")
        XCTAssertEqual(late.messagesSnapshot(for: sibling.id).last?.reasoningContent, "still thinking")
        outputs[.gpt54Mini]?.yield(.init(text: "", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
        outputs[.gpt54Mini]?.finish()
        try await AsyncTestWait.waitUntil("primary settled while its sibling remains live") {
            late.streamingSessions == [sibling.id] && late.oracleMemberPresentation(for: primary).status == .settled
        }
        XCTAssertEqual(late.messagesSnapshot(for: sibling.id).last?.reasoningContent, "still thinking")
        let reopened = OracleViewModel(aiQueriesService: oracle.aiQueriesService, promptViewModel: oracle.promptViewModel, workspaceManager: oracle.workspaceManager, chatData: oracle.chatData)
        reopened.sessions = late.sessions
        XCTAssertEqual(members.map { reopened.oracleMemberPresentation(for: $0).capturedModelName }, modelNames)
        outputs[.gpt54]?.finish(throwing: CancellationError())
        _ = try await group.value
        XCTAssertEqual(members.map { reopened.oracleMemberPresentation(for: $0).status }, [.completed, .cancelled])
        XCTAssertEqual(members.map { reopened.oracleMemberPresentation(for: $0).capturedModelName }, modelNames)
        let file = try XCTUnwrap(sibling.fileURL)
        try Data("corrupt".utf8).write(to: file)
        let followArgs: [String: Value] = ["chat_id": .string(primary.shortID), "message": .string("follow")]
        do {
            _ = try await execution.send(followArgs, context: context)
            XCTFail("Unreadable projection was replaced")
        } catch is ChatDataError {}
        XCTAssertEqual(try Data(contentsOf: file), Data("corrupt".utf8))
        try FileManager.default.removeItem(at: file)
        outputs.removeAll()
        let follow = Task { try await execution.send(followArgs, context: context) }
        try await AsyncTestWait.waitUntil("both recovered lanes opened") { outputs.count == 2 }
        for output in outputs.values {
            output.yield(.init(text: "continued", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            output.finish()
        }
        _ = try await follow.value
        let restored = try await oracle.chatData.oracleSession(id: sibling.id, workspace: workspace)
        XCTAssertEqual(restored?.shortID, sibling.shortID)
        XCTAssertEqual(restored?.preferredAIModel, sibling.oracleModelRaw)
        XCTAssertEqual(restored?.selectedChatPresetID, primary.selectedChatPresetID)
        try FileManager.default.removeItem(at: file)
        oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
            XCTFail("Dispatched a populated missing sibling")
            throw CancellationError()
        }
        let refused = try oracle.agentOracleExecution(context: context, requireCurrent: {})
        do {
            _ = try await refused.send(followArgs, context: context)
            XCTFail("A populated missing sibling was restored")
        } catch let error as ChatToolError {
            XCTAssertTrue(error.message.contains("history is unavailable"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testRetentionDuringSingleContinuationDefersEvictionUntilIdle() async throws {
        let (oracle, context, workspace) = try await conversationFixture()
        let previous = UserDefaults.standard.object(forKey: "chatHistoryLimit")
        UserDefaults.standard.set(50, forKey: "chatHistoryLimit")
        defer { UserDefaults.standard.set(previous, forKey: "chatHistoryLimit") }
        let seed = ChatSession(workspaceID: workspace.id, composeTabID: context.tabID, preferredAIModel: AIModel.gpt54Mini.rawValue, oracleExecutionAuthority: .frozen)
        let file = try await oracle.chatData.saveChatSession(seed, for: workspace)
        for _ in 0 ..< 50 {
            _ = try await oracle.chatData.saveChatSession(.init(workspaceID: workspace.id), for: workspace)
        }
        let ageFile = { try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: file.path) }
        try ageFile()

        let registry = OracleBackgroundInvocationRegistry.shared
        let owner = OracleBackgroundInvocationRegistry.Owner(
            workspaceID: workspace.id, binding: .init(tabID: context.tabID, sessionID: UUID())
        )
        let publication = OracleBackgroundPublicationHandoff()
        defer { publication.abort() }
        let seedID = seed.id
        _ = try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }, publication: .init(publication) { try $0() }) { job in
            try job.reserveSingle(.init(chatID: seedID, turnID: OracleBackgroundContract.makeStandaloneTurnID()), mode: "chat")
            try await job.preparedSingle()
            XCTFail("The reserved turn was not published")
        }
        XCTAssertNil(OracleHistoryAdmission.shared.activeTurn(for: seed.id))
        let keptBeforePublication = try await oracle.chatData.listChatSessions(for: workspace)
        XCTAssertTrue(keptBeforePublication.contains { $0.lastPathComponent == file.lastPathComponent })
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        publication.abort()
        await registry.close(owner).value
        try registry.remove(owner)

        let stream = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
        oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in (UUID(), stream.stream) }
        let execution = try oracle.agentOracleExecution(context: context, requireCurrent: {})
        let turn = Task { try await execution.send(["message": .string("continue"), "chat_id": .string(seed.shortID)], context: context) }
        defer { stream.continuation.finish() }
        try await AsyncTestWait.waitUntil("old single is running") { oracle.streamingSessions.contains(seed.id) }
        let kept = try await oracle.chatData.listChatSessions(for: workspace)
        XCTAssertTrue(kept.contains { $0.lastPathComponent == file.lastPathComponent })
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        stream.continuation.yield(.init(text: "saved", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
        stream.continuation.finish()
        _ = try await turn.value
        try ageFile()
        let pruned = try await oracle.chatData.listChatSessions(for: workspace)
        XCTAssertFalse(pruned.contains { $0.lastPathComponent == file.lastPathComponent })
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testIndependentSingleCannotDispatchAcrossClearDuringPackaging() async throws {
        let (oracle, context, _) = try await conversationFixture()
        let packaged = expectation(description: "post-packaging validation entered")
        let gate = OracleFoundationGate()
        var entered = false
        var liveValidations = 0
        oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
            XCTFail("Provider dispatched after workspace history was cleared")
            throw CancellationError()
        }
        let physical = try oracle.agentOracleExecution(context: context, requireCurrent: {})
        var independent = physical.history
        independent.presenter = nil
        let execution = OracleConversationExecution(store: physical.store, groupRuntime: physical.groupRuntime, history: independent, resolver: physical.resolver, runtime: physical.runtime, files: physical.files) {
            if !entered, !oracle.streamingSessions.isEmpty {
                liveValidations += 1
                if liveValidations == 2 {
                    entered = true
                    packaged.fulfill()
                    await gate.wait()
                    XCTAssertTrue(Task.isCancelled, "Clear must cancel an independently owned single")
                }
            }
        }
        let turn = Task { try await execution.send(["model": .string(AIModel.gpt54Mini.rawValue), "message": .string("pending"), "additional_oracles": .array([])], context: context) }
        await fulfillment(of: [packaged], timeout: 5)
        await oracle.clearAllChats()
        gate.release()
        do {
            _ = try await turn.value
            XCTFail("Invalidated turn returned")
        } catch is CancellationError {}
    }

    func testStopAfterExactMemberCommitRetainsLaneAndSuppressesLiveReply() async throws {
        let (oracle, initialContext, workspace) = try await conversationFixture()
        var context = initialContext
        var settled: OracleGroupResult?
        context.toolSettlement = .init(prepared: { _, _ in }, settled: { result, _, _ in settled = result })
        var current = true
        var outputs: [AIModel: AsyncThrowingStream<ChatStreamOutput, Error>.Continuation] = [:]
        oracle.setOraclePostPackagingTransportOverrideForTesting { _, model in
            let stream = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
            outputs[model] = stream.continuation
            return (UUID(), stream.stream)
        }
        let execution = try oracle.agentOracleExecution(context: context, requireCurrent: { if !current { throw CancellationError() } })
        var request: Task<[String: Value], Error>?
        var committed: ChatSession?
        let subscription = OracleConversationHistory.changes.sink { workspaceID, change in
            guard workspaceID == workspace.id, case let .saved(member) = change,
                  member.oracleLaneIndex == 0, member.messages.last?.isUser == false else { return }
            committed = member
            current = false
            request?.cancel()
        }
        defer { subscription.cancel()
            outputs.values.forEach { $0.finish() }
        }
        request = Task { try await execution.send(["model": .string(AIModel.gpt54Mini.rawValue), "message": .string("group"), "additional_oracles": .array([.string(AIModel.gpt54.rawValue)])], context: context) }
        try await AsyncTestWait.waitUntil("both streams have started") { outputs.count == 2 }
        outputs[.gpt54Mini]?.yield(.init(text: "committed answer", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
        outputs[.gpt54Mini]?.finish()
        do { _ = try await request?.value
            XCTFail("A stopped run received a live reply")
        } catch is CancellationError {}
        let member = try XCTUnwrap(committed)
        let query = try XCTUnwrap(member.messages.last?.id)
        let persisted = try await execution.history.lookup(member.id.uuidString)
        XCTAssertEqual(persisted.messages.first(where: { $0.id == query })?.rawText, "committed answer")
        let groupID = try OracleGroupID(rawValue: XCTUnwrap(member.oracleGroupID))
        let document = try await execution.store.load(groupID: groupID, owner: .appTab(workspaceID: workspace.id, tabID: context.tabID))
        XCTAssertEqual(document?.turns.last?.results.map(\.status), [.completed, .cancelled])
        XCTAssertEqual(settled?.primary.response, "committed answer")
        XCTAssertEqual(document?.turns.last?.results.first?.assistantReplyID, query)
        let unrelated = ChatSession(workspaceID: workspace.id, composeTabID: context.tabID)
        _ = try await oracle.chatData.saveChatSession(unrelated, for: workspace)
        let ticket = try OracleHistoryAdmission.shared.capture(workspaceID: workspace.id)
        let adviser = try XCTUnwrap(document?.members.last?.memberID.rawValue)
        oracle.sessions.removeAll { $0.id == adviser }
        await oracle.deleteSession(member)
        let retainedAdviser = try await oracle.chatData.oracleSession(id: adviser, workspace: workspace)
        XCTAssertNil(retainedAdviser)
        XCTAssertFalse(OracleHistoryAdmission.shared.isCurrent(ticket, sessionID: adviser))
        XCTAssertFalse(OracleHistoryAdmission.shared.isCurrent(ticket, sessionID: member.id, groupID: groupID.rawValue))
        XCTAssertTrue(OracleHistoryAdmission.shared.isCurrent(ticket, sessionID: unrelated.id))
        let remaining = try await oracle.chatData.oracleSession(id: unrelated.id, workspace: workspace)
        XCTAssertEqual(remaining?.id, unrelated.id)
    }

    func testBoundOracleRejectsOwnScopeLoss() async throws {
        @MainActor
        final class Scope {
            var isCurrent = true
        }

        // 1. Watchdog cancel after lane 0 commits while authorized & lane 1 streams partial text:
        // lane 0 commit survives, lane 1 revoked partial is discarded, claim is released, live reply throws worktreeScopeUnavailable.
        do {
            let (oracle, initialContext, workspace) = try await conversationFixture()
            var context = initialContext
            let scope = Scope()
            context.worktreeScopeIsCurrent = { scope.isCurrent }
            var outputs: [AIModel: AsyncThrowingStream<ChatStreamOutput, Error>.Continuation] = [:]
            oracle.setOraclePostPackagingTransportOverrideForTesting { _, model in
                let stream = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
                outputs[model] = stream.continuation
                return (UUID(), stream.stream)
            }
            defer {
                oracle.setOraclePostPackagingTransportOverrideForTesting(nil)
                outputs.values.forEach { $0.finish() }
            }
            let execution = try oracle.agentOracleExecution(context: context) {
                guard scope.isCurrent else { throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable }
            }
            var committedPrimary: ChatSession?
            let subscription = OracleConversationHistory.changes.sink { workspaceID, change in
                guard workspaceID == workspace.id, case let .saved(member) = change,
                      member.oracleLaneIndex == 0, member.messages.last?.isUser == false else { return }
                committedPrimary = member
                scope.isCurrent = false
            }
            defer { subscription.cancel() }

            let task = Task {
                try await execution.send([
                    "model": .string(AIModel.gpt54Mini.rawValue),
                    "message": .string("scope-loss-watchdog"),
                    "additional_oracles": .array([.string(AIModel.gpt54.rawValue)])
                ], context: context)
            }
            try await AsyncTestWait.waitUntil("both group lanes started", timeout: 5) { outputs.count == 2 }
            outputs[.gpt54]?.yield(.init(text: "REVOKED_PARTIAL_SHOULD_BE_DISCARDED", reasoning: nil, tokens: .init()))
            outputs[.gpt54Mini]?.yield(.init(text: "COMMITTED_AUTHORIZED_LANE_0", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            outputs[.gpt54Mini]?.finish()

            do {
                _ = try await task.value
                XCTFail("Revoked group must fail closed with worktreeScopeUnavailable")
            } catch let failure as MCPFileToolAuthorityFailure {
                XCTAssertEqual(failure, .worktreeScopeUnavailable)
            }

            let member0 = try XCTUnwrap(committedPrimary)
            let groupID = try OracleGroupID(rawValue: XCTUnwrap(member0.oracleGroupID))
            let owner = try OracleConversationOwner.appTab(workspaceID: workspace.id, tabID: context.tabID)
            let loadedDocument = try await execution.store.load(groupID: groupID, owner: owner)
            let document = try XCTUnwrap(loadedDocument)
            let terminalTurn = try XCTUnwrap(document.turns.last)
            XCTAssertEqual(terminalTurn.state, .terminal)
            XCTAssertEqual(terminalTurn.results.first?.status, .completed)
            XCTAssertEqual(terminalTurn.results.first?.response, "COMMITTED_AUTHORIZED_LANE_0")
            XCTAssertEqual(terminalTurn.results.last?.status, .failed)
            XCTAssertNil(terminalTurn.results.last?.error?.partialResponse, "Revoked partial must be discarded on watchdog cancel")
            // Deleting the group proves runtime claim cleanup completed.
            try await execution.store.delete(groupID: groupID, owner: owner, expectedRevision: document.revision)
        }

        // 2. Late provider failure with partial text after scope revocation discards revoked partial;
        // ordinary Stop (scope still current) preserves partial text.
        for (revokeScope, expectPartial) in [(true, false), (false, true)] {
            let (oracle, initialContext, workspace) = try await conversationFixture()
            var context = initialContext
            let scope = Scope()
            context.worktreeScopeIsCurrent = { scope.isCurrent }
            var outputs: [AIModel: AsyncThrowingStream<ChatStreamOutput, Error>.Continuation] = [:]
            oracle.setOraclePostPackagingTransportOverrideForTesting { _, model in
                let stream = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
                outputs[model] = stream.continuation
                return (UUID(), stream.stream)
            }
            defer {
                oracle.setOraclePostPackagingTransportOverrideForTesting(nil)
                outputs.values.forEach { $0.finish() }
            }
            let execution = try oracle.agentOracleExecution(context: context) {
                try Task.checkCancellation()
                guard scope.isCurrent else { throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable }
            }
            var capturedGroupID: UUID?
            var observedPartials = Set<String>()
            let expectedPartials = Set(["PARTIAL_WITNESS_TEXT", "PARTIAL_ADVISER_TEXT"])
            let subscription = OracleConversationHistory.changes.sink { workspaceID, change in
                guard workspaceID == workspace.id else { return }
                switch change {
                case let .group(doc, _):
                    capturedGroupID = doc.group.id.rawValue
                case let .turnProgress(_, _, text, _):
                    observedPartials.insert(text)
                default:
                    break
                }
            }
            defer { subscription.cancel() }

            let task = Task {
                try await execution.send([
                    "model": .string(AIModel.gpt54Mini.rawValue),
                    "message": .string("partial-check-\(revokeScope)"),
                    "additional_oracles": .array([.string(AIModel.gpt54.rawValue)])
                ], context: context)
            }
            try await AsyncTestWait.waitUntil("both lanes started for partial check", timeout: 5) { outputs.count == 2 }
            outputs[.gpt54Mini]?.yield(.init(text: "PARTIAL_WITNESS_TEXT", reasoning: nil, tokens: .init()))
            outputs[.gpt54]?.yield(.init(text: "PARTIAL_ADVISER_TEXT", reasoning: nil, tokens: .init()))
            try await AsyncTestWait.waitUntil("both lanes delivered partials", timeout: 5) {
                expectedPartials.isSubset(of: observedPartials)
            }

            if revokeScope {
                scope.isCurrent = false
                outputs[.gpt54Mini]?.finish(throwing: ChatToolError.internalError("late provider failure"))
                outputs[.gpt54]?.finish(throwing: ChatToolError.internalError("late provider failure"))
                do {
                    _ = try await task.value
                    XCTFail("Late provider failure after scope revocation must fail closed")
                } catch let failure as MCPFileToolAuthorityFailure {
                    XCTAssertEqual(failure, .worktreeScopeUnavailable)
                }
            } else {
                task.cancel()
                do {
                    _ = try await task.value
                    XCTFail("Cancelled ordinary Stop must not return a live reply")
                } catch is CancellationError {}
            }

            let rawGroupID = try XCTUnwrap(capturedGroupID)
            let owner = try OracleConversationOwner.appTab(workspaceID: workspace.id, tabID: context.tabID)
            let loadedDocument = try await execution.store.load(groupID: .init(rawValue: rawGroupID), owner: owner)
            let document = try XCTUnwrap(loadedDocument)
            let results = try XCTUnwrap(document.turns.last?.results)
            if expectPartial {
                XCTAssertEqual(results.map(\.status), [.cancelled, .cancelled])
                XCTAssertEqual(results.first?.error?.partialResponse, "PARTIAL_WITNESS_TEXT")
            } else {
                XCTAssertEqual(results.map(\.status), [.failed, .failed])
                XCTAssertTrue(results.allSatisfy { $0.error?.partialResponse == nil }, "Revoked partials must be discarded on late provider failure")
            }
            try await execution.store.delete(groupID: .init(rawValue: rawGroupID), owner: owner, expectedRevision: document.revision)
        }
    }

    func testWorkspaceDeletionClosesBackgroundOwnersAcrossWindowsWithoutActiveChat() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("OracleDeletion-\(UUID().uuidString)")
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "oracle-deletion-\(UUID().uuidString)",
            storageDirectory: root.appendingPathComponent("runtime"), workspaceStorageDirectory: root.appendingPathComponent("workspaces"),
            eventDirectory: root.appendingPathComponent("events"), temporaryDirectory: root.appendingPathComponent("tmp"), externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: root)
        }
        let windows = [-9330, -9331].map { id in
            WindowStateCompositionFactory.make(
                windowID: id, sharedMCPService: MCPService(),
                domainRuntime: runtime, loadStoredAPISettingsDataOnInit: false, automaticProviderModelDiscoveryEnabled: false
            )
        }
        for window in windows {
            await window.workspaceManager.awaitInitialized()
        }
        defer { windows.forEach { $0.workspaceManager.prepareForWindowClose() } }
        let creation = try windows[0].workspaceManager.createPersistentWorkspace(name: "Oracle deletion", repoPaths: [])
        let workspace = try await creation.publishedWorkspace()
        for window in windows {
            let result = await window.workspaceManager.switchWorkspace(to: workspace, saveState: false)
            XCTAssertTrue(result.didSwitch)
            let adopted = await window.agentModeViewModel.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
            _ = try XCTUnwrap(adopted ? window.agentModeViewModel.runtimeHost.workspaceActivation : nil)
        }
        let registry = OracleBackgroundInvocationRegistry.shared
        let owners = windows.map { _ in
            OracleBackgroundInvocationRegistry.Owner(
                workspaceID: workspace.id, binding: .init(tabID: UUID(), sessionID: UUID(), workspaceID: workspace.id)
            )
        }
        let cleanupStarted = expectation(description: "both workers begin cleanup before workspace deletion")
        cleanupStarted.expectedFulfillmentCount = 2
        let cleanupGate = OracleFoundationGate()
        var streams: [AsyncThrowingStream<Int, Error>.Continuation] = []
        defer { streams.forEach { $0.finish() }
            cleanupGate.release()
        }
        for (window, owner) in zip(windows, owners) {
            let session = AgentTabSession(tabID: owner.binding.tabID)
            session.installPersistentSessionBinding(owner.binding)
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            session.oracleBackgroundOwner = owner
            window.agentModeViewModel.test_installLiveSession(session)
            _ = try window.agentModeViewModel.runtimeHost.scope.admit(session: session)
            await AgentModeWorkspaceSwitchSessionProvider(agentModeViewModel: window.agentModeViewModel)
                .cancelSwitchSessions(for: WorkspaceDeletionCancellationToken(workspaceID: UUID()))
            XCTAssertFalse(registry.admissionIsClosed(for: owner), "A deletion token for another workspace must not close this window's owner")
            let controlled = AsyncThrowingStream<Int, Error>.makeStream()
            streams.append(controlled.continuation)
            _ = try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { job in
                try await job.prepared(self.registryPrepared(job))
                do { for try await _ in controlled.stream {} } catch {}
                cleanupStarted.fulfill()
                await cleanupGate.wait()
            }
            addTeardownBlock { @MainActor in
                await registry.close(owner).value
                try registry.remove(owner)
            }
        }
        XCTAssertTrue(windows[0].workspaceManager.tabsWithActiveChat.isEmpty)
        XCTAssertFalse(windows[0].workspaceManager.isChatBusy)
        windows[1].workspaceManager.isChatBusy = true
        let deletion = Task { @MainActor in
            await windows[0].workspaceManager.deleteWorkspacesAsync(workspaceIDs: [workspace.id], closeOpenWorkspaces: true)
        }
        await fulfillment(of: [cleanupStarted], timeout: 3)
        for owner in owners {
            XCTAssertTrue(registry.admissionIsClosed(for: owner))
            XCTAssertFalse(registry.isDrained(owner), "Deletion must wait for accepted worker cleanup")
        }
        let beforeDrain = await runtime.workspaceStore.snapshot()
        XCTAssertTrue(beforeDrain.workspaces.contains { $0.document.workspaceID == workspace.id }, "Deletion must retain the workspace until cleanup drains")
        cleanupGate.release()
        let result = await deletion.value
        XCTAssertEqual(result.deletedWorkspaceIDs, [workspace.id], "\(result)")
        for owner in owners {
            XCTAssertTrue(registry.isDrained(owner))
        }
        for window in windows {
            XCTAssertNotEqual(window.workspaceManager.activeWorkspaceID, workspace.id)
        }
        let snapshot = await runtime.workspaceStore.snapshot()
        XCTAssertFalse(snapshot.workspaces.contains { $0.document.workspaceID == workspace.id })
    }

    func testBackgroundRegistrySharesProcessIdentityAcrossProductionAccessPaths() async {
        let composition = WindowStateCompositionFactory.make(
            windowID: -9326,
            sharedMCPService: MCPService(),
            loadStoredAPISettingsDataOnInit: false,
            automaticProviderModelDiscoveryEnabled: false
        )
        await composition.workspaceManager.awaitInitialized()
        defer { composition.workspaceManager.prepareForWindowClose() }
        let service = MCPPhysicalOracleToolService(
            askOracleToolName: "ask_oracle", oracleSendToolName: "oracle_send", oracleChatLogToolName: "oracle_chat_log",
            promptVM: composition.promptManager, oracleVM: composition.oracleViewModel, liveRunPurpose: { _ in .agentModeRun },
            resolveTabContextSnapshot: { _ in throw CancellationError() }, requireCurrentTabContext: { _ in throw CancellationError() },
            stabilizedVirtualContext: { $0 }, resolveDelegatedReviewPackaging: { _, _, _, _ in nil },
            rebindChatSessionIfNeeded: { _, _ in throw CancellationError() },
            resolveTabIDForAgentMode: { _, _ in throw CancellationError() }, requireTargetWindow: { throw CancellationError() }, rawExplicitTabID: { _ in nil },
            sendStageProgress: { _, _, _, _ in }, withHeartbeat: { _, _, _, _, operation in try await operation() },
            sendChat: { _, _, _ in throw CancellationError() }, exportOracleResponse: { _ in throw CancellationError() }
        )
        let registry = OracleBackgroundInvocationRegistry.shared
        XCTAssertTrue(service.backgroundRegistry === registry)
    }

    func testStreamedPrimaryProgressSuppliesCancellationPartialAfterAuxiliarySettles() async throws {
        let composition = WindowStateCompositionFactory.make(
            windowID: -9325,
            sharedMCPService: MCPService(),
            loadStoredAPISettingsDataOnInit: false,
            automaticProviderModelDiscoveryEnabled: false
        )
        await composition.workspaceManager.awaitInitialized()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OracleGroupCancellationAdapterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            composition.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting(nil)
            composition.workspaceManager.prepareForWindowClose()
            composition.oracleViewModel.sessions = []
            try? FileManager.default.removeItem(at: root)
        }

        var workspace = WorkspaceModel(name: "Cancellation Group Test", repoPaths: [], customStoragePath: root)
        let tab = ComposeTabState(id: UUID())
        workspace.composeTabs = [tab]
        workspace.activeComposeTabID = tab.id
        composition.workspaceManager.workspaces.append(workspace)
        composition.workspaceManager.activeWorkspace = workspace
        composition.promptManager.loadComposeTabsFromWorkspace(workspace)
        composition.apiSettingsViewModel.openAIApiKey = "test-key"
        composition.apiSettingsViewModel.isOpenAIKeyValid = true

        let preset = try ModelPreset(
            name: "Cancellation-Group",
            modelStrings: [AIModel.gpt54Mini.rawValue, AIModel.gpt54.rawValue]
        )
        let profile = AgentModelsSettingsProfile(planningModelRaw: AIModel.gpt54.rawValue)
        let snapshot = OracleSelectionSnapshot(
            origin: .mcp,
            agentModelsProfile: profile,
            modelPresets: [preset],
            modelPresetsExposed: true,
            modelPresetsTemporarilyDisabled: false,
            chatPresets: ChatPreset.BuiltIn.all(),
            defaultChatPresets: [
                .chat: ChatPreset.BuiltIn.chat,
                .plan: ChatPreset.BuiltIn.plan,
                .review: ChatPreset.BuiltIn.review
            ]
        )
        let primaryProgressObserved = expectation(description: "primary stream progress observed")
        let auxiliarySettled = expectation(description: "auxiliary lane settled")
        composition.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting { _, model in
            let stream = AsyncThrowingStream<ChatStreamOutput, Error> { continuation in
                Task { @MainActor in
                    if model == .gpt54Mini {
                        continuation.yield(ChatStreamOutput(
                            text: "primary partial",
                            reasoning: nil,
                            tokens: ChatTokenInfo()
                        ))
                        await self.fulfillment(of: [auxiliarySettled], timeout: 2)
                        continuation.finish(throwing: CancellationError())
                    } else {
                        await self.fulfillment(of: [primaryProgressObserved], timeout: 2)
                        continuation.yield(ChatStreamOutput(
                            text: "auxiliary answer",
                            reasoning: nil,
                            tokens: ChatTokenInfo(),
                            terminalOutcome: .completed
                        ))
                        continuation.finish()
                    }
                }
            }
            return (UUID(), stream)
        }

        let context = makeTabContext(workspaceID: workspace.id, tabID: tab.id)
        let owner = try OracleViewModel.oracleGroupOwner(workspaceID: workspace.id, tabID: tab.id)
        let store = AppDomainRuntimeComposition.shared.oracleConversationStore
        var groupIDForCleanup: OracleGroupID?
        defer {
            if let groupIDForCleanup {
                addTeardownBlock {
                    if let retained = try await store.load(groupID: groupIDForCleanup, owner: owner) {
                        try await store.delete(
                            groupID: retained.group.id,
                            owner: owner,
                            expectedRevision: retained.revision
                        )
                    }
                }
            }
        }

        let completion = try await composition.oracleViewModel.tool_chatSendWithConfiguredRosterCompletion(
            args: [
                "message": .string("Cancel after streaming"),
                "mode": .string("review"),
                "model": .string(preset.name),
                "new_chat": .bool(true)
            ],
            promptVM: composition.promptManager,
            tabContext: context,
            callbacks: AppOracleGroupExecutionCallbacks(
                prepared: { groupID, _, _ in
                    groupIDForCleanup = groupID
                },
                progress: { event in
                    if event.kind == .laneSettled, event.laneID?.index == 1 {
                        auxiliarySettled.fulfill()
                    }
                },
                laneProgress: { laneID, text, _ in
                    if laneID.index == 0, text == "primary partial" {
                        primaryProgressObserved.fulfill()
                    }
                }
            ),
            capturedProfile: profile,
            selectionSnapshotOverride: snapshot
        )
        groupIDForCleanup = completion.result.groupID

        XCTAssertEqual(completion.result.status, .failed)
        XCTAssertEqual(completion.result.oracleResults.map(\.laneIndex), [0, 1])
        XCTAssertEqual(completion.result.oracleResults.map(\.status), [.cancelled, .completed])
        XCTAssertNil(completion.result.primary.response)
        XCTAssertEqual(completion.result.primary.error?.code, "cancelled")
        XCTAssertEqual(completion.result.primary.error?.partialResponse, "primary partial")
        XCTAssertEqual(completion.result.oracleResults[1].response, "auxiliary answer")
        let beforeClear = try await store.load(groupID: completion.result.groupID, owner: owner)
        XCTAssertNil(beforeClear?.turns.last?.backgroundExecution, "This is a foreground group, not a background-only deletion case")
        let sibling = try XCTUnwrap(composition.oracleViewModel.resolveSession(id: completion.result.oracleResults[1].chatID))
        await composition.oracleViewModel.switchToSession(sibling.id)
        XCTAssertFalse(composition.oracleViewModel.messages.isEmpty)
        await composition.oracleViewModel.clearChat()
        let afterClear = try await store.load(groupID: completion.result.groupID, owner: owner)
        XCTAssertNil(afterClear, "Baseline Clear already deletes the entire canonical group through deleteSession")
        XCTAssertFalse(composition.oracleViewModel.sessions.contains { $0.oracleGroupID == completion.result.groupID.rawValue })
    }

    func testAppServiceCollectColdRecoveryAndStop() async throws {
        let fixture = try await AgentRunMCPControlledSessionContext.make(workspaceNamePrefix: "Background Oracle", workspaceSwitchReason: "oracle fixture", clientName: "oracle-fixture", unusedStartRunMessage: "No parent provider")
        addTeardownBlock { await fixture.cleanup() }
        let window = fixture.window, session = fixture.session, registry = OracleBackgroundInvocationRegistry.shared
        let workspaceID = try XCTUnwrap(window.workspaceManager.activeWorkspaceID)
        let settings = GlobalSettingsStore.shared, priorAdditional = settings.additionalOracleModelRaws()
        try settings.setAdditionalOracleModelRaws([AIModel.gpt54.rawValue], commit: false)
        defer { try? settings.setAdditionalOracleModelRaws(priorAdditional, commit: false)
            window.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting(nil)
        }
        window.apiSettingsViewModel.openAIApiKey = "test-key"
        window.apiSettingsViewModel.isOpenAIKeyValid = true
        let connectionID = UUID(), ordinaryConnectionID = UUID()
        func snapshot() -> MCPTabContextSnapshot {
            .init(tabID: session.tabID, windowID: window.windowID, workspaceID: workspaceID, promptText: "", selection: StoredSelection(), selectedMetaPromptIDs: [], tabName: "Oracle fixture", runID: session.runID, activeAgentSessionID: fixture.sessionID, frozenLookupContext: .visibleWorkspace, explicitlyBound: true)
        }
        var heartbeats = 0, scopeAvailable = true
        let blockingReply: [String: Value] = ["chat_id": .string("fixed"), "response": .string("  unchanged\n"), "errors": .null]
        var forwarded: [[String: Value]] = []
        let service = MCPPhysicalOracleToolService(
            askOracleToolName: "ask_oracle", oracleSendToolName: "oracle_send", oracleChatLogToolName: "oracle_chat_log",
            promptVM: window.promptManager, oracleVM: window.oracleViewModel, liveRunPurpose: { id in id == connectionID ? .agentModeRun : .unknown },
            resolveTabContextSnapshot: { _ in .init(snapshot: snapshot()) }, requireCurrentTabContext: { _ in
                guard scopeAvailable else { throw MCPError.invalidParams("Fixture missing owner") }
                return snapshot()
            },
            stabilizedVirtualContext: { $0 }, resolveDelegatedReviewPackaging: { _, _, _, _ in nil }, rebindChatSessionIfNeeded: { _, _ in XCTFail("Control must not rebind") },
            resolveTabIDForAgentMode: { _, _ in session.tabID }, requireTargetWindow: { window }, rawExplicitTabID: { _ in nil },
            sendStageProgress: { _, _, _, _ in }, withHeartbeat: { _, _, _, _, operation in heartbeats += 1
                return try await operation()
            },
            sendChat: { args, _, context in
                if args["message"] == .string("conflict") { throw OracleGroupClaimError.conflict }
                if args["message"] == .string("parity") { forwarded.append(args)
                    return blockingReply
                }
                let bound = try XCTUnwrap(context)
                return try await window.oracleViewModel.agentOracleExecution(context: bound, requireCurrent: { try Task.checkCancellation() }).send(args, context: bound)
            },
            exportOracleResponse: { _ in throw CancellationError() }
        )
        func invocation(agentConnection: Bool = true) -> ToolInvocationContext {
            .trustedLocal(toolName: "ask_oracle", metadata: .init(connectionID: agentConnection ? connectionID : ordinaryConnectionID, clientName: "oracle-fixture", windowID: window.windowID, invocationID: UUID()))
        }
        func collect(_ args: [String: Value] = [:]) async throws -> Value {
            try await service.executeOracleChatLog(args: args.merging(["op": .string("collect")]) { _, new in new }, invocationContext: invocation())
        }
        let store = AppDomainRuntimeComposition.shared.oracleConversationStore
        let canonicalOwner = try OracleViewModel.oracleGroupOwner(workspaceID: workspaceID, tabID: session.tabID)
        for schedule in ["targeted", "activeStop", "idleStop", "managedStop", "refusedRouteStop"] {
            session.installRunID(UUID())
            _ = session.beginRunAttempt(source: "oracle-fixture")
            session.runState = .running
            let creatingRun = try XCTUnwrap(session.runID)
            var streams: [AIModel: AsyncThrowingStream<ChatStreamOutput, Error>.Continuation] = [:]
            let dispatched = expectation(description: "both exact lanes dispatched")
            dispatched.expectedFulfillmentCount = 2
            let secondaryCancelled = expectation(description: "secondary provider stream cancelled: \(schedule)")
            window.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting { _, model in
                let stream = AsyncThrowingStream<ChatStreamOutput, Error> { continuation in
                    streams[model] = continuation
                    if model == .gpt54 {
                        continuation.onTermination = { termination in
                            if case .cancelled = termination { secondaryCancelled.fulfill() }
                        }
                    }
                }
                dispatched.fulfill()
                return (UUID(), stream)
            }
            defer { streams.values.forEach { $0.finish() } }
            let args: [String: Value] = ["message": .string("fixture"), "mode": .string("chat"), "new_chat": .bool(true), "model": .string(AIModel.gpt54Mini.rawValue), "background": .bool(true)]
            if schedule == "targeted" {
                let before = window.oracleViewModel.sessions.map(\.id)
                scopeAvailable = false
                let stale = try await service.executeAskOracle(args: args, invocationContext: invocation())
                XCTAssertEqual(stale.objectValue?["code"]?.stringValue, "oracle_background_unsupported")
                XCTAssertEqual(stale.objectValue?["reason"]?.stringValue, "session")
                scopeAvailable = true
                XCTAssertEqual(window.oracleViewModel.sessions.map(\.id), before)
                let refusal = try await service.executeAskOracle(args: args.merging(["export_response": .bool(true)]) { _, new in new }, invocationContext: invocation())
                XCTAssertEqual(refusal.objectValue?["code"]?.stringValue, "oracle_background_unsupported")
                XCTAssertEqual(refusal.objectValue?["reason"]?.stringValue, "export")
                XCTAssertEqual(window.oracleViewModel.sessions.map(\.id), before)
                do { _ = try await service.executeAskOracle(args: args.merging(["background": .string("true")]) { _, new in new }, invocationContext: invocation())
                    XCTFail("Wrong type must refuse")
                } catch let MCPError.invalidParams(message) { XCTAssertEqual(message, "Invalid background; expected boolean.") }
            }
            let initialHeartbeats = heartbeats
            let receipt = try await service.executeAskOracle(args: args, invocationContext: invocation())
            XCTAssertEqual(receipt.objectValue?["status"]?.stringValue, "running")
            XCTAssertNil(receipt.objectValue?["response"])
            XCTAssertEqual(receipt.objectValue?["lanes"]?.arrayValue?.count, 2)
            XCTAssertEqual(heartbeats, initialHeartbeats)
            await fulfillment(of: [dispatched], timeout: 3)
            let owner = try XCTUnwrap(session.oracleBackgroundOwner)
            let live = try XCTUnwrap(registry.snapshot(for: owner).invocations.first { $0.phase.isLive })
            let primary = try XCTUnwrap(live.queries[0])
            streams[.gpt54Mini]?.yield(.init(text: "exact current answer", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
            streams[.gpt54Mini]?.finish()
            let handle: [String: Value] = try ["oracle_group_id": XCTUnwrap(receipt.objectValue?["oracle_group_id"]), "oracle_turn_id": XCTUnwrap(receipt.objectValue?["oracle_turn_id"])]
            try await AsyncTestWait.waitUntil("the exact primary answer is collectable") {
                let latest = try? await collect(handle)
                return latest?.objectValue?["lanes"]?.arrayValue?.first?.objectValue?["response"]?.stringValue == "exact current answer"
            }
            let inspected = try await collect(handle)
            let lanes = try XCTUnwrap(inspected.objectValue?["lanes"]?.arrayValue)
            XCTAssertEqual(lanes[0].objectValue?["response"]?.stringValue, "exact current answer")
            XCTAssertEqual(lanes[0].objectValue?["answer_ready"], .bool(true))
            XCTAssertNil(lanes[1].objectValue?["response"])
            let missing = await window.oracleViewModel.backgroundOracleCompletedResponse(.init(sessionID: primary.sessionID, queryID: UUID()))
            XCTAssertNil(missing, "Never substitute the prior assistant answer")
            _ = session.endCurrentRunAttempt(source: "ordinary terminal")
            session.runState = .completed
            XCTAssertTrue(registry.hasLiveOwner(owner), "Natural turn end cannot cancel session work")
            if schedule == "refusedRouteStop" {
                let generation = session.bindingTransitionGeneration
                let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                let refused = await window.agentModeViewModel.activateRoutedAgentSession(tabID: session.tabID, sessionID: UUID(), workspace: workspace)
                XCTAssertEqual(refused, .sessionNotFound)
                XCTAssertGreaterThan(session.bindingTransitionGeneration, generation)
                XCTAssertEqual(session.persistentSessionBindingIdentity, owner.binding)
                XCTAssertEqual(session.oracleBackgroundOwner, owner)
                XCTAssertTrue(registry.hasLiveOwner(owner), "A refused route is not a session rebind or Stop")
                XCTAssertFalse(registry.admissionIsClosed(for: owner))
            }
            session.installRunID(UUID())
            _ = session.beginRunAttempt(source: "later user turn")
            session.runState = .running
            if schedule == "refusedRouteStop" {
                do {
                    _ = try await service.executeAskOracle(args: ["message": .int(7), "background": .bool(true)], invocationContext: invocation())
                    XCTFail("Malformed send must refuse without replacing the live owner")
                } catch MCPError.invalidParams {}
                XCTAssertEqual(session.oracleBackgroundOwner, owner)
                do {
                    _ = try await service.executeAskOracle(args: ["message": .string("background continuation"), "chat_id": XCTUnwrap(receipt.objectValue?["chat_id"]), "background": .bool(true)], invocationContext: invocation())
                    XCTFail("Prior-run background continuation must refuse")
                } catch let error as ChatToolError { XCTAssertTrue(error.localizedDescription.contains("current run")) }
                XCTAssertEqual(session.oracleBackgroundOwner, owner)
            }
            let recovered = try await collect()
            XCTAssertEqual(recovered.objectValue?["open_count"], .int(1))
            XCTAssertEqual(recovered.objectValue?["scope"], .string("current_process"))
            XCTAssertEqual(recovered.objectValue?["turns"]?.arrayValue?.first?.objectValue?["agent_run_id"]?.stringValue, creatingRun.uuidString)
            let caller = try await service.backgroundCaller(args: [:], invocation: invocation(), tool: "ask_oracle")
            let claimedBusy = try await service.backgroundBusyAfterClaim(args: ["chat_id": XCTUnwrap(receipt.objectValue?["chat_id"])], caller: caller)
            XCTAssertNil(claimedBusy, "A different run cannot claim a live turn through continuation")
            do {
                _ = try await service.executeAskOracle(args: ["message": .string("continue"), "chat_id": XCTUnwrap(receipt.objectValue?["chat_id"])], invocationContext: invocation())
                XCTFail("Prior-run foreground continuation must refuse")
            } catch let error as ChatToolError { XCTAssertTrue(error.localizedDescription.contains("current run")) }
            do { _ = try await service.executeOracleChatLog(args: ["chat_id": XCTUnwrap(receipt.objectValue?["chat_id"])], invocationContext: invocation())
                XCTFail("Legacy read must retain exact-run ownership")
            } catch {}
            if schedule == "targeted" {
                var routeIsCurrent = true
                let retired = try OracleBackgroundCaller(owner: owner, runID: XCTUnwrap(session.runID), validate: { routeIsCurrent }, bindingIsCurrent: { true }, admitsStart: { routeIsCurrent }, installStopOwner: { false }, settled: {})
                let retiringControl = OracleBackgroundControl(store: store, projectionMatches: { _, _, _ in
                    routeIsCurrent = false
                    return true
                }, querySnapshot: { _, _ in .init(outcome: nil, finalized: false, text: nil) })
                let refused = try await retiringControl.executeBackgroundOracleControl(args: handle.merging(["op": .string("cancel")]) { _, new in new }, caller: retired, cancel: true)
                XCTAssertEqual(refused.objectValue?["status"], .string("not_found"))
                XCTAssertEqual(registry.snapshot(for: owner).invocations.first { $0.reference == live.reference }?.phase, .running)
                let cancelled = try await service.executeAskOracle(args: handle.merging(["op": .string("cancel")]) { _, new in new }, invocationContext: invocation())
                XCTAssertEqual(cancelled.objectValue?["status"]?.stringValue, "cancelling")
                try await registry.join(owner: owner, reference: live.reference)
            } else {
                if schedule == "idleStop" || schedule == "managedStop" { _ = session.endCurrentRunAttempt(source: "idle")
                    session.runState = .completed
                }
                let attempt = session.activeRunAttemptID
                if schedule == "managedStop" {
                    window.agentModeViewModel.linkExecutionRuntime.withdrawQueuedWorkForManagedStop(session: session)
                    let host = window.agentModeViewModel
                    let joined = await host.runtimeSessionStore.interactions(routeID: host.windowID, approvalStore: host.applyEditsApprovalStore).awaitOracleBackgroundDrain(for: session)
                    XCTAssertTrue(joined, "Claim-time Stop survives subsequent run admission refusal")
                } else { await window.agentModeViewModel.cancelAgentRun(tabID: session.tabID) }
                if schedule == "idleStop" || schedule == "managedStop" { XCTAssertEqual(session.activeRunAttemptID, attempt, "Idle Oracle Stop must not manufacture a run") }
                XCTAssertTrue(registry.isDrained(owner))
                session.installRunID(UUID())
                _ = session.beginRunAttempt(source: "post Stop inspection")
                session.runState = .running
            }
            await fulfillment(of: [secondaryCancelled], timeout: 3)
            let terminal = try await collect(handle)
            XCTAssertEqual(terminal.objectValue?["oracle_results"]?.arrayValue?.first?.objectValue?["response"]?.stringValue, "exact current answer")
            XCTAssertEqual(terminal.objectValue?["oracle_results"]?.arrayValue?[1].objectValue?["status"]?.stringValue, "cancelled")
            let repeated = try await service.executeAskOracle(args: handle.merging(["op": .string("cancel")]) { _, new in new }, invocationContext: invocation())
            XCTAssertEqual(repeated.objectValue?["status"]?.stringValue, "not_running")
            await registry.close(owner).value
            try registry.remove(owner)
            let empty = try await collect()
            XCTAssertEqual(empty.objectValue?["status"]?.stringValue, "empty")
            XCTAssertEqual(empty.objectValue?["scope"]?.stringValue, "current_process")
            let cold = try await collect(handle)
            XCTAssertEqual(cold.objectValue?["oracle_results"], terminal.objectValue?["oracle_results"])
            do {
                _ = try await service.executeAskOracle(args: ["message": .string("continue"), "chat_id": XCTUnwrap(receipt.objectValue?["chat_id"])], invocationContext: invocation())
                XCTFail("A cold prior-run continuation must refuse")
            } catch let error as ChatToolError { XCTAssertTrue(error.localizedDescription.contains("current run")) }
            do {
                _ = try await service.executeAskOracle(args: ["message": .string("prior run"), "chat_id": XCTUnwrap(receipt.objectValue?["chat_id"]), "background": .bool(true)], invocationContext: invocation())
                XCTFail("Background continuation must validate durable owner before starting any lane")
            } catch let error as ChatToolError {
                XCTAssertTrue(error.localizedDescription.contains("current run"))
            }
            let loaded = try await store.load(groupID: XCTUnwrap(live.reference.groupID), owner: canonicalOwner)
            let saved = try XCTUnwrap(loaded)
            XCTAssertEqual(saved.turns.last?.state, .terminal, "The drain includes canonical publication")
            // Deletion acquires the same group claim: success also proves runtime claim release.
            try await store.delete(groupID: saved.group.id, owner: canonicalOwner, expectedRevision: saved.revision)
        }
        for provenance in [nil, OracleBackgroundExecution(agentSessionID: UUID(), agentRunID: UUID(), invocationID: UUID()), OracleBackgroundExecution(agentSessionID: fixture.sessionID, agentRunID: UUID(), invocationID: UUID())] {
            let models = try ["cold-primary", "cold-secondary"].map { try OracleModelReference(providerID: "fixture", modelID: $0) }
            let members = try models.enumerated().map { try OracleGroupMember(laneID: .init(index: $0.offset), publicChatID: "cold-\(UUID().uuidString)", model: $0.element) }
            let cold = try OracleGroupDocument(group: .init(size: 2), owner: canonicalOwner, name: "cold prepared", revision: 1, createdAt: Date(timeIntervalSince1970: 1000), updatedAt: Date(timeIntervalSince1970: 1000), roster: .init(primary: models[0], additional: [models[1]]), members: members, turns: [.init(input: OracleInput(mode: .chat, userMessage: "cold"), state: .prepared, startedAt: Date(timeIntervalSince1970: 1000), backgroundExecution: provenance)])
            try await store.create(cold)
            let reply = try await collect(["oracle_group_id": .string(cold.group.id.rawValue.uuidString)])
            XCTAssertEqual(reply.objectValue?["status"]?.stringValue, provenance?.agentSessionID == fixture.sessionID ? "interrupted" : "not_found")
            if provenance?.agentSessionID == fixture.sessionID {
                XCTAssertEqual(reply.objectValue?["chat_id"], .string(members[0].publicChatID))
                XCTAssertEqual(reply.objectValue?["mode"], .string("chat"))
                XCTAssertEqual(reply.objectValue?["agent_run_id"], try .string(XCTUnwrap(provenance).agentRunID.uuidString))
                XCTAssertEqual(reply.objectValue?["lanes"], .array(members.map { member in
                    .object(["lane_index": .int(member.laneID.index), "chat_id": .string(member.publicChatID), "model_id": .string(member.model.modelID), "status": .string("interrupted"), "answer_ready": .bool(false), "partial": .bool(false), "truncated": .bool(false)])
                }))
                XCTAssertNil(reply.objectValue?["response"])
                XCTAssertNil(reply.objectValue?["oracle_results"])
            } else { XCTAssertNil(reply.objectValue?["lanes"], "Foreign/legacy history must not disclose its roster") }
            let unchanged = try await store.load(groupID: cold.group.id, owner: canonicalOwner)
            XCTAssertEqual(unchanged, cold, "Cold collection must not recover or rewrite prepared history")
            try await store.delete(groupID: cold.group.id, owner: canonicalOwner, expectedRevision: cold.revision)
        }
        let baseline = try await service.executeAskOracle(args: ["message": .string("parity"), "new_chat": .bool(true)], invocationContext: invocation())
        let explicit = try await service.executeAskOracle(args: ["message": .string("parity"), "new_chat": .bool(true), "background": .bool(false), "op": .string("send")], invocationContext: invocation())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(try encoder.encode(baseline), try encoder.encode(explicit), "False/omitted must preserve bytes, null and whitespace")
        XCTAssertEqual(forwarded.count, 2)
        XCTAssertEqual(forwarded.first, forwarded.last)
        XCTAssertNil(forwarded.last?["background"])
        XCTAssertNil(forwarded.last?["op"])
        // A foreground conflict without an owned background turn preserves the baseline throw,
        // for both trusted Agent and ordinary callers, rather than fabricating a collect action.
        for isAgent in [true, false] {
            for ask in [true, false] {
                do {
                    let args: [String: Value] = ["message": .string("conflict"), "new_chat": .bool(true)]
                    if ask { _ = try await service.executeAskOracle(args: args, invocationContext: invocation(agentConnection: isAgent)) }
                    else { _ = try await service.executeOracleSend(args: args, invocationContext: invocation(agentConnection: isAgent)) }
                    XCTFail("Unrelated foreground claim conflict must retain its thrown error")
                } catch OracleGroupClaimError.conflict {}
            }
        }
        let absent = try await collect(["oracle_group_id": .string(UUID().uuidString)])
        XCTAssertEqual(absent.objectValue?["code"]?.stringValue, "oracle_background_not_found")
        for malformed in [["limit": Value.int(1)], ["oracle_turn_id": .string(UUID().uuidString)], ["include_finished": .bool(false), "chat_id": .string("chat")]] {
            do { _ = try await collect(malformed)
                XCTFail("Malformed collect must refuse")
            } catch MCPError.invalidParams {}
        }
        window.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting { _, _ in (UUID(), AsyncThrowingStream<ChatStreamOutput, Error> { _ in }) }
        let closing = try await service.executeAskOracle(args: ["message": .string("close fixture"), "new_chat": .bool(true), "model": .string(AIModel.gpt54Mini.rawValue), "background": .bool(true)], invocationContext: invocation())
        let closingID = try OracleGroupID(rawValue: XCTUnwrap(UUID(uuidString: XCTUnwrap(closing.objectValue?["oracle_group_id"]?.stringValue))))
        let closingOwner = try XCTUnwrap(session.oracleBackgroundOwner)
        window.beginClose()
        let closingDrain = try XCTUnwrap(session.oracleBackgroundDrain)
        await closingDrain.value
        XCTAssertTrue(registry.isDrained(closingOwner), "Window close joins accepted work before resource disposal")
        let closed = try await store.load(groupID: closingID, owner: canonicalOwner)
        XCTAssertEqual(closed?.turns.last?.state, .terminal)
        if let closed { try await store.delete(groupID: closingID, owner: canonicalOwner, expectedRevision: closed.revision) }
    }

    func testBackgroundAnswersSurviveUnrelatedChatDeletion() async throws {
        try await assertBackgroundCatalogChange(.unrelatedChatDeletion)
    }

    func testBackgroundAnswersSurviveSameWorkspaceLoad() async throws {
        try await assertBackgroundCatalogChange(.sameWorkspaceLoad)
    }

    func testBackgroundWorkspaceSwitchDrainsAcceptedQueries() async throws {
        try await assertBackgroundCatalogChange(.workspaceSwitch)
    }

    func testBackgroundWindowCleanupPreservesOtherWindowWithoutActiveChat() async throws {
        try await assertBackgroundCatalogChange(.otherWindowWithoutChat)
    }

    func testBackgroundWindowCleanupPreservesOtherWindowWithActiveChat() async throws {
        try await assertBackgroundCatalogChange(.otherWindowWithChat)
    }

    func testBackgroundStopTargetRejectsReleasedSessionIdentity() {
        let owner = registryOwner(), epoch = UUID()
        var captured: OracleBackgroundCancelTarget?
        weak var released: AgentTabSession?
        do {
            let prior = AgentTabSession(tabID: owner.binding.tabID)
            released = prior
            captured = .init(owner: owner, epoch: epoch, session: prior)
        }
        XCTAssertNil(released, "A rendered target must not retain a retired session")
        XCTAssertNil(captured?.session)
        let successor = AgentTabSession(tabID: owner.binding.tabID)
        XCTAssertNotEqual(captured, OracleBackgroundCancelTarget(owner: owner, epoch: epoch, session: successor), "Even address reuse cannot authorize a target after its session was released")
    }

    func testCapturedBackgroundStopRefusesCompletedSuccessorParent() async throws {
        let fixture = try await AgentRunMCPControlledSessionContext.make(
            workspaceNamePrefix: "Oracle successor fence", workspaceSwitchReason: "successor fence fixture",
            clientName: "oracle-successor-fixture", unusedStartRunMessage: "No parent provider"
        )
        addTeardownBlock { await fixture.cleanup() }
        let window = fixture.window, oracle = window.oracleViewModel, session = fixture.session
        let viewModel = window.agentModeViewModel, registry = OracleBackgroundInvocationRegistry.shared
        let workspaceID = try XCTUnwrap(window.workspaceManager.activeWorkspaceID)
        session.installRunID(UUID())
        _ = session.beginRunAttempt(source: "background creating parent")
        session.runState = .running
        let runID = try XCTUnwrap(session.runID)
        viewModel.setAgentModeActive(true)
        viewModel.test_setCurrentTabIDOverride(session.tabID)
        let owner = try OracleBackgroundInvocationRegistry.Owner(workspaceID: workspaceID, binding: XCTUnwrap(session.persistentSessionBindingIdentity))
        session.oracleBackgroundOwner = owner
        addTeardownBlock { @MainActor in
            await registry.close(owner).value
            try registry.remove(owner)
            oracle.setOraclePostPackagingTransportOverrideForTesting(nil)
        }
        window.apiSettingsViewModel.openAIApiKey = "test-key"
        window.apiSettingsViewModel.isOpenAIKeyValid = true
        let preset = try ModelPreset(name: "Successor fence roster", modelStrings: [AIModel.gpt54Mini.rawValue, AIModel.gpt54.rawValue])
        let profile = AgentModelsSettingsProfile(planningModelRaw: AIModel.gpt54Mini.rawValue)
        let selection = OracleSelectionSnapshot(
            origin: .mcp, agentModelsProfile: profile, modelPresets: [preset], modelPresetsExposed: true,
            modelPresetsTemporarilyDisabled: false, chatPresets: ChatPreset.BuiltIn.all(),
            defaultChatPresets: [.chat: ChatPreset.BuiltIn.chat, .plan: ChatPreset.BuiltIn.plan, .review: ChatPreset.BuiltIn.review]
        )
        let context = OracleSendTabContext(
            tabID: session.tabID, workspaceID: workspaceID, agentModeSessionID: fixture.sessionID,
            agentModeRunID: runID, activationPolicy: .background,
            packaging: makeTabContext(workspaceID: workspaceID, tabID: session.tabID).packaging
        )
        let dispatched = expectation(description: "two successor fence streams")
        dispatched.expectedFulfillmentCount = 2
        var streams: [AIModel: AsyncThrowingStream<ChatStreamOutput, Error>.Continuation] = [:]
        oracle.setOraclePostPackagingTransportOverrideForTesting { _, model in
            let stream = AsyncThrowingStream<ChatStreamOutput, Error> { streams[model] = $0 }
            dispatched.fulfill()
            return (UUID(), stream)
        }
        defer { streams.values.forEach { $0.finish() } }
        let args: [String: Value] = ["message": .string("fixture"), "mode": .string("chat"), "new_chat": .bool(true), "model": .string(preset.name)]
        let prepared = try await oracle.prepareConfiguredOracleRoster(
            args: args, promptVM: window.promptManager, tabContext: context, capturedProfile: profile,
            selectionSnapshotOverride: selection, freezeGroupLanes: true
        )
        let reference = try await registry.start(owner: owner, runID: runID, invocationID: UUID(), admissionIsCurrent: { true }) { @MainActor job in
            _ = try await oracle.executePreparedOracleGroup(
                prepared, args: args, promptVM: window.promptManager, tabContext: context,
                callbacks: AppOracleGroupExecutionCallbacks(prepared: { _, _, _ in }, progress: { _ in }, laneProgress: { _, _, _ in }), backgroundJob: job
            )
        }
        let canonicalOwner = try OracleViewModel.oracleGroupOwner(workspaceID: workspaceID, tabID: session.tabID)
        addTeardownBlock {
            let store = AppDomainRuntimeComposition.shared.oracleConversationStore
            try await registry.drainGroup(XCTUnwrap(reference.groupID)).value
            if let saved = try await store.load(groupID: XCTUnwrap(reference.groupID), owner: canonicalOwner) {
                try await store.delete(groupID: saved.group.id, owner: canonicalOwner, expectedRevision: saved.revision)
            }
        }
        await fulfillment(of: [dispatched], timeout: 3)
        let primary = try XCTUnwrap(streams[.gpt54Mini])
        let query = try XCTUnwrap(registry.snapshot(for: owner).invocations.first?.queries[0])
        primary.yield(.init(text: "completed answer", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
        primary.finish()
        let answer = try await oracle.waitForContextBuilderCompletion(query.queryID)
        XCTAssertEqual(answer, "completed answer")
        await viewModel.runService.test_publishNaturalCompletion(session)
        let old = try XCTUnwrap(viewModel.composerOracleBackgroundCancelTarget(tabID: session.tabID))
        session.installRunID(UUID())
        _ = session.beginRunAttempt(source: "successor after Stop capture")
        session.runState = .running
        await viewModel.runService.test_publishNaturalCompletion(session)
        XCTAssertEqual(session.runState, .completed)
        let rejected = await viewModel.cancelOracleBackground(target: old)
        XCTAssertFalse(rejected)
        XCTAssertFalse(registry.admissionIsClosed(for: owner))
        let fresh = try XCTUnwrap(viewModel.ui.composer.props.backgroundStopTarget(inputText: ""))
        XCTAssertNotEqual(fresh, old)
        XCTAssertEqual(fresh.epoch, old.epoch)
        let accepted = await viewModel.cancelOracleBackground(target: fresh)
        XCTAssertTrue(accepted)
        XCTAssertTrue(registry.isDrained(owner))
        XCTAssertNil(session.activeRunAttemptID)
        let saved = try await AppDomainRuntimeComposition.shared.oracleConversationStore.load(groupID: XCTUnwrap(reference.groupID), owner: canonicalOwner)
        XCTAssertEqual(saved?.turns.last?.results.map(\.status), [.completed, .cancelled])
        XCTAssertEqual(saved?.turns.last?.results.first?.response, "completed answer")
    }

    func testIdleBackgroundOracleStopsThroughComposerTarget() async throws {
        try await assertBackgroundCatalogChange(.idleComposerStop)
    }

    func testIdleBackgroundOracleStopsThroughWindowShortcut() async throws {
        try await assertBackgroundCatalogChange(.idleShortcutStop)
    }

    func testIdleBackgroundStopRefusesReplacedBindingAndNewParent() async throws {
        try await assertBackgroundCatalogChange(.idleStaleTargets)
    }

    func testBackgroundStopAvailabilityTracksLifecycleAndDraftContents() async throws {
        try await assertBackgroundCatalogChange(.idleAvailability)
    }

    private enum BackgroundCatalogChange { case unrelatedChatDeletion, sameWorkspaceLoad, workspaceSwitch, otherWindowWithoutChat, otherWindowWithChat, idleComposerStop, idleShortcutStop, idleStaleTargets, idleAvailability }

    private func assertBackgroundCatalogChange(_ change: BackgroundCatalogChange) async throws {
        let fixture = try await AgentRunMCPControlledSessionContext.make(
            workspaceNamePrefix: "Oracle catalog fence", workspaceSwitchReason: "catalog fence fixture",
            clientName: "oracle-catalog-fixture", unusedStartRunMessage: "No parent provider"
        )
        addTeardownBlock { await fixture.cleanup() }
        let window = fixture.window, oracle = window.oracleViewModel, session = fixture.session
        let workspaceID = try XCTUnwrap(window.workspaceManager.activeWorkspaceID)
        session.installRunID(UUID())
        _ = session.beginRunAttempt(source: "oracle-catalog-fixture")
        session.runState = .running
        let runID = try XCTUnwrap(session.runID)
        let registry = OracleBackgroundInvocationRegistry.shared
        let viewModel = window.agentModeViewModel
        viewModel.setAgentModeActive(true)
        viewModel.test_setCurrentTabIDOverride(session.tabID)
        var staleTarget: OracleBackgroundCancelTarget?
        var priorEpochTarget: OracleBackgroundCancelTarget?
        if change == .idleStaleTargets {
            let priorOwner = try OracleBackgroundInvocationRegistry.Owner(workspaceID: workspaceID, binding: XCTUnwrap(session.persistentSessionBindingIdentity))
            session.oracleBackgroundOwner = priorOwner
            let stream = AsyncThrowingStream<Int, Error>.makeStream()
            _ = try await registry.start(owner: priorOwner, runID: runID, invocationID: UUID(), admissionIsCurrent: { true }) { job in
                try await job.prepared(self.registryPrepared(job))
                for try await _ in stream.stream {}
            }
            _ = session.endCurrentRunAttempt(source: "terminal before rebind")
            session.runState = .completed
            staleTarget = try XCTUnwrap(viewModel.composerOracleBackgroundCancelTarget(tabID: session.tabID))
            await registry.close(priorOwner).value
            try registry.remove(priorOwner)
            stream.continuation.finish()
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: fixture.sessionID))
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            session.markCurrentBindingHydrated()
            session.installRunID(runID)
            _ = session.beginRunAttempt(source: "successor binding")
            session.runState = .running
        }
        let owner = try OracleBackgroundInvocationRegistry.Owner(
            workspaceID: workspaceID, binding: XCTUnwrap(session.persistentSessionBindingIdentity)
        )
        session.oracleBackgroundOwner = owner
        addTeardownBlock { @MainActor in
            await registry.close(owner).value
            try registry.remove(owner)
            oracle.setOraclePostPackagingTransportOverrideForTesting(nil)
        }
        window.apiSettingsViewModel.openAIApiKey = "test-key"
        window.apiSettingsViewModel.isOpenAIKeyValid = true
        let unrelated = try await oracle.createSession(named: "Unrelated chat", tabID: session.tabID, activateInUI: false, setActiveForTab: false)
        let preset = try ModelPreset(name: "Catalog fence roster", modelStrings: [AIModel.gpt54Mini.rawValue, AIModel.gpt54.rawValue])
        let profile = AgentModelsSettingsProfile(planningModelRaw: AIModel.gpt54Mini.rawValue)
        let selection = OracleSelectionSnapshot(
            origin: .mcp, agentModelsProfile: profile, modelPresets: [preset], modelPresetsExposed: true,
            modelPresetsTemporarilyDisabled: false, chatPresets: ChatPreset.BuiltIn.all(),
            defaultChatPresets: [.chat: ChatPreset.BuiltIn.chat, .plan: ChatPreset.BuiltIn.plan, .review: ChatPreset.BuiltIn.review]
        )
        let context = OracleSendTabContext(
            tabID: session.tabID, workspaceID: workspaceID, agentModeSessionID: fixture.sessionID,
            agentModeRunID: runID, activationPolicy: .background,
            packaging: makeTabContext(workspaceID: workspaceID, tabID: session.tabID).packaging
        )
        let dispatched = expectation(description: "both controlled streams dispatched")
        dispatched.expectedFulfillmentCount = 2
        let progress = expectation(description: "both lanes committed initial text")
        progress.expectedFulfillmentCount = 2
        var streams: [AIModel: AsyncThrowingStream<ChatStreamOutput, Error>.Continuation] = [:]
        oracle.setOraclePostPackagingTransportOverrideForTesting { _, model in
            let stream = AsyncThrowingStream<ChatStreamOutput, Error> { streams[model] = $0 }
            dispatched.fulfill()
            return (UUID(), stream)
        }
        defer { streams.values.forEach { $0.finish() } }
        let args: [String: Value] = ["message": .string("fixture"), "mode": .string("chat"), "new_chat": .bool(true), "model": .string(preset.name)]
        let prepared = try await oracle.prepareConfiguredOracleRoster(
            args: args, promptVM: window.promptManager, tabContext: context, capturedProfile: profile,
            selectionSnapshotOverride: selection, freezeGroupLanes: true
        )
        var retainedJob: OracleBackgroundInvocationRegistry.Job?
        let reference = try await registry.start(owner: owner, runID: runID, invocationID: UUID(), admissionIsCurrent: { true }) { @MainActor job in
            retainedJob = job
            _ = try await oracle.executePreparedOracleGroup(
                prepared, args: args, promptVM: window.promptManager, tabContext: context,
                callbacks: AppOracleGroupExecutionCallbacks(prepared: { _, _, _ in }, progress: { _ in }, laneProgress: { _, text, _ in
                    if text == "before " { progress.fulfill() }
                }), backgroundJob: job
            )
        }
        if change == .idleAvailability {
            XCTAssertNotNil(viewModel.ui.composer.props.cancelTarget, "An active parent still uses foreground Stop")
            XCTAssertNil(viewModel.ui.composer.props.backgroundCancelTarget)
        }
        let canonicalOwner = try OracleViewModel.oracleGroupOwner(workspaceID: workspaceID, tabID: session.tabID)
        addTeardownBlock {
            let store = AppDomainRuntimeComposition.shared.oracleConversationStore
            try await registry.drainGroup(XCTUnwrap(reference.groupID)).value
            if let saved = try await store.load(groupID: XCTUnwrap(reference.groupID), owner: canonicalOwner) {
                try await store.delete(groupID: saved.group.id, owner: canonicalOwner, expectedRevision: saved.revision)
            }
        }
        await fulfillment(of: [dispatched], timeout: 3)
        let primaryStream = try XCTUnwrap(streams[.gpt54Mini])
        let secondaryStream = try XCTUnwrap(streams[.gpt54])
        for stream in [primaryStream, secondaryStream] {
            stream.yield(.init(text: "before ", reasoning: nil, tokens: ChatTokenInfo()))
        }
        await fulfillment(of: [progress], timeout: 3)
        let queries = try XCTUnwrap(registry.snapshot(for: owner).invocations.first?.queries)
        XCTAssertEqual(queries.count, 2)
        if change == .idleComposerStop || change == .idleShortcutStop || change == .idleStaleTargets || change == .idleAvailability {
            primaryStream.yield(.init(text: "primary answer", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
            primaryStream.finish()
            let primaryAnswer = try await oracle.waitForContextBuilderCompletion(XCTUnwrap(queries[0]).queryID)
            XCTAssertEqual(primaryAnswer, "before primary answer")
            await viewModel.runService.test_publishNaturalCompletion(session)
            try await AsyncTestWait.waitUntil("natural parent completion publishes background Stop", timeout: 3) {
                viewModel.ui.composer.props.backgroundStopTarget(inputText: "") != nil
            }
            XCTAssertEqual(session.runState, .completed)
            XCTAssertNotNil(viewModel.ui.composer.props.backgroundStopTarget(inputText: ""), "Real terminal publication must refresh the visible composer")
            XCTAssertNil(session.activeRunAttemptID)
            let target = try XCTUnwrap(viewModel.composerOracleBackgroundCancelTarget(tabID: session.tabID))
            let props = viewModel.makeComposerProps(tabID: session.tabID)
            XCTAssertNil(props.cancelTarget, "The completed parent must not acquire an active-run Stop")
            XCTAssertEqual(props.backgroundStopTarget(inputText: "  \n"), target)
            XCTAssertNil(props.backgroundStopTarget(inputText: "next parent turn"))
            XCTAssertNil(props.backgroundStopTarget(inputText: "/goal next objective"))
            viewModel.test_setWorkspaceSwitchInFlight(true)
            let blocked = viewModel.makeComposerProps(tabID: session.tabID)
            XCTAssertNil(blocked.submitTarget)
            XCTAssertNil(blocked.backgroundStopTarget(inputText: "populated but blocked"), "A submission block must not replace a populated draft with Stop")
            viewModel.test_setWorkspaceSwitchInFlight(false)
            let priorAttachments = viewModel.pendingFileAttachments
            viewModel.pendingFileAttachments = [AgentFileAttachment(source: .localFile(path: "/must-not-read.png"))]
            XCTAssertNil(viewModel.makeComposerProps(tabID: session.tabID).backgroundStopTarget(inputText: ""))
            viewModel.pendingFileAttachments = priorAttachments
            let priorAgent = session.selectedAgent, priorDraft = session.draftText
            session.selectedAgent = .codexExec
            session.draftText = "/goal next objective"
            let staged = viewModel.makeComposerProps(tabID: session.tabID)
            XCTAssertNotNil(staged.stagedSlashCommand)
            XCTAssertNil(staged.backgroundStopTarget(inputText: ""), "A staged command must preserve Send even before editor text catches up")
            session.selectedAgent = priorAgent
            session.draftText = priorDraft
            if change == .idleAvailability {
                XCTAssertEqual(viewModel.ui.composer.props.backgroundCancelTarget, target, "Acceptance must invalidate the rendered composer without an unrelated refresh")
            } else if change == .idleStaleTargets {
                priorEpochTarget = target
                let replacement = AgentTabSession(tabID: session.tabID)
                replacement.installPersistentSessionBinding(owner.binding)
                replacement.oracleBackgroundOwner = owner
                viewModel.test_installLiveSession(replacement)
                let rejectedReplacement = await viewModel.cancelOracleBackground(target: target)
                XCTAssertFalse(rejectedReplacement)
                let freshReplacementTarget = try XCTUnwrap(viewModel.makeComposerProps(tabID: session.tabID).backgroundStopTarget(inputText: ""))
                XCTAssertTrue(freshReplacementTarget.session === replacement)
                viewModel.test_installLiveSession(session)
                let rejectedPrior = try await viewModel.cancelOracleBackground(target: XCTUnwrap(staleTarget))
                XCTAssertFalse(rejectedPrior)
                XCTAssertFalse(registry.admissionIsClosed(for: owner))
                session.installRunID(UUID())
                _ = session.beginRunAttempt(source: "new parent after capture")
                session.runState = .running
                let rejectedActive = await viewModel.cancelOracleBackground(target: target)
                XCTAssertFalse(rejectedActive)
                session.runState = .waitingForUser
                XCTAssertNil(viewModel.composerOracleBackgroundCancelTarget(tabID: session.tabID))
                _ = session.endCurrentRunAttempt(source: "new parent completes")
                session.runState = .completed
                XCTAssertFalse(registry.admissionIsClosed(for: owner))
            } else {
                if change == .idleComposerStop {
                    let accepted = try await viewModel.cancelOracleBackground(target: XCTUnwrap(props.backgroundStopTarget(inputText: "")))
                    XCTAssertTrue(accepted)
                } else {
                    let cancelled = expectation(description: "shortcut cancels the unfinished provider")
                    secondaryStream.onTermination = { termination in
                        if case .cancelled = termination { cancelled.fulfill() }
                    }
                    XCTAssertTrue(window.stopAgentRunFromShortcut())
                    await fulfillment(of: [cancelled], timeout: 3)
                    let drain = try XCTUnwrap(session.oracleBackgroundDrain)
                    await drain.value
                }
                XCTAssertNil(session.activeRunAttemptID, "Background Stop must never manufacture a parent attempt")
                XCTAssertTrue(registry.isDrained(owner))
                XCTAssertNil(viewModel.composerOracleBackgroundCancelTarget(tabID: session.tabID))
                XCTAssertNil(viewModel.ui.composer.props.backgroundCancelTarget)
                let document = try await AppDomainRuntimeComposition.shared.oracleConversationStore.load(groupID: XCTUnwrap(reference.groupID), owner: canonicalOwner)
                XCTAssertEqual(document?.turns.last?.results.map(\.status), [.completed, .cancelled])
                XCTAssertEqual(document?.turns.last?.results.first?.response, "before primary answer")
                return
            }
        }
        if change == .workspaceSwitch {
            let switchProvider = AgentModeWorkspaceSwitchSessionProvider(agentModeViewModel: window.agentModeViewModel)
            await switchProvider.cancelSwitchSessions()
            XCTAssertTrue(registry.admissionIsClosed(for: owner))
            XCTAssertTrue(registry.isDrained(owner), "Workspace cancellation must join the accepted group before replacing its catalog")
            let saved = try await AppDomainRuntimeComposition.shared.oracleConversationStore.load(groupID: XCTUnwrap(reference.groupID), owner: canonicalOwner)
            XCTAssertEqual(saved?.turns.last?.state, .terminal)
            XCTAssertEqual(saved?.turns.last?.results.map(\.status), [.cancelled, .cancelled])
            var successor = WorkspaceModel(name: "Catalog successor", repoPaths: [])
            successor.isEphemeral = true
            successor.composeTabs = [ComposeTabState(id: UUID())]
            successor.activeComposeTabID = successor.composeTabs[0].id
            window.workspaceManager.workspaces.append(successor)
            await window.workspaceManager.switchWorkspace(to: successor, saveState: false, reason: "oracle catalog fixture")
            XCTAssertEqual(window.workspaceManager.activeWorkspaceID, successor.id)
            await oracle.loadSessionsFromWorkspace()
            for query in queries.values {
                XCTAssertFalse(oracle.backgroundOracleQueryIsCurrent(query))
                let (outcome, message) = await oracle.backgroundOracleQuerySnapshot(query)
                XCTAssertNil(outcome)
                XCTAssertNil(message)
            }
            for stream in [primaryStream, secondaryStream] {
                if case .terminated = stream.yield(.init(text: "late old answer", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed)) {} else {
                    XCTFail("Workspace cancellation must terminate the old provider iterator")
                }
            }
            XCTAssertFalse(oracle.sessions.contains { queries.values.map(\.sessionID).contains($0.id) })
            return
        }
        let generation = oracle.workspaceChatSessionLoadGenerationForTesting
        if change == .otherWindowWithoutChat || change == .otherWindowWithChat {
            let departing = WindowStateCompositionFactory.make(
                windowID: -9327,
                sharedMCPService: MCPService(), loadStoredAPISettingsDataOnInit: false,
                automaticProviderModelDiscoveryEnabled: false
            )
            await departing.workspaceManager.awaitInitialized()
            defer { departing.workspaceManager.prepareForWindowClose() }
            departing.workspaceManager.activeWorkspace = window.workspaceManager.activeWorkspace
            let departingOwner = OracleBackgroundInvocationRegistry.Owner(workspaceID: workspaceID, binding: .init(tabID: UUID(), sessionID: UUID()))
            let departingSession = AgentTabSession(tabID: departingOwner.binding.tabID)
            departingSession.installPersistentSessionBinding(departingOwner.binding)
            departingSession.oracleBackgroundOwner = departingOwner
            departing.agentModeViewModel.test_installLiveSession(departingSession)
            let controlled = AsyncThrowingStream<Int, Error>.makeStream()
            let cleanupGate = OracleFoundationGate()
            let workerReady = expectation(description: "departing worker passed its handoff")
            let cleanupStarted = expectation(description: "departing worker cleanup started")
            defer { controlled.continuation.finish()
                cleanupGate.release()
            }
            let departingReference = try await registry.start(owner: departingOwner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { job in
                try await job.prepared(self.registryPrepared(job))
                workerReady.fulfill()
                do { for try await _ in controlled.stream {} } catch {}
                cleanupStarted.fulfill()
                await cleanupGate.wait()
            }
            addTeardownBlock { @MainActor in
                await registry.close(departingOwner).value
                try registry.remove(departingOwner)
            }
            await fulfillment(of: [workerReady], timeout: 3)
            if change == .otherWindowWithChat { departing.workspaceManager.isChatBusy = true }
            var cleanupReturned = false
            let cleanup = Task { @MainActor in
                await departing.workspaceManager.cancelActiveSessions()
                cleanupReturned = true
            }
            await fulfillment(of: [cleanupStarted], timeout: 3)
            XCTAssertFalse(cleanupReturned, "Window cleanup must join the accepted worker, not only request cancellation")
            cleanupGate.release()
            await cleanup.value
            XCTAssertTrue(registry.admissionIsClosed(for: departingOwner))
            XCTAssertTrue(registry.isDrained(departingOwner), "Departing window must join its exact owner, even with an idle parent")
            XCTAssertFalse(registry.admissionIsClosed(for: owner), "Another window's owner must remain open")
            XCTAssertNotEqual(departingReference.groupID, reference.groupID)
        } else if change == .unrelatedChatDeletion {
            await oracle.deleteSession(unrelated)
            XCTAssertFalse(oracle.sessions.contains { $0.id == unrelated.id })
        } else if change == .sameWorkspaceLoad {
            await oracle.loadSessionsFromWorkspace()
        }
        if change == .unrelatedChatDeletion || change == .sameWorkspaceLoad {
            XCTAssertGreaterThan(oracle.workspaceChatSessionLoadGenerationForTesting, generation)
        }
        for query in queries.values {
            if change == .idleStaleTargets || change == .idleAvailability, query == queries[0] { continue }
            XCTAssertEqual(oracle.activeQueryId(for: query.sessionID), query.queryID)
            XCTAssertTrue(oracle.backgroundOracleQueryIsCurrent(query), "Catalog refresh must not revoke an unrelated exact query")
        }
        // Inspect exact messages after the group releases its production pins.
        let inspectedSessionIDs = queries.values.map(\.sessionID)
        inspectedSessionIDs.forEach { oracle.pinSession($0) }
        defer { inspectedSessionIDs.forEach { oracle.unpinSession($0) } }
        primaryStream.yield(.init(text: "primary answer", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
        secondaryStream.yield(.init(text: "secondary answer", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
        primaryStream.finish()
        secondaryStream.finish()
        let job = try XCTUnwrap(retainedJob)
        // Join the producers/finalizers, not the group waiter that the defect can strand.
        for index in queries.keys.sorted() {
            await job.joinQueryCleanup(laneIndex: index)
        }
        let expected = ["before primary answer", "before secondary answer"]
        var allFinalized = true
        for index in queries.keys.sorted() {
            let query = try XCTUnwrap(queries[index])
            let message = oracle.messagesSnapshot(for: query.sessionID).first { $0.id == query.queryID }
            XCTAssertEqual(message?.content, expected[index], "Post-refresh deltas must reach the exact assistant message")
            XCTAssertEqual(message?.isFinalized, true)
            let (outcome, _) = await oracle.backgroundOracleQuerySnapshot(query)
            let completed = outcome == .providerCompleted
            XCTAssertTrue(completed, "Provider completion must reach strict waiters and collect")
            allFinalized = allFinalized && completed
        }
        let connectionID = UUID()
        let snapshot = MCPTabContextSnapshot(
            tabID: session.tabID, windowID: window.windowID, workspaceID: workspaceID, promptText: "",
            selection: StoredSelection(), selectedMetaPromptIDs: [], tabName: "Catalog fence fixture", runID: session.runID,
            activeAgentSessionID: fixture.sessionID, frozenLookupContext: .visibleWorkspace, explicitlyBound: true
        )
        let service = MCPPhysicalOracleToolService(
            askOracleToolName: "ask_oracle", oracleSendToolName: "oracle_send", oracleChatLogToolName: "oracle_chat_log",
            promptVM: window.promptManager, oracleVM: oracle, liveRunPurpose: { _ in .agentModeRun },
            resolveTabContextSnapshot: { _ in .init(snapshot: snapshot) }, requireCurrentTabContext: { _ in snapshot },
            stabilizedVirtualContext: { $0 }, resolveDelegatedReviewPackaging: { _, _, _, _ in nil },
            rebindChatSessionIfNeeded: { _, _ in XCTFail("Collect must not rebind") },
            resolveTabIDForAgentMode: { _, _ in session.tabID }, requireTargetWindow: { window }, rawExplicitTabID: { _ in nil },
            sendStageProgress: { _, _, _, _ in }, withHeartbeat: { _, _, _, _, operation in try await operation() },
            sendChat: { _, _, _ in XCTFail("Collect must not dispatch")
                return [:]
            }, exportOracleResponse: { _ in throw CancellationError() }
        )
        let invocation = ToolInvocationContext.trustedLocal(toolName: "oracle_chat_log", metadata: .init(connectionID: connectionID, clientName: "oracle-catalog-fixture", windowID: window.windowID, invocationID: UUID()))
        let handle: [String: Value] = try ["op": .string("collect"), "oracle_group_id": .string(XCTUnwrap(reference.groupID).rawValue.uuidString), "oracle_turn_id": .string(reference.turnID.rawValue.uuidString)]
        // Failure inspection must remain non-blocking even when the strict waiter has no outcome.
        if !allFinalized {
            let stranded = try await service.executeOracleChatLog(args: handle, invocationContext: invocation)
            XCTFail("Finished provider work did not settle: \(stranded)")
            return
        }
        try await registry.join(owner: owner, reference: reference)
        let collected = try await service.executeOracleChatLog(args: handle, invocationContext: invocation)
        XCTAssertEqual(collected.objectValue?["status"]?.stringValue, "completed")
        XCTAssertEqual(collected.objectValue?["oracle_results"]?.arrayValue?.compactMap { $0.objectValue?["response"]?.stringValue }, expected)
        if change == .idleAvailability {
            XCTAssertNil(viewModel.composerOracleBackgroundCancelTarget(tabID: session.tabID))
            try await AsyncTestWait.waitUntil("Last-lane settlement must invalidate the composer", timeout: 3) {
                viewModel.ui.composer.props.backgroundCancelTarget == nil
            }
        }
        if change == .idleStaleTargets {
            await registry.close(owner).value
            try registry.reopen(owner, admissionIsCurrent: { true })
            let stream = AsyncThrowingStream<Int, Error>.makeStream()
            defer { stream.continuation.finish() }
            let reopened = try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { job in
                let document = try self.registryPrepared(job)
                try await job.prepared(document)
                for try await _ in stream.stream {}
                try job.recordPublishedTurn(self.registryTerminal(document))
            }
            let rejectedEpoch = try await viewModel.cancelOracleBackground(target: XCTUnwrap(priorEpochTarget))
            XCTAssertFalse(rejectedEpoch)
            XCTAssertFalse(registry.admissionIsClosed(for: owner))
            XCTAssertTrue(registry.hasLiveOwner(owner))
            stream.continuation.finish()
            try await registry.join(owner: owner, reference: reopened)
            XCTAssertEqual(registry.snapshot(for: owner).invocations.first { $0.reference == reopened }?.laneOutcomes.values.count(where: { $0 == .completed }), 2)
        }
    }

    func testRegistryHandoffAndRequestCancellation() async throws {
        typealias Registry = OracleBackgroundInvocationRegistry
        for commitFirst in [false, true] {
            let latch = OracleBackgroundHandoff()
            if commitFirst {
                XCTAssertTrue(latch.commit())
                latch.abortPending()
                try await latch.waitForCommit()
                XCTAssertFalse(latch.isCancelled)
            } else {
                latch.abortPending()
                XCTAssertFalse(latch.commit())
                do { try await latch.waitForCommit()
                    XCTFail("Aborted gate must not dispatch")
                } catch { XCTAssertTrue(error is CancellationError) }
            }
        }
        for schedule in ["beforePrepared", "requestAtCommit", "stopAtCommit", "afterCommit"] {
            let registry = Registry()
            let owner = registryOwner()
            let preparation = OracleFoundationGate(), completion = OracleFoundationGate()
            defer { preparation.release()
                completion.release()
            }
            let entered = expectation(description: "worker entered")
            let dispatched = schedule == "afterCommit" ? expectation(description: "provider gate opened") : nil
            var currentRun = UUID()
            let creatingRun = currentRun
            var checks = 0, providerCalls = 0
            var request: Task<Registry.Reference, Error>?
            request = Task { @MainActor in
                try await OracleFoundationContext.$marker.withValue(1) {
                    try await registry.start(owner: owner, runID: creatingRun, invocationID: UUID(), admissionIsCurrent: {
                        checks += 1
                        if checks == 2, schedule == "requestAtCommit" { request?.cancel() }
                        if checks == 2, schedule == "stopAtCommit" { _ = registry.close(owner) }
                        return currentRun == creatingRun
                    }) { @MainActor job in
                        XCTAssertNil(OracleFoundationContext.marker, "Worker must not inherit request task-local authority")
                        let document = try self.registryPrepared(job)
                        entered.fulfill()
                        if schedule == "beforePrepared" { await preparation.wait() }
                        try await job.prepared(document)
                        providerCalls += 1
                        let identity = Registry.QueryIdentity(sessionID: document.members[0].memberID.rawValue, queryID: UUID())
                        try job.registerQuery(laneIndex: 0, identity: identity, isCurrent: { $0 == identity }, cancel: { _ in })
                        job.recordLaneOutcome(.completed, laneIndex: 0, sequence: 1)
                        job.recordLaneOutcome(.failed, laneIndex: 0, sequence: 2)
                        dispatched?.fulfill()
                        await completion.wait()
                        try job.recordPublishedTurn(self.registryTerminal(document))
                    }
                }
            }
            await fulfillment(of: [entered], timeout: 2)
            if schedule == "beforePrepared" { request?.cancel()
                preparation.release()
            }
            let ownedRequest = try XCTUnwrap(request)
            let outcome = await ownedRequest.result
            if schedule == "afterCommit" {
                let reference = try outcome.get()
                currentRun = UUID()
                request?.cancel()
                let dispatchObserved = try XCTUnwrap(dispatched)
                await fulfillment(of: [dispatchObserved], timeout: 2)
                let live = try XCTUnwrap(registry.snapshot(for: owner).invocations.first)
                XCTAssertEqual(live.phase, .running)
                XCTAssertEqual(registry.liveInvocations(for: owner).map(\.reference), [reference])
                XCTAssertEqual(live.reference.provenance.agentRunID, creatingRun)
                XCTAssertEqual(live.laneOutcomes[0], .completed, "Progress must not regress a finalized lane")
                let generation = registry.awarenessVersion(for: owner).generation
                XCTAssertEqual(registry.snapshot(for: owner).generation, generation, "Collection is observational")
                completion.release()
                try await registry.join(owner: owner, reference: reference)
                XCTAssertEqual(registry.snapshot(for: owner).invocations.first?.phase, .settled)
                XCTAssertTrue(registry.snapshot(for: owner).invocations.first?.queries.isEmpty == true)
                XCTAssertEqual(providerCalls, 1)
                XCTAssertTrue(registry.liveInvocations(for: owner).isEmpty)
            } else {
                if case let .failure(error) = outcome { XCTAssertTrue(error is CancellationError) }
                else { XCTFail("Uncommitted work must not return a receipt") }
                XCTAssertEqual(providerCalls, 0)
                XCTAssertTrue(registry.snapshot(for: owner).invocations.isEmpty)
                XCTAssertTrue(registry.liveInvocations(for: owner).isEmpty)
            }
            completion.release()
            await registry.close(owner).value
        }
    }

    func testRegistryQueryCleanupAndOwnerFences() async throws {
        typealias Registry = OracleBackgroundInvocationRegistry
        let registry = Registry(), owner = registryOwner()
        let provider = OracleFoundationGate(), cleanup = OracleFoundationGate()
        defer { provider.release()
            cleanup.release()
        }
        let registered = expectation(description: "exact primary query registered")
        let cleaning = expectation(description: "retained exact cleanups entered")
        cleaning.expectedFulfillmentCount = 2
        @MainActor final class Queries {
            var cleanupCalls = 0
            var cancelled: [UUID] = []
            var currentPrimary: UUID?
        }
        let queries = Queries()
        var retainedJob: Registry.Job?
        let reference = try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { @MainActor job in
            retainedJob = job
            let document = try self.registryPrepared(job)
            try await job.prepared(document)
            let primary = Registry.QueryIdentity(sessionID: document.members[0].memberID.rawValue, queryID: UUID())
            queries.currentPrimary = primary.queryID
            let cancel: @MainActor @Sendable (Registry.QueryIdentity) async -> Void = { identity in
                queries.cleanupCalls += 1
                cleaning.fulfill()
                await cleanup.wait()
                // Same exact-query fence used by the adapter's cleanupOwnerIsCurrent callback.
                if identity.sessionID != primary.sessionID || queries.currentPrimary == identity.queryID { queries.cancelled.append(identity.queryID) }
            }
            try job.registerQuery(laneIndex: 0, identity: primary, isCurrent: { $0 == primary }, cancel: cancel)
            job.recordLaneOutcome(.completed, laneIndex: 0, sequence: 1)
            registered.fulfill()
            await provider.wait()
            XCTAssertTrue(job.isCancellationRequested)
            let secondary = Registry.QueryIdentity(sessionID: document.members[1].memberID.rawValue, queryID: UUID())
            try job.registerQuery(laneIndex: 1, identity: secondary, isCurrent: { $0 == secondary }, cancel: cancel)
            try job.registerQuery(laneIndex: 1, identity: secondary, isCurrent: { _ in true }, cancel: cancel)
            await job.joinQueryCleanup(laneIndex: 0)
            await job.joinQueryCleanup(laneIndex: 1)
            try job.recordPublishedTurn(self.registryTerminal(document, cancelSecondary: true))
        }
        await fulfillment(of: [registered], timeout: 2)
        let successor = UUID()
        let conflicting = Registry.QueryIdentity(sessionID: reference.members[0].memberID.rawValue, queryID: successor)
        XCTAssertThrowsError(try retainedJob?.registerQuery(laneIndex: 0, identity: conflicting, isCurrent: { _ in true }, cancel: { _ in XCTFail("Query registration must not replace its captured identity") }))
        let runningEpoch = registry.awarenessVersion(for: owner).epoch
        let drain = registry.close(owner)
        XCTAssertNotEqual(registry.awarenessVersion(for: owner).epoch, runningEpoch)
        XCTAssertTrue(registry.admissionIsClosed(for: owner))
        let stoppingGeneration = registry.awarenessVersion(for: owner).generation
        _ = registry.close(owner)
        XCTAssertTrue(try registry.cancel(owner: owner, reference: reference))
        XCTAssertEqual(registry.awarenessVersion(for: owner).generation, stoppingGeneration)
        XCTAssertThrowsError(try registry.reopen(owner, admissionIsCurrent: { true }))
        provider.release()
        await fulfillment(of: [cleaning], timeout: 2)
        XCTAssertEqual(queries.cleanupCalls, 2, "Repeated Stop/cancel and repeated query registration must share cleanup")
        XCTAssertEqual(registry.snapshot(for: owner).invocations.first?.phase, .cancelling)
        XCTAssertEqual(registry.liveInvocations(for: owner).first?.phase, .cancelling)
        let timedOut = await Registry.awaitDrain(drain, timeout: 0)
        XCTAssertFalse(timedOut, "A deadline releases the waiter, not retained cleanup ownership")
        XCTAssertTrue(registry.hasLiveOwner(owner))
        queries.currentPrimary = successor
        let foreign = registryOwner()
        let sameSessionRebound = Registry.Owner(workspaceID: owner.workspaceID, binding: .init(tabID: owner.binding.tabID, sessionID: owner.binding.sessionID))
        XCTAssertTrue(registry.snapshot(for: sameSessionRebound).invocations.isEmpty, "A new binding cannot take live execution rights")
        XCTAssertTrue(registry.liveInvocations(for: sameSessionRebound).isEmpty)
        XCTAssertThrowsError(try registry.cancel(owner: sameSessionRebound, reference: reference))
        XCTAssertTrue(registry.snapshot(for: foreign).invocations.isEmpty)
        XCTAssertThrowsError(try registry.cancel(owner: foreign, reference: reference))
        let rebound = Registry.Owner(workspaceID: owner.workspaceID, binding: .init(tabID: owner.binding.tabID, sessionID: UUID()))
        do {
            _ = try await registry.start(owner: rebound, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { _ in XCTFail("Rebinding must wait for the old owner") }
            XCTFail("Expected busy drain fence")
        } catch { XCTAssertEqual(error as? Registry.RegistryError, .busy) }
        cleanup.release()
        await drain.value
        XCTAssertEqual(queries.cancelled.count, 1, "Late cleanup must not touch the successor primary")
        XCTAssertFalse(queries.cancelled.contains(successor))
        let terminal = try XCTUnwrap(registry.snapshot(for: owner).invocations.first)
        XCTAssertEqual(terminal.phase, .settled)
        XCTAssertTrue(registry.liveInvocations(for: owner).isEmpty)
        XCTAssertEqual(terminal.laneOutcomes[0], .completed)
        XCTAssertEqual(terminal.laneOutcomes[1], .cancelled)
        XCTAssertFalse(try registry.cancel(owner: owner, reference: reference))
        XCTAssertEqual(registry.snapshot(for: sameSessionRebound).invocations.first?.reference, reference, "Settled discovery belongs to the persisted Agent session")
        XCTAssertFalse(try registry.cancel(owner: sameSessionRebound, reference: reference))
        let priorEpoch = registry.snapshot(for: owner).epoch
        try registry.reopen(owner, admissionIsCurrent: { true })
        XCTAssertNotEqual(registry.snapshot(for: owner).epoch, priorEpoch)
        XCTAssertTrue(registry.liveInvocations(for: owner).isEmpty)
        let stale = Registry.QueryIdentity(sessionID: reference.members[0].memberID.rawValue, queryID: successor)
        XCTAssertThrowsError(try retainedJob?.registerQuery(laneIndex: 0, identity: stale, isCurrent: { _ in true }, cancel: { _ in XCTFail("Stale job must not cancel a successor") }))
        await registry.close(sameSessionRebound).value
        try registry.remove(sameSessionRebound)
        XCTAssertTrue(registry.snapshot(for: owner).invocations.isEmpty)
        XCTAssertTrue(registry.snapshot(for: sameSessionRebound).invocations.isEmpty)
    }

    func testAwarenessReservationsHeadlessRetryAndReceiptFormatting() async throws {
        let fixture = try await AgentRunMCPControlledSessionContext.make(workspaceNamePrefix: "Oracle awareness", workspaceSwitchReason: "oracle awareness fixture", clientName: "oracle-awareness", unusedStartRunMessage: "No provider")
        addTeardownBlock { await fixture.cleanup() }
        let session = fixture.session, registry = OracleBackgroundInvocationRegistry(), awareness = session.oracleBackgroundAwareness
        session.installRunID(UUID())
        let owner = try OracleBackgroundInvocationRegistry.Owner(workspaceID: XCTUnwrap(fixture.window.workspaceManager.activeWorkspaceID), binding: XCTUnwrap(session.persistentSessionBindingIdentity))
        session.oracleBackgroundOwner = owner
        let provider = NSObject(), hold = OracleFoundationGate()
        defer { hold.release() }
        XCTAssertNil(awareness.reserve(session: session, providerID: ObjectIdentifier(provider), registry: registry), "Empty means zero bytes, not an empty separator")
        var job: OracleBackgroundInvocationRegistry.Job?
        let entered = expectation(description: "awareness lane registered")
        let reference = try await registry.start(owner: owner, runID: XCTUnwrap(session.runID), invocationID: UUID(), admissionIsCurrent: { true }) { @MainActor active in
            job = active
            let document = try self.registryPrepared(active)
            try await active.prepared(document)
            try active.registerQuery(laneIndex: 0, identity: .init(sessionID: document.members[0].memberID.rawValue, queryID: UUID()), isCurrent: { _ in true }, cancel: { _ in })
            entered.fulfill()
            await hold.wait()
            try active.recordPublishedTurn(self.registryTerminal(document))
        }
        await fulfillment(of: [entered], timeout: 2)
        func reserve() -> OracleBackgroundAwareness.Reservation? {
            awareness.reserve(session: session, providerID: ObjectIdentifier(provider), registry: registry)
        }
        let first = try XCTUnwrap(reserve())
        XCTAssertEqual(first.text, try "Oracle: 1 open, 0 answers ready [g:\(XCTUnwrap(reference.groupID).rawValue.uuidString)/t:\(reference.turnID.rawValue.uuidString)]")
        XCTAssertNil(reserve(), "Concurrent dispatch must not duplicate a generation")
        awareness.release(first)
        let retry = try XCTUnwrap(reserve())
        XCTAssertEqual(retry.text, first.text, "Failed dispatch leaves the supplement owed")
        job?.recordLaneOutcome(.completed, laneIndex: 0, sequence: 1)
        awareness.accept(retry, registry: registry)
        let changed = try XCTUnwrap(reserve())
        XCTAssertTrue(changed.text.contains("1 answers ready"), "A change during dispatch remains owed")
        awareness.accept(changed, registry: registry)
        XCTAssertNil(reserve())
        awareness.resetContext()
        let rebuilt = try XCTUnwrap(reserve())
        awareness.accept(changed, registry: registry)
        XCTAssertNil(reserve(), "A stale acceptance cannot release a successor reservation")
        awareness.accept(rebuilt, registry: registry)
        session.installRunID(UUID())
        let later = try XCTUnwrap(reserve())
        let drain = registry.close(owner)
        awareness.accept(later, registry: registry)
        XCTAssertNil(reserve(), "Stop withdraws the old recipient")
        hold.release()
        await drain.value
        let payload: Value = try .object(["status": .string("running"), "oracle_group_id": .string(XCTUnwrap(reference.groupID).rawValue.uuidString), "oracle_turn_id": .string(reference.turnID.rawValue.uuidString), "chat_id": .string(reference.members[0].publicChatID), "agent_session_id": .string(owner.binding.sessionID.uuidString), "agent_run_id": .string(reference.provenance.agentRunID.uuidString), "context_id": .string(owner.binding.tabID.uuidString), "backend": .string("app"), "lanes": .array([.object(["response": .string(String(repeating: "private answer", count: 1000))])])])
        let formatted = ToolOutputFormatter.formatAskOracle(args: [:], value: payload, emitResources: false).compactMap { content -> String? in if case let .text(text, _, _) = content { return text }
            return nil
        }.joined()
        XCTAssertTrue(try formatted.contains(XCTUnwrap(reference.groupID).rawValue.uuidString))
        XCTAssertTrue(formatted.contains(reference.turnID.rawValue.uuidString))
        let raw = try String(decoding: JSONEncoder().encode(payload), as: UTF8.self)
        let row = AgentChatItem(kind: .toolResult, text: raw, toolName: "ask_oracle", toolInvocationID: UUID(), toolResultJSON: raw, sequenceIndex: 0)
        XCTAssertEqual(AgentTranscriptToolNormalizer.status(for: row), .success, "Running job is a completed transport")
        let retained = try XCTUnwrap(AgentToolResultPersistencePolicy.sanitizedToolResult(for: row))
        let summary = try XCTUnwrap(retained.resultJSON)
        XCTAssertLessThanOrEqual(summary.utf8.count, 2048)
        for id in try [XCTUnwrap(reference.groupID).rawValue, reference.turnID.rawValue, owner.binding.sessionID, owner.binding.tabID, reference.provenance.agentRunID] {
            XCTAssertTrue(summary.contains(id.uuidString))
        }
        XCTAssertFalse(summary.contains("private answer"))
        session.oracleBackgroundOwner = nil

        // Exercise the actual app-headless physical send/acceptance calls, not a manual helper ack.
        let transport = AgentSessionLinkCapturingHeadlessProvider(failuresRemaining: 1)
        let harness = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in transport })
        let recipient = try harness.makeBoundSession(agent: .openCode)
        let processRegistry = OracleBackgroundInvocationRegistry.shared
        let recipientOwner = try OracleBackgroundInvocationRegistry.Owner(workspaceID: XCTUnwrap(harness.host.workspaceManager?.activeWorkspaceID), binding: XCTUnwrap(recipient.persistentSessionBindingIdentity))
        recipient.oracleBackgroundOwner = recipientOwner
        let physicalHold = OracleFoundationGate()
        defer { physicalHold.release() }
        let physicalReference = try await processRegistry.start(owner: recipientOwner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { job in
            let document = try self.registryPrepared(job)
            try await job.prepared(document)
            await physicalHold.wait()
            try job.recordPublishedTurn(self.registryTerminal(document))
        }
        let runner = harness.makeHeadlessRunner()
        for accepted in [false, true] {
            recipient.runState = .idle
            var physicalProviderID: ObjectIdentifier?
            var physicalRunID: UUID?
            await harness.resources.fulfill(runner.prepareRun(tabID: recipient.tabID, session: recipient, initialUserMessage: "ordinary input", initialMessageForRun: "ordinary input", attachments: [], makeLease: { runID in
                let lease = harness.makeLease(runID: runID, tabID: recipient.tabID)
                physicalProviderID = ObjectIdentifier(lease)
                physicalRunID = runID
                return lease
            }))
            await recipient.agentTask?.value
            // Failed terminal cleanup clears runID. Inspect the exact dispatched context, not
            // the empty recipient or a newly minted context that would re-owe either outcome.
            try recipient.installRunID(XCTUnwrap(physicalRunID))
            let pending = try recipient.oracleBackgroundAwareness.reserve(session: recipient, providerID: XCTUnwrap(physicalProviderID))
            if accepted { XCTAssertNil(pending, "Successful physical stream creation acknowledges the snapshot") }
            else { XCTAssertNotNil(pending, "Throwing physical stream creation leaves awareness owed") }
            recipient.oracleBackgroundAwareness.release(pending)
        }
        let sent = await transport.messages
        XCTAssertEqual(sent.count, 2)
        for message in sent {
            XCTAssertEqual(message.userMessage.components(separatedBy: "Oracle: ").count, 2)
            XCTAssertTrue(try message.userMessage.contains(XCTUnwrap(physicalReference.groupID).rawValue.uuidString))
            XCTAssertTrue(message.userMessage.contains(physicalReference.turnID.rawValue.uuidString))
        }
        physicalHold.release()
        try await processRegistry.join(owner: recipientOwner, reference: physicalReference)
        XCTAssertFalse(processRegistry.admissionIsClosed(for: recipientOwner), "Natural settlement never needed Stop")
        XCTAssertFalse(processRegistry.isDrained(recipientOwner))
        let reboundID = UUID()
        let rebound = try XCTUnwrap(harness.host.test_installPersistentSessionBinding(sessionID: reboundID, on: recipient, updateWorkspaceMetadata: true))
        XCTAssertEqual(rebound.sessionID, reboundID, "The first synchronous bind after natural settlement must succeed")
        XCTAssertTrue(processRegistry.isDrained(recipientOwner), "An empty close is drained synchronously")
        XCTAssertNil(recipient.oracleBackgroundOwner)
        XCTAssertNil(recipient.oracleBackgroundDrain)
        try processRegistry.remove(recipientOwner)
    }

    func testRegistryActiveAndRetentionBounds() async throws {
        typealias Registry = OracleBackgroundInvocationRegistry
        let clock = OSAllocatedUnfairLock(initialState: 0)
        let registry = Registry(now: {
            let value = clock.withLock { state -> Int in
                state += 1
                return state
            }
            return Date(timeIntervalSince1970: Double(value))
        })
        let owner = registryOwner()
        let hold = OracleFoundationGate(), preparing = OracleFoundationGate()
        defer { hold.release()
            preparing.release()
        }
        let reservations = expectation(description: "four preparing reservations")
        reservations.expectedFulfillmentCount = 4
        var requests: [Task<Registry.Reference, Error>] = []
        for _ in 0 ..< 4 {
            requests.append(Task { @MainActor in
                try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { job in
                    reservations.fulfill()
                    await preparing.wait()
                    let document = try self.registryPrepared(job)
                    try await job.prepared(document)
                    await hold.wait()
                    try job.recordPublishedTurn(self.registryTerminal(document))
                }
            })
        }
        await fulfillment(of: [reservations], timeout: 2)
        do {
            _ = try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { _ in XCTFail("Over-cap start must not launch") }
            XCTFail("Expected active cap")
        } catch { XCTAssertEqual(error as? Registry.RegistryError, .limit) }
        preparing.release()
        var active: [Registry.Reference] = []
        for request in requests {
            try await active.append(request.value)
        }
        XCTAssertEqual(registry.snapshot(for: owner, includeFinished: false).invocations.count, 4)
        hold.release()
        for reference in active {
            try await registry.join(owner: owner, reference: reference)
        }
        let complete: @MainActor @Sendable (Registry.Job) async throws -> Void = { job in
            let document = try self.registryPrepared(job)
            try await job.prepared(document)
            try job.recordPublishedTurn(self.registryTerminal(document))
        }
        for _ in 0 ..< 65 {
            let reference = try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }, operation: complete)
            try await registry.join(owner: owner, reference: reference)
        }
        let retained = registry.snapshot(for: owner)
        XCTAssertEqual(retained.invocations.count, 64)
        XCTAssertTrue(retained.historyTruncated)
        XCTAssertFalse(retained.invocations.contains { $0.reference == active[0] })
        let pin = OracleFoundationGate()
        defer { pin.release() }
        let pinned = try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { job in
            let document = try self.registryPrepared(job)
            try await job.prepared(document)
            try job.recordPublishedTurn(self.registryTerminal(document))
            await pin.wait()
        }
        var owners = [owner]
        for _ in 0 ..< 4 {
            let another = registryOwner()
            owners.append(another)
            for _ in 0 ..< 64 {
                let reference = try await registry.start(owner: another, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }, operation: complete)
                try await registry.join(owner: another, reference: reference)
            }
        }
        let total = owners.flatMap { registry.snapshot(for: $0).invocations }
        XCTAssertEqual(total.count(where: { !$0.phase.isLive }), 256)
        XCTAssertTrue(total.contains { $0.reference == pinned && $0.phase.isLive }, "Live execution must not be evicted")
        XCTAssertTrue(registry.snapshot(for: owner).historyTruncated)
        let finalDrain = registry.close(owner)
        pin.release()
        await finalDrain.value
    }

    func testRegistryAwarenessRemainsBoundedAtOwnerAndRetentionCaps() async throws {
        typealias Registry = OracleBackgroundInvocationRegistry
        typealias Fixture = (registry: Registry, owner: Registry.Owner, session: AgentTabSession, text: String)
        let iterations = 1000
        let provider = NSObject()
        let providerID = ObjectIdentifier(provider)

        func session(for owner: Registry.Owner) -> AgentTabSession {
            let session = AgentTabSession(tabID: owner.binding.tabID)
            session.installPersistentSessionBinding(owner.binding)
            session.installRunID(UUID())
            session.oracleBackgroundOwner = owner
            return session
        }

        func fixture(ownerCount: Int) async throws -> Fixture {
            let tick = OSAllocatedUnfairLock(initialState: 0)
            let registry = Registry(now: {
                let value = tick.withLock { state -> Int in
                    state += 1
                    return state
                }
                return Date(timeIntervalSince1970: Double(value))
            })
            let owners = (0 ..< ownerCount).map { _ in self.registryOwner() }
            let target = owners[ownerCount / 2]
            let hold = OracleFoundationGate()
            addTeardownBlock { @MainActor in
                hold.release()
                await registry.closeAll().value
            }
            let complete: @MainActor @Sendable (Registry.Job) async throws -> Void = { job in
                let document = try self.registryPrepared(job)
                try await job.prepared(document)
                try job.recordPublishedTurn(self.registryTerminal(document))
            }
            // Overflow the target's session cap first, then fill the process retention cap.
            for owner in [target] + owners.filter({ $0 != target }).prefix(3) {
                for _ in 0 ..< (Registry.inactiveSessionLimit + (owner == target ? 1 : 0)) {
                    let reference = try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }, operation: complete)
                    try await registry.join(owner: owner, reference: reference)
                }
            }
            for owner in owners {
                for _ in 0 ..< Registry.activeLimit {
                    _ = try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { job in
                        let document = try self.registryPrepared(job)
                        try await job.prepared(document)
                        await hold.wait()
                        try job.recordPublishedTurn(self.registryTerminal(document))
                    }
                }
            }
            let snapshots = owners.map { registry.snapshot(for: $0) }
            XCTAssertEqual(Set(owners).count, ownerCount)
            XCTAssertEqual(snapshots.count(where: { $0.epoch != nil }), ownerCount)
            XCTAssertTrue(snapshots.allSatisfy { $0.invocations.count(where: { $0.phase.isLive }) == Registry.activeLimit })
            XCTAssertEqual(snapshots.flatMap(\.invocations).count(where: { !$0.phase.isLive }), min(Registry.inactiveProcessLimit, ownerCount * Registry.inactiveSessionLimit))
            XCTAssertTrue(snapshots.allSatisfy { $0.invocations.count(where: { !$0.phase.isLive }) <= Registry.inactiveSessionLimit })
            for owner in owners {
                XCTAssertEqual(registry.liveInvocations(for: owner).map(\.reference), registry.snapshot(for: owner, includeFinished: false).invocations.map(\.reference))
            }
            let targetSnapshot = registry.snapshot(for: target)
            XCTAssertEqual(targetSnapshot.invocations.count(where: { !$0.phase.isLive }), Registry.inactiveSessionLimit)
            XCTAssertTrue(targetSnapshot.historyTruncated)
            XCTAssertEqual(snapshots.count(where: \.historyTruncated), 1)
            let counts = ["owners": ownerCount, "registeredOwners": snapshots.count(where: { $0.epoch != nil }), "active": snapshots.flatMap(\.invocations).count(where: { $0.phase.isLive }), "inactive": snapshots.flatMap(\.invocations).count(where: { !$0.phase.isLive }), "targetInactive": targetSnapshot.invocations.count(where: { !$0.phase.isLive }), "truncatedOwners": snapshots.count(where: \.historyTruncated)]
            let fixtureData = try JSONSerialization.data(withJSONObject: counts, options: [.sortedKeys])
            print("ORACLE_REGISTRY_SCALE_FIXTURE \(String(decoding: fixtureData, as: UTF8.self))")
            do {
                _ = try await registry.start(owner: target, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { _ in
                    XCTFail("A fifth active invocation must not launch")
                }
                XCTFail("Expected the active-session cap")
            } catch {
                XCTAssertEqual(error as? Registry.RegistryError, .limit)
            }
            let emptyOwner = registryOwner()
            let empty = OracleBackgroundAwareness().reserve(session: session(for: emptyOwner), providerID: providerID, registry: registry)
            XCTAssertNil(empty)
            XCTAssertEqual((empty?.text ?? "").utf8.count, 0)
            XCTAssertNil(registry.awarenessVersion(for: emptyOwner).epoch, "An empty lookup must not create an owner")
            let reference = try XCTUnwrap(registry.snapshot(for: target, includeFinished: false).invocations.last?.reference)
            let text = try "Oracle: 4 open, 0 answers ready [g:\(XCTUnwrap(reference.groupID).rawValue.uuidString)/t:\(reference.turnID.rawValue.uuidString); +3]"
            let targetSession = session(for: target)
            let awareness = OracleBackgroundAwareness()
            let reservation = try XCTUnwrap(awareness.reserve(session: targetSession, providerID: providerID, registry: registry))
            XCTAssertEqual(reservation.text, text)
            awareness.release(reservation)
            return (registry, target, targetSession, text)
        }

        func sample(expected: Int, operation: () -> Int) -> Double {
            var consumed = 0
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0 ..< iterations {
                consumed += operation()
            }
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            XCTAssertEqual(consumed, expected * iterations)
            return Double(elapsed) / Double(iterations)
        }

        func measure(_ fixture: Fixture) throws -> [String: Double] {
            let registry = fixture.registry, owner = fixture.owner
            let version = registry.awarenessVersion(for: owner)
            XCTAssertNotNil(version.epoch)
            XCTAssertFalse(registry.admissionIsClosed(for: owner))
            let awareness = OracleBackgroundAwareness()
            let primed = try XCTUnwrap(awareness.reserve(session: fixture.session, providerID: providerID, registry: registry))
            XCTAssertEqual(primed.text, fixture.text)
            awareness.release(primed)
            let bytes = fixture.text.utf8.count
            let timings = [
                "awarenessVersion_ns": sample(expected: Int(version.generation)) {
                    Int(registry.awarenessVersion(for: owner).generation)
                },
                "admissionIsClosed_ns": sample(expected: 0) {
                    registry.admissionIsClosed(for: owner) ? 1 : 0
                },
                "warmReserveRelease_ns": sample(expected: bytes) {
                    let reservation = awareness.reserve(session: fixture.session, providerID: providerID, registry: registry)
                    awareness.release(reservation)
                    return reservation?.text.utf8.count ?? 0
                },
                "coldReserveRelease_ns": sample(expected: bytes) {
                    let fresh = OracleBackgroundAwareness()
                    let reservation = fresh.reserve(session: fixture.session, providerID: providerID, registry: registry)
                    fresh.release(reservation)
                    return reservation?.text.utf8.count ?? 0
                }
            ]
            XCTAssertEqual(registry.awarenessVersion(for: owner).generation, version.generation, "Samples must not mutate the target")
            return timings
        }

        let small = try await fixture(ownerCount: 3)
        let large = try await fixture(ownerCount: 300)
        var samples: [Int: [[String: Double]]] = [3: [], 300: []]
        // Alternate order; five independent 1,000-call batches avoid a ratio on one tiny lookup.
        for round in 0 ..< 5 {
            for count in round.isMultiple(of: 2) ? [3, 300] : [300, 3] {
                let timings = try measure(count == 3 ? small : large)
                samples[count, default: []].append(timings)
                let data = try JSONSerialization.data(withJSONObject: ["round": round, "owners": count, "iterations": iterations, "ns_per_call": timings], options: [.sortedKeys])
                print("ORACLE_REGISTRY_SCALE \(String(decoding: data, as: UTF8.self))")
            }
        }
        func median(ownerCount: Int, path: String) throws -> Double {
            let values = try XCTUnwrap(samples[ownerCount]).compactMap { $0[path] }.sorted()
            XCTAssertEqual(values.count, 5)
            return try XCTUnwrap(values.dropFirst(values.count / 2).first)
        }
        // Calibration: warm reserve/release peaked at 2.74 us; round 5x up to 20 us.
        // Lookup batches were 0.24–0.46 us/call: a 1 us floor avoids a noisy tiny ratio.
        for path in ["awarenessVersion_ns", "admissionIsClosed_ns", "warmReserveRelease_ns"] {
            let smallMedian = try median(ownerCount: 3, path: path)
            let largeMedian = try median(ownerCount: 300, path: path)
            XCTAssertLessThanOrEqual(largeMedian, max(smallMedian * 4, 1000), "Warm owner lookup must stay within a small multiple: \(path)")
            XCTAssertLessThanOrEqual(largeMedian, 20000, "Warm owner lookup exceeded its calibrated absolute budget: \(path)")
        }
        let cold = try XCTUnwrap(samples[300]?.compactMap { $0["coldReserveRelease_ns"] }.max())
        XCTAssertLessThanOrEqual(cold, 1_000_000, "Cold awareness must consume at most 1 ms of a 16 ms main-actor frame")
    }

    private func registryOwner() -> OracleBackgroundInvocationRegistry.Owner {
        .init(workspaceID: UUID(), binding: .init(tabID: UUID(), sessionID: UUID()))
    }

    private nonisolated func registryPrepared(_ job: OracleBackgroundInvocationRegistry.Job) throws -> OracleGroupDocument {
        let models = try ["primary", "secondary"].map { try OracleModelReference(providerID: "fixture", modelID: $0) }
        let members = try models.enumerated().map { index, model in
            try OracleGroupMember(laneID: .init(index: index), publicChatID: "fixture-\(UUID().uuidString)", model: model)
        }
        return try OracleGroupDocument(
            group: .init(size: 2), owner: OracleConversationOwner.appTab(workspaceID: job.owner.workspaceID, tabID: job.owner.binding.tabID),
            name: "fixture", revision: 1, createdAt: Date(timeIntervalSince1970: 1000), updatedAt: Date(timeIntervalSince1970: 1000),
            roster: .init(primary: models[0], additional: [models[1]]), members: members,
            turns: [.init(input: OracleInput(mode: .chat, userMessage: "fixture"), state: .prepared, startedAt: Date(timeIntervalSince1970: 1000), backgroundExecution: job.provenance)]
        )
    }

    private nonisolated func registryTerminal(_ document: OracleGroupDocument, cancelSecondary: Bool = false) throws -> OracleGroupDocument {
        let results = try document.members.map { member in
            try OracleLaneResult(
                laneIndex: member.laneID.index, chatID: member.publicChatID, providerID: member.model.providerID, modelID: member.model.modelID,
                status: cancelSecondary && member.laneID.index == 1 ? .cancelled : .completed,
                response: cancelSecondary && member.laneID.index == 1 ? nil : "answer",
                error: cancelSecondary && member.laneID.index == 1 ? OracleLaneError(code: "cancelled", message: "fixture") : nil
            )
        }
        return try document.settling(.init(groupID: document.group.id, status: cancelSecondary ? .partialFailure : .completed, oracleResults: results))
    }

    private func makeTabContext(workspaceID: UUID, tabID: UUID, lookup: WorkspaceLookupContext? = nil) -> OracleSendTabContext {
        OracleSendTabContext(
            tabID: tabID,
            workspaceID: workspaceID,
            activationPolicy: .background,
            packaging: OracleSendPackagingContext(
                sourceTabID: tabID,
                sourceWorkspaceID: workspaceID,
                sourceSelectionRevision: 0,
                sourceAgentSessionID: nil,
                sourceAgentRunID: nil,
                promptText: "",
                selection: StoredSelection(),
                lookupContext: lookup,
                reviewGitContext: .automaticOnly(),
                provenance: .direct
            )
        )
    }

    private func sizedMessage(length: Int, tail: String, fill: Character = "a") -> String {
        precondition(length >= tail.count)
        return String(repeating: fill, count: length - tail.count) + tail
    }

    func testOracleConversationHistoryLogPreservesFullMessagesAcrossBoundariesAndUnicode() throws {
        let tabID = UUID()
        let sessionID = UUID()
        let runID = UUID()
        let len7999 = sizedMessage(length: 7999, tail: "-tail-7999")
        let len8000 = sizedMessage(length: 8000, tail: "-tail-8000")
        let len8001 = sizedMessage(length: 8001, tail: "-tail-8001")
        let unicodeTail = "-e\u{0301}-👨‍👩‍👧‍👦-\"quoted\"\\日本語-tail-unicode"
        let unicodeLong = String(repeating: "👨‍👩‍👧‍👦e\u{0301}", count: 4050) + unicodeTail
        let longSingleLine = String(repeating: "z", count: 8250) + "-single-line-tail"
        let longUser = sizedMessage(length: 8120, tail: "-user-tail-8120", fill: "u")

        XCTAssertEqual(len7999.count, 7999)
        XCTAssertEqual(len8000.count, 8000)
        XCTAssertEqual(len8001.count, 8001)
        XCTAssertGreaterThan(unicodeLong.count, 8000)

        var messages: [StoredMessage] = []
        for idx in 0 ..< 5 {
            messages.append(.init(isUser: true, rawText: "user-\(idx)"))
            messages.append(.init(isUser: false, rawText: "assistant-\(idx)"))
        }
        messages.append(.init(isUser: true, rawText: "  \n\(longUser)\n  "))
        messages.append(.init(isUser: false, rawText: "  \n\(len7999)\n  "))
        messages.append(.init(isUser: false, rawText: "\t\(len8000)\n"))
        messages.append(.init(isUser: false, rawText: " \(len8001) "))
        messages.append(.init(isUser: false, rawText: "\n\(unicodeLong)\n"))
        messages.append(.init(isUser: false, rawText: longSingleLine))

        let chat = ChatSession(
            workspaceID: UUID(),
            composeTabID: tabID,
            agentModeSessionID: sessionID,
            agentModeRunID: runID,
            messages: messages
        )

        // Default limit is 8 and include_user defaults to false.
        let defaultLog = OracleConversationHistory.log(chat, args: [:], tabID: tabID)
        XCTAssertEqual(defaultLog["action"], .string("log"))
        XCTAssertEqual(defaultLog["chat_id"], .string(chat.shortID))
        XCTAssertEqual(defaultLog["context_id"], .string(tabID.uuidString))
        XCTAssertEqual(defaultLog["agent_session_id"], .string(sessionID.uuidString))
        XCTAssertEqual(defaultLog["agent_run_id"], .string(runID.uuidString))
        let defaultRows = try XCTUnwrap(defaultLog["messages"]?.arrayValue)
        XCTAssertEqual(defaultRows.count, 8)
        XCTAssertEqual(defaultRows.compactMap { $0.objectValue?["role"]?.stringValue }, Array(repeating: "assistant", count: 8))
        XCTAssertEqual(
            defaultRows.suffix(5).compactMap { $0.objectValue?["text"]?.stringValue },
            [len7999, len8000, len8001, unicodeLong, longSingleLine]
        )

        // Explicit include_user preserves full trimmed user text past 8,000 characters.
        let withUser = OracleConversationHistory.log(chat, args: ["include_user": .bool(true), "limit": .int(6)], tabID: tabID)
        let withUserRows = try XCTUnwrap(withUser["messages"]?.arrayValue)
        guard withUserRows.count == 6 else { return XCTFail("Expected 6 messages including the user, received \(withUserRows.count)") }
        XCTAssertEqual(withUserRows[0].objectValue?["role"], .string("user"))
        XCTAssertEqual(withUserRows[0].objectValue?["text"], .string(longUser))
        XCTAssertEqual(withUserRows[3].objectValue?["text"], .string(len8001))
        XCTAssertEqual(withUserRows[4].objectValue?["text"], .string(unicodeLong))
        XCTAssertEqual(withUserRows[5].objectValue?["text"], .string(longSingleLine))

        // Limit bounds remain clamped to 1...50 after user filtering.
        let manyAssistant = ChatSession(
            workspaceID: UUID(),
            composeTabID: tabID,
            messages: (0 ..< 55).map { StoredMessage(isUser: false, rawText: "reply-\($0)") }
        )
        XCTAssertEqual(OracleConversationHistory.log(manyAssistant, args: ["limit": .int(0)], tabID: tabID)["messages"]?.arrayValue?.count, 1)
        XCTAssertEqual(OracleConversationHistory.log(manyAssistant, args: ["limit": .int(100)], tabID: tabID)["messages"]?.arrayValue?.count, 50)

        // Both raw JSON and formatted Markdown preserve full text and unique tails.
        let rawBlocks = ToolOutputFormatter.buildContentBlocks(
            toolName: "oracle_chat_log",
            args: ["include_user": .bool(true), "_rawJSON": .bool(true)],
            result: .object(withUser),
            emitResources: false,
            devinCatalog: { nil },
            codexCatalogRecords: { [] }
        )
        guard case let .text(rawJSON, _, _) = try XCTUnwrap(rawBlocks.first) else { return XCTFail("Expected raw JSON text block") }
        let decodedRaw = try JSONDecoder().decode(Value.self, from: Data(rawJSON.utf8))
        XCTAssertEqual(decodedRaw, .object(withUser))
        XCTAssertFalse(rawJSON.contains("… [truncated]"))

        let markdownBlocks = ToolOutputFormatter.buildContentBlocks(
            toolName: "oracle_chat_log",
            args: ["include_user": .bool(true)],
            result: .object(withUser),
            emitResources: false,
            devinCatalog: { nil },
            codexCatalogRecords: { [] }
        )
        guard case let .text(markdown, _, _) = try XCTUnwrap(markdownBlocks.first) else { return XCTFail("Expected formatted markdown block") }
        XCTAssertTrue(markdown.contains(longUser))
        XCTAssertTrue(markdown.contains(len7999))
        XCTAssertTrue(markdown.contains(len8000))
        XCTAssertTrue(markdown.contains(len8001))
        XCTAssertTrue(markdown.contains(unicodeLong))
        XCTAssertTrue(markdown.contains(longSingleLine))
        XCTAssertFalse(markdown.contains("… [truncated]"))
    }

    func testBackgroundGroupCollectPreservesUntruncatedLiveSiblingsPartialsAndTerminalReload() async throws {
        let fixture = try await AgentRunMCPControlledSessionContext.make(
            workspaceNamePrefix: "Untruncated Background Oracle",
            workspaceSwitchReason: "untruncated background fixture",
            clientName: "oracle-untruncated-fixture",
            unusedStartRunMessage: "No parent provider"
        )
        addTeardownBlock { await fixture.cleanup() }
        let window = fixture.window
        let session = fixture.session
        let registry = OracleBackgroundInvocationRegistry.shared
        let workspaceID = try XCTUnwrap(window.workspaceManager.activeWorkspaceID)
        let settings = GlobalSettingsStore.shared
        let priorAdditional = settings.additionalOracleModelRaws()
        try settings.setAdditionalOracleModelRaws([AIModel.gpt54.rawValue, AIModel.gpt54Nano.rawValue], commit: false)
        addTeardownBlock { @MainActor in try settings.setAdditionalOracleModelRaws(priorAdditional, commit: false) }
        defer { window.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting(nil) }
        window.apiSettingsViewModel.openAIApiKey = "test-key"
        window.apiSettingsViewModel.isOpenAIKeyValid = true

        let connectionID = UUID()
        func snapshot() -> MCPTabContextSnapshot {
            .init(
                tabID: session.tabID, windowID: window.windowID, workspaceID: workspaceID,
                promptText: "", selection: StoredSelection(), selectedMetaPromptIDs: [],
                tabName: "Untruncated fixture", runID: session.runID,
                activeAgentSessionID: fixture.sessionID, frozenLookupContext: .visibleWorkspace,
                explicitlyBound: true
            )
        }
        let service = MCPPhysicalOracleToolService(
            askOracleToolName: "ask_oracle", oracleSendToolName: "oracle_send", oracleChatLogToolName: "oracle_chat_log",
            promptVM: window.promptManager, oracleVM: window.oracleViewModel,
            liveRunPurpose: { id in id == connectionID ? .agentModeRun : .unknown },
            resolveTabContextSnapshot: { _ in .init(snapshot: snapshot()) },
            requireCurrentTabContext: { _ in snapshot() },
            stabilizedVirtualContext: { $0 },
            resolveDelegatedReviewPackaging: { _, _, _, _ in nil },
            rebindChatSessionIfNeeded: { _, _ in XCTFail("Control must not rebind") },
            resolveTabIDForAgentMode: { _, _ in session.tabID },
            requireTargetWindow: { window },
            rawExplicitTabID: { _ in nil },
            sendStageProgress: { _, _, _, _ in },
            withHeartbeat: { _, _, _, _, operation in try await operation() },
            sendChat: { args, _, context in
                let bound = try XCTUnwrap(context)
                return try await window.oracleViewModel.agentOracleExecution(context: bound, requireCurrent: { try Task.checkCancellation() }).send(args, context: bound)
            },
            exportOracleResponse: { _ in throw CancellationError() }
        )
        func invocation() -> ToolInvocationContext {
            .trustedLocal(toolName: "oracle_chat_log", metadata: .init(connectionID: connectionID, clientName: "oracle-untruncated-fixture", windowID: window.windowID, invocationID: UUID()))
        }
        func collect(_ args: [String: Value] = [:]) async throws -> Value {
            try await service.executeOracleChatLog(args: args.merging(["op": .string("collect")]) { _, new in new }, invocationContext: invocation())
        }

        session.installRunID(UUID())
        _ = session.beginRunAttempt(source: "untruncated-fixture")
        session.runState = .running

        var streams: [AIModel: AsyncThrowingStream<ChatStreamOutput, Error>.Continuation] = [:]
        let dispatched = expectation(description: "all three lanes dispatched")
        dispatched.expectedFulfillmentCount = 3
        let thirdCancelled = expectation(description: "third lane cancelled")
        window.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting { _, model in
            let stream = AsyncThrowingStream<ChatStreamOutput, Error> { continuation in
                streams[model] = continuation
                if model == .gpt54Nano {
                    continuation.onTermination = { termination in
                        if case .cancelled = termination { thirdCancelled.fulfill() }
                    }
                }
            }
            dispatched.fulfill()
            return (UUID(), stream)
        }
        defer { streams.values.forEach { $0.finish() } }

        let startArgs: [String: Value] = [
            "message": .string("three-lane untruncated fixture"),
            "mode": .string("review"),
            "new_chat": .bool(true),
            "model": .string(AIModel.gpt54Mini.rawValue),
            "background": .bool(true)
        ]

        // Background export_response refusal stays unchanged.
        let exportRefusal = try await service.executeAskOracle(
            args: startArgs.merging(["export_response": .bool(true)]) { _, new in new },
            invocationContext: invocation()
        )
        XCTAssertEqual(exportRefusal.objectValue?["status"], .string("refused"))
        XCTAssertEqual(exportRefusal.objectValue?["code"], .string("oracle_background_unsupported"))
        XCTAssertEqual(exportRefusal.objectValue?["reason"], .string("export"))

        let receipt = try await service.executeAskOracle(args: startArgs, invocationContext: invocation())
        XCTAssertEqual(receipt.objectValue?["status"], .string("running"))
        XCTAssertEqual(receipt.objectValue?["lanes"]?.arrayValue?.count, 3)
        await fulfillment(of: [dispatched], timeout: 3)

        let owner = try XCTUnwrap(session.oracleBackgroundOwner)
        let live = try XCTUnwrap(registry.snapshot(for: owner).invocations.first { $0.phase.isLive })
        let store = AppDomainRuntimeComposition.shared.oracleConversationStore
        let canonicalOwner = try OracleViewModel.oracleGroupOwner(workspaceID: workspaceID, tabID: session.tabID)
        let groupID = try XCTUnwrap(live.reference.groupID)
        addTeardownBlock { @MainActor in
            if registry.snapshot(for: owner).epoch != nil {
                await registry.close(owner).value
                try registry.remove(owner)
            }
            if let saved = try await store.load(groupID: groupID, owner: canonicalOwner) {
                try await store.delete(groupID: groupID, owner: canonicalOwner, expectedRevision: saved.revision)
            }
        }
        let handle: [String: Value] = try [
            "oracle_group_id": XCTUnwrap(receipt.objectValue?["oracle_group_id"]),
            "oracle_turn_id": XCTUnwrap(receipt.objectValue?["oracle_turn_id"])
        ]

        let lane0Text = String(repeating: "👨‍👩‍👧‍👦e\u{0301}", count: 4050) + "-lane0-tail-past-8000"
        let lane1Text = sizedMessage(length: 8001, tail: "-lane1-tail-8001", fill: "c")
        let lane2Partial = sizedMessage(length: 8050, tail: "-lane2-cancelled-partial-tail", fill: "p")
        let lane2Query = try XCTUnwrap(live.queries[2])
        let lane2ProgressObserved = expectation(description: "lane 2 partial observed before cancellation")
        var observedLane2Progress = false
        let lane2ProgressCancellable = OracleConversationHistory.changes.sink { changedWorkspaceID, change in
            guard changedWorkspaceID == workspaceID,
                  case let .turnProgress(sessionID, queryID, text, _) = change,
                  sessionID == lane2Query.sessionID,
                  queryID == lane2Query.queryID,
                  text == lane2Partial,
                  !observedLane2Progress
            else { return }
            observedLane2Progress = true
            lane2ProgressObserved.fulfill()
        }
        defer { lane2ProgressCancellable.cancel() }

        streams[.gpt54Mini]?.yield(.init(text: lane0Text, reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
        streams[.gpt54Mini]?.finish()
        streams[.gpt54]?.yield(.init(text: lane1Text, reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
        streams[.gpt54]?.finish()
        streams[.gpt54Nano]?.yield(.init(text: lane2Partial, reasoning: nil, tokens: ChatTokenInfo()))
        await fulfillment(of: [lane2ProgressObserved], timeout: 3)

        try await AsyncTestWait.waitUntil("both completed sibling lanes are collectable while third runs") {
            guard let snap = try? await collect(handle),
                  let lanes = snap.objectValue?["lanes"]?.arrayValue,
                  lanes.count == 3
            else { return false }
            return lanes[0].objectValue?["answer_ready"] == .bool(true)
                && lanes[1].objectValue?["answer_ready"] == .bool(true)
        }

        let liveCollect = try await collect(handle)
        XCTAssertEqual(liveCollect.objectValue?["status"], .string("running"))
        let liveLanes = try XCTUnwrap(liveCollect.objectValue?["lanes"]?.arrayValue)
        guard liveLanes.count == 3 else { return XCTFail("Expected 3 live lanes, received \(liveLanes.count)") }

        XCTAssertEqual(liveLanes[0].objectValue?["status"], .string("completed"))
        XCTAssertEqual(liveLanes[0].objectValue?["answer_ready"], .bool(true))
        XCTAssertEqual(liveLanes[0].objectValue?["partial"], .bool(false))
        XCTAssertEqual(liveLanes[0].objectValue?["truncated"], .bool(false))
        XCTAssertEqual(liveLanes[0].objectValue?["response"], .string(lane0Text))

        XCTAssertEqual(liveLanes[1].objectValue?["status"], .string("completed"))
        XCTAssertEqual(liveLanes[1].objectValue?["answer_ready"], .bool(true))
        XCTAssertEqual(liveLanes[1].objectValue?["partial"], .bool(false))
        XCTAssertEqual(liveLanes[1].objectValue?["truncated"], .bool(false))
        XCTAssertEqual(liveLanes[1].objectValue?["response"], .string(lane1Text))

        XCTAssertEqual(liveLanes[2].objectValue?["status"], .string("running"))
        XCTAssertEqual(liveLanes[2].objectValue?["answer_ready"], .bool(false))
        XCTAssertEqual(liveLanes[2].objectValue?["partial"], .bool(false))
        XCTAssertEqual(liveLanes[2].objectValue?["truncated"], .bool(false))
        XCTAssertNil(liveLanes[2].objectValue?["response"])

        // Live collect raw JSON and formatted output both preserve full sibling answers and truncated: false.
        let liveRawBlocks = ToolOutputFormatter.buildContentBlocks(
            toolName: "oracle_chat_log",
            args: ["op": .string("collect"), "_rawJSON": .bool(true)],
            result: liveCollect,
            emitResources: false,
            devinCatalog: { nil },
            codexCatalogRecords: { [] }
        )
        guard case let .text(liveRawText, _, _) = try XCTUnwrap(liveRawBlocks.first) else { return XCTFail("Expected live raw JSON") }
        XCTAssertEqual(try JSONDecoder().decode(Value.self, from: Data(liveRawText.utf8)), liveCollect)

        let liveFormattedBlocks = ToolOutputFormatter.buildContentBlocks(
            toolName: "oracle_chat_log",
            args: ["op": .string("collect")],
            result: liveCollect,
            emitResources: false,
            devinCatalog: { nil },
            codexCatalogRecords: { [] }
        )
        guard case let .text(liveFormattedText, _, _) = try XCTUnwrap(liveFormattedBlocks.first) else { return XCTFail("Expected live formatted output") }
        XCTAssertTrue(liveFormattedText.contains("-lane0-tail-past-8000"))
        XCTAssertTrue(liveFormattedText.contains("-lane1-tail-8001"))

        // oracle_background_busy remains unchanged when following up via either completed sibling while lane 2 runs.
        for laneIndex in [0, 1] {
            let siblingChatID = try XCTUnwrap(liveLanes[laneIndex].objectValue?["chat_id"]?.stringValue)
            let busyReply = try await service.executeAskOracle(
                args: ["message": .string("follow up while sibling runs"), "chat_id": .string(siblingChatID)],
                invocationContext: invocation()
            )
            XCTAssertEqual(busyReply.objectValue?["code"], .string("oracle_background_busy"))
        }

        // Cancel lane 2, wait for drain, and verify terminal collect + cold reload + raw/markdown formatting.
        let cancelled = try await service.executeAskOracle(
            args: handle.merging(["op": .string("cancel")]) { _, new in new },
            invocationContext: invocation()
        )
        guard cancelled.objectValue?["status"] == .string("cancelling") else { return XCTFail("Expected the third lane to start cancelling") }
        await fulfillment(of: [thirdCancelled], timeout: 3)
        // If cancellation times out, release the controlled stream before joining its worker.
        streams[.gpt54Nano]?.finish()
        try await registry.join(owner: owner, reference: live.reference)

        let terminal = try await collect(handle)
        XCTAssertEqual(terminal.objectValue?["response"], .string(lane0Text))
        let terminalResults = try XCTUnwrap(terminal.objectValue?["oracle_results"]?.arrayValue)
        guard terminalResults.count == 3 else { return XCTFail("Expected 3 terminal results, received \(terminalResults.count)") }
        XCTAssertEqual(terminalResults[0].objectValue?["status"], .string("completed"))
        XCTAssertEqual(terminalResults[0].objectValue?["response"], .string(lane0Text))
        XCTAssertEqual(terminalResults[1].objectValue?["status"], .string("completed"))
        XCTAssertEqual(terminalResults[1].objectValue?["response"], .string(lane1Text))
        XCTAssertEqual(terminalResults[2].objectValue?["status"], .string("cancelled"))
        XCTAssertNil(terminalResults[2].objectValue?["response"])
        XCTAssertEqual(terminalResults[2].objectValue?["error"]?.objectValue?["partial_response"], .string(lane2Partial))

        let terminalRawBlocks = ToolOutputFormatter.buildContentBlocks(
            toolName: "oracle_chat_log",
            args: ["op": .string("collect"), "_rawJSON": .bool(true)],
            result: terminal,
            emitResources: false,
            devinCatalog: { nil },
            codexCatalogRecords: { [] }
        )
        guard case let .text(terminalRawText, _, _) = try XCTUnwrap(terminalRawBlocks.first) else { return XCTFail("Expected terminal raw JSON") }
        XCTAssertEqual(try JSONDecoder().decode(Value.self, from: Data(terminalRawText.utf8)), terminal)

        let terminalMarkdownBlocks = ToolOutputFormatter.buildContentBlocks(
            toolName: "oracle_chat_log",
            args: ["op": .string("collect")],
            result: terminal,
            emitResources: false,
            devinCatalog: { nil },
            codexCatalogRecords: { [] }
        )
        guard case let .text(terminalMarkdown, _, _) = try XCTUnwrap(terminalMarkdownBlocks.first) else { return XCTFail("Expected terminal markdown") }
        XCTAssertTrue(terminalMarkdown.contains(lane0Text))
        XCTAssertTrue(terminalMarkdown.contains(lane1Text))
        XCTAssertTrue(terminalMarkdown.contains(lane2Partial))
        XCTAssertTrue(terminalMarkdown.contains("End of Oracle group: 3 lanes above."))

        // Cold terminal reload after registry eviction preserves full answers and partial.
        await registry.close(owner).value
        try registry.remove(owner)
        let coldReload = try await collect(handle)
        XCTAssertEqual(coldReload.objectValue?["oracle_results"], terminal.objectValue?["oracle_results"])
        XCTAssertEqual(coldReload.objectValue?["response"], .string(lane0Text))
    }

    func testLiveCollectPreservesBoundaryAnswersAndLongFailureAndCancellationPartials() async throws {
        let registry = OracleBackgroundInvocationRegistry.shared
        let store = AppDomainRuntimeComposition.shared.oracleConversationStore
        let controlOwner = registryOwner()
        let controlRunID = UUID()
        let controlCanonicalOwner = try OracleViewModel.oracleGroupOwner(
            workspaceID: controlOwner.workspaceID,
            tabID: controlOwner.binding.tabID
        )
        let boundary7999 = sizedMessage(length: 7999, tail: "-live-7999", fill: "d")
        let boundary8000 = sizedMessage(length: 8000, tail: "-live-8000", fill: "e")
        let failedPartial = String(repeating: "e\u{0301}👨‍👩‍👧‍👦", count: 4050) + "-failed-partial-tail"
        let cancelledPartial = sizedMessage(length: 8060, tail: "-cancelled-partial-tail", fill: "f")
        let releaseGate = OracleFoundationGate()

        let laneQueryIDs = (0 ..< 5).map { _ in UUID() }
        let queriesRegistered = expectation(description: "all boundary lane queries registered")
        var preparedDoc: OracleGroupDocument?
        addTeardownBlock { @MainActor in
            releaseGate.release()
            await registry.close(controlOwner).value
            try registry.remove(controlOwner)
            if let doc = preparedDoc, let loaded = try await store.load(groupID: doc.group.id, owner: controlCanonicalOwner) {
                try await store.delete(groupID: loaded.group.id, owner: controlCanonicalOwner, expectedRevision: loaded.revision)
            }
        }
        let controlRef = try await registry.start(
            owner: controlOwner,
            runID: controlRunID,
            invocationID: UUID(),
            admissionIsCurrent: { true }
        ) { @MainActor job in
            let models = try ["m0", "m1", "m2", "m3", "m4"].map { try OracleModelReference(providerID: "fixture", modelID: $0) }
            let members = try models.enumerated().map { idx, model in
                try OracleGroupMember(laneID: .init(index: idx), publicChatID: "boundary-\(idx)-\(UUID().uuidString)", model: model)
            }
            let doc = try OracleGroupDocument(
                group: .init(size: 5),
                owner: controlCanonicalOwner,
                name: "boundary-live",
                revision: 1,
                createdAt: Date(timeIntervalSince1970: 1000),
                updatedAt: Date(timeIntervalSince1970: 1000),
                roster: .init(primary: models[0], additional: Array(models.dropFirst())),
                members: members,
                turns: [.init(input: OracleInput(mode: .chat, userMessage: "boundary"), state: .prepared, startedAt: Date(timeIntervalSince1970: 1000), backgroundExecution: job.provenance)]
            )
            try await store.create(doc)
            preparedDoc = doc
            try await job.prepared(doc)
            for (idx, member) in members.enumerated() {
                let identity = OracleBackgroundInvocationRegistry.QueryIdentity(
                    sessionID: member.memberID.rawValue,
                    queryID: laneQueryIDs[idx]
                )
                try job.registerQuery(laneIndex: idx, identity: identity, isCurrent: { _ in true }, cancel: { _ in })
            }
            queriesRegistered.fulfill()
            await releaseGate.wait()
        }
        await fulfillment(of: [queriesRegistered], timeout: 3)

        let controlSnapshots: [UUID: OracleBackgroundControl.QuerySnapshot] = [
            laneQueryIDs[0]: .init(outcome: .providerCompleted, finalized: true, text: boundary7999),
            laneQueryIDs[1]: .init(outcome: .providerCompleted, finalized: true, text: boundary8000),
            laneQueryIDs[2]: .init(outcome: .failed(message: "upstream timeout"), finalized: true, text: failedPartial),
            laneQueryIDs[3]: .init(outcome: .cancelled, finalized: true, text: cancelledPartial),
            laneQueryIDs[4]: .init(outcome: nil, finalized: false, text: nil)
        ]
        let control = OracleBackgroundControl(
            store: store,
            projectionMatches: { _, _, _ in true },
            querySnapshot: { query, _ in controlSnapshots[query.queryID] ?? .init(outcome: nil, finalized: false, text: nil) }
        )
        let caller = OracleBackgroundCaller(
            owner: controlOwner, runID: controlRunID,
            validate: { true }, bindingIsCurrent: { true }, admitsStart: { true }, installStopOwner: { true }, settled: {}
        )
        let doc = try XCTUnwrap(preparedDoc)
        let boundaryCollect = try await control.executeBackgroundOracleControl(
            args: [
                "op": .string("collect"),
                "oracle_group_id": .string(doc.group.id.rawValue.uuidString),
                "oracle_turn_id": .string(controlRef.turnID.rawValue.uuidString)
            ],
            caller: caller,
            cancel: false
        )
        XCTAssertEqual(boundaryCollect.objectValue?["status"], .string("running"))
        let boundaryLanes = try XCTUnwrap(boundaryCollect.objectValue?["lanes"]?.arrayValue)
        guard boundaryLanes.count == 5 else { return XCTFail("Expected 5 boundary lanes, received \(boundaryLanes.count)") }

        XCTAssertEqual(boundaryLanes[0].objectValue?["status"], .string("completed"))
        XCTAssertEqual(boundaryLanes[0].objectValue?["answer_ready"], .bool(true))
        XCTAssertEqual(boundaryLanes[0].objectValue?["partial"], .bool(false))
        XCTAssertEqual(boundaryLanes[0].objectValue?["truncated"], .bool(false))
        XCTAssertEqual(boundaryLanes[0].objectValue?["response"], .string(boundary7999))

        XCTAssertEqual(boundaryLanes[1].objectValue?["status"], .string("completed"))
        XCTAssertEqual(boundaryLanes[1].objectValue?["answer_ready"], .bool(true))
        XCTAssertEqual(boundaryLanes[1].objectValue?["partial"], .bool(false))
        XCTAssertEqual(boundaryLanes[1].objectValue?["truncated"], .bool(false))
        XCTAssertEqual(boundaryLanes[1].objectValue?["response"], .string(boundary8000))

        XCTAssertEqual(boundaryLanes[2].objectValue?["status"], .string("failed"))
        XCTAssertEqual(boundaryLanes[2].objectValue?["answer_ready"], .bool(false))
        XCTAssertEqual(boundaryLanes[2].objectValue?["partial"], .bool(true))
        XCTAssertEqual(boundaryLanes[2].objectValue?["truncated"], .bool(false))
        XCTAssertNil(boundaryLanes[2].objectValue?["response"])
        XCTAssertEqual(boundaryLanes[2].objectValue?["error"]?.objectValue?["partial_response"], .string(failedPartial))

        XCTAssertEqual(boundaryLanes[3].objectValue?["status"], .string("cancelled"))
        XCTAssertEqual(boundaryLanes[3].objectValue?["answer_ready"], .bool(false))
        XCTAssertEqual(boundaryLanes[3].objectValue?["partial"], .bool(true))
        XCTAssertEqual(boundaryLanes[3].objectValue?["truncated"], .bool(false))
        XCTAssertNil(boundaryLanes[3].objectValue?["response"])
        XCTAssertEqual(boundaryLanes[3].objectValue?["error"]?.objectValue?["partial_response"], .string(cancelledPartial))

        XCTAssertEqual(boundaryLanes[4].objectValue?["status"], .string("running"))
        XCTAssertEqual(boundaryLanes[4].objectValue?["answer_ready"], .bool(false))
        XCTAssertEqual(boundaryLanes[4].objectValue?["partial"], .bool(false))
        XCTAssertEqual(boundaryLanes[4].objectValue?["truncated"], .bool(false))
        XCTAssertNil(boundaryLanes[4].objectValue?["response"])
        XCTAssertNil(boundaryLanes[4].objectValue?["error"])

        let boundaryRawBlocks = ToolOutputFormatter.buildContentBlocks(
            toolName: "oracle_chat_log",
            args: ["op": .string("collect"), "_rawJSON": .bool(true)],
            result: boundaryCollect,
            emitResources: false,
            devinCatalog: { nil },
            codexCatalogRecords: { [] }
        )
        guard case let .text(boundaryRaw, _, _) = try XCTUnwrap(boundaryRawBlocks.first) else { return XCTFail("Expected raw JSON") }
        XCTAssertEqual(try JSONDecoder().decode(Value.self, from: Data(boundaryRaw.utf8)), boundaryCollect)

        let boundaryFormattedBlocks = ToolOutputFormatter.buildContentBlocks(
            toolName: "oracle_chat_log",
            args: ["op": .string("collect")],
            result: boundaryCollect,
            emitResources: false,
            devinCatalog: { nil },
            codexCatalogRecords: { [] }
        )
        guard case let .text(boundaryFormatted, _, _) = try XCTUnwrap(boundaryFormattedBlocks.first) else { return XCTFail("Expected formatted output") }
        XCTAssertTrue(boundaryFormatted.contains("-live-7999"))
        XCTAssertTrue(boundaryFormatted.contains("-live-8000"))
        XCTAssertTrue(boundaryFormatted.contains("-failed-partial-tail"))
        XCTAssertTrue(boundaryFormatted.contains("-cancelled-partial-tail"))
    }
}

@MainActor
final class StandaloneOracleBackgroundTests: XCTestCase {
    private typealias Registry = OracleBackgroundInvocationRegistry

    func testChatDeletionJoinsTerminalWorkerBeforeRemovingItsAnswer() async throws {
        let registry = Registry()
        let owner = Registry.Owner(workspaceID: UUID(), binding: .init(tabID: UUID(), sessionID: UUID()))
        let handle = Registry.SingleHandle(chatID: UUID(), turnID: UUID())
        let settling = AgentSessionLinkStopSignal<Void>()
        let resume = AgentSessionLinkStopSignal<Void>()
        defer { resume.finish(()) }
        _ = try await registry.start(
            owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true },
            settled: {
                settling.finish(())
                await resume.value()
            }
        ) { job in
            try job.reserveSingle(handle, mode: "chat")
            try await job.preparedSingle()
            job.recordSingleOutcome(.completed("private answer", saved: true))
        }
        await settling.value()
        XCTAssertEqual(registry.singleSnapshot(handle, owner: owner)?.phase, .settled)
        XCTAssertNil(registry.singleReservation(chatID: handle.chatID))

        // Both operations enter on this actor. The first suspension after starting deletion
        // must be the join of the terminal worker, even without a live reservation.
        let started = AgentSessionLinkStopSignal<Void>()
        var removed = false
        let deleting = Task { @MainActor in
            started.finish(())
            await registry.drainSingle(chatID: handle.chatID)
            registry.removeSettledSingles(chatID: handle.chatID)
            removed = true
        }
        await started.value()
        XCTAssertFalse(removed)
        resume.finish(())
        await deleting.value
        XCTAssertTrue(removed)
        XCTAssertNil(registry.singleSnapshot(handle, owner: owner))
    }

    func testHandoffRetainsExactReceiptAndRejectsCompetingChatReservation() async throws {
        let registry = Registry()
        let owner = Registry.Owner(workspaceID: UUID(), binding: .init(tabID: UUID(), sessionID: UUID()))
        let foreign = Registry.Owner(workspaceID: owner.workspaceID, binding: .init(tabID: owner.binding.tabID, sessionID: UUID()))
        let handle = Registry.SingleHandle(chatID: UUID(), turnID: UUID())
        let successor = Registry.SingleHandle(chatID: handle.chatID, turnID: UUID())
        let (work, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let reference = try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { job in
            try job.reserveSingle(handle, mode: "chat")
            try await job.preparedSingle()
            for await _ in work {}
            job.recordSingleOutcome(.completed("exact answer", saved: true))
        }
        XCTAssertNil(reference.groupID)
        XCTAssertTrue(reference.members.isEmpty)
        XCTAssertEqual(registry.singleSnapshot(handle, owner: owner)?.phase, .running)
        XCTAssertNil(registry.singleSnapshot(handle, owner: foreign))
        do {
            _ = try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { job in
                try job.reserveSingle(successor, mode: "chat")
                XCTFail("A successor must not reserve an active chat")
            }
            XCTFail("Expected a busy refusal")
        } catch {
            XCTAssertEqual(error as? Registry.RegistryError, .busy)
        }
        XCTAssertNil(registry.singleSnapshot(successor, owner: owner))
        release.finish()
        try await registry.join(owner: owner, reference: reference)
        XCTAssertNil(registry.singleReservation(chatID: handle.chatID))
        guard case let .completed(answer, saved)? = registry.singleSnapshot(handle, owner: owner)?.singleOutcome else {
            return XCTFail("The exact receipt should retain the terminal result")
        }
        XCTAssertEqual(answer, "exact answer")
        XCTAssertTrue(saved)
        XCTAssertFalse(try registry.cancel(owner: owner, reference: reference))
    }

    func testAppServiceCollectsAndRecoversOnlyTheExactSavedTurn() async throws {
        let fixture = try await AgentRunMCPControlledSessionContext.make(
            workspaceNamePrefix: "Standalone Oracle", workspaceSwitchReason: "oracle fixture",
            clientName: "oracle-fixture", unusedStartRunMessage: "No parent provider"
        )
        addTeardownBlock { await fixture.cleanup() }
        let window = fixture.window, session = fixture.session, oracle = window.oracleViewModel
        defer { oracle.setOraclePostPackagingTransportOverrideForTesting(nil) }
        window.apiSettingsViewModel.openAIApiKey = "test-key"
        window.apiSettingsViewModel.isOpenAIKeyValid = true
        session.installRunID(UUID())
        _ = session.beginRunAttempt(source: "oracle-fixture")
        session.runState = .running
        let workspaceID = try XCTUnwrap(window.workspaceManager.activeWorkspaceID)
        let connectionID = UUID()
        func snapshot() -> MCPTabContextSnapshot {
            .init(tabID: session.tabID, windowID: window.windowID, workspaceID: workspaceID, promptText: "", selection: StoredSelection(), selectedMetaPromptIDs: [], tabName: "Oracle fixture", runID: session.runID, activeAgentSessionID: fixture.sessionID, frozenLookupContext: .visibleWorkspace, explicitlyBound: true)
        }
        let service = MCPPhysicalOracleToolService(
            askOracleToolName: "ask_oracle", oracleSendToolName: "oracle_send", oracleChatLogToolName: "oracle_chat_log",
            promptVM: window.promptManager, oracleVM: oracle, liveRunPurpose: { _ in .agentModeRun },
            resolveTabContextSnapshot: { _ in .init(snapshot: snapshot()) }, requireCurrentTabContext: { _ in snapshot() },
            stabilizedVirtualContext: { $0 }, resolveDelegatedReviewPackaging: { _, _, _, _ in nil },
            rebindChatSessionIfNeeded: { _, _ in XCTFail("Control must not rebind") }, resolveTabIDForAgentMode: { _, _ in session.tabID },
            requireTargetWindow: { window }, rawExplicitTabID: { _ in nil }, sendStageProgress: { _, _, _, _ in },
            withHeartbeat: { _, _, _, _, operation in try await operation() },
            sendChat: { _, _, _ in XCTFail("Background must not use the blocking dispatch")
                return [:]
            },
            exportOracleResponse: { _ in throw CancellationError() }
        )
        func invocation(publicationHandoff: MCPToolPublicationHandoff? = nil) -> ToolInvocationContext {
            let metadata = MCPRequestMetadata(connectionID: connectionID, clientName: "oracle-fixture", windowID: window.windowID, invocationID: UUID())
            return ToolInvocationContext(
                origin: .trustedLocal, invocationID: metadata.invocationID ?? UUID(), requestID: metadata.requestID,
                toolName: "ask_oracle", metadata: metadata, dispatchAuthorization: nil, publicationHandoff: publicationHandoff
            )
        }
        let (stream, provider) = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
        defer { provider.finish() }
        let dispatched = expectation(description: "standalone provider dispatched")
        oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
            dispatched.fulfill()
            return (UUID(), stream)
        }
        let publication = MCPToolPublicationHandoff()
        let receipt = try await service.executeAskOracle(args: [
            "message": .string("fixture"), "mode": .string("chat"), "new_chat": .bool(true),
            "model": .string(AIModel.gpt54Mini.rawValue), "additional_oracles": .array([]), "background": .bool(true)
        ], invocationContext: invocation(publicationHandoff: publication))
        XCTAssertEqual(receipt.objectValue?["status"], .string("running"))
        XCTAssertNil(receipt.objectValue?["oracle_group_id"])
        XCTAssertNil(receipt.objectValue?["lanes"])
        let chatID = try XCTUnwrap(receipt.objectValue?["chat_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let turnID = try XCTUnwrap(receipt.objectValue?["oracle_turn_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let collect: [String: Value] = ["op": .string("collect"), "chat_id": .string(chatID.uuidString), "oracle_turn_id": .string(turnID.uuidString)]
        let compact = ToolOutputFormatter.formatAskOracle(args: [:], value: receipt, emitResources: false).compactMap { content -> String? in
            if case let .text(text, _, _) = content { return text }
            return nil
        }.joined()
        let raw = try String(decoding: JSONEncoder().encode(receipt), as: UTF8.self)
        let row = AgentChatItem(kind: .toolResult, text: raw, toolName: "ask_oracle", toolInvocationID: UUID(), toolResultJSON: raw, sequenceIndex: 0)
        let retained = try XCTUnwrap(AgentToolResultPersistencePolicy.sanitizedToolResult(for: row))
        let summary = try XCTUnwrap(retained.resultJSON)
        for id in [chatID, turnID] {
            XCTAssertTrue(compact.contains(id.uuidString))
            XCTAssertTrue(summary.contains(id.uuidString))
        }
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let recoveryBeforePublication = await oracle.chatData.recoverStandaloneTurn(
            chatID: chatID, turnID: turnID, workspace: workspace, tabID: session.tabID, agentSessionID: fixture.sessionID
        )
        guard case .interrupted = recoveryBeforePublication else {
            return XCTFail("A brand-new standalone chat must have a recovery skeleton before receipt publication")
        }
        let unknownTurnID = OracleBackgroundContract.makeStandaloneTurnID()
        let unknownBeforePublication = await oracle.chatData.recoverStandaloneTurn(
            chatID: chatID, turnID: unknownTurnID, workspace: workspace, tabID: session.tabID, agentSessionID: fixture.sessionID
        )
        guard case .notFound = unknownBeforePublication else {
            return XCTFail("An unknown turn ID must not recover even when another receipt is pending")
        }
        let runningProjection = try XCTUnwrap(oracle.sessions.first { $0.id == chatID })
        let shortID = runningProjection.shortID
        for background in [false, true] {
            var busyArgs: [String: Value] = ["message": .string("busy probe"), "chat_id": .string(shortID)]
            if background { busyArgs["background"] = .bool(true) }
            let busy = try await service.executeAskOracle(args: busyArgs, invocationContext: invocation())
            XCTAssertEqual(busy.objectValue?["status"], .string("busy"), "background=\(background)")
        }
        let uiSendResult = await oracle.sendMessage("UI busy probe", sessionID: chatID)
        XCTAssertNil(uiSendResult, "A reserved standalone chat must reject UI foreground sends before turn admission")

        let foreignOwner = Registry.Owner(workspaceID: workspaceID, binding: .init(tabID: session.tabID, sessionID: UUID()))
        let currentRunID = try XCTUnwrap(session.runID)
        let foreignCaller = OracleBackgroundCaller(
            owner: foreignOwner, runID: currentRunID, validate: { true },
            bindingIsCurrent: { true }, admitsStart: { true }, installStopOwner: { true }, settled: {}
        )
        for alias in [chatID.uuidString, shortID] {
            let foreignBusy = await service.backgroundBusyContinuation(chatID: alias, caller: foreignCaller)
            XCTAssertNil(foreignBusy, "A different session in the same workspace and tab cannot inspect the reservation")
            do {
                _ = try await service.backgroundControl.start(
                    args: ["chat_id": .string(alias)], caller: foreignCaller, invocationID: UUID()
                ) {
                    throw ChatToolError.invalidParams("Foreign conversation")
                }
                XCTFail("A foreground or background activity probe must not bypass normal ownership validation")
            } catch let error as ChatToolError {
                XCTAssertEqual(error.message, "Foreign conversation")
            }
        }
        try await publication.publish()
        await fulfillment(of: [dispatched], timeout: 3)
        let recoveryDuringDispatch = await oracle.chatData.recoverStandaloneTurn(
            chatID: chatID, turnID: turnID, workspace: workspace, tabID: session.tabID, agentSessionID: fixture.sessionID
        )
        guard case .interrupted = recoveryDuringDispatch else {
            return XCTFail("A published brand-new standalone chat must be recoverable as interrupted before provider completion")
        }
        let running = try await service.executeOracleChatLog(args: collect, invocationContext: invocation())
        XCTAssertEqual(running.objectValue?["status"], .string("running"))
        let owner = try XCTUnwrap(session.oracleBackgroundOwner)
        let registry = Registry.shared
        let reference = try XCTUnwrap(registry.singleSnapshot(.init(chatID: chatID, turnID: turnID), owner: owner)?.reference)
        provider.yield(.init(text: "exact answer", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
        provider.finish()
        try await registry.join(owner: owner, reference: reference)
        let completed = try await service.executeOracleChatLog(args: collect, invocationContext: invocation())
        XCTAssertEqual(completed.objectValue?["answer"], .string("exact answer"))
        XCTAssertEqual(completed.objectValue?["answer_ready"], .bool(true))
        let (nextStream, nextProvider) = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
        defer { nextProvider.finish() }
        let resumed = expectation(description: "standalone continuation dispatched")
        oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
            resumed.fulfill()
            return (UUID(), nextStream)
        }
        let continuation = try await service.executeAskOracle(args: [
            "message": .string("continue"), "chat_id": .string(chatID.uuidString), "background": .bool(true)
        ], invocationContext: invocation())
        XCTAssertEqual(continuation.objectValue?["chat_id"], .string(chatID.uuidString))
        let nextTurn = try XCTUnwrap(continuation.objectValue?["oracle_turn_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        XCTAssertNotEqual(nextTurn, turnID)
        await fulfillment(of: [resumed], timeout: 3)
        let nextHandle = Registry.SingleHandle(chatID: chatID, turnID: nextTurn)
        let nextReference = try XCTUnwrap(registry.singleSnapshot(nextHandle, owner: owner)?.reference)
        let cancelled = try await service.executeAskOracle(args: [
            "op": .string("cancel"), "chat_id": .string(chatID.uuidString), "oracle_turn_id": .string(nextTurn.uuidString)
        ], invocationContext: invocation())
        XCTAssertEqual(cancelled.objectValue?["status"], .string("cancelling"))
        try await registry.join(owner: owner, reference: nextReference)
        guard case .cancelled? = registry.singleSnapshot(nextHandle, owner: owner)?.singleOutcome else {
            return XCTFail("Only the targeted continuation should be cancelled")
        }
        await registry.close(owner).value
        try registry.remove(owner)
        let recovered = try await service.executeOracleChatLog(args: collect, invocationContext: invocation())
        XCTAssertEqual(recovered.objectValue?["status"], .string("recovered"))
        XCTAssertEqual(recovered.objectValue?["saved_text"], .string("exact answer"))
        XCTAssertEqual(recovered.objectValue?["answer_ready"], .bool(false))
        let interrupted = try await service.executeOracleChatLog(
            args: collect.merging(["oracle_turn_id": .string(nextTurn.uuidString)]) { _, new in new }, invocationContext: invocation()
        )
        XCTAssertEqual(interrupted.objectValue?["status"], .string("interrupted"))
        XCTAssertNil(interrupted.objectValue?["saved_text"])
        let missing = try await service.executeOracleChatLog(
            args: collect.merging(["oracle_turn_id": .string(unknownTurnID.uuidString)]) { _, new in new }, invocationContext: invocation()
        )
        XCTAssertEqual(missing.objectValue?["status"], .string("not_found"))
        XCTAssertNil(missing.objectValue?["saved_text"])

        let projection = try XCTUnwrap(oracle.sessions.first { $0.id == chatID })
        let fileURL = try XCTUnwrap(projection.fileURL)
        var savedChat = try await oracle.chatData.loadChatSession(from: fileURL)
        let ordinary = StoredMessage(isUser: false, rawText: "legacy blocking reply")
        savedChat.messages.append(ordinary)
        _ = try await oracle.chatData.saveChatSession(savedChat, for: workspace)
        let blocking = try await service.executeOracleChatLog(
            args: collect.merging(["oracle_turn_id": .string(ordinary.id.uuidString)]) { _, new in new }, invocationContext: invocation()
        )
        XCTAssertEqual(blocking.objectValue?["status"], .string("not_found"))
        XCTAssertNil(blocking.objectValue?["saved_text"])

        let (unsavedStream, unsavedProvider) = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
        defer { unsavedProvider.finish() }
        let unsavedDispatched = expectation(description: "unsaved standalone continuation dispatched")
        oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
            unsavedDispatched.fulfill()
            return (UUID(), unsavedStream)
        }
        let unsavedStart = try await service.executeAskOracle(args: [
            "message": .string("completed but unsaved"), "chat_id": .string(chatID.uuidString), "background": .bool(true)
        ], invocationContext: invocation())
        let unsavedTurn = try XCTUnwrap(unsavedStart.objectValue?["oracle_turn_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        await fulfillment(of: [unsavedDispatched], timeout: 3)
        let olderAnswer = try await service.executeOracleChatLog(args: collect, invocationContext: invocation())
        XCTAssertEqual(olderAnswer.objectValue?["status"], .string("recovered"))
        XCTAssertEqual(olderAnswer.objectValue?["saved_text"], .string("exact answer"))
        try FileManager.default.removeItem(at: fileURL)
        let unsavedHandle = Registry.SingleHandle(chatID: chatID, turnID: unsavedTurn)
        let unsavedReference = try XCTUnwrap(registry.singleSnapshot(unsavedHandle, owner: owner)?.reference)
        unsavedProvider.yield(.init(text: "answer without durable save", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
        unsavedProvider.finish()
        try await registry.join(owner: owner, reference: unsavedReference)
        let unsaved = try await service.executeOracleChatLog(args: [
            "op": .string("collect"), "chat_id": .string(chatID.uuidString), "oracle_turn_id": .string(unsavedTurn.uuidString)
        ], invocationContext: invocation())
        XCTAssertEqual(unsaved.objectValue?["status"], .string("completed"))
        XCTAssertEqual(unsaved.objectValue?["answer_ready"], .bool(true))
        XCTAssertEqual(unsaved.objectValue?["answer"], .string("answer without durable save"))
        XCTAssertEqual(unsaved.objectValue?["message"], .string("Final save failed; recovery after restart may be unavailable."))
        await registry.close(owner).value
        try registry.remove(owner)
    }

    func testActiveForegroundTurnRejectsStandaloneBackgroundStart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StandaloneOracleControlTests-\(UUID().uuidString)", isDirectory: true)
        let identity = DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 42, mode: .standalone, createdAt: Date())
        let persistence = DomainPersistenceCoordinator(
            configuration: DomainRuntimeConfiguration(
                mode: .standalone, profileIdentifier: "standalone-control-tests", storageDirectory: root,
                eventDirectory: root.appendingPathComponent("Events"), temporaryDirectory: root.appendingPathComponent("Temporary"), externalReloadInterval: nil
            ), identity: identity
        )
        let owner = Registry.Owner(workspaceID: UUID(), binding: .init(tabID: UUID(), sessionID: UUID()))
        let control = OracleBackgroundControl(
            store: DomainOracleConversationStore(persistence: persistence, identity: identity),
            projectionMatches: { _, _, _ in true }, querySnapshot: { _, _ in .init(outcome: nil, finalized: false, text: nil) },
            resolveOwnedStandaloneChatID: { raw, caller in caller.owner == owner ? UUID(uuidString: raw) : nil }
        )
        let caller = OracleBackgroundCaller(owner: owner, runID: UUID(), validate: { true }, bindingIsCurrent: { true }, admitsStart: { true }, installStopOwner: { true }, settled: {})
        let admission = OracleHistoryAdmission.shared
        for includeChatID in [true, false] {
            let chatID = UUID()
            let turn = try admission.beginTurn(sessionID: chatID, workspaceID: owner.workspaceID, workspace: nil, origin: .shared)
            defer { admission.finishTurn(turn) }
            var args: [String: Value] = ["message": .string("background")]
            if includeChatID { args["chat_id"] = .string(chatID.uuidString) }
            let result = try await control.start(args: args, caller: caller, invocationID: UUID()) {
                if includeChatID { XCTFail("The pre-preparation foreground-turn fence must fire first") }
                return .init(isGrouped: false, existingGroup: nil, singleChatID: chatID, historyIsOpen: { true }) { _ in
                    XCTFail("Busy foreground work must never dispatch a background lane")
                }
            }
            XCTAssertEqual(result.objectValue?["status"], .string("busy"), "includeChatID=\(includeChatID)")
            let foreignOwner = Registry.Owner(workspaceID: owner.workspaceID, binding: .init(tabID: owner.binding.tabID, sessionID: UUID()))
            let foreignCaller = OracleBackgroundCaller(owner: foreignOwner, runID: caller.runID, validate: { true }, bindingIsCurrent: { true }, admitsStart: { true }, installStopOwner: { true }, settled: {})
            do {
                _ = try await control.start(args: ["chat_id": .string(chatID.uuidString)], caller: foreignCaller, invocationID: UUID()) {
                    throw ChatToolError.invalidParams("Foreign conversation")
                }
                XCTFail("A foreign owner must not get the foreground chat's busy state")
            } catch let error as ChatToolError {
                XCTAssertEqual(error.message, "Foreign conversation")
            }
        }
    }

    func testNetworkPublicationGatesProviderDispatch() async throws {
        let registry = Registry()
        let owner = Registry.Owner(workspaceID: UUID(), binding: .init(tabID: UUID(), sessionID: UUID()))
        for publish in [false, true] {
            let publication = MCPToolPublicationHandoff()
            let handle = Registry.SingleHandle(chatID: UUID(), turnID: UUID())
            var dispatched = false
            var drainedSaves = false
            let reference = try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }, publication: .init(publication) { try $0() }) { @MainActor job in
                try job.reserveSingle(handle, mode: "chat") { @MainActor in drainedSaves = true }
                try await job.preparedSingle()
                dispatched = true
                job.recordSingleOutcome(.completed("answer", saved: true))
            }
            XCTAssertFalse(dispatched)
            XCTAssertNil(registry.singleSnapshot(handle, owner: owner))
            if publish {
                try await publication.publish()
                try await registry.join(owner: owner, reference: reference)
            } else {
                publication.abort()
                do {
                    try await publication.publish()
                    XCTFail("An aborted installed handoff must not publish a success receipt")
                } catch is CancellationError {}
                try? await registry.join(owner: owner, reference: reference)
            }
            XCTAssertEqual(dispatched, publish)
            XCTAssertEqual(drainedSaves, publish, "Unpublished work does not own earlier writes")
            XCTAssertNil(registry.singleReservation(chatID: handle.chatID))
        }
    }

    func testChatStopCancelsOnlyTheReservationSelectedAtClick() async throws {
        let registry = Registry()
        let owner = Registry.Owner(workspaceID: UUID(), binding: .init(tabID: UUID(), sessionID: UUID()))
        let first = Registry.SingleHandle(chatID: UUID(), turnID: UUID())
        let other = Registry.SingleHandle(chatID: UUID(), turnID: UUID())
        let successor = Registry.SingleHandle(chatID: first.chatID, turnID: UUID())
        let (firstWork, finishFirst) = AsyncStream<Void>.makeStream()
        let (otherWork, finishOther) = AsyncStream<Void>.makeStream()
        let (successorWork, finishSuccessor) = AsyncStream<Void>.makeStream()
        defer {
            finishFirst.finish()
            finishOther.finish()
            finishSuccessor.finish()
        }
        func start(_ handle: Registry.SingleHandle, work: AsyncStream<Void>) async throws -> Registry.Reference {
            try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { job in
                try job.reserveSingle(handle, mode: "chat")
                try await job.preparedSingle()
                for await _ in work {}
                job.recordSingleOutcome(job.isCancellationRequested ? .cancelled : .failed)
            }
        }
        let selected = try await start(first, work: firstWork)
        let otherReference = try await start(other, work: otherWork)
        XCTAssertTrue(registry.cancelSingle(chatID: first.chatID))
        try await registry.join(owner: owner, reference: selected)
        let replacement = try await start(successor, work: successorWork)
        XCTAssertEqual(registry.singleSnapshot(other, owner: owner)?.phase, .running)
        XCTAssertEqual(registry.singleSnapshot(successor, owner: owner)?.phase, .running)
        XCTAssertFalse(try registry.cancel(owner: owner, reference: selected))
        finishOther.finish()
        finishSuccessor.finish()
        try await registry.join(owner: owner, reference: otherReference)
        try await registry.join(owner: owner, reference: replacement)
    }

    func testRefusedHandoffReleasesReservationWithoutDispatch() async {
        let registry = Registry()
        let owner = Registry.Owner(workspaceID: UUID(), binding: .init(tabID: UUID(), sessionID: UUID()))
        let handle = Registry.SingleHandle(chatID: UUID(), turnID: UUID())
        var checks = 0
        do {
            _ = try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: {
                checks += 1
                return checks == 1
            }) { job in
                try job.reserveSingle(handle, mode: "chat")
                try await job.preparedSingle()
                XCTFail("A refused handoff must not dispatch")
            }
            XCTFail("Expected cancelled handoff")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertNil(registry.singleReservation(chatID: handle.chatID))
        XCTAssertNil(registry.singleSnapshot(handle, owner: owner))
    }

    @MainActor
    func testPagedCollectNeverImpliesEOFOnRevocationInterruptionOrEvictionAndSupportsUnverifiedRecovery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StandaloneOraclePagingTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 42, mode: .standalone, createdAt: Date())
        let persistence = DomainPersistenceCoordinator(
            configuration: DomainRuntimeConfiguration(
                mode: .standalone, profileIdentifier: "standalone-paging-tests", storageDirectory: root,
                eventDirectory: root.appendingPathComponent("Events"), temporaryDirectory: root.appendingPathComponent("Temporary"), externalReloadInterval: nil
            ), identity: identity
        )
        let store = DomainOracleConversationStore(persistence: persistence, identity: identity)
        let owner = Registry.Owner(workspaceID: UUID(), binding: .init(tabID: UUID(), sessionID: UUID()))
        let runID = UUID()
        let chatID = UUID()
        let turnID = OracleBackgroundContract.makeStandaloneTurnID()
        let handle = Registry.SingleHandle(chatID: chatID, turnID: turnID)
        let answerText = "Alpha-0123456789-Beta-0123456789-Gamma"

        var callerCurrent = true
        var recoveryResult: ChatDataService.StandaloneRecovery = .notFound
        let control = OracleBackgroundControl(
            store: store,
            projectionMatches: { _, _, _ in true },
            querySnapshot: { _, _ in .init(outcome: nil, finalized: false, text: nil) },
            recoverStandalone: { _, _ in recoveryResult }
        )
        let caller = OracleBackgroundCaller(
            owner: owner, runID: runID,
            validate: { callerCurrent }, bindingIsCurrent: { callerCurrent },
            admitsStart: { callerCurrent }, installStopOwner: { true }, settled: {}
        )

        let registry = OracleBackgroundInvocationRegistry.shared
        let ref = try await registry.start(owner: owner, runID: runID, invocationID: UUID(), admissionIsCurrent: { true }) { job in
            try job.reserveSingle(handle, mode: "chat")
            try await job.preparedSingle()
            job.recordSingleOutcome(.completed(answerText, saved: false))
        }
        try await registry.join(owner: owner, reference: ref)
        defer {
            Task {
                await registry.close(owner).value
                try? registry.remove(owner)
            }
        }

        // Page 1 of retained unsaved answer with max_bytes=12
        let page1 = try await control.executeBackgroundOracleControl(args: [
            "op": .string("collect"),
            "chat_id": .string(chatID.uuidString),
            "oracle_turn_id": .string(turnID.uuidString),
            "page": .object(["offset": .int(0), "max_bytes": .int(12)])
        ], caller: caller, cancel: false)
        XCTAssertEqual(page1.objectValue?["text"]?.stringValue, "Alpha-012345")
        XCTAssertEqual(page1.objectValue?["answer_ready"], .bool(true))
        XCTAssertEqual(page1.objectValue?["page"]?.objectValue?["source"]?.stringValue, "answer")
        let nextArgs = try XCTUnwrap(page1.objectValue?["next_action"]?.objectValue?["arguments"]?.objectValue)

        // (a) Revoke caller -> paged failure omits page, text, and next_action (never null / never bare collect)
        callerCurrent = false
        let revoked = try await control.executeBackgroundOracleControl(args: nextArgs, caller: caller, cancel: false)
        XCTAssertEqual(revoked.objectValue?["status"]?.stringValue, "refused")
        XCTAssertEqual(revoked.objectValue?["code"]?.stringValue, "oracle_background_unsupported")
        XCTAssertNil(revoked.objectValue?["page"])
        XCTAssertNil(revoked.objectValue?["text"])
        XCTAssertNil(revoked.objectValue?["next_action"])
        callerCurrent = true

        // (b) Evict unsaved result & simulate interrupted recovery -> both slice and discovery omit page, text, next_action
        await registry.close(owner).value
        try registry.remove(owner)
        recoveryResult = .interrupted
        let interrupted = try await control.executeBackgroundOracleControl(args: nextArgs, caller: caller, cancel: false)
        XCTAssertEqual(interrupted.objectValue?["status"]?.stringValue, "interrupted")
        XCTAssertEqual(interrupted.objectValue?["code"]?.stringValue, "oracle_background_interrupted")
        XCTAssertNil(interrupted.objectValue?["page"])
        XCTAssertNil(interrupted.objectValue?["text"])
        XCTAssertNil(interrupted.objectValue?["next_action"])

        let interruptedDiscover = try await control.executeBackgroundOracleControl(args: [
            "op": .string("collect"),
            "chat_id": .string(chatID.uuidString),
            "oracle_turn_id": .string(turnID.uuidString),
            "page": .object([:])
        ], caller: caller, cancel: false)
        XCTAssertEqual(interruptedDiscover.objectValue?["status"]?.stringValue, "interrupted")
        XCTAssertEqual(interruptedDiscover.objectValue?["code"]?.stringValue, "oracle_background_interrupted")
        XCTAssertNil(interruptedDiscover.objectValue?["page"])
        XCTAssertNil(interruptedDiscover.objectValue?["text"])
        XCTAssertNil(interruptedDiscover.objectValue?["next_action"])

        // (c) Simulate restart recovery with saved_text -> old "answer" pin fails closed (changed evidence!)
        recoveryResult = .saved(answerText)
        do {
            _ = try await control.executeBackgroundOracleControl(args: nextArgs, caller: caller, cancel: false)
            XCTFail("Expected old retained-answer pin to fail when only unverified saved_text remains")
        } catch let error as MCPError {
            XCTAssertTrue(error.localizedDescription.contains("changed") || error.localizedDescription.contains("discovery"))
        }

        // Fresh page:{} discovers unverified saved_text (answer_ready: false) and replays to exact EOF
        let rediscovered = try await control.executeBackgroundOracleControl(args: [
            "op": .string("collect"),
            "chat_id": .string(chatID.uuidString),
            "oracle_turn_id": .string(turnID.uuidString),
            "page": .object([:])
        ], caller: caller, cancel: false)
        XCTAssertEqual(rediscovered.objectValue?["answer_ready"], .bool(false))
        XCTAssertEqual(rediscovered.objectValue?["next_action"], .null)
        let savedActionArgs = try XCTUnwrap(
            rediscovered.objectValue?["page"]?.objectValue?["actions"]?.arrayValue?.first?
                .objectValue?["next_action"]?.objectValue?["arguments"]?.objectValue
        )
        let savedPage = try await control.executeBackgroundOracleControl(args: savedActionArgs, caller: caller, cancel: false)
        XCTAssertEqual(savedPage.objectValue?["text"]?.stringValue, answerText)
        XCTAssertEqual(savedPage.objectValue?["answer_ready"], .bool(false))
        XCTAssertEqual(savedPage.objectValue?["page"]?.objectValue?["source"]?.stringValue, "saved_text")
        XCTAssertEqual(savedPage.objectValue?["next_action"], .null)
    }

    @MainActor
    func testAppHistoryReadLogPinsStandaloneAndTwoLaneGroupWithPartialAndRejectsTampering() async throws {
        let storageRoot = FileManager.default.temporaryDirectory.appendingPathComponent("OracleHistoryPaging-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storageRoot) }
        let workspaceDir = storageRoot.appendingPathComponent("Workspaces", isDirectory: true)
        let oracleDir = storageRoot.appendingPathComponent("OracleDomain", isDirectory: true)
        let identity = DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 42, mode: .standalone, createdAt: Date())
        let persistence = DomainPersistenceCoordinator(
            configuration: DomainRuntimeConfiguration(
                mode: .standalone, profileIdentifier: "history-paging-tests", storageDirectory: oracleDir,
                eventDirectory: oracleDir.appendingPathComponent("Events"), temporaryDirectory: oracleDir.appendingPathComponent("Temporary"), externalReloadInterval: nil
            ), identity: identity
        )
        let store = DomainOracleConversationStore(persistence: persistence, identity: identity)
        let workspace = WorkspaceModel(name: "PagingWS", repoPaths: [storageRoot.path])
        let tabID = UUID()
        let sessionID = UUID()
        let runID = UUID()
        let chatData = ChatDataService(workspaceStorageDirectory: workspaceDir)
        let history = OracleConversationHistory(workspace: workspace, data: chatData, tabID: tabID, sessionID: sessionID, runID: runID)

        // 1. Standalone chat with user + assistant rows and a duplicate-UUID row
        let userID = UUID()
        let assistantID = UUID()
        let dupID = UUID()
        var standalone = ChatSession(
            workspaceID: workspace.id,
            composeTabID: tabID,
            agentModeSessionID: sessionID,
            agentModeRunID: runID,
            name: "Standalone",
            messages: [
                StoredMessage(id: userID, isUser: true, rawText: "  User prompt  ", timestamp: Date(timeIntervalSince1970: 10), sequenceIndex: 0),
                StoredMessage(id: assistantID, isUser: false, rawText: "  Alpha beta gamma  ", timestamp: Date(timeIntervalSince1970: 20), sequenceIndex: 1),
                StoredMessage(id: dupID, isUser: true, rawText: "dup-user", timestamp: Date(timeIntervalSince1970: 30), sequenceIndex: 2),
                StoredMessage(id: dupID, isUser: false, rawText: "dup-assistant", timestamp: Date(timeIntervalSince1970: 31), sequenceIndex: 3)
            ]
        )
        standalone = try await chatData.saveOracleSession(standalone, for: workspace, requireCurrent: {})

        let discovered = try await history.readLog(args: ["chat_id": .string(standalone.shortID), "include_user": .bool(true), "page": .object([:])], store: store)
        let actions = try XCTUnwrap(discovered["page"]?.objectValue?["actions"]?.arrayValue)
        XCTAssertEqual(actions.count, 2, "Duplicate-UUID rows must be excluded from discovery")
        let userCallArgs = try XCTUnwrap(actions[0].objectValue?["next_action"]?.objectValue?["arguments"]?.objectValue)
        let assistantCallArgs = try XCTUnwrap(actions[1].objectValue?["next_action"]?.objectValue?["arguments"]?.objectValue)

        // User row requires include_user: true on every call
        var missingOptIn = userCallArgs
        missingOptIn.removeValue(forKey: "include_user")
        do {
            _ = try await history.readLog(args: missingOptIn, store: store)
            XCTFail("Expected user row without include_user=true to fail")
        } catch {}
        let userSlice = try await history.readLog(args: userCallArgs, store: store)
        XCTAssertEqual(userSlice["text"]?.stringValue, "User prompt")

        // Equal-size edit invalidates assistant pin
        let assistantSlice = try await history.readLog(args: assistantCallArgs, store: store)
        XCTAssertEqual(assistantSlice["text"]?.stringValue, "Alpha beta gamma")
        var edited = standalone
        edited.messages[1] = StoredMessage(id: assistantID, isUser: false, rawText: "  Alpha BETA gamma  ", timestamp: Date(timeIntervalSince1970: 20), sequenceIndex: 1)
        _ = try await chatData.saveOracleSession(edited, for: workspace, requireCurrent: {})
        do {
            _ = try await history.readLog(args: assistantCallArgs, store: store)
            XCTFail("Expected equal-size edit to invalidate locator")
        } catch {}

        // Wrong run cannot read standalone pin
        let otherRunHistory = OracleConversationHistory(workspace: workspace, data: chatData, tabID: tabID, sessionID: sessionID, runID: UUID())
        do {
            _ = try await otherRunHistory.readLog(args: userCallArgs, store: store)
            XCTFail("Expected different run to be refused")
        } catch {}

        // 2. Two-lane group with completed lane-1 row and a later failed partial without a row
        let owner = try OracleConversationOwner.appTab(workspaceID: workspace.id, tabID: tabID)
        let models = try [OracleModelReference(providerID: "openai", modelID: "m0"), OracleModelReference(providerID: "openai", modelID: "m1")]
        let roster = try OracleRoster(primary: models[0], additional: [models[1]])
        let groupDesc = try OracleGroupDescriptor(size: 2)
        let lane1ReplyID = UUID()
        var proj0 = ChatSession(
            workspaceID: workspace.id, composeTabID: tabID, agentModeSessionID: sessionID, agentModeRunID: runID,
            oracleGroupID: groupDesc.id.rawValue, oracleLaneIndex: 0, oracleGroupSize: 2, oracleModelRaw: "m0",
            name: "Group", messages: []
        )
        var proj1 = ChatSession(
            workspaceID: workspace.id, composeTabID: tabID, agentModeSessionID: sessionID, agentModeRunID: runID,
            oracleGroupID: groupDesc.id.rawValue, oracleLaneIndex: 1, oracleGroupSize: 2, oracleModelRaw: "m1",
            name: "Group · Oracle 2",
            messages: [StoredMessage(id: lane1ReplyID, isUser: false, rawText: "Lane 1 completed row", timestamp: Date(timeIntervalSince1970: 100), sequenceIndex: 0)]
        )
        proj0 = try await chatData.saveOracleSession(proj0, for: workspace, requireCurrent: {})
        proj1 = try await chatData.saveOracleSession(proj1, for: workspace, requireCurrent: {})
        let members = try [
            OracleGroupMember(laneID: OracleLaneID(index: 0), memberID: .init(rawValue: proj0.id), publicChatID: proj0.shortID, model: models[0]),
            OracleGroupMember(laneID: OracleLaneID(index: 1), memberID: .init(rawValue: proj1.id), publicChatID: proj1.shortID, model: models[1])
        ]
        let turn1 = try OracleTurnRecord(
            input: OracleInput(mode: .chat, userMessage: "Q1"), state: .terminal,
            startedAt: Date(timeIntervalSince1970: 95), finishedAt: Date(timeIntervalSince1970: 100),
            status: .completed, warnings: [],
            results: [
                OracleLaneResult(laneIndex: 0, chatID: proj0.shortID, providerID: "openai", modelID: "m0", status: .completed, response: "Lane 0 ok"),
                OracleLaneResult(laneIndex: 1, chatID: proj1.shortID, providerID: "openai", modelID: "m1", status: .completed, response: "Lane 1 completed row", assistantReplyID: lane1ReplyID)
            ]
        )
        let turn2 = try OracleTurnRecord(
            input: OracleInput(mode: .chat, userMessage: "Q2"), state: .terminal,
            startedAt: Date(timeIntervalSince1970: 195), finishedAt: Date(timeIntervalSince1970: 200),
            status: .partialFailure, warnings: [],
            results: [
                OracleLaneResult(laneIndex: 0, chatID: proj0.shortID, providerID: "openai", modelID: "m0", status: .completed, response: "Lane 0 turn 2"),
                OracleLaneResult(laneIndex: 1, chatID: proj1.shortID, providerID: "openai", modelID: "m1", status: .failed, error: OracleLaneError(code: "timeout", message: "timed out", partialResponse: "  Partial without row  "))
            ]
        )
        let prepDoc = try OracleGroupDocument(
            group: groupDesc, owner: owner, name: "Group", revision: 1,
            createdAt: Date(timeIntervalSince1970: 90), updatedAt: Date(timeIntervalSince1970: 90),
            roster: roster, members: members,
            turns: [OracleTurnRecord(id: turn1.id, input: turn1.input, state: .prepared, startedAt: turn1.startedAt)]
        )
        try await store.create(prepDoc)
        let termDoc1 = try OracleGroupDocument(
            group: groupDesc, owner: owner, name: "Group", revision: 2,
            createdAt: prepDoc.createdAt, updatedAt: Date(timeIntervalSince1970: 100),
            roster: roster, members: members, turns: [turn1]
        )
        try await store.save(termDoc1, expectedRevision: 1)
        let prepDoc2 = try OracleGroupDocument(
            group: groupDesc, owner: owner, name: "Group", revision: 3,
            createdAt: prepDoc.createdAt, updatedAt: Date(timeIntervalSince1970: 195),
            roster: roster, members: members,
            turns: [turn1, OracleTurnRecord(id: turn2.id, input: turn2.input, state: .prepared, startedAt: turn2.startedAt)]
        )
        try await store.save(prepDoc2, expectedRevision: 2)
        let termDoc2 = try OracleGroupDocument(
            group: groupDesc, owner: owner, name: "Group", revision: 4,
            createdAt: prepDoc.createdAt, updatedAt: Date(timeIntervalSince1970: 200),
            roster: roster, members: members, turns: [turn1, turn2]
        )
        try await store.save(termDoc2, expectedRevision: 3)

        let groupDiscover = try await history.readLog(args: ["chat_id": .string(proj1.shortID), "page": .object([:])], store: store)
        let groupActions = try XCTUnwrap(groupDiscover["page"]?.objectValue?["actions"]?.arrayValue)
        XCTAssertEqual(groupActions.count, 2, "Linked completed row collapses; later partial without row appears")
        let rowActionArgs = try XCTUnwrap(groupActions[0].objectValue?["next_action"]?.objectValue?["arguments"]?.objectValue)
        let partialActionArgs = try XCTUnwrap(groupActions[1].objectValue?["next_action"]?.objectValue?["arguments"]?.objectValue)
        XCTAssertEqual(rowActionArgs["chat_id"]?.stringValue, proj1.shortID, "Group actions must use public chat_id, never memberID")
        XCTAssertEqual(partialActionArgs["chat_id"]?.stringValue, proj1.shortID)

        let replayedRow = try await history.readLog(args: rowActionArgs, store: store)
        XCTAssertEqual(replayedRow["text"]?.stringValue, "Lane 1 completed row")
        XCTAssertEqual(replayedRow["next_action"], .null)
        XCTAssertNil(replayedRow["oracle_turn_id"], "Foreground pages must never emit top-level oracle_turn_id")

        let replayedPartial = try await history.readLog(args: partialActionArgs, store: store)
        XCTAssertEqual(replayedPartial["text"]?.stringValue, "  Partial without row  ")
        XCTAssertEqual(replayedPartial["partial"], .bool(true))
        XCTAssertEqual(replayedPartial["page"]?.objectValue?["source"]?.stringValue, "partial_response")
        XCTAssertEqual(replayedPartial["page"]?.objectValue?["outcome"]?.stringValue, "failed")
        XCTAssertNil(replayedPartial["oracle_turn_id"])
    }

    @MainActor
    func testGroupPagingPreservesCanonicalUnicodeByteDifferencesAndSendActionsUseCanonicalTurnPins() async throws {
        let storageRoot = FileManager.default.temporaryDirectory.appendingPathComponent("OracleUnicodePaging-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storageRoot) }
        let workspaceDir = storageRoot.appendingPathComponent("Workspaces", isDirectory: true)
        let oracleDir = storageRoot.appendingPathComponent("OracleDomain", isDirectory: true)
        let identity = DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 43, mode: .standalone, createdAt: Date())
        let persistence = DomainPersistenceCoordinator(
            configuration: DomainRuntimeConfiguration(
                mode: .standalone, profileIdentifier: "unicode-paging-tests", storageDirectory: oracleDir,
                eventDirectory: oracleDir.appendingPathComponent("Events"), temporaryDirectory: oracleDir.appendingPathComponent("Temporary"), externalReloadInterval: nil
            ), identity: identity
        )
        let store = DomainOracleConversationStore(persistence: persistence, identity: identity)
        let workspace = WorkspaceModel(name: "UnicodeWS", repoPaths: [storageRoot.path])
        let tabID = UUID()
        let sessionID = UUID()
        let runID = UUID()
        let chatData = ChatDataService(workspaceStorageDirectory: workspaceDir)
        let history = OracleConversationHistory(workspace: workspace, data: chatData, tabID: tabID, sessionID: sessionID, runID: runID)

        let composed = "caf\u{00E9}" // 5 UTF-8 bytes
        let decomposed = "cafe\u{0301}" // 6 UTF-8 bytes (Swift String == true, UTF-8 bytes differ)
        XCTAssertEqual(composed, decomposed)
        XCTAssertFalse(composed.utf8.elementsEqual(decomposed.utf8))

        let owner = try OracleConversationOwner.appTab(workspaceID: workspace.id, tabID: tabID)
        let models = try [OracleModelReference(providerID: "openai", modelID: "m0"), OracleModelReference(providerID: "openai", modelID: "m1")]
        let roster = try OracleRoster(primary: models[0], additional: [models[1]])
        let groupDesc = try OracleGroupDescriptor(size: 2)
        let replyID = UUID()
        var proj0 = ChatSession(
            workspaceID: workspace.id, composeTabID: tabID, agentModeSessionID: sessionID, agentModeRunID: runID,
            oracleGroupID: groupDesc.id.rawValue, oracleLaneIndex: 0, oracleGroupSize: 2, oracleModelRaw: "m0",
            name: "Group", messages: []
        )
        var proj1 = ChatSession(
            workspaceID: workspace.id, composeTabID: tabID, agentModeSessionID: sessionID, agentModeRunID: runID,
            oracleGroupID: groupDesc.id.rawValue, oracleLaneIndex: 1, oracleGroupSize: 2, oracleModelRaw: "m1",
            name: "Group · Oracle 2",
            messages: [StoredMessage(id: replyID, isUser: false, rawText: composed, timestamp: Date(timeIntervalSince1970: 100), sequenceIndex: 0)]
        )
        proj0 = try await chatData.saveOracleSession(proj0, for: workspace, requireCurrent: {})
        proj1 = try await chatData.saveOracleSession(proj1, for: workspace, requireCurrent: {})
        let members = try [
            OracleGroupMember(laneID: OracleLaneID(index: 0), memberID: .init(rawValue: proj0.id), publicChatID: proj0.shortID, model: models[0]),
            OracleGroupMember(laneID: OracleLaneID(index: 1), memberID: .init(rawValue: proj1.id), publicChatID: proj1.shortID, model: models[1])
        ]
        let turn = try OracleTurnRecord(
            input: OracleInput(mode: .chat, userMessage: "Q"), state: .terminal,
            startedAt: Date(timeIntervalSince1970: 95), finishedAt: Date(timeIntervalSince1970: 100),
            status: .completed, warnings: [],
            results: [
                OracleLaneResult(laneIndex: 0, chatID: proj0.shortID, providerID: "openai", modelID: "m0", status: .completed, response: "Lane 0"),
                OracleLaneResult(laneIndex: 1, chatID: proj1.shortID, providerID: "openai", modelID: "m1", status: .completed, response: decomposed, assistantReplyID: replyID)
            ]
        )
        let prepDoc = try OracleGroupDocument(
            group: groupDesc, owner: owner, name: "Group", revision: 1,
            createdAt: Date(timeIntervalSince1970: 90), updatedAt: Date(timeIntervalSince1970: 90),
            roster: roster, members: members,
            turns: [OracleTurnRecord(id: turn.id, input: turn.input, state: .prepared, startedAt: turn.startedAt)]
        )
        try await store.create(prepDoc)
        let termDoc = try OracleGroupDocument(
            group: groupDesc, owner: owner, name: "Group", revision: 2,
            createdAt: prepDoc.createdAt, updatedAt: Date(timeIntervalSince1970: 100),
            roster: roster, members: members, turns: [turn]
        )
        try await store.save(termDoc, expectedRevision: 1)

        // Canonical-equivalent but UTF-8-byte-different row and canonical response must NOT collapse.
        let discovered = try await history.readLog(args: ["chat_id": .string(proj1.shortID), "page": .object([:])], store: store)
        let actions = try XCTUnwrap(discovered["page"]?.objectValue?["actions"]?.arrayValue)
        XCTAssertEqual(actions.count, 2, "NFC row and NFD canonical response have distinct UTF-8 bytes and must not collapse")
        var byteSets: [[UInt8]] = []
        for action in actions {
            let args = try XCTUnwrap(action.objectValue?["next_action"]?.objectValue?["arguments"]?.objectValue)
            let page = try await history.readLog(args: args, store: store)
            let text = try XCTUnwrap(page["text"]?.stringValue)
            byteSets.append(Array(text.utf8))
        }
        XCTAssertTrue(byteSets.contains(Array(composed.utf8)))
        XCTAssertTrue(byteSets.contains(Array(decomposed.utf8)))

        // Send-time foreground group actions emit canonical turn pins that replay exact canonical bytes even when projection bytes differ.
        let sendActions = await OracleConversationHistory.buildForegroundGroupActions(document: termDoc)
        XCTAssertEqual(sendActions.count, 2)
        let lane1SendAction = sendActions[1]
        XCTAssertEqual(lane1SendAction.objectValue?["source"]?.stringValue, "response")
        let lane1Args = try XCTUnwrap(lane1SendAction.objectValue?["next_action"]?.objectValue?["arguments"]?.objectValue)
        let replayedCanonical = try await history.readLog(args: lane1Args, store: store)
        let replayedText = try XCTUnwrap(replayedCanonical["text"]?.stringValue)
        XCTAssertEqual(Array(replayedText.utf8), Array(decomposed.utf8))

        // Legacy group read still runs final revalidate even when optional group snapshot is absent.
        let emptyStore = DomainOracleConversationStore(
            persistence: DomainPersistenceCoordinator(
                configuration: DomainRuntimeConfiguration(
                    mode: .standalone, profileIdentifier: "empty-oracle", storageDirectory: storageRoot.appendingPathComponent("EmptyOracle"),
                    eventDirectory: storageRoot.appendingPathComponent("EmptyEvents"), temporaryDirectory: storageRoot.appendingPathComponent("EmptyTemp"), externalReloadInterval: nil
                ), identity: identity
            ), identity: identity
        )
        var revalidationCalls = 0
        _ = try await history.readLog(
            args: ["chat_id": .string(proj1.shortID)],
            store: emptyStore,
            revalidate: { revalidationCalls += 1 }
        )
        XCTAssertEqual(revalidationCalls, 2, "Legacy group read must still revalidate after optional group snapshot failure")
    }

    @MainActor
    func testGroupCollectDiscoveryOmitsModelIDAndInterruptedDiscoveryOmitsPageAndNextAction() async throws {
        let storageRoot = FileManager.default.temporaryDirectory.appendingPathComponent("OracleCollectDiscovery-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storageRoot) }
        let oracleDir = storageRoot.appendingPathComponent("OracleDomain", isDirectory: true)
        let identity = DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 44, mode: .standalone, createdAt: Date())
        let persistence = DomainPersistenceCoordinator(
            configuration: DomainRuntimeConfiguration(
                mode: .standalone, profileIdentifier: "collect-discovery-tests", storageDirectory: oracleDir,
                eventDirectory: oracleDir.appendingPathComponent("Events"), temporaryDirectory: oracleDir.appendingPathComponent("Temporary"), externalReloadInterval: nil
            ), identity: identity
        )
        let store = DomainOracleConversationStore(persistence: persistence, identity: identity)
        let workspaceID = UUID()
        let tabID = UUID()
        let sessionID = UUID()
        let runID = UUID()
        let owner = try OracleConversationOwner.appTab(workspaceID: workspaceID, tabID: tabID)
        let bgOwner = OracleBackgroundInvocationRegistry.Owner(
            workspaceID: workspaceID,
            binding: .init(tabID: tabID, sessionID: sessionID)
        )
        let caller = OracleBackgroundCaller(
            owner: bgOwner,
            runID: runID,
            validate: { true },
            bindingIsCurrent: { true },
            admitsStart: { true },
            installStopOwner: { true },
            settled: {}
        )
        let control = OracleBackgroundControl(
            store: store,
            projectionMatches: { _, _, _ in true },
            querySnapshot: { _, _ in .init(outcome: nil, finalized: false, text: nil) },
            recoverStandalone: { _, _ in .notFound }
        )

        let provenance = OracleBackgroundExecution(
            agentSessionID: sessionID,
            agentRunID: runID,
            invocationID: UUID()
        )
        let longModelID = String(repeating: "m\"\\", count: 25)
        let models = try [
            OracleModelReference(providerID: "openai", modelID: longModelID),
            OracleModelReference(providerID: "openai", modelID: longModelID)
        ]
        let roster = try OracleRoster(primary: models[0], additional: [models[1]])
        let groupDesc = try OracleGroupDescriptor(size: 2)
        let members = try [
            OracleGroupMember(laneID: OracleLaneID(index: 0), memberID: .init(rawValue: UUID()), publicChatID: "pub-0", model: models[0]),
            OracleGroupMember(laneID: OracleLaneID(index: 1), memberID: .init(rawValue: UUID()), publicChatID: "pub-1", model: models[1])
        ]
        let terminalTurn = try OracleTurnRecord(
            input: OracleInput(mode: .chat, userMessage: "Q1"), state: .terminal,
            startedAt: Date(timeIntervalSince1970: 95), finishedAt: Date(timeIntervalSince1970: 100),
            status: .completed, warnings: [],
            results: [
                OracleLaneResult(laneIndex: 0, chatID: "pub-0", providerID: "openai", modelID: longModelID, status: .completed, response: "Lane 0 answer"),
                OracleLaneResult(laneIndex: 1, chatID: "pub-1", providerID: "openai", modelID: longModelID, status: .completed, response: "Lane 1 answer")
            ],
            backgroundExecution: provenance
        )
        let interruptedTurn = try OracleTurnRecord(
            input: OracleInput(mode: .chat, userMessage: "Q2"), state: .prepared,
            startedAt: Date(timeIntervalSince1970: 150),
            backgroundExecution: OracleBackgroundExecution(
                agentSessionID: sessionID,
                agentRunID: runID,
                invocationID: UUID()
            )
        )
        let doc1 = try OracleGroupDocument(
            group: groupDesc, owner: owner, name: "Group", revision: 1,
            createdAt: Date(timeIntervalSince1970: 90), updatedAt: Date(timeIntervalSince1970: 90),
            roster: roster, members: members,
            turns: [OracleTurnRecord(id: terminalTurn.id, input: terminalTurn.input, state: .prepared, startedAt: terminalTurn.startedAt, backgroundExecution: provenance)]
        )
        try await store.create(doc1)
        let doc2 = try OracleGroupDocument(
            group: groupDesc, owner: owner, name: "Group", revision: 2,
            createdAt: doc1.createdAt, updatedAt: Date(timeIntervalSince1970: 100),
            roster: roster, members: members,
            turns: [terminalTurn]
        )
        try await store.save(doc2, expectedRevision: 1)
        let doc3 = try OracleGroupDocument(
            group: groupDesc, owner: owner, name: "Group", revision: 3,
            createdAt: doc1.createdAt, updatedAt: Date(timeIntervalSince1970: 150),
            roster: roster, members: members,
            turns: [terminalTurn, interruptedTurn]
        )
        try await store.save(doc3, expectedRevision: 2)

        // Terminal discovery succeeds with next_action: null, bounded size, and no free-form model_id.
        let discovered = try await control.executeBackgroundOracleControl(args: [
            "op": .string("collect"),
            "oracle_group_id": .string(groupDesc.id.rawValue.uuidString),
            "oracle_turn_id": .string(terminalTurn.id.rawValue.uuidString),
            "page": .object([:])
        ], caller: caller, cancel: false)
        XCTAssertEqual(discovered.objectValue?["next_action"], .null)
        let lanes = try XCTUnwrap(discovered.objectValue?["page"]?.objectValue?["lanes"]?.arrayValue)
        XCTAssertEqual(lanes.count, 2)
        for lane in lanes {
            XCTAssertNil(lane.objectValue?["model_id"], "Paged group discovery must omit free-form model_id labels")
        }
        let encoded = OracleLogPage.encodeCompactJSON(discovered)
        XCTAssertLessThanOrEqual(OracleLogPage.encodedJSONStringByteCount(encoded), OracleLogPage.maxEncodedJSONStringBytes)

        // Interrupted discovery returns an error envelope omitting page, text, and next_action.
        let interrupted = try await control.executeBackgroundOracleControl(args: [
            "op": .string("collect"),
            "oracle_group_id": .string(groupDesc.id.rawValue.uuidString),
            "oracle_turn_id": .string(interruptedTurn.id.rawValue.uuidString),
            "page": .object([:])
        ], caller: caller, cancel: false)
        XCTAssertEqual(interrupted.objectValue?["status"]?.stringValue, "interrupted")
        XCTAssertEqual(interrupted.objectValue?["code"]?.stringValue, "oracle_background_interrupted")
        XCTAssertNil(interrupted.objectValue?["page"])
        XCTAssertNil(interrupted.objectValue?["text"])
        XCTAssertNil(interrupted.objectValue?["next_action"])
    }
}
