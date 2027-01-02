import AppKit
@testable import RepoPromptApp
import XCTest

@MainActor
final class AgentSidebarSessionIDCopyActionTests: XCTestCase {
    func testIsEnabledWhenSessionIDIsPresent() throws {
        let sessionID = try XCTUnwrap(UUID(uuidString: "12345678-1234-1234-1234-123456789ABC"))
        let action = AgentSidebarSessionIDCopyAction(
            sessionID: sessionID,
            clipboardWriter: { _ in }
        )

        XCTAssertTrue(action.isEnabled)
    }

    func testPerformWritesExactRawUUIDOnceWithoutPrefixOrWhitespace() throws {
        let sessionID = try XCTUnwrap(UUID(uuidString: "0A1B2C3D-4E5F-6071-8293-A4B5C6D7E8F9"))
        var writtenValues: [String] = []
        let action = AgentSidebarSessionIDCopyAction(
            sessionID: sessionID,
            clipboardWriter: { writtenValues.append($0) }
        )

        action.perform()

        XCTAssertEqual(writtenValues, [sessionID.uuidString])
    }

    /// A row skipped by equality can hold an old capture; click-time revalidation must fail closed.
    func testStaleCapturedSessionIDFailsClosedWithZeroWrites() throws {
        let sessionID = try XCTUnwrap(UUID(uuidString: "0A1B2C3D-4E5F-6071-8293-A4B5C6D7E8F9"))
        var writtenValues: [String] = []
        var checkedIDs: [UUID] = []
        var isCurrent = false
        let action = AgentSidebarSessionIDCopyAction(
            sessionID: sessionID,
            isCurrent: { checkedIDs.append($0)
                return isCurrent
            },
            clipboardWriter: { writtenValues.append($0) }
        )

        action.perform()
        XCTAssertEqual(writtenValues, [], "A stale capture must perform zero clipboard writes")
        XCTAssertEqual(checkedIDs, [sessionID])

        isCurrent = true
        action.perform()
        XCTAssertEqual(writtenValues, [sessionID.uuidString])
    }

    func testNilSessionIDIsDisabledAndPerformsNoWrite() {
        var writtenValues = ["sentinel"]
        let action = AgentSidebarSessionIDCopyAction(
            sessionID: nil,
            clipboardWriter: { writtenValues.append($0) }
        )

        XCTAssertFalse(action.isEnabled)

        action.perform()

        XCTAssertEqual(writtenValues, ["sentinel"])
    }

    func testRowsExposeInjectedSessionIDCopyAction() throws {
        let rootSessionID = try XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111"))
        let subagentSessionID = try XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222"))
        var rootWrites: [String] = []
        var subagentWrites: [String] = []

        let rootRow = makeActiveRow(
            threadDepth: 0,
            sessionIDCopyAction: AgentSidebarSessionIDCopyAction(
                sessionID: rootSessionID,
                clipboardWriter: { rootWrites.append($0) }
            )
        )
        let subagentRow = makeActiveRow(
            threadDepth: 1,
            sessionIDCopyAction: AgentSidebarSessionIDCopyAction(
                sessionID: subagentSessionID,
                clipboardWriter: { subagentWrites.append($0) }
            )
        )

        rootRow.sessionIDCopyAction.perform()
        subagentRow.sessionIDCopyAction.perform()

        XCTAssertEqual(rootWrites, ["11111111-1111-1111-1111-111111111111"])
        XCTAssertEqual(subagentWrites, ["22222222-2222-2222-2222-222222222222"])
    }

    private func makeActiveRow(
        threadDepth: Int,
        sessionIDCopyAction: AgentSidebarSessionIDCopyAction
    ) -> AgentSessionRow {
        AgentSessionRow(
            title: "Session",
            isActive: false,
            isPinned: false,
            isMCPControlled: false,
            runState: .idle,
            threadDepth: threadDepth,
            onSelectionGesture: { _ in .ignored },
            onSelect: {},
            onTogglePin: {},
            onDelete: {},
            onRename: { _ in },
            sessionIDCopyAction: sessionIDCopyAction
        )
    }

    func testArchivedMenuRejectsReuseAndChangesOfOwnerOrSelection() throws {
        let app = NSApplication.shared
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        let firstOwner = AgentSidebarActiveRowActions()
        let secondOwner = AgentSidebarActiveRowActions()
        let first = UUID(), second = UUID()
        var writes: [String] = []
        var owners: [ObjectIdentifier] = []
        let cell = AppKitSidebarArchivedRowCellView { model, owner in
            owners.append(ObjectIdentifier(owner))
            AgentSidebarSessionIDCopyAction(
                sessionID: model.sessionID,
                clipboardWriter: { writes.append($0) }
            ).perform()
        }
        func bind(_ id: UUID, owner: AgentSidebarActiveRowActions, selecting: Bool = false) throws -> NSMenuItem {
            let model = AgentSidebarArchivedRowModel(
                stashedID: id, tabID: id, title: "Saved", isPinned: false, workspaceID: nil,
                sessionID: id, creatorSessionID: nil, creatorDisplayName: nil,
                isSelected: selecting, showsSelectionPresentation: selecting, isInteractionEnabled: true,
                commandProgressKind: nil, metrics: .init(fontPreset: .normal)
            )
            cell.configure(
                rowID: .archivedRow(id), width: 280, renderKey: .archivedRow(model: model),
                content: .archivedRow(model: model, fontPreset: .normal, actions: owner)
            )
            return try XCTUnwrap(cell.menu(for: event)?.item(withTitle: AgentSidebarSessionIDCopyAction.menuTitle))
        }

        func invoke(_ item: NSMenuItem) throws {
            XCTAssertTrue(try app.sendAction(XCTUnwrap(item.action), to: item.target, from: item))
        }

        let old = try bind(first, owner: firstOwner)
        try invoke(old)
        cell.resetForReuse()
        let sameOwner = try bind(second, owner: firstOwner)
        try invoke(old)
        let current = try bind(second, owner: secondOwner)
        try invoke(sameOwner)
        try invoke(current)
        let disabled = try bind(second, owner: secondOwner, selecting: true)
        XCTAssertFalse(disabled.isEnabled)
        try invoke(current)
        try invoke(disabled)
        XCTAssertEqual(writes, [first.uuidString, second.uuidString])
        XCTAssertEqual(owners, [ObjectIdentifier(firstOwner), ObjectIdentifier(secondOwner)])
    }
}
