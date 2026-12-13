import Foundation

/// Serialize focus-or-open decisions across URL and Command Center entry points.
/// Each waiter rechecks the live destination after the preceding switch. Explicit
/// window creation and saved window instances are independent of navigation.
@MainActor
final class WorkspaceWindowNavigation {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var queues: [UUID: [Waiter]] = [:]

    func begin(_ workspaceID: UUID) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard queues[workspaceID] != nil else {
            queues[workspaceID] = []
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queues[workspaceID]?.append(Waiter(id: id, continuation: continuation))
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.cancel(id, for: workspaceID) }
        }
    }

    private func cancel(_ id: UUID, for workspaceID: UUID) {
        guard let index = queues[workspaceID]?.firstIndex(where: { $0.id == id }) else { return }
        queues[workspaceID]?.remove(at: index).continuation.resume(returning: false)
    }

    func end(_ workspaceID: UUID) {
        if queues[workspaceID]?.isEmpty == false {
            queues[workspaceID]?.removeFirst().continuation.resume(returning: true)
        } else {
            queues[workspaceID] = nil
        }
    }
}
