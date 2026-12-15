import AppKit
import Foundation
@testable import RepoPromptApp
import RepoPromptWorkspaceCore
import XCTest

/// The per-session sidebar colour stored on `ComposeTabState.color`.
@MainActor
final class AgentSessionColorTests: XCTestCase {
    func testColorRoundTripsAndIsOmittedWhenNone() throws {
        let colored = ComposeTabState(name: "Colored", color: "teal", activeAgentSessionID: UUID())
        let encoded = try JSONEncoder().encode(colored)
        let decoded = try JSONDecoder().decode(ComposeTabState.self, from: encoded)
        XCTAssertEqual(decoded.color, "teal")
        XCTAssertEqual(decoded.sessionColor, .teal)

        let plain = try JSONEncoder().encode(ComposeTabState(name: "Plain", activeAgentSessionID: UUID()))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: plain) as? [String: Any])
        XCTAssertNil(object["color"], "None is written as an absent key")
    }

    func testLegacyMalformedAndUnknownColorsDecodeSafely() throws {
        let base = try JSONEncoder().encode(ComposeTabState(name: "Legacy", activeAgentSessionID: UUID()))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: base) as? [String: Any])

        object["color"] = 7
        var tab = try JSONDecoder().decode(ComposeTabState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(tab.color, "a malformed value decodes as None")

        object["color"] = "  VIOLET "
        tab = try JSONDecoder().decode(ComposeTabState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(tab.color, "violet", "ids are trimmed and lowercased like workspace colours")
        XCTAssertEqual(tab.sessionColor, .violet)

        object["color"] = "future-color"
        tab = try JSONDecoder().decode(ComposeTabState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(tab.sessionColor)
        let reencoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(tab)) as? [String: Any])
        XCTAssertEqual(reencoded["color"] as? String, "future-color", "an id from a newer build survives a re-save")
    }

    func testTitlebarChatOptionsOfferWindowColorOnlyWithSetter() throws {
        let target = AgentChatOptionsMenuTarget(
            windowID: 1, workspaceID: UUID(), tabID: UUID(), agentSessionID: UUID(), tabName: "Chat"
        )
        let snapshot = AgentChatOptionsMenuSnapshot(target: target, isPinned: false)
        func actions(setWindowColor: ((WorkspaceColor?) -> Void)?) -> AgentChatOptionsMenuActions {
            AgentChatOptionsMenuActions(
                togglePin: { _ in }, rename: { _ in }, stash: { _ in },
                copyHandoffPrompt: { _ in }, copySessionID: { _ in }, delete: { _ in },
                windowColorMenu: { workspaceID in
                    guard workspaceID == target.workspaceID, let setWindowColor else { return nil }
                    return .init(current: .teal, select: setWindowColor)
                }
            )
        }

        let without = AgentChatOptionsMenuPresenter.makeMenu(snapshot: snapshot, actions: actions(setWindowColor: nil))
        XCTAssertFalse(without.items.map(\.title).contains("Window Color"))

        var chosen: [WorkspaceColor?] = []
        let menu = AgentChatOptionsMenuPresenter.makeMenu(snapshot: snapshot, actions: actions(setWindowColor: { chosen.append($0) }))
        XCTAssertEqual(Array(menu.items.map(\.title).prefix(3)), ["Pin", "Rename", "Window Color"])
        let submenu = try XCTUnwrap(menu.items[2].submenu)
        XCTAssertEqual(
            submenu.items.filter { !$0.isSeparatorItem }.map(\.title),
            ["None"] + WorkspaceColor.pickerColors().map(\.displayName)
        )
        XCTAssertEqual(submenu.items.filter { $0.state == .on }.map(\.title), ["Teal"])

        for title in ["Pink", "None"] {
            let item = try XCTUnwrap(submenu.items.first { $0.title == title })
            XCTAssertTrue(try NSApplication.shared.sendAction(XCTUnwrap(item.action), to: item.target, from: item))
        }
        XCTAssertEqual(chosen, [.pink, nil])
    }

    func testColorPresentationLeavesModificationDateAlone() {
        var tab = ComposeTabState(name: "Chat", activeAgentSessionID: UUID())
        var presentation = WorkspaceManagerViewModel.ComposeTabPresentation(tab)
        presentation.color = WorkspaceColor.pink.rawValue
        let modified = tab.lastModified
        presentation.apply(to: &tab)
        XCTAssertEqual(tab.sessionColor, .pink)
        XCTAssertEqual(tab.lastModified, modified, "colouring a chat must not reorder the sidebar")
    }
}
