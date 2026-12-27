import RepoPromptDesignSystem
import SwiftUI

enum AgentSelectedFilesTab {
    case files
    case codemaps
}

extension AgentSelectedFilesRowSplit {
    func rows(for tab: AgentSelectedFilesTab) -> [AgentContextExportRow] {
        switch tab {
        case .files: fileRows
        case .codemaps: codemapRows
        }
    }
}
