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
    var activeDrag: AgentSidebarDragPayload?
    var dropTarget: AgentSidebarDropTarget?

    func beginSessionDrag(tabID: UUID, sourceSection: AgentSidebarSectionID) -> NSItemProvider {
        activeDrag = .session(tabID: tabID, sourceSection: sourceSection)
        dropTarget = nil
        return NSItemProvider(object: "rp-sidebar-session:\(tabID.uuidString)" as NSString)
    }

    func beginGroupDrag(name: String) -> NSItemProvider {
        activeDrag = .group(name: name)
        dropTarget = nil
        return NSItemProvider(object: "rp-sidebar-group:\(name)" as NSString)
    }

    func clear() {
        activeDrag = nil
        dropTarget = nil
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

        let edge: AgentSidebarDropEdge
        if targetSection.isUngroupedSessionBucket {
            edge = .onto
        } else {
            edge = info.location.y < rowMidY ? .before : .after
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
            return true
        case .dateBucket, .allSessions:
            // Dropping a pinned or grouped session onto ungrouped sessions unpins/ungroups it.
            return sourceSection == .pinned || sourceSection.groupName != nil
        case .overseers, .overseenElsewhere, .archived:
            return false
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
        defer { coordinator.clear() }
        guard let activeDrag = coordinator.activeDrag else { return false }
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
