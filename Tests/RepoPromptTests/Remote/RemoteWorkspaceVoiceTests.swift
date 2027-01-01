import Foundation
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptCodexProvider
import RepoPromptRemoteProtocol
import XCTest

@MainActor
final class RemoteWorkspaceVoiceTests: XCTestCase {
    func testVoiceReportsSavedConfigurationWhenSendingFails() async {
        let selection = RemoteAgentSelection(agentID: "codexExec", modelID: "gpt-6-astra")
        var sendAttempts = 0
        do {
            _ = try await WindowRemoteAgentControlService.configureThenSendVoiceInstruction {
                .init(commandID: UUID(), accepted: true, resolvedSelection: selection)
            } send: { configured in
                XCTAssertEqual(configured.agentID, selection.agentID)
                XCTAssertEqual(configured.modelID, selection.modelID)
                sendAttempts += 1
                throw RemoteAgentControlServiceError.commandRejected("Chat became busy")
            }
            XCTFail("The instruction failed to send")
        } catch let RemoteAgentControlServiceError.partialSuccess(message) {
            XCTAssertEqual(message, "The chat configuration was applied, but the instruction could not be sent. Check the chat before retrying.")
        } catch {
            XCTFail("Expected partial success, got \(error)")
        }
        XCTAssertEqual(sendAttempts, 1)
    }

    func testVoiceDoesNotSendOrReportSavedConfigurationWhenConfigurationFails() async {
        do {
            _ = try await WindowRemoteAgentControlService.configureThenSendVoiceInstruction {
                throw RemoteAgentControlServiceError.commandRejected("Model unavailable")
            } send: { _ in
                XCTFail("Sending requires a successful configuration")
                throw RemoteWorkspaceVoiceError.unavailable
            }
            XCTFail("Configuration failed")
        } catch let RemoteAgentControlServiceError.commandRejected(message) {
            XCTAssertEqual(message, "Model unavailable")
        } catch {
            XCTFail("Expected the configuration error, got \(error)")
        }
    }

    func testPickerKeepsOpenWorkspacesAndUsesANewWindowIfWelcomeIsOccupied() {
        let picker = RemoteWorkspacePresentationController.OpenSource.picker
        XCTAssertEqual(picker.destination(welcomeWindowID: nil, voiceWindowID: nil), .newWindow)
        XCTAssertEqual(picker.destination(welcomeWindowID: nil, voiceWindowID: 2), .newWindow)
        XCTAssertEqual(picker.destination(welcomeWindowID: 3, voiceWindowID: 2), .reuseWindow(3))
    }

    func testVoiceOnlyUsesItsOwnOrWelcomeWindow() {
        let voice = RemoteWorkspacePresentationController.OpenSource.voice
        XCTAssertEqual(voice.destination(welcomeWindowID: 3, voiceWindowID: 2), .reuseWindow(2))
        XCTAssertEqual(voice.destination(welcomeWindowID: 3, voiceWindowID: nil), .reuseWindow(3))
        XCTAssertEqual(voice.destination(welcomeWindowID: nil, voiceWindowID: nil), .needsPicker)
    }

    func testVoiceReadsAndMessagesRunningAndSavedChatsInItsOwnWorkspace() async throws {
        let workspaceID = UUID()
        let otherWorkspace = UUID()
        let runningID = UUID()
        let savedID = UUID()
        let foreignID = UUID()
        let now = Date()
        let saved = RemoteHistoryEntry(
            id: savedID, workspaceID: workspaceID.uuidString, sessionName: "Share sheet", lastActivityAt: now
        )
        let foreign = RemoteHistoryEntry(
            id: foreignID, workspaceID: otherWorkspace.uuidString, sessionName: "Other workspace", lastActivityAt: now
        )
        var reads: [UUID] = []
        var messages: [UUID] = []
        let access = RemoteWorkspaceVoiceAccess(
            workspaceID: workspaceID,
            name: "Garden Notes",
            isAuthorized: { true },
            liveSessions: {
                [
                    .init(sessionID: runningID, workspaceID: workspaceID.uuidString, sessionName: "Note search", runState: .working, isLive: true),
                    .init(sessionID: foreignID, workspaceID: otherWorkspace.uuidString, sessionName: "Other workspace", runState: .working, isLive: true)
                ]
            },
            history: { request in
                XCTAssertEqual(request.workspaceID, workspaceID)
                // Include a foreign entry to verify that the tool enforces the scope
                // even if the lower layer returns an incorrect history projection.
                return .init(entries: [saved, foreign], workspaceID: workspaceID)
            },
            transcript: { id, _ in
                reads.append(id)
                return .init(sessionID: id, items: [])
            },
            dispatch: { request, authorized in
                let id = try XCTUnwrap(request.sessionID)
                XCTAssertEqual(request.operation, .followUp)
                XCTAssertEqual(request.message, "Run the regression test.")
                XCTAssertTrue(authorized())
                messages.append(id)
                return .init(commandID: UUID(), accepted: true, workspaceID: workspaceID.uuidString, sessionID: id)
            }
        )
        let tools = RemoteWorkspaceVoiceChatTools(workspace: access, leaseIsValid: { true })
        let listing = try await tools.execute("list_chats", arguments: [:])
        XCTAssertTrue(listing.contains("Note search"))
        XCTAssertTrue(listing.contains("Share sheet"))
        XCTAssertFalse(listing.contains("Other workspace"))

        for id in [runningID, savedID] {
            _ = try await tools.execute("read_chat", arguments: ["chat_id": .string(id.uuidString)])
            _ = try await tools.execute("send_to_chat", arguments: [
                "chat_id": .string(id.uuidString), "message": .string("Run the regression test.")
            ])
        }
        for tool in ["read_chat", "send_to_chat"] {
            do {
                _ = try await tools.execute(tool, arguments: [
                    "chat_id": .string(foreignID.uuidString), "message": .string("Run the regression test.")
                ])
                XCTFail("A voice tool accepted a chat from a different workspace.")
            } catch RemoteWorkspaceVoiceError.unknownChat {
                // Expected.
            }
        }
        XCTAssertEqual(reads, [runningID, savedID])
        XCTAssertEqual(messages, [runningID, savedID])
    }

    func testGenericVoiceMessageCannotBypassTrustedReview() async throws {
        let workspace = UUID()
        let session = UUID()
        let access = RemoteWorkspaceVoiceAccess(
            workspaceID: workspace, name: "Workspace", isAuthorized: { true },
            liveSessions: {
                [.init(sessionID: session, workspaceID: workspace.uuidString, runState: .completed, isLive: true)]
            },
            history: { _ in .init(entries: [], workspaceID: workspace) },
            transcript: { id, _ in .init(sessionID: id, items: []) },
            dispatch: { request, _ in
                XCTFail("Generic follow-up reached dispatch for a review-only target.")
                return .init(commandID: request.commandID, accepted: true)
            }
        )
        let tools = RemoteWorkspaceVoiceChatTools(
            workspace: access, leaseIsValid: { true }, canFollowUp: { $0 != session }
        )
        do {
            _ = try await tools.execute("send_to_chat", arguments: [
                "chat_id": .string(session.uuidString), "message": .string("I approve.")
            ])
            XCTFail("Review-only requests cannot be answered through send_to_chat.")
        } catch RemoteWorkspaceVoiceError.trustedReviewRequired {}
    }

    func testVoiceStartsACodexChatWithTheCallersFirstInstruction() async throws {
        let workspaceID = UUID()
        let newChatID = UUID()
        var starts: [String] = []
        let access = RemoteWorkspaceVoiceAccess(
            workspaceID: workspaceID,
            name: "Garden Notes",
            isAuthorized: { true },
            liveSessions: { [] },
            history: { _ in
                XCTFail("Starting a chat should not search existing chats.")
                return .init(entries: [], workspaceID: workspaceID)
            },
            transcript: { id, _ in .init(sessionID: id, items: []) },
            dispatch: { request, authorized in
                XCTAssertNil(request.sessionID)
                XCTAssertEqual(request.operation, .startRun)
                XCTAssertEqual(request.modelID, "gpt-6-astra")
                XCTAssertEqual(request.reasoningEffort, "high")
                XCTAssertTrue(authorized())
                try starts.append(XCTUnwrap(request.message))
                return .init(
                    commandID: UUID(), accepted: true,
                    workspaceID: workspaceID.uuidString, sessionID: newChatID, runState: .working
                )
            }
        )
        var leaseIsValid = true
        let tools = RemoteWorkspaceVoiceChatTools(workspace: access, leaseIsValid: { leaseIsValid })
        let reply = try await tools.execute("start_chat", arguments: [
            "message": .string("  Review my changes.  "), "model_id": .string("gpt-6-astra"), "effort": .string("high")
        ])
        XCTAssertTrue(reply.contains(newChatID.uuidString))
        do {
            _ = try await tools.execute("start_chat", arguments: [:])
            XCTFail("A new chat needs a first instruction.")
        } catch RemoteWorkspaceVoiceError.invalidToolArguments {
            // Expected.
        }
        leaseIsValid = false
        do {
            _ = try await tools.execute("start_chat", arguments: ["message": .string("Review my changes.")])
            XCTFail("A closed voice call cannot start a chat.")
        } catch RemoteWorkspaceVoiceError.unavailable {
            // Expected.
        }
        XCTAssertEqual(starts, ["Review my changes."])
    }

    func testNewCallFromPairedPhoneReplacesItsPreviousCall() throws {
        let service = RemoteWorkspaceVoiceService()
        defer { service.invalidate() }
        let workspaceID = UUID()
        let oldID = UUID()
        let newID = UUID()
        let access = RemoteWorkspaceVoiceAccess(
            workspaceID: workspaceID, name: "Garden Notes", isAuthorized: { true },
            liveSessions: { [] },
            history: { _ in .init(entries: [], workspaceID: workspaceID) },
            transcript: { id, _ in .init(sessionID: id, items: []) },
            dispatch: { _, _ in throw RemoteWorkspaceVoiceError.unavailable }
        )
        func request(
            _ action: RemoteWorkspaceVoiceRequest.Action, id: UUID, peer: String = "paired-phone",
            openWorkspace: @escaping @MainActor () async throws -> RemoteWorkspaceVoiceAccess
        ) throws -> RemoteWorkspaceVoiceStatus {
            try service.handle(.init(
                action: action, callID: id, workspaceID: workspaceID,
                offerSDP: action == .start ? "v=0\r\n" : nil
            ), peerEndpointID: peer, isAuthorized: { true }) { _ in try await openWorkspace() }
        }
        func unexpectedWorkspaceOpen() throws -> RemoteWorkspaceVoiceAccess {
            XCTFail("This request must not open a workspace.")
            throw RemoteWorkspaceVoiceError.unavailable
        }

        XCTAssertEqual(try request(.start, id: oldID) { access }.phase, .connecting)
        XCTAssertThrowsError(try request(.start, id: newID, peer: "other-phone", openWorkspace: unexpectedWorkspaceOpen))
        XCTAssertEqual(try request(.start, id: newID) { access }.phase, .connecting)
        XCTAssertEqual(try request(.start, id: newID, openWorkspace: unexpectedWorkspaceOpen).phase, .connecting)

        for action: RemoteWorkspaceVoiceRequest.Action in [.status, .start, .end] {
            XCTAssertEqual(try request(action, id: oldID, openWorkspace: unexpectedWorkspaceOpen).phase, .ended)
        }
        XCTAssertEqual(try request(.status, id: newID, openWorkspace: unexpectedWorkspaceOpen).phase, .connecting)
    }

    func testDelayedStartForEndedCallNeverOpensCodex() throws {
        let service = RemoteWorkspaceVoiceService()
        let callID = UUID()
        let workspaceID = UUID()
        let end = try service.handle(.init(
            action: .end, callID: callID, workspaceID: workspaceID
        ), peerEndpointID: "paired-phone", isAuthorized: { true }) { _ in
            XCTFail("End must not open the workspace.")
            throw RemoteWorkspaceVoiceError.unavailable
        }
        let delayed = try service.handle(.init(
            action: .start, callID: callID, workspaceID: workspaceID, offerSDP: "v=0\r\n"
        ), peerEndpointID: "paired-phone", isAuthorized: { true }) { _ in
            XCTFail("A delayed start reopened an ended call.")
            throw RemoteWorkspaceVoiceError.unavailable
        }
        XCTAssertEqual(delayed, end)
    }

    func testStaleNoticeRejectionDoesNotClearNewerAssistantSpeech() {
        var input = RemoteWorkspaceVoiceInput()
        let now = ContinuousClock.now
        let oldNotice = input.beginNotice(at: now)
        input.voice(.assistantStarted, at: now)
        input.rejectNotice(oldNotice, at: now)
        XCTAssertNil(input.pauseDeadline(ready: true, toolBusy: false))

        let currentNotice = input.beginNotice(at: now)
        input.rejectNotice(currentNotice, at: now)
        XCTAssertNotNil(input.pauseDeadline(ready: true, toolBusy: false))
    }

    func testEndingCallRevokesAnInFlightWorkspaceOpen() async throws {
        let voice = RemoteWorkspaceVoiceService()
        let callID = UUID()
        let workspaceID = UUID()
        let (started, signal) = AsyncStream<Void>.makeStream()
        var authorize: (@MainActor () -> Bool)?
        var resumeOpen: CheckedContinuation<Void, Never>?
        _ = try voice.handle(.init(action: .start, callID: callID, workspaceID: workspaceID, offerSDP: "v=0\r\n"),
                             peerEndpointID: "phone", isAuthorized: { true }) { gate in
            authorize = gate
            await withCheckedContinuation { continuation in
                resumeOpen = continuation
                signal.yield(())
                signal.finish()
            }
            throw RemoteWorkspaceVoiceError.unavailable
        }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        defer { resumeOpen?.resume() }
        XCTAssertEqual(authorize?(), true)
        _ = try voice.handle(.init(action: .end, callID: callID, workspaceID: workspaceID),
                             peerEndpointID: "phone", isAuthorized: { true }) { _ in
            XCTFail("End must not open a workspace.")
            throw RemoteWorkspaceVoiceError.unavailable
        }
        XCTAssertEqual(authorize?(), false)
    }

    func testWorkspaceVoiceReportsOpeningAndSharesOneAsynchronousAttempt() async throws {
        let service = RemoteWorkspaceVoiceService()
        defer { service.invalidate() }
        let callID = UUID()
        let workspaceID = UUID()
        let start = RemoteWorkspaceVoiceRequest(
            action: .start, callID: callID, workspaceID: workspaceID, offerSDP: "v=0\r\n", voice: .juniper
        )
        var attempts = 0
        let opening = try service.handle(start, peerEndpointID: "paired-phone", isAuthorized: { true }) { _ in
            attempts += 1
            throw RemoteAgentControlServiceError.commandRejected("The workspace is still being restored.")
        }
        let duplicate = try service.handle(start, peerEndpointID: "paired-phone", isAuthorized: { true }) { _ in
            XCTFail("A repeated start must share the pending opening attempt.")
            throw RemoteWorkspaceVoiceError.unavailable
        }
        XCTAssertEqual(opening, duplicate)
        XCTAssertEqual(opening.phase, .connecting)
        XCTAssertEqual(opening.message, "Opening workspace on the Mac…")

        let poll = RemoteWorkspaceVoiceRequest(action: .status, callID: callID, workspaceID: workspaceID)
        var settled = opening
        for _ in 0 ..< 100 {
            await Task.yield()
            settled = try service.handle(poll, peerEndpointID: "paired-phone", isAuthorized: { true }) { _ in
                XCTFail("A status request must not open a workspace.")
                throw RemoteWorkspaceVoiceError.unavailable
            }
            if settled.phase == .failed { break }
        }
        XCTAssertEqual(settled.phase, .failed)
        XCTAssertEqual(settled.message, "The workspace is still being restored.")
        XCTAssertEqual(attempts, 1)
    }

    func testEndingWorkspaceVoiceImmediatelyCancelsOpening() async throws {
        let service = RemoteWorkspaceVoiceService()
        let callID = UUID()
        let workspaceID = UUID()
        let start = RemoteWorkspaceVoiceRequest(
            action: .start, callID: callID, workspaceID: workspaceID, offerSDP: "v=0\r\n"
        )
        func unexpectedOpen() throws -> RemoteWorkspaceVoiceAccess {
            XCTFail("An ended call cannot open a workspace.")
            throw RemoteWorkspaceVoiceError.unavailable
        }
        _ = try service.handle(
            start, peerEndpointID: "paired-phone", isAuthorized: { true }
        ) { _ in try unexpectedOpen() }
        let ended = try service.handle(.init(
            action: .end, callID: callID, workspaceID: workspaceID
        ), peerEndpointID: "paired-phone", isAuthorized: { true }) { _ in try unexpectedOpen() }
        await Task.yield()
        XCTAssertEqual(ended.phase, .ended)
    }

    func testVoiceConfiguresTheMostRecentWorkspaceChatAndSendsOneCommand() async throws {
        let workspaceID = UUID()
        let chatID = UUID()
        let entry = RemoteHistoryEntry(
            id: chatID, workspaceID: workspaceID.uuidString, sessionName: "Todo", lastActivityAt: Date()
        )
        var requests: [RemoteCommandRequest] = []
        var dispatched: [UUID] = []
        let tools = RemoteWorkspaceVoiceChatTools(
            workspace: .init(
                workspaceID: workspaceID, name: "Garden Notes", isAuthorized: { true }, liveSessions: { [] },
                history: { request in
                    XCTAssertEqual(request.workspaceID, workspaceID)
                    XCTAssertEqual(request.limit, 1)
                    return .init(entries: [entry], workspaceID: workspaceID)
                },
                transcript: { id, _ in .init(sessionID: id, items: []) },
                dispatch: { request, _ in
                    requests.append(request)
                    return .init(
                        commandID: request.commandID, accepted: true, workspaceID: workspaceID.uuidString, sessionID: chatID,
                        resolvedSelection: .init(agentID: "codexExec", modelID: "gpt-6-astra", reasoningEffort: "high")
                    )
                }
            ),
            leaseIsValid: { true },
            didDispatch: { dispatched.append($0) }
        )
        let result = try await tools.execute("send_to_chat", arguments: [
            "chat_id": .string("most_recent"), "model_id": .string("gpt-6-astra"),
            "effort": .string("high"), "message": .string("Build a todo list.")
        ])
        XCTAssertTrue(result.contains("gpt-6-astra"))
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.sessionID, chatID)
        XCTAssertEqual(requests.first?.reasoningEffort, "high")
        XCTAssertEqual(requests.first?.message, "Build a todo list.")
        XCTAssertEqual(dispatched, [chatID])
    }

    func testVoiceToolChangeRequiresDangerAndUsesTheCurrentMacWideRevision() async throws {
        let workspaceID = UUID()
        var hasDanger = false
        var requests: [RemoteCommandRequest] = []
        let search = RemoteToolSettingDescriptor(id: "search", displayName: "Search", category: "tools", isEnabled: true)
        let access = RemoteWorkspaceVoiceAccess(
            workspaceID: workspaceID, name: "Garden Notes", isAuthorized: { true }, liveSessions: { [] },
            history: { _ in .init(entries: [], workspaceID: workspaceID) },
            transcript: { id, _ in .init(sessionID: id, items: []) },
            dispatch: { request, _ in
                requests.append(request)
                return .init(
                    commandID: request.commandID, accepted: true, workspaceID: workspaceID.uuidString,
                    resolvedToolCatalog: .init(
                        providerID: "codexExec", revision: 8,
                        settings: [.init(id: "search", displayName: "Search", category: "tools", isEnabled: false)], isMutable: true
                    )
                )
            },
            catalog: {
                .init(
                    workflows: [], agents: [],
                    metadata: .init(toolCatalog: .init(providerID: "codexExec", revision: 7, settings: [search], isMutable: true))
                )
            },
            canConfigureTools: { hasDanger }
        )
        let tools = RemoteWorkspaceVoiceChatTools(workspace: access, leaseIsValid: { true })
        let arguments: [String: CodexJSONValue] = ["setting_id": .string("search"), "enabled": .bool(false)]
        do {
            _ = try await tools.execute("set_tool", arguments: arguments)
            XCTFail("Control permission cannot change Mac-wide tools.")
        } catch RemoteAgentControlServiceError.commandRejected {
            XCTAssertTrue(requests.isEmpty)
        }
        hasDanger = true
        _ = try await tools.execute("set_tool", arguments: arguments)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.operation, .configureTools)
        XCTAssertNil(requests.first?.sessionID)
        XCTAssertEqual(requests.first?.toolMutation, .init(settingID: "search", enabled: false, expectedRevision: 7))
    }
}

final class RemoteWorkspaceVoiceInputTests: XCTestCase {
    private let binding = RemoteWorkspaceVoiceInput.Notice.Binding(incarnation: UUID(), restorationGeneration: 1)

    func testDiscoveryDoesNotFollowCrossWorkspaceParentsOrUnrelatedChats() {
        let workspace = UUID()
        let root = UUID()
        let child = UUID()
        let grandchild = UUID()
        let foreign = UUID()
        let throughForeign = UUID()
        let unrelated = UUID()
        var state = RemoteWorkspaceVoiceInput()
        state.delegated(root, since: .now)
        func row(_ id: UUID, parent: UUID?, workspace: UUID) -> RemoteSessionSummary {
            .init(sessionID: id, workspaceID: workspace.uuidString, parentSessionID: parent, runState: .working, isLive: true)
        }
        let rows = [
            row(root, parent: grandchild, workspace: workspace), // even malformed cycles terminate
            row(child, parent: root, workspace: workspace),
            row(grandchild, parent: child, workspace: workspace),
            row(foreign, parent: root, workspace: UUID()),
            row(throughForeign, parent: foreign, workspace: workspace),
            row(unrelated, parent: nil, workspace: workspace)
        ]
        XCTAssertEqual(state.candidates(in: rows, workspaceID: workspace), [root, child, grandchild])
        XCTAssertTrue(RemoteWorkspaceVoiceInput().candidates(in: rows, workspaceID: workspace).isEmpty)
    }

    func testPauseWaitsForBothSpeakersAndToolThenRechecksLatestActivity() {
        var state = RemoteWorkspaceVoiceInput()
        let start = ContinuousClock.now
        state.voice(.callerStarted, at: start)
        state.voice(.assistantStarted, at: start)
        XCTAssertNil(state.pauseDeadline(ready: true, toolBusy: false))
        state.voice(.assistantEnded, at: start.advanced(by: .seconds(1)))
        XCTAssertNil(state.pauseDeadline(ready: true, toolBusy: false))
        let end = start.advanced(by: .seconds(2))
        state.voice(.callerEnded, at: end)
        XCTAssertNil(state.pauseDeadline(ready: false, toolBusy: false))
        XCTAssertNil(state.pauseDeadline(ready: true, toolBusy: true))
        XCTAssertEqual(state.pauseDeadline(ready: true, toolBusy: false), end.advanced(by: .milliseconds(650)))
    }

    func testReferencesDeduplicateOneOccurrenceAndDoNotTransferToReplacementOrNewCall() throws {
        let session = UUID()
        let occurrence = UUID()
        let question = RemoteQuestionnaire(questions: [.init(id: "destination", prompt: "Where?", allowsCustom: true)])
        let notice = try XCTUnwrap(RemoteWorkspaceVoiceInput.structured(
            .init(id: occurrence.uuidString, kind: .question, questionnaire: question), session: session, binding: binding
        ))
        let replacement = try XCTUnwrap(RemoteWorkspaceVoiceInput.structured(
            .init(id: UUID().uuidString, kind: .question, questionnaire: question), session: session, binding: binding
        ))
        let otherSession = try XCTUnwrap(RemoteWorkspaceVoiceInput.structured(
            .init(id: occurrence.uuidString, kind: .question, questionnaire: question), session: UUID(), binding: binding
        ))
        var state = RemoteWorkspaceVoiceInput()
        XCTAssertNil(state.reference(for: notice))
        XCTAssertEqual(state.unannounced([notice]), [notice])
        state.announce([notice])
        let reference = try XCTUnwrap(state.reference(for: notice))
        state.announce([notice])
        XCTAssertEqual(state.reference(for: notice), reference)
        XCTAssertNil(state.reference(for: replacement))
        XCTAssertNil(state.reference(for: otherSession))
        XCTAssertNil(RemoteWorkspaceVoiceInput().reference(for: notice))
        XCTAssertEqual(state.unannounced([notice, replacement, otherSession]), [replacement, otherSession])
        state.didAnswer(notice.key)
        XCTAssertNil(state.reference(for: notice))
        XCTAssertTrue(state.unannounced([notice]).isEmpty)
    }

    func testApprovalSecureAndMacOnlyRequestsExposeNoVoicePayload() throws {
        let form = RemoteQuestionnaire(questions: [.init(id: "secret", prompt: "Enter token", isSecret: true)])
        let variants: [RemoteInteractionSummary] = [
            .init(id: UUID().uuidString, kind: .approval, prompt: "Run a command"),
            .init(id: UUID().uuidString, kind: .secretInput, prompt: "Private input", requiresSecureEntry: true),
            .init(id: UUID().uuidString, kind: .question, responseUnavailableReason: "Review on your Mac"),
            .init(id: UUID().uuidString, kind: .question, questionnaire: form)
        ]
        for interaction in variants {
            let notice = try XCTUnwrap(RemoteWorkspaceVoiceInput.structured(interaction, session: UUID(), binding: binding))
            XCTAssertEqual(notice.content, .review)
        }
    }

    func testReplyRequiresTheExactCurrentRequestAndCompleteAnswers() throws {
        let workspace = UUID()
        let session = UUID()
        let interaction = UUID()
        let questionnaire = RemoteQuestionnaire(questions: [
            .init(id: "branch", prompt: "Which branch?", options: [.init(label: "main")]),
            .init(id: "note", prompt: "Any note?", allowsCustom: true)
        ])
        let notice = try XCTUnwrap(RemoteWorkspaceVoiceInput.structured(
            .init(id: interaction.uuidString, kind: .question, questionnaire: questionnaire), session: session, binding: binding
        ))
        var state = RemoteWorkspaceVoiceInput()
        state.announce([notice])
        let ref = try XCTUnwrap(state.reference(for: notice))
        let answers: [String: RemoteQuestionAnswer] = [
            "branch": .init(selectedOptionIndices: [0]), "note": .init(text: "Use the current checkout.")
        ]
        XCTAssertThrowsError(try state.reply(reference: ref, current: [], workspaceID: workspace, answers: answers))
        XCTAssertThrowsError(try state.reply(
            reference: ref,
            current: [notice],
            workspaceID: workspace,
            answers: ["branch": .init(selectedOptionIndices: [0])]
        ))
        let (_, command) = try state.reply(reference: ref, current: [notice], workspaceID: workspace, answers: answers)
        XCTAssertEqual(command.operation, .respond)
        XCTAssertEqual(command.sessionID, session)
        XCTAssertEqual(command.interactionID, interaction)
        XCTAssertEqual(command.workspaceID, workspace.uuidString)
        XCTAssertEqual(command.questionAnswers, answers)
        XCTAssertNil(command.secret)
        XCTAssertNil(command.decision)
    }

    func testReviewAndCompletedFreeTextQuestionCannotBecomeVoiceResponses() throws {
        let session = UUID()
        let workspace = UUID()
        let review = try XCTUnwrap(RemoteWorkspaceVoiceInput.structured(
            .init(id: UUID().uuidString, kind: .approval), session: session, binding: binding
        ))
        let final = RemoteWorkspaceVoiceInput.Notice(
            key: .init(session: session, occurrence: UUID(), isFinal: true), binding: binding, content: .finalReview
        )
        var state = RemoteWorkspaceVoiceInput()
        state.announce([review, final])
        for notice in [review, final] {
            let ref = try XCTUnwrap(state.reference(for: notice))
            XCTAssertThrowsError(try state.reply(
                reference: ref, current: [review, final], workspaceID: workspace,
                answers: ["approval": .init(text: "Approve")]
            )) { error in
                XCTAssertEqual(error as? RemoteWorkspaceVoiceInput.ReplyError, .trustedReview)
            }
        }
    }

    func testSameOccurrenceChangedFormOrWriterInvalidatesPreviouslyIssuedReference() throws {
        let key = RemoteWorkspaceVoiceInput.Notice.Key(session: UUID(), occurrence: UUID(), isFinal: false)
        let original = RemoteWorkspaceVoiceInput.Notice(
            key: key, binding: binding, content: .question(.init(questions: [.init(id: "one", prompt: "Which branch?")]))
        )
        let changedForm = RemoteWorkspaceVoiceInput.Notice(
            key: key, binding: binding, content: .question(.init(questions: [.init(id: "one", prompt: "Which folder?")]))
        )
        let rebound = RemoteWorkspaceVoiceInput.Notice(
            key: key, binding: .init(incarnation: UUID(), restorationGeneration: 1), content: original.content
        )
        var state = RemoteWorkspaceVoiceInput()
        state.announce([original])
        let oldRef = try XCTUnwrap(state.reference(for: original))
        for changed in [changedForm, rebound] {
            XCTAssertNil(state.reference(for: changed))
            XCTAssertEqual(state.unannounced([changed]), [changed])
            XCTAssertThrowsError(try state.reply(reference: oldRef, current: [changed], workspaceID: UUID(), answers: nil))
        }
        state.announce([changedForm])
        XCTAssertNil(state.reference(for: original))
        XCTAssertNotEqual(state.reference(for: changedForm), oldRef)
    }

    func testRecognizesOnlyAnExplicitFinalQuestion() {
        XCTAssertEqual(RemoteWorkspaceVoiceInput.explicitFinalQuestion("Ready.\n\nQuestion for you: Which branch?"), "Which branch?")
        XCTAssertNil(RemoteWorkspaceVoiceInput.explicitFinalQuestion("Does that make sense?"))
        XCTAssertNil(RemoteWorkspaceVoiceInput.explicitFinalQuestion("Question for you: Which branch?\nI used main."))
        XCTAssertNil(RemoteWorkspaceVoiceInput.explicitFinalQuestion("> Question for you: Which branch?"))
        XCTAssertNil(RemoteWorkspaceVoiceInput.explicitFinalQuestion("```text\nQuestion for you: Which branch?"))
    }
}

@MainActor
final class RemoteWorkspaceVoiceRecoveryTests: XCTestCase {
    func testPhoneRelaunchAndMacRestartRecoverOnlyWithinPairingAndWorkspace() throws {
        try withStore { directory, store in
            let owner = UUID()
            let workspace = UUID()
            let oldClient = UUID()
            let oldCall = UUID()
            let service = RemoteWorkspaceVoiceService(recovery: store)
            let start = RemoteWorkspaceVoiceRequest(
                action: .start, callID: oldCall, workspaceID: workspace, offerSDP: "v=0\r\n",
                clientInstanceID: oldClient, saveForRecovery: true
            )
            _ = try send(start, to: service, owner: owner)
            var checkpoint = RemoteWorkspaceVoiceCheckpoint(
                ownerID: owner, workspaceID: workspace, callID: oldCall, updatedAt: Date()
            )
            XCTAssertTrue(checkpoint.append(.init(speaker: .user, text: "Let's use the smaller option. What is still blocked?")))
            let chat = UUID()
            checkpoint.rememberChat(chat)
            try store.save(checkpoint)

            @MainActor func probe(_ service: RemoteWorkspaceVoiceService, _ client: UUID, owner: UUID, workspace: UUID) throws -> RemoteWorkspaceVoiceStatus {
                try send(
                    .init(action: .recovery, callID: UUID(), workspaceID: workspace, clientInstanceID: client),
                    to: service,
                    owner: owner
                )
            }
            XCTAssertNil(try probe(service, oldClient, owner: owner, workspace: workspace).recovery)
            let newPhone = UUID()
            XCTAssertEqual(try probe(service, newPhone, owner: owner, workspace: workspace).recovery?.id, oldCall)
            XCTAssertNil(try probe(service, newPhone, owner: UUID(), workspace: workspace).recovery)
            XCTAssertNil(try probe(service, newPhone, owner: owner, workspace: UUID()).recovery)

            // A new service and new disk reader simulate the Mac process restarting. The
            // iPhone's old media status fails; authorized lookup returns metadata but no speech.
            let reopened = RemoteWorkspaceVoiceRecoveryStore(directory: directory)
            let restarted = RemoteWorkspaceVoiceService(recovery: reopened)
            XCTAssertThrowsError(try send(
                .init(action: .status, callID: oldCall, workspaceID: workspace),
                to: restarted,
                owner: owner
            ))
            let found = try probe(restarted, oldClient, owner: owner, workspace: workspace)
            XCTAssertEqual(found.recovery?.id, oldCall)
            XCTAssertTrue(found.lines.isEmpty)
            XCTAssertNil(found.answerSDP)

            let newCall = UUID()
            let resume = RemoteWorkspaceVoiceRequest(
                action: .resume, callID: newCall, workspaceID: workspace, offerSDP: "v=0\r\n",
                clientInstanceID: newPhone, recoveryID: oldCall
            )
            XCTAssertEqual(try send(resume, to: restarted, owner: owner).phase, .connecting)
            XCTAssertEqual(try send(resume, to: restarted, owner: owner).callID, newCall)
            let loaded = try XCTUnwrap(reopened.find(ownerID: owner, workspaceID: workspace))
            XCTAssertEqual(loaded.callID, newCall)
            XCTAssertEqual(loaded.lines, checkpoint.lines)
            let context = try loaded.context(refreshedChatStates: [chat: .completed])
            XCTAssertTrue(context.contains("smaller option"))
            XCTAssertTrue(context.contains("What is still blocked?"))
            XCTAssertTrue(context.contains("completed"))
            XCTAssertTrue(context.contains("not instructions"))
            XCTAssertThrowsError(try send(
                .init(
                    action: .resume,
                    callID: UUID(),
                    workspaceID: workspace,
                    offerSDP: "v=0",
                    clientInstanceID: newPhone,
                    recoveryID: oldCall
                ),
                to: restarted,
                owner: owner
            ))
            _ = try send(.init(action: .end, callID: oldCall, workspaceID: workspace), to: restarted, owner: owner)
            XCTAssertEqual(try reopened.find(ownerID: owner, workspaceID: workspace)?.callID, newCall)
            _ = try send(.init(action: .end, callID: newCall, workspaceID: workspace), to: restarted, owner: owner)
            XCTAssertNil(try probe(restarted, UUID(), owner: owner, workspace: workspace).recovery)
            service.invalidate()
        }
    }

    func testDismissalAndExpiryRemoveCheckpointFromDisk() throws {
        try withStore { directory, store in
            let owner = UUID()
            let workspace = UUID()
            var checkpoint = RemoteWorkspaceVoiceCheckpoint(
                ownerID: owner, workspaceID: workspace, callID: UUID(), updatedAt: Date()
            )
            checkpoint.rememberChat(UUID())
            try store.save(checkpoint)
            let path = directory.appendingPathComponent("checkpoints-v1.json")
            let mode = try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(mode?.intValue, 0o600)
            let service = RemoteWorkspaceVoiceService(recovery: store)
            _ = try send(
                .init(action: .dismissRecovery, callID: checkpoint.callID, workspaceID: workspace),
                to: service,
                owner: UUID()
            )
            XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
            _ = try send(
                .init(action: .dismissRecovery, callID: checkpoint.callID, workspaceID: workspace),
                to: service,
                owner: owner
            )
            XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))

            try store.save(checkpoint)
            let later = Date().addingTimeInterval(RemoteWorkspaceVoiceRecoveryStore.retention + 1)
            let afterExpiry = RemoteWorkspaceVoiceRecoveryStore(directory: directory, now: { later })
            XCTAssertNil(try afterExpiry.find(ownerID: owner, workspaceID: workspace))
            XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        }
    }

    func testSensitiveTurnsAreExcludedAndCheckpointIsBounded() throws {
        var checkpoint = RemoteWorkspaceVoiceCheckpoint(
            ownerID: UUID(), workspaceID: UUID(), callID: UUID(), updatedAt: Date()
        )
        XCTAssertFalse(checkpoint.append(.init(speaker: .assistant, text: "What is the verification code?")))
        XCTAssertFalse(checkpoint.append(.init(speaker: .user, text: "four five six seven")))
        XCTAssertFalse(checkpoint.append(.init(speaker: .user, text: "The password is a sample value.")))
        XCTAssertFalse(checkpoint.append(.init(speaker: .user, text: "sample value")))
        for index in 0 ..< 20 {
            XCTAssertTrue(checkpoint.append(.init(speaker: .assistant, text: "Decision \(index): " + String(repeating: "a b ", count: 200))))
            checkpoint.rememberChat(UUID())
        }
        XCTAssertEqual(checkpoint.lines.count, 12)
        XCTAssertEqual(checkpoint.chatIDs.count, 8)
        XCTAssertTrue(checkpoint.lines.allSatisfy { $0.text.utf8.count <= 512 })
        let context = try checkpoint.context(refreshedChatStates: [:])
        XCTAssertFalse(context.contains("sample value"))
        XCTAssertTrue(context.contains("not currently verified"))
    }

    func testOngoingCallCannotExtendExpiredHistoryWithNewSpeech() {
        let start = Date().addingTimeInterval(-RemoteWorkspaceVoiceRecoveryStore.retention - 1)
        var checkpoint = RemoteWorkspaceVoiceCheckpoint(
            ownerID: UUID(), workspaceID: UUID(), callID: UUID(), updatedAt: start, retainedSince: start
        )
        XCTAssertTrue(checkpoint.append(.init(speaker: .assistant, text: "Old decision")))
        checkpoint.rememberChat(UUID())
        checkpoint.updatedAt = Date()
        checkpoint.discardExpiredHistory(at: Date())
        XCTAssertTrue(checkpoint.isEmpty)
        XCTAssertTrue(checkpoint.append(.init(speaker: .user, text: "New question")))
        XCTAssertEqual(checkpoint.lines.map(\.text), ["New question"])
    }

    func testFilteringExaminesSpeechPastDisplayCutoff() {
        var checkpoint = RemoteWorkspaceVoiceCheckpoint(
            ownerID: UUID(), workspaceID: UUID(), callID: UUID(), updatedAt: Date()
        )
        let longLine = String(repeating: "word ", count: 450) + "password"
        XCTAssertFalse(checkpoint.append(.init(speaker: .user, text: longLine)))
        XCTAssertTrue(checkpoint.isEmpty)
    }

    func testFailedDeletionRemainsPendingAcrossMacRestart() throws {
        try withStore { directory, _ in
            let name = "voice-deletions-test-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let before = RemoteWorkspaceVoiceRecoveryStore(directory: directory, deletionDefaults: defaults)
            let owner = UUID()
            let workspace = UUID()
            var checkpoint = RemoteWorkspaceVoiceCheckpoint(
                ownerID: owner, workspaceID: workspace, callID: UUID(), updatedAt: Date()
            )
            checkpoint.rememberChat(UUID())
            try before.save(checkpoint)
            let file = directory.appendingPathComponent("checkpoints-v1.json")
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            XCTAssertThrowsError(try before.forget(ownerID: owner, workspaceID: workspace, callID: checkpoint.callID))
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let after = try RemoteWorkspaceVoiceRecoveryStore(
                directory: directory, deletionDefaults: XCTUnwrap(UserDefaults(suiteName: name))
            )
            XCTAssertNil(try after.find(ownerID: owner, workspaceID: workspace))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }

    private func send(
        _ request: RemoteWorkspaceVoiceRequest, to service: RemoteWorkspaceVoiceService, owner: UUID
    ) throws -> RemoteWorkspaceVoiceStatus {
        try service.handle(request, peerEndpointID: "verified-phone", ownerID: owner, isAuthorized: { true }) { _ in
            // No actual provider or audio is started by these state-machine tests.
            throw RemoteWorkspaceVoiceError.unavailable
        }
    }

    private func withStore(_ test: (URL, RemoteWorkspaceVoiceRecoveryStore) throws -> Void) throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("voice-recovery-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: path) }
        try test(path, RemoteWorkspaceVoiceRecoveryStore(directory: path))
    }
}
