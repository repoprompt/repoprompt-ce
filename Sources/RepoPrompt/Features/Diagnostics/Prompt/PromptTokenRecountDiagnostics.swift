import Foundation
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

#if DEBUG
    enum PromptTokenRecountDiagnostics {
        typealias SelectedPathsState = PromptTokenRecountSelectedPathsState

        static func start() -> Double? {
            WorkspaceRestorePerfLog.timestampMSIfEnabled()
        }

        static func event(_ name: String, fields: [String: String] = [:]) {
            WorkspaceRestorePerfLog.event(name, fields: fields)
        }

        static func formatElapsedMS(since startMS: Double) -> String {
            WorkspaceRestorePerfLog.formatElapsedMS(since: startMS)
        }

        static func durationField(since startMS: Double?) -> String {
            startMS.map { formatElapsedMS(since: $0) } ?? "notMeasured"
        }

        static func selectionFields(_ selection: StoredSelection) -> [String: String] {
            WorkspaceSelectionDebugSignature.unprefixedFields(for: selection)
        }
    }
#endif
