import Foundation
import os
import RepoPromptCodexProvider
import XCTest

final class CodexManagedLoginPresentationTests: XCTestCase {
    func testSuspendedDeviceCodeJoinerNeverRestartsLogin() async {
        enum Transition: CaseIterable { case completion, signOut, browser }

        for transition in Transition.allCases {
            let client = LoginClient()
            let service = CodexManagedAuthRecoveryService(
                clientFactory: { client }, browserLoginValidationTimeout: 0, deviceCodeLoginValidationTimeout: 0
            )
            let initiated = expectation(description: "first caller receives a device code")
            let joined = expectation(description: "second caller presents the same code")
            let owner = AsyncStream<Void>.makeStream()
            let waiter = AsyncStream<Void>.makeStream()
            let first = Task {
                await service.startManagedChatgptDeviceCodeLogin { code, isInitiator in
                    XCTAssertTrue(isInitiator)
                    XCTAssertEqual(code.loginID, "device")
                    initiated.fulfill()
                    for await _ in owner.stream {
                        break
                    }
                }
            }
            await fulfillment(of: [initiated], timeout: 5)
            let second = Task {
                await service.startManagedChatgptDeviceCodeLogin { code, isInitiator in
                    XCTAssertFalse(isInitiator)
                    XCTAssertEqual(code.loginID, "device")
                    joined.fulfill()
                    for await _ in waiter.stream {
                        break
                    }
                }
            }
            await fulfillment(of: [joined], timeout: 5)

            switch transition {
            case .completion:
                owner.continuation.finish()
            case .signOut:
                let result = await service.logoutManagedAccount()
                XCTAssertEqual(result, .signedOut)
            case .browser:
                let result = await service.startManagedChatgptLogin { _ in }
                assertFixtureAccount(result)
            }
            owner.continuation.finish()
            let original = await first.value
            waiter.continuation.finish()
            let resumed = await second.value
            XCTAssertEqual(resumed, original, "A late presenter must see its original attempt's result")
            if transition == .completion {
                assertFixtureAccount(resumed)
            } else {
                guard case .failed = resumed else { return XCTFail("Expected the superseded attempt to fail") }
            }
            XCTAssertEqual(client.starts.withLock { $0 }, transition == .browser ? ["chatgptDeviceCode", "chatgpt"] : ["chatgptDeviceCode"])
        }
    }

    func testRetiredPresenterCannotReceiveAnotherLoginOrReplayACancelledCode() async {
        for signOut in [true, false] {
            let initiated = expectation(description: "presentation started")
            let cancelled = expectation(description: "login cancellation requested")
            let client = LoginClient { cancelled.fulfill() }
            let service = CodexManagedAuthRecoveryService(
                clientFactory: { client }, browserLoginValidationTimeout: 0, deviceCodeLoginValidationTimeout: 0,
                retirementSleep: { _ in }
            )
            // An independent UI task need not cooperate with cancellation of the login task.
            let gate = AsyncStream<Void>.makeStream()
            let presentation = Task {
                for await _ in gate.stream {
                    break
                }
            }
            let first = Task {
                await service.startManagedChatgptDeviceCodeLogin { _, isInitiator in
                    guard isInitiator else { return XCTFail("A retired presenter received a later code") }
                    initiated.fulfill()
                    await presentation.value
                }
            }
            await fulfillment(of: [initiated], timeout: 5)
            if signOut {
                let logout = await service.logoutManagedAccount()
                XCTAssertEqual(logout, .signedOut)
                let replacement = await service.startManagedChatgptDeviceCodeLogin { _, initiator in
                    XCTAssertTrue(initiator)
                }
                assertFixtureAccount(replacement)
                gate.continuation.finish()
            } else {
                let replacement = Task { await service.startManagedChatgptLogin { _ in } }
                await fulfillment(of: [cancelled], timeout: 5)
                let refused = expectation(description: "late joiner rejected before presentation retires")
                let late = Task {
                    let result = await service.startManagedChatgptDeviceCodeLogin { _, _ in
                        XCTFail("Replayed a cancelled device code")
                    }
                    defer { refused.fulfill() }
                    guard case .failed = result else { return XCTFail("Joined a cancelled login") }
                }
                await fulfillment(of: [refused], timeout: 5)
                gate.continuation.finish()
                await late.value
                let result = await replacement.value
                assertFixtureAccount(result)
            }
            _ = await first.value
            if signOut { await fulfillment(of: [cancelled], timeout: 5) }
            XCTAssertEqual(client.starts.withLock { $0 }, ["chatgptDeviceCode", signOut ? "chatgptDeviceCode" : "chatgpt"])
        }
    }

    private func assertFixtureAccount(_ result: CodexManagedChatgptLoginResult, file: StaticString = #filePath, line: UInt = #line) {
        guard case let .authenticated(account) = result else {
            return XCTFail("Expected a completed login", file: file, line: line)
        }
        XCTAssertEqual(account.accountID, "fixture", file: file, line: line)
        XCTAssertTrue(account.managedLoginValidated, file: file, line: line)
    }

    private final class LoginClient: CodexManagedAuthRPCClient {
        let starts = OSAllocatedUnfairLock(initialState: [String]())
        let cancelled: @Sendable () -> Void

        init(cancelled: @escaping @Sendable () -> Void = {}) {
            self.cancelled = cancelled
        }

        func updateDefaultRequestTimeout(_: TimeInterval?) async {}
        func startIfNeeded() async throws {}
        func stop() async {}
        func subscribeNotifications() async -> AsyncStream<CodexAppServerClient.Notification> {
            AsyncStream { $0.finish() }
        }

        func request(method: String, params: [String: Any]?, timeout _: TimeInterval?) async throws -> [String: Any] {
            switch method {
            case "account/login/start":
                let type = try XCTUnwrap(params?["type"] as? String)
                starts.withLock { $0.append(type) }
                if type == "chatgpt" {
                    return ["type": type, "loginId": "browser", "authUrl": "https://example.invalid/login"]
                }
                return ["type": type, "loginId": "device", "userCode": "TEST", "verificationUrl": "https://example.invalid/code"]
            case "account/read":
                return ["account": ["type": "chatgpt", "accountId": "fixture"], "requiresOpenaiAuth": true]
            case "account/login/cancel":
                cancelled()
                return [:]
            case "account/logout":
                return [:]
            default:
                XCTFail("Unexpected method: \(method)")
                throw URLError(.badServerResponse)
            }
        }
    }
}
