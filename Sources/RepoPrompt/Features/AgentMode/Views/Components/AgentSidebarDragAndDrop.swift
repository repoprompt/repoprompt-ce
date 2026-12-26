import Observation
import SwiftUI
import UniformTypeIdentifiers

// In-process drag-and-drop reordering for the Agent Mode sidebar.
//
// Drop delegates read only `AgentSidebarDragCoordinator.activeDrag` during hover so SwiftUI never
// queries `NSItemProvider` on every mouse-move event (avoiding main-thread drag-hover stalls).
//
// SEARCH-HELPER: sidebar drag and drop, reorder pinned, reorder groups, drop indicator.

enum AgentSidebarDragPayload: Equatable {
    case session(tabID: UUID, sourceSection: AgentSidebarSectionID)
    case group(name: String)
}

enum AgentSidebarDropTargetID: Hashable {
    case row(UUID)
    case sectionHeader(AgentSidebarSectionID)
}

enum AgentSidebarDropEdge: Equatable {
    case before
    case after
    case onto
}

struct AgentSidebarDropTarget: Equatable {
    let targetID: AgentSidebarDropTargetID
    let edge: AgentSidebarDropEdge
}

@MainActor
@Observable
final class AgentSidebarDragCoordinator {
    static let dragType = UTType(exportedAs: "com.repoprompt.ce.sidebar-reorder")
    private(set) var activeDrag: AgentSidebarDragPayload?
    private(set) var workspaceID: UUID?
    private(set) var sessionID: UUID?
    private var dragIdentifier: String?
    var dropTarget: AgentSidebarDropTarget?

    func beginSessionDrag(tabID: UUID, sessionID: UUID?, workspaceID: UUID?, sourceSection: AgentSidebarSectionID) -> NSItemProvider {
        begin(.session(tabID: tabID, sourceSection: sourceSection), workspaceID: workspaceID, sessionID: sessionID)
    }

    func beginGroupDrag(name: String, workspaceID: UUID?) -> NSItemProvider {
        begin(.group(name: name), workspaceID: workspaceID, sessionID: nil)
    }

    private func begin(_ payload: AgentSidebarDragPayload, workspaceID: UUID?, sessionID: UUID?) -> NSItemProvider {
        clear()
        let provider = NSItemProvider()
        guard let workspaceID else { return provider }
        self.workspaceID = workspaceID
        self.sessionID = sessionID
        activeDrag = payload
        // Escape and drops outside the app do not necessarily call performDrop. An opaque
        // per-drag marker also keeps a later drag from a different window from reusing state.
        let identifier = Self.dragType.identifier + "." + UUID().uuidString.lowercased()
        dragIdentifier = identifier
        for type in [Self.dragType.identifier, identifier] {
            provider.registerDataRepresentation(forTypeIdentifier: type, visibility: .ownProcess) { complete in
                complete(Data(), nil)
                return nil
            }
        }
        return provider
    }

    func owns(_ providers: [NSItemProvider]) -> Bool {
        guard let dragIdentifier, providers.count == 1 else { return false }
        return providers[0].registeredTypeIdentifiers.contains(dragIdentifier)
    }

    func clear() {
        activeDrag = nil
        dropTarget = nil
        workspaceID = nil
        sessionID = nil
        dragIdentifier = nil
    }

    func dropEdge(for targetID: AgentSidebarDropTargetID) -> AgentSidebarDropEdge? {
        guard let dropTarget, dropTarget.targetID == targetID else { return nil }
        return dropTarget.edge
    }
}

/// Crisp 2pt accent insertion bar with a subtle leading dot for drag-and-drop placement.
struct AgentSidebarInsertionIndicator: View {
    var body: some View {
        HStack(spacing: 0) {
            Circle()
                .fill(Color.accentColor)
                .frame(width: 5, height: 5)
            Rectangle()
                .fill(Color.accentColor)
                .frame(height: 2)
        }
        .padding(.horizontal, 6)
        .allowsHitTesting(false)
    }
}

struct AgentSidebarRowDropDelegate: DropDelegate {
    let targetTabID: UUID
    let targetSection: AgentSidebarSectionID
    let coordinator: AgentSidebarDragCoordinator
    let rowMidY: CGFloat
    let onPerformSessionDrop: (
        _ draggedTabID: UUID,
        _ sourceSection: AgentSidebarSectionID,
        _ targetTabID: UUID,
        _ targetSection: AgentSidebarSectionID,
        _ edge: AgentSidebarDropEdge
    ) -> Bool

    func validateDrop(info _: DropInfo) -> Bool {
        guard case let .session(draggedTabID, sourceSection) = coordinator.activeDrag else { return false }
        guard draggedTabID != targetTabID else { return false }
        return acceptsSessionDrop(sourceSection: sourceSection)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard case let .session(draggedTabID, sourceSection) = coordinator.activeDrag,
              draggedTabID != targetTabID,
              acceptsSessionDrop(sourceSection: sourceSection)
        else {
            if coordinator.dropTarget?.targetID == .row(targetTabID) {
                coordinator.dropTarget = nil
            }
            return DropProposal(operation: .forbidden)
        }

        let edge: AgentSidebarDropEdge = if targetSection.isUngroupedSessionBucket {
            .onto
        } else {
            info.location.y < rowMidY ? .before : .after
        }
        let next = AgentSidebarDropTarget(targetID: .row(targetTabID), edge: edge)
        if coordinator.dropTarget != next {
            coordinator.dropTarget = next
        }
        return DropProposal(operation: .move)
    }

    func dropExited(info _: DropInfo) {
        if coordinator.dropTarget?.targetID == .row(targetTabID) {
            coordinator.dropTarget = nil
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        guard coordinator.owns(info.itemProviders(for: [AgentSidebarDragCoordinator.dragType])) else { return false }
        defer { coordinator.clear() }
        guard case let .session(draggedTabID, sourceSection) = coordinator.activeDrag,
              draggedTabID != targetTabID,
              acceptsSessionDrop(sourceSection: sourceSection)
        else { return false }
        let edge: AgentSidebarDropEdge = if targetSection.isUngroupedSessionBucket {
            .onto
        } else {
            info.location.y < rowMidY ? .before : .after
        }
        return onPerformSessionDrop(draggedTabID, sourceSection, targetTabID, targetSection, edge)
    }

    private func acceptsSessionDrop(sourceSection: AgentSidebarSectionID) -> Bool {
        switch targetSection {
        case .pinned, .group:
            true
        case .dateBucket, .allSessions:
            // Dropping a pinned or grouped session onto ungrouped sessions unpins/ungroups it.
            sourceSection == .pinned || sourceSection.groupName != nil
        case .overseers, .overseenElsewhere, .archived:
            false
        }
    }
}

struct AgentSidebarSectionHeaderDropDelegate: DropDelegate {
    let targetSection: AgentSidebarSectionID
    let coordinator: AgentSidebarDragCoordinator
    let headerMidY: CGFloat
    let onPerformSessionDrop: (
        _ draggedTabID: UUID,
        _ sourceSection: AgentSidebarSectionID,
        _ targetSection: AgentSidebarSectionID
    ) -> Bool
    let onPerformGroupDrop: (
        _ draggedGroupName: String,
        _ targetGroupName: String,
        _ edge: AgentSidebarDropEdge
    ) -> Bool

    func validateDrop(info _: DropInfo) -> Bool {
        guard let activeDrag = coordinator.activeDrag else { return false }
        switch activeDrag {
        case let .session(_, sourceSection):
            switch targetSection {
            case .pinned, .group:
                return true
            case .dateBucket, .allSessions:
                return sourceSection == .pinned || sourceSection.groupName != nil
            case .overseers, .overseenElsewhere, .archived:
                return false
            }
        case let .group(draggedName):
            guard case let .group(targetName) = targetSection else { return false }
            return draggedName != targetName
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard let activeDrag = coordinator.activeDrag else {
            return DropProposal(operation: .forbidden)
        }
        switch activeDrag {
        case let .session(_, sourceSection):
            guard validateDrop(info: info) else {
                if coordinator.dropTarget?.targetID == .sectionHeader(targetSection) {
                    coordinator.dropTarget = nil
                }
                return DropProposal(operation: .forbidden)
            }
            _ = sourceSection
            let next = AgentSidebarDropTarget(targetID: .sectionHeader(targetSection), edge: .onto)
            if coordinator.dropTarget != next {
                coordinator.dropTarget = next
            }
            return DropProposal(operation: .move)

        case let .group(draggedName):
            guard case let .group(targetName) = targetSection, draggedName != targetName else {
                if coordinator.dropTarget?.targetID == .sectionHeader(targetSection) {
                    coordinator.dropTarget = nil
                }
                return DropProposal(operation: .forbidden)
            }
            let edge: AgentSidebarDropEdge = info.location.y < headerMidY ? .before : .after
            let next = AgentSidebarDropTarget(targetID: .sectionHeader(targetSection), edge: edge)
            if coordinator.dropTarget != next {
                coordinator.dropTarget = next
            }
            return DropProposal(operation: .move)
        }
    }

    func dropExited(info _: DropInfo) {
        if coordinator.dropTarget?.targetID == .sectionHeader(targetSection) {
            coordinator.dropTarget = nil
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        guard coordinator.owns(info.itemProviders(for: [AgentSidebarDragCoordinator.dragType])) else { return false }
        defer { coordinator.clear() }
        guard validateDrop(info: info), let activeDrag = coordinator.activeDrag else { return false }
        switch activeDrag {
        case let .session(draggedTabID, sourceSection):
            return onPerformSessionDrop(draggedTabID, sourceSection, targetSection)
        case let .group(draggedName):
            guard case let .group(targetName) = targetSection, draggedName != targetName else { return false }
            let edge: AgentSidebarDropEdge = info.location.y < headerMidY ? .before : .after
            return onPerformGroupDrop(draggedName, targetName, edge)
        }
    }
}
