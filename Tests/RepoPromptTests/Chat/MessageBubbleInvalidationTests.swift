import AppKit
import Foundation
@testable import RepoPromptApp
import RepoPromptDesignSystem
import SwiftUI
import XCTest

@MainActor
final class MessageBubbleInvalidationTests: XCTestCase {
    func testOracleViewModelObjectWillChangeDoesNotInvalidateSettledMessageBubble() async {
        let composition = WindowStateCompositionFactory.make(
            windowID: -9412,
            sharedMCPService: MCPService(),
            loadStoredAPISettingsDataOnInit: false,
            automaticProviderModelDiscoveryEnabled: false
        )
        await composition.workspaceManager.awaitInitialized()
        defer {
            composition.workspaceManager.prepareForWindowClose()
        }

        let oracle = composition.oracleViewModel
        let message = AIChatMessage(
            id: UUID(),
            content: "Settled assistant response.",
            isUser: false,
            isFinalized: true
        )

        var bodyEvaluations = 0
        let rootView = MessageBubble(
            message: message,
            viewModel: oracle,
            isLatestMessage: false,
            actionPolicy: .standard,
            oracleElapsedSeconds: 1.5,
            isSessionStreaming: false,
            debugMode: false,
            onBodyEvaluatedForTesting: {
                bodyEvaluations += 1
            }
        )
        .equatable()
        .environment(\.repoPromptFontScalePreset, .current)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: rootView)
        window.contentView = host
        window.layoutIfNeeded()
        Self.pumpMainRunLoop()
        defer {
            window.contentView = nil
            window.close()
        }

        let baselineEvaluations = bodyEvaluations
        XCTAssertGreaterThan(baselineEvaluations, 0, "Expected initial render of MessageBubble")

        for i in 0 ..< 10 {
            oracle.debugMode = (i % 2 == 0)
            oracle.objectWillChange.send()
        }
        window.layoutIfNeeded()
        Self.pumpMainRunLoop()

        XCTAssertEqual(
            bodyEvaluations,
            baselineEvaluations,
            "Unrelated OracleViewModel notifications must not invalidate settled MessageBubble views"
        )
    }

    private static func pumpMainRunLoop() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    func testMessageBubbleEquatableDetectsMeaningfulPropChanges() async {
        let composition = WindowStateCompositionFactory.make(
            windowID: -9413,
            sharedMCPService: MCPService(),
            loadStoredAPISettingsDataOnInit: false,
            automaticProviderModelDiscoveryEnabled: false
        )
        await composition.workspaceManager.awaitInitialized()
        defer {
            composition.workspaceManager.prepareForWindowClose()
        }

        let oracle = composition.oracleViewModel
        let message = AIChatMessage(id: UUID(), content: "Hello", isUser: true, isFinalized: true)
        let base = MessageBubble(
            message: message,
            viewModel: oracle,
            isLatestMessage: false,
            actionPolicy: .standard,
            oracleElapsedSeconds: nil,
            isSessionStreaming: false,
            debugMode: false
        )
        let identical = MessageBubble(
            message: message,
            viewModel: oracle,
            isLatestMessage: false,
            actionPolicy: .standard,
            oracleElapsedSeconds: nil,
            isSessionStreaming: false,
            debugMode: false
        )
        XCTAssertEqual(base, identical)

        let streamingChanged = MessageBubble(
            message: message,
            viewModel: oracle,
            isLatestMessage: false,
            actionPolicy: .standard,
            oracleElapsedSeconds: nil,
            isSessionStreaming: true,
            debugMode: false
        )
        XCTAssertNotEqual(base, streamingChanged)

        let debugChanged = MessageBubble(
            message: message,
            viewModel: oracle,
            isLatestMessage: false,
            actionPolicy: .standard,
            oracleElapsedSeconds: nil,
            isSessionStreaming: false,
            debugMode: true
        )
        XCTAssertNotEqual(base, debugChanged)

        let updatedMessage = AIChatMessage(id: message.id, content: "Updated", isUser: true, isFinalized: true)
        let contentChanged = MessageBubble(
            message: updatedMessage,
            viewModel: oracle,
            isLatestMessage: false,
            actionPolicy: .standard,
            oracleElapsedSeconds: nil,
            isSessionStreaming: false,
            debugMode: false
        )
        XCTAssertNotEqual(base, contentChanged)
    }
}
